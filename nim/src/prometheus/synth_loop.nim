## P4-A — the CONTROLLED compile/test contract for synthesized candidates.
##
## Phase 2.5 proved that a candidate CAN be compiled and differentially run
## (`sandbox.nim`). What it did not do was treat that run as a *contract*:
## no resource bounds, no real tool-version binding, no isolation of a rejected
## half product, and no single gate that refuses VERIFIED when anything is off.
##
## This module wraps the sandbox in that contract:
##
##   1. ISOLATION — every attempt runs inside its own `workspace.nim` namespace
##      (`<base>/<label>/<os>-<pid>-<n>/scratch`), so two concurrent attempts
##      can never share a workdir, a nimcache or a ledger.
##   2. BOUNDS — wall timeout, memory cap and CPU cap are carried on the
##      ExecSpec for BOTH steps. A dimension the executor could not enforce is
##      reported as unverified, never as "limited".
##   3. TOOL VERSION — the compiler and interpreter versions are PROBED by
##      actually running them and are written into the ledger. A pass is bound
##      to the toolchain that produced it.
##   4. ZERO HALF PRODUCT — a candidate that fails to compile, fails the
##      differential harness, times out or blows a quota is moved into a
##      QUARANTINE directory (with a digest of what was rejected) and the
##      original workspace is gone. `acceptedFiles` still returns nothing.
##   5. ONE GATE — `synthLoopCanMarkVerified` requires the ordinary ledger gate
##      (executed entry with output digest) AND a passing compile AND a passing
##      test AND a probed toolchain AND no quarantine record. Any single
##      failure closes it.
##
## Honest limits (registered, not hidden):
##   * the differential harness samples a probe set; agreement is not proof
##     (GAP-120);
##   * compilation proves syntax/typing, not meaning (GAP-121);
##   * the memory/CPU caps are enforced by the Windows Job Object; on POSIX
##     they are reported as unverified quotas (blueprint gap 1(a));
##   * a quota violation is inferred from BEHAVIOUR (measured peak at the cap
##     plus an enforced flag) because neither kernel reports a distinct
##     "quota killed" status through this executor.

import std/[algorithm, os, strutils]
import ./core
import ./codec
import ./sha256
import ./ir
import ./admission
import ./executor
import ./ledger
import ./synth
import ./sandbox
import ./workspace

type
  ToolchainRecord* = object
    tool*: string                 ## "nim" | "python"
    exe*: string
    version*: string              ## REAL probe output, first non-empty line
    probed*: bool
    status*: ExecStatus
    outputDigest*: Digest

  ToolchainProbe* = object
    records*: seq[ToolchainRecord]
    digest*: Digest               ## binds exactly the versions that were used

  QuarantineRecord* = object
    artifactId*: string
    fromDir*, toDir*: string
    quarantined*: bool
    fileCount*: int
    treeDigest*: Digest           ## digest of the rejected product
    reason*: string

  SynthLoopOutcome* = enum
    sloVerified, sloCompileFailed, sloTestFailed, sloTimeout, sloOverQuota,
    sloRefused

  SynthLoopConfig* = object
    runId*: RunId
    baseRoot*: string             ## namespace base root (the jail root)
    label*: string                ## namespace label, e.g. "p4a"
    quarantineRoot*: string
    nimExe*, pythonExe*: string
    compileTimeoutMs*, runTimeoutMs*: int64
    compileMemBytes*, compileCpuMs*: int64
    runMemBytes*, runCpuMs*: int64
    moduleMode*: bool = false     ## P5-B multi-module plans: import, don't include

  SynthLoopResult* = object
    artifactId*: string
    outcome*: SynthLoopOutcome
    reason*: string
    namespace*, workspace*: string
    toolchain*: ToolchainProbe
    steps*: seq[StepEvidence]
    casesRun*, casesPassed*: int
    accepted*: bool
    quarantine*: QuarantineRecord
    gaps*: seq[string]

proc toStr*(o: SynthLoopOutcome): string =
  case o
  of sloVerified: "VERIFIED"
  of sloCompileFailed: "COMPILE_FAILED"
  of sloTestFailed: "TEST_FAILED"
  of sloTimeout: "TIMEOUT"
  of sloOverQuota: "OVER_QUOTA"
  of sloRefused: "REFUSED"

