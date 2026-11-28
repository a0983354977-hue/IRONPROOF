## Deterministic state machine, hash-chained event log, sealed snapshots.
##
## Pillar 2 (Deterministic State Machine & Snapshot).
## Status: NOT_EXECUTED ??mirrors oracle Machine semantics exactly.
##
## Invariants:
##   * state changes ONLY via apply()/rollback(); both append a sealed
##     EventRecord ??the log is append-only and hash-chained.
##   * (state, event) pairs absent from the transition table raise
##     IllegalTransition; an undefined state is unrepresentable.
##   * rollback restores state variables to an integrity-sealed snapshot
##     and is itself recorded as an event. History is NEVER rewritten.
##   * VERIFIED is sealed: rollback/re-open of a verified task is rejected;
##     change requires a new versioned TaskNode.

import std/[json, jsonutils, options, strutils, tables, times]
import ./core
import ./codec

type
  EventRecord* = object
    seq*: int
    kind*: EventKind
    fromState*, toState*: TaskState
    payloadJson*: string        ## canonical JSON
    tsUnixNs*: int64
    prevHash*: Digest
    hash*: Digest

  StateSnapshot* = object
    snapshotId*: SnapshotId
    seqAt*: int
    state*: TaskState
    iteration*: uint32
    budgetUsed*: BudgetUsed
    headHash*: Digest
    stateDigest*: Digest
    reason*: string

  EvidenceGate* = proc(taskId: TaskId, attestation: string): bool {.closure.}

# The ONE place legal transitions live.
proc legalTarget*(s: TaskState, e: EventKind): Option[TaskState] =
  case s
  of tsPlanned:
    case e
    of ekRelease: some(tsReady)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsReady:
    case e
    of ekStart: some(tsRunning)
    of ekBlock: some(tsBlocked)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsRunning:
    case e
    of ekSuspend: some(tsVerifying)
    of ekFail: some(tsFailed)
    of ekBlock: some(tsBlocked)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsVerifying:
    case e
    of ekVerifyPass: some(tsVerified)
    of ekVerifyFail: some(tsRepairing)
    of ekBlock: some(tsBlocked)
    of ekFail: some(tsFailed)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsRepairing:
    case e
    of ekRequeue: some(tsReady)
    of ekFail: some(tsFailed)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsBlocked:
    case e
    of ekUnblock: some(tsReady)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsFailed:
    case e
    of ekRetry: some(tsReady)
    of ekAbort: some(tsAborted)
    else: none(TaskState)
  of tsVerified, tsAborted:
    none(TaskState)             ## terminal / sealed

proc isTerminal*(s: TaskState): bool = s in {tsVerified, tsAborted}
proc isSealed*(s: TaskState): bool = s == tsVerified

# ---------------------------------------------------------------------------
# EventRecord hashing ??body excludes `hash` itself; chain via prevHash.
# ---------------------------------------------------------------------------

proc eventBodyJson*(r: EventRecord): JsonNode =
  %*{"seq": r.seq, "kind": toStr(r.kind),
     "from": toStr(r.fromState), "to": toStr(r.toState),
     "payload": parseJson(r.payloadJson),
     "ts": r.tsUnixNs, "prev": string(r.prevHash)}

proc computeHash*(r: EventRecord): Digest =
  contentDigestJson(eventBodyJson(r))

proc seal*(r: var EventRecord) =
  r.hash = r.computeHash()

# ---------------------------------------------------------------------------
# Snapshot integrity
# ---------------------------------------------------------------------------

proc snapshotBodyJson*(s: StateSnapshot): JsonNode =
  %*{"state": toStr(s.state), "iteration": int(s.iteration),
     "wall_ms": s.budgetUsed.wallMs, "iterations": int(s.budgetUsed.iterations),
     "candidates": s.budgetUsed.candidates, "depth": int(s.budgetUsed.depth),
     "head": string(s.headHash), "reason": s.reason}

proc makeSnapshot*(snapshotId: SnapshotId, seqAt: int, state: TaskState,
                   iteration: uint32, used: BudgetUsed,
                   headHash: Digest, reason: string): StateSnapshot =
  result = StateSnapshot(snapshotId: snapshotId, seqAt: seqAt, state: state,
                         iteration: iteration, budgetUsed: used,
                         headHash: headHash, reason: reason)
  result.stateDigest = contentDigestJson(snapshotBodyJson(result))

proc verifyIntegrity*(s: StateSnapshot) =
  if contentDigestJson(snapshotBodyJson(s)) != s.stateDigest:
    raise newException(SnapshotTampered,
      "snapshot " & string(s.snapshotId) & ": digest mismatch")

# ---------------------------------------------------------------------------
# Machine
# ---------------------------------------------------------------------------

