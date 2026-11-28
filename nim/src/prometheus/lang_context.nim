## M5+ — CONTEXTUAL requirement parsing: cross-sentence references and
## compound conditions, still strictly symbolic and declared.
##
## The base grammar (`lang.nim`) refuses a sentence that uses a pronoun, because
## one sentence alone cannot say what "it" means. This module adds the missing
## layer WITHOUT weakening that refusal:
##
##   1. CROSS-SENTENCE REFERENCE — a sentence that begins with a declared
##      pronoun ("it", "its", "they", "their", "其上限", "其下限", "其值") is
##      resolved against the subjects extracted from the PREVIOUS sentences
##      (default window 3). Resolution is allowed ONLY when exactly one
##      distinct antecedent subject exists. Two candidates or none is A1 and
##      no node. Every resolved node carries the declared policy name and the
##      antecedent in its provenance.
##
##   2. COMPOUND CONDITIONS — four declared clause shapes are recognised and
##      recorded with their own clause id, source span and status:
##        ckConditional  "if <condition>, <requirement>" / "when ..." / "若…，…"
##        ckException    "<requirement> unless <condition>" / "except when" / "除非"
##        ckFallback     "otherwise <bound>" / "otherwise return ..." / "否則…"
##        ckPriority     "priority N: ..." / "優先級 N"
##      A clause that is missing its value/number is `needs-clarification`
##      and becomes an IrSpec gap; nothing is defaulted.
##
##   3. IR PROJECTION — `contextToIrSpec` turns the result into a real IrSpec:
##      unconditional bounds become hard constraints with deterministic symbol
##      names (v0, v1, …) and byte-exact provenance; scoped bounds become SOFT
##      constraints (recorded and shown, NOT asserted by the gate); conflicting
##      unconditional bounds become a hard conflict, so the gate blocks.
##
## Honest limits (registered):
##   * the pronoun lexicon is a declared finite list, not anaphora in general
##     (GAP-127);
##   * a scoped bound is NOT compared against the unconditional bound — the
##     engine cannot know whether the exception applies, so the scoped
##     constraint is carried as evidence only (GAP-128);
##   * units are text-level: a differing unit is reported, never converted;
##   * existence requirements cannot be expressed as interval constraints and
##     are reported as a gap rather than asserted.

