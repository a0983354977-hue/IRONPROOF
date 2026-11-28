## M3.5 — crash recovery: what survives an abrupt kill.
##
## Two separate facts, handled separately:
##   1. LEDGER: a process killed mid-append leaves a torn last line. The
##      truncated chain still verifies (every remaining link is valid), so the
##      anchor is the only authority on how many entries were committed.
##      - torn tail AND anchor agrees with the complete lines -> discard the
##        torn bytes (they were never committed);
##      - torn tail AND anchor disagrees -> do NOT touch the file, report
##        rsAnchorMismatch; guessing which side is right is how evidence dies.
##   2. STATE: snapshots are persisted as JSONL with their own integrity
##      digest. Resume picks the highest seqAt, re-verifies the seal, injects
##      it into the machine and performs a normal rollback (an appended event,
##      never a rewound log).
##
## Honest limits (GAP-114/115):
##   * recovery is LOCAL. A ledger and its anchor truncated together still
##     look fine (GAP-108, deferred to an off-machine witness).
##   * a snapshot is only as fresh as its last save; work between the last
##     snapshot and the kill is lost, and that loss is reported, never
##     reconstructed from guesses.
##   * the killed-process test writes prepared bytes; it proves the process
##     was really killed and the file state recovered, not that the OS tore a
##     write at a random byte.

import std/[algorithm, json, os, strutils, tables]
import ./core
import ./codec
import ./ledger
import ./fsm

type
  RecoveryStatus* = enum
    rsClean, rsTornTailRepaired, rsAnchorStaleRepaired, rsAnchorMismatch,
    rsBlocked

  RecoveryResult* = object
    status*: RecoveryStatus
    committedEntries*: int
    discardedBytes*: int
    anchor*: AnchorStatus
    detail*: string

proc toStr*(s: RecoveryStatus): string =
  case s
  of rsClean: "clean"
  of rsTornTailRepaired: "torn_tail_repaired"
  of rsAnchorStaleRepaired: "anchor_stale_repaired"
  of rsAnchorMismatch: "anchor_mismatch"
  of rsBlocked: "blocked"

proc readAnchorFile(path: string): tuple[ok: bool, count: int] =
  let p = path & ".anchor"
  if not fileExists(p): return (false, 0)
  try:
    let doc = parseJson(readFile(p))
    if doc.kind != JObject: return (false, 0)
    let count = int(optInt(doc, "count", -1))
    let head = optStr(doc, "head")
    let dig = optStr(doc, "digest")
    if count < 0 or head.len == 0 or dig.len == 0: return (false, 0)
    if string(contentDigestJson(%*{"count": count, "head": head})) != dig:
      return (false, 0)
    (true, count)
  except CatchableError:
    (false, 0)

proc recoverLedger*(path: string): RecoveryResult =
  if not fileExists(path):
    return RecoveryResult(status: rsBlocked, detail: "ledger file not found")
  let raw = readFile(path)
  result.anchor = asMissing

  var head = raw
  var torn = false
  if raw.len > 0 and raw[^1] != '\n':
    torn = true
    let cut = raw.rfind('\n')
    head = if cut >= 0: raw[0 .. cut] else: ""

  var count = 0
  var interiorCorrupt = false
  for line in head.splitLines():
    if line.strip().len == 0: continue
    try:
      discard parseEvidenceEntry(parseJson(line))
      inc count
    except CatchableError:
      interiorCorrupt = true

  if interiorCorrupt:
    return RecoveryResult(status: rsBlocked, committedEntries: count,
      detail: "unparseable interior entry: real corruption, not a torn tail")

  if torn:
    let a = readAnchorFile(path)
    if not a.ok:
      return RecoveryResult(status: rsBlocked, committedEntries: count,
        detail: "torn tail without a verifiable anchor: refusing to guess")
    if a.count != count:
      return RecoveryResult(status: rsAnchorMismatch,
        committedEntries: count, anchor: asTruncated,
        detail: "anchor count " & $a.count & " != committed lines " & $count)
    writeFile(path, head)
    var l = openLedger(path)
    discard l.verify()
    l.writeAnchor()
    return RecoveryResult(status: rsTornTailRepaired, committedEntries: count,
      discardedBytes: raw.len - head.len, anchor: l.checkAnchor(),
      detail: "discarded bytes from an append the anchor never committed")

  var l = openLedger(path)
  discard l.verify()
  let st = l.checkAnchor()
  result.committedEntries = l.entries.len
  result.anchor = st
  case st
  of asOk:
    result.status = rsClean
  of asMissing:
    l.writeAnchor()
    result.status = rsClean
    result.anchor = l.checkAnchor()
    result.detail = "anchor missing; recreated from a verified chain"
  of asStale:
    l.writeAnchor()
    result.status = rsAnchorStaleRepaired
    result.anchor = l.checkAnchor()
    result.detail = "anchor lagged a committed append; advanced"
  of asTruncated:
    result.status = rsAnchorMismatch
    result.detail = "chain is shorter than the anchor: tail loss"
  of asForeign:
    result.status = rsAnchorMismatch
    result.detail = "anchor does not describe this chain"

