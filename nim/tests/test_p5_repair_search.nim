## P5-A tests — the rule-driven autonomous repair search.
##
## Each repair claim is backed by the same real machinery as M7: a genuine
## failing Nim suite, a genuine patch write, genuine reruns, and a
## byte-identical rollback when the candidate cannot satisfy the frozen suite.
##
## The point of these tests is that NO candidate list is supplied by the
## caller: the search derives it from the spec text, the source text and the
## real failure output.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p5_repair_search.nim

import std/[os, strutils, unittest]
import ../src/prometheus/prometheus

const
  nimBin = when defined(windows): "nim.exe" else: "nim"
  nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"

let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir / "bin" / nimBin
let root = getCurrentDir() / "out" / "p5repair"
let fixtures = getCurrentDir() / "fixtures"

proc cfgFor(tag, fixtureName, testFile, binName: string,
            maxCandidates = 4): RepairSearchConfig =
  let repo = root / ("repo-" & tag)
  RepairSearchConfig(
    repair: RepairLoopConfig(
      runId: RunId("p5a-" & tag), repoRoot: repo,
      fixtureRoot: fixtures / fixtureName,
      snapshotDir: root / ("snap-" & tag),
      testArgv: @[nimExe, "c", "-r", "--hints:off", "--warnings:off",
                  "--nimcache:" & (repo / "nimcache"),
                  "-o:" & (repo / "nimcache" / binName), testFile],
      specDir: "spec", testsDir: "tests", timeoutMs: 180_000,
      maxIterations: 4),
    maxCandidates: maxCandidates)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".evidence.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  openLedger(p)

suite "p5a the search derives candidates from the spec and the failure":

  test "a missing upper clamp is diagnosed, proposed, repaired and gated":
    echo "P5A-CLAMP"
    let cfg = cfgFor("clamp", "repair_repo", "tests/test_calc.nim", "test_calc")
    let r = runRepairSearch(cfg)
    check r.outcome == rsoRepaired
    check r.diagnostics.len >= 1
    check r.candidates.len == 1
    check r.candidates[0].ruleId == "r-upper-clamp"
    check r.candidates[0].procName == "clampAdd"
    check r.repair.outcome == "REPAIRED"
    check r.repair.iterations.len == 1
    let live = readFile(cfg.repair.repoRoot / "src" / "calc.nim")
    check live.contains("min((a + b), limit)")
    # the frozen trees were never touched
    check treeDigest(cfg.repair.repoRoot / "spec") == r.repair.specDigest
    check treeDigest(cfg.repair.repoRoot / "tests") == r.repair.testsDigest
    # evidence: diagnose + candidate + outcome + the real suite runs
    let subject = "task:T-P5A-CLAMP"
    var l = freshLedger("clamp")
    appendRepairSearchEvidence(l, subject, r)
    check l.verify() == l.entries.len
    check repairSearchGatePasses(l, subject)
    check repairSearchCanMarkRepaired(l, subject)

  test "an unguarded zero divisor is repaired without a preset script":
    echo "P5A-DIV"
    let cfg = cfgFor("div", "repair_repo_div", "tests/test_div.nim", "test_div")
    let r = runRepairSearch(cfg)
    check r.outcome == rsoRepaired
    check r.candidates.len == 1
    check r.candidates[0].ruleId == "r-zero-divisor-guard"
    check r.repair.outcome == "REPAIRED"
    let live = readFile(cfg.repair.repoRoot / "src" / "safe_div.nim")
    check live.contains("if b == 0:")
    check live.contains("return 0")
    check live.contains("return a div b")

  test "a nil dereference is repaired from the spec's declared fallback":
    echo "P5A-NIL"
    let cfg = cfgFor("nil", "repair_repo_nil", "tests/test_box.nim", "test_box")
    let r = runRepairSearch(cfg)
    check r.outcome == rsoRepaired
    check r.candidates.len == 1
    check r.candidates[0].ruleId == "r-nil-guard"
    let live = readFile(cfg.repair.repoRoot / "src" / "box.nim")
    check live.contains("if b == nil:")
    check live.contains("return \"missing\"")

suite "p5a honest non-results and rollback":

  test "a spec-derived candidate that cannot satisfy the suite is fully rolled back":
    echo "P5A-ROLLBACK"
    let cfg = cfgFor("mismatch", "repair_repo_mismatch",
                     "tests/test_calc.nim", "test_calc")
    let r = runRepairSearch(cfg)
    check r.outcome == rsoAborted
    check r.reason == "all_candidates_failed"
    check r.candidates.len == 1
    check r.repair.iterations.len == 1
    check r.repair.iterations[0].rolledBack
    check r.repair.finalDigest == r.repair.snapshotDigest
    let fixture = fixtures / "repair_repo_mismatch"
    check readFile(cfg.repair.repoRoot / "src" / "calc.nim") ==
          readFile(fixture / "src" / "calc.nim")
    let subject = "task:T-P5A-ROLLBACK"
    var l = freshLedger("mismatch")
    appendRepairSearchEvidence(l, subject, r)
    check not repairSearchGatePasses(l, subject)
    check not repairSearchCanMarkRepaired(l, subject)

  test "no rule applies -> NO_CANDIDATE with the unsupported nodes named":
    echo "P5A-NOCAND"
    let files = @[("src/vague.nim",
                   "proc vague*(x: int): int =\n  x * 2\n")]
    let spec = "# REQ-VAGUE\n\nsomething fast and stable\n"
    let diags = diagnose(files, spec, "FAIL whatever\n")
    check diags.len == 1
    check diags[0].cls == dcUnsupported
    let cands = proposeRepairs(diags, files, spec)
    check cands.len == 0

  test "an already-satisfied spec proposes nothing (no phantom repair)":
    echo "P5A-ALREADY"
    let files = @[("src/calc.nim",
                   "proc clampAdd*(a, b, limit: int): int =\n" &
                   "  return min((a + b), limit)\n")]
    let spec = "# REQ-CLAMP-1\n\n`clampAdd` returns `min(a + b, limit)`.\n"
    let diags = diagnose(files, spec, "FAIL sum_capped\n")
    let cands = proposeRepairs(diags, files, spec)
    check cands.len == 0

  test "same inputs produce the same ranked candidates and digest":
    echo "P5A-DETERMINISM"
    let src = readFile(fixtures / "repair_repo" / "src" / "calc.nim")
    let spec = readFile(fixtures / "repair_repo" / "spec" / "requirements.md")
    let files = @[("src/calc.nim", src)]
    let d1 = diagnose(files, spec, "FAIL sum_capped\n")
    let c1 = proposeRepairs(d1, files, spec)
    let d2 = diagnose(files, spec, "FAIL sum_capped\n")
    let c2 = proposeRepairs(d2, files, spec)
    check c1.len == 1
    check c1.len == c2.len
    check candidateSetDigest(c1) == candidateSetDigest(c2)
    check c1[0].ruleId == c2[0].ruleId
    check c1[0].changeDigest == c2[0].changeDigest

  test "a zero candidate budget aborts before any patch is attempted":
    echo "P5A-BUDGET"
    let cfg = cfgFor("budget", "repair_repo", "tests/test_calc.nim",
                     "test_calc", maxCandidates = 0)
    let r = runRepairSearch(cfg)
    check r.outcome == rsoBudget
    check r.candidates.len == 0
    check r.repair.iterations.len == 0
    let fixture = fixtures / "repair_repo"
    check readFile(cfg.repair.repoRoot / "src" / "calc.nim") ==
          readFile(fixture / "src" / "calc.nim")
