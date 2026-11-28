## PROMETHEUS foundation tests ??mirrors oracle/test_oracle.py.
##
## Status: EXECUTED on Windows amd64 (nim 2.2.12). The SHA-256 KAT runs
## first and gates every digest-dependent result.

import std/[unittest, strutils, tables, os, osproc, times, json, jsonutils]
import ../src/prometheus/prometheus

template expectRaises*(T: typedesc, body: untyped) =
  block:
    var ok = false
    try:
      body
    except T:
      ok = true
    if not ok:
      echo "FAIL: expected ", $T, " was not raised"
    check ok

suite "sha256 known-answer":
  test "sha256(\"abc\")":
    check sha256Hex("abc") ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  test "sha256 empty":
    check sha256Hex("") ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

suite "schema":
  test "missing provenance rejected":
    let n = parseJson("""{"id":"R1","text":"x","kind":"functional"}""")
    expectRaises(SchemaViolation) do:
      discard parseRequirement(n)

  test "envelope version gate":
    let env = packEnvelope("spec", %*{"a": 1},
      Provenance(source: "t", version: SchemaV1))
    let payload = unpackEnvelope(env, "spec")
    check payload["a"].getInt == 1
    var bad = env
    bad["schema_version"]["major"] = %9
    expectRaises(SchemaViolation) do:
      discard unpackEnvelope(bad, "spec")

  test "dependency cycle rejected":
    let edges = @[DepEdge(src: TaskId("a"), dst: TaskId("b")),
                  DepEdge(src: TaskId("b"), dst: TaskId("a"))]
    expectRaises(SchemaViolation) do:
      validateDependencyGraph(edges, @["a", "b"])

proc denyAllGate(t: TaskId, a: string): bool = false

