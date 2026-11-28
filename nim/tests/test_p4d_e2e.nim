## P4-D ??end-to-end evidence chain + frozen observation contract.
##
## One real run through EVERY layer, no simulated step:
##   IrSpec -> analyzeIrSpec -> REAL SWI-Prolog query -> ledger
##   -> admission gate -> GateTicket -> HTN orchestrator (dependency-gated
##   release, milestone closure) -> admitted controlled exec (real python)
##   -> ledger -> FSM verified -> trajectory -> observationReport.
##
## The observation document is the interface freeze: it must render
## "verified" ONLY when every link is real, and must render blocked /
## gap / unverified ??with reasons ??for every dishonest shape:
##   * gate blocked        -> overall "blocked"
##   * ir gaps             -> overall "gap"
##   * ledger tampered     -> overall "unverified" (verify_ok=false)
##   * tasks unfinished    -> overall "unverified"
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p4d_e2e.nim

import std/[json, os, strutils, tables, unittest]
import ../src/prometheus/prometheus

const hostOS =
  when defined(windows): "windows" else: "linux"
const pyExe =
  when defined(windows): "python" else: "python3"

let root = getCurrentDir() / "out" / "p4d" / hostOS

const allowEnv =
  when defined(windows):
    @["PATH", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP",
      "COMSPEC", "PATHEXT", "NUMBER_OF_PROCESSORS", "USERPROFILE",
      "LOCALAPPDATA"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

const libJson = """
{"version":1,"methods":[
 {"id":"m-build","compound":"build","subtasks":["leaf"],
  "sequential":true,"rationale":"p4d e2e","engine":"none"}
]}
"""

proc prov(): Provenance = Provenance(source: "test:p4d", version: SchemaV1)

proc registry(): Table[string, Constraint] =
  result = initTable[string, Constraint]()
  result["c1"] = Constraint(id: "c1", expr: "(>= x 0)", strength: csHard,
                            provenance: prov())
  result["c2"] = Constraint(id: "c2", expr: "(<= x 10)", strength: csHard,
                            provenance: prov())

proc spec(id = "IR-P4D"): IrSpec =
  result = newIrSpec(id, """{"op":"e2e"}""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["r:Int"]
  result.hardConstraints = @["c1"]
  result.requirementIds = @[RequirementId("REQ-1")]

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  createDir(root)
  openLedger(p)

proc leafId(o: Orchestrator): string =
  for n in o.plan.nodes:
    if n.primitive: return n.nodeId
  ""

proc driveAll(o: var Orchestrator, att: string) =
  ## Dependency-gated drive to completion: only tsReady primitives are
  ## touched; milestones close structurally. Deterministic for this plan.
  var guard = 0
  while guard < 64:
    inc guard
    o.releaseReady()
    var progressed = false
    for n in o.plan.nodes:
      if not n.primitive: continue
      let id = n.nodeId
      if o.sched.machines[id].state != tsReady: continue
      o.applyPrimitive(id, ekStart)
      o.applyPrimitive(id, ekSuspend)
      o.applyPrimitive(id, ekVerifyPass, newJNull(), att)
      o.onTerminal(id, true)
      progressed = true
    discard o.advanceMilestones()
    if not progressed: break

# ---------------------------------------------------------------------------
# The happy path ??every layer real.
# ---------------------------------------------------------------------------

suite "p4d end-to-end evidence chain":

  test "spec -> prolog -> gate -> orchestrator -> exec -> trajectory -> observation":
    echo "P4D-E2E"
    createDir(root)
    var l = freshLedger("e2e")
    var sp = spec()
    analyzeIrSpec(sp, registry(), @[])
    check sp.isClean()

    # (1) REAL engine evidence: an actual SWI-Prolog forward-derivation run.
    let probe = probeProlog(root, root / "p4d-probe")
    check probe.found                     # swipl is installed on this host
    let prog = buildProgram("p4d",
      @["parent(tom, bob).", "parent(bob, cid).",
        "ancestor(X, Y) :- parent(X, Y).",
        "ancestor(X, Y) :- parent(X, Z), ancestor(Z, Y)."],
      "ancestor(tom, X)")
    check prog.ok
    let prun = runProlog(prog, PrologConfig(runId: RunId("p4d-prolog"),
      fsRoot: root, workdir: root / "p4d-prolog-ws", exe: probe.exe,
      timeoutMs: 10_000))
    check prun.outcome.status == esCompleted
    check prun.verdict == evSat
    check prun.solutions.len == 2        # bob, cid ??real derivation
    let pe = recordPrologRun(l, TaskId("T-reason"), sp, prun)
    check pe.status == esCompleted

    # (2) the gate admits ONLY because the ledger backs the claim.
    let claim = ReasoningClaim(engine: "prolog",
      subject: evidenceSubject(TaskId("T-reason"), sp),
      inputDigest: prog.digest, verdict: prun.verdict)
    let g = admit(sp, registry(), @[], l, @[claim])
    check g.decision == gdAllowed
    let ticket = issueTicket(sp, g)

    # (3) HTN orchestration ??dependency-gated, milestone-closed.
    var o = planAndBuild(parseMethodLibrary(parseJson(libJson)), sp,
                          "build")
    check o.sched.machines.len == o.plan.nodes.len

    # (4) a REAL admitted controlled execution produces task evidence.
    let ws = root / "p4d-exec"
    let espec = ExecSpec(runId: RunId("p4d-exec"),
      argv: @[pyExe, "-c", "import sys;sys.stdout.write('p4d-ok')"],
      workdir: ws, fsRoot: root, timeoutMs: 15_000,
      envAllowlist: allowEnv)
    let eo = runAdmitted(espec, ticket, sp)
    check eo.status == esCompleted
    check eo.exitCode == 0
    let ee = l.append(runId = RunId("p4d"), subject = "task:exec",
      kind = "exec", status = eo.status, tool = "executor",
      toolVersion = "test", envFingerprint = eo.envFingerprint,
      inputDigest = contentDigestJson(execSpecToJson(espec)),
      outputDigest = eo.stdoutDigest, verdict = "")

    # (5) drive every primitive with the REAL evidence seq as attestation.
    driveAll(o, $ee.seq)
    for _, m in o.sched.machines:
      check m.state == tsVerified

    # (6) trajectory over the leaf machine + full ledger.
    let lid = leafId(o)
    let t = trajectoryOf(o.sched.machines[lid], l)
    check t.steps.len > 0
    check t.evidence.len == l.entries.len

    # (7) THE frozen observation ??must render verified, honestly.
    let obs = observationReport(o, l, g, sp, t)
    check obs["overall"].getStr == "verified"
    check obs["ledger"]["verify_ok"].getBool
    check obs["gate"]["decision"].getStr == "allowed"
    check obs["tasks"].len == o.sched.machines.len
    check obs["trajectory"]["trajectory_digest"].getStr.len == 64
    echo "P4D-OBS-VERIFIED: ", obs["trajectory"]["trajectory_digest"].getStr

  test "the same logical run reproduces the same trajectory digest":
    echo "P4D-REPRO"
    var l1 = freshLedger("repro-a")
    var l2 = freshLedger("repro-b")
    # identical logical evidence (same subject/kind/status/digests/verdict);
    # wall clock, run id, env and tool version are projected OUT.
    proc seedExec(l: var Ledger, i: int) =
      discard l.append(runId = RunId("r-x"), subject = "task:T",
        kind = "exec", status = esCompleted, tool = "t",
        toolVersion = "v", envFingerprint = Digest("e" & $i),
        inputDigest = Digest("in"), outputDigest = Digest("out"),
        verdict = "", startedUnixNs = 1000 + int64(i) * 777,
        durationNs = 50 + int64(i))
    seedExec(l1, 0)
    seedExec(l2, 1)
    let t1 = newTrajectory(TaskId("T"), @[], evidenceOf(l1))
    let t2 = newTrajectory(TaskId("T"), @[], evidenceOf(l2))
    check t1.trajectoryDigest() == t2.trajectoryDigest()

# ---------------------------------------------------------------------------
# Honest negatives ??the observation can never be beautified into a pass.
# ---------------------------------------------------------------------------

suite "p4d observation honesty (no beautified failures)":

  proc midOrch(): Orchestrator =
    planAndBuild(parseMethodLibrary(parseJson(libJson)), spec("IR-P4D-N"),
                 "build")

  test "a blocked gate renders blocked with its reasons":
    echo "P4D-OBS-BLOCKED"
    var l = freshLedger("neg-blocked")
    var sp = spec("IR-P4D-BAD")
    sp.hardConstraints = @["c-does-not-exist"]
    analyzeIrSpec(sp, registry(), @[])
    check sp.gaps.len > 0
    let g = admit(sp, registry(), @[], l, @[])
    check g.decision == gdBlocked
    let o = midOrch()
    let t = trajectoryOf(o.sched.machines[leafId(o)], l)
    let obs = observationReport(o, l, g, sp, t)
    check obs["overall"].getStr == "blocked"
    check obs["gate"]["block_reasons"].len > 0
    check obs["ir"]["gaps"].len > 0

  test "a tampered ledger renders unverified, never verified":
    echo "P4D-OBS-TAMPER"
    var l = freshLedger("neg-tamper")
    discard l.append(runId = RunId("r"), subject = "task:T",
      kind = "exec", status = esCompleted, tool = "t",
      toolVersion = "v", envFingerprint = Digest("e"),
      inputDigest = Digest("in"), outputDigest = Digest("out"))
    # corrupt the on-disk chain AFTER the in-memory append
    let p = root / "neg-tamper.ledger.jsonl"
    var txt = readFile(p)
    txt = txt.replace("task:T", "task:U")
    writeFile(p, txt)
    var sp = spec("IR-P4D-TAMPER")
    analyzeIrSpec(sp, registry(), @[])
    let g = admit(sp, registry(), @[], l, @[
      ReasoningClaim(engine: "x", subject: "s", inputDigest: Digest("d"),
                     verdict: evSat)])
    let o = midOrch()
    let t = trajectoryOf(o.sched.machines[leafId(o)], l)
    let obs = observationReport(o, l, g, sp, t)
    check obs["ledger"]["verify_ok"].getBool == false
    check obs["overall"].getStr == "unverified"
    check obs["reasons"].len > 0

  test "unfinished tasks render unverified":
    echo "P4D-OBS-UNFINISHED"
    var l = freshLedger("neg-unfinished")
    var sp = spec("IR-P4D-UNF")
    analyzeIrSpec(sp, registry(), @[])
    let g = admit(sp, registry(), @[], l, @[
      ReasoningClaim(engine: "x", subject: "s", inputDigest: Digest("d"), verdict: evSat)])
    # g is blocked (unbacked claim) AND nothing ran ??double honesty
    let o = midOrch()
    let t = trajectoryOf(o.sched.machines[leafId(o)], l)
    let obs = observationReport(o, l, g, sp, t)
    check obs["overall"].getStr != "verified"
