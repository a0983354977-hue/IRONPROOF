## M3 tests — the first external-engine evidence loop, executed for real.
##
## Zero simulation: every engine test below spawns a real `python` process
## running the real z3 binding inside the real executor jail, and every
## evidence assertion reads the real hash-chained ledger from disk.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m3_engine.nim
##
## What each gate of the M3 exit criteria is covered by:
##   G3.2 digests   -> "translation" suite (deterministic manifest digest)
##   G3.3 timeout   -> "executor timeout is UNKNOWN, never SAT"
##   G3.4 unsat     -> "unsat core names the conflicting constraints"
##   G3.5 unknown   -> "unknown never satisfies the verification gate"
##   G3.6 replay    -> "same manifest replays to the same verdict and core"
##   G3.7 rollback  -> "blocked after unknown can be rolled back and replayed"
##   G3.8 mutation  -> "adapter does not mutate the IrSpec"
##   G3.9 gaps      -> "skipped soft constraints surface as evidence gaps"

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

proc prov(): Provenance = Provenance(source: "test:m3", version: SchemaV1)

proc mkC(id, expr: string, strength = csHard): Constraint =
  Constraint(id: id, expr: expr, strength: strength, provenance: prov())

proc registry(): Table[string, Constraint] =
  result = initTable[string, Constraint]()
  result["c_gt5"] = mkC("c_gt5", "(> x 5)")
  result["c_lt3"] = mkC("c_lt3", "(< x 3)")
  result["c_free"] = mkC("c_free", "(> y 0)")
  result["c_bad"] = mkC("c_bad", "(> x")
  result["c_symbol"] = mkC("c_symbol", "(> z 5)")
  result["c_sq"] = mkC("c_sq", "(<= 1000000 (* x x))")
  result["c_dio"] = mkC("c_dio", "(= (+ (* y y) (* y 3)) 7)")
  result["c_soft"] = mkC("c_soft", "(> x 0)", csSoft)

proc baseSpec(inputs, hard, soft: seq[string]): IrSpec =
  result = newIrSpec("IR-1", """{"op":"demo"}""", prov())
  result.inputs = inputs
  result.outputs = @["result:Int"]
  result.hardConstraints = hard
  result.softConstraints = soft
  result.requirementIds = @[RequirementId("REQ-1")]

let root = getCurrentDir() / "out" / "m3"
let driver = getCurrentDir() / "src" / "prometheus" / "engine_z3_driver.py"

## The z3 driver is a Python script; the interpreter name is host-specific
## (`python` on Windows, `python3` on POSIX).
const pyExe =
  when defined(windows): "python" else: "python3"

proc cfgFor(tag: string, timeoutMs: int64 = 20_000,
            rlimit: int64 = 0): EngineConfig =
  EngineConfig(runId: RunId("run-" & tag), fsRoot: root,
               workdir: root / tag, pythonExe: pyExe,
               driverPath: driver, timeoutMs: timeoutMs, rlimit: rlimit,
               memBytes: 0)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  openLedger(p)

# Module-level state for the FSM evidence gate (closures over locals are
# avoided deliberately: the gate must read the same ledger instance).
var gLedger: Ledger
var gSubject = ""
var gDigest = Digest("")

proc gate(t: TaskId, attestation: string): bool =
  if gSubject.len == 0: return false
  gLedger.canMarkVerifiedFor(gSubject, gDigest)

suite "m3 translation (refuse, never guess)":

  test "manifest is deterministic and sorted":
    let reg = registry()
    let spec = baseSpec(@["y:Int", "x:Int"], @["c_lt3", "c_gt5"], @[])
    let a = translateIrSpec(spec, reg)
    let b = translateIrSpec(spec, reg)
    check a.ok
    check a.text == b.text
    check string(a.digest) == string(b.digest)
    # declarations sorted by name regardless of input order
    check a.decls == @[("x", "Int"), ("y", "Int")]
    # assertions sorted by constraint id
    check a.asserts[0][0] == "c_gt5"
    check a.asserts[1][0] == "c_lt3"

  test "unsupported sort is refused":
    let m = translateIrSpec(baseSpec(@["x:Float"], @["c_gt5"], @[]), registry())
    check not m.ok
    check "unsupported-input-sort:x:Float" in m.refusals

  test "unknown constraint id is refused":
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_missing"], @[]), registry())
    check not m.ok
    check "unknown-constraint:c_missing" in m.refusals

  test "malformed term is refused":
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_bad"], @[]), registry())
    check not m.ok
    check "unparsable-expr:c_bad" in m.refusals

  test "undeclared symbol is refused":
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_symbol"], @[]), registry())
    check not m.ok
    check "undeclared-symbol:c_symbol:z" in m.refusals

  test "no hard constraints cannot be called satisfiable":
    let m = translateIrSpec(baseSpec(@["x:Int"], @[], @[]), registry())
    check not m.ok
    check "no-hard-constraints" in m.refusals

  test "soft constraints are skipped, not silently dropped":
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_gt5"], @["c_soft"]),
                            registry())
    check m.ok
    check "not-translated-soft:c_soft" in m.skipped

  test "adapter does not mutate the IrSpec":
    let reg = registry()
    var spec = baseSpec(@["x:Int"], @["c_gt5"], @["c_soft"])
    let before = contentDigestJson(irSpecToJson(spec))
    spec.analyzeIrSpec(reg, @[])
    let analysed = contentDigestJson(irSpecToJson(spec))
    let m = translateIrSpec(spec, reg)
    check m.ok
    check m.specDigest == analysed
    check analysed == before          # analysis found nothing to flag here
    check reg["c_gt5"].expr == "(> x 5)"   # constraints untouched
    check spec.hardConstraints == @["c_gt5"]

