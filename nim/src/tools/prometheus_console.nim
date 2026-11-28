## PROMETHEUS UI (direction 6) — the READ-ONLY snapshot exporter.
##
## This tool is the ONLY bridge between the frozen core and the interface. It
## runs the single end-to-end entry (`runPipeline`) and writes ONE snapshot
## whose `observation` field is the untouched `prometheus.observation/1`
## document. It never rewrites `overall`, never filters reasons, and never
## invents a verdict: everything else in the snapshot is labelled as a
## diagnostic that does not participate in the verdict.
##
## Usage (from the `nim/` directory):
##   nim c -r src/tools/prometheus_console.nim -- --text "..." --mode reason \
##       --policy default --out out/ui/latest.json
##
## Modes:  reason | synth | repair
## Policy: default | both | z3-only | prolog-only
##   * default/both  -> cpRequireBoth, 2 engines (gate blocks if one is absent)
##   * z3-only       -> Prolog is pointed at a nonexistent path, single-engine
##                      degradation is declared (cpAllowDegraded) and the
##                      observation can only be "gap", never "verified"
##   * prolog-only   -> the Z3 python is pointed at a nonexistent path, same
##                      declared degradation. A real single-engine run is not
##                      hidden; it is displayed as degraded.
##
## Honest notes:
##   * the snapshot carries `generated_at` so the interface can show staleness;
##   * ledger events are mirrored verbatim from the real ledger file;
##   * GAP-127..131 are copied from PROMETHEUS_BLUEPRINT.md v0.15 and carry
##     their `source` so nobody mistakes them for computed state.

import std/[json, os, strutils, times, tables]
import ../prometheus/prometheus

const
  UiSchema* = "prometheus.ui.snapshot/1"
  NimBin = when defined(windows): "nim.exe" else: "nim"
  NimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
  PyExe = when defined(windows): "python" else: "python3"

type
  CliOptions = object
    text, mode, policy, outPath, root: string

proc gapRegistry(): JsonNode =
  ## A verbatim mirror of the registered limits. `source` is explicit: these
  ## are NOT computed from the run, they are the standing honesty board.
  const entries = [
    ("GAP-127", "代名詞詞表有限，非通用回指解析",
     "只支援 it/its/they/their/其上限/其下限/其值；外部語料每例標來源文獻家族但仍由本專案轉錄，分數只描述該語料。"),
    ("GAP-128", "作用域界線僅為證據，不由閘門斷言",
     "exception／fallback／conditional 目前只投影為 csSoft 並顯示；不與預設分支比較，是否適用例外仍需上層規則或人工決定。"),
    ("GAP-129", "Prolog 協同只涵蓋整數區間合取",
     "非整數、混合算式、非 Int 排序、超出 ±1,000,000 宣告域一律具名拒絕；Z3 端仍受 M3 子集限制；雙引擎一致 SAT 不是正確性證明。"),
    ("GAP-130", "pipeline 階段鏈是線性四段",
     "語言／推理／目標／帳本，尚未在單一入口內做 HTN 扇出、平行目標或跨階段重試；P4-D orchestrator 路徑仍是獨立 HTN 閉環。"),
    ("GAP-131", "跨平台／跨宿主差異未封板",
     "Linux p4a 配額案例與 p4d（需 Prolog）為 BLOCKED/UNVERIFIED；macOS 完全未測；跨宿主 pipeline 軌跡因引擎可得性不同而語意不同，不宣稱逐位元相同。")]
  result = newJArray()
  for (id, title, detail) in entries:
    result.add %*{
      "id": id, "title": title, "detail": detail,
      "source": "PROMETHEUS_BLUEPRINT.md v0.15"}

proc parseArgs(): CliOptions =
  result.root = getCurrentDir()
  result.mode = "reason"
  result.policy = "default"
  result.outPath = result.root / "outs" / "ui" / "latest.json"
  result.text = "The latency must be at most 200 ms. " &
               "The latency must be at least 10 ms."
  var i = 0
  let args = commandLineParams()
  while i < args.len:
    let key = args[i]
    if i + 1 >= args.len: break
    let val = args[i + 1]
    case key
    of "--text": result.text = val
    of "--mode": result.mode = val
    of "--policy": result.policy = val
    of "--out": result.outPath = val
    of "--root": result.root = val
    else: discard
    i += 2

proc nimExe(root: string): string =
  root / ".." / "nim-toolchain" / NimVerDir / "bin" / NimBin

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
  SynthPlan(planId: "PLAN-UI", target: stNim, modules: mods, nodeBudget: 16)

proc ledgerEvents(path: string, limit = 400): JsonNode =
  ## Verbatim mirror of the real ledger. A broken chain is still mirrored (the
  ## observation's verify_ok is the authority on that, not this list).
  result = newJArray()
  if not fileExists(path):
    return
  try:
    let l = openLedger(path)
    let start = max(0, l.entries.len - limit)
    for i in start ..< l.entries.len:
      let e = l.entries[i]
      var gaps = newJArray()
      for g in e.gaps: gaps.add %g
      result.add %*{
        "seq": e.seq, "run_id": string(e.runId), "subject": e.subject,
        "kind": e.kind, "status": toStr(e.status), "verdict": e.verdict,
        "tool": e.tool, "tool_version": e.toolVersion,
        "input_digest": string(e.inputDigest),
        "output_digest": string(e.outputDigest),
        "exit_code": int(e.exitCode), "gaps": gaps}
  except CatchableError as err:
    result.add %*{"error": err.msg}

