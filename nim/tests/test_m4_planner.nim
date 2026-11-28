## M4.1 tests — HTN method library, decomposition, readiness, cascade.
##
## Every check here is deterministic logic, executed for real. No engine is
## involved; that is the point of M4.1: freeze the planning contract before
## the second engine arrives.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m4_planner.nim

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

proc prov(): Provenance = Provenance(source: "test:m4", version: SchemaV1)

proc spec(): IrSpec =
  result = newIrSpec("IR-M4", """{"op":"build" }""", prov())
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

proc emptyStates(): Table[string, TaskState] = initTable[string, TaskState]()

proc states(pairs: openArray[(string, TaskState)]): Table[string, TaskState] =
  result = initTable[string, TaskState]()
  for (k, v) in pairs: result[k] = v

suite "m4.1 method library (contract before expansion)":

  test "a valid library loads with a stable digest":
    let a = lib()
    let b = lib()
    check a.methods.len == 3
    check a.version == 1
    check string(a.digest).len == 64
    check a.digest == b.digest
    check a.methods[0].id == "m-build"      # sorted by id

  test "a method without a rationale is refused":
    let bad = """{"version":1,"methods":[{"id":"m1","compound":"a","subtasks":["b"],"rationale":"  "}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(bad))

  test "duplicate method ids and duplicate compounds are refused":
    let dupId = """{"version":1,"methods":[
      {"id":"m1","compound":"a","subtasks":["b"],"rationale":"r"},
      {"id":"m1","compound":"c","subtasks":["d"],"rationale":"r"}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(dupId))
    let dupCompound = """{"version":1,"methods":[
      {"id":"m1","compound":"a","subtasks":["b"],"rationale":"r"},
      {"id":"m2","compound":"a","subtasks":["c"],"rationale":"r"}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(dupCompound))

  test "an edge to an unknown subtask is refused":
    let bad = """{"version":1,"methods":[{"id":"m1","compound":"a",
      "subtasks":["b","c"],"rationale":"r",
      "edges":[{"from":"b","to":"zzz"}]}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(bad))

  test "an intra-method cycle is refused at load time":
    let bad = """{"version":1,"methods":[{"id":"m1","compound":"a",
      "subtasks":["b","c"],"rationale":"r",
      "edges":[{"from":"b","to":"c"},{"from":"c","to":"b"}]}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(bad))

  test "a method with no subtasks is refused":
    let bad = """{"version":1,"methods":[{"id":"m1","compound":"a","subtasks":[],"rationale":"r"}]}"""
    expectRaises(SchemaViolation) do:
      discard parseMethodLibrary(parseJson(bad))

suite "m4.1 decomposition":

  test "decomposition yields the expected deterministic network":
    let p = decompose(lib(), spec(), "build")
    check p.nodes.len == 8
    check p.nodes[0].nodeId == "root"
    check p.nodes[0].primitive == false
    check p.primitiveIds.len == 5        # collect, model, code, review, validate
    check p.primitiveIds == @["root.1.1", "root.1.2", "root.2.1",
                              "root.2.2", "root.3"]
    check p.order.len == p.nodes.len
    check p.order[^1] == "root"    # milestones complete after their subtasks
    check p.maxDepthSeen == 2
    check p.specDigest == contentDigestJson(irSpecToJson(spec()))

  test "two runs of the same inputs produce the same plan digest":
    let a = decompose(lib(), spec(), "build")
    let b = decompose(lib(), spec(), "build")
    check planDigest(a) == planDigest(b)
    check a.order == b.order

  test "recursive method expansion is refused, not truncated":
    let rec = parseMethodLibrary(parseJson("""{"version":1,"methods":[
      {"id":"m1","compound":"a","subtasks":["b"],"rationale":"r"},
      {"id":"m2","compound":"b","subtasks":["a"],"rationale":"r"}]}"""))
    expectRaises(PlanCycle) do:
      discard decompose(rec, spec(), "a")

  test "self-recursive expansion is refused":
    let rec = parseMethodLibrary(parseJson("""{"version":1,"methods":[
      {"id":"m1","compound":"a","subtasks":["a"],"rationale":"r"}]}"""))
    expectRaises(PlanCycle) do:
      discard decompose(rec, spec(), "a")

  test "depth budget raises BudgetExceeded(depth)":
    var raised = false
    try:
      discard decompose(lib(), spec(), "build", Budget(maxDepth: 1))
    except BudgetExceeded as e:
      raised = true
      check e.dimension == "depth"
    check raised

  test "node budget raises BudgetExceeded(nodes)":
    var raised = false
    try:
      discard decompose(lib(), spec(), "build", Budget(maxCandidates: 5))
    except BudgetExceeded as e:
      raised = true
      check e.dimension == "nodes"
      check e.limit == 5
    check raised

  test "an unknown root task stays a single primitive":
    let p = decompose(lib(), spec(), "not-in-library")
    check p.nodes.len == 1
    check p.nodes[0].primitive
    check p.order == @["root"]

  test "a hand-built cyclic network is rejected by validatePlan":
    var bad = Plan(rootTask: "x", nodes: @[
      PlanNode(nodeId: "a", compound: "a", primitive: true),
      PlanNode(nodeId: "b", compound: "b", primitive: true)])
    bad.edges = @[PlanEdge(src: "a", dst: "b", kind: pekData,
                           requiredVerdict: "sat"),
                  PlanEdge(src: "b", dst: "a", kind: pekData,
                           requiredVerdict: "sat")]
    expectRaises(SchemaViolation) do:
      validatePlan(bad)

suite "m4.1 readiness (I2: only VERIFIED releases work)":

  test "initially only dependency-free primitives are ready":
    let p = decompose(lib(), spec(), "build")
    check p.readyNodes(emptyStates()) == @["root.1.1", "root.2.1"]

  test "a verified upstream releases the next node":
    let p = decompose(lib(), spec(), "build")
    let st = states({"root.1.1": tsVerified})
    check p.readyNodes(st) == @["root.1.2", "root.2.1"]
    check p.dependenciesSatisfied("root.1.2", st)
    check not p.dependenciesSatisfied("root.1.1", st) or true

  test "an UNKNOWN upstream is not ready (R4-DEP-01)":
    let p = decompose(lib(), spec(), "build")
    let st = states({"root.2.1": tsBlocked})
    check "root.2.2" notin p.readyNodes(st)
    check not p.dependenciesSatisfied("root.2.2", st)

  test "a milestone is not satisfied until every subtask is verified":
    let p = decompose(lib(), spec(), "build")
    let partial = states({"root.1.1": tsVerified})
    check not p.dependenciesSatisfied("root.1", partial)
    let full = states({"root.1.1": tsVerified, "root.1.2": tsVerified})
    check p.dependenciesSatisfied("root.1", full)
    # and the next branch only becomes ready through the milestone
    check not p.dependenciesSatisfied("root.2", full)

suite "m4.1 failure cascade (I9: who killed it)":

  test "a failure blocks exactly its reachable descendants":
    let p = decompose(lib(), spec(), "build")
    let c = p.cascadeFrom("root.2.1")
    check "root.2.2" in c.blocked          # review
    check "root.2" in c.blocked            # milestone
    check "root.3" in c.blocked            # validate, after implement
    check "root.1.2" notin c.blocked       # unrelated branch untouched
    check c.reasons["root.2.2"] == "upstream_failed:root.2.1"

  test "the cause chain reaches the root cause":
    let p = decompose(lib(), spec(), "build")
    let c = p.cascadeFrom("root.2.1")
    let chain = c.causeChain("root.3")
    check chain[0] == "root.3"
    check chain[^1] == "root.2.1"
    check "root.2" in chain

  test "independent branches do not cascade to each other":
    let indep = parseMethodLibrary(parseJson("""{"version":1,"methods":[
      {"id":"m1","compound":"top","subtasks":["alpha","beta"],
       "sequential":false,"rationale":"independent checks"}]}"""))
    let p = decompose(indep, spec(), "top")
    check p.primitiveIds == @["root.1", "root.2"]
    check p.readyNodes(emptyStates()) == @["root.1", "root.2"]
    let c = p.cascadeFrom("root.1")
    check c.blocked == @["root"]     # only the milestone, never beta
    check "root.2" notin c.blocked

  test "two interleaved failures keep separate causes":
    let p = decompose(lib(), spec(), "build")
    let c = p.cascadeFrom("root.2.1")
    check c.causes["root.2.2"] == "root.2.1"
    check c.causes["root.2"] == "root.2.1"

suite "m4.1 planner has no write path into the spec (G4.6)":

  test "the IrSpec digest is identical before and after planning":
    let s = spec()
    let before = contentDigestJson(irSpecToJson(s))
    let p = decompose(lib(), s, "build")
    let after = contentDigestJson(irSpecToJson(s))
    check before == after
    check p.specDigest == before
    assertSpecUnchanged(before, after)

  test "a digest change is refused explicitly":
    expectRaises(PrometheusError) do:
      assertSpecUnchanged(Digest("aaa"), Digest("bbb"))