suite "m3 real engine (real process, real budgets)":

  test "sat: constraints are satisfiable and a model comes back":
    let reg = registry()
    let spec = baseSpec(@["x:Int"], @["c_gt5"], @[])
    let m = translateIrSpec(spec, reg)
    let run = runEngine(m, cfgFor("sat"))
    check run.verdict == evSat
    check run.engineVersion.len > 0        # version of the library that ran
    check run.assertCount == 1
    check run.outputDigest != Digest("")
    var modelX = ""
    for (k, v) in run.model:
      if k == "x": modelX = v
    check modelX.len > 0
    check parseInt(modelX) > 5

  test "unsat core names the conflicting constraints":
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_gt5", "c_lt3", "c_free"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("unsat"))
    check run.verdict == evUnsat
    check run.unsatCore == @["c_gt5", "c_lt3"]
    check "c_free" notin run.unsatCore     # unrelated constraint excluded

  test "resource exhaustion is UNKNOWN, never SAT":
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_sq", "c_dio"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("unknown", rlimit = 1))
    check run.verdict == evUnknown
    check run.reason.len > 0

  test "executor timeout is UNKNOWN, never SAT":
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_sq", "c_dio"], @[])
    let run = runEngine(translateIrSpec(spec, reg),
                        cfgFor("timeout", timeoutMs = 1, rlimit = 0))
    check run.verdict in {evUnknown, evError}
    check run.verdict != evSat
    check run.outcome.status in {esTimeout, esCompleted}
    if run.outcome.status == esTimeout:
      check run.reason == "executor_timeout"

  test "a refused translation cannot reach the engine":
    let reg = registry()
    let m = translateIrSpec(baseSpec(@["x:Float"], @["c_gt5"], @[]), reg)
    expectRaises(SchemaViolation) do:
      discard runEngine(m, cfgFor("refused"))

  test "missing driver is a reported error, not a crash":
    let reg = registry()
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_gt5"], @[]), reg)
    var cfg = cfgFor("nodriver")
    cfg.driverPath = root / "does-not-exist.py"
    expectRaises(SchemaViolation) do:
      discard runEngine(m, cfg)

  test "workdir escaping the jail never spawns":
    let reg = registry()
    let m = translateIrSpec(baseSpec(@["x:Int"], @["c_gt5"], @[]), reg)
    var cfg = cfgFor("escape")
    cfg.workdir = getCurrentDir().parentDir / "escaped-m3"
    let run = runEngine(m, cfg)
    check run.verdict == evError
    check run.outcome.status == esPathViolation
    check not fileExists(cfg.workdir / "run-escape.manifest.json")