import std/[algorithm, json, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./ir
import ./lang

export lang

const
  ContextVersion* = "prometheus/req-context@1"
  DefaultReferenceWindow* = 3
  PronounPolicy* = "declared-pronoun-resolution"

type
  ClauseKind* = enum
    ckConditional, ckException, ckFallback, ckPriority

  CompoundClause* = object
    clauseId*, requirementId*: string
    kind*: ClauseKind
    subject*, condition*: string
    fallbackText*: string
    fallbackValue*: int64
    hasFallbackValue*: bool
    priority*: int
    hasPriority*: bool
    span*: SourceSpan
    status*: string             ## "bound" | "needs-clarification"

  Resolution* = object
    pronoun*, antecedent*, requirementId*: string
    sentenceIndex*: int
    rewritten*: string

  CtxResult* = object
    docId*: string
    grammar*: GrammarBoundary
    nodes*: seq[ExtractedNode]
    compounds*: seq[CompoundClause]
    resolutions*: seq[Resolution]
    clarifications*: seq[Clarification]
    refusals*: seq[string]
    notes*: seq[string]
    boundaryDigest*, corpusDigest*: Digest

  SubjectBinding* = object
    subject*, symbol*, unit*: string

proc toStr*(k: ClauseKind): string =
  case k
  of ckConditional: "conditional"
  of ckException: "exception"
  of ckFallback: "fallback"
  of ckPriority: "priority"

# ---------------------------------------------------------------------------
# Text helpers (deterministic; all offsets are byte offsets into the document)
# ---------------------------------------------------------------------------

proc shiftSpan(sp: SourceSpan, off: int): SourceSpan =
  SourceSpan(docId: sp.docId, startIdx: sp.startIdx + off,
             endIdx: sp.endIdx + off)

const SubjectQualifiers = [
  "upper bound", "lower bound", "upper limit", "lower limit",
  "maximum value", "minimum value", "max value", "min value",
  "bound", "limit", "value",
  "上限", "下限", "最大值", "最小值", "值",
]

proc normalizeSubject*(s: string): string =
  ## Strip a trailing qualifier from a possessive reference so that
  ## "latency upper bound" and "latency" name the SAME subject. The qualifier
  ## list is declared; nothing is inferred from the text.
  result = s.strip()
  var go = true
  while go and result.len > 0:
    go = false
    let low = toLowerAscii(result)
    for q in SubjectQualifiers:
      if result.len <= q.len: continue
      if low.endsWith(" " & q):
        result = result[0 ..< result.len - q.len - 1].strip()
        go = true
        break
      elif result.endsWith(q):
        result = result[0 ..< result.len - q.len].strip()
        go = true
        break

proc firstInt(s: string, fromIdx = 0): tuple[ok: bool, value: int64, at, len: int] =
  var i = max(fromIdx, 0)
  while i < s.len:
    if s[i] in {'0'..'9'}:
      var j = i
      while j < s.len and s[j] in {'0'..'9'}: inc j
      if j - i > 18: return (false, 0'i64, -1, 0)
      try:
        return (true, parseBiggestInt(s[i ..< j]).int64, i, j - i)
      except ValueError:
        return (false, 0'i64, -1, 0)
    inc i
  (false, 0'i64, -1, 0)

proc skipSpaces(s: string, i: int): int =
  result = i
  while result < s.len and s[result] in {' ', '\t'}: inc result

proc stripLeadingPunct(s: string): int =
  ## Byte count of leading separators (space, ':', '：', ',', '，').
  result = 0
  while result < s.len and s[result] in {' ', '\t', ':', ',', '\r', '\n'}:
    inc result

# ---------------------------------------------------------------------------
# Declared clause markers
# ---------------------------------------------------------------------------

type
  PriorityHit = object
    found*: bool
    hasNumber*: bool
    value*: int
    rest*: string
    restOff*: int

proc findPriority(sent: string): PriorityHit =
  let lower = toLowerAscii(sent)
  var at = -1
  var mlen = 0
  for marker in ["priority", "優先級", "優先"]:
    let i = lower.find(marker)
    if i >= 0 and (at < 0 or i < at):
      at = i
      mlen = marker.len
  if at < 0: return
  result.found = true
  let num = firstInt(sent, at + mlen)
  var start = 0
  if num.ok:
    result.hasNumber = true
    result.value = int(num.value)
    start = skipSpaces(sent, num.at + num.len)
  else:
    start = skipSpaces(sent, at + mlen)
  if start < sent.len:
    if sent[start] == ':' or sent[start] == ',':
      start = skipSpaces(sent, start + 1)
    elif start + 3 <= sent.len and sent[start ..< start + 3] == "：":
      start = skipSpaces(sent, start + 3)
  result.rest = sent[start .. ^1].strip()
  let idx = if result.rest.len > 0: sent.find(result.rest) else: -1
  result.restOff = if idx >= 0: idx else: start

type
  ConditionalHit = object
    found*: bool
    condition*: string
    rest*: string
    restOff*: int

proc findConditional(sent: string): ConditionalHit =
  let lower = toLowerAscii(sent)
  var prefix = ""
  var start = 0
  if lower.startsWith("if "):
    prefix = "if "
    start = 3
  elif lower.startsWith("when "):
    prefix = "when "
    start = 5
  elif sent.startsWith("若"):
    prefix = "若"
    start = 3                     # UTF-8 byte length of 若
  elif sent.startsWith("如果"):
    prefix = "如果"
    start = 6
  else:
    return
  let sep = if prefix in ["若", "如果"]: sent.find("，", start)
            else: sent.find(",", start)
  if sep < 0 or sep + 1 >= sent.len: return
  result.found = true
  result.condition = sent[start ..< sep].strip()
  var restStart = sep + (if prefix in ["若", "如果"]: 3 else: 1)
  restStart = skipSpaces(sent, restStart)
  result.rest = sent[restStart .. ^1].strip()
  let idx = sent.find(result.rest)
  result.restOff = if idx >= 0: idx else: restStart

type
  ExceptionHit = object
    found*: bool
    main*: string
    condition*: string

proc findException(sent: string): ExceptionHit =
  let lower = toLowerAscii(sent)
  var at = -1
  var mlen = 0
  for marker in [" unless ", " except when ", " except ", "除非"]:
    let i = lower.find(marker)
    if i >= 0 and (at < 0 or i < at):
      at = i
      mlen = marker.len
  if at < 0: return
  result.found = true
  result.main = sent[0 ..< at].strip()
  result.condition = sent[at + mlen .. ^1].strip()

type
  FallbackHit = object
    found*: bool
    rest*: string
    restOff*: int

proc findFallback(sent: string): FallbackHit =
  let lower = toLowerAscii(sent)
  var mlen = 0
  for marker in ["otherwise", "else ", "否則，", "否則"]:
    if lower.startsWith(marker):
      mlen = marker.len
      break
  if mlen == 0: return
  result.found = true
  var start = mlen
  start = skipSpaces(sent, start)
  # an optional connector: ",", ":", "，", "："
  while start < sent.len:
    if sent[start] in {',', ':'}:
      start = skipSpaces(sent, start + 1)
    elif start + 3 <= sent.len and
        (sent[start ..< start + 3] == "，" or
         sent[start ..< start + 3] == "："):
      start = skipSpaces(sent, start + 3)
    else:
      break
  result.rest = sent[start .. ^1].strip()
  result.restOff = if sent.find(result.rest) >= 0: sent.find(result.rest)
                   else: start

proc stripQualifierPrefix(s: string): string =
  ## "lower bound must be at least 5" -> "must be at least 5". The bound
  ## qualifier is redundant once the relation keyword is read, and dropping it
  ## keeps the subject identical to a plain bound on the same noun.
  let low = toLowerAscii(s)
  for q in ["upper bound ", "lower bound ", "upper limit ", "lower limit ",
            "maximum value ", "minimum value ", "max value ", "min value ",
            "maximum ", "minimum ", "max ", "min ", "上限", "下限"]:
    if low.startsWith(q): return s[q.len .. ^1]
  s

type
  PronounHit = object
    found*: bool
    pronoun*: string
    rest*: string
    cjk*: bool

proc leadingPronoun(sent: string): PronounHit =
  let lower = toLowerAscii(sent)
  for (p, n) in [("its ", "its"), ("it ", "it"),
                 ("their ", "their"), ("they ", "they")]:
    if lower.startsWith(p):
      result.found = true
      result.pronoun = n
      result.rest = sent[p.len .. ^1]
      return
  for p in ["其上限", "其下限", "其值"]:
    if sent.startsWith(p):
      result.found = true
      result.pronoun = "其"
      result.rest = sent[3 .. ^1]        # 其 is 3 UTF-8 bytes
      result.cjk = true
      return
  for p in ["它們", "他们"]:
    if sent.startsWith(p):
      result.found = true
      result.pronoun = p
      result.rest = sent[p.len .. ^1]
      result.cjk = true
      return

# ---------------------------------------------------------------------------
# Fragment merge — everything comes from lang.parseRequirements, so the base
# rule ids, values, units and refusals stay identical to single-sentence use.
# ---------------------------------------------------------------------------

proc mergeFragment(res: var CtxResult, reqId, fragment: string, off: int,
                   scope: string, counter: var int,
                   stamp: SourceSpan) =
  let pres = parseRequirements(res.docId, fragment, res.grammar)
  for n in pres.nodes:
    var nn = n
    inc counter
    nn.nodeId = res.docId & "-n" & $counter
    nn.requirementId = reqId
    nn.provenance.requirementId = reqId
    nn.provenance.span =
      if stamp.endIdx > stamp.startIdx: stamp
      else: shiftSpan(n.provenance.span, off)
    nn.subject = normalizeSubject(nn.subject)
    if scope.len > 0 and scope notin nn.flags: nn.flags.add scope
    res.nodes.add nn
  for c in pres.clarifications:
    var cc = c
    cc.requirementId = reqId
    cc.span = if stamp.endIdx > stamp.startIdx: stamp
              else: shiftSpan(c.span, off)
    res.clarifications.add cc
  for r in pres.refusals:
    if r notin res.refusals: res.refusals.add r

# ---------------------------------------------------------------------------
# Conflict scan — only UNCONDITIONAL nodes are compared. A scoped bound is
# carried as evidence, never asserted against the default branch.
# ---------------------------------------------------------------------------

proc isScoped(n: ExtractedNode): bool =
  for f in n.flags:
    if f.startsWith("scope:"): return true
  false

proc markConflict(res: var CtxResult, i, j: int, key: string) =
  if "conflict" notin res.nodes[i].flags: res.nodes[i].flags.add "conflict"
  if j >= 0 and "conflict" notin res.nodes[j].flags:
    res.nodes[j].flags.add "conflict"
  res.clarifications.add Clarification(code: acConflict,
    requirementId: res.nodes[i].requirementId,
    span: res.nodes[i].provenance.span,
    detail: "conflicting-bounds:" & key)

proc conflictScan(res: var CtxResult) =
  var lo = initTable[string, (int64, int)]()
  var hi = initTable[string, (int64, int)]()
  var unitOf = initTable[string, string]()
  for i in 0 ..< res.nodes.len:
    let n = res.nodes[i]
    if n.kind == "existence" or isScoped(n): continue
    let key = toLowerAscii(n.subject)
    if key.len == 0: continue
    if n.unit.len > 0:
      if unitOf.hasKey(key) and unitOf[key].len > 0 and unitOf[key] != n.unit:
        let note = "unit-mismatch:" & key & ":" & unitOf[key] & "/" & n.unit
        if note notin res.notes: res.notes.add note
        continue
      unitOf[key] = n.unit
    case n.op
    of ">=":
      if hi.hasKey(key) and hi[key][0] < n.value:
        markConflict(res, i, hi[key][1], key)
      lo[key] = (n.value, i)
    of "<=":
      if lo.hasKey(key) and lo[key][0] > n.value:
        markConflict(res, i, lo[key][1], key)
      hi[key] = (n.value, i)
    of "=":
      if lo.hasKey(key) and lo[key][0] > n.value:
        markConflict(res, i, lo[key][1], key)
      if hi.hasKey(key) and hi[key][0] < n.value:
        markConflict(res, i, hi[key][1], key)
      lo[key] = (n.value, i)
      hi[key] = (n.value, i)
    else: discard

# ---------------------------------------------------------------------------
# The parser
# ---------------------------------------------------------------------------

proc subjectsOf(res: CtxResult, reqId: string): seq[string] =
  var seen = initHashSet[string]()
  for n in res.nodes:
    if n.requirementId != reqId: continue
    let s = toLowerAscii(n.subject)
    if s.len == 0 or s in seen: continue
    seen.incl s
    result.add n.subject

proc candidateAntecedents(history: seq[seq[string]], si, window: int): seq[string] =
  var seen = initHashSet[string]()
  var start = max(0, si - window)
  for k in countdown(si - 1, start):
    for s in history[k]:
      let key = toLowerAscii(s)
      if key.len == 0 or key in seen: continue
      seen.incl key
      result.add s

proc parseContext*(docId, doc: string,
                   boundary: GrammarBoundary = defaultBoundary(),
                   referenceWindow = DefaultReferenceWindow): CtxResult =
  result = CtxResult(docId: docId, boundaryDigest: boundary.digest,
                     corpusDigest: Digest(sha256Hex(doc)), grammar: boundary)
  let sents = splitSentences(doc)
  var counter = 0
  var history: seq[seq[string]] = @[]

  for si, (sent, s, e) in sents:
    let reqId = docId & "#" & $si
    let span = SourceSpan(docId: docId, startIdx: s, endIdx: e)
    var work = sent
    var workOff = s
    var bodyScope = ""
    var clauses: seq[CompoundClause]

    # ---- priority -------------------------------------------------------
    let pr = findPriority(work)
    if pr.found:
      var cl = CompoundClause(clauseId: "k" & $si & "-prio", requirementId: reqId,
        kind: ckPriority, priority: pr.value, hasPriority: pr.hasNumber,
        status: "bound", span: span)
      if not pr.hasNumber:
        cl.status = "needs-clarification"
        result.clarifications.add Clarification(code: acMissingBound,
          requirementId: reqId, span: span,
          detail: "priority-without-number")
      clauses.add cl
      work = pr.rest
      workOff = pr.restOff

    # ---- conditional ----------------------------------------------------
    let cd = findConditional(work)
    if cd.found:
      clauses.add CompoundClause(clauseId: "k" & $si & "-cond",
        requirementId: reqId, kind: ckConditional, condition: cd.condition,
        status: "bound", span: span)
      bodyScope = "scope:conditional:k" & $si & "-cond"
      work = cd.rest
      workOff = cd.restOff

    # ---- exception ------------------------------------------------------
    let ex = findException(work)
    var exceptionCond = ""
    if ex.found:
      exceptionCond = ex.condition
      clauses.add CompoundClause(clauseId: "k" & $si & "-exc",
        requirementId: reqId, kind: ckException, condition: ex.condition,
        status: "bound", span: span)
      if ex.main.len > 0:
        work = ex.main
        let idx = sent.find(ex.main)
        workOff = if idx >= 0: idx else: workOff
      else:
        work = ""

    # ---- fallback -------------------------------------------------------
    let fb = findFallback(work)
    if fb.found:
      var cl = CompoundClause(clauseId: "k" & $si & "-fb", requirementId: reqId,
        kind: ckFallback, condition: "", fallbackText: fb.rest,
        status: "needs-clarification", span: span)
      let num = firstInt(fb.rest, 0)
      let qa = fb.rest.find('"')
      if num.ok:
        cl.hasFallbackValue = true
        cl.fallbackValue = num.value
        cl.status = "bound"
      elif qa >= 0 and fb.rest.find('"', qa + 1) > qa:
        cl.hasFallbackValue = false
        cl.status = "bound"
      else:
        result.clarifications.add Clarification(code: acMissingBound,
          requirementId: reqId, span: span, detail: "fallback-without-value")
      clauses.add cl
      if cl.status == "bound":
        mergeFragment(result, reqId, fb.rest, fb.restOff,
                      "scope:fallback:" & cl.clauseId, counter,
                      SourceSpan(docId: docId, startIdx: 0, endIdx: 0))
      work = ""
      workOff = 0

    # ---- the requirement body (possibly a reference) --------------------
    if work.strip().len > 0:
      let rp = leadingPronoun(work)
      if rp.found:
        let cands = candidateAntecedents(history, si, referenceWindow)
        if cands.len == 1:
          let antecedent = cands[0]
          let rest = stripQualifierPrefix(rp.rest)
          let rewritten =
            if rp.cjk: antecedent & rest
            else: "The " & antecedent & " " & rest.strip()
          result.resolutions.add Resolution(pronoun: rp.pronoun,
            antecedent: antecedent, requirementId: reqId,
            sentenceIndex: si, rewritten: rewritten)
          mergeFragment(result, reqId, rewritten, workOff, bodyScope,
                        counter, span)
          # mark the nodes that came from this rewrite
          for k in 0 ..< result.nodes.len:
            if result.nodes[k].requirementId == reqId:
              result.nodes[k].provenance.assumedPolicy = PronounPolicy
              result.nodes[k].provenance.assumedReason =
                "antecedent:" & antecedent
              if "resolved" notin result.nodes[k].flags:
                result.nodes[k].flags.add "resolved"
        else:
          let detail = if cands.len == 0: "unresolved-antecedent:" & rp.pronoun
                       else: "ambiguous-antecedent:" & rp.pronoun & ":" &
                             $cands.len
          result.clarifications.add Clarification(code: acReferent,
            requirementId: reqId, span: span, detail: detail)
          result.refusals.add "ambiguous-sentence:A1:" & reqId
      else:
        mergeFragment(result, reqId, work, workOff, bodyScope, counter,
                      SourceSpan(docId: docId, startIdx: 0, endIdx: 0))

    # ---- a scoped condition is parsed as its own fragment ---------------
    if exceptionCond.len > 0:
      mergeFragment(result, reqId, exceptionCond,
                    s + sent.find(exceptionCond),
                    "scope:exception:k" & $si & "-exc", counter,
                    SourceSpan(docId: docId, startIdx: 0, endIdx: 0))

    for cl in clauses:
      result.compounds.add cl

    history.add subjectsOf(result, reqId)

  result.notes.add "context-grammar:" & ContextVersion
  for r in result.resolutions:
    result.notes.add "resolved:" & r.pronoun & "->" & r.antecedent
  if result.compounds.len > 0:
    result.notes.add "scoped-bounds-evidence-only:GAP-128"
  conflictScan(result)

# ---------------------------------------------------------------------------
# Context-aware conflict corpus scoring (G5.3 extension)
# ---------------------------------------------------------------------------

proc scoreContextConflicts*(cases: seq[LangCase], docId: string): ConflictScore =
  for c in cases:
    let r = parseContext(docId, c.text)
    var detected = false
    for cl in r.clarifications:
      if cl.code == acConflict: detected = true
    if c.expectConflict:
      if detected: inc result.truePos else: inc result.falseNeg
    else:
      if detected: inc result.falsePos else: inc result.trueNeg
  let pos = result.truePos + result.falseNeg
  let neg = result.falsePos + result.trueNeg
  result.recall = if pos > 0: float(result.truePos) / float(pos) else: 0.0
  result.falsePositiveRate =
    if neg > 0: float(result.falsePos) / float(neg) else: 0.0

# ---------------------------------------------------------------------------
# IR projection
# ---------------------------------------------------------------------------

proc addUnique(into: var seq[string], v: string) =
  if v notin into: into.add v

proc nodeScope(n: ExtractedNode): string =
  for f in n.flags:
    if f.startsWith("scope:"): return f[6 .. ^1]
  ""

proc subjectCount*(r: CtxResult): int =
  var seen = initHashSet[string]()
  for n in r.nodes:
    if n.kind == "existence" or n.subject.len == 0: continue
    seen.incl toLowerAscii(n.subject)
  seen.len

proc contextToIrSpec*(specId: string, r: CtxResult): tuple[
    spec: IrSpec, registry: Table[string, Constraint],
    bindings: seq[SubjectBinding]] =
  ## Project a contextual parse into a real IrSpec. Unconditional interval
  ## bounds become HARD constraints, scoped bounds become SOFT (recorded,
  ## shown, not asserted), and conflicts become a hard conflict so the single
  ## gate blocks.
  var registry = initTable[string, Constraint]()
  var subjects: seq[string] = @[]
  for n in r.nodes:
    if n.kind == "existence": continue
    let s = n.subject
    if s.len == 0: continue
    if s notin subjects: subjects.add s
  subjects.sort()

  var symbolOf = initTable[string, string]()
  for i, s in subjects:
    symbolOf[s] = "v" & $i
    var unit = ""
    for n in r.nodes:
      if n.subject == s and n.unit.len > 0:
        if unit.len == 0: unit = n.unit
        elif unit != n.unit: unit = ""
    result.bindings.add SubjectBinding(subject: s, symbol: symbolOf[s],
                                       unit: unit)

  var hard, soft: seq[string]
  var prov = Provenance(source: "lang:" & r.docId, version: SchemaV1)
  for n in r.nodes:
    if n.kind == "existence":
      result.spec.gaps.add "existence-not-expressible:" & n.nodeId
      continue
    if n.subject.len == 0 or not symbolOf.hasKey(n.subject):
      result.spec.gaps.add "unbound-subject:" & n.nodeId
      continue
    var op = n.op
    if op notin [">=", "<=", "="]:
      result.spec.gaps.add "unsupported-operator:" & n.nodeId & ":" & op
      continue
    let cid = "c-" & n.nodeId
    registry[cid] = Constraint(id: cid,
      expr: "(" & op & " " & symbolOf[n.subject] & " " & $n.value & ")",
      strength: (if nodeScope(n).len > 0: csSoft else: csHard),
      provenance: prov)
    if nodeScope(n).len > 0: soft.add cid else: hard.add cid

  for c in r.clarifications:
    case c.code
    of acReferent: addUnique(result.spec.gaps, "unresolved-reference:" & c.detail)
    of acQuantifier: addUnique(result.spec.gaps, "ambiguous-quantifier:" & c.detail)
    of acOrdering: addUnique(result.spec.gaps, "ambiguous-ordering:" & c.detail)
    of acMissingBound: addUnique(result.spec.gaps, "missing-bound:" & c.detail)
    of acOutOfBound: addUnique(result.spec.gaps, "out-of-grammar:" & c.detail)
    of acConflict: addUnique(result.spec.conflicts,
                             "hard-constraint-conflict:" & c.detail)
  for refusal in r.refusals:
    addUnique(result.spec.gaps, "refused:" & refusal)
  for note in r.notes:
    if note.startsWith("unit-mismatch:"):
      addUnique(result.spec.gaps, note)
  if subjectCount(r) == 0:
    addUnique(result.spec.gaps, "no-extracted-constraint")

  var reqIds: seq[string] = @[]
  for n in r.nodes:
    addUnique(reqIds, n.requirementId)
  for c in r.compounds:
    addUnique(reqIds, c.requirementId)

  var goal = newJObject()
  goal["schema"] = %"prometheus.ir.goal/2"
  goal["doc"] = %r.docId
  goal["corpus_digest"] = %string(r.corpusDigest)
  goal["context_version"] = %ContextVersion
  goal["pronoun_policy"] = %PronounPolicy
  var bnd = newJArray()
  for b in result.bindings:
    bnd.add %*{"subject": b.subject, "symbol": b.symbol, "unit": b.unit}
  goal["bindings"] = bnd
  var nodes = newJArray()
  for n in r.nodes:
    nodes.add %*{
      "node": n.nodeId, "requirement": n.requirementId, "kind": n.kind,
      "subject": n.subject, "symbol": (if symbolOf.hasKey(n.subject):
                                        symbolOf[n.subject] else: ""),
      "op": n.op, "value": n.value, "unit": n.unit, "scope": nodeScope(n),
      "flags": n.flags, "derived_by": n.provenance.derivedBy,
      "span": [n.provenance.span.startIdx, n.provenance.span.endIdx],
      "assumed_policy": n.provenance.assumedPolicy,
      "antecedent": n.provenance.assumedReason}
  goal["nodes"] = nodes
  var comps = newJArray()
  for c in r.compounds:
    comps.add %*{"clause": c.clauseId, "kind": toStr(c.kind),
                 "subject": c.subject, "condition": c.condition,
                 "fallback": c.fallbackText, "fallback_value": c.fallbackValue,
                 "has_fallback_value": c.hasFallbackValue,
                 "priority": c.priority, "has_priority": c.hasPriority,
                 "status": c.status,
                 "span": [c.span.startIdx, c.span.endIdx]}
  goal["compounds"] = comps
  var resol = newJArray()
  for x in r.resolutions:
    resol.add %*{"pronoun": x.pronoun, "antecedent": x.antecedent,
                 "requirement": x.requirementId, "sentence": x.sentenceIndex,
                 "rewritten": x.rewritten}
  goal["resolutions"] = resol

  var spec = newIrSpec(specId, canon(goal), prov)
  for b in result.bindings:
    spec.inputs.add b.symbol & ":Int"
  spec.outputs = @["result:Bool"]
  spec.hardConstraints = hard
  spec.softConstraints = soft
  for rid in reqIds:
    spec.requirementIds.add RequirementId(rid)
  spec.gaps = result.spec.gaps
  spec.conflicts = result.spec.conflicts
  result.spec = spec
  result.registry = registry
