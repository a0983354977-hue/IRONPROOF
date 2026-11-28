## P5-B tests — multi-function / multi-module synthesis planning.
##
## Every candidate plan that claims CANDIDATE is compiled and differentially
## tested by the REAL sandbox (`runSynthLoop`), on both backends. Every abort
## case must ship ZERO files and a named reason; `validateArtifact` (the M6
## contract) is re-run on the aborted artifacts to prove there is no
## half-product.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p5_synth_plan.nim

import std/[os, strutils, unittest]
import ../src/prometheus/prometheus

const
  nimBin = when defined(windows): "nim.exe" else: "nim"
  nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
  pyExe = when defined(windows): "python" else: "python3"

let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir / "bin" / nimBin
let root = getCurrentDir() / "out" / "p5plan"

proc cfgFor(tag: string): SynthLoopConfig =
  SynthLoopConfig(
    runId: RunId("p5b-" & tag), baseRoot: root, label: tag,
    quarantineRoot: root / "quarantine",
    nimExe: nimExe, pythonExe: pyExe,
    compileTimeoutMs: 90_000, runTimeoutMs: 30_000,
    compileMemBytes: 0, compileCpuMs: 0,
    runMemBytes: 0, runCpuMs: 0, moduleMode: true)

proc u(id: string, params: seq[(string, string)], requires: seq[Expr],
       cons: seq[string], ir: seq[string]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: ir, constraints: cons,
            params: params, requires: requires)

proc coreModule(): ModulePlan =
  ModulePlan(moduleId: "modCore", imports: @[],
    units: @[
      u("coreLo", @[("x", "int")], @[binE(">=", varE("x"), intE(0))],
        @["c-lo"], @["ir-1"]),
      u("coreHi", @[("x", "int")], @[binE("<=", varE("x"), intE(100))],
        @["c-hi"], @["ir-2"])],
    domain: @[])

proc apiModule(): ModulePlan =
  ModulePlan(moduleId: "modApi", imports: @["modCore"],
    units: @[
      u("apiOk", @[("x", "int"), ("y", "int")],
        @[binE("<=", binE("+", varE("x"), varE("y")), intE(150))],
        @["c-api"], @["ir-3"])],
    domain: @[DomainBound(param: "y", lo: -50, hi: 50)])

proc goodPlan(target: SynthTarget): SynthPlan =
  SynthPlan(planId: "PLAN-1", target: target,
            modules: @[coreModule(), apiModule()], nodeBudget: 32)

proc abortPlan(target: SynthTarget, mods: seq[ModulePlan],
               budget = 32): SynthPlan =
  SynthPlan(planId: "PLAN-ABORT", target: target, modules: mods,
            nodeBudget: budget)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  openLedger(p)

