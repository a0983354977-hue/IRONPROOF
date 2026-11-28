## M4.2 — second symbolic engine: Prolog.
##
## STATUS: adapter boundary + POSITIVE path implemented and exercised against a
## real SWI-Prolog. This module never fakes a derivation: if no Prolog
## executable exists it returns evError / esSpawnFailed with reason
## "prolog-unavailable" and the ledger records that nothing ran. When a Prolog
## is present, forward derivation runs for real and its solutions/derivations
## are recorded on the same evidence path as Z3 (see `recordPrologRun`).
##
## Answer capture (verified against SWI-Prolog 11.0.1): `-g goal` NEVER prints
## answer bindings by itself, so the adapter emits the query as a fact, runs a
## fixed `DriverGoal`, and interprets marker lines (`SatMarker` / `ErrorMarker`)
## rather than trusting SWI's toplevel printing. The raw stdout digest stays the
## authoritative record; the parsed bindings are a convenience view.
##
## Contract:
##   * a program is (programId, clauses, query); every clause must be
##     terminated with '.', the query must not be; anything else is a
##     refusal, not something to "fix up" silently.
##   * the program digest is sha256 over canonical JSON, so the evidence
##     entry binds exactly the clauses that were sent.
##   * execution goes through the same executor jail and the same ledger
##     path as Z3. A killed/timed-out Prolog run is UNKNOWN, never a pass.
##   * a compiled-in error term is an ERROR, never a silent "no solution".
##   * an UNSAT-style "no solution" is a CLOSED-WORLD statement and is
##     recorded with that gap; it is not a proof of impossibility.

import std/[json, os, strutils]
import ./core
import ./codec
import ./sha256
import ./ir
import ./ledger
import ./executor
import ./engine_z3

const
  CandidateExes* = ["swipl", "scryer-prolog", "gprolog", "trealla", "yap"]
  PrologGapId* = "GAP-109"
  SatMarker* = "__prometheus:sat"
  ErrorMarker* = "__prometheus:error:"
  QueryFunctor* = "__prometheus_query"

when defined(windows):
  const WellKnownPrologPaths* = [
    r"C:\Program Files\swipl\bin\swipl.exe",
    r"C:\Program Files (x86)\swipl\bin\swipl.exe",
  ]
else:
  const WellKnownPrologPaths* = [
    "/usr/bin/swipl", "/usr/local/bin/swipl", "/opt/homebrew/bin/swipl",
    "/snap/bin/swipl",
  ]

## The fixed `-g` goal. SWI's `-g` never prints answer bindings on its own
## (verified: `swipl -q -g "X = 5" -t halt` prints nothing), so the driver
## resolves the caller's query atom (`QueryFunctor`) into a term WITH its
## variable names via atom_to_term/3, backtracks over EVERY solution emitting
## one `SatMarker` line followed by `Name=Value` lines, and traps a thrown goal
## into a single `ErrorMarker<term>` line. A goal that simply fails emits
## neither — that is the adapter's closed-world UNSAT.
##
## NOTE: the functor is quoted `'...'` — a bare `__prometheus_query` begins
## with `_` and would parse as a VARIABLE, not an atom (SWI read error).
const DriverGoal* =
  "catch( ( '" & QueryFunctor & "'(Q), atom_to_term(Q, G, Vs), " &
    "( call(G), write('" & SatMarker & "'), nl, " &
    "forall(member(N=V,Vs),(write(N),write('='),write_canonical(V),nl)), " &
    "fail ; true ) ), " &
    "E, ( write('" & ErrorMarker & "'), write_canonical(E), nl ) )"

type
  PrologProbe* = object
    found*: bool
    exe*: string
    versionLine*: string
    searched*: seq[string]

  PrologProgram* = object
    ok*: bool
    programId*: string
    clauses*: seq[string]
    query*: string
    text*: string            ## canonical JSON = engine input identity
    digest*: Digest
    refusals*: seq[string]

  PrologConfig* = object
    runId*: RunId
    fsRoot*: string
    workdir*: string
    exe*: string             ## "" = probe the host
    timeoutMs*: int64

  PrologRun* = object
    runId*: RunId
    verdict*: EngineVerdict
    reason*: string
    solutions*: seq[seq[(string, string)]]
    engine*: string
    engineVersion*: string
    inputDigest*: Digest
    outputDigest*: Digest
    resultPath*: string
    outcome*: ExecOutcome

# ---------------------------------------------------------------------------
# Probe — a real filesystem/host check, no assumptions
# ---------------------------------------------------------------------------

