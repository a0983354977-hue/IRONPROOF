## P4-D / P5-C — the frozen READ-ONLY observation contract.
##
## Everything an interface may show is projected into ONE canonical document.
## It is deliberately read-only: no proc in this module mutates task state, the
## ledger, or the plan. The interface consumes this; it never reaches around it.
##
## Frozen fields (schema "prometheus.observation/1"):
##   * tasks[]        — every coordinated node: id, fsm state, milestone flag,
##                      upstream-invalidation mark, predecessor set
##   * ledger         — entry count, chain head, verify verdict (a
##                      LedgerTampered raise is CAUGHT and rendered as
##                      verify_ok=false — tamper is shown, never hidden)
##   * gate           — admission decision + block reasons (never hidden)
##   * ir             — gaps, conflicts, hasHardConflicts
##   * trajectory     — steps/evidence/trajectory digests (platform-invariant
##                      decision fingerprint)
##   * overall        — verified | blocked | gap | unverified, with the reasons
##                      that produced it. A tampered ledger, an un-admitted
##                      gate, an engine degradation or unfinished tasks can
##                      NEVER render as verified.
##
## Two producers share this ONE projection body:
##   * `observationReport` — an orchestrator-driven run (P4-D e2e);
##   * the P5-C pipeline    — a single-entry run that drives its own machines.
## Keeping one body means the interface sees one schema, always.
##
## Status: VERIFIED by nim/tests/test_p4d_e2e.nim (orchestrator path) and
## nim/tests/test_p5_pipeline.nim (single-entry path).

import std/[algorithm, json, strutils, tables]
import ./core
import ./ir
import ./fsm
import ./scheduler
import ./orchestrator
import ./ledger
import ./gate
import ./trajectory

proc obsTasks*(o: Orchestrator): JsonNode =
  var arr = newJArray()
  var ids: seq[string] = @[]
  for k in o.sched.machines.keys: ids.add k
  ids.sort()
  for id in ids:
    let m = o.sched.machines[id]
    var preds = newJArray()
    for p in o.satisfiedInputs(id): preds.add %p
    arr.add %*{
      "id": id,
      "state": toStr(m.state),
      "milestone": o.isMilestone(id),
      "invalidated": o.sched.wasInvalidated(TaskId(id)),
      "preds": preds}
  arr

proc machineTasks*(machines: seq[Machine]): JsonNode =
  ## The same task projection for a linear stage chain (the P5-C pipeline).
  result = newJArray()
  for m in machines:
    result.add %*{
      "id": string(m.taskId),
      "state": toStr(m.state),
      "milestone": false,
      "invalidated": false,
      "preds": newJArray()}

proc observationDocument*(spec: IrSpec, l: var Ledger, gate: AdmissionGate,
                          t: Trajectory, tasks: JsonNode,
                          allTasksVerified: bool,
                          extraGaps: seq[string] = @[]): JsonNode =
  ## The ONE projection body. Pure: nothing here writes back into any
  ## subsystem. `spec` must already have been through analyzeIrSpec so
  ## gaps/conflicts are populated.
  var ledgerOk = true
  try:
    discard l.verify()
  except LedgerTampered:
    ledgerOk = false
  var gaps = newJArray()
  for g in spec.gaps: gaps.add %g
  var conflicts = newJArray()
  for c in spec.conflicts: conflicts.add %c

  var overall = "verified"
  var reasons: seq[string] = @[]
  if not ledgerOk:
    overall = "unverified"; reasons.add "ledger-chain-broken"
  elif gate.decision != gdAllowed:
    overall = "blocked"
    reasons.add "gate:" & gate.blockReasons().join(";")
  elif spec.hasHardConflicts():
    overall = "blocked"; reasons.add "ir-hard-conflict"
  elif spec.gaps.len > 0:
    overall = "gap"; reasons.add "ir-gaps:" & $spec.gaps.len
  elif extraGaps.len > 0:
    overall = "gap"
    for g in extraGaps: reasons.add "gap:" & g
  elif not allTasksVerified:
    overall = "unverified"
    reasons.add "tasks-not-all-verified"

  var rs = newJArray()
  for r in reasons: rs.add %r
  %*{
    "schema": "prometheus.observation/1",
    "spec": spec.id,
    "tasks": tasks,
    "ledger": %*{
      "entries": l.entries.len,
      "head": string((if l.entries.len == 0: GenesisHash
                      else: l.entries[^1].entryHash)),
      "verify_ok": ledgerOk},
    "gate": %*{
      "decision": toStr(gate.decision),
      "block_reasons": (block:
        var a = newJArray()
        for r in gate.blockReasons(): a.add %r
        a)},
    "ir": %*{
      "gaps": gaps, "conflicts": conflicts,
      "has_hard_conflicts": spec.hasHardConflicts()},
    "trajectory": %*{
      "steps_digest": string(t.stepsChainDigest()),
      "evidence_digest": string(t.evidenceChainDigest()),
      "trajectory_digest": string(t.trajectoryDigest())},
    "overall": overall,
    "reasons": rs}

proc observationReport*(o: Orchestrator, l: var Ledger,
                        gate: AdmissionGate, spec: IrSpec,
                        t: Trajectory): JsonNode =
  var allVerified = true
  for _, m in o.sched.machines:
    if m.state != tsVerified: allVerified = false
  observationDocument(spec, l, gate, t, obsTasks(o), allVerified)
