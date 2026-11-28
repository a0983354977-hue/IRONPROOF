## Phase 3 · Step 1 — workspace & ledger namespace isolation.
##
## Counter-example driven: every suite first shows the failure mode the
## namespace is meant to prevent, then proves the mechanism blocks it. The
## concurrency suites spawn REAL child processes (this very binary re-run in
## `--ws-writer` mode), never threads pretending to be isolation.
##
## Run from the `nim/` directory, e.g.:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m10_namespace.nim

import std/[unittest, os, osproc, strutils, times]
import ../src/prometheus/prometheus

template expectRaises*(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

# ---------------------------------------------------------------------------
# Child mode — a real, independent writer process.
# ---------------------------------------------------------------------------

proc writerMode(): int =
  ## argv: --ws-writer <baseRoot> <label> <token> <records> [holdMs]
  ## exit 0 = wrote; 3 = namespace already bound (refused); 2 = bad args.
  if paramCount() < 5: return 2
  let baseRoot = paramStr(2)
  let label = paramStr(3)
  let token = paramStr(4)
  let records = parseInt(paramStr(5))
  let holdMs = (if paramCount() >= 6: parseInt(paramStr(6)) else: 0)
  var ws = newWorkspace(baseRoot, label, token)
  if not lockWorkspace(ws):
    echo "WS-REFUSED ", ws.dir
    return 3
  try:
    var l = openWorkspaceLedger(ws)
    for i in 0 ..< records:
      discard l.append(RunId("run-" & token), "task:" & token & ":" & $i,
                       "exec", esCompleted, "ws-writer", "1",
                       Digest("fp"), Digest("in" & $i), Digest("out" & $i),
                       exitCode = 0)
    if holdMs > 0: sleep(holdMs)
    echo "WS-WROTE ", ws.dir, " records=", records
  finally:
    unlockWorkspace(ws)
  0

if paramCount() >= 1 and paramStr(1) == "--ws-writer":
  quit(writerMode())

# ---------------------------------------------------------------------------
# Suites
# ---------------------------------------------------------------------------

let base = getCurrentDir() / "out" / "m10"

proc cleanLedger(p: string) =
  if fileExists(p): removeFile(p)
  let a = p & ".anchor"
  if fileExists(a): removeFile(a)

proc freshDir(p: string) =
  ## Namespaces that are named EXPLICITLY persist across runs (the ledger is
  ## append-only and openWorkspaceLedger never truncates), so a re-run would
  ## otherwise see 4 records where the test expects 2. Wipe the subtree first
  ## so every run starts from a clean, deterministic state.
  if dirExists(p): removeDir(p)
  createDir(p)

suite "m10 namespace: collision counter-example":
  test "a SHARED ledger path walks into seq-0 duplication (the bug)":
    ## This is exactly what happened before namespaces: two writers on one
    ## physical file (Windows + WSL over /mnt/c) each believe they own seq 0.
    let p = base / "shared" / "same.jsonl"
    createDir(parentDir(p))
    cleanLedger(p)
    var a = openLedger(p)
    var b = openLedger(p)               ## both see an empty chain
    discard a.append(RunId("A"), "task:A", "exec", esCompleted, "t", "1",
                     Digest("fp"), Digest("ina"), Digest("outa"), exitCode = 0)
    discard b.append(RunId("B"), "task:B", "exec", esCompleted, "t", "1",
                     Digest("fp"), Digest("inb"), Digest("outb"), exitCode = 0)
    ## two on-disk records, both seq 0 -> the chain is broken
    expectRaises(LedgerTampered):
      var c = openLedger(p)
      discard c.verify()
    echo "WS-COLLISION: shared path produced ", 2,
         " records and openLedger refused the chain"

suite "m10 namespace: isolation":
  test "distinct namespaces own distinct ledgers — no cross-talk":
    let b = base / "iso"
    freshDir(b)
    var w1 = newWorkspace(b, "alpha", token = "alpha-x-1-1")
    var w2 = newWorkspace(b, "alpha", token = "alpha-x-2-1")
    check w1.dir != w2.dir
    check w1.ledgerFile != w2.ledgerFile
    check lockWorkspace(w1)
    check lockWorkspace(w2)
    try:
      var l1 = openWorkspaceLedger(w1)
      var l2 = openWorkspaceLedger(w2)
      for i in 0 ..< 2:
        discard l1.append(RunId("r1"), "task:iso:1", "exec", esCompleted,
                         "t", "1", Digest("fp"), Digest("i" & $i),
                         Digest("o" & $i), exitCode = 0)
      discard l2.append(RunId("r2"), "task:iso:2", "exec", esCompleted,
                       "t", "1", Digest("fp"), Digest("j"), Digest("k"),
                       exitCode = 0)
      check l1.verify() == 2
      check l2.verify() == 1
      echo "WS-ISOLATION: two namespaces -> chains 2 and 1, both verified"
    finally:
      unlockWorkspace(w1)
      unlockWorkspace(w2)

  test "cross-host tag keeps Windows and WSL off the same namespace":
    ## Same label, pid and counter; only the os tag differs. Without the tag
    ## two kernels sharing one mount would pick the SAME directory.
    let b = base / "host"
    let tWin = workspaceToken("gamma", "win", 4242, 1)
    let tNix = workspaceToken("gamma", "posix", 4242, 1)
    check tWin != tNix
    check newWorkspace(b, "gamma", tWin).dir !=
          newWorkspace(b, "gamma", tNix).dir
    check hostOsTag() in ["win", "posix"]
    echo "WS-HOST-TAG: ", hostOsTag(), " -> ", tWin, " != ", tNix

  test "auto tokens are unique across successive workspaces":
    let b = base / "auto"
    let a = newWorkspace(b, "delta")
    let c = newWorkspace(b, "delta")
    check a.dir != c.dir
    check a.token != c.token

suite "m10 namespace: exclusive bind guard":
  test "a second binder to the same namespace is refused":
    let b = base / "lock"
    freshDir(b)
    var first = newWorkspace(b, "beta", token = "beta-same")
    check lockWorkspace(first)
    var second = newWorkspace(b, "beta", token = "beta-same")
    check second.dir == first.dir     ## same namespace on purpose
    check not lockWorkspace(second)   ## refused while held
    check not second.locked
    unlockWorkspace(first)
    var third = newWorkspace(b, "beta", token = "beta-same")
    check lockWorkspace(third)        ## slot reusable after release
    unlockWorkspace(third)
    echo "WS-BIND: second binder refused while held; reusable after release"

  test "openWorkspaceLedger refuses an unbound namespace":
    let b = base / "unbound"
    var w = newWorkspace(b, "epsilon")
    expectRaises(SchemaViolation):
      discard openWorkspaceLedger(w)

suite "m10 namespace: identity single-source & path jail":
  test "one identity derives ledger, snapshots and scratch together":
    let b = base / "ident"
    freshDir(b)
    var ws = newWorkspace(b, "zeta", token = "zeta-1", fsRoot = b)
    let idRoot = ws.dir
    check ws.ledgerFile == idRoot / "evidence.jsonl"
    check ws.snapshotFile == idRoot / "snapshots.jsonl"
    check ws.scratchDir == idRoot / "scratch"
    ## every durable path shares the ONE identity root — no second source
    for p in [ws.ledgerFile, ws.snapshotFile, ws.scratchDir]:
      check isUnderRoot(p, idRoot)
    check isUnderRoot(ws.dir, ws.fsRoot)
    echo "WS-IDENTITY: ledger/snapshot/scratch all under ", idRoot

  test "scratch workdir is jailed to fs_root and created on demand":
    let b = base / "jail"
    freshDir(b)
    var ws = newWorkspace(b, "eta", token = "eta-1", fsRoot = b)
    check lockWorkspace(ws)
    try:
      let sc = scratchWorkdir(ws)
      check sc == ws.dir / "scratch"
      check dirExists(sc)
      check isUnderRoot(sc, ws.fsRoot)
      echo "WS-JAIL: scratch inside declared jail -> ", sc
    finally:
      unlockWorkspace(ws)

  test "COUNTER-EXAMPLE: a namespace outside its declared jail is refused":
    ## baseRoot is NOT under the declared fsRoot, so the SAME isUnderRoot the
    ## executor uses must reject it at CONSTRUCTION — never build-then-run.
    let outside = base / "pj-outside"
    let jail = base / "pj-jail"
    expectRaises(SchemaViolation):
      discard newWorkspace(outside, "theta", token = "theta-1", fsRoot = jail)
    echo "WS-PATHJAIL: namespace outside declared jail refused at construction"

  test "unbound namespace refuses to hand out scratch":
    freshDir(base / "unbound2")
    var ws = newWorkspace(base / "unbound2", "iota", token = "iota-1")
    expectRaises(SchemaViolation):
      discard scratchWorkdir(ws)

suite "m10 namespace: real concurrent processes":
  test "distinct namespaces, N real writers -> every ledger intact":
    let b = base / "conc"
    if dirExists(b): removeDir(b)
    createDir(b)
    const K = 4
    const M = 25
    var toks: seq[string]
    var procs: seq[Process]
    for i in 0 ..< K:
      let tok = workspaceToken("conc", hostOsTag(), 5000 + i, 1)
      toks.add tok
      procs.add startProcess(getAppFilename(),
        args = @["--ws-writer", b, "conc", tok, $M, "0"],
        options = {poStdErrToStdOut})
    var wrote = 0
    for p in procs:
      if p.waitForExit() == 0: inc wrote
      p.close()
    check wrote == K
    var verified = 0
    for tok in toks:
      var ws = newWorkspace(b, "conc", tok)
      var l = openLedger(ws.ledgerFile)
      check l.verify() == M
      inc verified
    check verified == K
    echo "WS-CONC[", hostOsTag(), "]: writers=", K, " wrote=", wrote,
         " intact=", verified, " records-each=", M

  test "one namespace, N real writers -> exactly one binds, chain intact":
    let b = base / "contend"
    if dirExists(b): removeDir(b)
    createDir(b)
    const K = 5
    const M = 10
    const HOLD = 3000
    let tok = workspaceToken("contend", hostOsTag(), 777, 1)
    var procs: seq[Process]
    for _ in 0 ..< K:
      procs.add startProcess(getAppFilename(),
        args = @["--ws-writer", b, "contend", tok, $M, $HOLD],
        options = {poStdErrToStdOut})
    var won = 0
    var refused = 0
    for p in procs:
      let ec = p.waitForExit()
      if ec == 0: inc won
      elif ec == 3: inc refused
      p.close()
    check won == 1
    check refused == K - 1
    var ws = newWorkspace(b, "contend", tok)
    var l = openLedger(ws.ledgerFile)
    check l.verify() == M
    echo "WS-CONTEND[", hostOsTag(), "]: contenders=", K, " won=", won,
         " refused=", refused, " records=", M