# ---------------------------------------------------------------------------
# Toolchain probe — the versions are RUN, not assumed.
# ---------------------------------------------------------------------------

proc firstNonEmptyLine(text: string, limit = 160): string =
  for line in text.splitLines():
    let t = line.strip()
    if t.len > 0:
      return (if t.len > limit: t[0 ..< limit] else: t)
  ""

proc probeOne(tool, exe, workdir, fsRoot: string,
              runId: string): ToolchainRecord =
  result = ToolchainRecord(tool: tool, exe: exe, status: esNotExecuted)
  if exe.len == 0: return
  let spec = ExecSpec(
    runId: RunId(runId), argv: @[exe, "--version"], workdir: workdir,
    fsRoot: fsRoot, timeoutMs: 20_000,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR", "TEMP",
                    "TMP", "USERPROFILE", "LOCALAPPDATA", "HOME"],
    maxOutputBytes: 65_536)
  let o = runControlled(spec)
  result.status = o.status
  result.outputDigest = o.stdoutDigest
  var text = ""
  if fileExists(o.stdoutPath):
    try: text = readFile(o.stdoutPath)
    except CatchableError: text = ""
  # Some interpreters print their version on stderr (python < 3.4, and
  # several wrappers). Reading both is not "fixing up" — it is where the
  # tool really wrote the fact.
  if firstNonEmptyLine(text).len == 0 and fileExists(o.stderrPath):
    try: text = readFile(o.stderrPath)
    except CatchableError: discard
  result.version = firstNonEmptyLine(text)
  result.probed = o.status == esCompleted and o.exitCode == 0 and
                  result.version.len > 0

proc probeToolchain*(nimExe, pythonExe, workdir, fsRoot, runId: string):
                     ToolchainProbe =
  ## Probes both toolchains for real. The digest binds the exact versions, so
  ## an evidence entry can name the toolchain that produced the pass.
  result.records.add probeOne("nim", nimExe, workdir, fsRoot, runId & "-nim")
  result.records.add probeOne("python", pythonExe, workdir, fsRoot,
                              runId & "-python")
  var parts: seq[string]
  for r in result.records:
    parts.add r.tool & "=" & (if r.probed: r.version else: "UNAVAILABLE")
  result.digest = Digest(sha256Hex(parts.join("\x1f")))

proc versionOf*(p: ToolchainProbe, tool: string): string =
  for r in p.records:
    if r.tool == tool: return (if r.probed: r.version else: "")
  ""

proc unavailableTools*(p: ToolchainProbe): seq[string] =
  for r in p.records:
    if not r.probed: result.add r.tool

# ---------------------------------------------------------------------------
# Quarantine — a rejected product is isolated, never left usable.
# ---------------------------------------------------------------------------

proc treeManifest(root: string): tuple[digest: Digest, files: int] =
  ## Digest over EVERY file (no skip list): this is the rejected product, so
  ## build outputs count too.
  var entries: seq[string]
  var n = 0
  if dirExists(root):
    for p in walkDirRec(root, yieldFilter = {pcFile}):
      let rel = relativePath(p, root).replace('\\', '/')
      entries.add rel & ":" & sha256Hex(readFile(p))
      inc n
  entries.sort()
  (Digest(sha256Hex(entries.join("\n"))), n)

proc quarantineDir*(fromDir, quarantineRoot, name, reason: string):
                    QuarantineRecord =
  ## Moves a rejected workspace out of the live jail into quarantine and
  ## records the digest of exactly what was rejected.
  result = QuarantineRecord(fromDir: fromDir, reason: reason)
  if not dirExists(fromDir):
    result.toDir = ""
    return
  let (dig, n) = treeManifest(fromDir)
  result.treeDigest = dig
  result.fileCount = n
  createDir(quarantineRoot)
  var target = quarantineRoot / sanitizePart(name)
  if dirExists(target): removeDir(target)
  moveDir(fromDir, target)
  result.toDir = target
  result.quarantined = true

# ---------------------------------------------------------------------------
# Classification — a failure is named, not blurred into "test failed".
# ---------------------------------------------------------------------------

proc quotaReached(s: StepEvidence, cap: int64): bool =
  ## Honest inference: the cap was requested AND enforced AND the measured
  ## peak reached it. Without an enforced flag we refuse to claim over-quota.
  cap > 0 and s.peakMemBytes > 0 and
    s.peakMemBytes * 10 >= cap * 9 and
    "mem_bytes" in s.enforcedQuotas

