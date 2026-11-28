## P5-C — DUAL-ENGINE COORDINATION with a declared degradation contract.
##
## The two symbolic engines already existed, but nothing joined them into one
## decision path. This module runs BOTH against the SAME IrSpec slice, records
## every real run in the ledger, arbitrates their conclusions, and states
## exactly what is missing when one cannot run.
##
## Contract:
##   * Z3 goes through the existing translator (`translateIrSpec`) and the
##     existing driver; a refused translation is recorded as a refusal, never
##     as "unknown" and never as a pass.
##   * Prolog is driven through a DECLARED translation of interval constraints:
##     only conjunctions of atomic comparisons `(op <symbol> <integer>)` are
##     accepted. Anything else is refused by name. The query constructs an
##     explicit integer witness over the declared interval, so the answer is
##     exact for that subset and NOTHING more (GAP-129).
##   * A missing executable, a timeout, an `unknown` or an `error` is written to
##     the ledger and can only BLOCK. `cpAllowDegraded` accepts a single real
##     engine, but the reasoning report then carries a degradation gap that the
##     pipeline surfaces, so a degraded run can never render as "verified".
##   * `cpRequireBoth` (default) needs two verdicts; the gate then blocks with
##     `incomplete-engines` until both really answer.
##
## Honest limits:
##   * Prolog only decides bounded integer interval conjunctions; mixed
##     arithmetic, reals, booleans and multi-symbol relations are refused
##     (GAP-129);
##   * agreement on SAT is not a correctness proof (unchanged from M3);
##   * a degraded single-engine pass is evidence of ONE engine, and the
##     pipeline downgrades the observation to "gap" accordingly.