# ---------------------------------------------------------------------------
# Snapshot persistence and resume
# ---------------------------------------------------------------------------

proc snapshotToJson*(s: StateSnapshot): JsonNode =
  %*{"id": string(s.snapshotId), "seq_at": s.seqAt,
     "state": toStr(s.state), "iteration": int(s.iteration),
     "wall_ms": s.budgetUsed.wallMs, "iterations": int(s.budgetUsed.iterations),
     "candidates": s.budgetUsed.candidates, "depth": int(s.budgetUsed.depth),
     "head": string(s.headHash), "reason": s.reason,
     "digest": string(s.stateDigest)}

proc saveSnapshots*(m: Machine, path: string) =
  createDir(parentDir(path))
  var snaps: seq[StateSnapshot]
  for _, s in m.snapshots: snaps.add s
  snaps.sort(proc(a, b: StateSnapshot): int = cmp(a.seqAt, b.seqAt))
  var f = open(path, fmWrite)
  for s in snaps:
    f.write(canon(snapshotToJson(s)) & "\n")
  f.flushFile()
  f.close()

proc loadSnapshots*(path: string): seq[StateSnapshot] =
  if not fileExists(path): return
  var ln = 0
  for line in readFile(path).splitLines():
    inc ln
    if line.strip().len == 0: continue
    var n: JsonNode
    try:
      n = parseJson(line)
    except CatchableError:
      raise newSchemaViolation("snapshot",
        "snapshot line " & $ln & ": unparseable")
    let used = BudgetUsed(wallMs: optInt(n, "wall_ms"),
                          iterations: uint32(optInt(n, "iterations")),
                          candidates: optInt(n, "candidates"),
                          depth: uint32(optInt(n, "depth")))
    let snap = makeSnapshot(SnapshotId(optStr(n, "id")),
                            int(optInt(n, "seq_at")),
                            parseTaskState(reqStr(n, "state")),
                            uint32(optInt(n, "iteration")), used,
                            Digest(reqStr(n, "head")), optStr(n, "reason"))
    if string(snap.stateDigest) != reqStr(n, "digest"):
      raise newException(SnapshotTampered,
        "snapshot " & string(snap.snapshotId) & ": digest mismatch")
    result.add snap

proc resumeFrom*(m: var Machine, snaps: seq[StateSnapshot]): StateSnapshot =
  ## Restore the freshest sealed snapshot. The log is EXTENDED with a
  ## rollback event; nothing is rewound or deleted.
  if snaps.len == 0:
    raise newException(SnapshotNotFound, "no snapshots to resume from")
  result = snaps[0]
  var maxSeq = 0
  for s in snaps:
    if s.seqAt > result.seqAt: result = s
    if s.seqAt > maxSeq: maxSeq = s.seqAt
  result.verifyIntegrity()
  m.snapshotSeq = maxSeq
  m.snapshots[string(result.snapshotId)] = result
  m.rollback(result.snapshotId)
