## M14 tests — the cross-platform reproducible trajectory (Phase 3 · Step 5).
##
## Counter-example driven, in both directions:
##   * the trajectory must be IMMUNE to the platform noise the foundation
##     itself emits — the FSM wall clock and the ledger's start/duration times;
##   * the trajectory must be SENSITIVE to every change in MEANING — a changed
##     payload, verdict or ordering.
## A real controlled execution through the admitted entry (admission →
## executor → ledger → FSM) produces the trajectory; its digest is printed as
## `TRAJ-HASH[<os>]` and MUST be identical on Windows and Linux. The
## reproducible BUILD hash is carried ALONGSIDE it (per-platform by nature) and
## printed as `BUILD-HASH[<os>]`.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m14_trajectory.nim

import std/[json, os, osproc, strutils, tables, unittest]
import ../src/prometheus/prometheus

const hostOS =
  when defined(windows): "windows" else: "linux"
const pyExe =
  when defined(windows): "python" else: "python3"
const nimBin = when defined(windows): "nim.exe" else: "nim"
const nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
const reproExe = when defined(windows): "traj_repro.exe" else: "traj_repro"

let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir / "bin" / nimBin
let root = getCurrentDir() / "out" / "m14" / hostOS

const allowEnv =
  when defined(windows):
    @["PATH", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP",
      "COMSPEC", "PATHEXT", "NUMBER_OF_PROCESSORS", "USERPROFILE",
      "LOCALAPPDATA"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

proc wipeDir(dir: string) =
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    case kind
    of pcFile, pcLinkToFile: removeFile(path)
    of pcDir: wipeDir(path)
    of pcLinkToDir: discard
  removeDir(dir)

# ---------------------------------------------------------------------------
# Fixtures — a real ledger, a clean admit-able spec, a real admitted run.
# ---------------------------------------------------------------------------

proc prov(): Provenance = Provenance(source: "test:m14", version: SchemaV1)

proc registry(): Table[string, Constraint] =
  result = initTable[string, Constraint]()
  result["c1"] = Constraint(id: "c1", expr: "(>= x 0)", strength: csHard,
                            provenance: prov())
  result["c2"] = Constraint(id: "c2", expr: "(<= x 10)", strength: csHard,
                            provenance: prov())

proc cleanSpec(id = "IR-M14"): IrSpec =
  result = newIrSpec(id, """{"op":"traj"}""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["r:Int"]
  result.hardConstraints = @["c1"]
  result.requirementIds = @[RequirementId("REQ-1")]

proc satClaim(subject: string, dig: Digest): ReasoningClaim =
  ReasoningClaim(engine: "z3", subject: subject, inputDigest: dig, verdict: evSat)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  openLedger(p)

proc baseMachine(): Machine =
  result = newMachine(TaskId("T-1"))
  discard result.apply(ekRelease)
  discard result.apply(ekStart, %*{"stage": "compile"})
  discard result.apply(ekSuspend)

# ---------------------------------------------------------------------------
# Normalisation — the platform noise the foundation emits is projected out.
# ---------------------------------------------------------------------------

suite "m14 trajectory normalisation (clock noise is projected out)":

  test "wall-clock noise perturbs the raw FSM chain but not the trajectory":
    echo "M14-NOISE-CLOCK"
    var m1 = baseMachine()
    # A byte-identical re-run of the SAME logical events whose clock differs.
    var m2 = m1
    var prev = ZeroDigest
    for i in 0 ..< m2.log.len:
      m2.log[i].tsUnixNs += 987_654_321_000
      m2.log[i].prevHash = prev
      m2.log[i].seal()
      prev = m2.log[i].hash
    check m1.verifyLogChain()
    check m2.verifyLogChain()
    check m1.headHash() != m2.headHash()         # the clock IS in the raw hash
    let t1 = newTrajectory(TaskId("T-1"), stepsOf(m1), @[])
    let t2 = newTrajectory(TaskId("T-1"), stepsOf(m2), @[])
    check t1.trajectoryDigest() == t2.trajectoryDigest()
    check compareTrajectories(t1, t2).equal

  test "entry times perturb raw entry hashes but not the evidence chain":
    echo "M14-NOISE-TIME"
    var l1 = freshLedger("noise-a")
    var l2 = freshLedger("noise-b")
    discard l1.append(runId = RunId("r"), subject = "task:T-1", kind = "exec",
      status = esCompleted, tool = "t", toolVersion = "1",
      envFingerprint = Digest("envA"), inputDigest = Digest("in"),
      outputDigest = Digest("out"), startedUnixNs = 111, durationNs = 5)
    discard l2.append(runId = RunId("r"), subject = "task:T-1", kind = "exec",
      status = esCompleted, tool = "t", toolVersion = "2",
      envFingerprint = Digest("envB"), inputDigest = Digest("in"),
      outputDigest = Digest("out"), startedUnixNs = 999, durationNs = 42)
    check l1.entries[0].entryHash != l2.entries[0].entryHash
    let t1 = newTrajectory(TaskId("T-1"), @[], evidenceOf(l1))
    let t2 = newTrajectory(TaskId("T-1"), @[], evidenceOf(l2))
    check t1.evidenceChainDigest() == t2.evidenceChainDigest()
    check t1.trajectoryDigest() == t2.trajectoryDigest()

# ---------------------------------------------------------------------------
# Sensitivity — no semantic change slips through the projection.
# ---------------------------------------------------------------------------

suite "m14 trajectory sensitivity (every meaning change is caught)":

  test "a changed payload changes the trajectory digest":
    echo "M14-SENS-PAYLOAD"
    var a = baseMachine()
    var b = baseMachine()
    b.log[1].payloadJson = canon(%*{"stage": "link"})
    let ta = newTrajectory(TaskId("T-1"), stepsOf(a), @[])
    let tb = newTrajectory(TaskId("T-1"), stepsOf(b), @[])
    check ta.trajectoryDigest() != tb.trajectoryDigest()
    let cmp = compareTrajectories(ta, tb)
    check not cmp.equal
    check cmp.divergence.contains("step 1")

  test "a changed evidence verdict changes the evidence chain digest":
    echo "M14-SENS-VERDICT"
    var l1 = freshLedger("sens-a")
    var l2 = freshLedger("sens-b")
    discard l1.append(runId = RunId("r"), subject = "task:T-1", kind = "engine",
      status = esCompleted, tool = "z3", toolVersion = "1",
      envFingerprint = Digest("e"), inputDigest = Digest("in"),
      outputDigest = Digest("out"), verdict = "sat")
    discard l2.append(runId = RunId("r"), subject = "task:T-1", kind = "engine",
      status = esCompleted, tool = "z3", toolVersion = "1",
      envFingerprint = Digest("e"), inputDigest = Digest("in"),
      outputDigest = Digest("out"), verdict = "unsat")
    let ta = newTrajectory(TaskId("T-1"), @[], evidenceOf(l1))
    let tb = newTrajectory(TaskId("T-1"), @[], evidenceOf(l2))
    check ta.evidenceChainDigest() != tb.evidenceChainDigest()

  test "reordering transitions changes the trajectory digest":
    echo "M14-SENS-ORDER"
    var a = baseMachine()
    var b = baseMachine()
    let tmp = b.log[0]
    b.log[0] = b.log[2]
    b.log[2] = tmp
    let ta = newTrajectory(TaskId("T-1"), stepsOf(a), @[])
    let tb = newTrajectory(TaskId("T-1"), stepsOf(b), @[])
    check ta.stepsChainDigest() != tb.stepsChainDigest()

# ---------------------------------------------------------------------------
# The real controlled-execution trajectory + the reproducible build hash.
# ---------------------------------------------------------------------------

proc buildOnce(src, dest: string): int =
  var args = @["c", "-d:release", "--hints:off", "--warnings:off",
               "--nimcache:" & (dest.parentDir / "nimcache")]
  when defined(windows):
    ## MinGW's PE header carries a link timestamp; pin it out of the header.
    args.add "--passL:-Wl,--no-insert-timestamp"
  args.add "-o:" & dest
  args.add src
  let p = startProcess(nimExe, workingDir = getCurrentDir(), args = args,
                       options = {poUsePath, poStdErrToStdOut})
  result = p.waitForExit()
  p.close()

suite "m14 real controlled-execution trajectory (cross-platform)":

  test "a real admitted run yields the reproducible trajectory":
    echo "M14-TRAJ-REAL"
    createDir(root)
    var l = freshLedger("traj")
    let sp = cleanSpec()
    let dig = specDigestOf(sp)

    # (0) a real reasoning proof (the engine's sat) — the gate's input.
    discard l.append(runId = RunId("run-m14"), subject = "task:reason",
      kind = "engine.z3", status = esCompleted, tool = "z3", toolVersion = "test",
      envFingerprint = Digest(""), inputDigest = dig,
      outputDigest = Digest(sha256Hex("""{"verdict":"sat"}""")), verdict = "sat")

    # (1) the gate admits and issues a ticket bound to this exact revision.
    let g = admit(sp, registry(), @[], l, @[satClaim("task:reason", dig)])
    doAssert g.decision == gdAllowed, "gate must allow: " &
      g.blockReasons().join("; ")
    let ticket = issueTicket(sp, g)

    # (2) the admitted controlled execution really runs a deterministic child.
    let ws = root / "traj-exec"
    wipeDir(ws)
    let spec = ExecSpec(runId: RunId("m14-traj"),
      argv: @[pyExe, "-c",
               "import sys;sys.stdout.buffer.write(b'prometheus-m14')"],
      workdir: ws, fsRoot: root, timeoutMs: 15_000, envAllowlist: allowEnv)
    let o = runAdmitted(spec, ticket, sp)
    check o.status == esCompleted
    check o.exitCode == 0
    check string(o.stdoutDigest).len == 64

    # (3) the REAL execution lands in the ledger as its own evidence entry.
    let ev = l.append(runId = RunId("run-m14"), subject = "task:exec",
      kind = "exec", status = o.status, tool = "executor", toolVersion = "test",
      envFingerprint = o.envFingerprint, inputDigest = dig,
      outputDigest = o.stdoutDigest, verdict = "")

    # (4) the FSM reaches VERIFIED only via a REAL executed entry with output.
    let gate: EvidenceGate = proc(taskId: TaskId, attestation: string): bool =
      var want = -1
      try: want = parseInt(attestation)
      except ValueError: return false
      for en in l.entries:
        if en.seq == want and en.status.isExecuted and
            string(en.outputDigest).len > 0:
          return true
      false
    var m = newMachine(TaskId("T-1"), evidenceGate = gate)
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyPass, attestation = $ev.seq)
    check m.state == tsVerified

    let t = trajectoryOf(m, l)
    check t.steps.len == 4
    check t.evidence.len == 2
    echo "TRAJ-HASH[", hostOS, "]: ", string(t.trajectoryDigest())
    echo "STEPS-HASH[", hostOS, "]: ", string(t.stepsChainDigest())
    echo "EVID-HASH[", hostOS, "]: ", string(t.evidenceChainDigest())

  test "the reproducible build hash is stable within this host":
    echo "M14-BUILD-REPRO"
    let binDir = root / "bin"
    createDir(binDir)
    let src = binDir / "traj_repro.nim"
    writeFile(src, "echo \"prometheus-m14-repro\"\n")
    let exe = binDir / reproExe
    check fileExists(nimExe)
    let rc1 = buildOnce(src, exe)
    check rc1 == 0
    let h1 = sha256Hex(readFile(exe))
    sleep(1_100)                       # cross a timestamp tick on purpose
    let rc2 = buildOnce(src, exe)
    check rc2 == 0
    let h2 = sha256Hex(readFile(exe))
    check h1 == h2
    check h1.len == 64
    echo "BUILD-HASH[", hostOS, "]: ", h1

  test "the report binds the invariant digest to the per-platform build hash":
    echo "M14-REPORT"
    createDir(root)
    var l = freshLedger("report")
    let sp = cleanSpec("IR-M14-REPORT")
    let dig = specDigestOf(sp)
    discard l.append(runId = RunId("r"), subject = "task:reason",
      kind = "engine.z3", status = esCompleted, tool = "z3", toolVersion = "t",
      envFingerprint = Digest(""), inputDigest = dig,
      outputDigest = Digest("out"), verdict = "sat")
    let ev = l.append(runId = RunId("r"), subject = "task:exec", kind = "exec",
      status = esCompleted, tool = "executor", toolVersion = "t",
      envFingerprint = Digest(""), inputDigest = dig,
      outputDigest = Digest("out2"), verdict = "")
    let gate: EvidenceGate = proc(taskId: TaskId, attestation: string): bool =
      parseInt(attestation) == ev.seq
    var m = newMachine(TaskId("T-1"), evidenceGate = gate)
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyPass, attestation = $ev.seq)
    let t = trajectoryOf(m, l)
    let rep = trajectoryReport(hostOS, Digest("build-fp"), t)
    check rep["os"].getStr == hostOS
    check rep["build_hash"].getStr == "build-fp"
    check rep["trajectory_digest"].getStr == string(t.trajectoryDigest())
    check rep["steps_digest"].getStr == string(t.stepsChainDigest())
    check rep["evidence_digest"].getStr == string(t.evidenceChainDigest())
    check rep["steps"].len == 4
    check rep["evidence"].len == 2
