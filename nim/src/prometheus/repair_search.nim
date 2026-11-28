## P5-A — RULE-DRIVEN AUTONOMOUS REPAIR SEARCH (M7 upgrade).
##
## What was missing: `repair_loop.nim` could apply, verify and roll back
## candidate patches, but the candidates themselves were supplied by the
## caller (a script or a preset mode). There was no mechanism that LOOKED at
## the failure, the specification and the source and DERIVED bounded patch
## candidates on its own.
##
## This module is that mechanism, and it stays inside the symbolic world:
##
##   locate (the real suite must fail)  ->  diagnose (spec x source x failure)
##     -> propose ranked candidates      ->  hand them to `runRepairLoop`
##     -> real compile/test/rollback     ->  ledger evidence + one gate
##
## Diagnostics are derived from three real artefacts only:
##   * the specification text (what the contract requires),
##   * the source text (its procs, parameters and body shapes),
##   * the failing suite output (the run must have produced it).
##
## Candidate rules (finite and declared — this is not general program repair):
##   R1 upper clamp missing     spec `min(<expr>, <bound>)`
##   R2 lower clamp missing     spec `max(<expr>, <bound>)`
##   R3 zero-divisor guard      spec names a zero divisor, body divides
##   R4 nil guard missing       spec names nil/空值 with a declared fallback,
##                              body dereferences a ref-object parameter
##
## Every candidate is a source-derived rewrite, ranked deterministically and
## bounded by `maxCandidates`. None of them is trusted: the patch is only
## accepted if the immutable suite passes twice under `runRepairLoop`, which
## also restores the snapshot byte-identically on failure.
##
## Honest limits (registered, not hidden):
##   * four rule families, textual diagnostics, no AST/type inference
##     (GAP-124);
##   * a repair that no rule family describes is reported as NO_CANDIDATE,
##     never approximated (GAP-125);
##   * the ranking is a declared score, not a learned policy (GAP-126).

import std/[algorithm, os, sequtils, sets, strutils]
import ./core
import ./codec
import ./sha256
import ./executor
import ./ledger
import ./repair_loop

type
  DefectClass* = enum
    dcUpperClamp, dcLowerClamp, dcZeroDivisor, dcNilGuard, dcUnsupported

  ParamShape* = object
    name*, typ*: string

  ProcShape* = object
    path*: string
    name*: string
    retType*: string
    params*: seq[ParamShape]
    headerIdx*, bodyStart*, bodyEnd*: int
    body*: seq[string]

  Diagnostic* = object
    cls*: DefectClass
    path*, procName*: string
    detail*: string

  Candidate* = object
    ruleId*: string
    cls*: DefectClass
    path*, procName*: string
    score*: int
    rationale*: string
    patch*: Patch
    changeDigest*: Digest

  RepairSearchOutcome* = enum
    rsoRepaired, rsoNoFailure, rsoNoCandidate, rsoAborted, rsoBudget

  RepairSearchConfig* = object
    repair*: RepairLoopConfig
    maxCandidates*: int = 4
    minScore*: int = 0

  RepairSearchResult* = object
    outcome*: RepairSearchOutcome
    reason*: string
    diagnostics*: seq[Diagnostic]
    candidates*: seq[Candidate]
    notes*: seq[string]
    failureDigest*, candidateDigest*: Digest
    repair*: RepairLoopResult
    gaps*: seq[string]

proc toStr*(o: RepairSearchOutcome): string =
  case o
  of rsoRepaired: "REPAIRED"
  of rsoNoFailure: "NO_FAILURE"
  of rsoNoCandidate: "NO_CANDIDATE"
  of rsoAborted: "ABORTED"
  of rsoBudget: "ABORTED_BUDGET"

proc toStr*(c: DefectClass): string =
  case c
  of dcUpperClamp: "upper-clamp"
  of dcLowerClamp: "lower-clamp"
  of dcZeroDivisor: "zero-divisor"
  of dcNilGuard: "nil-guard"
  of dcUnsupported: "unsupported"