suite "fsm":
  test "illegal transition raises":
    var m = newMachine(TaskId("T-1"))
    expectRaises(IllegalTransition) do:
      discard m.apply(ekVerifyPass, attestation = "ev-1")

  test "verify pass requires attestation":
    var m = newMachine(TaskId("T-1"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    expectRaises(UnverifiedError) do:
      discard m.apply(ekVerifyPass)

  test "verify pass fails closed when gate rejects":
    var m = newMachine(TaskId("T-1"), evidenceGate = denyAllGate)
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    expectRaises(UnverifiedError) do:
      discard m.apply(ekVerifyPass, attestation = "fake")

  test "happy path to verified":
    var m = newMachine(TaskId("T-1"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyPass, attestation = "ev-1")
    check m.state == tsVerified
    check m.verifyLogChain()

  test "iteration cap forces failed":
    var m = newMachine(TaskId("T-1"), Budget(maxIterations: 1))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyFail)
    # iteration 1 <= cap 1 -> repairing; requeue -> cycle again
    discard m.apply(ekRequeue)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyFail)   # iteration 2 > cap -> failed
    check m.state == tsFailed

  test "rollback restores and is recorded":
    var m = newMachine(TaskId("T-1"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    let sid = m.snapshot("before-verify")
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyFail)
    check m.state == tsRepairing
    m.rollback(sid)
    check m.state == tsRunning
    check m.log[^1].kind == ekRollback
    check m.verifyLogChain()

  test "tampered snapshot rejected":
    var m = newMachine(TaskId("T-1"))
    discard m.apply(ekRelease)
    let sid = m.snapshot()
    m.snapshots[string(sid)].state = tsVerified
    discard m.apply(ekStart)
    expectRaises(SnapshotTampered) do:
      m.rollback(sid)

  test "log tamper detected":
    var m = newMachine(TaskId("T-1"))
    discard m.apply(ekRelease)
    m.log[0].toState = tsRunning
    check not m.verifyLogChain()

suite "ledger":
  var tmpDir: string
  var led: Ledger

  setup:
    tmpDir = getTempDir() / "prometheus-test"
    removeDir(tmpDir)
    led = openLedger(tmpDir / "ev.jsonl")

  teardown:
    removeDir(tmpDir)

  proc appendOk(l: var Ledger, subj: string) =
    discard l.append(RunId("r1"), subj, "exec", esCompleted,
                     "pytest", "8.0", Digest("fp"), Digest("in"),
                     Digest("oc"))

  test "append + verify":
    appendOk(led, "task:T-1")
    appendOk(led, "task:T-2")
    check led.verify() == 2

  test "no evidence -> not verified":
    check not led.canMarkVerified("task:T-9")
    check led.unverifiedGaps("task:T-9").len > 0

  test "not_executed cannot verify":
    discard led.append(RunId("r1"), "task:T-1", "exec", esNotExecuted,
                       "pytest", "8.0", Digest("fp"), Digest("in"),
                       Digest(""))
    check not led.canMarkVerified("task:T-1")

  test "completed with digest can verify":
    appendOk(led, "task:T-1")
    check led.canMarkVerified("task:T-1")

  test "file tamper detected":
    discard led.append(RunId("r1"), "task:T-1", "exec", esCompleted,
                       "pytest", "8.0", Digest("fp"), Digest("in"),
                       Digest("oc"), exitCode = 0)
    var lines = readFile(led.path).splitLines()
    var d = parseJson(lines[0])
    d["exit_code"] = %12345
    lines[0] = $d
    writeFile(led.path, lines.join("\n") & "\n")
    expectRaises(LedgerTampered) do:
      discard led.verify()

suite "executor":
  var tmpDir: string
  var rootDir, workDir: string
  var uniq = 0

  setup:
    inc uniq
    tmpDir = getTempDir() / ("prometheus-exec-" & $getTime().toUnix &
                             "-" & $uniq)
    rootDir = tmpDir / "root"
    workDir = rootDir / "work"
    createDir(workDir)

  teardown:
    removeDir(tmpDir)

  ## A REAL interpreter on every supported host: the executable name differs
  ## (Windows ships `python`, POSIX ships `python3`).
  const py =
    when defined(windows): "python"
    else: "python3"

  ## Host-specific allowlist: Windows processes need the SystemRoot/WinDir
  ## machinery; POSIX needs HOME/LANG so a real python3 starts cleanly.
  const allowEnv =
    when defined(windows):
      @["PATH", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR",
        "TEMP", "TMP", "COMSPEC", "PATHEXT",
        "NUMBER_OF_PROCESSORS"]
    else:
      @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

  test "real success + digests + artifacts in jail":
    let spec = ExecSpec(
      runId: RunId("t-ok"), argv: @[py, "-c", "print('hello-prome')"],
      workdir: workDir, fsRoot: rootDir, timeoutMs: 15000,
      envAllowlist: allowEnv)
    let oc = runControlled(spec)
    check oc.status == esCompleted
    check oc.exitCode == 0
    check oc.termReason == "exit:0"
    check oc.stdoutBytes > 0
    check fileExists(oc.stdoutPath)
    check string(oc.stdoutDigest).len == 64
    ## no quota requested -> nothing should be reported unverified
    check oc.unverifiedQuotas.len == 0

  test "timeout kills and reports reason":
    let spec = ExecSpec(
      runId: RunId("t-to"),
      argv: @[py, "-c", "import time;time.sleep(60)"],
      workdir: workDir, fsRoot: rootDir, timeoutMs: 800,
      envAllowlist: allowEnv)
    let t0 = getTime()
    let oc = runControlled(spec)
    let elapsed = (getTime() - t0).inNanoseconds div 1_000_000
    check oc.status == esTimeout
    check oc.termReason == "timeout"
    check elapsed < 15_000

  test "process TREE is killed ??grandchild cannot outlive timeout":
    ## Real tree-kill proof: parent spawns a grandchild that writes a
    ## marker after 4s; we kill the job at 800ms. If tree-kill works the
    ## marker NEVER appears ??a surviving grandchild would prove the
    ## boundary leaked.
    let marker = (workDir / "grandchild-survived.txt").replace('\\', '/')
    writeFile(workDir / "grandchild.py",
      "import time,pathlib\n" &
      "time.sleep(4)\n" &
      "pathlib.Path('" & marker & "').write_text('alive')\n")
    writeFile(workDir / "parent.py",
      "import subprocess,sys,time,os\n" &
      "g=os.path.join(os.path.dirname(os.path.abspath(__file__)),'grandchild.py')\n" &
      "subprocess.Popen([sys.executable,g])\n" &
      "time.sleep(60)\n")
    let spec = ExecSpec(
      runId: RunId("t-tree"),
      argv: @[py, workDir / "parent.py"],
      workdir: workDir, fsRoot: rootDir, timeoutMs: 800,
      envAllowlist: allowEnv)
    let oc = runControlled(spec)
    check oc.status == esTimeout
    sleep(5000)
    check not fileExists(workDir / "grandchild-survived.txt")

  test "path violation blocked before spawn AND audited in ledger":
    let outside = tmpDir / "escape" / "work"
    let spec = ExecSpec(
      runId: RunId("t-pv"), argv: @[py, "-c", "print(1)"],
      workdir: outside, fsRoot: rootDir, timeoutMs: 5000,
      envAllowlist: allowEnv)
    let oc = runControlled(spec)
    check oc.status == esPathViolation
    check oc.stdoutPath == ""
    ## the denial is real evidence — append it to the ledger like any
    ## other execution outcome; the audit trail must not lose refusals
    var led = openLedger(rootDir / "denials.jsonl")
    discard led.append(RunId("audit-1"), "task:T-PV", "exec",
                       oc.status, "prometheus-executor", "0.1",
                       oc.envFingerprint, Digest("in"),
                       Digest(""), gaps = @[oc.termReason])
    check led.verify() == 1
    check not led.canMarkVerified("task:T-PV")

  when defined(windows):
    test "junction escape caught by canonical jail check (P4-C)":
      ## A directory junction INSIDE fsRoot pointing OUTSIDE must be
      ## rejected: its textual path looks jailed, its resolved path is not.
      let real = tmpDir / "jreal"
      let jail = tmpDir / "jjail"
      let link = jail / "link"
      createDir(real); createDir(jail)
      let rc = execCmdEx("cmd /c mklink /J \"" & link & "\" \"" & real & "\"")
      if rc.exitCode == 0:
        check not isUnderRoot(link, jail)
        check isUnderRoot(jail, jail)          # plain dir still passes
        createDir(jail / "inner")
        check isUnderRoot(jail / "inner", jail)
        ## removeDir() cannot delete a junction (it is a reparse point,
        ## not a plain dir); rmdir removes the LINK, not the target.
        discard execCmdEx("cmd /c rmdir \"" & link & "\"")
      else:
        echo "SKIP: junction creation unavailable on this host"

  test "active workdir lock blocks a second concurrent run":
    ## Both platforms now take an exclusive inter-run workdir lock
    ## (Windows CREATE_NEW, POSIX O_CREAT|O_EXCL). Simulate a live run:
    ## pre-create the lock file; the executor must refuse rather than
    ## clobber it. (Blueprint gap 1b closed.)
    createDir(workDir / ".prometheus")
    writeFile(workDir / ".prometheus" / ".lock", "held")
    let spec = ExecSpec(
      runId: RunId("t-lock"), argv: @[py, "-c", "print(1)"],
      workdir: workDir, fsRoot: rootDir, timeoutMs: 5000,
      envAllowlist: allowEnv)
    let oc = runControlled(spec)
    check oc.status == esSpawnFailed
    check oc.termReason.contains("locked")

  test "env scrubbed ??non-allowlisted var absent in child":
    putEnv("PROMETHEUS_SECRET_XYZ", "leak")
    try:
      let spec = ExecSpec(
        runId: RunId("t-env"),
        argv: @[py, "-c",
          "import os,sys;sys.exit(0 if 'PROMETHEUS_SECRET_XYZ' not in os.environ else 3)"],
        workdir: workDir, fsRoot: rootDir, timeoutMs: 10000,
        envAllowlist: allowEnv)
      let oc = runControlled(spec)
      check oc.status == esCompleted
      check oc.exitCode == 0
    finally:
      delEnv("PROMETHEUS_SECRET_XYZ")

  when defined(windows):
    ## Hard CPU/memory quotas are delivered by WINDOWS Job Objects today;
    ## the POSIX runner cannot genuinely enforce them, so on POSIX it
    ## reports them UNVERIFIED instead of pretending. These two tests are
    ## therefore gated to the platform that really enforces them.
    test "cpu-time quota enforced by job object":
      ## PerJobUserTimeLimit: child burns CPU; job kills it well before
      ## the wall-clock timeout. Proof: nonzero exit + early duration.
      let spec = ExecSpec(
        runId: RunId("t-cpu"),
        argv: @[py, "-c", "while True: pass"],
        workdir: workDir, fsRoot: rootDir, timeoutMs: 20000,
        envAllowlist: allowEnv, cpuMs: 500)
      let oc = runControlled(spec)
      check "cpu_ms" in oc.enforcedQuotas
      check oc.exitCode != 0
      check oc.durationNs < 15_000_000_000'i64

    test "memory quota enforced by job object":
      ## 80MB cap; child tries to commit ~200MB. Proof of enforcement:
      ## the process CANNOT complete — it exits early with nonzero code
      ## (MemoryError) instead of sleeping the full 30s. peakMemBytes is a
      ## best-effort measurement channel (Windows peak-job semantics are
      ## known to over-report vs. the commit limit), so we assert it is
      ## nonzero-real rather than <= cap.
      let spec = ExecSpec(
        runId: RunId("t-mem"),
        argv: @[py, "-c",
          "x=bytearray(200*1024*1024);import time;time.sleep(30)"],
        workdir: workDir, fsRoot: rootDir, timeoutMs: 25000,
        envAllowlist: allowEnv, memBytes: 80 * 1024 * 1024)
      let oc = runControlled(spec)
      check "mem_bytes" in oc.enforcedQuotas
      check oc.exitCode != 0
      check oc.durationNs < 25_000_000_000'i64
      check oc.peakMemBytes > 0
  else:
    ## POSIX honesty check: a quota the platform cannot enforce MUST be
    ## reported UNVERIFIED, never silently claimed.
    test "unverifiable POSIX quota is reported UNVERIFIED, not faked":
      let spec = ExecSpec(
        runId: RunId("t-quota-unverified"),
        argv: @[py, "-c", "print('ok')"],
        workdir: workDir, fsRoot: rootDir, timeoutMs: 15000,
        envAllowlist: allowEnv, cpuMs: 500,
        memBytes: 80 * 1024 * 1024)
      let oc = runControlled(spec)
      check oc.status == esCompleted
      ## the child really ran
      check oc.exitCode == 0
      ## ...but the hard caps are NOT claimed as enforced
      check "cpu_ms" in oc.unverifiedQuotas
      check "mem_bytes" in oc.unverifiedQuotas
      check "cpu_ms" notin oc.enforcedQuotas
      check "mem_bytes" notin oc.enforcedQuotas

suite "scheduler":
  proc mkTask(id: string): Machine =
    newMachine(TaskId(id))

  test "deps gate readiness — no premature release":
    let edges = @[DepEdge(src: TaskId("A"), dst: TaskId("B"),
                         kind: dkData)]
    var s = newScheduler(edges)
    s.addTask(mkTask("A"))
    s.addTask(mkTask("B"))
    s.releaseReady()
    ## A has no predecessors -> vacuously satisfied -> READY
    check s.machines["A"].state == tsReady
    check s.machines["B"].state == tsPlanned   ## B waits for A verified

  test "diamond release after upstream verifies":
    let edges = @[DepEdge(src: TaskId("A"), dst: TaskId("B"), kind: dkData),
                  DepEdge(src: TaskId("A"), dst: TaskId("C"), kind: dkData),
                  DepEdge(src: TaskId("B"), dst: TaskId("D"), kind: dkData),
                  DepEdge(src: TaskId("C"), dst: TaskId("D"), kind: dkData)]
    var s = newScheduler(edges)
    for t in ["A", "B", "C", "D"]: s.addTask(mkTask(t))
    s.releaseReady()
    check s.machines["A"].state == tsReady
    check s.machines["B"].state == tsPlanned
    check s.machines["D"].state == tsPlanned
    # drive A to verified (no evidence gate -> attestation arg suffices
    # for FSM level; ledger gating is a separate concern tested above)
    discard s.machines["A"].apply(ekStart)
    discard s.machines["A"].apply(ekSuspend)
    discard s.machines["A"].apply(ekVerifyPass, attestation = "ev-A")
    s.onTerminal(TaskId("A"), succeeded = true)
    check s.machines["B"].state == tsReady
    check s.machines["C"].state == tsReady
    check s.machines["D"].state == tsPlanned   ## still waits for B,C

  test "upstream failure cascades — downstream cannot pretend done":
    let edges = @[DepEdge(src: TaskId("A"), dst: TaskId("B"), kind: dkData),
                  DepEdge(src: TaskId("B"), dst: TaskId("C"), kind: dkData)]
    var s = newScheduler(edges)
    for t in ["A", "B", "C"]: s.addTask(mkTask(t))
    s.releaseReady()
    discard s.machines["A"].apply(ekStart)
    discard s.machines["A"].apply(ekSuspend)
    discard s.machines["A"].apply(ekFail)      ## A fails while verifying
    check s.machines["A"].state == tsFailed
    s.onTerminal(TaskId("A"), succeeded = false)
    ## B and C (transitive) must be aborted with recorded invalidation
    check s.machines["B"].state == tsAborted
    check s.machines["C"].state == tsAborted
    check s.invalidations.len == 2
    check s.wasInvalidated(TaskId("B"))
    check s.wasInvalidated(TaskId("C"))
    ## B's abort reason names the cause
    let rep = s.readinessReport()
    var foundInvalid = false
    for (tid, bucket) in rep:
      if tid == "B" and bucket == "invalidated-upstream":
        foundInvalid = true
    check foundInvalid

  test "cycle in dep graph rejected at construction":
    let edges = @[DepEdge(src: TaskId("X"), dst: TaskId("Y"), kind: dkData),
                  DepEdge(src: TaskId("Y"), dst: TaskId("X"), kind: dkData)]
    var s = newScheduler(edges)
    s.addTask(mkTask("X")); s.addTask(mkTask("Y"))
    expectRaises(SchemaViolation) do:
      s.validateGraph(@["X", "Y"])

suite "ir":
  proc prov(): Provenance = Provenance(source: "test", version: SchemaV1)

  test "clean spec passes with full traceability":
    var reg = initTable[string, Constraint]()
    reg["C1"] = Constraint(id: "C1", expr: "expr:readonly",
                           strength: csHard, provenance: prov())
    var spec = newIrSpec("S1", "{\"op\":\"transform\"}", prov())
    spec.inputs = @["in.txt"]
    spec.outputs = @["out.txt"]
    spec.hardConstraints = @["C1"]
    spec.requirementIds = @[RequirementId("R1")]
    spec.preconditions = @["spec:S0"]
    validateIrSpec(spec, reg, @["S0"])
    spec.analyzeIrSpec(reg, @["S0"])
    check spec.isClean

  test "unknown constraint -> gap, not silent":
    var spec = newIrSpec("S2", "{\"op\":\"x\"}", prov())
    spec.hardConstraints = @["NOPE"]
    spec.requirementIds = @[RequirementId("R1")]
    validateIrSpec(spec, initTable[string, Constraint](), @[])
    spec.analyzeIrSpec(initTable[string, Constraint](), @[])
    check not spec.isClean
    check spec.gaps.len > 0
    check spec.hasHardConflicts == false

  test "missing requirement trace -> gap":
    var spec = newIrSpec("S3", "{\"op\":\"x\"}", prov())
    validateIrSpec(spec, initTable[string, Constraint](), @[])
    spec.analyzeIrSpec(initTable[string, Constraint](), @[])
    check not spec.isClean
    var found = false
    for g in spec.gaps:
      if g == "no-requirement-traceability": found = true
    check found

  test "hard constraint declared soft -> conflict recorded":
    var reg = initTable[string, Constraint]()
    reg["CH"] = Constraint(id: "CH", expr: "expr:x",
                           strength: csHard, provenance: prov())
    var spec = newIrSpec("S4", "{\"op\":\"x\"}", prov())
    spec.softConstraints = @["CH"]     ## downgrade attempt
    spec.requirementIds = @[RequirementId("R1")]
    validateIrSpec(spec, reg, @[])
    spec.analyzeIrSpec(reg, @[])
    check spec.conflicts.len > 0
    check spec.hasHardConflicts

  test "bad goal JSON rejected structurally":
    var spec = newIrSpec("S5", "not-json{{{", prov())
    expectRaises(SchemaViolation) do:
      validateIrSpec(spec, initTable[string, Constraint](), @[])

  test "ir spec codec roundtrip preserves fields":
    var spec = newIrSpec("S6", "{\"op\":\"merge\",\"k\":1}", prov())
    spec.inputs = @["a", "b"]
    spec.hardConstraints = @["C9"]
    spec.requirementIds = @[RequirementId("R7")]
    spec.evidenceIds = @["ev-1", "ev-2"]
    let j = irSpecToJson(spec)
    let back = parseIrSpec(j)
    check back.id == "S6"
    check back.inputs == spec.inputs
    check back.hardConstraints == spec.hardConstraints
    check back.requirementIds.len == 1
    check back.evidenceIds.len == 2
    check back.goalJson == canon(parseJson(spec.goalJson))

suite "budget":
  test "exceed raises with dimension":
    var used = BudgetUsed()
    expectRaises(BudgetExceeded) do:
      chargeBudget(Budget(maxCandidates: 5), used, candidates = 10)