type
  Machine* = object
    taskId*: TaskId
    state*: TaskState
    iteration*: uint32
    budget*: Budget
    used*: BudgetUsed
    log*: seq[EventRecord]
    snapshots*: Table[string, StateSnapshot]
    evidenceGate*: EvidenceGate
    snapshotSeq*: int

proc newMachine*(taskId: TaskId, budget: Budget = Budget(),
                 evidenceGate: EvidenceGate = nil): Machine =
  Machine(taskId: taskId, state: tsPlanned, budget: budget,
          evidenceGate: evidenceGate)

proc headHash*(m: Machine): Digest =
  if m.log.len == 0: ZeroDigest
  else: m.log[^1].hash

proc record*(m: var Machine, kind: EventKind, to: TaskState,
             payloadJson: string) =
  var rec = EventRecord(
    seq: m.log.len, kind: kind, fromState: m.state, toState: to,
    payloadJson: payloadJson, tsUnixNs: getTime().toUnix * 1_000_000_000,
    prevHash: m.headHash())
  rec.seal()
  m.log.add rec
  m.state = to

proc apply*(m: var Machine, kind: EventKind,
            payload: JsonNode = newJNull(),
            attestation: string = ""): EventRecord =
  ## Apply an event. Raises IllegalTransition / UnverifiedError /
  ## BudgetExceeded ??never produces an undefined state.
  var payloadCopy = newJObject()
  if payload.kind == JObject:
    for k, v in payload.pairs: payloadCopy[k] = v
  if kind == ekVerifyPass:
    if attestation.len == 0:
      raise newException(UnverifiedError,
        "task " & string(m.taskId) &
        ": VERIFY_PASS requires an evidence entry id")
    if m.evidenceGate != nil and not m.evidenceGate(m.taskId, attestation):
      raise newException(UnverifiedError,
        "task " & string(m.taskId) &
        ": attestation failed the evidence gate")
    payloadCopy["attestation"] = %attestation
  elif attestation.len > 0:
    raise newException(PrometheusError,
      "attestation is only meaningful for VERIFY_PASS")
  let target = legalTarget(m.state, kind)
  if target.isNone:
    raise newIllegalTransition(
      "task " & string(m.taskId) & ": illegal transition " &
      toStr(m.state) & " --" & toStr(kind) & "-->")
  var nxt = target.get

  case kind
  of ekVerifyFail:
    inc m.iteration
    m.used.iterations = m.iteration
    if m.iteration > m.budget.maxIterations:
      nxt = tsFailed
      payloadCopy = %*{"reason": "max_iterations_exceeded"}
  of ekStart:
    if m.used.wallMs >= m.budget.maxWallMs:
      m.record(ekAbort, tsAborted, canon(%*{"reason": "budget:wall_ms"}))
      raise newBudgetExceeded("wall_ms", m.budget.maxWallMs, m.used.wallMs)
  of ekRequeue:
    m.used.iterations = m.iteration
  else: discard

  m.record(kind, nxt, canon(payloadCopy))
  m.log[^1]

proc abort*(m: var Machine, reason: string) =
  if m.state.isTerminal:
    raise newIllegalTransition(
      "task " & string(m.taskId) & ": cannot abort from " & toStr(m.state))
  m.record(ekAbort, tsAborted, canon(%*{"reason": reason}))

proc snapshot*(m: var Machine, reason: string = ""): SnapshotId =
  inc m.snapshotSeq
  let sid = SnapshotId("snap-" & string(m.taskId) &
                       "-" & align($m.snapshotSeq, 4, '0'))
  let snap = makeSnapshot(sid, m.log.len, m.state, m.iteration,
                          m.used, m.headHash(), reason)
  m.snapshots[string(sid)] = snap
  sid

proc rollback*(m: var Machine, snapshotId: SnapshotId) =
  if m.state.isSealed:
    raise newIllegalTransition(
      "task " & string(m.taskId) & ": " & toStr(m.state) &
      " is sealed; rollback forbidden ??cut a new task version")
  let key = string(snapshotId)
  if key notin m.snapshots:
    raise newException(SnapshotNotFound, "unknown snapshot " & key)
  let snap = m.snapshots[key]
  snap.verifyIntegrity()
  let restoredState = m.state
  m.state = snap.state
  m.iteration = snap.iteration
  m.used = snap.budgetUsed
  var rec = EventRecord(
    seq: m.log.len, kind: ekRollback, fromState: restoredState,
    toState: snap.state,
    payloadJson: canon(%*{"snapshot_id": key, "restored_from_seq": snap.seqAt,
                          "snapshot_reason": snap.reason}),
    tsUnixNs: getTime().toUnix * 1_000_000_000,
    prevHash: m.headHash())
  rec.seal()
  m.log.add rec

proc verifyLogChain*(m: Machine): bool =
  var prev = ZeroDigest
  for i, rec in m.log:
    if rec.seq != i or rec.prevHash != prev or rec.hash != rec.computeHash():
      return false
    prev = rec.hash
  true