proc classifySandbox(r: SandboxResult, cfg: SynthLoopConfig): SynthLoopOutcome =
  case r.outcome
  of sboPassed: sloVerified
  of sboRefused: sloRefused
  of sboCompileFailed:
    if r.steps.len > 0 and r.steps[^1].status == esTimeout: sloTimeout
    elif r.steps.len > 0 and quotaReached(r.steps[^1], cfg.compileMemBytes):
      sloOverQuota
    else: sloCompileFailed
  of sboTestFailed:
    if r.steps.len > 0 and r.steps[^1].status == esTimeout: sloTimeout
    elif r.steps.len > 0 and quotaReached(r.steps[^1], cfg.runMemBytes):
      sloOverQuota
    else: sloTestFailed

# ---------------------------------------------------------------------------
# The loop
# ---------------------------------------------------------------------------

proc runSynthLoop*(a: SynthesisArtifact, units: seq[SynthUnit],
                   cfg: SynthLoopConfig): SynthLoopResult =
  ## Compile + differentially test a candidate under the P4-A contract.
  result.artifactId = a.artifactId
  result.outcome = sloRefused

  # ---- 1. isolation: this attempt owns a namespace and nothing else --------
  var ws = newWorkspace(cfg.baseRoot, cfg.label, fsRoot = cfg.baseRoot)
  if not lockWorkspace(ws):
    result.reason = "namespace_busy:" & ws.dir
    result.namespace = ws.dir
    return
  result.namespace = ws.dir
  try:
    let scratch = scratchWorkdir(ws)

    # ---- 2. toolchain: real versions, bound before anything is compiled ---
    result.toolchain = probeToolchain(cfg.nimExe, cfg.pythonExe, scratch,
                                      cfg.baseRoot, string(cfg.runId))
    for t in result.toolchain.unavailableTools():
      result.gaps.add "toolchain-unavailable:" & t

    # ---- 3. the sandbox does the real work, with the bounds attached ------
    let sbx = SandboxConfig(
      runId: cfg.runId, root: scratch, nimExe: cfg.nimExe,
      pythonExe: cfg.pythonExe,
      compileTimeoutMs: cfg.compileTimeoutMs, runTimeoutMs: cfg.runTimeoutMs,
      compileMemBytes: cfg.compileMemBytes, compileCpuMs: cfg.compileCpuMs,
      runMemBytes: cfg.runMemBytes, runCpuMs: cfg.runCpuMs,
      moduleMode: cfg.moduleMode)
    let r = compileAndTest(a, units, sbx)
    result.workspace = r.workspace
    result.steps = r.steps
    result.casesRun = r.casesRun
    result.casesPassed = r.casesPassed
    result.outcome = classifySandbox(r, cfg)
    result.reason = r.reason
    result.accepted = result.outcome == sloVerified and r.accepted

    # ---- 4. a non-passing product is quarantined, never left usable -------
    if not result.accepted:
      result.quarantine = quarantineDir(
        r.workspace, cfg.quarantineRoot,
        a.artifactId & "-" & ws.token,
        result.outcome.toStr() & ":" & r.reason)
      if result.quarantine.quarantined:
        result.gaps.add "quarantined-half-product:" & result.quarantine.toDir
      else:
        # Nothing to move: the sandbox never materialised anything. That is
        # still a fact worth recording, not a silent success.
        result.gaps.add "no-product-materialised:" & result.outcome.toStr()

    # ---- 5. uncovered scope is stated, never implied away ----------------
    result.gaps.add "sampled-probes-not-a-proof:GAP-120"
    result.gaps.add "compile-is-not-correctness:GAP-121"
    for s in result.steps:
      for q in s.unverifiedQuotas:
        result.gaps.add "quota-unverified:" & s.step & ":" & q

    # ---- 6. the half product really is gone from the live jail -----------
    if result.quarantine.quarantined:
      require(not dirExists(r.workspace), "quarantine",
        "quarantined workspace still present in the jail: " & r.workspace)
    if not result.accepted:
      require(acceptedFiles(a, r).len == 0, "deliverable",
        "a non-verified candidate produced a deliverable")
  finally:
    unlockWorkspace(ws)

