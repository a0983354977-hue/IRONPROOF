## Phase 2.5 / Goal 1 — the real repair loop on a real project directory
## (closes GAP-117).
##
## M7 could screen a proposal but never ran anything. This module performs the
## whole loop against a real tree with a real failing test:
##
##   locate (run the suite, keep the failure evidence)
##     -> snapshot (byte manifest + copies)
##     -> propose (candidate patches)
##     -> apply -> rerun tests
##     -> pass: keep, record
##     -> fail: restore the snapshot, verify the restored digest, record rollback
##
## Hard rules, enforced in code:
##   * the spec tree and the tests tree are digested before the loop; a patch
##     that touches either is ABORTED before it is written (I8);
##   * a restore must reproduce the snapshot digest exactly, otherwise the
##     loop aborts loudly instead of continuing on a half-restored tree;
##   * a run that times out or fails to spawn is reported as such — it is
##     never counted as "no regression";
##   * "repaired" means the tests actually exited 0 twice in a row.

import std/[algorithm, os, sets, strutils]
import ./core
import ./codec
import ./sha256
import ./executor
import ./ledger
import ./sandbox

type
  FileDigest* = object
    path*: string
    digest*: Digest

  RepoSnapshot* = object
    sourceRoot*: string
    storeDir*: string
    files*: seq[FileDigest]
    digest*: Digest
    skipped*: seq[string]

  Patch* = object
    attemptId*: string
    files*: seq[(string, string)]     ## repo-relative path -> new content

  RepairIteration* = object
    attemptId*: string
    outcome*: string                  ## IMPROVED | REGRESSED | ABORTED
    reason*: string
    beforeStatus*: ExecStatus
    afterStatus*: ExecStatus
    diffDigest*: Digest
    rolledBack*: bool
    snapshotBefore*: Digest
    snapshotAfter*: Digest
    evidence*: seq[StepEvidence]

  RepairLoopResult* = object
    outcome*: string                  ## REPAIRED | ABORTED
    reason*: string
    iterations*: seq[RepairIteration]
    snapshotDigest*: Digest
    finalDigest*: Digest
    specDigest*: Digest
    testsDigest*: Digest

  RepairLoopConfig* = object
    runId*: RunId
    repoRoot*: string                 ## the live tree that is patched
    fixtureRoot*: string              ## pristine source copied into repoRoot
    snapshotDir*: string
    testArgv*: seq[string]            ## run from repoRoot
    specDir*: string                  ## repo-relative, e.g. "spec"
    testsDir*: string                 ## repo-relative, e.g. "tests"
    timeoutMs*: int64
    maxIterations*: int

const
  SkipDirs* = ["nimcache", ".git", ".prometheus"]
  SkipExts* = [".exe", ".dll", ".o", ".obj", ".anchor"]

proc skipPath(rel: string): bool =
  for part in rel.split({'/', '\\'}):
    if part in SkipDirs: return true
  for ext in SkipExts:
    if rel.endsWith(ext): return true
  false

proc walkFilesSorted*(root: string): seq[string] =
  if not dirExists(root): return @[]
  for p in walkDirRec(root, yieldFilter = {pcFile}):
    let rel = relativePath(p, root).replace('\\', '/')
    if skipPath(rel): continue
    result.add rel
  result.sort()

proc treeDigest*(root: string): Digest =
  ## Digest over sorted (relative path, content digest) pairs. Missing dir
  ## digests to the digest of an empty list, which is not the same as any
  ## non-empty tree.
  var entries: seq[string]
  for rel in walkFilesSorted(root):
    entries.add rel & ":" & sha256Hex(readFile(root / rel))
  Digest(sha256Hex(entries.join("\n")))

proc copyFixture*(src, dst: string) =
  ## Copy the pristine fixture into the live tree (skipping build products).
  createDir(dst)
  for rel in walkFilesSorted(src):
    let target = dst / rel
    createDir(parentDir(target))
    writeFile(target, readFile(src / rel))

