## P5-C — the SINGLE END-TO-END ENTRY.
##
## The system had strong modules and no one command that ran them together.
## This module is that command. It executes one fixed causal chain, with every
## step leaving its own evidence:
##
##   natural language  -> contextual parse (cross-sentence refs, compounds)
##     -> IrSpec (+ hard/soft constraints, gaps, hard conflicts)
##     -> dual-engine reasoning (Z3 + Prolog, real runs, real refusals)
##     -> the ONE admission gate
##     -> either  multi-module synthesis (real compile + differential test)
##        or      autonomous repair search (real locate -> patch -> rollback)
##     -> ledger
##     -> prometheus.observation/1
##
## Two honest rules, enforced here:
##   * nothing runs before the gate is ALLOWED — a blocked gate leaves the
##     target stage `blocked` and starts no compiler and no repair loop;
##   * a degraded reasoning run (only one engine answered) can produce work,
##     but the observation is downgraded to "gap" and never says "verified".
##
## The stage machines are ordinary `fsm.Machine`s driven through the legal
## transition table; their event logs feed the same platform-invariant
## trajectory projection the rest of the foundation uses.

import std/[json, os, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./ir
import ./fsm
import ./ledger
import ./engine_z3
import ./routing
import ./gate
import ./trajectory
import ./observe
import ./lang_context
import ./coordination
import ./synth_plan
import ./synth_loop
import ./repair_search

type
  PipelineMode* = enum
    pmReasonOnly, pmSynthesize, pmRepair

  PipelineRequest* = object
    requestId*: string
    docId*: string
    text*: string
    mode*: PipelineMode
    specId*: string
    ledgerPath*: string
    coordinate*: CoordinateConfig
    requiredEngines*: int
    synthPlan*: SynthPlan
    synthLoop*: SynthLoopConfig
    repair*: RepairSearchConfig

  PipelineResult* = object
    requestId*: string
    specId*: string
    lang*: CtxResult
    spec*: IrSpec
    bindings*: seq[SubjectBinding]
    reasoning*: CoordinatedReasoning
    gate*: AdmissionGate
    synth*: SynthLoopResult
    repair*: RepairSearchResult
    ledgerEntries*: int
    observation*: JsonNode
    outcome*: string
    reasons*: seq[string]
    gaps*: seq[string]
    targetSubject*: string

const
  PipelineVersion* = "prometheus/pipeline@1"

proc subjectOf*(reqId: PipelineRequest, stage: string): string =
  ## Stage names are LOGICAL, not per-request: a pipeline run owns its own
  ## ledger namespace, and a stable name keeps the observation digest
  ## reproducible across runs and hosts.
  "pipeline:" & stage

proc driveStage(id, state, attestation: string): Machine =
  ## Drive a stage through the LEGAL transition table. `state` is one of
  ## verified | failed | blocked. No shortcut is taken.
  result = newMachine(TaskId(id))
  case state
  of "verified":
    discard result.apply(ekRelease)
    discard result.apply(ekStart)
    discard result.apply(ekSuspend)
    discard result.apply(ekVerifyPass, newJNull(), attestation)
  of "failed":
    discard result.apply(ekRelease)
    discard result.apply(ekStart)
    discard result.apply(ekSuspend)
    discard result.apply(ekVerifyFail)
    discard result.apply(ekFail)
  else:
    discard result.apply(ekRelease)
    discard result.apply(ekBlock)

proc combineSteps(machines: seq[Machine]): seq[StepSignal] =
  var n = 0
  for m in machines:
    for s in stepsOf(m):
      var copy = s
      copy.seq = n
      inc n
      result.add copy

proc lastSeqWith(l: Ledger, subject: string): int =
  result = -1
  for e in l.entries:
    if e.subject == subject: result = e.seq

proc analyzeKeeping(spec: var IrSpec,
                    registry: Table[string, Constraint]) =
  ## `analyzeIrSpec` recomputes gaps/conflicts from the registry, so anything
  ## the language layer already established (an unresolved reference, a hard
  ## bound conflict) must be merged back, not dropped.
  let preGaps = spec.gaps
  let preConflicts = spec.conflicts
  analyzeIrSpec(spec, registry, @[])
  for g in preGaps:
    if g notin spec.gaps: spec.gaps.add g
  for c in preConflicts:
    if c notin spec.conflicts: spec.conflicts.add c

proc runPipeline*(req: PipelineRequest): PipelineResult =
  result.requestId = req.requestId
  result.specId = req.specId
  doAssert req.requiredEngines >= 1, "pipeline: requiredEngines must be >= 1"

  # ---- 1. language -> IrSpec -------------------------------------------
  var cfg = req.coordinate
  if string(cfg.taskId) == "": cfg.taskId = TaskId(req.requestId & "-reason")
  if string(cfg.runId) == "": cfg.runId = RunId(req.requestId)
  if cfg.z3DriverPath == "": cfg.z3DriverPath = defaultZ3DriverPath()

  result.lang = parseContext(req.docId, req.text)
  let projected = contextToIrSpec(req.specId, result.lang)
  result.spec = projected.spec
  result.bindings = projected.bindings
  analyzeKeeping(result.spec, projected.registry)

  var l = openLedger(req.ledgerPath)
  let langSubject = subjectOf(req, "language")
  let langEntry = l.append(
    runId = RunId(req.requestId & "-lang"), subject = langSubject,
    kind = "lang.spec", status = esCompleted, tool = "lang-context",
    toolVersion = ContextVersion, envFingerprint = Digest(""),
    inputDigest = result.lang.corpusDigest,
    outputDigest = contentDigestJson(irSpecToJson(result.spec)),
    exitCode = 0, gaps = result.spec.gaps, verdict = "spec")

  # ---- 2. dual-engine reasoning ----------------------------------------
  result.reasoning = runCoordinated(result.spec, projected.registry, l, cfg)
  let reasonSubject = subjectOf(req, "reasoning")

  # ---- 3. the ONE gate --------------------------------------------------
  result.gate = admit(result.spec, projected.registry, @[],
                      l, result.reasoning.claims, req.requiredEngines)

  var stages: seq[Machine] = @[]
  stages.add driveStage(langSubject, "verified", $langEntry.seq)

  let reasoningOk = result.gate.decision == gdAllowed and
                    result.reasoning.arbitration.outcome == aoAgreeSat
  let reasonAttest = block:
    let s = lastSeqWith(l, evidenceSubject(cfg.taskId, result.spec))
    if s >= 0: s else: langEntry.seq
  stages.add driveStage(reasonSubject,
    (if reasoningOk: "verified" else: "blocked"), $reasonAttest)

  # ---- 4. the target stage ---------------------------------------------
  let targetSubject = subjectOf(req, "target")
  result.targetSubject = targetSubject
  var targetState = "blocked"
  var targetAttest = 0
  if result.gate.decision == gdAllowed:
    case req.mode
    of pmReasonOnly:
      targetState = "verified"
      targetAttest = reasonAttest
    of pmSynthesize:
      let built = buildPlan(req.synthPlan)
      if built.outcome != poCandidate or built.artifact.files.len == 0:
        result.reasons.add "synthesis-plan-aborted:" & built.reason &
                           ":" & toStr(built.outcome)
        targetState = "failed"
      else:
        result.synth = runSynthLoop(built.artifact, planToUnits(req.synthPlan),
                                    req.synthLoop)
        appendSynthLoopEvidence(l, targetSubject, result.synth)
        result.reasons.add "synthesis:" & toStr(result.synth.outcome) & ":" &
                           result.synth.reason
        targetState = (if result.synth.accepted: "verified" else: "failed")
        targetAttest = max(0, lastSeqWith(l, targetSubject))
    of pmRepair:
      result.repair = runRepairSearch(req.repair)
      var subject = targetSubject
      appendRepairSearchEvidence(l, subject, result.repair)
      result.reasons.add "repair:" & toStr(result.repair.outcome) & ":" &
                         result.repair.reason
      targetState = (if result.repair.outcome == rsoRepaired: "verified"
                     else: "failed")
      targetAttest = max(0, lastSeqWith(l, targetSubject))

  if req.mode != pmReasonOnly:
    stages.add driveStage(targetSubject, targetState, $targetAttest)

  # ---- 5. ledger stage --------------------------------------------------
  let ledgerSubject = subjectOf(req, "ledger")
  var chainOk = true
  try:
    chainOk = l.verify() == l.entries.len
  except LedgerTampered:
    chainOk = false
  let lastEntry = (if l.entries.len > 0: l.entries[^1].seq else: 0)
  stages.add driveStage(ledgerSubject, (if chainOk: "verified" else: "failed"),
                        $lastEntry)

  # ---- 6. the frozen observation ---------------------------------------
  var allVerified = chainOk
  for m in stages:
    if m.state != tsVerified: allVerified = false
  var extraGaps: seq[string] = @[]
  for g in result.reasoning.gaps:
    if g.startsWith("degraded-single-engine:") or
        g.startsWith("consensus-required:"):
      extraGaps.add g
  if result.reasoning.degraded:
    extraGaps.add "reasoning-degraded:single-engine"

  let traj = newTrajectory(TaskId(req.specId), combineSteps(stages),
                           evidenceOf(l))
  result.observation = observationDocument(result.spec, l, result.gate, traj,
                                           machineTasks(stages), allVerified,
                                           extraGaps)
  result.outcome = result.observation["overall"].getStr
  result.ledgerEntries = l.entries.len

  # ---- 7. reasons + gaps the interface may show -------------------------
  for b in result.gate.blockReasons():
    result.reasons.add "gate:" & b
  if result.reasoning.arbitration.reason.len > 0:
    result.reasons.add "arbitration:" & toStr(result.reasoning.arbitration.outcome) &
                       ":" & result.reasoning.arbitration.reason
  for g in result.spec.gaps: result.gaps.add g
  for g in result.spec.conflicts: result.gaps.add g
  for g in result.reasoning.gaps: result.gaps.add g
  for g in result.lang.notes:
    if g.startsWith("scoped-bounds") or g.startsWith("unit-mismatch:"):
      result.gaps.add g
  if req.mode == pmSynthesize:
    for g in result.synth.gaps: result.gaps.add g
  if req.mode == pmRepair:
    for g in result.repair.gaps: result.gaps.add g

  # ---- 8. a final, factual pipeline entry ------------------------------
  discard l.append(
    runId = RunId(req.requestId & "-outcome"), subject = subjectOf(req, "run"),
    kind = "pipeline.outcome", status = esCompleted, tool = "pipeline",
    toolVersion = PipelineVersion, envFingerprint = Digest(""),
    inputDigest = result.reasoning.digest,
    outputDigest = contentDigestJson(result.observation),
    exitCode = (if result.outcome == "verified": 0'i32 else: 1'i32),
    gaps = result.gaps, verdict = result.outcome)

proc observationSchema*(): string = "prometheus.observation/1"
