## Phase 2.5 / Goal 1 — close the synthesis loop with REAL compilation and
## REAL execution inside the controlled sandbox (closes GAP-116).
##
## M6 used to stop at "the artifact is structurally honest". This module takes
## a CANDIDATE artifact, materialises it inside an executor jail, compiles it
## with the real toolchain, then runs a generated differential harness that
## compares the COMPILED guard against an independent reference interpreter
## for the same `Expr` tree.
##
## Why differential and not "it compiled, ship it":
##   * compilation proves syntax/typing, not meaning;
##   * the reference interpreter lives in the harness (Nim), the candidate is
##     compiled from the emitted text, so a precedence, truncation or
##     comparison-direction mistake in `synth` shows up as CASE-FAIL;
##   * a candidate that does not compile or does not agree is NOT deliverable:
##     `acceptedFiles` returns an empty list, never a half product.
##
## Honest limits (registered, not hidden):
##   * probes are derived from the integer literals in the constraints plus
##     a fixed boundary set — this is sampling, not proof (GAP-120);
##   * only `int` parameters are exercised; other types refuse the sandbox
##     instead of pretending to test them (GAP-121);
##   * a passing run says "the guard agrees with the reference on the probe
##     set", NOT "the program is correct".

import std/[algorithm, json, os, sets, strutils]
import ./core
import ./codec
import ./sha256
import ./ir
import ./admission
import ./executor
import ./ledger
import ./synth

type
  SandboxOutcome* = enum
    sboPassed, sboCompileFailed, sboTestFailed, sboRefused

  SandboxCase* = object
    values*: seq[int64]
    expected*: bool

  SandboxUnitPlan* = object
    unitId*: string
    params*: seq[string]
    cases*: seq[SandboxCase]

  StepEvidence* = object
    step*: string                 ## "compile" | "test"
    argv*: seq[string]
    status*: ExecStatus
    exitCode*: int32
    stdoutDigest*, stderrDigest*: Digest
    stdoutTail*, stderrTail*: string
    durationNs*: int64
    termReason*: string           ## executor's own reason (timeout / exit:N)
    enforcedQuotas*, unverifiedQuotas*: seq[string]
    peakMemBytes*: int64          ## measured peak; 0 = unknown (never faked)

  SandboxConfig* = object
    runId*: RunId
    root*: string                 ## jail root; the workspace is created inside
    nimExe*: string
    pythonExe*: string
    compileTimeoutMs*: int64
    runTimeoutMs*: int64
    ## P4-A resource bounds. 0 = not requested (the executor then reports the
    ## dimension as unverified instead of pretending it was limited).
    compileMemBytes*, compileCpuMs*: int64
    runMemBytes*, runCpuMs*: int64
    ## P5-B: when true, each artifact file is a standalone module and the
    ## harness IMPORTS it (symbols must be exported) instead of textually
    ## including it. Required for multi-module plans with real imports.
    moduleMode*: bool = false

  SandboxResult* = object
    artifactId*: string
    outcome*: SandboxOutcome
    reason*: string
    workspace*: string
    steps*: seq[StepEvidence]
    casesRun*: int
    casesPassed*: int
    accepted*: bool

proc toStr*(o: SandboxOutcome): string =
  case o
  of sboPassed: "COMPILED_AND_PASSED"
  of sboCompileFailed: "COMPILE_FAILED"
  of sboTestFailed: "TEST_FAILED"
  of sboRefused: "REFUSED"

# ---------------------------------------------------------------------------
# Reference interpreter — independent of the emitted text
# ---------------------------------------------------------------------------

proc lookupVar(env: seq[(string, int64)], name: string): int64 =
  for (n, v) in env:
    if n == name: return v
  raise newSchemaViolation("expr", "reference eval: unbound variable " & name)