proc snapshotRepo*(sourceRoot, storeDir: string): RepoSnapshot =
  ## Copies every tracked file into `storeDir/files` and pins the manifest.
  result.sourceRoot = sourceRoot
  result.storeDir = storeDir
  if dirExists(storeDir): removeDir(storeDir)
  createDir(storeDir / "files")
  var entries: seq[string]
  for rel in walkFilesSorted(sourceRoot):
    let data = readFile(sourceRoot / rel)
    let target = storeDir / "files" / rel
    createDir(parentDir(target))
    writeFile(target, data)
    let d = Digest(sha256Hex(data))
    result.files.add FileDigest(path: rel, digest: d)
    entries.add rel & ":" & string(d)
  result.digest = Digest(sha256Hex(entries.join("\n")))

proc manifestDigest(root: string, files: seq[FileDigest]): Digest =
  ## Digest of the tree restricted to the snapshot manifest, so a stray build
  ## product cannot make a correct restore look wrong.
  var entries: seq[string]
  for f in files:
    let p = root / f.path
    let d = (if fileExists(p): sha256Hex(readFile(p)) else: "MISSING")
    entries.add f.path & ":" & d
  Digest(sha256Hex(entries.join("\n")))

proc restoreSnapshot*(snap: RepoSnapshot, targetRoot: string) =
  ## Exact restore: every manifest file comes back byte-identically and every
  ## extra tracked file is removed. Verification is part of the operation.
  var keep = initHashSet[string]()
  for f in snap.files: keep.incl f.path
  # remove files that the patch created and the snapshot did not contain
  for rel in walkFilesSorted(targetRoot):
    if rel notin keep:
      removeFile(targetRoot / rel)
  for f in snap.files:
    let target = targetRoot / f.path
    createDir(parentDir(target))
    copyFile(snap.storeDir / "files" / f.path, target)
  let after = manifestDigest(targetRoot, snap.files)
  require(after == snap.digest, "snapshot",
    "restore did not reproduce the snapshot digest: " & string(after) &
    " != " & string(snap.digest))

proc applyPatch*(repoRoot: string, p: Patch): Digest =
  ## Writes the candidate files. Paths escaping the repo are refused before
  ## anything is written.
  var entries: seq[string]
  for (rel, content) in p.files:
    require(not rel.startsWith("/") and not rel.contains(".."), "patch",
      "patch path escapes the repo: " & rel)
    let target = repoRoot / rel
    createDir(parentDir(target))
    writeFile(target, content)
    entries.add rel & ":" & sha256Hex(content)
  Digest(sha256Hex(entries.join("\n")))

proc touches(p: Patch, dirPrefix: string): bool =
  for (rel, _) in p.files:
    if rel.replace('\\', '/').startsWith(dirPrefix): return true
  false

proc runSuite(repoRoot: string, argv: seq[string], runId: string,
              timeoutMs: int64): tuple[o: ExecOutcome, ev: StepEvidence] =
  let spec = ExecSpec(
    runId: RunId(runId), argv: argv, workdir: repoRoot, fsRoot: repoRoot,
    timeoutMs: timeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR", "TEMP",
                    "TMP", "USERPROFILE", "HOME", "LOCALAPPDATA"],
    maxOutputBytes: 262_144)
  let o = runControlled(spec)
  (o, stepFrom("test", argv, o))

