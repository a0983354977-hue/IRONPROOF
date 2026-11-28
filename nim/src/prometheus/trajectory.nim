## Phase 3 · Step 5 — cross-platform reproducible trajectory.
##
## Both the FSM event log (fsm.nim) and the evidence ledger (ledger.nim) fold
## the WALL CLOCK into their hashes — `ts`, `started_unix_ns`, `duration_ns` —
## and both bind env fingerprints and run identity. That makes the RAW chains
## host-specific: the same logical run on Windows and on Linux produces a
## DIFFERENT chain digest. That is exactly right for tamper evidence, and
## useless for cross-host comparison.
##
## A *trajectory* is the normalised, platform-INVARIANT projection of a run:
##
##   * the ordered state-transition sequence — (kind, from, to, payload) — and
##   * the semantic evidence chain — (subject, kind, status, verdict, digests).
##
## Every source of cross-host noise is projected OUT: wall-clock timestamps,
## durations, env fingerprints, run identity/token, tool version and absolute
## paths. Two hosts that perform the SAME logical run therefore yield the SAME
## trajectory digest, bit for bit, while any change to the MEANING — a
## different transition, verdict, output digest or ordering — changes it. The
## trajectory digest fingerprints the DECISION, not the clock.
##
## Reproducible BUILD hashes are carried ALONGSIDE the invariant in
## `trajectoryReport`: they are per-platform by nature (a binary fingerprints
## the toolchain, not the reasoning) and never substitute for it.
##
## Honest limit: invariance covers the fields projected here AND the payloads /
## digests the caller supplies. A caller that injects a host path or an OS tag
## into a payload reintroduces the very noise this module removes; the M14 test
## proves the projection is immune to the platform noise the FOUNDATION itself
## emits (wall clock, env fingerprint, run id), and that it is sensitive to
## every semantic change.

import std/[json, jsonutils, strutils]
import ./core
import ./codec
import ./fsm
import ./ledger

type
  StepSignal* = object
    seq*: int
    kind*: EventKind
    fromState*, toState*: TaskState
    payloadJson*: string          ## canonical; time-free by construction

  EvidenceSignal* = object
    seq*: int
    subject*, kind*: string
    status*: ExecStatus
    verdict*: string
    inputDigest*, outputDigest*: Digest
    gaps*: seq[string]

  Trajectory* = object
    taskId*: TaskId
    steps*: seq[StepSignal]
    evidence*: seq[EvidenceSignal]

# ---------------------------------------------------------------------------
# Projections — drop the clock, keep the meaning.
# ---------------------------------------------------------------------------

proc stepsOf*(m: Machine): seq[StepSignal] =
  ## Project the FSM event log down to its platform-invariant skeleton: the
  ## transition (kind / from / to) and the payload. The wall clock (`ts`) and
  ## the raw chain hashes (which embed it) are deliberately dropped.
  for r in m.log:
    result.add StepSignal(seq: r.seq, kind: r.kind, fromState: r.fromState,
                          toState: r.toState, payloadJson: r.payloadJson)

proc evidenceOf*(l: Ledger): seq[EvidenceSignal] =
  ## Project the ledger down to its platform-invariant skeleton: WHAT was
  ## proven and with WHICH verdict. Times, env fingerprint, run identity and
  ## tool version are deliberately dropped.
  for e in l.entries:
    result.add EvidenceSignal(seq: e.seq, subject: e.subject, kind: e.kind,
                              status: e.status, verdict: e.verdict,
                              inputDigest: e.inputDigest,
                              outputDigest: e.outputDigest, gaps: e.gaps)

proc newTrajectory*(taskId: TaskId, steps: seq[StepSignal],
                    evidence: seq[EvidenceSignal]): Trajectory =
  Trajectory(taskId: taskId, steps: steps, evidence: evidence)

proc trajectoryOf*(m: Machine, l: Ledger): Trajectory =
  newTrajectory(m.taskId, stepsOf(m), evidenceOf(l))

# ---------------------------------------------------------------------------
# Normalised chains — hash-chained exactly like the raw logs (so reordering
# or a single changed field breaks the chain) but WITHOUT the clock.
# ---------------------------------------------------------------------------

