## M11 tests — Phase 3 · Step 2: HTN task graph ↔ scheduler/FSM causal closure.
##
## Every check is deterministic logic executed for real; no engine is involved.
## The point of Step 2 is the CAUSAL MAIN LINE: the planner produces structure,
## the scheduler owns readiness and terminal cascade, the FSM owns transitions,
## and orchestrator.nim is the only layer allowed to move a node between them.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m11_orchestrator.nim

import std/[json, sets, strutils, tables, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

proc prov(): Provenance = Provenance(source: "test:m11", version: SchemaV1)

proc spec(): IrSpec =
  result = newIrSpec("IR-M11", """{"op":"build" }""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["y:Int"]
  result.requirementIds = @[RequirementId("REQ-1")]

const libJson = """
{"version":1,"methods":[
 {"id":"m-build","compound":"build","subtasks":["design","implement","validate"],
  "edges":[{"from":"design","to":"implement","kind":"data"}],
  "sequential":true,"rationale":"build pipeline","engine":"none"},
 {"id":"m-implement","compound":"implement","subtasks":["code","review"],
  "edges":[{"from":"code","to":"review","kind":"precondition"}],
  "sequential":true,"rationale":"code before review","engine":"none"},
 {"id":"m-design","compound":"design","subtasks":["collect","model"],
  "sequential":true,"rationale":"collect then model","engine":"none"}
]}
"""

proc lib(): MethodLibrary = parseMethodLibrary(parseJson(libJson))

proc st(o: Orchestrator, id: string): TaskState = o.sched.machines[id].state

proc verifyNode(o: var Orchestrator, id: string, att: string) =
  ## Real FSM steps with a real attestation, then an explicit terminal outcome.
  o.applyPrimitive(id, ekStart)
  o.applyPrimitive(id, ekSuspend)
  o.applyPrimitive(id, ekVerifyPass, newJNull(), att)
  o.onTerminal(id, true)

proc buildOrch(): Orchestrator =
  newOrchestrator(decompose(lib(), spec(), "build"))

suite "m11 materialize (plan -> schedulable graph)":

  test "one machine per plan node with a deduped dependency DAG":
    let p = decompose(lib(), spec(), "build")
    let o = newOrchestrator(p)
    check o.sched.machines.len == p.nodes.len
    check o.sched.machines.len == 8
    check o.isMilestone("root")
    check o.isMilestone("root.1")
    check o.isMilestone("root.2")
    check not o.isMilestone("root.3")        # validate is a primitive leaf
    var seen = initHashSet[string]()
    for e in o.sched.edges:
      let k = string(e.src) & "\x1f" & string(e.dst)
      check k notin seen                    # typed duplicates are collapsed
      seen.incl k
    check planDigest(o.plan) == planDigest(p)
    echo "HTN-MATERIALIZE"

  test "construction releases nothing (nothing runs before the gate)":
    let o = buildOrch()
    for _, m in o.sched.machines:
      check m.state == tsPlanned
    check o.milestone.len == 3

  test "a cyclic plan is refused before any scheduler exists":
    var bad = Plan(rootTask: "x", nodes: @[
      PlanNode(nodeId: "a", compound: "a", primitive: true),
      PlanNode(nodeId: "b", compound: "b", primitive: true)])
    bad.edges = @[PlanEdge(src: "a", dst: "b", kind: pekData, requiredVerdict: "sat"),
                  PlanEdge(src: "b", dst: "a", kind: pekData, requiredVerdict: "sat")]
    expectRaises(SchemaViolation) do:
      discard newOrchestrator(bad)

suite "m11 single causal main line (R2 / R5)":

  test "releaseReady releases only dependency-free primitives (R2)":
    var o = buildOrch()
    o.releaseReady()
    check o.st("root.1.1") == tsReady
    check o.st("root.2.1") == tsReady
    check o.st("root.1.2") == tsPlanned
    check o.st("root.2.2") == tsPlanned
    check o.st("root.3") == tsPlanned
    check o.st("root.1") == tsPlanned       # milestone not released yet
    check o.st("root") == tsPlanned
    echo "HTN-GATE"

  test "a caller cannot release ahead of the dependency gate (R2)":
    var o = buildOrch()
    o.releaseReady()
    expectRaises(GuardDenied) do:
      o.applyPrimitive("root.1.2", ekRelease)     # direct release refused
    expectRaises(IllegalTransition) do:
      o.applyPrimitive("root.1.2", ekStart)        # planned node cannot start
    check o.st("root.1.2") == tsPlanned
    check o.st("root.3") == tsPlanned

  test "a milestone cannot be hand-driven (R5)":
    var o = buildOrch()
    expectRaises(GuardDenied) do:
      o.applyPrimitive("root.1", ekStart)
    expectRaises(GuardDenied) do:
      o.applyPrimitive("root", ekVerifyPass, newJNull(), "deadbeef")

suite "m11 budget overrun aborts the whole expansion (R6)":

  test "a depth overrun raises BudgetExceeded(depth), no partial graph":
    var raised = false
    try:
      discard planAndBuild(lib(), spec(), "build", Budget(maxDepth: 1))
    except BudgetExceeded as e:
      raised = true
      check e.dimension == "depth"
    check raised
    echo "HTN-BUDGET"

  test "a node overrun raises BudgetExceeded(nodes), no partial graph":
    var raised = false
    try:
      discard planAndBuild(lib(), spec(), "build", Budget(maxCandidates: 5))
    except BudgetExceeded as e:
      raised = true
      check e.dimension == "nodes"
      check e.limit == 5
    check raised

  test "planAndBuild matches decompose + materialize":
    let a = planAndBuild(lib(), spec(), "build")
    let b = newOrchestrator(decompose(lib(), spec(), "build"))
    check planDigest(a.plan) == planDigest(b.plan)
    check a.sched.machines.len == b.sched.machines.len

suite "m11 failure is not completion (R3)":

  test "a failed task is not terminal and never releases dependents (R3)":
    var o = buildOrch()
    o.releaseReady()
    o.applyPrimitive("root.2.1", ekStart)
    o.applyPrimitive("root.2.1", ekFail)
    check o.st("root.2.1") == tsFailed
    check not o.st("root.2.1").isTerminal
    # no cascade, and nothing downstream moved — a failed upstream is not "done"
    o.releaseReady()
    discard o.advanceMilestones()
    check o.st("root.2.2") == tsPlanned
    check o.st("root.2") == tsPlanned
    check o.st("root") == tsPlanned
    check not o.sched.wasInvalidated(TaskId("root.2.2"))
    echo "HTN-FAILED"

  test "retry (ekRetry) reopens the task without faking completion (R3)":
    var o = buildOrch()
    o.releaseReady()
    o.applyPrimitive("root.2.1", ekStart)
    o.applyPrimitive("root.2.1", ekFail)
    o.applyPrimitive("root.2.1", ekRetry)         # failed -> ready
    check o.st("root.2.1") == tsReady
    check o.st("root.2.1") != tsVerified
    o.releaseReady()
    check o.st("root.2.2") == tsPlanned           # downstream still blocked
    # now genuinely finish it
    o.applyPrimitive("root.2.1", ekStart)
    o.applyPrimitive("root.2.1", ekSuspend)
    o.applyPrimitive("root.2.1", ekVerifyPass, newJNull(), "ev:root.2.1")
    o.onTerminal("root.2.1", true)
    check o.st("root.2.2") == tsReady
    echo "HTN-RETRY"

suite "m11 explicit terminal cascade (R4)":

  test "an unsuccessful terminal cascades with an auditable cause (R4)":
    var o = buildOrch()
    o.releaseReady()
    o.applyPrimitive("root.2.1", ekStart)
    o.applyPrimitive("root.2.1", ekFail)
    check not o.sched.wasInvalidated(TaskId("root.2.2"))   # no cascade before terminal
    o.onTerminal("root.2.1", false)
    check o.st("root.2.1") == tsAborted
    for dep in ["root.2.2", "root.2", "root.3", "root"]:
      check o.st(dep) == tsAborted
      check o.sched.wasInvalidated(TaskId(dep))
    check o.st("root.1") in {tsPlanned, tsReady}
    check o.st("root.1.2") == tsPlanned
    check not o.sched.wasInvalidated(TaskId("root.1.2"))   # other branch intact
    var found = false
    for inv in o.sched.invalidations:
      if inv.taskId == TaskId("root.2.2"):
        found = true
        check inv.cause == TaskId("root.2.1")
        check inv.reason == "upstream_failed:root.2.1"
    check found
    echo "HTN-CASCADE"

  test "onTerminal(id, true) requires a verified task (R4)":
    var o = buildOrch()
    o.releaseReady()
    expectRaises(GuardDenied) do:
      o.onTerminal("root.1.1", true)          # still tsReady, not verified
    expectRaises(GuardDenied) do:
      o.onTerminal("root.1.1", false)         # neither may a live task be ended twice illegally
    check o.st("root.1.1") == tsReady

suite "m11 milestone structural closure (R5)":

  test "a milestone closes only when every input is verified (R5)":
    var o = buildOrch()
    o.releaseReady()
    o.applyPrimitive("root.1.1", ekStart)
    o.applyPrimitive("root.1.1", ekSuspend)
    o.applyPrimitive("root.1.1", ekVerifyPass, newJNull(), "ev:r11")
    o.onTerminal("root.1.1", true)
    discard o.advanceMilestones()
    check o.st("root.1") != tsVerified
    check o.st("root.1.2") == tsReady        # released by the verified sibling
    o.applyPrimitive("root.1.2", ekStart)
    o.applyPrimitive("root.1.2", ekSuspend)
    o.applyPrimitive("root.1.2", ekVerifyPass, newJNull(), "ev:r12")
    o.onTerminal("root.1.2", true)
    check o.st("root.1") == tsVerified
    var att = ""
    for rec in o.sched.machines["root.1"].log:
      if rec.kind == ekVerifyPass:
        att = parseJson(rec.payloadJson)["attestation"].getStr
    check att.len == 64                      # structural digest, not a placeholder
    echo "HTN-MILESTONE"

  test "a full run closes the top milestone last":
    var o = buildOrch()
    o.releaseReady()
    verifyNode(o, "root.1.1", "ev:r11")
    verifyNode(o, "root.1.2", "ev:r12")
    check o.st("root.1") == tsVerified
    verifyNode(o, "root.2.1", "ev:r21")
    verifyNode(o, "root.2.2", "ev:r22")
    check o.st("root.2") == tsVerified
    check o.st("root.3") == tsReady
    verifyNode(o, "root.3", "ev:r3")
    check o.st("root") == tsVerified
    for _, m in o.sched.machines:
      check m.state == tsVerified

suite "m11 determinism & plan immutability (R1)":

  test "the plan digest is identical before and after orchestration (R1)":
    let p = decompose(lib(), spec(), "build")
    let before = planDigest(p)
    var o = newOrchestrator(p)
    o.releaseReady()
    verifyNode(o, "root.1.1", "ev:r11")
    verifyNode(o, "root.1.2", "ev:r12")
    verifyNode(o, "root.2.1", "ev:r21")
    verifyNode(o, "root.2.2", "ev:r22")
    verifyNode(o, "root.3", "ev:r3")
    let after = planDigest(o.plan)
    check before == after
    assertPlanUnchanged(before, after)

  test "the same plan and event script yield identical logs (determinism)":
    proc script(): Orchestrator =
      result = buildOrch()
      result.releaseReady()
      verifyNode(result, "root.1.1", "ev:r11")
      verifyNode(result, "root.1.2", "ev:r12")
      verifyNode(result, "root.2.1", "ev:r21")
      verifyNode(result, "root.2.2", "ev:r22")
      verifyNode(result, "root.3", "ev:r3")
    let a = script()
    let b = script()
    for key in a.sched.machines.keys:
      check a.st(key) == b.st(key)
      check a.sched.machines[key].log.len == b.sched.machines[key].log.len
      check a.sched.machines[key].headHash == b.sched.machines[key].headHash
      check a.sched.machines[key].verifyLogChain
    echo "HTN-DETERMINISM"