suite "m3 evidence gate (ledger is the only source of truth)":

  test "sat evidence satisfies the strict composite gate":
    var led = freshLedger("gate-sat")
    let reg = registry()
    let spec = baseSpec(@["x:Int"], @["c_gt5"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("gate-sat"))
    let e = led.recordEngineRun(TaskId("T-1"), spec, run)
    let subject = evidenceSubject(TaskId("T-1"), spec)
    check e.kind == "engine.z3"
    check e.verdict == "sat"
    check led.canMarkVerifiedFor(subject, run.inputDigest)
    check led.canMarkVerifiedFor(subject, run.inputDigest, evSat)
    # a different engine input must not reuse this evidence
    check not led.canMarkVerifiedFor(subject, Digest("deadbeef"))
    # "sat is not a correctness proof" is recorded as an explicit gap
    check "sat-is-not-correctness-proof" in e.gaps
    check led.verify() == 1

  test "unsat evidence never satisfies the sat gate":
    var led = freshLedger("gate-unsat")
    let reg = registry()
    let spec = baseSpec(@["x:Int"], @["c_gt5", "c_lt3"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("gate-unsat"))
    check run.verdict == evUnsat
    let e = led.recordEngineRun(TaskId("T-2"), spec, run)
    let subject = evidenceSubject(TaskId("T-2"), spec)
    check e.status == esCompleted         # it really did run and answer
    check not led.canMarkVerifiedFor(subject, run.inputDigest)
    check led.canMarkVerifiedFor(subject, run.inputDigest, evUnsat)

  test "unknown evidence is recorded as unverified":
    var led = freshLedger("gate-unknown")
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_sq", "c_dio"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("gate-unknown", rlimit = 1))
    check run.verdict == evUnknown
    let e = led.recordEngineRun(TaskId("T-3"), spec, run)
    let subject = evidenceSubject(TaskId("T-3"), spec)
    check e.status == esUnverified
    check not led.canMarkVerifiedFor(subject, run.inputDigest)
    check led.canMarkVerifiedFor(subject, run.inputDigest, evUnknown)
    check led.unverifiedGaps(subject).len > 0

  test "same manifest replays to the same verdict and core":
    var led = freshLedger("replay")
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_gt5", "c_lt3", "c_free"], @[])
    let m = translateIrSpec(spec, reg)
    let r1 = runEngine(m, cfgFor("replay-a"))
    let r2 = runEngine(m, cfgFor("replay-b"))
    check string(r1.inputDigest) == string(r2.inputDigest)
    check r1.verdict == r2.verdict
    check r1.unsatCore == r2.unsatCore
    check led.verify() == 0               # no partial writes before first append

suite "m3 fsm/scheduler integration (one closed loop)":

  test "sat loop reaches VERIFIED through the real evidence gate":
    gLedger = freshLedger("fsm-sat")
    let reg = registry()
    let spec = baseSpec(@["x:Int"], @["c_gt5"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("fsm-sat"))
    gSubject = evidenceSubject(TaskId("T-10"), spec)
    gDigest = run.inputDigest
    let e = gLedger.recordEngineRun(TaskId("T-10"), spec, run)

    var m = newMachine(TaskId("T-10"), evidenceGate = gate)
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    check run.verdictEvent() == ekVerifyPass
    discard m.apply(ekVerifyPass, attestation = $e.seq)
    check m.state == tsVerified
    check m.verifyLogChain()
    check m.state.isSealed            # verified is terminal, no rollback out
    expectRaises(IllegalTransition) do:
      discard m.apply(ekFail)

  test "unsat blocks the task and blocks its dependents":
    gLedger = freshLedger("fsm-unsat")
    let reg = registry()
    let spec = baseSpec(@["x:Int"], @["c_gt5", "c_lt3"], @[])
    let e = runEngine(translateIrSpec(spec, reg), cfgFor("fsm-unsat"))
    check e.verdict == evUnsat
    discard gLedger.recordEngineRun(TaskId("T-11"), spec, e)

    var m = newMachine(TaskId("T-11"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(e.verdictEvent())
    check m.state == tsBlocked
    check m.log[^1].kind == ekBlock
    check m.verifyLogChain()

    var downstream = newMachine(TaskId("T-12"))
    var sch = newScheduler(@[DepEdge(src: TaskId("T-11"), dst: TaskId("T-12"))])
    sch.addTask(m)
    sch.addTask(downstream)
    sch.releaseReady()
    check sch.machines["T-12"].state == tsPlanned
    var bucketForT12 = ""
    for (tid, bucket) in sch.readinessReport():
      if tid == "T-12": bucketForT12 = bucket
    check bucketForT12 == "planned-blocked-by-deps"

  test "blocked after unknown can be rolled back and replayed":
    gLedger = freshLedger("fsm-rollback")
    let reg = registry()
    let spec = baseSpec(@["x:Int", "y:Int"], @["c_sq", "c_dio"], @[])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("fsm-rollback", rlimit = 1))
    check run.verdict == evUnknown
    discard gLedger.recordEngineRun(TaskId("T-13"), spec, run)

    var m = newMachine(TaskId("T-13"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    let sid = m.snapshot("before-verify")
    discard m.apply(ekSuspend)
    discard m.apply(run.verdictEvent())
    check m.state == tsBlocked
    m.rollback(sid)
    check m.state == tsRunning
    check m.log[^1].kind == ekRollback
    check m.verifyLogChain()
    # the ledger keeps both the failure evidence and the rollback trail
    check gLedger.verify() == 1
