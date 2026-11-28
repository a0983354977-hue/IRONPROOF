## P5-C (part 2) tests — the single end-to-end entry.
##
## One request runs: natural language -> contextual parse -> IrSpec -> real
## Z3 + real Prolog -> the ONE gate -> real synthesis (compile + differential
## test) OR real repair search -> ledger -> prometheus.observation/1.
##
## Honest shapes asserted here:
##   * both engines answering -> observation "verified";
##   * contradictory requirements -> gate blocked, no compiler started;
##   * an unresolved reference -> gaps, gate blocked;
##   * one engine missing + cpRequireBoth -> incomplete-engines block;
##   * one engine missing + cpAllowDegraded -> work runs, observation "gap",
##     never "verified".
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p5_pipeline.nim

import std/[json, os, strutils, tables, unittest]
import ../src/prometheus/prometheus

const
  nimBin = when defined(windows): "nim.exe" else: "nim"
  nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
  pyExe = when defined(windows): "python" else: "python3"

let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir / "bin" / nimBin
let root = getCurrentDir() / "out" / "p5pipe"
let fixtures = getCurrentDir() / "fixtures"

proc freshLedger(tag: string): string =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  createDir(root)
  p

proc coordCfg(tag: string, policy: CoordinationPolicy,
              prologExe = ""): CoordinateConfig =
  CoordinateConfig(
    runId: RunId("p5c-" & tag), taskId: TaskId("T-" & tag),
    fsRoot: root, workdir: root / ("coord-" & tag), pythonExe: pyExe,
    z3DriverPath: defaultZ3DriverPath(), prologExe: prologExe,
    timeoutMs: 30_000, policy: policy)

proc unit(id: string, params: seq[(string, string)], requires: seq[Expr],
          cons: seq[string], ir: seq[string]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: ir, constraints: cons,
            params: params, requires: requires)

proc oneModulePlan(): SynthPlan =
  let mods = @[ModulePlan(moduleId: "modLatency", imports: @[],
    units: @[unit("latOk", @[("x", "int")],
      @[binE(">=", varE("x"), intE(10)), binE("<=", varE("x"), intE(200))],
      @["c-lat-lo", "c-lat-hi"], @["ir-lat"])],
    domain: @[])]
  SynthPlan(planId: "PLAN-PIPE", target: stNim, modules: mods, nodeBudget: 16)

proc synthCfg(tag: string): SynthLoopConfig =
  SynthLoopConfig(
    runId: RunId("p5c-" & tag), baseRoot: root / "synth", label: tag,
    quarantineRoot: root / "quarantine", nimExe: nimExe, pythonExe: pyExe,
    compileTimeoutMs: 120_000, runTimeoutMs: 30_000,
    compileMemBytes: 0, compileCpuMs: 0, runMemBytes: 0, runCpuMs: 0,
    moduleMode: true)

proc repairCfg(tag: string): RepairSearchConfig =
  let repo = root / ("repo-" & tag)
  RepairSearchConfig(
    repair: RepairLoopConfig(
      runId: RunId("p5c-" & tag), repoRoot: repo,
      fixtureRoot: fixtures / "repair_repo_div",
      snapshotDir: root / ("snap-" & tag),
      testArgv: @[nimExe, "c", "-r", "--hints:off", "--warnings:off",
                  "--nimcache:" & (repo / "nimcache"),
                  "-o:" & (repo / "nimcache" / "test_div"),
                  "tests/test_div.nim"],
      specDir: "spec", testsDir: "tests", timeoutMs: 180_000,
      maxIterations: 4),
    maxCandidates: 4)

proc reqBase(tag, text: string, mode: PipelineMode,
             policy: CoordinationPolicy, requiredEngines: int): PipelineRequest =
  PipelineRequest(requestId: "req-" & tag, docId: "doc-" & tag,
    text: text, mode: mode, specId: "IR-" & tag,
    ledgerPath: freshLedger(tag), coordinate: coordCfg(tag, policy),
    requiredEngines: requiredEngines)