proc probeProlog*(fsRoot: string, workdir: string): PrologProbe =
  ## Search PATH for each candidate name, then a short list of well-known
  ## install locations. A silent `winget install` does NOT add swipl to PATH
  ## (confirmed on this host), so relying on PATH alone would report a false
  ## absence; probing the standard prefixes keeps the bundle PATH-independent.
  ## `searched` lists every location actually tried, in order.
  result.searched = @[]
  for name in CandidateExes:
    result.searched.add name
    if result.found: continue
    let p = findExe(name)
    if p.len > 0:
      result.found = true
      result.exe = p
  if not result.found:
    for path in WellKnownPrologPaths:
      result.searched.add path
      if fileExists(path):
        result.found = true
        result.exe = path
        break
  if result.found and fsRoot.len > 0:
    createDir(workdir)
    let spec = ExecSpec(
      runId: RunId("prolog-probe"), argv: @[result.exe, "--version"],
      workdir: workdir, fsRoot: fsRoot, timeoutMs: 4_000,
      envAllowlist: @["PATH", "SystemRoot", "WINDIR", "TEMP", "TMP"],
      maxOutputBytes: 8_192)
    let exec = runControlled(spec)
    if exec.status == esCompleted and fileExists(exec.stdoutPath):
      let text = readFile(exec.stdoutPath).strip()
      let ls = text.splitLines()
      if ls.len > 0: result.versionLine = ls[0]
    if result.versionLine.len == 0:
      result.versionLine = "unreported"

proc prologBlocker*(probe: PrologProbe): string =
  ## Empty string means "available"; otherwise a gap id with the search list.
  if probe.found: ""
  else:
    PrologGapId & ": no Prolog executable found (searched " &
      probe.searched.join(", ") & ")"

# ---------------------------------------------------------------------------
# Program validation
# ---------------------------------------------------------------------------

proc buildProgram*(programId: string, clauses: seq[string],
                   query: string): PrologProgram =
  var refusals: seq[string]
  if programId.strip() == "": refusals.add "empty-program-id"
  if clauses.len == 0: refusals.add "no-clauses"
  for i, c in clauses:
    let t = c.strip()
    if t.len == 0: refusals.add "empty-clause:" & $i
    elif not t.endsWith("."): refusals.add "clause-missing-terminator:" & $i
    elif t.splitLines().len > 1: refusals.add "multi-line-clause:" & $i
  let q = query.strip()
  if q.len == 0: refusals.add "empty-query"
  elif q.endsWith("."): refusals.add "query-must-not-end-with-dot"
  elif q.contains("\n"): refusals.add "multi-line-query"

  let text = canon(%*{"id": programId, "clauses": clauses, "query": q})
  PrologProgram(ok: refusals.len == 0, programId: programId,
                clauses: clauses, query: q, text: text,
                digest: Digest(sha256Hex(text)), refusals: refusals)

proc prologAtom*(s: string): string =
  ## ISO atom quoting: wrap in single quotes, doubling embedded quotes, so a
  ## query containing a quote survives `atom_to_term` verbatim.
  "'" & s.replace("'", "''") & "'"

proc prologSource*(p: PrologProgram): string =
  ## The exact text handed to the engine: the clauses, then ONE query fact
  ## binding `QueryFunctor`. The query rides as a ground atom so the driver
  ## goal can recover the caller's variable names (see `DriverGoal`). The
  ## functor is quoted because a bare `__prometheus_query` would read as a
  ## variable (leading underscore), not an atom.
  p.clauses.join("\n") & "\n" &
    "'" & QueryFunctor & "'(" & prologAtom(p.query) & ").\n"

# ---------------------------------------------------------------------------
# Execution
# ---------------------------------------------------------------------------

proc statusVerdict(s: ExecStatus): tuple[v: EngineVerdict, r: string] =
  case s
  of esTimeout: (evUnknown, "executor_timeout")
  of esOutOfMemory: (evUnknown, "out_of_memory")
  of esKilled: (evUnknown, "killed")
  of esPathViolation: (evError, "path_violation")
  of esSpawnFailed: (evError, "spawn_failed")
  of esNotExecuted: (evError, "not_executed")
  of esUnverified: (evError, "unverified_exec")
  of esCompleted: (evError, "completed_without_result")

proc parseAnswer(text: string): tuple[solutions: seq[seq[(string, string)]],
                                         errTerm: string] =
  ## Read the driver's marker output. One `SatMarker` line opens a solution;
  ## the following `Name=Value` lines are its bindings until the next marker
  ## or EOF. An `ErrorMarker` line carries a caught error term. Every other
  ## line is raw engine output and is NOT interpreted (the raw stdout digest
  ## stays the authoritative record; this is a convenience view).
  var cur: seq[(string, string)] = @[]
  var open = false
  for line in text.splitLines():
    let t = line.strip()
    if t == SatMarker:
      if open: result.solutions.add cur
      cur = @[]
      open = true
    elif t.startsWith(ErrorMarker):
      result.errTerm = t[ErrorMarker.len .. ^1].strip()
    elif open:
      let eq = t.find('=')
      if eq > 0:
        let name = t[0 ..< eq].strip()
        let value = t[eq + 1 .. ^1].strip()
        if name.len > 0: cur.add (name, value)
  if open: result.solutions.add cur

