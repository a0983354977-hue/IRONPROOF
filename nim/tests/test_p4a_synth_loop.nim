## P4-A tests — the CONTROLLED compile/test contract for synthesized products.
##
## Every claim here is backed by a real compiler process and a real test
## process; every failure is backed by a real quarantine directory whose
## contents are digested. The counter-examples are the point:
##
##   * syntax error      -> COMPILE_FAILED, quarantined, zero deliverables
##   * type error        -> COMPILE_FAILED, quarantined, zero deliverables
##   * assertion failure -> TEST_FAILED,    quarantined, zero deliverables
##   * timeout           -> TIMEOUT,        quarantined, zero deliverables
##   * over quota        -> OVER_QUOTA,     quarantined, zero deliverables
##   * refused candidate -> REFUSED,        nothing materialised, gate closed
##
## and in every one of those cases the ledger gate
## (`synthLoopCanMarkVerified`) must stay CLOSED.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p4a_synth_loop.nim

import std/[os, sequtils, strutils, unittest]
import ../src/prometheus/prometheus

const
  nimBin = when defined(windows): "nim.exe" else: "nim"
  nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
  pyExe = when defined(windows): "python" else: "python3"

let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir / "bin" / nimBin
let root = getCurrentDir() / "out" / "p4a"

proc cfg(tag: string): SynthLoopConfig =
  ## Real bounds: a 60s compile cap and a 64MB / 20s run cap. The run cap is
  ## what the over-quota counter-example drives into.
  SynthLoopConfig(
    runId: RunId("p4a-" & tag), baseRoot: root, label: tag,
    quarantineRoot: root / "quarantine",
    nimExe: nimExe, pythonExe: pyExe,
    compileTimeoutMs: 60_000, runTimeoutMs: 20_000,
    compileMemBytes: 0, compileCpuMs: 0,
    runMemBytes: 64 * 1024 * 1024, runCpuMs: 0)

proc unitOf(id: string, nodes, cons: seq[string],
            requires: seq[Expr]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: nodes, constraints: cons,
            params: @[("x", "int")], requires: requires)

proc upperUnit(): SynthUnit =
  unitOf("alpha", @["ir-1"], @["c-upper"],
         @[binE("<=", varE("x"), intE(200))])

proc reqOf(t: SynthTarget, units: seq[SynthUnit]): SynthRequest =
  SynthRequest(specId: "IR-P4A", target: t, units: units, nodeBudget: 64)

proc manualArtifact(target, unitId, content: string,
                    cons: seq[string]): SynthesisArtifact =
  let ext = if target == "nim": ".nim" else: ".py"
  SynthesisArtifact(
    artifactId: "art-" & unitId & "-" & $content.len,
    targetLanguage: target,
    files: @[SynthFile(path: "guard_" & unitId & ext,
                       digest: Digest(sha256Hex(content)), content: content)],
    bindings: @[Binding(unit: unitId, irSpecNodeIds: @["ir-1"],
                        constraints: cons)],
    searchStats: SearchStats(nodesExplored: 1, budget: 10, hitLimit: false),
    outcome: soCandidate)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  openLedger(p)