proc evalInt*(e: Expr, env: seq[(string, int64)]): int64 =
  case e.kind
  of exInt: e.value
  of exVar: lookupVar(env, e.name)
  of exBin:
    let a = evalInt(e.lhs, env)
    let b = evalInt(e.rhs, env)
    case e.op
    of "+": a + b
    of "-": a - b
    of "*": a * b
    of "div":
      require(b != 0, "expr", "reference eval: division by zero")
      a div b
    of "mod":
      require(b != 0, "expr", "reference eval: modulo by zero")
      a mod b
    else:
      raise newSchemaViolation("expr",
        "reference eval: unsupported arithmetic operator " & e.op)

proc evalBool*(e: Expr, env: seq[(string, int64)]): bool =
  ## Comparisons and boolean connectives only; anything else refuses.
  if e.kind != exBin:
    raise newSchemaViolation("expr",
      "reference eval: guard term is not a comparison")
  case e.op
  of "<=": evalInt(e.lhs, env) <= evalInt(e.rhs, env)
  of ">=": evalInt(e.lhs, env) >= evalInt(e.rhs, env)
  of "<": evalInt(e.lhs, env) < evalInt(e.rhs, env)
  of ">": evalInt(e.lhs, env) > evalInt(e.rhs, env)
  of "=", "==": evalInt(e.lhs, env) == evalInt(e.rhs, env)
  of "!=": evalInt(e.lhs, env) != evalInt(e.rhs, env)
  of "and": evalBool(e.lhs, env) and evalBool(e.rhs, env)
  of "or": evalBool(e.lhs, env) or evalBool(e.rhs, env)
  else:
    raise newSchemaViolation("expr",
      "reference eval: unsupported guard operator " & e.op)

proc collectLiterals(e: Expr, into: var HashSet[int64]) =
  case e.kind
  of exInt: into.incl e.value
  of exVar: discard
  of exBin:
    collectLiterals(e.lhs, into)
    collectLiterals(e.rhs, into)