proc emptyRun(runId: RunId, v: EngineVerdict, reason: string,
              digest: Digest, outcome: ExecOutcome): PrologRun =
  PrologRun(runId: runId, verdict: v, reason: reason, engine: "prolog",
            inputDigest: digest, outputDigest: Digest(""), outcome: outcome)

proc runProlog*(program: PrologProgram, cfg: PrologConfig): PrologRun =
  require(program.ok, "prolog",
          "program refused, run not attempted: " & program.refusals.join(", "))
  var exe = cfg.exe
  var version = ""
  if exe.len == 0:
    let p = probeProlog(cfg.fsRoot, cfg.workdir)
    exe = p.exe
    version = p.versionLine
  let shape = ExecSpec(runId: cfg.runId, argv: @[exe], workdir: cfg.workdir,
                       fsRoot: cfg.fsRoot, timeoutMs: cfg.timeoutMs)
  if exe.len == 0:
    return emptyRun(cfg.runId, evError, "prolog-unavailable", program.digest,
                    deniedOutcome(esSpawnFailed,
                      prologBlocker(probeProlog("", "")), shape))
  if not isUnderRoot(cfg.workdir, cfg.fsRoot):
    return emptyRun(cfg.runId, evError, "workdir-escapes-fsroot",
                    program.digest,
                    deniedOutcome(esPathViolation,
                      "workdir escapes fs_root: " & cfg.workdir, shape))
  createDir(cfg.workdir)
  if not isUnderRoot(cfg.workdir, cfg.fsRoot):
    return emptyRun(cfg.runId, evError, "workdir-escapes-fsroot",
                    program.digest,
                    deniedOutcome(esPathViolation,
                      "workdir escaped fs_root after mkdir", shape))

  let progPath = cfg.workdir / ($cfg.runId & ".pl")
  let outPath = cfg.workdir / ($cfg.runId & ".prolog.out")
  writeFile(progPath, prologSource(program))
  if fileExists(outPath): removeFile(outPath)

  let spec = ExecSpec(
    runId: cfg.runId,
    argv: @[exe, "-q", "-f", "none", "-g", DriverGoal, "-t", "halt", progPath],
    workdir: cfg.workdir, fsRoot: cfg.fsRoot, timeoutMs: cfg.timeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR",
                    "TEMP", "TMP", "USERPROFILE"],
    maxOutputBytes: 1_048_576, memBytes: 0, cpuMs: 0)
  let exec = runControlled(spec)
  result = PrologRun(runId: cfg.runId, engine: "prolog",
                     engineVersion: version, inputDigest: program.digest,
                     resultPath: outPath, outcome: exec)
  if exec.status != esCompleted:
    let (v, r) = statusVerdict(exec.status)
    result.verdict = v
    result.reason = r
    return
  var text = ""
  if fileExists(exec.stdoutPath): text = readFile(exec.stdoutPath)
  writeFile(outPath, text)
  result.outputDigest = Digest(sha256Hex(text))
  let ans = parseAnswer(text)
  result.solutions = ans.solutions
  if ans.errTerm.len > 0:
    result.verdict = evError
    result.reason = "prolog_error:" & ans.errTerm
  elif ans.solutions.len > 0:
    result.verdict = evSat
    result.reason = "solutions"
  else:
    result.verdict = evUnsat
    result.reason = "no_solution_closed_world"

# ---------------------------------------------------------------------------
# Evidence
# ---------------------------------------------------------------------------

proc recordPrologRun*(l: var Ledger, taskId: TaskId, spec: IrSpec,
                      run: PrologRun): EvidenceEntry =
  var status: ExecStatus
  if run.outcome.status in {esSpawnFailed, esPathViolation, esNotExecuted}:
    status = run.outcome.status
  else:
    case run.verdict
    of evSat, evUnsat: status = esCompleted
    of evUnknown, evError: status = esUnverified
  var gaps: seq[string]
  for g in run.outcome.unverifiedQuotas:
    gaps.add "unverified-quota:" & g
  if run.verdict == evError:
    gaps.add "verdict-error:" & run.reason
    if run.reason == "prolog-unavailable" or run.reason == "spawn_failed":
      gaps.add PrologGapId & ":prolog-unavailable"
  if run.verdict == evUnsat:
    gaps.add "closed-world-negation-not-a-proof"
  if run.verdict == evSat:
    gaps.add "sat-is-not-correctness-proof"
  l.append(
    runId = run.runId, subject = evidenceSubject(taskId, spec),
    kind = "engine.prolog", status = status, tool = "prolog",
    toolVersion = run.engineVersion,
    envFingerprint = run.outcome.envFingerprint,
    inputDigest = run.inputDigest, outputDigest = run.outputDigest,
    exitCode = run.outcome.exitCode, durationNs = run.outcome.durationNs,
    gaps = gaps, verdict = toStr(run.verdict))

proc prologGatePasses*(l: Ledger, subject: string, inputDigest: Digest): bool =
  l.canMarkVerifiedFor(subject, inputDigest, evSat)
