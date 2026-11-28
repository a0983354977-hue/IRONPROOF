## Workspace & ledger namespace isolation (Phase 3 · Step 1).
##
## Before this layer, every run/test computed a FIXED ledger path (e.g.
## `out/m3/fsm-rollback.ledger.jsonl`). Two runs that touched the same
## physical file — most sharply Windows and WSL/Linux sharing one mount
## over `/mnt/c` — could both `removeFile` + `open` the same chain and then
## append, producing two entries with `seq == 0` and a broken hash chain
## (`LedgerTampered: seq gap/reorder at index 1`). That whole class of
## collision is what a namespace removes.
##
## Every run gets its own *namespace*: a recognizable, unique directory that
## owns exactly one evidence ledger, plus an exclusive bind guard.
##
## Layout:
##   <baseRoot>/<label>/<token>/evidence.jsonl   <- the ledger
##   <baseRoot>/<label>/<token>/snapshots.jsonl  <- state snapshots
##   <baseRoot>/<label>/<token>/scratch/         <- the run's scratch workdir
##   <baseRoot>/<label>/<token>/.ns.lock         <- exclusive bind guard
## where token = "<osTag>-<pid>-<counter>" (or a caller-supplied token).
##
## Single source of truth: the run identity `<label>/<token>` derives EVERY
## durable path the run owns (ledger, snapshot file, scratch workdir). A run
## can therefore never write its ledger under one identity and its scratch
## under another. The namespace is checked at construction, and the scratch
## workdir again before use, against the SAME path jail the executor enforces
## (`isUnderRoot`, never a bespoke prefix test).
##
## Honest limits (registered, not hidden — blueprint gap 28):
##   * the bind guard is a LOCAL filesystem lock (exclusive create). It is
##     authoritative between cooperating processes on ONE host/kernel.
##   * across the Windows<->WSL shared mount the two kernels keep separate
##     lock state, so the guard is NOT a cross-host mutex. Isolation there
##     is guaranteed by the `<osTag>` in the token (distinct namespaces),
##     never by the lock — running two hosts against the SAME namespace is
##     not supported.
##   * a writer that dies leaves a stale `.ns.lock`. Auto tokens are unique
##     per (os,pid,counter) so this only matters when a caller reuses an
##     *explicit* token; the stale guard must then be cleared by the
##     operator — the same lifecycle as the executor workdir lock.

import std/[os, strutils]
import ./core
import ./ledger
import ./sha256
import ./executor

when not defined(windows):
  import std/posix

type
  Workspace* = object
    baseRoot*: string
    label*: string
    token*: string
    dir*: string          ## baseRoot/label/token  (the ONE identity root)
    ledgerFile*: string   ## dir/evidence.jsonl
    snapshotFile*: string ## dir/snapshots.jsonl
    scratchDir*: string   ## dir/scratch  (the run's scratch workdir)
    lockFile*: string     ## dir/.ns.lock
    fsRoot*: string       ## jail root this namespace must live under
    locked*: bool

proc hostOsTag*(): string =
  ## Discriminator that keeps two kernels sharing one mount (Windows and
  ## WSL over /mnt/c) from ever landing on the same namespace, even when
  ## their PIDs coincide.
  when defined(windows): "win" else: "posix"

proc sanitizePart*(s: string): string =
  ## Filesystem-safe token/label component. Never empty.
  result = newStringOfCap(s.len)
  for c in s:
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}:
      result.add c
    else:
      result.add '_'
  if result.len == 0: result = "ws"

var wsCounter {.global.}: int = 0

proc workspaceToken*(label, osTag: string, pid, counter: int): string =
  ## Deterministic token builder — exposed so tests can build identical
  ## tokens on purpose (to exercise contention) or deliberately different
  ## os tags (to prove cross-host separation).
  sanitizePart(label) & "-" & sanitizePart(osTag) & "-" & $pid & "-" & $counter

proc newWorkspace*(baseRoot, label: string, token = "",
                   fsRoot = ""): Workspace =
  ## When `token` is empty a fresh unique token is minted for this process.
  ## Passing an explicit token selects a *shared, deterministic* namespace
  ## (the lock then decides who may write it).
  ##
  ## `fsRoot` is the jail root the namespace must live under; it defaults to
  ## `baseRoot`. The check reuses the executor's own `isUnderRoot`, so a
  ## namespace can never be constructed outside the jail the executor enforces.
  result.baseRoot = baseRoot
  result.label = sanitizePart(label)
  if token.len > 0:
    result.token = sanitizePart(token)
  else:
    inc wsCounter
    result.token = workspaceToken(label, hostOsTag(),
                                  getCurrentProcessId(), wsCounter)
  result.dir = baseRoot / result.label / result.token
  result.ledgerFile = result.dir / "evidence.jsonl"
  result.snapshotFile = result.dir / "snapshots.jsonl"
  result.scratchDir = result.dir / "scratch"
  result.lockFile = result.dir / ".ns.lock"
  result.fsRoot = (if fsRoot.len > 0: fsRoot else: baseRoot)
  ## path jail: the identity root must live inside the declared jail, using
  ## the SAME boundary check the executor applies to a workdir.
  if not isUnderRoot(result.dir, result.fsRoot):
    raise newSchemaViolation("workspace",
      "namespace escapes fs_root: " & result.dir & " !~ " & result.fsRoot)

proc lockWorkspace*(ws: var Workspace): bool =
  ## Create the namespace directory and take the exclusive bind guard.
  ## Returns false when another live run already holds this namespace.
  createDir(ws.dir)
  when defined(windows):
    let w = utf16z(ws.lockFile)
    let h = CreateFileW(cast[LPCWSTR_T](addr w[0]), GENERIC_WRITE, 0,
                        nil, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nil)
    if isBadHandle(h): return false
    discard CloseHandle(h)
  else:
    let fd = posix.open(ws.lockFile.cstring,
                        O_CREAT or O_EXCL or O_WRONLY, cint(0o644))
    if fd < 0: return false
    discard posix.close(fd)
  ws.locked = true
  true

proc unlockWorkspace*(ws: var Workspace) =
  if not ws.locked: return
  try:
    if fileExists(ws.lockFile): removeFile(ws.lockFile)
  except CatchableError:
    discard
  ws.locked = false

proc openWorkspaceLedger*(ws: var Workspace): Ledger =
  ## Opens (never truncates) the namespace's ledger and verifies its chain.
  ## Refuses if the namespace is not bound — a ledger must never be written
  ## by a process that does not own the namespace.
  require(ws.locked, "workspace",
    "openWorkspaceLedger: namespace not locked: " & ws.dir)
  openLedger(ws.ledgerFile)

proc scratchWorkdir*(ws: var Workspace): string =
  ## The run's ONE scratch workspace: derived from the same identity as its
  ## ledger, and re-checked against the jail root before anything is created.
  ## Refuses when the namespace is not bound — a process that does not own the
  ## namespace must not create execution scratch inside it.
  require(ws.locked, "workspace",
    "scratchWorkdir: namespace not locked: " & ws.dir)
  if not isUnderRoot(ws.scratchDir, ws.fsRoot):
    raise newSchemaViolation("workspace",
      "scratch escapes fs_root: " & ws.scratchDir & " !~ " & ws.fsRoot)
  createDir(ws.scratchDir)
  ws.scratchDir