proc probeValues(units: seq[SynthUnit]): seq[int64] =
  ## Deterministic probe set: fixed boundaries plus +/-1 around every literal
  ## that actually appears in the constraints.
  var lits = initHashSet[int64]()
  for u in units:
    for r in u.requires: collectLiterals(r, lits)
  var vals = initHashSet[int64]()
  for v in [-2'i64, -1'i64, 0'i64, 1'i64, 2'i64, 3'i64, 5'i64, 7'i64,
            10'i64, 100'i64, 1_000'i64]:
    vals.incl v
  for v in lits:
    vals.incl v
    vals.incl v - 1
    vals.incl v + 1
    vals.incl v * 2
  var res: seq[int64] = @[]
  for v in vals: res.add v
  res.sort()
  res

proc supportedParamType(t: string): bool =
  t in ["int", "int64", "int32"]

proc planUnit(u: SynthUnit, values: seq[int64], maxCases: int): SandboxUnitPlan =
  result.unitId = u.unitId
  for (n, t) in u.params:
    require(supportedParamType(t), "params",
      "sandbox refuses param type " & t & " on unit " & u.unitId &
      " (only int families are exercised)")
    result.params.add n
  require(result.params.len > 0, "params",
    "sandbox needs at least one int parameter on unit " & u.unitId)

  # Cartesian product, then a deterministic stride if it is too large. The
  # stride keeps the smallest/largest probes so boundaries are not lost.
  var combos: seq[seq[int64]] = @[newSeq[int64]()]
  let cap = maxCases * 4
  for _ in 0 ..< result.params.len:
    var next: seq[seq[int64]] = @[]
    for c in combos:
      for v in values:
        if next.len >= cap: break
        next.add c & @[v]
    combos = next
  if combos.len > maxCases:
    let stride = (combos.len + maxCases - 1) div maxCases
    var sampled: seq[seq[int64]] = @[]
    var i = 0
    while i < combos.len:
      sampled.add combos[i]
      i += stride
    combos = sampled

  for combo in combos:
    var env: seq[(string, int64)] = @[]
    for i, n in result.params: env.add (n, combo[i])
    var expected = true
    for r in u.requires:
      if not evalBool(r, env):
        expected = false
        break
    result.cases.add SandboxCase(values: combo, expected: expected)

# ---------------------------------------------------------------------------
# Materialisation — what we compile is exactly what was hashed
# ---------------------------------------------------------------------------

proc materialize*(a: SynthesisArtifact, dir: string): seq[string] =
  ## Writes every file after re-checking its digest. A non-candidate artifact
  ## carries no files and refuses here.
  require(a.outcome == soCandidate, "outcome",
    "sandbox refuses a non-candidate artifact: " & toStr(a.outcome))
  require(a.files.len > 0, "files", "sandbox: candidate artifact has no files")
  createDir(dir)
  for f in a.files:
    require(f.content.len > 0, "file", "empty file " & f.path)
    require(Digest(sha256Hex(f.content)) == f.digest, "file",
      "digest mismatch before materialisation: " & f.path)
    let target = dir / f.path
    writeFile(target, f.content)
    result.add target

proc acceptedFiles*(a: SynthesisArtifact, r: SandboxResult): seq[SynthFile] =
  ## The deliverable set. Nothing that was not compiled and differentially
  ## tested may leave this function.
  if not r.accepted: return @[]
  a.files

# ---------------------------------------------------------------------------
# Harness generation
# ---------------------------------------------------------------------------

proc nimHarness(a: SynthesisArtifact, plans: seq[SandboxUnitPlan],
                moduleMode: bool = false): string =
  var lines: seq[string]
  lines.add "# generated by PROMETHEUS sandbox (differential harness)"
  for f in a.files:
    if moduleMode:
      lines.add "import " & splitFile(f.path).name
    else:
      lines.add "include \"" & f.path & "\""
  lines.add "var cases = 0"
  lines.add "var failures = 0"
  lines.add "proc record(ok: bool, label: string) ="
  lines.add "  inc cases"
  lines.add "  if not ok:"
  lines.add "    inc failures"
  lines.add "    echo \"CASE-FAIL \", label"
  for plan in plans:
    for idx, c in plan.cases:
      var args: seq[string]
      for v in c.values: args.add $v
      let label = plan.unitId & "|" & args.join(",")
      let expected = if c.expected: "true" else: "false"
      lines.add "record(guard_" & plan.unitId & "(" & args.join(", ") & ") == " &
                expected & ", \"" & label & "\")"
  lines.add "echo \"CASES \", cases, \" FAILED \", failures"
  lines.add "if failures > 0: quit(1)"
  lines.join("\n") & "\n"

proc pyHarness(a: SynthesisArtifact, plans: seq[SandboxUnitPlan]): string =
  var lines: seq[string]
  lines.add "# generated by PROMETHEUS sandbox (differential harness)"
  for i, f in a.files:
    lines.add "import " & f.path.replace(".py", "") & " as m" & $i
  lines.add "cases = 0"
  lines.add "failures = 0"
  lines.add "def record(ok, label):"
  lines.add "    global cases, failures"
  lines.add "    cases += 1"
  lines.add "    if not ok:"
  lines.add "        failures += 1"
  lines.add "        print('CASE-FAIL', label)"
  for plan in plans:
    var alias = -1
    for i, f in a.files:
      if f.path.contains(plan.unitId): alias = i
    require(alias >= 0, "harness",
      "no emitted file for unit " & plan.unitId)
    for c in plan.cases:
      var args: seq[string]
      for v in c.values: args.add $v
      let label = plan.unitId & "|" & args.join(",")
      let expected = if c.expected: "True" else: "False"
      lines.add "record(m" & $alias & ".guard_" & plan.unitId & "(" &
                args.join(", ") & ") == " & expected & ", '" & label & "')"
  lines.add "print('CASES', cases, 'FAILED', failures)"
  lines.add "raise SystemExit(0 if failures == 0 else 1)"
  lines.join("\n") & "\n"

# ---------------------------------------------------------------------------
# Execution
# ---------------------------------------------------------------------------

proc tailOf(path: string, limit: int = 1_200): string =
  if not fileExists(path): return ""
  var data = ""
  try: data = readFile(path)
  except CatchableError: return ""
  if data.len <= limit: return data
  data[data.len - limit .. ^1]

proc stepFrom*(step: string, argv: seq[string], o: ExecOutcome): StepEvidence =
  StepEvidence(step: step, argv: argv, status: o.status, exitCode: o.exitCode,
               stdoutDigest: o.stdoutDigest, stderrDigest: o.stderrDigest,
               stdoutTail: tailOf(o.stdoutPath),
               stderrTail: tailOf(o.stderrPath),
               durationNs: o.durationNs, termReason: o.termReason,
               enforcedQuotas: o.enforcedQuotas,
               unverifiedQuotas: o.unverifiedQuotas,
               peakMemBytes: o.peakMemBytes)

proc compileAndTest*(a: SynthesisArtifact, units: seq[SynthUnit],
                     cfg: SandboxConfig): SandboxResult =
  ## Real compile + real differential run, inside the executor jail.
  ## `units` is the request the artifact came from; the artifact must agree
  ## with it, otherwise we would be testing code the artifact never claimed.
  result.artifactId = a.artifactId
  result.workspace = cfg.root / ("sandbox-" & a.artifactId)
  let ws = result.workspace
  createDir(cfg.root)

  # ---- artifact/request agreement ---------------------------------------
  if a.outcome != soCandidate:
    result.outcome = sboRefused
    result.reason = "non-candidate artifact: " & toStr(a.outcome)
    return
  if a.files.len == 0 or a.files.len != units.len:
    result.outcome = sboRefused
    result.reason = "artifact/request size mismatch"
    return
  for u in units:
    var bound = false
    for b in a.bindings:
      if b.unit == u.unitId and b.constraints == u.constraints:
        bound = true
    if not bound:
      result.outcome = sboRefused
      result.reason = "artifact does not bind unit " & u.unitId
      return

  # ---- plan (refusals happen BEFORE any process is started) --------------
  var plans: seq[SandboxUnitPlan]
  let values = probeValues(units)
  try:
    for u in units:
      plans.add planUnit(u, values, 256)
  except CatchableError as ex:
    result.outcome = sboRefused
    result.reason = ex.msg
    return
  for plan in plans:
    result.casesRun += plan.cases.len

  # ---- materialise ------------------------------------------------------
  try:
    discard materialize(a, ws)
  except CatchableError as ex:
    result.outcome = sboRefused
    result.reason = ex.msg
    return

  let isNim = a.targetLanguage == "nim"
  let harness = if isNim: nimHarness(a, plans, cfg.moduleMode)
                else: pyHarness(a, plans)
  let harnessPath = ws / (if isNim: "smoke.nim" else: "smoke.py")
  writeFile(harnessPath, harness)

  # ---- compile ----------------------------------------------------------
  var compileArgv: seq[string]
  if isNim:
    compileArgv = @[cfg.nimExe, "c", "--hints:off", "--warnings:off",
                    "--nimcache:" & (ws / "nimcache"),
                    "-o:" & (ws / "smoke.exe"), "smoke.nim"]
  else:
    compileArgv = @[cfg.pythonExe, "-m", "py_compile", "smoke.py"]
    for f in a.files: compileArgv.add f.path

  let compileSpec = ExecSpec(
    runId: RunId(string(cfg.runId) & "-compile"), argv: compileArgv,
    workdir: ws, fsRoot: cfg.root, timeoutMs: cfg.compileTimeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR", "TEMP",
                    "TMP", "USERPROFILE", "LOCALAPPDATA", "HOME"],
    maxOutputBytes: 262_144,
    memBytes: cfg.compileMemBytes, cpuMs: cfg.compileCpuMs)
  let compiled = runControlled(compileSpec)
  result.steps.add stepFrom("compile", compileArgv, compiled)
  if compiled.status != esCompleted or compiled.exitCode != 0:
    result.outcome = sboCompileFailed
    result.reason = "compile " & toStr(compiled.status) &
                    " exit=" & $compiled.exitCode
    return

  # ---- run the differential harness -------------------------------------
  var runArgv: seq[string]
  if isNim:
    runArgv = @[ws / "smoke.exe"]
  else:
    runArgv = @[cfg.pythonExe, "smoke.py"]
  let runSpec = ExecSpec(
    runId: RunId(string(cfg.runId) & "-test"), argv: runArgv,
    workdir: ws, fsRoot: cfg.root, timeoutMs: cfg.runTimeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR", "TEMP",
                    "TMP", "USERPROFILE", "HOME"],
    maxOutputBytes: 262_144,
    memBytes: cfg.runMemBytes, cpuMs: cfg.runCpuMs)
  let ran = runControlled(runSpec)
  result.steps.add stepFrom("test", runArgv, ran)
  var outText = ""
  if fileExists(ran.stdoutPath):
    try: outText = readFile(ran.stdoutPath)
    except CatchableError: outText = ""

  var failed = 0
  for line in outText.splitLines():
    if line.startsWith("CASE-FAIL"): inc failed
  result.casesPassed = result.casesRun - failed
  if ran.status != esCompleted or ran.exitCode != 0 or failed > 0:
    result.outcome = sboTestFailed
    result.reason = "differential " & toStr(ran.status) &
                    " exit=" & $ran.exitCode & " case-fails=" & $failed
    return
  require(result.casesPassed == result.casesRun, "cases",
    "harness reported fewer cases than planned")
  result.outcome = sboPassed
  result.reason = "compiled+" & $result.casesRun & "-cases-agreed"
  result.accepted = true