# ---------------------------------------------------------------------------
# Text primitives (deterministic; no tokenizer dependency)
# ---------------------------------------------------------------------------

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc splitComment(line: string): tuple[code, comment: string] =
  ## Structural analysis must never read a comment as code: the fixture's
  ## `# BUG ...` text mentions `nil`, and a naive scan would believe a guard
  ## already exists (or compile the comment into a call).
  let i = line.find('#')
  if i < 0: (line, "")
  else: (line[0 ..< i], line[i .. ^1])

proc codeOnly(line: string): string = splitComment(line).code.strip()

proc bodyCode(body: seq[string]): string =
  var parts: seq[string]
  for line in body: parts.add codeOnly(line)
  parts.join("\n")

proc isIdentStart(c: char): bool = c in {'a'..'z', 'A'..'Z', '_'}
proc isIdentChar(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc identifiers(s: string): seq[string] =
  var i = 0
  while i < s.len:
    if isIdentStart(s[i]):
      var j = i
      while j < s.len and isIdentChar(s[j]): inc j
      result.add s[i ..< j]
      i = j
    else:
      inc i

proc splitTopLevel(s: string, sep: char): seq[string] =
  var depth = 0
  var start = 0
  for i, c in s:
    case c
    of '(', '[': inc depth
    of ')', ']': dec depth
    else: discard
    if c == sep and depth == 0:
      result.add s[start ..< i]
      start = i + 1
  result.add s[start .. ^1]

proc parseParams(inner: string): seq[ParamShape] =
  if inner.strip().len == 0: return
  var lastType = ""
  for part in splitTopLevel(inner, ','):
    let p = part.strip()
    if p.len == 0: continue
    let colon = p.find(':')
    if colon >= 0:
      lastType = p[colon + 1 .. ^1].strip()
      result.add ParamShape(name: p[0 ..< colon].strip(), typ: lastType)
    else:
      result.add ParamShape(name: p, typ: lastType)

proc parseProcs*(path, content: string): seq[ProcShape] =
  let lines = content.splitLines()
  var i = 0
  while i < lines.len:
    let s = lines[i].strip()
    if s.startsWith("proc ") and s.contains("("):
      let lp = s.find('(')
      var depth = 0
      var rp = -1
      for k in lp ..< s.len:
        if s[k] == '(': inc depth
        elif s[k] == ')':
          dec depth
          if depth == 0:
            rp = k
            break
      if rp > lp:
        var p = ProcShape(path: path, headerIdx: i)
        p.name = s[5 ..< lp].strip(chars = {' ', '*'})
        p.params = parseParams(s[lp + 1 ..< rp])
        p.retType = s[rp + 1 .. ^1].replace(":", "").replace("=", "").strip()
        var j = i + 1
        p.bodyStart = j
        p.bodyEnd = i
        while j < lines.len:
          let t = lines[j].strip()
          if t.len == 0:
            inc j
            continue
          if indentOf(lines[j]) <= indentOf(lines[i]): break
          p.bodyEnd = j
          inc j
        if p.bodyEnd >= p.bodyStart:
          p.body = lines[p.bodyStart .. p.bodyEnd]
        result.add p
        i = max(j, i + 1)
        continue
    inc i

proc lastCodeIdx(body: seq[string]): int =
  result = -1
  for i in countdown(body.len - 1, 0):
    let t = body[i].strip()
    if t.len == 0 or t.startsWith("##"): continue
    return i

proc bodyIndent(p: ProcShape): int =
  for line in p.body:
    if line.strip().len > 0 and not line.strip().startsWith("##"):
      return indentOf(line)
  indentOf("  ")

proc firstDocEnd(p: ProcShape): int =
  ## Index of the first non-doc line (where an inserted guard belongs).
  for i, line in p.body:
    let t = line.strip()
    if t.len > 0 and not t.startsWith("##"): return i
  p.body.len

# ---------------------------------------------------------------------------
# Specification probes
# ---------------------------------------------------------------------------

proc callSpec(spec, fnName: string): tuple[ok: bool, expr, bound: string] =
  ## Extract `fn(expr, bound)` where `bound` must be a bare identifier.
  let lower = spec.toLowerAscii
  let at = lower.find(fnName & "(")
  if at < 0: return
  let open = at + fnName.len
  var depth = 0
  var close = -1
  for k in open ..< spec.len:
    if spec[k] == '(': inc depth
    elif spec[k] == ')':
      dec depth
      if depth == 0:
        close = k
        break
  if close < 0: return
  let inside = spec[open + 1 ..< close]
  let parts = splitTopLevel(inside, ',')
  if parts.len != 2: return
  let bound = parts[1].strip()
  if bound.len == 0 or not isIdentStart(bound[0]): return
  for c in bound:
    if not isIdentChar(c): return
  (true, parts[0].strip(), bound)

proc intAfter(s, marker: string): tuple[ok: bool, value: int64] =
  let lower = s.toLowerAscii
  let at = lower.find(marker)
  if at < 0: return
  var i = at + marker.len
  while i < s.len:
    if s[i] in {'0'..'9'}:
      var j = i
      while j < s.len and s[j] in {'0'..'9'}: inc j
      try: return (true, parseBiggestInt(s[i ..< j]).int64)
      except ValueError: return
    inc i

proc firstQuoted(s: string): tuple[ok: bool, value: string] =
  let a = s.find('"')
  if a < 0: return
  let b = s.find('"', a + 1)
  if b < 0: return
  (true, s[a + 1 ..< b])

proc refObjectTypes(source: string): HashSet[string] =
  result = initHashSet[string]()
  for line in source.splitLines():
    let t = line.strip()
    if t.startsWith("type ") and t.contains("=") and
        t.toLowerAscii.contains("ref object"):
      let after = t[5 .. ^1]
      let eq = after.find('=')
      if eq > 0:
        let name = after[0 ..< eq].strip(chars = {' ', '*'})
        if name.len > 0: result.incl name

proc paramType(p: ProcShape, name: string): string =
  for q in p.params:
    if q.name == name: return q.typ
  ""

# ---------------------------------------------------------------------------
# Patch assembly
# ---------------------------------------------------------------------------

proc rebuild(p: ProcShape, newBody: seq[string], content: string): string =
  let lines = content.splitLines()
  var outLines: seq[string]
  for k in 0 ..< p.bodyStart: outLines.add lines[k]
  for b in newBody: outLines.add b
  for k in p.bodyEnd + 1 ..< lines.len: outLines.add lines[k]
  result = outLines.join("\n")
  if content.endsWith("\n"): result.add "\n"

proc contentOf(files: seq[(string, string)], path: string): string =
  for (p, c) in files:
    if p == path: return c
  ""

# ---------------------------------------------------------------------------
# Rules — each returns a Candidate only when the spec, the source and the
# failure all agree that the class applies. "No rule applies" is a result.
# ---------------------------------------------------------------------------

proc clampCandidate(p: ProcShape, content, spec: string,
                    wantMax: bool): tuple[ok: bool, cand: Candidate] =
  let fnName = if wantMax: "max" else: "min"
  let cs = callSpec(spec, fnName)
  if not cs.ok: return
  if paramType(p, cs.bound).len == 0: return
  let joined = bodyCode(p.body)
  if joined.contains("min(") or joined.contains("max("): return
  let li = lastCodeIdx(p.body)
  if li < 0: return
  let (code, comment) = splitComment(p.body[li].strip())
  let expr = code.strip()
  if expr.len == 0: return
  var used = 0
  for q in p.params:
    if identifiers(expr).contains(q.name): inc used
  if used < 2: return
  var newBody = p.body
  let ind = indentOf(p.body[li])
  newBody[li] = repeat(' ', ind) & "return " & fnName & "((" & expr & "), " &
                cs.bound & ")" &
                (if comment.len > 0: "  " & comment else: "")
  let newContent = rebuild(p, newBody, content)
  if newContent == content: return
  var c = Candidate(
    ruleId: (if wantMax: "r-lower-clamp" else: "r-upper-clamp"),
    cls: (if wantMax: dcLowerClamp else: dcUpperClamp),
    path: p.path, procName: p.name,
    score: (if wantMax: 98 else: 100),
    rationale: "spec requires " & fnName & "(<expr>, " & cs.bound &
               ") but " & p.name & " returns the raw expression",
    patch: Patch(attemptId: (if wantMax: "lower-clamp" else: "upper-clamp") &
                          ":" & p.name,
                 files: @[(p.path, newContent)]))
  c.changeDigest = Digest(sha256Hex(newContent))
  (true, c)

proc zeroDivisorCandidate(p: ProcShape, content, spec: string):
                          tuple[ok: bool, cand: Candidate] =
  let lowerSpec = spec.toLowerAscii
  if not (lowerSpec.contains("zero") or spec.contains("零") or
          lowerSpec.contains("divisor is 0")): return
  if p.retType notin ["int", "int64", "int32"]: return
  let li = lastCodeIdx(p.body)
  if li < 0: return
  let expr = codeOnly(p.body[li])
  var opAt = -1
  var opLen = 0
  for (op, n) in [(" div ", 5), (" mod ", 5)]:
    let k = expr.rfind(op)
    if k > opAt: opAt = k; opLen = n
  if opAt < 0: return
  let rhs = expr[opAt + opLen .. ^1].strip()
  var i = 0
  while i < rhs.len and isIdentChar(rhs[i]): inc i
  let divisor = rhs[0 ..< i]
  if paramType(p, divisor).len == 0: return
  var fallback = 0'i64
  let rv = intAfter(spec, "returns")
  if rv.ok: fallback = rv.value
  var guard: seq[string]
  let ind = repeat(' ', bodyIndent(p))
  guard.add ind & "if " & divisor & " == 0:"
  guard.add ind & "  return " & $fallback
  let insertAt = firstDocEnd(p)
  var newBody = p.body[0 ..< insertAt] & guard & p.body[insertAt .. ^1]
  let li2 = newBody.len - 1
  let (zc, zcm) = splitComment(newBody[li2].strip())
  newBody[li2] = ind & "return " & zc.strip() &
                 (if zcm.len > 0: "  " & zcm else: "")
  let newContent = rebuild(p, newBody, content)
  if newContent == content: return
  var c = Candidate(
    ruleId: "r-zero-divisor-guard", cls: dcZeroDivisor, path: p.path,
    procName: p.name, score: 90,
    rationale: "spec declares a zero-divisor fallback (" & $fallback &
               "); " & p.name & " divides by " & divisor & " unguarded",
    patch: Patch(attemptId: "zero-divisor:" & p.name,
                 files: @[(p.path, newContent)]))
  c.changeDigest = Digest(sha256Hex(newContent))
  (true, c)

proc nilGuardCandidate(p: ProcShape, content, source, spec: string):
                       tuple[ok: bool, cand: Candidate] =
  let lowerSpec = spec.toLowerAscii
  if not (lowerSpec.contains("nil") or spec.contains("空值")): return
  let refs = refObjectTypes(source)
  if refs.len == 0: return
  var nilParam = ""
  for q in p.params:
    if q.typ in refs: nilParam = q.name
  if nilParam.len == 0: return
  let joined = bodyCode(p.body)
  if joined.contains("nil"): return
  let li = lastCodeIdx(p.body)
  if li < 0: return
  if not identifiers(codeOnly(p.body[li])).contains(nilParam) and
      not codeOnly(p.body[li]).contains(nilParam & "."): return
  var fallback = ""
  let q = firstQuoted(spec)
  if q.ok:
    fallback = "\"" & q.value & "\""
  else:
    let rv = intAfter(spec, "returns")
    if rv.ok: fallback = $rv.value
  if fallback.len == 0: return
  var guard: seq[string]
  let ind = repeat(' ', bodyIndent(p))
  guard.add ind & "if " & nilParam & " == nil:"
  guard.add ind & "  return " & fallback
  let insertAt = firstDocEnd(p)
  var newBody = p.body[0 ..< insertAt] & guard & p.body[insertAt .. ^1]
  let li2 = newBody.len - 1
  let (nc, ncm) = splitComment(newBody[li2].strip())
  newBody[li2] = ind & "return " & nc.strip() &
                 (if ncm.len > 0: "  " & ncm else: "")
  let newContent = rebuild(p, newBody, content)
  if newContent == content: return
  var c = Candidate(
    ruleId: "r-nil-guard", cls: dcNilGuard, path: p.path,
    procName: p.name, score: 88,
    rationale: "spec declares nil handling (" & fallback & "); " & p.name &
               " dereferences " & nilParam & " unguarded",
    patch: Patch(attemptId: "nil-guard:" & p.name,
                 files: @[(p.path, newContent)]))
  c.changeDigest = Digest(sha256Hex(newContent))
  (true, c)

# ---------------------------------------------------------------------------
# Diagnose + propose
# ---------------------------------------------------------------------------

proc diagnose*(files: seq[(string, string)], specText,
               failureText: string): seq[Diagnostic] =
  ## `failureText` is the REAL output of the failing suite. An empty failure
  ## text means "nothing failed", so no repair is diagnosed.
  if failureText.strip().len == 0: return
  for (path, content) in files:
    let source = content
    for p in parseProcs(path, content):
      var hit = false
      let up = clampCandidate(p, content, specText, false)
      if up.ok:
        hit = true
        result.add Diagnostic(cls: dcUpperClamp, path: path,
          procName: p.name, detail: up.cand.rationale)
      let low = clampCandidate(p, content, specText, true)
      if low.ok:
        hit = true
        result.add Diagnostic(cls: dcLowerClamp, path: path,
          procName: p.name, detail: low.cand.rationale)
      let zd = zeroDivisorCandidate(p, content, specText)
      if zd.ok:
        hit = true
        result.add Diagnostic(cls: dcZeroDivisor, path: path,
          procName: p.name, detail: zd.cand.rationale)
      let ng = nilGuardCandidate(p, content, source, specText)
      if ng.ok:
        hit = true
        result.add Diagnostic(cls: dcNilGuard, path: path,
          procName: p.name, detail: ng.cand.rationale)
      if not hit and specText.strip().len > 0:
        result.add Diagnostic(cls: dcUnsupported, path: path,
          procName: p.name, detail: "no-rule-matched")

proc proposeRepairs*(diags: seq[Diagnostic], files: seq[(string, string)],
                     specText: string): seq[Candidate] =
  ## Turn diagnostics into concrete, ranked, deduplicated patch candidates.
  for d in diags:
    let content = contentOf(files, d.path)
    if content.len == 0: continue
    var procs: seq[ProcShape]
    for p in parseProcs(d.path, content):
      if p.name == d.procName: procs.add p
    for p in procs:
      case d.cls
      of dcUpperClamp:
        let r = clampCandidate(p, content, specText, false)
        if r.ok: result.add r.cand
      of dcLowerClamp:
        let r = clampCandidate(p, content, specText, true)
        if r.ok: result.add r.cand
      of dcZeroDivisor:
        let r = zeroDivisorCandidate(p, content, specText)
        if r.ok: result.add r.cand
      of dcNilGuard:
        let r = nilGuardCandidate(p, content, content, specText)
        if r.ok: result.add r.cand
      of dcUnsupported: discard

  # dedupe identical products, then rank deterministically
  var seen = initHashSet[string]()
  var unique: seq[Candidate]
  for c in result:
    if string(c.changeDigest) in seen: continue
    seen.incl string(c.changeDigest)
    unique.add c
  unique.sort(proc(a, b: Candidate): int =
    if a.score != b.score: return cmp(b.score, a.score)
    if a.ruleId != b.ruleId: return cmp(a.ruleId, b.ruleId)
    if a.path != b.path: return cmp(a.path, b.path)
    cmp(a.procName, b.procName))
  unique

proc candidateSetDigest*(cs: seq[Candidate]): Digest =
  var parts: seq[string]
  for c in cs:
    parts.add c.ruleId & ":" & c.procName & ":" & string(c.changeDigest)
  Digest(sha256Hex(parts.join("\n")))

# ---------------------------------------------------------------------------
# The search (locate -> diagnose -> propose -> repair loop)
# ---------------------------------------------------------------------------

proc runLocate(cfg: RepairLoopConfig): tuple[text: string, ran: bool,
                                             exitCode: int32, status: ExecStatus] =
  let spec = ExecSpec(
    runId: RunId(string(cfg.runId) & "-locate"), argv: cfg.testArgv,
    workdir: cfg.repoRoot, fsRoot: cfg.repoRoot, timeoutMs: cfg.timeoutMs,
    envAllowlist: @["PATH", "SystemRoot", "SystemDrive", "WINDIR", "TEMP",
                    "TMP", "USERPROFILE", "HOME", "LOCALAPPDATA"],
    maxOutputBytes: 262_144)
  let o = runControlled(spec)
  result.ran = o.status.isExecuted
  result.exitCode = o.exitCode
  result.status = o.status
  for path in [o.stdoutPath, o.stderrPath]:
    if fileExists(path):
      try: result.text.add readFile(path)
      except CatchableError: discard
  if result.text.len > 131_072:
    result.text = result.text[result.text.len - 131_072 .. ^1]

proc textOfTree(root: string): string =
  var parts: seq[string]
  for rel in walkFilesSorted(root):
    parts.add readFile(root / rel)
  parts.join("\n")

proc runRepairSearch*(cfg: RepairSearchConfig): RepairSearchResult =
  ## Full autonomous pass. The locate run, the diagnose step and the repair
  ## loop all read the SAME live tree; `runRepairLoop` re-materialises the
  ## pristine fixture before patching, so no diagnosis state leaks into it.
  result.outcome = rsoNoCandidate
  let rc = cfg.repair

  if dirExists(rc.repoRoot): removeDir(rc.repoRoot)
  copyFixture(rc.fixtureRoot, rc.repoRoot)

  let locate = runLocate(rc)
  result.failureDigest = Digest(sha256Hex(locate.text))
  if not locate.ran:
    result.outcome = rsoAborted
    result.reason = "locate_" & toStr(locate.status)
    return
  if locate.exitCode == 0:
    result.outcome = rsoNoFailure
    result.reason = "suite_passed_before_search"
    return

  let specText = textOfTree(rc.repoRoot / rc.specDir)
  var files: seq[(string, string)]
  for rel in walkFilesSorted(rc.repoRoot):
    if rel.startsWith(rc.specDir & "/") or rel.startsWith(rc.testsDir & "/"):
      continue
    files.add (rel, readFile(rc.repoRoot / rel))

  result.diagnostics = diagnose(files, specText, locate.text)
  var cands = proposeRepairs(result.diagnostics, files, specText)
  cands = cands.filterIt(it.score >= cfg.minScore)
  if cfg.maxCandidates <= 0:
    result.outcome = rsoBudget
    result.reason = "candidate-budget:" & $cfg.maxCandidates
    result.candidates = @[]
    result.candidateDigest = candidateSetDigest(@[])
    return
  if cands.len > cfg.maxCandidates:
    result.gaps.add "candidate-budget-truncated:" & $cands.len & ">" &
                    $cfg.maxCandidates
    cands.setLen(cfg.maxCandidates)
  result.candidates = cands
  result.candidateDigest = candidateSetDigest(cands)
  if cands.len == 0:
    result.outcome = rsoNoCandidate
    result.reason = "no-rule-applicable"
    for d in result.diagnostics:
      if d.cls == dcUnsupported:
        result.notes.add "unsupported:" & d.path & ":" & d.procName
    return

  var patches: seq[Patch]
  for c in cands: patches.add c.patch
  result.repair = runRepairLoop(rc, patches)
  if result.repair.outcome == "REPAIRED":
    result.outcome = rsoRepaired
    result.reason = result.repair.reason
  else:
    result.outcome = rsoAborted
    result.reason = result.repair.reason

  result.gaps.add "rule-families-are-finite:GAP-124"
  result.gaps.add "no-ast-or-type-inference:GAP-125"
  result.gaps.add "ranking-is-declared-not-learned:GAP-126"

# ---------------------------------------------------------------------------
# Evidence + the one gate
# ---------------------------------------------------------------------------

proc appendRepairSearchEvidence*(l: var Ledger, subject: string,
                                 r: RepairSearchResult) =
  ## Facts only: the locate output digest, each candidate that was generated,
  ## the terminal outcome, and the real suite runs from the repair loop.
  var diagGaps = r.gaps
  for d in r.diagnostics:
    if d.cls == dcUnsupported: diagGaps.add "no-rule:" & d.path & ":" & d.procName
  discard l.append(
    runId = RunId(subject & "-diagnose"), subject = subject,
    kind = "repair.diagnose", status = esCompleted, tool = "repair-search",
    toolVersion = "p5a", envFingerprint = Digest(""),
    inputDigest = r.failureDigest, outputDigest = r.failureDigest,
    exitCode = 0, gaps = diagGaps, verdict = "diagnosed")

  for c in r.candidates:
    discard l.append(
      runId = RunId(subject & "-" & c.ruleId), subject = subject,
      kind = "repair.candidate", status = esNotExecuted,
      tool = "repair-search", toolVersion = "p5a",
      envFingerprint = Digest(""), inputDigest = c.changeDigest,
      outputDigest = Digest(""), exitCode = -1,
      gaps = @["candidate-unverified-until-suite-passes:" & c.ruleId &
               ":" & $c.score],
      verdict = "candidate:" & c.ruleId)

  let finalDigest = block:
    if string(r.repair.finalDigest).len == 64: r.repair.finalDigest
    elif string(r.repair.snapshotDigest).len == 64: r.repair.snapshotDigest
    else: Digest(sha256Hex(""))
  var gaps = r.gaps
  if r.outcome == rsoAborted:
    gaps.add "rolled-back-to-snapshot"
  discard l.append(
    runId = RunId(subject & "-outcome"), subject = subject,
    kind = "repair.outcome", status = esCompleted, tool = "repair-search",
    toolVersion = "p5a", envFingerprint = Digest(""),
    inputDigest = r.candidateDigest, outputDigest = finalDigest,
    exitCode = (if r.outcome == rsoRepaired: 0 else: 1), gaps = gaps,
    verdict = toStr(r.outcome))

  if r.repair.iterations.len > 0:
    appendRepairEvidence(l, subject, r.repair)

proc repairSearchGatePasses*(l: Ledger, subject: string): bool =
  ## A repair counts only when (a) a real failure was diagnosed, (b) at least
  ## one rule actually produced a candidate, and (c) the terminal outcome says
  ## the suite passed twice. No candidate, no rollback-only run, no evidence,
  ## no pass.
  var diagnosed, candidate, repaired = false
  for e in l.entries:
    if e.subject != subject: continue
    case e.kind
    of "repair.diagnose": diagnosed = e.status == esCompleted
    of "repair.candidate": candidate = true
    of "repair.outcome": repaired = e.verdict == "REPAIRED"
    else: discard
  diagnosed and candidate and repaired

proc repairSearchCanMarkRepaired*(l: Ledger, subject: string): bool =
  l.canMarkVerified(subject) and repairSearchGatePasses(l, subject)