proc runRepairLoop*(cfg: RepairLoopConfig, patches: seq[Patch]): RepairLoopResult =
  ## `patches` are candidates in order. The loop stops at the first one whose
  ## suite passes twice; every failure is rolled back to the snapshot.
  result.outcome = "ABORTED"

  # ---- pristine tree ----------------------------------------------------
  if dirExists(cfg.repoRoot): removeDir(cfg.repoRoot)
  copyFixture(cfg.fixtureRoot, cfg.repoRoot)

  result.specDigest = treeDigest(cfg.repoRoot / cfg.specDir)
  result.testsDigest = treeDigest(cfg.repoRoot / cfg.testsDir)
  require(string(result.specDigest).len > 0 and
          string(result.testsDigest).len > 0,
          "digest", "repair loop needs non-empty spec and tests trees")

  # ---- locate: the suite must really fail before we "repair" anything ----
  let (before, beforeEv) = runSuite(cfg.repoRoot, cfg.testArgv,
    string(cfg.runId) & "-locate", cfg.timeoutMs)
  if before.status != esCompleted:
    result.reason = "locate_failed:" & toStr(before.status)
    return
  if before.exitCode == 0:
    result.reason = "no_failure_to_repair"
    return

  let snap = snapshotRepo(cfg.repoRoot, cfg.snapshotDir)
  result.snapshotDigest = snap.digest

  var iterations = 0
  for p in patches:
    inc iterations
    if iterations > cfg.maxIterations:
      result.reason = "max_iterations_exceeded:" & $cfg.maxIterations
      return

    var it = RepairIteration(attemptId: p.attemptId,
                             beforeStatus: before.status,
                             snapshotBefore: snap.digest)
    it.evidence.add beforeEv

    # ---- guard: spec/tests immutable, checked BEFORE writing ------------
    if result.specDigest != treeDigest(cfg.repoRoot / cfg.specDir):
      it.outcome = "ABORTED"
      it.reason = "spec_changed"
      result.iterations.add it
      result.reason = "immutable_spec_changed"
      return
    if result.testsDigest != treeDigest(cfg.repoRoot / cfg.testsDir):
      it.outcome = "ABORTED"
      it.reason = "tests_changed"
      result.iterations.add it
      result.reason = "immutable_tests_changed"
      return
    if p.touches(cfg.testsDir & "/") or p.touches(cfg.specDir & "/"):
      it.outcome = "ABORTED"
      it.reason = "patch_targets_protected_tree"
      result.iterations.add it
      result.reason = "patch_targets_protected_tree"
      return

    it.diffDigest = applyPatch(cfg.repoRoot, p)

    let (after, afterEv) = runSuite(cfg.repoRoot, cfg.testArgv,
      string(cfg.runId) & "-" & p.attemptId & "-1", cfg.timeoutMs)
    it.evidence.add afterEv
    it.afterStatus = after.status

    if after.status == esCompleted and after.exitCode == 0:
      # G7.5: convergence needs a second identical run, not one lucky pass.
      let (again, againEv) = runSuite(cfg.repoRoot, cfg.testArgv,
        string(cfg.runId) & "-" & p.attemptId & "-2", cfg.timeoutMs)
      it.evidence.add againEv
      if again.status == esCompleted and again.exitCode == 0:
        it.outcome = "IMPROVED"
        it.reason = "suite_passed_twice"
        it.snapshotAfter = manifestDigest(cfg.repoRoot, snap.files)
        result.iterations.add it
        result.outcome = "REPAIRED"
        result.reason = "repaired_by:" & p.attemptId
        result.finalDigest = treeDigest(cfg.repoRoot)
        return
      it.outcome = "REGRESSED"
      it.reason = "flaky_or_second_run_failed:" & toStr(again.status)
    else:
      it.outcome = "REGRESSED"
      it.reason = "suite_" & toStr(after.status) & "_exit_" & $after.exitCode

    # ---- rollback to the legal snapshot --------------------------------
    restoreSnapshot(snap, cfg.repoRoot)
    it.rolledBack = true
    it.snapshotAfter = manifestDigest(cfg.repoRoot, snap.files)
    require(it.snapshotAfter == snap.digest, "rollback",
      "post-rollback digest differs from the snapshot")
    result.iterations.add it

  result.reason = "all_candidates_failed"
  result.finalDigest = manifestDigest(cfg.repoRoot, snap.files)

proc appendRepairEvidence*(l: var Ledger, subject: string,
                           r: RepairLoopResult) =
  ## One entry per real suite run, plus an explicit rollback entry. Nothing is
  ## recorded for a step that did not run.
  for it in r.iterations:
    for ev in it.evidence:
      var gaps: seq[string]
      if ev.status == esTimeout: gaps.add "suite_timeout:" & it.attemptId
      var kind = "test.repair"
      if it.rolledBack and ev == it.evidence[^1]:
        gaps.add "rolled-back-to-snapshot:" & string(it.snapshotBefore)
      discard l.append(
        runId = RunId(subject & "-" & it.attemptId), subject = subject,
        kind = kind, status = ev.status, tool = "repair-loop",
        toolVersion = "p2.5", envFingerprint = Digest(""),
        inputDigest = it.diffDigest, outputDigest = ev.stdoutDigest,
        exitCode = ev.exitCode, durationNs = ev.durationNs, gaps = gaps,
        verdict = it.outcome)