proc stepBodyJson(s: StepSignal, prev: Digest): JsonNode =
  %*{"prev": string(prev), "seq": s.seq, "kind": toStr(s.kind),
     "from": toStr(s.fromState), "to": toStr(s.toState),
     "payload": parseJson(s.payloadJson)}

proc evidenceBodyJson(e: EvidenceSignal, prev: Digest): JsonNode =
  var gaps = newJArray()
  for g in e.gaps: gaps.add %g
  %*{"prev": string(prev), "seq": e.seq, "subject": e.subject, "kind": e.kind,
     "status": toStr(e.status), "verdict": e.verdict,
     "input_digest": string(e.inputDigest),
     "output_digest": string(e.outputDigest), "gaps": gaps}

proc stepsChainDigest*(t: Trajectory): Digest =
  ## Normalised hash-chain over the transition sequence. Identical across hosts
  ## because the wall clock never enters; reordering or any changed transition
  ## breaks it.
  var prev = ZeroDigest
  for s in t.steps:
    prev = contentDigestJson(stepBodyJson(s, prev))
  prev

proc evidenceChainDigest*(t: Trajectory): Digest =
  ## Normalised hash-chain over the evidence signals.
  var prev = ZeroDigest
  for e in t.evidence:
    prev = contentDigestJson(evidenceBodyJson(e, prev))
  prev

proc trajectoryDigest*(t: Trajectory): Digest =
  ## The platform-invariant fingerprint: binds the normalised transition chain
  ## and the normalised evidence chain to the task identity.
  contentDigestJson(%*{"task": string(t.taskId),
                       "steps": string(t.stepsChainDigest()),
                       "evidence": string(t.evidenceChainDigest())})

# ---------------------------------------------------------------------------
# Comparison — by MEANING, naming the first divergence so a cross-host
# mismatch is actionable instead of a bare "digests differ".
# ---------------------------------------------------------------------------

proc compareTrajectories*(a, b: Trajectory): tuple[equal: bool,
                                                   divergence: string] =
  if a.taskId != b.taskId:
    return (false, "task: " & string(a.taskId) & " != " & string(b.taskId))
  if a.steps.len != b.steps.len:
    return (false, "step count: " & $a.steps.len & " != " & $b.steps.len)
  for i in 0 ..< a.steps.len:
    let x = canon(stepBodyJson(a.steps[i], ZeroDigest))
    let y = canon(stepBodyJson(b.steps[i], ZeroDigest))
    if x != y:
      return (false, "step " & $i & ": " & x & " != " & y)
  if a.evidence.len != b.evidence.len:
    return (false, "evidence count: " & $a.evidence.len & " != " &
            $b.evidence.len)
  for i in 0 ..< a.evidence.len:
    let x = canon(evidenceBodyJson(a.evidence[i], ZeroDigest))
    let y = canon(evidenceBodyJson(b.evidence[i], ZeroDigest))
    if x != y:
      return (false, "evidence " & $i & ": " & x & " != " & y)
  (a.trajectoryDigest() == b.trajectoryDigest(), "")

# ---------------------------------------------------------------------------
# The auditable artifact — invariant digest + per-platform build hash, in one
# canonical document. Two hosts produce identical `trajectory_digest`;
# `build_hash` differs (it fingerprints the binary, not the decision).
# ---------------------------------------------------------------------------

proc trajectoryReport*(osTag: string, buildHash: Digest,
                       t: Trajectory): JsonNode =
  var steps = newJArray()
  for s in t.steps:
    steps.add %*{"seq": s.seq, "kind": toStr(s.kind),
                 "from": toStr(s.fromState), "to": toStr(s.toState),
                 "payload": parseJson(s.payloadJson)}
  var ev = newJArray()
  for e in t.evidence:
    ev.add %*{"seq": e.seq, "subject": e.subject, "kind": e.kind,
              "status": toStr(e.status), "verdict": e.verdict,
              "input_digest": string(e.inputDigest),
              "output_digest": string(e.outputDigest)}
  %*{"os": osTag, "build_hash": string(buildHash),
     "steps_digest": string(t.stepsChainDigest()),
     "evidence_digest": string(t.evidenceChainDigest()),
     "trajectory_digest": string(t.trajectoryDigest()),
     "steps": steps, "evidence": ev}