proc compileAndTest*(a: SynthesisArtifact, units: seq[SynthUnit],
                     cfg: SandboxConfig, ticket: GateTicket,
                     spec: IrSpec): SandboxResult =
  ## The ADMITTED synthesis/execution boundary (Phase 3 · Step 4). The whole
  ## chain execute→synth→sandbox enters here: a ticket bound to `spec` is
  ## required BEFORE anything is materialised, compiled or spawned. A missing,
  ## unissued or mis-bound ticket raises `AdmissionDenied` and NOTHING is
  ## written to disk or run. The 3-arg overload stays the raw primitive for
  ## callers that already hold admission (and for the M6 tests).
  requireAdmission(ticket, spec)
  compileAndTest(a, units, cfg)

# ---------------------------------------------------------------------------
# Ledger evidence — one entry per real step, no entry for a step not run
# ---------------------------------------------------------------------------

proc appendSandboxEvidence*(l: var Ledger, subject: string,
                           r: SandboxResult) =
  for s in r.steps:
    var gaps: seq[string]
    if s.step == "test":
      gaps.add "sampled-probes-not-a-proof:" & "GAP-120"
    if s.step == "compile":
      gaps.add "compile-is-not-correctness:" & "GAP-121"
    var kind = "compile.sandbox"
    if s.step == "test": kind = "test.sandbox"
    discard l.append(
      runId = RunId(subject & "-" & s.step), subject = subject, kind = kind,
      status = s.status,
      tool = (if s.step == "test": "sandbox-run" else: "sandbox-compile"),
      toolVersion = "p2.5", envFingerprint = Digest(""),
      inputDigest = Digest(sha256Hex(s.argv.join("\x1f"))),
      outputDigest = s.stdoutDigest, exitCode = s.exitCode,
      durationNs = s.durationNs, gaps = gaps,
      verdict = (if s.status == esCompleted and s.exitCode == 0: "pass"
                 else: "fail"))

proc sandboxGatePasses*(l: Ledger, subject: string): bool =
  ## Only a PASSING sandbox test entry opens the gate; a compile-only pass
  ## does not.
  for e in l.entries:
    if e.subject == subject and e.kind == "test.sandbox" and
        e.status == esCompleted and e.exitCode == 0 and e.verdict == "pass":
      return true
  false
