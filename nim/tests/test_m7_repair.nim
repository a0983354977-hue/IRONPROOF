## Phase 2.5 / Goal 1 tests — the repair loop on a REAL project directory with
## a REAL failing test (GAP-117): locate -> patch -> rerun -> rollback.
##
## The fixture (`nim/fixtures/repair_repo`) is a small but genuine Nim project
## whose test suite fails because REQ-CLAMP-1 is violated. Nothing is stubbed:
## every "passed" and every "rolled back" is backed by a compiler/test process
## and a byte-level tree digest.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m7_repair.nim

import std/[os, strutils, unittest]
import ../src/prometheus/prometheus

let root = getCurrentDir() / "out" / "m7r"
let fixture = getCurrentDir() / "fixtures" / "repair_repo"
## Host-specific Nim toolchain path (Windows `nim-2.2.12`, Linux
## `nim-2.2.12-linux`); the repair loop must drive the REAL compiler.
const nimBin =
  when defined(windows): "nim.exe" else: "nim"
const nimVerDir =
  when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir /
             "bin" / nimBin

const
  buggy = "proc clampAdd*(a, b, limit: int): int =\n  a + b\n"
  offByOne = "proc clampAdd*(a, b, limit: int): int =\n  a + b + 1\n"
  fixedClamp = "proc clampAdd*(a, b, limit: int): int =\n  min(a + b, limit)\n"

proc cfgFor(tag: string, fixtureRoot: string = fixture): RepairLoopConfig =
  let repo = root / ("repo-" & tag)
  RepairLoopConfig(
    runId: RunId("repair-" & tag), repoRoot: repo, fixtureRoot: fixtureRoot,
    snapshotDir: root / ("snap-" & tag),
    testArgv: @[nimExe, "c", "-r", "--hints:off", "--warnings:off",
                "--nimcache:" & (repo / "nimcache"),
                # Emit the test binary into nimcache (a skipped dir). On POSIX
                # the default output `tests/test_calc` has no extension, so it
                # would otherwise be seen as an immutable-tests change.
                "-o:" & (repo / "nimcache" / "test_calc"),
                "tests/test_calc.nim"],
    specDir: "spec", testsDir: "tests", timeoutMs: 180_000,
    maxIterations: 3)

proc patch(id, content: string): Patch =
  Patch(attemptId: id, files: @[("src/calc.nim", content)])

suite "m7r repair loop: real locate, patch, rerun, rollback":

  test "a wrong candidate is rolled back, the next one repairs the suite":
    let cfg = cfgFor("happy")
    let r = runRepairLoop(cfg, @[patch("c1", offByOne), patch("c2", fixedClamp)])
    check r.outcome == "REPAIRED"
    check r.reason == "repaired_by:c2"
    check r.iterations.len == 2
    check r.iterations[0].outcome == "REGRESSED"
    check r.iterations[0].rolledBack
    check r.iterations[0].snapshotAfter == r.snapshotDigest
    check r.iterations[0].afterStatus == esCompleted
    check r.iterations[0].afterStatus == esCompleted
    check r.iterations[1].outcome == "IMPROVED"
    check not r.iterations[1].rolledBack
    check r.iterations[1].reason == "suite_passed_twice"
    # the live tree really contains the repaired source
    let live = readFile(cfg.repoRoot / "src" / "calc.nim")
    check live.contains("min(a + b, limit)")
    # the spec and tests trees were never touched
    check treeDigest(cfg.repoRoot / "spec") == r.specDigest
    check treeDigest(cfg.repoRoot / "tests") == r.testsDigest
    check r.finalDigest != r.snapshotDigest

  test "when every candidate fails the tree is restored byte-identically":
    let cfg = cfgFor("allfail")
    let r = runRepairLoop(cfg,
      @[patch("c1", offByOne), patch("c2", "proc clampAdd*(a, b, limit: int): int =\n  a + b - 1\n")])
    check r.outcome == "ABORTED"
    check r.reason == "all_candidates_failed"
    check r.iterations.len == 2
    for it in r.iterations:
      check it.rolledBack
      check it.snapshotAfter == r.snapshotDigest
    check r.finalDigest == r.snapshotDigest
    check readFile(cfg.repoRoot / "src" / "calc.nim") == readFile(fixture / "src" / "calc.nim")

  test "a patch that targets the tests tree is aborted before it is written":
    let cfg = cfgFor("protected")
    let bad = Patch(attemptId: "c1",
                    files: @[("tests/test_calc.nim",
                              "import std/os\necho \"TESTS OK 0\"\nquit(0)\n")])
    let r = runRepairLoop(cfg, @[bad])
    check r.outcome == "ABORTED"
    check r.reason == "patch_targets_protected_tree"
    check r.iterations.len == 1
    check r.iterations[0].outcome == "ABORTED"
    check r.iterations[0].evidence.len == 1     # only the locate run happened
    check treeDigest(cfg.repoRoot / "tests") == r.testsDigest

  test "a project with a passing suite is not 'repaired'":
    let good = root / "fixture-fixed"
    if dirExists(good): removeDir(good)
    createDir(good / "src")
    createDir(good / "spec")
    createDir(good / "tests")
    writeFile(good / "src" / "calc.nim", fixedClamp)
    writeFile(good / "spec" / "requirements.md",
              readFile(fixture / "spec" / "requirements.md"))
    writeFile(good / "tests" / "test_calc.nim",
              readFile(fixture / "tests" / "test_calc.nim"))
    let cfg = cfgFor("nofail", good)
    let r = runRepairLoop(cfg, @[patch("c1", buggy)])
    check r.outcome == "ABORTED"
    check r.reason == "no_failure_to_repair"
    check r.iterations.len == 0

  test "repair evidence lands in the ledger with the real run statuses":
    let cfg = cfgFor("evidence")
    let r = runRepairLoop(cfg, @[patch("c1", offByOne)])
    let path = root / "evidence.jsonl"
    if fileExists(path): removeFile(path)
    if fileExists(path & ".anchor"): removeFile(path & ".anchor")
    var l = openLedger(path)
    appendRepairEvidence(l, "task:T-7", r)
    check l.verify() == l.entries.len
    check l.entries.len == 2        # locate + one failed attempt
    for e in l.entries:
      check e.kind == "test.repair"
    check l.entries[0].verdict == "REGRESSED"
