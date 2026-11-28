## M7 tests — verification matrix gates, repair guards, fuzz replay.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m7_verify.nim

import std/[strutils, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

proc ck(id: string, st: CheckStatus, ev: int,
        kind: CheckKind = ckProperty): Check =
  Check(checkId: id, kind: kind, status: st, evidenceSeq: ev)

proc mat(req: string, checks: seq[Check]): VerificationMatrix =
  VerificationMatrix(requirementId: req, checks: checks)

proc goodMat(req: string): VerificationMatrix =
  mat(req, @[ck(req & "-c1", csPass, 3), ck(req & "-c2", csPass, 4, ckCompile)])

proc prop(x: int64): bool = x mod 97 == 0
proc never(x: int64): bool = false

suite "m7 verification matrix (G7.1: no PASS without evidence)":

  test "a valid matrix passes validation":
    validateMatrix(goodMat("REQ-1"))

  test "a PASS without evidence is refused":
    expectRaises(SchemaViolation) do:
      validateMatrix(mat("REQ-1", @[ck("c1", csPass, -1)]))

  test "an UNVERIFIED that carries evidence is refused":
    expectRaises(SchemaViolation) do:
      validateMatrix(mat("REQ-1", @[ck("c1", csUnverified, 3)]))

  test "a FAIL without evidence is refused":
    expectRaises(SchemaViolation) do:
      validateMatrix(mat("REQ-1", @[ck("c1", csFail, -1)]))

  test "duplicate check ids are refused":
    expectRaises(SchemaViolation) do:
      validateMatrix(mat("REQ-1", @[ck("c1", csPass, 1), ck("c1", csPass, 2)]))

  test "an empty matrix is refused (UNVERIFIED, not silent)":
    expectRaises(SchemaViolation) do:
      validateMatrix(mat("REQ-1", @[]))

  test "uncovered requirements are listed explicitly":
    let mats = @[goodMat("REQ-1"),
                 mat("REQ-3", @[ck("REQ-3-c1", csUnverified, -1)])]
    let unc = uncoveredRequirements(mats, @["REQ-1", "REQ-2", "REQ-3"])
    check unc == @["REQ-2", "REQ-3"]

suite "m7 convergence (G7.5) with flaky detection":

  test "three identical all-PASS runs converge":
    let m = goodMat("REQ-1")
    check m.isConverged(@[m.statuses(), m.statuses()])

  test "a single rerun is not enough":
    let m = goodMat("REQ-1")
    check not m.isConverged(@[m.statuses()])

  test "a divergent rerun is not converged":
    let m = goodMat("REQ-1")
    check not m.isConverged(@[m.statuses(), @[csPass, csUnverified]])

  test "a failing check never converges":
    let m = mat("REQ-1", @[ck("c1", csFail, 3)])
    check not m.isConverged(@[m.statuses(), m.statuses()])

suite "m7 repair guards (G7.3: spec and tests are immutable)":

  proc proposal(): RepairProposal =
    RepairProposal(attemptId: "a1", iteration: 1, budgetSpent: 10,
                   specDigestAtStart: Digest("spec-a"),
                   testsDigestAtStart: Digest("tests-a"),
                   files: @["src/a.nim"], diffDigest: Digest("diff"))

  test "a clean attempt may apply":
    let p = proposal()
    let s = screenRepair(p, Digest("spec-a"), Digest("tests-a"), 3, 100)
    check s.verdict == rvApply

  test "a changed spec digest aborts the attempt":
    let p = proposal()
    let s = screenRepair(p, Digest("spec-b"), Digest("tests-a"), 3, 100)
    check s.verdict == rvAbortImmutable
    check s.reason == "spec_changed"

  test "deleting or relaxing a test aborts the attempt":
    let p = proposal()
    let s = screenRepair(p, Digest("spec-a"), Digest("tests-b"), 3, 100)
    check s.verdict == rvAbortImmutable
    check s.reason == "tests_changed"

  test "an iteration overrun aborts":
    var p = proposal()
    p.iteration = 4
    let s = screenRepair(p, Digest("spec-a"), Digest("tests-a"), 3, 100)
    check s.verdict == rvAbortBudget
    check s.reason.startsWith("max_iterations_exceeded")

  test "a budget overrun aborts":
    var p = proposal()
    p.budgetSpent = 101
    let s = screenRepair(p, Digest("spec-a"), Digest("tests-a"), 3, 100)
    check s.verdict == rvAbortBudget

  test "an empty revision is not a repair":
    var p = proposal()
    p.files = @[]
    let s = screenRepair(p, Digest("spec-a"), Digest("tests-a"), 3, 100)
    check s.verdict == rvAbortNoRevision

suite "m7 authority separation (G7.6)":

  test "only the verifier may attach a verification result":
    var store = newAuthorityStore()
    let verifier = store.issue(arVerifier)
    let repairer = store.issue(arRepair)
    let p = RepairProposal(attemptId: "a1", iteration: 1, budgetSpent: 5,
                           specDigestAtStart: Digest("s"),
                           testsDigestAtStart: Digest("t"),
                           files: @["a"], diffDigest: Digest("d"))
    let rec = recordRepairResult(store, verifier, p, 7, "IMPROVED")
    check rec.verificationResultSeq == 7
    check rec.outcome == "IMPROVED"
    expectRaises(PrometheusError) do:
      discard recordRepairResult(store, repairer, p, 8, "IMPROVED")

  test "a verification result without evidence is refused":
    var store = newAuthorityStore()
    let verifier = store.issue(arVerifier)
    let p = RepairProposal(attemptId: "a1", iteration: 1, budgetSpent: 5,
                           specDigestAtStart: Digest("s"),
                           testsDigestAtStart: Digest("t"),
                           files: @["a"], diffDigest: Digest("d"))
    expectRaises(SchemaViolation) do:
      discard recordRepairResult(store, verifier, p, -1, "IMPROVED")

suite "m7 fuzz replay (G7.4: same seed, same crash)":

  test "a seed reproduces the same crash input and digest":
    let a = runFuzz(prop, 42, 5_000)
    let b = runFuzz(prop, 42, 5_000)
    let c = runFuzz(prop, 42, 5_000)
    check a.found
    check a.crashInput == b.crashInput
    check b.crashInput == c.crashInput
    check a.digest == b.digest
    check a.digest == c.digest
    check a.minimizedInput mod 97 == 0
    check abs(a.minimizedInput) <= abs(a.crashInput)

  test "a different seed gives a different run identity":
    let a = runFuzz(prop, 42, 5_000)
    let b = runFuzz(prop, 43, 5_000)
    check a.digest != b.digest

  test "a clean target reports not-found with a stable digest":
    let a = runFuzz(never, 7, 1_000)
    let b = runFuzz(never, 7, 1_000)
    check not a.found
    check a.iterations == 1_000
    check a.digest == b.digest