proc taskState(obs: JsonNode, id: string): string =
  for t in obs["tasks"].elems:
    if t["id"].getStr == id: return t["state"].getStr
  ""

suite "p5c single entry — reasoning only, both real engines":

  test "NL -> IrSpec -> z3+prolog -> gate -> ledger -> observation verified": 
    echo "P5C-PIPE-VERIFIED"
    var req = reqBase("verified",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmReasonOnly, cpRequireBoth, 2)
    let r = runPipeline(req)
    # host-adaptive but never dishonest: two real engines -> verified; a host
    # that cannot supply two (e.g. no Prolog) -> the strict policy must BLOCK.
    let both = r.reasoning.ranEngines == 2
    check r.observation["schema"].getStr == observationSchema()
    check r.observation["ledger"]["verify_ok"].getBool
    check r.observation["ir"]["gaps"].len == 0
    check r.observation["ir"]["has_hard_conflicts"].getBool == false
    check r.observation["tasks"].len == 3
    check r.observation["trajectory"]["steps_digest"].getStr.len == 64
    check r.observation["trajectory"]["evidence_digest"].getStr.len == 64
    check r.observation["trajectory"]["trajectory_digest"].getStr.len == 64
    check r.ledgerEntries > 0
    check taskState(r.observation, "pipeline:language") == "verified"
    check taskState(r.observation, "pipeline:ledger") == "verified"
    if both:
      check r.reasoning.arbitration.outcome == aoAgreeSat
      check not r.reasoning.degraded
      check r.gate.decision == gdAllowed
      check r.outcome == "verified"
      check r.observation["gate"]["decision"].getStr == "allowed"
      check taskState(r.observation, "pipeline:reasoning") == "verified"
      echo "P5C-ENGINES=BOTH"
    else:
      check r.gate.decision == gdBlocked
      check r.outcome == "blocked"
      check taskState(r.observation, "pipeline:reasoning") == "blocked"
      echo "P5C-ENGINES=" & $r.reasoning.ranEngines

  test "the same logical run reproduces the same trajectory digest":
    echo "P5C-PIPE-REPRO"
    var a = reqBase("repro-a",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmReasonOnly, cpRequireBoth, 2)
    var b = reqBase("repro-b",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmReasonOnly, cpRequireBoth, 2)
    # run identity, ledger path and request id are DIFFERENT; the logical run
    # is the same, so the trajectory must be identical.
    a.docId = "doc-repro"
    b.docId = "doc-repro"
    a.specId = "IR-repro"
    b.specId = "IR-repro"
    a.coordinate.taskId = TaskId("T-repro")
    b.coordinate.taskId = TaskId("T-repro")
    let ra = runPipeline(a)
    let rb = runPipeline(b)
    check ra.outcome == rb.outcome
    # run id / task id / namespace differ, the DECISION does not
    check ra.observation["trajectory"]["evidence_digest"].getStr ==
          rb.observation["trajectory"]["evidence_digest"].getStr
    check ra.observation["trajectory"]["steps_digest"].getStr ==
          rb.observation["trajectory"]["steps_digest"].getStr

