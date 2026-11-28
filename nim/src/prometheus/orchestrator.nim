## Phase 3 · Step 2 — HTN task graph ↔ scheduler/FSM causal closure.
##
## The orchestrator is the SINGLE coordination layer binding three things
## into ONE causal main line:
##   * planner.nim   — the HTN plan: hierarchy, dependency edges, milestones
##   * scheduler.nim — dependency-gated readiness & terminal cascade
##   * fsm.nim       — the only legal state transitions (per-node event log)
##
## Either extreme is unsound and both are refused here:
##   * letting the planner set task states -> structure skips causality;
##   * letting each task advance itself    -> work runs ahead of its deps.
##
## Rules (each has a counter-example in test_m11_orchestrator.nim):
##   R1  The planner NEVER changes a task state. The orchestrator only reads
##       the plan; `assertPlanUnchanged` machine-checks the plan digest.
##   R2  READY is released SOLELY by the scheduler's dependency gate (every
##       predecessor tsVerified). A caller cannot ekRelease a task directly.
##   R3  tsFailed is NOT terminal by default. It is retryable (ekRetry ->
##       ready) and never satisfies a downstream dependency: only tsVerified
##       releases work, so a merely-failed upstream can never be mistaken for
##       "done" by a dependent.
##   R4  A terminal outcome is declared EXPLICITLY via onTerminal(id, ok).
##       ok=false cascades through the scheduler so every transitive dependent
##       is aborted with an auditable cause; ok=true re-evaluates readiness.
##   R5  A milestone (compound) node is verified STRUCTURALLY: it is released
##       by the dependency gate and closed iff every input is verified; its
##       attestation is the digest of the verified input set. A caller may not
##       hand-verify a milestone.
##   R6  A budget/depth/node overrun aborts the WHOLE expansion with a reason
##       (BudgetExceeded) — no partially-expanded subtree is ever materialized
##       into a schedulable graph.
##
## Honest limit: the orchestrator proves the causal ORDER is sound; it does
## not prove the HTN decomposition is the right one (GAP-002), and it runs no
## engine — primitives advance only with a caller-supplied real attestation.

import std/[algorithm, json, sets, tables]
import ./core
import ./codec
import ./ir
import ./fsm
import ./planner
import ./scheduler

type
  GuardDenied* = object of PrometheusError
    reason*: string

  Orchestrator* = object
    plan*: Plan
    sched*: Scheduler
    milestone*: HashSet[string]

proc deny(reason: string): ref GuardDenied =
  result = newException(GuardDenied, reason)
  result.reason = reason

# ---------------------------------------------------------------------------
# Materialization: Plan -> schedulable graph
# ---------------------------------------------------------------------------

proc depEdgesOf*(p: Plan): seq[DepEdge] =
  ## One scheduling dependency per DISTINCT (src,dst) plan-edge pair; a
  ## precondition edge marks the pair as control, otherwise data. Collapsing
  ## typed duplicates keeps the dependency gate exact and the edge set small.
  var idx = initTable[string, int]()
  for e in p.edges:
    let key = e.src & "\x1f" & e.dst
    if key notin idx:
      idx[key] = result.len
      result.add DepEdge(src: TaskId(e.src), dst: TaskId(e.dst),
                         kind: (if e.kind == pekPrecondition: dkControl
                                else: dkData))
    elif e.kind == pekPrecondition:
      result[idx[key]].kind = dkControl

proc newOrchestrator*(plan: Plan): Orchestrator =
  ## Materialize a plan into a schedulable graph. A malformed or cyclic plan
  ## is refused BEFORE any machine exists (validatePlan).
  validatePlan(plan)
  result.plan = plan
  result.sched = newScheduler(depEdgesOf(plan))
  for n in plan.nodes:
    result.sched.addTask(newMachine(TaskId(n.nodeId)))
    if not n.primitive:
      result.milestone.incl n.nodeId

proc planAndBuild*(lib: MethodLibrary, spec: IrSpec, root: string,
                   budget: Budget = Budget()): Orchestrator =
  ## decompose -> materialize in one step. A depth/node/budget overrun raises
  ## BudgetExceeded from decompose, so NO partially-expanded subtree ever
  ## reaches the scheduler (R6).
  newOrchestrator(decompose(lib, spec, root, budget))

proc isMilestone*(o: Orchestrator, id: string): bool =
  id in o.milestone