suite "p4a controlled contract — the happy path is bound to real tools":

  test "a synthesized candidate compiles, passes, and names its toolchain":
    echo "P4A-HAPPY"
    let units = @[upperUnit()]
    let a = synth(reqOf(stNim, units))
    check a.outcome == soCandidate
    let r = runSynthLoop(a, units, cfg("happy"))
    check r.outcome == sloVerified
    check r.accepted
    check r.steps.len == 2
    check r.steps[0].step == "compile"
    check r.steps[1].step == "test"
    check r.casesPassed == r.casesRun
    check not r.quarantine.quarantined
    # the versions are REAL probe output, not a constant
    let nimVer = versionOf(r.toolchain, "nim")
    check nimVer.len > 0
    check nimVer.toLowerAscii.contains("nim")
    check r.toolchain.unavailableTools().len == 0

  test "the ledger binds the real toolchain and opens the gate only once":
    echo "P4A-LEDGER"
    let units = @[upperUnit()]
    let a = synth(reqOf(stNim, units))
    let r = runSynthLoop(a, units, cfg("ledger"))
    check r.outcome == sloVerified
    let subject = "synth:" & a.artifactId
    var l = freshLedger("ledger")
    appendSynthLoopEvidence(l, subject, r)
    check l.verify() == l.entries.len
    var sawTool, sawCompile, sawTest = false
    for e in l.entries:
      case e.kind
      of "toolchain.synthloop":
        sawTool = true
        check e.verdict == "probed"
        check e.toolVersion.len > 0
      of "compile.synthloop":
        sawCompile = true
        check e.verdict == "pass"
        check e.toolVersion.len > 0
      of "test.synthloop":
        sawTest = true
        check e.verdict == "pass"
      else: discard
    check sawTool and sawCompile and sawTest
    check synthLoopGatePasses(l, subject)
    check synthLoopCanMarkVerified(l, subject)

suite "p4a counter-examples — a rejected product is quarantined and gated":

  test "a syntax error is a compile failure with a quarantined product":
    echo "P4A-SYNTAX"
    let units = @[upperUnit()]
    let broken = "proc guard_alpha(x: int): bool =\n  if not (x <= 200)\n"
    let a = manualArtifact("nim", "alpha", broken, @["c-upper"])
    let r = runSynthLoop(a, units, cfg("syntax"))
    check r.outcome == sloCompileFailed
    check not r.accepted
    check r.steps.len == 1
    check r.steps[0].step == "compile"
    check r.steps[0].exitCode != 0
    check r.steps[0].stderrTail.len > 0
    check r.quarantine.quarantined
    check r.quarantine.fileCount > 0
    check string(r.quarantine.treeDigest).len == 64
    check dirExists(r.quarantine.toDir)
    check not dirExists(r.workspace)          # nothing left in the live jail

  test "a type error is a compile failure, not a test failure":
    echo "P4A-TYPE"
    let units = @[upperUnit()]
    let wrongType = "proc guard_alpha(x: int): bool =\n  x\n"
    let a = manualArtifact("nim", "alpha", wrongType, @["c-upper"])
    let r = runSynthLoop(a, units, cfg("type"))
    check r.outcome == sloCompileFailed
    check not r.accepted
    check r.steps.len == 1
    check r.quarantine.quarantined
    check not dirExists(r.workspace)

  test "a failing assertion is caught by the harness and quarantined":
    echo "P4A-ASSERT"
    let units = @[upperUnit()]
    # compiles, but implements a different bound -> the harness assertions fail
    let wrongBound = "proc guard_alpha(x: int): bool =\n" &
                     "  ## ir: ir-1 | constraints: c-upper\n" &
                     "  if not (x <= 999):\n    return false\n  true\n"
    let a = manualArtifact("nim", "alpha", wrongBound, @["c-upper"])
    let r = runSynthLoop(a, units, cfg("assert"))
    check r.outcome == sloTestFailed
    check not r.accepted
    check r.casesPassed < r.casesRun
    check r.steps[1].stdoutTail.contains("CASE-FAIL")
    check r.quarantine.quarantined
    check not dirExists(r.workspace)

  test "a candidate that never terminates is a TIMEOUT, not a pass":
    echo "P4A-TIMEOUT"
    let units = @[upperUnit()]
    let spin = "proc guard_alpha(x: int): bool =\n" &
               "  ## ir: ir-1 | constraints: c-upper\n" &
               "  var i = 0'i64\n" &
               "  while i < 4_000_000_000'i64: inc i\n" &
               "  x <= 200\n"
    let a = manualArtifact("nim", "alpha", spin, @["c-upper"])
    var c = cfg("timeout")
    c.runTimeoutMs = 1_500
    let r = runSynthLoop(a, units, c)
    check r.outcome == sloTimeout
    check not r.accepted
    check r.steps[^1].status == esTimeout
    check r.quarantine.quarantined
    check not dirExists(r.workspace)

  test "a candidate that blows the memory cap is OVER_QUOTA, not a pass":
    echo "P4A-QUOTA"
    let units = @[upperUnit()]
    let hog = "proc guard_alpha(x: int): bool =\n" &
              "  ## ir: ir-1 | constraints: c-upper\n" &
              "  var chunks: seq[seq[byte]] = @[]\n" &
              "  for i in 0 ..< 400:\n" &
              "    chunks.add newSeq[byte](1_000_000)\n" &
              "  x <= 200\n"
    let a = manualArtifact("nim", "alpha", hog, @["c-upper"])
    var c = cfg("quota")
    c.runMemBytes = 64 * 1024 * 1024
    let r = runSynthLoop(a, units, c)
    check r.outcome == sloOverQuota
    check not r.accepted
    check r.steps[^1].peakMemBytes > 0
    check r.quarantine.quarantined
    check not dirExists(r.workspace)

  test "a refused candidate materialises nothing and stays gated":
    echo "P4A-REFUSED"
    let units = @[upperUnit()]
    var a = synth(reqOf(stNim, units))
    a.outcome = soAbortedConflict
    a.files.setLen(0)
    a.abortReason = "spec-conflict:c1"
    let r = runSynthLoop(a, units, cfg("refused"))
    check r.outcome == sloRefused
    check not r.accepted
    check r.steps.len == 0
    check not r.quarantine.quarantined     # nothing existed to quarantine
    check r.gaps.anyIt(it.startsWith("no-product-materialised"))

