## Phase 2.5 / Goal 1 tests — REAL compilation and REAL execution of
## synthesized candidates (GAP-116).
##
## Every "passed" here comes from a compiler process and a test process that
## actually ran. Negative cases prove the sandbox does not accept a product
## that failed to compile or disagrees with the reference interpreter.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m6_exec.nim

import std/[os, strutils, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

let root = getCurrentDir() / "out" / "m6e"

## The bundled Nim toolchain lives at a host-specific path: Windows ships
## `nim-2.2.12/bin/nim.exe`, Linux ships `nim-2.2.12-linux/bin/nim`. The
## interpreter name differs too (`python` vs `python3`). Keep every engine
## test on the host's REAL toolchain rather than a Windows-guessed path.
const nimBin =
  when defined(windows): "nim.exe" else: "nim"
const nimVerDir =
  when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
const pyExe =
  when defined(windows): "python" else: "python3"
let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir /
             "bin" / nimBin

proc cfg(tag: string): SandboxConfig =
  SandboxConfig(runId: RunId("sbx-" & tag), root: root / tag,
                nimExe: nimExe, pythonExe: pyExe,
                compileTimeoutMs: 180_000, runTimeoutMs: 30_000)

proc unitOf(id: string, nodes, cons: seq[string],
            requires: seq[Expr],
            params: seq[(string, string)] = @[("x", "int")]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: nodes, constraints: cons,
            params: params, requires: requires)

proc sampleUnits(): seq[SynthUnit] =
  @[unitOf("alpha", @["ir-1"], @["c-upper"],
           @[binE("<=", varE("x"), intE(200))]),
    unitOf("beta", @["ir-2"], @["c-lower"],
           @[binE(">=", varE("x"), intE(5))])]

proc reqOf(t: SynthTarget, units: seq[SynthUnit]): SynthRequest =
  SynthRequest(specId: "IR-M6E", target: t, units: units, nodeBudget: 64)

proc manualArtifact(target: string, unitId, content: string,
                    cons: seq[string]): SynthesisArtifact =
  ## Hand-built artifact with a *correct* digest: used to test the sandbox's
  ## semantic and compile checks, not the synthesizer's binding checks.
  let ext = if target == "nim": ".nim" else: ".py"
  SynthesisArtifact(
    artifactId: "art-manual-" & unitId, targetLanguage: target,
    files: @[SynthFile(path: "guard_" & unitId & ext,
                       digest: Digest(sha256Hex(content)), content: content)],
    bindings: @[Binding(unit: unitId, irSpecNodeIds: @["ir-1"],
                        constraints: cons)],
    searchStats: SearchStats(nodesExplored: 1, budget: 10, hitLimit: false),
    outcome: soCandidate)

suite "m6e real compile + real differential run (nim backend)":

  test "a synthesized nim candidate compiles and the guard agrees":
    let units = sampleUnits()
    let a = synth(reqOf(stNim, units))
    check a.outcome == soCandidate
    let r = compileAndTest(a, units, cfg("nim-ok"))
    check r.outcome == sboPassed
    check r.accepted
    check r.steps.len == 2
    check r.steps[0].step == "compile"
    check r.steps[0].status == esCompleted
    check r.steps[0].exitCode == 0
    check r.steps[1].step == "test"
    check r.steps[1].exitCode == 0
    check r.casesRun > 0
    check r.casesPassed == r.casesRun
    check r.steps[1].stdoutTail.contains("FAILED 0")
    check acceptedFiles(a, r).len == a.files.len
    check fileExists(r.workspace / "smoke.exe")

  test "the ledger records both real steps and only a passing test opens the gate":
    let units = sampleUnits()
    let a = synth(reqOf(stNim, units))
    let r = compileAndTest(a, units, cfg("nim-ledger"))
    let path = root / "nim-ledger.jsonl"
    if fileExists(path): removeFile(path)
    if fileExists(path & ".anchor"): removeFile(path & ".anchor")
    var l = openLedger(path)
    appendSandboxEvidence(l, "task:T-1", r)
    check l.verify() == 2
    check l.entries[0].kind == "compile.sandbox"
    check l.entries[1].kind == "test.sandbox"
    check sandboxGatePasses(l, "task:T-1")

  test "a python candidate compiles and the guard agrees":
    let units = sampleUnits()
    let a = synth(reqOf(stPython, units))
    check a.outcome == soCandidate
    let r = compileAndTest(a, units, cfg("py-ok"))
    check r.outcome == sboPassed
    check r.accepted
    check r.steps.len == 2
    check r.casesPassed == r.casesRun
    check acceptedFiles(a, r).len == a.files.len

suite "m6e refusals and failures are never deliverables":

  test "a non-candidate artifact is refused before any process starts":
    let units = sampleUnits()
    var a = synth(reqOf(stNim, units))
    a.outcome = soAbortedConflict
    a.files.setLen(0)
    a.abortReason = "spec-conflict:c1"
    let r = compileAndTest(a, units, cfg("noncand"))
    check r.outcome == sboRefused
    check r.steps.len == 0
    check not r.accepted
    check acceptedFiles(a, r).len == 0

  test "an artifact that does not bind the request is refused":
    let units = sampleUnits()
    var a = synth(reqOf(stNim, units))
    a.bindings[0].constraints = @["c-other"]
    let r = compileAndTest(a, units, cfg("unbound"))
    check r.outcome == sboRefused
    check r.reason.contains("does not bind unit alpha")
    check r.steps.len == 0

  test "a syntax error is a compile failure with zero deliverables":
    let units = @[unitOf("alpha", @["ir-1"], @["c-upper"],
                         @[binE("<=", varE("x"), intE(200))])]
    let broken = "proc guard_alpha(x: int): bool =\n  if not (x <= 200)\n"
    let a = manualArtifact("nim", "alpha", broken, @["c-upper"])
    let r = compileAndTest(a, units, cfg("compile-fail"))
    check r.outcome == sboCompileFailed
    check not r.accepted
    check r.steps.len == 1
    check r.steps[0].step == "compile"
    check r.steps[0].exitCode != 0
    check r.steps[0].stderrTail.len > 0
    check acceptedFiles(a, r).len == 0

  test "a semantic mismatch is caught by the differential harness":
    let units = @[unitOf("alpha", @["ir-1"], @["c-upper"],
                         @[binE("<=", varE("x"), intE(200))])]
    # compiles fine, but implements a different bound than the constraint
    let wrong = "proc guard_alpha(x: int): bool =\n" &
                "  ## ir: ir-1 | constraints: c-upper\n" &
                "  if not (x <= 999):\n    return false\n  true\n"
    let a = manualArtifact("nim", "alpha", wrong, @["c-upper"])
    let r = compileAndTest(a, units, cfg("semantic-fail"))
    check r.outcome == sboTestFailed
    check not r.accepted
    check r.casesPassed < r.casesRun
    check r.steps[1].stdoutTail.contains("CASE-FAIL")
    check acceptedFiles(a, r).len == 0

  test "an unsupported parameter type refuses instead of pretending to test":
    let units = @[unitOf("alpha", @["ir-1"], @["c-upper"],
                         @[binE("<=", varE("x"), intE(200))],
                         params = @[("x", "float")])]
    let src = "def guard_alpha(x: float) -> bool:\n" &
              "    # ir: ir-1 | constraints: c-upper\n" &
              "    return x <= 200\n"
    let a = manualArtifact("python", "alpha", src, @["c-upper"])
    let r = compileAndTest(a, units, cfg("param-refusal"))
    check r.outcome == sboRefused
    check r.reason.contains("refuses param type float")
    check r.steps.len == 0
    check acceptedFiles(a, r).len == 0

  test "a tampered artifact is refused before compilation":
    let units = sampleUnits()
    var a = synth(reqOf(stNim, units))
    a.files[0].content = a.files[0].content & "\n# edited\n"
    let r = compileAndTest(a, units, cfg("tampered"))
    check r.outcome == sboRefused
    check r.reason.contains("digest mismatch")
    check r.steps.len == 0
