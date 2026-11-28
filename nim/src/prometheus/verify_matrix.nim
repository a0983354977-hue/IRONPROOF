## M7 — verification matrix and evidence-driven repair, with hard guards.
##
## The matrix is boring on purpose: a PASS with no evidenceSeq is a schema
## violation, an UNVERIFIED that carries evidence is a lie, and a
## requirement with no check is reported uncovered rather than assumed.
##
## Repair guards (I8): if the spec digest or the tests digest moved during a
## repair attempt, the attempt is ABORTED — "adjust the test until it passes"
## is not a repair. Iteration and budget ceilings abort too, keeping the
## evidence of the failed attempt.
##
## Fuzz determinism (G7.4): the seed is recorded and the same seed replays
## the same crash input; minimisation is deterministic.

import std/[json, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./authority

type
  CheckKind* = enum
    ckCompile, ckStatic, ckProperty, ckBoundary, ckFuzz, ckProof

  CheckStatus* = enum
    csPass, csFail, csUnverified

  Check* = object
    checkId*: string
    kind*: CheckKind
    status*: CheckStatus
    evidenceSeq*: int          ## -1 = none; PASS/FAIL require >= 0
    seed*: int64

  VerificationMatrix* = object
    requirementId*: string
    checks*: seq[Check]

  RepairProposal* = object
    attemptId*: string
    iteration*: int
    budgetSpent*: int
    specDigestAtStart*: Digest
    testsDigestAtStart*: Digest
    files*: seq[string]
    diffDigest*: Digest

  RepairVerdict* = enum
    rvApply, rvAbortImmutable, rvAbortBudget, rvAbortNoRevision

  RepairScreen* = object
    verdict*: RepairVerdict
    reason*: string

  RepairRecord* = object
    attemptId*: string
    iteration*: int
    budgetSpent*: int
    specDigestAtStart*: Digest
    testsDigestAtStart*: Digest
    diffDigest*: Digest
    verificationResultSeq*: int   ## written by the verifier, not the repairer
    outcome*: string

  FuzzRun* = object
    seed*: int64
    iterations*: int
    found*: bool
    crashInput*: int64
    minimizedInput*: int64
    digest*: Digest

proc toStr*(k: CheckKind): string =
  case k
  of ckCompile: "compile"
  of ckStatic: "static"
  of ckProperty: "property"
  of ckBoundary: "boundary"
  of ckFuzz: "fuzz"
  of ckProof: "proof"

proc toStr*(s: CheckStatus): string =
  case s
  of csPass: "PASS"
  of csFail: "FAIL"
  of csUnverified: "UNVERIFIED"

proc toStr*(v: RepairVerdict): string =
  case v
  of rvApply: "apply"
  of rvAbortImmutable: "abort_immutable"
  of rvAbortBudget: "abort_budget"
  of rvAbortNoRevision: "abort_no_revision"

# ---------------------------------------------------------------------------
# Matrix validation — the report generator's hard gate
# ---------------------------------------------------------------------------

proc validateMatrix*(m: VerificationMatrix) =
  require(m.requirementId.strip() != "", "requirementId",
          "verification matrix without a requirement id")
  require(m.checks.len > 0, "checks",
          "requirement " & m.requirementId & " has no checks (UNVERIFIED, not empty)")
  var seen = initHashSet[string]()
  for c in m.checks:
    require(c.checkId.strip() != "", "checkId", "check without an id")
    require(c.checkId notin seen, "checkId", "duplicate check id " & c.checkId)
    seen.incl c.checkId
    case c.status
    of csPass, csFail:
      require(c.evidenceSeq >= 0, "evidenceSeq",
              "check " & c.checkId & " is " & toStr(c.status) &
              " without evidence (zero-simulation)")
    of csUnverified:
      require(c.evidenceSeq < 0, "evidenceSeq",
              "check " & c.checkId &
              " claims UNVERIFIED but carries evidence")

proc statuses*(m: VerificationMatrix): seq[CheckStatus] =
  for c in m.checks: result.add c.status

proc allPass*(m: VerificationMatrix): bool =
  if m.checks.len == 0: return false
  for c in m.checks:
    if c.status != csPass: return false
  true

proc requirementCovered*(m: VerificationMatrix): bool =
  for c in m.checks:
    if c.status == csPass: return true
  false

proc uncoveredRequirements*(mats: seq[VerificationMatrix],
                            requirements: seq[string]): seq[string] =
  ## G7.1: a requirement with no matrix or no PASS is reported, never
  ## silently counted as covered.
  for r in requirements:
    var found = false
    for m in mats:
      if m.requirementId == r and m.requirementCovered():
        found = true
    if not found: result.add r

proc isConverged*(m: VerificationMatrix,
                  reruns: seq[seq[CheckStatus]]): bool =
  ## G7.5: all checks PASS and two reruns match the original status vector.
  if not m.allPass(): return false
  if reruns.len < 2: return false
  let base = m.statuses()
  for r in reruns:
    if r != base: return false
  true

# ---------------------------------------------------------------------------
# Repair guard
# ---------------------------------------------------------------------------

proc screenRepair*(p: RepairProposal, specNow, testsNow: Digest,
                   maxIterations, budget: int): RepairScreen =
  ## Order matters: a budget breach is reported before immutability so the
  ## operator sees the resource story first; both abort.
  if p.iteration > maxIterations:
    return RepairScreen(verdict: rvAbortBudget,
      reason: "max_iterations_exceeded:" & $p.iteration & ">" & $maxIterations)
  if p.budgetSpent > budget:
    return RepairScreen(verdict: rvAbortBudget,
      reason: "budget_exceeded:" & $p.budgetSpent & ">" & $budget)
  if p.specDigestAtStart != specNow:
    return RepairScreen(verdict: rvAbortImmutable, reason: "spec_changed")
  if p.testsDigestAtStart != testsNow:
    return RepairScreen(verdict: rvAbortImmutable, reason: "tests_changed")
  if p.files.len == 0:
    return RepairScreen(verdict: rvAbortNoRevision, reason: "no_files_proposed")
  RepairScreen(verdict: rvApply, reason: "guards_passed")

proc recordRepairResult*(store: AuthorityStore, cap: Capability,
                         p: RepairProposal, evidenceSeq: int,
                         outcome: string): RepairRecord =
  ## Only the verifier capability may attach a verification result.
  requireVerifier(store, cap)
  require(evidenceSeq >= 0, "evidenceSeq",
          "repair outcome without evidence")
  RepairRecord(attemptId: p.attemptId, iteration: p.iteration,
               budgetSpent: p.budgetSpent,
               specDigestAtStart: p.specDigestAtStart,
               testsDigestAtStart: p.testsDigestAtStart,
               diffDigest: p.diffDigest, verificationResultSeq: evidenceSeq,
               outcome: outcome)

# ---------------------------------------------------------------------------
# Deterministic fuzz replay
# ---------------------------------------------------------------------------

proc runFuzz*(target: proc(input: int64): bool {.closure.}, seed: int64,
              iterations: int): FuzzRun =
  ## `target` returns true when the input triggers the failure. The LCG is
  ## fixed, so a seed reproduces the exact same input sequence.
  result.seed = seed
  result.minimizedInput = 0
  var state = cast[uint64](seed) + 0x9E3779B97F4A7C15'u64
  for i in 0 ..< iterations:
    state = state * 6364136223846793005'u64 + 1442695040888963407'u64
    let v = int64(state mod 20_000'u64) - 10_000'i64
    if target(v):
      result.found = true
      result.crashInput = v
      result.iterations = i + 1
      break
  if not result.found:
    result.iterations = iterations
    result.minimizedInput = 0
  else:
    var m = result.crashInput
    var guard = 0
    var improved = true
    while improved and guard < 128:
      improved = false
      inc guard
      let half = m div 2
      if half != m and target(half):
        m = half
        improved = true
    result.minimizedInput = m
  let body = %*{"seed": seed, "iterations": result.iterations,
                "found": result.found, "crash": result.crashInput,
                "minimized": result.minimizedInput}
  result.digest = contentDigestJson(body)