proc satisfiedInputs*(o: Orchestrator, id: string): seq[string] =
  ## The (sorted) predecessors of a node, i.e. everything that must be
  ## VERIFIED before it may be released.
  for p in o.sched.preds.getOrDefault(id): result.add p
  result.sort()

proc milestoneAttestation*(o: Orchestrator, id: string): string =
  ## Structural evidence for a milestone: a digest of the VERIFIED input set.
  ## Real and deterministic — not a placeholder.
  string(contentDigestJson(%*{"milestone": id,
                              "satisfied_inputs": o.satisfiedInputs(id)}))

# ---------------------------------------------------------------------------
# Readiness — the dependency gate is the ONLY release authority (R2)
# ---------------------------------------------------------------------------

proc releaseReady*(o: var Orchestrator) =
  o.sched.releaseReady()

proc advanceMilestones*(o: var Orchestrator): seq[string] =
  ## Close every milestone whose inputs are ALL verified, bottom-up to a
  ## fixpoint. A milestone is never hand-verified (R5): it is released by the
  ## dependency gate, then driven planned->ready->running->verifying->verified
  ## with a structural attestation. Returns the closed ids in plan order.
  var progressed = true
  while progressed:
    progressed = false
    o.sched.releaseReady()
    for n in o.plan.nodes:
      if n.primitive: continue
      let id = n.nodeId
      if id notin o.sched.machines: continue
      var m = o.sched.machines[id]
      if m.state notin {tsPlanned, tsReady}: continue
      if not o.sched.allPredsVerified(TaskId(id)): continue
      if m.state == tsPlanned:
        discard m.apply(ekRelease)
      discard m.apply(ekStart)
      discard m.apply(ekSuspend)
      discard m.apply(ekVerifyPass, newJNull(), o.milestoneAttestation(id))
      o.sched.machines[id] = m
      result.add id
      progressed = true
  o.sched.releaseReady()

# ---------------------------------------------------------------------------
# The only two ways a caller may move a task (single causal main line)
# ---------------------------------------------------------------------------

proc applyPrimitive*(o: var Orchestrator, id: string, kind: EventKind,
                     payload: JsonNode = newJNull(),
                     attestation: string = "") =
  ## The ONLY way a caller drives a PRIMITIVE node through its FSM. Refused:
  ##   * unknown task
  ##   * a milestone (it closes structurally, R5)
  ##   * ekRelease (release must come from the dependency gate, R2)
  if id notin o.sched.machines:
    raise deny("unknown task " & id)
  if o.isMilestone(id):
    raise deny("task " & id & " is a milestone; it closes structurally (R5)")
  if kind == ekRelease:
    raise deny("release of " & id & " must come from the dependency gate (R2)")
  var m = o.sched.machines[id]
  discard m.apply(kind, payload, attestation)
  o.sched.machines[id] = m

proc onTerminal*(o: var Orchestrator, id: string, succeeded: bool) =
  ## Declare a task's outcome EXPLICITLY (R4). tsFailed alone is not terminal
  ## (R3): the caller either retries the task or ends it here.
  ##   succeeded=true  -> require a VERIFIED task; re-evaluate readiness.
  ##   succeeded=false -> require an explicitly FAILED task; it becomes
  ##                      tsAborted and every dependent is cascade-invalidated
  ##                      with an auditable cause.
  if id notin o.sched.machines:
    raise deny("unknown task " & id)
  let st = o.sched.machines[id].state
  if succeeded:
    if st != tsVerified:
      raise deny("onTerminal(" & id & ", true) but state is " & toStr(st) &
                 " (a succeeded outcome requires tsVerified)")
    o.sched.onTerminal(TaskId(id), succeeded)
    discard o.advanceMilestones()
  else:
    if st != tsFailed:
      raise deny("onTerminal(" & id & ", false) requires tsFailed " &
                 "(retry it, or fail the running task first), got " & toStr(st))
    o.applyPrimitive(id, ekAbort)             # the explicit terminal state
    o.sched.onTerminal(TaskId(id), false)     # cascade to every dependent

# ---------------------------------------------------------------------------
# G4.6-analogue: the orchestrator has no write path into the plan
# ---------------------------------------------------------------------------

proc assertPlanUnchanged*(before, after: Digest) =
  ## Machine check that the plan digest entering and leaving orchestration is
  ## identical — the planner's structure is read-only here.
  if before != after:
    raise newException(PrometheusError,
      "orchestration changed the plan digest: " & string(before) &
      " -> " & string(after))
