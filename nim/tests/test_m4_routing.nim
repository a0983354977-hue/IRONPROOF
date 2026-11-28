## M4 tests — routing table, cross-engine arbitration, structural linking.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m4_routing.nim

import std/[json, os, strutils, tables, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

const tableJson = """
{"rules":[
 {"ruleId":"r-constraint","appliesTo":"constraint","targetEngine":"z3",
  "rationale":"arithmetic bounds are SMT; z3 gives unsat cores","fallback":"other"},
 {"ruleId":"r-derivation","appliesTo":"derivation","targetEngine":"prolog",
  "rationale":"Horn-clause derivations are Prolog's home turf","fallback":"none"},
 {"ruleId":"r-precondition","appliesTo":"precondition","targetEngine":"prolog",
  "rationale":"HTN preconditions are Horn clauses","fallback":"none"}
]}
"""

proc table(): RoutingTable = parseRoutingTable(parseJson(tableJson))

suite "m4 routing table (G4.1)":
  test "a valid table freezes a digest":
    let a = table()
    let b = table()
    check a.rules.len == 3
    check string(a.digest).len == 64
    check a.digest == b.digest

  test "each subject kind routes to exactly one engine":
    let t = table()
    check t.route(rokConstraint, "c1").target == reZ3
    check t.route(rokDerivation, "d1").target == reProlog
    check t.route(rokPrecondition, "p1").target == reProlog
    check t.route(rokConstraint, "c1").crossCheck        # fallback=other
    check not t.route(rokDerivation, "d1").crossCheck

  test "a rule without a rationale is refused":
    let bad = """{"rules":[{"ruleId":"r1","appliesTo":"constraint",
      "targetEngine":"z3","rationale":" "}]}"""
    expectRaises(SchemaViolation) do:
      discard parseRoutingTable(parseJson(bad))

  test "two rules for the same subject kind are refused (ambiguous routing)":
    let bad = """{"rules":[
      {"ruleId":"r1","appliesTo":"constraint","targetEngine":"z3","rationale":"a"},
      {"ruleId":"r2","appliesTo":"constraint","targetEngine":"prolog","rationale":"b"}]}"""
    expectRaises(SchemaViolation) do:
      discard parseRoutingTable(parseJson(bad))

  test "an unknown engine is refused, never defaulted":
    let bad = """{"rules":[{"ruleId":"r1","appliesTo":"constraint",
      "targetEngine":"lean","rationale":"a"}]}"""
    expectRaises(SchemaViolation) do:
      discard parseRoutingTable(parseJson(bad))

  test "a missing rule returns ok=false instead of guessing an engine":
    let t = parseRoutingTable(parseJson("""{"rules":[
      {"ruleId":"r1","appliesTo":"derivation","targetEngine":"prolog","rationale":"a"}]}"""))
    let d = t.route(rokConstraint, "c1")
    check not d.ok
    check d.reason == "no-route-rule:constraint"

suite "m4 arbitration (G4.7: never pick a side)":

  test "two SATs agree and are advance evidence for the slice":
    let a = arbitrate(@[EngineConclusion(engine: "z3", verdict: "sat"),
                        EngineConclusion(engine: "prolog", verdict: "sat")])
    check a.outcome == aoAgreeSat
    check not a.blocking
    check isAdvanceEvidence(a)
    check a.fsmEvent == ekVerifyPass

  test "sat vs unsat is a blocking conflict":
    let a = arbitrate(@[EngineConclusion(engine: "z3", verdict: "sat"),
                        EngineConclusion(engine: "prolog", verdict: "unsat")])
    check a.outcome == aoConflict
    check a.blocking
    check not isAdvanceEvidence(a)
    check a.fsmEvent == ekBlock

  test "UNKNOWN anywhere blocks even when the other engine said sat":
    let a = arbitrate(@[EngineConclusion(engine: "z3", verdict: "sat"),
                        EngineConclusion(engine: "prolog", verdict: "unknown")])
    check a.outcome == aoUndetermined
    check a.blocking

  test "two UNSATs agree but must still block":
    let a = arbitrate(@[EngineConclusion(engine: "z3", verdict: "unsat"),
                        EngineConclusion(engine: "prolog", verdict: "unsat")])
    check a.outcome == aoAgreeUnsat
    check a.blocking
    check not isAdvanceEvidence(a)

  test "a single engine is not a cross-check":
    let a = arbitrate(@[EngineConclusion(engine: "z3", verdict: "sat")])
    check a.outcome == aoIncomplete
    check a.blocking

suite "m4 evidence linking (G4.5: exact ids, no fuzzy join)":

  test "exact constraint ids link":
    let r = linkEvidence(@["c1", "c2"], @[
      DerivedFact(factId: "f1", constraintId: "c1", term: "x > 5"),
      DerivedFact(factId: "f2", constraintId: "c2", term: "x < 3")])
    check r.linked.len == 2
    check r.unlinkedCore.len == 0
    check r.unlinkedFacts.len == 0

  test "c1 must never link to c10 (prefix matching is a bug, not a feature)":
    let r = linkEvidence(@["c10"], @[
      DerivedFact(factId: "f1", constraintId: "c1", term: "x > 5")])
    check r.linked.len == 0
    check r.unlinkedCore == @["c10"]
    check r.unlinkedFacts.len == 1
    check r.unlinkedFacts[0].startsWith("f1:no-core-constraint:c1")

  test "an unlinked core entry is reported, not ignored":
    let r = linkEvidence(@["c1", "c2"], @[
      DerivedFact(factId: "f1", constraintId: "c1", term: "x > 5")])
    check r.linked.len == 1
    check r.unlinkedCore == @["c2"]

  test "case differences are a mismatch, not a silent match":
    let r = linkEvidence(@["C1"], @[
      DerivedFact(factId: "f1", constraintId: "c1", term: "x > 5")])
    check r.linked.len == 0
    check r.unlinkedFacts.len == 1

# ---------------------------------------------------------------------------
# Real dual-engine arbitration: Z3 (constraint slices) + Prolog (derivations).
# These drive BOTH engines for real and feed their actual verdicts into
# `arbitrate`, so the hard gate is exercised with genuine conclusions rather
# than literals. Nothing is fabricated: if Prolog is absent the suite degrades
# to asserting the honest gap.
# ---------------------------------------------------------------------------

proc dprov(): Provenance = Provenance(source: "test:m4r", version: SchemaV1)

proc dConstraint(id, expr: string): Constraint =
  Constraint(id: id, expr: expr, strength: csHard, provenance: dprov())

let dualRoot = getCurrentDir() / "out" / "m4r"
let z3Driver = getCurrentDir() / "src" / "prometheus" / "engine_z3_driver.py"

## Host-specific Python interpreter for the z3 driver.
const pyExe =
  when defined(windows): "python" else: "python3"

proc z3Run(hard: seq[Constraint], tag: string): EngineRun =
  var reg = initTable[string, Constraint]()
  var ids: seq[string]
  for c in hard:
    reg[c.id] = c
    ids.add c.id
  var s = newIrSpec("IR-DUAL", """{"op":"dual"}""", dprov())
  s.inputs = @["x:Int"]
  s.outputs = @["result:Int"]
  s.hardConstraints = ids
  s.requirementIds = @[RequirementId("REQ-D")]
  let m = translateIrSpec(s, reg)
  doAssert m.ok
  runEngine(m, EngineConfig(runId: RunId("dual-" & tag), fsRoot: dualRoot,
    workdir: dualRoot / tag, pythonExe: pyExe, driverPath: z3Driver,
    timeoutMs: 20_000, rlimit: 0, memBytes: 0))

proc conclusion(engine: string, v: EngineVerdict): EngineConclusion =
  EngineConclusion(engine: engine, verdict: toStr(v))

suite "m4 dual-engine arbitration (z3 + prolog, real)":

  let probe = probeProlog(dualRoot, dualRoot / "probe")

  if probe.found:

    test "two real engines on their own slices agree on SAT":
      let z3 = z3Run(@[dConstraint("c1", "(> x 5)")], "agree")     # sat
      check z3.verdict == evSat
      let p = buildProgram("d-anc",
        @["parent(tom, bob).", "ancestor(X, Y) :- parent(X, Y)."],
        "ancestor(tom, X)")
      let pr = runProlog(p, PrologConfig(runId: RunId("dual-anc"),
        fsRoot: dualRoot, workdir: dualRoot / "dual-anc",
        exe: probe.exe, timeoutMs: 8_000))
      check pr.verdict == evSat
      let a = arbitrate(@[conclusion("z3", z3.verdict),
                          conclusion("prolog", pr.verdict)])
      check a.outcome == aoAgreeSat
      check not a.blocking
      check isAdvanceEvidence(a)

    test "a real sat slice vs a real closed-world unsat derivation conflicts":
      let z3 = z3Run(@[dConstraint("c1", "(> x 5)")], "conflict")   # sat
      check z3.verdict == evSat
      let p = buildProgram("d-none", @["parent(tom, bob)."], "parent(carl, Y)")
      let pr = runProlog(p, PrologConfig(runId: RunId("dual-none"),
        fsRoot: dualRoot, workdir: dualRoot / "dual-none",
        exe: probe.exe, timeoutMs: 8_000))
      check pr.verdict == evUnsat
      let a = arbitrate(@[conclusion("z3", z3.verdict),
                          conclusion("prolog", pr.verdict)])
      check a.outcome == aoConflict
      check a.blocking
      check not isAdvanceEvidence(a)

    test "a real unsat slice blocks both engines on their own slices":
      let z3 = z3Run(@[dConstraint("c1", "(> x 5)"),
                        dConstraint("c2", "(< x 3)")], "unsat")      # unsat
      check z3.verdict == evUnsat
      let p = buildProgram("d-n2", @["parent(tom, bob)."], "parent(carl, Y)")
      let pr = runProlog(p, PrologConfig(runId: RunId("dual-n2"),
        fsRoot: dualRoot, workdir: dualRoot / "dual-n2",
        exe: probe.exe, timeoutMs: 8_000))
      check pr.verdict == evUnsat
      let a = arbitrate(@[conclusion("z3", z3.verdict),
                          conclusion("prolog", pr.verdict)])
      check a.outcome == aoAgreeUnsat
      check a.blocking

    test "a real engine error blocks even when the other said sat":
      let z3 = z3Run(@[dConstraint("c1", "(> x 5)")], "err")        # sat
      check z3.verdict == evSat
      let p = buildProgram("d-err", @["p(a)."], "nope(X)")
      let pr = runProlog(p, PrologConfig(runId: RunId("dual-err"),
        fsRoot: dualRoot, workdir: dualRoot / "dual-err",
        exe: probe.exe, timeoutMs: 8_000))
      check pr.verdict == evError
      let a = arbitrate(@[conclusion("z3", z3.verdict),
                          conclusion("prolog", pr.verdict)])
      check a.outcome == aoUndetermined
      check a.blocking

  else:

    test "prolog absent: the dual-engine path stays honestly incomplete":
      check prologBlocker(probe).startsWith(PrologGapId)