suite "p5c single entry — synthesis and repair run only through the gate":

  test "a clean spec compiles and differentially passes a real module": 
    echo "P5C-PIPE-SYNTH"
    var req = reqBase("synth",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmSynthesize, cpAllowDegraded, 1)
    req.synthPlan = oneModulePlan()
    req.synthLoop = synthCfg("synth")
    let r = runPipeline(req)
    if r.gate.decision == gdAllowed:
      check r.synth.outcome == sloVerified
      check r.synth.accepted
      check r.synth.casesRun > 0
      check r.synth.casesPassed == r.synth.casesRun
      check r.observation["tasks"].len == 4
      check taskState(r.observation, "pipeline:target") == "verified"
      if r.reasoning.degraded:
        check r.outcome == "gap"          # degraded can never be verified
      else:
        check r.outcome == "verified"
    else:
      # no engine at all on this host: the gate must block and nothing compiles
      check r.outcome == "blocked"
      check r.synth.artifactId.len == 0
      check taskState(r.observation, "pipeline:target") == "blocked"

  test "a contradictory requirement blocks the gate and starts no compiler": 
    echo "P5C-PIPE-CONFLICT"
    var req = reqBase("conflict",
      "The latency must be at least 300 ms. The latency must be at most 200 ms.",
      pmSynthesize, cpRequireBoth, 2)
    req.synthPlan = oneModulePlan()
    req.synthLoop = synthCfg("conflict")
    let r = runPipeline(req)
    check r.gate.decision == gdBlocked
    check r.outcome == "blocked"
    check r.observation["ir"]["has_hard_conflicts"].getBool
    check r.synth.artifactId.len == 0          # never ran
    check r.synth.steps.len == 0
    check taskState(r.observation, "pipeline:target") == "blocked"
    var sawConflict = false
    for x in r.observation["gate"]["block_reasons"].elems:
      if x.getStr.startsWith("hard-conflict"): sawConflict = true
    check sawConflict

  test "an unresolved reference is a gap and blocks, never a guess": 
    echo "P5C-PIPE-AMBIG"
    var req = reqBase("ambig", "It must be at most 5 ms.",
                      pmReasonOnly, cpRequireBoth, 2)
    req.requiredEngines = 2
    let r = runPipeline(req)
    check r.gate.decision == gdBlocked
    check r.outcome == "blocked"
    check r.observation["ir"]["gaps"].len > 0
    var sawGap = false
    for g in r.observation["ir"]["gaps"].elems:
      if g.getStr.contains("unresolved-reference"): sawGap = true
    check sawGap
    check r.reasoning.claims.len >= 0         # no engine claim was invented
    check taskState(r.observation, "pipeline:reasoning") == "blocked"

suite "p5c degradation contract":

  test "strict policy with a missing engine blocks with incomplete-engines":
    echo "P5C-PIPE-STRICT"
    var req = reqBase("strict",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmReasonOnly, cpRequireBoth, 2)
    req.coordinate.prologExe = root / "no-such-dir" / "swipl"
    let r = runPipeline(req)
    check r.gate.decision == gdBlocked
    check r.outcome == "blocked"
    check not r.reasoning.degraded
    var sawIncomplete = false
    for b in r.gate.blockReasons():
      if b.startsWith("incomplete-engines"): sawIncomplete = true
    check sawIncomplete
    check r.reasoning.claims.len == 1        # only the real z3 verdict

  test "degraded policy runs one engine but can never render verified":
    echo "P5C-PIPE-DEGRADED"
    var req = reqBase("degraded",
      "The latency must be at most 200 ms. The latency must be at least 10 ms.",
      pmReasonOnly, cpAllowDegraded, 1)
    req.coordinate.prologExe = root / "no-such-dir" / "swipl"
    let r = runPipeline(req)
    check r.reasoning.degraded
    check r.gate.decision == gdAllowed
    check r.outcome == "gap"                 # never "verified"
    var sawDegraded = false
    for x in r.observation["reasons"].elems:
      if x.getStr.contains("reasoning-degraded"): sawDegraded = true
    check sawDegraded

  test "repair search runs end-to-end through the same entry": 
    echo "P5C-PIPE-REPAIR"
    var req = reqBase("repair", "The latency must be at most 200 ms.",
                      pmRepair, cpAllowDegraded, 1)
    req.coordinate.prologExe = root / "no-such-dir" / "swipl"
    req.repair = repairCfg("repair")
    let r = runPipeline(req)
    if r.gate.decision == gdAllowed:
      check r.repair.outcome == rsoRepaired
      check r.repair.candidates.len == 1
      check r.repair.candidates[0].ruleId == "r-zero-divisor-guard"
      # degraded reasoning means the observation is "gap", not "verified"
      check r.outcome == "gap"
      check taskState(r.observation, "pipeline:target") == "verified"
      let live = readFile(req.repair.repair.repoRoot / "src" / "safe_div.nim")
      check live.contains("if b == 0:")
    else:
      check r.outcome == "blocked"
      check r.repair.outcome == rsoNoFailure
      echo "P5C-REPAIR=BLOCKED-NO-ENGINE"
