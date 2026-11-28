## M3 — first external engine adapter: Z3.
##
## Scope (deliberately narrow, per the M3 focus rule): ONE engine, ONE
## translatable subset, ONE evidence path. Nothing here plans, repairs,
## synthesises, or parses natural language.
##
## The closed loop this module completes:
##
##   IrSpec --translate--> manifest --ExecSpec--> z3 (real process)
##          --> EngineRun --recordEngineRun--> Ledger entry
##          --> verdict driving the FSM --> Scheduler blocked/ready
##
## Frozen contracts (changing a field means a new contract version):
##
##   1. Verdict lattice is four-valued: SAT | UNSAT | UNKNOWN | ERROR.
##      SAT means "this constraint slice is satisfiable" and NOTHING MORE.
##      It is not a correctness claim about any program.
##   2. UNKNOWN never satisfies any advance predicate (zero-simulation).
##   3. Translation refuses rather than guesses: unsupported sorts,
##      unknown constraint ids, unparsable terms and undeclared symbols
##      all become `refusals` and block the run. An adapter may never
##      rewrite or relax an IrSpec constraint.
##   4. Soft constraints are NOT translated at M3. They are recorded in
##      `skipped` and surface as evidence gaps — never silently dropped.
##   5. The engine input digest binds the IrSpec identity (id/rev/digest)
##      together with the translated assertions, so an evidence entry
##      cannot be reused against a different spec revision.
##
## Honest limits (tracked in the gap list, not hidden here):
##   * integer / boolean / real quantifier-free terms only — no arrays,
##     bit-vectors, strings or quantifier theories declared yet;
##   * an unsat core is a *sufficient* conflicting subset, not a proof of
##     which single constraint the user should relax;
##   * timing/peak-memory are trend data, never a proof of containment.