import std/[algorithm, json, os, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./ir
import ./ledger
import ./engine_z3
import ./engine_prolog
import ./routing
import ./gate

const
  Z3GapId* = "GAP-033"
  IntervalGapId* = "GAP-129"
  DefaultDomain* = 1_000_000'i64

type
  CoordinationPolicy* = enum
    cpRequireBoth, cpAllowDegraded

  EngineReport* = object
    engine*: string
    status*: string             ## ran | unknown | error | refused | unavailable
    verdict*: EngineVerdict
    reason*: string
    inputDigest*, outputDigest*: Digest
    evidenceSeq*: int
    gaps*: seq[string]

  CoordinatedReasoning* = object
    specId*: string
    taskId*: TaskId
    policy*: CoordinationPolicy
    reports*: seq[EngineReport]
    arbitration*: Arbitration
    claims*: seq[ReasoningClaim]
    gaps*: seq[string]
    degraded*: bool
    digest*: Digest

  CoordinateConfig* = object
    runId*: RunId
    taskId*: TaskId
    fsRoot*, workdir*: string
    pythonExe*, z3DriverPath*, prologExe*: string
    timeoutMs*: int64
    policy*: CoordinationPolicy

proc toStr*(p: CoordinationPolicy): string =
  case p
  of cpRequireBoth: "require-both"
  of cpAllowDegraded: "allow-degraded"

proc defaultZ3DriverPath*(): string =
  ## The driver that ships with the module, resolved at compile time.
  currentSourcePath().parentDir / "engine_z3_driver.py"

# ---------------------------------------------------------------------------
# Declared Prolog translation: interval conjunctions only.
# ---------------------------------------------------------------------------

type
  Sex = ref object
    atom: string
    kids: seq[Sex]

  Interval = object
    hasLo*, hasHi*: bool
    lo*, hi*: int64

  PrologSlice* = object
    ok*: bool
    reason*: string
    clauses*: seq[string]
    query*: string
    domain*: seq[(string, int64, int64)]
    refusals*: seq[string]

proc parseSex(toks: seq[string], i: var int): Sex =
  if i >= toks.len: return nil
  if toks[i] == "(":
    inc i
    let node = Sex(atom: "", kids: @[])
    while i < toks.len and toks[i] != ")":
      let k = parseSex(toks, i)
      if k == nil: return nil
      node.kids.add k
    if i >= toks.len: return nil
    inc i
    return node
  if toks[i] == ")": return nil
  let a = toks[i]
  inc i
  Sex(atom: a)

proc isIntegerAtom(s: string): bool =
  if s.len == 0: return false
  var i = 0
  if s[0] == '-': i = 1
  if i >= s.len: return false
  while i < s.len:
    if s[i] notin {'0'..'9'}: return false
    inc i
  true

proc applyBound(iv: var Interval, op: string, c: int64, reason: var string): bool =
  case op
  of ">=":
    if iv.hasLo and c > iv.lo: iv.lo = c
    elif not iv.hasLo: iv.lo = c; iv.hasLo = true
    true
  of ">":
    let v = c + 1
    if iv.hasLo and v > iv.lo: iv.lo = v
    elif not iv.hasLo: iv.lo = v; iv.hasLo = true
    true
  of "<=":
    if iv.hasHi and c < iv.hi: iv.hi = c
    elif not iv.hasHi: iv.hi = c; iv.hasHi = true
    true
  of "<":
    let v = c - 1
    if iv.hasHi and v < iv.hi: iv.hi = v
    elif not iv.hasHi: iv.hi = v; iv.hasHi = true
    true
  of "=":
    if iv.hasLo and iv.lo != c: reason = "contradictory-equality"
    if iv.hasHi and iv.hi != c: reason = "contradictory-equality"
    iv.lo = c; iv.hi = c; iv.hasLo = true; iv.hasHi = true
    true
  else:
    reason = "unsupported-operator:" & op
    false

proc prologSliceFromSpec*(spec: IrSpec,
                          registry: Table[string, Constraint]): PrologSlice =
  ## Translate the hard-constraint slice into a ground Prolog query. Refusals
  ## are named; there is no approximation and no defaulted bound.
  result.ok = false
  var sortOf = initTable[string, string]()
  for inp in spec.inputs:
    let parts = inp.split(':')
    if parts.len != 2:
      result.refusals.add "malformed-input:" & inp
      continue
    sortOf[parts[0].strip()] = parts[1].strip()

  var ids = spec.hardConstraints
  ids.sort()
  var ivs = initTable[string, Interval]()
  var atoms: seq[(string, string, string)] = @[]   # symbol, op, constant
  var idsSeen = initHashSet[string]()
  for cid in ids:
    if cid in idsSeen:
      result.refusals.add "duplicate-constraint:" & cid
      continue
    idsSeen.incl cid
    if cid notin registry:
      result.refusals.add "unknown-constraint:" & cid
      continue
    let (tokOk, toks) = tokenize(registry[cid].expr)
    if not tokOk:
      result.refusals.add "unparsable-expr:" & cid
      continue
    var i = 0
    let root = parseSex(toks, i)
    if root == nil or root.atom != "" or root.kids.len != 3:
      result.refusals.add "prolog-translation-unsupported:" & cid
      continue
    let op = root.kids[0].atom
    let sym = root.kids[1].atom
    let cst = root.kids[2].atom
    if root.kids[0].kids.len > 0 or root.kids[1].kids.len > 0 or
        root.kids[2].kids.len > 0:
      result.refusals.add "prolog-translation-unsupported:" & cid
      continue
    if not sortOf.hasKey(sym) or sortOf[sym] != "Int":
      result.refusals.add "prolog-unsupported-sort:" & cid & ":" & sym
      continue
    if not isIntegerAtom(cst):
      result.refusals.add "prolog-non-integer-constant:" & cid
      continue
    var c: int64
    try:
      c = parseBiggestInt(cst).int64
    except ValueError:
      result.refusals.add "prolog-non-integer-constant:" & cid
      continue
    var why = ""
    var iv = ivs.getOrDefault(sym)
    if not applyBound(iv, op, c, why):
      result.refusals.add "prolog-translation-unsupported:" & cid & ":" & why
      continue
    if why.len > 0:
      result.refusals.add "prolog-contradiction:" & cid & ":" & why
      continue
    ivs[sym] = iv
    atoms.add (sym, op, cst)

  if result.refusals.len > 0:
    result.reason = "prolog-translation-refused"
    return
  if atoms.len == 0:
    result.refusals.add "no-hard-constraints"
    result.reason = "prolog-translation-refused"
    return

  var symbols: seq[string] = @[]
  for s in ivs.keys: symbols.add s
  symbols.sort()
  var idx = initTable[string, int]()
  var parts: seq[string] = @[]
  for k, s in symbols:
    idx[s] = k
    var iv = ivs[s]
    var lo = if iv.hasLo: iv.lo else: DefaultDomain
    var hi = if iv.hasHi: iv.hi else: DefaultDomain
    # A witness construction: when only one side is constrained, the bound
    # itself is the witness. This is exact for conjunctions of intervals.
    if not iv.hasLo: lo = hi
    if not iv.hasHi: hi = lo
    if lo < -DefaultDomain or hi > DefaultDomain:
      result.refusals.add "outside-declared-domain:" & s & ":" & $lo & ".." & $hi
      result.reason = "prolog-translation-refused"
      return
    result.domain.add (s, lo, hi)
    parts.add "between(" & $lo & ", " & $hi & ", V" & $k & ")"

  for (sym, op, cst) in atoms:
    let v = "V" & $idx[sym]
    case op
    of ">=": parts.add v & " >= " & cst
    of ">": parts.add v & " > " & cst
    of "<=": parts.add v & " =< " & cst
    of "<": parts.add v & " < " & cst
    of "=": parts.add v & " =:= " & cst
    else: discard

  result.clauses = @["prometheus_domain(0)."]
  result.query = "once((" & parts.join(", ") & "))"
  result.ok = true
  result.reason = "interval-conjunction"

# ---------------------------------------------------------------------------
# The coordinated run
# ---------------------------------------------------------------------------

proc refusedReport(engine, reason: string, digest: Digest,
                   gaps: seq[string]): EngineReport =
  EngineReport(engine: engine, status: "refused", verdict: evError,
               reason: reason, inputDigest: digest, outputDigest: digest,
               evidenceSeq: -1, gaps: gaps)

proc runCoordinated*(spec: IrSpec, registry: Table[string, Constraint],
                     l: var Ledger, cfg: CoordinateConfig): CoordinatedReasoning =
  result.specId = spec.id
  result.taskId = cfg.taskId
  result.policy = cfg.policy
  let subject = evidenceSubject(cfg.taskId, spec)

  # ---- Z3 ---------------------------------------------------------------
  let manifest = translateIrSpec(spec, registry)
  var z3Report: EngineReport
  if not manifest.ok:
    var gaps: seq[string] = @["translation-refused"]
    for r in manifest.refusals: gaps.add "z3-translation:" & r
    z3Report = refusedReport("z3", "z3-translation-refused", manifest.digest, gaps)
    let e = l.append(runId = RunId(string(cfg.runId) & "-z3-refused"),
      subject = subject, kind = "engine.z3.refused", status = esNotExecuted,
      tool = "z3", toolVersion = "", envFingerprint = Digest(""),
      inputDigest = manifest.digest, outputDigest = manifest.digest,
      exitCode = -1, gaps = gaps, verdict = "refused")
    z3Report.evidenceSeq = e.seq
  else:
    var zcfg = EngineConfig(runId: RunId(string(cfg.runId) & "-z3"),
      fsRoot: cfg.fsRoot, workdir: cfg.workdir / "z3",
      pythonExe: cfg.pythonExe, driverPath: cfg.z3DriverPath,
      timeoutMs: cfg.timeoutMs)
    let run = runEngine(manifest, zcfg)
    let e = recordEngineRun(l, cfg.taskId, spec, run)
    z3Report = EngineReport(engine: "z3",
      status: (if run.outcome.status == esSpawnFailed: "unavailable"
               else: (case run.verdict
                      of evSat, evUnsat: "ran"
                      of evUnknown: "unknown"
                      of evError: "error")),
      verdict: run.verdict, reason: run.reason,
      inputDigest: run.inputDigest, outputDigest: run.outputDigest,
      evidenceSeq: e.seq, gaps: e.gaps)
  result.reports.add z3Report

  # ---- Prolog -----------------------------------------------------------
  let slice = prologSliceFromSpec(spec, registry)
  var plReport: EngineReport
  if not slice.ok:
    var gaps: seq[string] = @[IntervalGapId & ":prolog-translation-refused"]
    for r in slice.refusals: gaps.add "prolog-translation:" & r
    let digest = Digest(sha256Hex(spec.id & "\x1f" & slice.refusals.join("\x1e")))
    plReport = refusedReport("prolog", slice.reason, digest, gaps)
    let e = l.append(runId = RunId(string(cfg.runId) & "-prolog-refused"),
      subject = subject, kind = "engine.prolog.refused", status = esNotExecuted,
      tool = "prolog", toolVersion = "", envFingerprint = Digest(""),
      inputDigest = digest, outputDigest = digest, exitCode = -1,
      gaps = gaps, verdict = "refused")
    plReport.evidenceSeq = e.seq
  else:
    let program = buildProgram("coord-" & spec.id, slice.clauses, slice.query)
    let pcfg = PrologConfig(runId: RunId(string(cfg.runId) & "-prolog"),
      fsRoot: cfg.fsRoot, workdir: cfg.workdir / "prolog", exe: cfg.prologExe,
      timeoutMs: cfg.timeoutMs)
    let run = runProlog(program, pcfg)
    let e = recordPrologRun(l, cfg.taskId, spec, run)
    var status = "ran"
    if run.verdict == evUnknown: status = "unknown"
    elif run.verdict == evError: status = "error"
    if run.reason == "prolog-unavailable" or
        run.outcome.status == esSpawnFailed: status = "unavailable"
    plReport = EngineReport(engine: "prolog", status: status,
      verdict: run.verdict, reason: run.reason,
      inputDigest: program.digest, outputDigest: run.outputDigest,
      evidenceSeq: e.seq, gaps: e.gaps)
  result.reports.add plReport

  # ---- arbitration ------------------------------------------------------
  var conclusions: seq[EngineConclusion]
  for r in result.reports:
    if r.status == "ran":
      conclusions.add EngineConclusion(engine: r.engine,
        verdict: toStr(r.verdict))
  if conclusions.len >= 2:
    result.arbitration = arbitrate(conclusions)
  else:
    result.arbitration = Arbitration(outcome: aoIncomplete, blocking: true,
      reason: "fewer than two engine conclusions (" & $conclusions.len & ")")

  # ---- claims handed to the gate ---------------------------------------
  for r in result.reports:
    if r.status in ["ran", "unknown", "error"]:
      result.claims.add ReasoningClaim(engine: r.engine, subject: subject,
        inputDigest: r.inputDigest, verdict: r.verdict)
    else:
      let gap = if r.engine == "z3": Z3GapId & ":z3-unavailable"
                else: PrologGapId & ":prolog-unavailable"
      if gap notin result.gaps: result.gaps.add gap
      let d = r.engine & "-" & r.status & ":" & r.reason
      if d notin result.gaps: result.gaps.add d

  if result.arbitration.outcome != aoAgreeSat:
    result.gaps.add "arbitration:" & toStr(result.arbitration.outcome) & ":" &
                    result.arbitration.reason

  # ---- degradation contract --------------------------------------------
  let ranCount = conclusions.len
  if ranCount < 2:
    if cfg.policy == cpAllowDegraded and ranCount == 1:
      result.degraded = true
      result.gaps.add "degraded-single-engine:" & result.reports[
        (if result.reports[0].status == "ran": 0 else: 1)].engine &
        ":" & IntervalGapId
    else:
      result.gaps.add "consensus-required:" & $ranCount & "/2"
  if result.degraded:
    # only a real SAT from the single engine advances
    if result.arbitration.outcome == aoIncomplete and
        conclusions.len == 1 and conclusions[0].verdict == "sat":
      result.arbitration = Arbitration(outcome: aoAgreeSat, blocking: false,
        reason: "degraded single-engine sat (declared policy)")

  var parts: seq[string] = @[]
  for r in result.reports:
    parts.add r.engine & ":" & r.status & ":" & toStr(r.verdict) & ":" &
             string(r.inputDigest)
  result.digest = contentDigestJson(%*{
    "spec": spec.id, "policy": toStr(cfg.policy),
    "reports": parts, "arbitration": toStr(result.arbitration.outcome),
    "degraded": result.degraded})

proc verdictOf*(r: CoordinatedReasoning, engine: string): EngineVerdict =
  for x in r.reports:
    if x.engine == engine: return x.verdict
  evError

proc ranEngines*(r: CoordinatedReasoning): int =
  for x in r.reports:
    if x.status == "ran": inc result