suite "p5b planning — structure, ordering and precise aborts":

  test "a two-module plan renders in dependency order with imports":
    let plan = goodPlan(stNim)
    let built = buildPlan(plan)
    check built.outcome == poCandidate
    check built.moduleOrder == @["modCore", "modApi"]
    check built.artifact.files.len == 2
    check built.artifact.files[0].path == "modCore.nim"
    check built.artifact.files[1].path == "modApi.nim"
    let api = built.artifact.files[1].content
    check api.contains("import modCore")
    check api.contains("guard_modCore(x)")
    check api.contains("guard_apiOk")
    # auto boundary check from the declared domain
    check api.contains("y >= -50")
    check api.contains("y <= 50")
    # the contract carries the domain terms and ids
    let units = planToUnits(plan)
    check units.len == 2
    check units[1].constraints.contains("domain:y:[-50,50]")
    check units[1].requires.len == 5     # core lo/hi + api + two domain terms
    validateArtifact(built.artifact)

  test "every abort names its reason and ships zero files":
    # cycle
    let a = ModulePlan(moduleId: "modA", imports: @["modB"],
                       units: @[u("ua", @[("x", "int")],
                                  @[binE(">=", varE("x"), intE(0))],
                                  @["c1"], @["ir-1"])])
    let b = ModulePlan(moduleId: "modB", imports: @["modA"],
                       units: @[u("ub", @[("x", "int")],
                                  @[binE("<=", varE("x"), intE(1))],
                                  @["c2"], @["ir-2"])])
    let cyc = buildPlan(abortPlan(stNim, @[a, b]))
    check cyc.outcome == poAbortedCycle
    check cyc.artifact.files.len == 0
    check cyc.reason.contains("cycle")
    validateArtifact(cyc.artifact)

    # unknown import
    var unk = coreModule()
    unk.imports = @["modMissing"]
    let ur = buildPlan(abortPlan(stNim, @[unk]))
    check ur.outcome == poAbortedUnknownImport
    check ur.artifact.files.len == 0
    check ur.reason.contains("unknown import")
    validateArtifact(ur.artifact)

    # unbound unit (no constraints)
    let loose = ModulePlan(moduleId: "modLoose", imports: @[],
      units: @[u("looseUnit", @[("x", "int")],
                 @[binE(">=", varE("x"), intE(0))], @[], @["ir-1"])])
    let lr = buildPlan(abortPlan(stNim, @[loose]))
    check lr.outcome == poAbortedUnboundUnit
    check lr.artifact.files.len == 0
    validateArtifact(lr.artifact)

    # duplicate symbol
    let dr = buildPlan(abortPlan(stNim, @[coreModule(), coreModule()]))
    check dr.outcome == poAbortedDuplicate
    check dr.artifact.files.len == 0
    validateArtifact(dr.artifact)

    # type conflict on a shared parameter name
    let m1 = ModulePlan(moduleId: "modOne", imports: @[],
      units: @[u("one", @[("x", "int")],
                 @[binE(">=", varE("x"), intE(0))], @["c1"], @["ir-1"])])
    let m2 = ModulePlan(moduleId: "modTwo", imports: @[],
      units: @[u("two", @[("x", "string")], @[], @["c2"], @["ir-2"])])
    let tr = buildPlan(abortPlan(stNim, @[m1, m2]))
    check tr.outcome == poAbortedTypeConflict
    check tr.artifact.files.len == 0
    validateArtifact(tr.artifact)

    # budget
    let br = buildPlan(abortPlan(stNim, @[coreModule(), apiModule()], 1))
    check br.outcome == poAbortedBudget
    check br.artifact.files.len == 0
    check br.artifact.searchStats.hitLimit
    validateArtifact(br.artifact)

    # empty plan
    let er = buildPlan(abortPlan(stNim, @[]))
    check er.outcome == poAbortedNoUnits
    check er.artifact.files.len == 0
    validateArtifact(er.artifact)

suite "p5b real toolchain — multi-module plans compile and differentially pass":

  test "nim: two modules with a real import compile and pass the harness":
    echo "P5B-NIM"
    let plan = goodPlan(stNim)
    let built = buildPlan(plan)
    check built.outcome == poCandidate
    let units = planToUnits(plan)
    let r = runSynthLoop(built.artifact, units, cfgFor("nim"))
    check r.outcome == sloVerified
    check r.accepted
    check r.casesRun > 0
    check r.casesPassed == r.casesRun
    check not r.quarantine.quarantined
    check r.steps.len == 2
    check r.steps[0].exitCode == 0

  test "nim: the ledger gate opens only for the verified multi-module product":
    echo "P5B-LEDGER"
    let plan = goodPlan(stNim)
    let built = buildPlan(plan)
    let units = planToUnits(plan)
    let r = runSynthLoop(built.artifact, units, cfgFor("ledger"))
    check r.outcome == sloVerified
    let subject = "synth:" & built.artifact.artifactId
    var l = freshLedger("ledger")
    appendSynthLoopEvidence(l, subject, r)
    check l.verify() == l.entries.len
    check synthLoopGatePasses(l, subject)
    check synthLoopCanMarkVerified(l, subject)

  test "python: the same plan shape compiles and passes on the other backend":
    echo "P5B-PY"
    let plan = goodPlan(stPython)
    let built = buildPlan(plan)
    check built.outcome == poCandidate
    let api = built.artifact.files[1].content
    check api.contains("import modCore")
    check api.contains("modCore.guard_modCore(x)")
    let r = runSynthLoop(built.artifact, planToUnits(plan), cfgFor("py"))
    check r.outcome == sloVerified
    check r.accepted
    check r.casesRun > 0