import std/[algorithm, json, os, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./ir
import ./ledger
import ./replay
import ./executor

type
  EngineVerdict* = enum
    evSat, evUnsat, evUnknown, evError

  SmtManifest* = object
    ok*: bool
    text*: string                  ## canonical JSON handed to the engine
    digest*: Digest                ## sha256 of `text` — the engine input id
    specDigest*: Digest            ## sha256 of the IrSpec it was derived from
    decls*: seq[(string, string)]  ## (name, sort) actually emitted
    asserts*: seq[(string, string)]## (constraint id, SMT-LIB term)
    refusals*: seq[string]         ## block the run; never guessed around
    skipped*: seq[string]          ## honest "not translated at M3"

  EngineConfig* = object
    runId*: RunId
    fsRoot*, workdir*: string
    pythonExe*: string             ## default "python"
    driverPath*: string            ## engine_z3_driver.py inside the repo
    timeoutMs*: int64              ## wall clock, enforced by the executor
    rlimit*: int64                 ## 0 = unlimited (z3 resource limit)
    memBytes*: int64               ## 0 = no cap requested

  EngineRun* = object
    runId*: RunId
    verdict*: EngineVerdict
    reason*: string
    unsatCore*: seq[string]
    model*: seq[(string, string)]
    engine*, engineVersion*: string
    pythonVersion*: string         ## transport runtime, part of the fingerprint
    assertCount*: int
    inputDigest*: Digest           ## == manifest digest
    specDigest*: Digest
    outputDigest*: Digest          ## digest of the result JSON ("" if none)
    resultPath*: string
    outcome*: ExecOutcome

const
  SupportedSorts* = ["Int", "Bool", "Real"]

  SmtOperators* = [
    "and", "or", "not", "=>", "xor", "=", "distinct", "ite",
    ">", "<", ">=", "<=", "+", "-", "*", "/", "div", "mod", "abs",
    "true", "false", "let", "forall", "exists", "to_int", "to_real", "is_int",
  ]

proc toStr*(v: EngineVerdict): string =
  case v
  of evSat: "sat"
  of evUnsat: "unsat"
  of evUnknown: "unknown"
  of evError: "error"

proc parseVerdict*(s: string): EngineVerdict =
  case s
  of "sat": evSat
  of "unsat": evUnsat
  of "unknown": evUnknown
  of "error": evError
  else: raise newSchemaViolation("verdict", "unknown engine verdict: " & s)

# ---------------------------------------------------------------------------
# IrSpec -> SMT-LIB subset translation (single direction).
# ---------------------------------------------------------------------------

type Tokenized = tuple[ok: bool, toks: seq[string]]

proc tokenize*(term: string): Tokenized =
  ## Split an SMT-LIB term into parens/tokens. Quotes are rejected outright
  ## (string theory is out of the M3 subset) rather than half-parsed.
  var depth = 0
  var i = 0
  while i < term.len:
    let c = term[i]
    case c
    of '(':
      inc depth
      result.toks.add "("
      inc i
    of ')':
      dec depth
      if depth < 0: return (false, @[])
      result.toks.add ")"
      inc i
    of ' ', '\t', '\r', '\n':
      inc i
    of '"':
      return (false, @[])
    else:
      var tok = ""
      while i < term.len and term[i] notin {' ', '\t', '\r', '\n', '(', ')'}:
        tok.add term[i]
        inc i
      result.toks.add tok
  result.ok = depth == 0 and result.toks.len > 0 and result.toks[0] == "("

proc isNumericToken*(t: string): bool =
  if t.len == 0: return false
  var seenDigit = false
  for c in t:
    if c in {'0'..'9'}: seenDigit = true
    elif c in {'+', '-', '.', 'e', 'E'}: discard
    else: return false
  seenDigit

proc validConstraintId*(cid: string): bool =
  if cid.strip().len == 0: return false
  for c in cid:
    if c in {' ', '\t', '\n', '\r', '(', ')', '"', ';'}: return false
  true

proc translateIrSpec*(spec: IrSpec,
                      registry: Table[string, Constraint]): SmtManifest =
  ## Build the engine input. Every unsupported construct becomes a refusal;
  ## nothing is approximated, defaulted or dropped silently.
  var refusals: seq[string]
  var decls: seq[(string, string)]
  var seenNames = initHashSet[string]()

  for inp in spec.inputs:
    let parts = inp.split(':')
    if parts.len != 2:
      refusals.add "malformed-input:" & inp
      continue
    let name = parts[0].strip()
    let sort = parts[1].strip()
    if name.len == 0:
      refusals.add "empty-input-name:" & inp
    elif sort notin SupportedSorts:
      refusals.add "unsupported-input-sort:" & inp
    elif name in seenNames:
      refusals.add "duplicate-input:" & name
    else:
      seenNames.incl name
      decls.add (name, sort)
  decls.sort(proc(a, b: (string, string)): int = cmp(a[0], b[0]))

  var ids: seq[string]
  for cid in spec.hardConstraints: ids.add cid
  ids.sort()
  var asserts: seq[(string, string)]
  var seenIds = initHashSet[string]()
  for cid in ids:
    if not validConstraintId(cid):
      refusals.add "invalid-constraint-id:" & cid
      continue
    if cid in seenIds:
      refusals.add "duplicate-constraint:" & cid
      continue
    seenIds.incl cid
    if cid notin registry:
      refusals.add "unknown-constraint:" & cid
      continue
    let term = registry[cid].expr
    let (tokOk, toks) = tokenize(term)
    if not tokOk:
      refusals.add "unparsable-expr:" & cid
      continue
    var undeclared: seq[string]
    for t in toks:
      if t == "(" or t == ")": continue
      if t.startsWith(":"): continue          # annotation
      if isNumericToken(t): continue
      if t in SmtOperators: continue
      if t notin seenNames: undeclared.add t
    if undeclared.len > 0:
      refusals.add "undeclared-symbol:" & cid & ":" & undeclared[0]
      continue
    asserts.add (cid, term)

  var skipped: seq[string]
  for cid in spec.softConstraints:
    skipped.add "not-translated-soft:" & cid
  if asserts.len == 0:
    refusals.add "no-hard-constraints"

  let specDigest = contentDigestJson(irSpecToJson(spec))

  var declsJson = newJArray()
  for (name, sort) in decls:
    declsJson.add %*{"name": name, "sort": sort}
  var assertsJson = newJArray()
  for (cid, term) in asserts:
    assertsJson.add %*{"id": cid, "term": term}

  let text = canon(%*{
    "spec": {"id": spec.id, "rev": int(spec.rev), "digest": string(specDigest)},
    "decls": declsJson,
    "asserts": assertsJson,
  })

  SmtManifest(ok: refusals.len == 0, text: text,
              digest: Digest(sha256Hex(text)), specDigest: specDigest,
              decls: decls, asserts: asserts,
              refusals: refusals, skipped: skipped)

# ---------------------------------------------------------------------------
# Running the engine — real process, real budgets, real artifacts.
# ---------------------------------------------------------------------------

proc emptyRun(v: EngineVerdict, reason: string, runId: RunId,
              outcome: ExecOutcome): EngineRun =
  EngineRun(runId: runId, verdict: v, reason: reason, engine: "z3",
            engineVersion: "", inputDigest: Digest(""),
            specDigest: Digest(""), outputDigest: Digest(""),
            resultPath: "", outcome: outcome)

proc parseResult(run: var EngineRun, text: string) =
  var node: JsonNode
  try:
    node = parseJson(text)
  except CatchableError:
    run.verdict = evError
    run.reason = "unparsable_result"
    return
  try:
    run.verdict = parseVerdict(reqStr(node, "verdict"))
    run.reason = optStr(node, "reason")
    run.engine = optStr(node, "engine", "z3")
    run.engineVersion = optStr(node, "engine_version")
    run.pythonVersion = optStr(node, "python_version")
    run.assertCount = int(optInt(node, "assert_count", 0))
    if node.hasKey("core") and node["core"].kind == JArray:
      for c in node["core"].elems:
        if c.kind == JString: run.unsatCore.add c.getStr
    if node.hasKey("model") and node["model"].kind == JObject:
      for k, v in node["model"].pairs:
        run.model.add (k, v.getStr)
  except CatchableError:
    run.verdict = evError
    run.reason = "malformed_result_fields"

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

proc runEngine*(manifest: SmtManifest, cfg: EngineConfig): EngineRun =
  ## Execute Z3 under the executor's jail. A refused translation can never
  ## reach the engine — the caller must know, so this raises.
  require(manifest.ok, "smt",
          "translation refused, run not attempted: " & manifest.refusals.join(", "))
  require(cfg.driverPath.len > 0 and fileExists(cfg.driverPath),
          "driver", "engine driver not found: " & cfg.driverPath)

  # Pre-flight jail check so we never write outside fsRoot even before spawn.
  if not isUnderRoot(cfg.workdir, cfg.fsRoot):
    var spec = ExecSpec(runId: cfg.runId, argv: @[cfg.pythonExe],
                        workdir: cfg.workdir, fsRoot: cfg.fsRoot,
                        timeoutMs: cfg.timeoutMs)
    return emptyRun(evError, "workdir escapes fs_root before spawn",
                    cfg.runId,
                    deniedOutcome(esPathViolation,
                      "workdir escapes fs_root: " & cfg.workdir, spec))
  createDir(cfg.workdir)
  if not isUnderRoot(cfg.workdir, cfg.fsRoot):
    var spec = ExecSpec(runId: cfg.runId, argv: @[cfg.pythonExe],
                        workdir: cfg.workdir, fsRoot: cfg.fsRoot,
                        timeoutMs: cfg.timeoutMs)
    return emptyRun(evError, "workdir escaped fs_root after mkdir",
                    cfg.runId,
                    deniedOutcome(esPathViolation,
                      "workdir escaped fs_root after mkdir", spec))

  let manifestPath = cfg.workdir / ($cfg.runId & ".manifest.json")
  let resultPath = cfg.workdir / ($cfg.runId & ".result.json")
  let driverCopy = cfg.workdir / ($cfg.runId & ".driver.py")
  writeFile(manifestPath, manifest.text)
  copyFile(cfg.driverPath, driverCopy)
  if fileExists(resultPath): removeFile(resultPath)   # never reuse stale output

  var spec = ExecSpec(
    runId: cfg.runId,
    argv: @[cfg.pythonExe, driverCopy, manifestPath, resultPath, $cfg.rlimit],
    workdir: cfg.workdir,
    fsRoot: cfg.fsRoot,
    timeoutMs: cfg.timeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR",
                    "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA",
                    "NUMBER_OF_PROCESSORS"],
    maxOutputBytes: 1_048_576,
    memBytes: cfg.memBytes,
    cpuMs: 0,
  )

  let outcome = runControlled(spec)
  result = EngineRun(runId: cfg.runId, engine: "z3",
                     inputDigest: manifest.digest,
                     specDigest: manifest.specDigest,
                     resultPath: resultPath, outcome: outcome)

  if outcome.status != esCompleted:
    let (v, r) = statusVerdict(outcome.status)
    result.verdict = v
    result.reason = r
    return

  if not fileExists(resultPath):
    result.verdict = evError
    result.reason = "engine produced no result file"
    return

  let text = readFile(resultPath)
  result.outputDigest = Digest(sha256Hex(text))
  result.parseResult(text)