suite "p4a the gate is closed by ANY single failure":

  test "a quarantined failure keeps synthLoopCanMarkVerified false":
    echo "P4A-GATE-CLOSED"
    let units = @[upperUnit()]
    let broken = "proc guard_alpha(x: int): bool =\n  if not (x <= 200)\n"
    let a = manualArtifact("nim", "alpha", broken, @["c-upper"])
    let r = runSynthLoop(a, units, cfg("gate-closed"))
    check r.outcome == sloCompileFailed
    let subject = "synth:" & a.artifactId
    var l = freshLedger("gate-closed")
    appendSynthLoopEvidence(l, subject, r)
    # the compile step DID execute and produced output, so the foundation's
    # own gate alone would be satisfied — the P4-A contract is what closes it
    check l.canMarkVerified(subject)
    check not synthLoopGatePasses(l, subject)
    check not synthLoopCanMarkVerified(l, subject)

  test "a passing product with an unprobed toolchain stays gated":
    echo "P4A-GATE-TOOL"
    let units = @[upperUnit()]
    let a = synth(reqOf(stNim, units))
    let r = runSynthLoop(a, units, cfg("gate-tool"))
    check r.outcome == sloVerified
    let subject = "synth:" & a.artifactId
    var l = freshLedger("gate-tool")
    appendSynthLoopEvidence(l, subject, r)
    check synthLoopCanMarkVerified(l, subject)
    # drop the toolchain evidence: the product can no longer be attributed
    var l2 = freshLedger("gate-tool2")
    for e in l.entries:
      if e.kind == "toolchain.synthloop": continue
      discard l2.append(runId = e.runId, subject = e.subject, kind = e.kind,
        status = e.status, tool = e.tool, toolVersion = e.toolVersion,
        envFingerprint = e.envFingerprint, inputDigest = e.inputDigest,
        outputDigest = e.outputDigest, exitCode = e.exitCode,
        durationNs = e.durationNs, gaps = e.gaps, verdict = e.verdict)
    check l2.canMarkVerified(subject)
    check not synthLoopGatePasses(l2, subject)
    check not synthLoopCanMarkVerified(l2, subject)