proc main() =
  let opts = parseArgs()
  let policy =
    case opts.policy
    of "z3-only", "prolog-only", "degraded", "allow-degraded": "allow-degraded"
    else: "require-both"
  let mode =
    case opts.mode
    of "synth", "synthesize": pmSynthesize
    of "repair": pmRepair
    else: pmReasonOnly

  createDir(opts.root / "outs" / "ui")
  let work = opts.root / "outs" / "ui"
  let ledgerPath = work / "ui.ledger.jsonl"

  # Each run owns a FRESH jail root. The executor takes an exclusive
  # `.prometheus/.lock` per workdir; reusing one directory makes a single
  # leftover lock look like `spawn_failed` forever. Separate roots keep the
  # evidence honest instead of poisoning the next run (the cumulative ledger
  # still lives in outs/ui so the UI can show the real chain).
  let runDir = work / "runs" /
    ("run-" & $getTime().toUnix & "-" & $getCurrentProcessId())
  createDir(runDir)

  var req = PipelineRequest(
    requestId: "ui-" & $getTime().toUnix,
    docId: "doc-ui",
    text: opts.text,
    mode: mode,
    specId: "IR-UI",
    ledgerPath: ledgerPath,
    requiredEngines: (if policy == "allow-degraded": 1 else: 2),
    coordinate: CoordinateConfig(
      runId: RunId("ui-" & $getTime().toUnix),
      taskId: TaskId("T-UI"),
      fsRoot: runDir,
      workdir: runDir / "coord",
      pythonExe: PyExe,
      z3DriverPath: defaultZ3DriverPath(),
      prologExe: "",
      timeoutMs: 30_000,
      policy: (if policy == "allow-degraded": cpAllowDegraded else: cpRequireBoth)))

  if opts.policy == "z3-only":
    req.coordinate.prologExe = work / "no-engine" / "swipl"
  elif opts.policy == "prolog-only":
    req.coordinate.pythonExe = work / "no-engine" / "python"

  if mode == pmSynthesize:
    req.synthPlan = oneModulePlan()
    req.synthLoop = SynthLoopConfig(
      runId: RunId("ui-synth"), baseRoot: runDir / "synth", label: "ui",
      quarantineRoot: runDir / "quarantine", nimExe: nimExe(opts.root),
      pythonExe: PyExe, compileTimeoutMs: 120_000, runTimeoutMs: 30_000,
      compileMemBytes: 0, compileCpuMs: 0, runMemBytes: 0, runCpuMs: 0,
      moduleMode: true)
  elif mode == pmRepair:
    let repo = runDir / "repair-repo"
    req.repair = RepairSearchConfig(
      repair: RepairLoopConfig(
        runId: RunId("ui-repair"), repoRoot: repo,
        fixtureRoot: opts.root / "fixtures" / "repair_repo_div",
        snapshotDir: runDir / "repair-snap",
        testArgv: @[nimExe(opts.root), "c", "-r", "--hints:off",
                    "--warnings:off",
                    "--nimcache:" & (repo / "nimcache"),
                    "-o:" & (repo / "nimcache" / "test_div"),
                    "tests/test_div.nim"],
        specDir: "spec", testsDir: "tests", timeoutMs: 180_000,
        maxIterations: 4),
      maxCandidates: 4)

  let run = runPipeline(req)

  # ---- diagnostics: explicitly NOT the verdict --------------------------
  var engines = newJArray()
  for r in run.reasoning.reports:
    engines.add %*{
      "engine": r.engine, "status": r.status,
      "verdict": toStr(r.verdict), "reason": r.reason,
      "evidence_seq": r.evidenceSeq,
      "gaps": (block:
        var a = newJArray()
        for g in r.gaps: a.add %g
        a)}
  var reasons = newJArray()
  for r in run.reasons: reasons.add %r
  var gaps = newJArray()
  for g in run.gaps: gaps.add %g

  let snap = %*{
    "schema": UiSchema,
    "observation_schema": run.observation["schema"].getStr,
    "generated_at": $now(),
    "generated_unix": getTime().toUnix,
    "host": %*{
      "os": $hostOS, "cpu": $hostCPU,
      "nim": NimVersion,
      "project_root": absolutePath(opts.root),
      "nim_exe": nimExe(opts.root)},
    "request": %*{
      "mode": opts.mode, "policy": opts.policy,
      "required_engines": req.requiredEngines,
      "text": opts.text, "ledger_path": ledgerPath},
    "observation": run.observation,
    "diagnostics": %*{
      "pipeline_outcome": run.outcome,
      "reasons": reasons, "gaps": gaps, "engines": engines,
      "arbitration": %*{
        "outcome": toStr(run.reasoning.arbitration.outcome),
        "blocking": run.reasoning.arbitration.blocking,
        "reason": run.reasoning.arbitration.reason},
      "degraded": run.reasoning.degraded,
      "ledger_entries": run.ledgerEntries,
      "note": "diagnostics are displayed beside the observation; they never change its overall verdict"},
    "ledger_events": ledgerEvents(ledgerPath),
    "gap_registry": gapRegistry()}

  let tmp = opts.outPath & ".tmp"
  writeFile(tmp, pretty(snap, indent = 2))
  moveFile(tmp, opts.outPath)
  echo "PROMETHEUS-UI snapshot=" & opts.outPath &
       " overall=" & run.outcome &
       " schema=" & run.observation["schema"].getStr

when isMainModule:
  main()