# ---------------------------------------------------------------------------
# Evidence binding — the ledger stays the only source of truth.
# ---------------------------------------------------------------------------

proc evidenceKind*(v: EngineVerdict): string =
  ## Engine verdict is encoded in the evidence kind. The ledger schema is
  ## NOT widened here: adding a field would change every entry hash and
  ## break verification of existing chains (tracked as GAP-102).
  "engine.z3." & toStr(v)

proc evidenceSubject*(taskId: TaskId, spec: IrSpec): string =
  "task:" & string(taskId) & "@spec:" & spec.id & "@r" & $spec.rev

proc recordEngineRun*(l: var Ledger, taskId: TaskId, spec: IrSpec,
                      run: EngineRun): EvidenceEntry =
  ## Append the engine outcome. `status` distinguishes "ran and answered"
  ## (esCompleted) from "ran but proved nothing" (esUnverified) and from
  ## "never ran" (the executor's own denial statuses).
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
  if run.verdict == evUnknown:
    gaps.add "verdict-unknown:" & run.reason
  if run.verdict == evError:
    gaps.add "verdict-error:" & run.reason
  if run.verdict == evSat:
    gaps.add "sat-is-not-correctness-proof"

  l.append(
    runId = run.runId,
    subject = evidenceSubject(taskId, spec),
    kind = "engine.z3",
    status = status,
    tool = run.engine,
    toolVersion = run.engineVersion,
    envFingerprint = run.outcome.envFingerprint,
    inputDigest = run.inputDigest,
    outputDigest = run.outputDigest,
    exitCode = run.outcome.exitCode,
    durationNs = run.outcome.durationNs,
    gaps = gaps,
    verdict = toStr(run.verdict),
  )