# ---------------------------------------------------------------------------
# Ledger evidence + the ONE gate
# ---------------------------------------------------------------------------

proc appendSynthLoopEvidence*(l: var Ledger, subject: string,
                              r: SynthLoopResult) =
  ## One entry per REAL fact: the toolchain probe, each executed step, and the
  ## quarantine of a rejected product. Nothing is written for a step that did
  ## not run.
  for t in r.toolchain.records:
    discard l.append(
      runId = RunId(subject & "-tool-" & t.tool), subject = subject,
      kind = "toolchain.synthloop",
      status = (if t.probed: esCompleted else: esNotExecuted),
      tool = t.tool, toolVersion = t.version,
      envFingerprint = Digest(""), inputDigest = r.toolchain.digest,
      outputDigest = (if t.probed: t.outputDigest else: Digest("")),
      exitCode = (if t.probed: 0'i32 else: -1'i32),
      gaps = (if t.probed: @[] else: @["toolchain-not-probed:" & t.tool]),
      verdict = (if t.probed: "probed" else: "unavailable"))

  for s in r.steps:
    var gaps: seq[string]
    if s.step == "compile":
      gaps.add "compile-is-not-correctness:GAP-121"
    if s.step == "test":
      gaps.add "sampled-probes-not-a-proof:GAP-120"
    for q in s.unverifiedQuotas:
      gaps.add "quota-unverified:" & q
    if s.status == esTimeout: gaps.add "step-timeout:" & s.step
    if r.outcome == sloOverQuota and s.step == "test":
      gaps.add "quota-reached:" & $s.peakMemBytes
    let kind = (if s.step == "compile": "compile.synthloop"
                else: "test.synthloop")
    discard l.append(
      runId = RunId(subject & "-" & s.step), subject = subject, kind = kind,
      status = s.status,
      tool = (if s.step == "compile": "sandbox-compile" else: "sandbox-run"),
      toolVersion = (if s.step == "compile":
                       versionOf(r.toolchain, "nim") & "/" &
                       versionOf(r.toolchain, "python")
                     else: versionOf(r.toolchain, "nim")),
      envFingerprint = r.toolchain.digest,
      inputDigest = Digest(sha256Hex(s.argv.join("\x1f"))),
      outputDigest = s.stdoutDigest, exitCode = s.exitCode,
      durationNs = s.durationNs, gaps = gaps,
      verdict = (if s.status == esCompleted and s.exitCode == 0: "pass"
                 else: "fail"))

  if r.quarantine.quarantined:
    discard l.append(
      runId = RunId(subject & "-quarantine"), subject = subject,
      kind = "quarantine.synthloop", status = esNotExecuted,
      tool = "synth-loop", toolVersion = "p4a",
      envFingerprint = r.toolchain.digest, inputDigest = r.quarantine.treeDigest,
      outputDigest = r.quarantine.treeDigest, exitCode = -1,
      gaps = @["rejected-product-isolated:" & $r.quarantine.fileCount &
               "-files", r.quarantine.reason],
      verdict = "quarantined")

proc synthLoopGatePasses*(l: Ledger, subject: string): bool =
  ## The P4-A gate. A pass needs: a PROBED toolchain, a passing compile, a
  ## passing differential test, and NO quarantine record for this subject.
  var compilePass, testPass, probed, quarantined = false
  for e in l.entries:
    if e.subject != subject: continue
    case e.kind
    of "compile.synthloop":
      if e.status == esCompleted and e.exitCode == 0 and e.verdict == "pass":
        compilePass = true
    of "test.synthloop":
      if e.status == esCompleted and e.exitCode == 0 and e.verdict == "pass":
        testPass = true
    of "toolchain.synthloop":
      if e.status == esCompleted and e.toolVersion.len > 0 and
          e.verdict == "probed":
        probed = true
    of "quarantine.synthloop":
      quarantined = true
    else:
      discard
  compilePass and testPass and probed and not quarantined

proc synthLoopCanMarkVerified*(l: Ledger, subject: string): bool =
  ## The ONE gate for a synthesized product: the foundation's own evidence gate
  ## AND the P4-A contract. Either one alone is not enough.
  l.canMarkVerified(subject) and synthLoopGatePasses(l, subject)