proc canMarkVerifiedFor*(l: Ledger, subject: string, inputDigest: Digest,
                         verdict: EngineVerdict = evSat): bool =
  ## Strict composite gate: executed + produced output + the EXPECTED verdict
  ## + the SAME engine input (which binds the IrSpec identity). `canMarkVerified`
  ## alone is too weak here: an UNSAT run is also "executed with a digest".
  for e in l.entries:
    if e.subject != subject: continue
    let kindMatches = (e.verdict == toStr(verdict)) or
                      (e.verdict.len == 0 and e.kind == evidenceKind(verdict))
    if kindMatches and e.status.isExecuted and
        string(e.outputDigest).len > 0 and e.inputDigest == inputDigest:
      return true
  false

proc driverDigestOf(cfg: EngineConfig): Digest =
  if cfg.driverPath.len > 0 and fileExists(cfg.driverPath):
    Digest(sha256Hex(readFile(cfg.driverPath)))
  else:
    Digest("")

proc toolFingerprintOf*(run: EngineRun, cfg: EngineConfig): ToolFingerprint =
  ToolFingerprint(name: "z3", version: run.engineVersion,
                  toolchain: "python-" & run.pythonVersion,
                  driverDigest: driverDigestOf(cfg), os: $hostOS)

proc makeReplayRecord*(taskId: TaskId, spec: IrSpec, run: EngineRun,
                       evidenceSeq: int, cfg: EngineConfig,
                       seed: int64 = 0): ReplayRecord =
  ## Build the replay record. A run we cannot pin down says so instead of
  ## pretending to be reproducible.
  let tool = toolFingerprintOf(run, cfg)
  var blocker = ""
  if run.engineVersion.len == 0: blocker = "engine-version-not-recorded"
  elif run.pythonVersion.len == 0: blocker = "python-version-not-recorded"
  elif string(tool.driverDigest).len == 0: blocker = "driver-digest-unavailable"
  elif string(run.inputDigest).len == 0: blocker = "input-digest-missing"
  elif string(run.outputDigest).len == 0: blocker = "no-engine-output"
  newReplayRecord(string(taskId), evidenceSubject(taskId, spec),
                  run.specDigest, run.inputDigest, seed, tool,
                  evidenceSeq, toStr(run.verdict), blocker)

proc verdictEvent*(v: EngineVerdict): EventKind =
  ## SAT -> verify pass; UNSAT / UNKNOWN -> block (never "repair" an
  ## unsatisfiable spec into existence); ERROR -> fail.
  case v
  of evSat: ekVerifyPass
  of evUnsat: ekBlock
  of evUnknown: ekBlock
  of evError: ekFail

proc verdictEvent*(run: EngineRun): EventKind =
  verdictEvent(run.verdict)

proc verdictReason*(run: EngineRun): string =
  case run.verdict
  of evSat: "constraints satisfiable (not a correctness proof)"
  of evUnsat: "unsat core: " & run.unsatCore.join(", ")
  of evUnknown: "unknown: " & run.reason
  of evError: "engine error: " & run.reason
