## M5 — Language Intelligence: a DECLARED, versioned grammar boundary that
## turns a restricted requirement language into bound IrSpec nodes with
## byte-exact provenance.
##
## Design position: there is no LLM here and no guessing. A sentence either
## matches a declared rule (then every produced node carries the rule id and
## the exact source span) or it is refused / turned into a
## ClarificationRequest. "Not understood" is a first-class outcome.
##
## Covered ambiguity classes (each with a detector):
##   A1 referent unclear        -> ClarificationRequest, no node
##   A2 quantifier ambiguous    -> ClarificationRequest, no node
##   A3 ordering unspecified    -> ClarificationRequest, no node
##   A4 conflicting bounds      -> CONFLICT flag on both nodes + Clarification
##   A5 missing bound / unit    -> MISSING_BOUND, never defaulted
##
## Honest limits (GAP-110..112):
##   * English/Chinese keyword grammar only; no anaphora resolution, no
##     morphology, no nested clauses, no decimal numbers.
##   * the conflict corpus is authored alongside the rules, so G5.3's
##     recall is a number about THAT corpus, not about English at large.
##   * `sourceSpan` is a byte range into the document; UTF-8 is preserved
##     but no grapheme-level alignment is attempted.

import std/[json, strutils, tables]
import ./core
import ./codec
import ./sha256

const
  MinConflictRecall* = 0.95
  MaxConflictFalsePositiveRate* = 0.10
  SupportedFeatures* = ["bound-upper", "bound-lower", "equality",
                        "existence", "unit"]

type
  SourceSpan* = object
    docId*: string
    startIdx*, endIdx*: int      ## byte offsets, end exclusive

  GrammarBoundary* = object
    grammarId*: string
    supported*: seq[string]
    digest*: Digest
    rejectedByDefault*: bool

  AmbiguityCode* = enum
    acReferent, acQuantifier, acOrdering, acConflict, acMissingBound,
    acOutOfBound

  Clarification* = object
    code*: AmbiguityCode
    requirementId*: string
    span*: SourceSpan
    detail*: string

  LangProvenance* = object
    requirementId*: string
    span*: SourceSpan
    derivedBy*: string           ## "rule:<id>"
    assumedReason*: string       ## non-empty only with a declared policy
    assumedPolicy*: string

  ExtractedNode* = object
    nodeId*: string
    requirementId*: string
    kind*: string                ## "bound" | "equality" | "existence"
    subject*: string
    op*: string                  ## ">=", "<=", "=", "exists"
    value*: int64
    unit*: string
    flags*: seq[string]
    provenance*: LangProvenance

  LangResult* = object
    docId*: string
    nodes*: seq[ExtractedNode]
    clarifications*: seq[Clarification]
    refusals*: seq[string]
    boundaryDigest*: Digest
    corpusDigest*: Digest        ## sha256 of the input document

  LangCase* = object
    text*: string
    expectConflict*: bool

  ConflictScore* = object
    truePos*, falsePos*, trueNeg*, falseNeg*: int
    recall*, falsePositiveRate*: float

proc toStr*(c: AmbiguityCode): string =
  case c
  of acReferent: "A1"
  of acQuantifier: "A2"
  of acOrdering: "A3"
  of acConflict: "A4"
  of acMissingBound: "A5"
  of acOutOfBound: "A6"

# ---------------------------------------------------------------------------
# Boundary
# ---------------------------------------------------------------------------

proc defaultBoundary*(): GrammarBoundary =
  result = GrammarBoundary(grammarId: "prometheus/req-grammar@1",
                           supported: @SupportedFeatures,
                           rejectedByDefault: true)
  result.digest = contentDigestJson(%*{"grammar": result.grammarId,
                                       "supported": result.supported})

# ---------------------------------------------------------------------------
# Lexical helpers (deterministic, no external NLP)
# ---------------------------------------------------------------------------

const CjkBreaks = ["。", "；", "！", "？"]

proc breakLenAt(doc: string, i: int): int =
  for p in CjkBreaks:
    if i + p.len <= doc.len and doc[i ..< i + p.len] == p: return p.len
  0

proc splitSentences*(doc: string): seq[(string, int, int)] =
  ## Sentence text with byte offsets. A sentence ends at . ; ! ? or a CJK
  ## full stop, exactly as the grammar declares. CJK punctuation is matched
  ## as a multi-byte STRING (a char literal cannot hold it).
  var start = 0
  var i = 0
  while i <= doc.len:
    var isBreak = i == doc.len
    var advance = 1
    if not isBreak:
      if doc[i] in {'\n', '.', ';', '!', '?'}:
        isBreak = true
      else:
        let pl = breakLenAt(doc, i)
        if pl > 0:
          isBreak = true
          advance = pl
    if isBreak:
      var a = start
      var b = i
      while a < b and doc[a] in {' ', '\t', '\r', '\n'}: inc a
      while b > a and doc[b-1] in {' ', '\t', '\r', '\n'}: dec b
      if b > a: result.add (doc[a ..< b], a, b)
      start = i + advance
      i += advance
      continue
    inc i

proc containsWord*(s, w: string): bool =
  ## ASCII word boundary; CJK needles match by containment (no spaces there).
  var i = s.find(w)
  while i >= 0:
    let beforeOk = i == 0 or not (s[i-1] in {'a'..'z', '0'..'9', '_'})
    let after = i + w.len
    let afterOk = after >= s.len or not (s[after] in {'a'..'z', '0'..'9', '_'})
    if beforeOk and afterOk: return true
    i = s.find(w, i + 1)
  false

const Relations = [
  ("must be at most", "<=", "bound-upper"),
  ("must not exceed", "<=", "bound-upper"),
  ("no more than", "<=", "bound-upper"),
  ("at most", "<=", "bound-upper"),
  ("不得超過", "<=", "bound-upper"),
  ("不高於", "<=", "bound-upper"),
  ("最多", "<=", "bound-upper"),
  ("上限為", "<=", "bound-upper"),
  ("<=", "<=", "bound-upper"),
  ("≤", "<=", "bound-upper"),
  ("must be at least", ">=", "bound-lower"),
  ("must not be less than", ">=", "bound-lower"),
  ("no less than", ">=", "bound-lower"),
  ("at least", ">=", "bound-lower"),
  ("不得少於", ">=", "bound-lower"),
  ("不低於", ">=", "bound-lower"),
  ("至少", ">=", "bound-lower"),
  ("下限為", ">=", "bound-lower"),
  (">=", ">=", "bound-lower"),
  ("≥", ">=", "bound-lower"),
  ("must equal", "=", "equality"),
  ("must be exactly", "=", "equality"),
  ("等於", "=", "equality"),
  ("恰好為", "=", "equality"),
]

const Units = ["milliseconds", "millisecond", "ms", "毫秒", "seconds",
               "second", "secs", "sec", "秒", "mbps", "mb", "kb", "gb",
               "bytes", "byte", "%", "分鐘", "小時", "個", "次"]

proc findRelation(lower: string): tuple[idx: int, op: string, rule: string] =
  result = (-1, "", "")
  var bestLen = 0
  for (kw, op, rule) in Relations:
    let i = lower.find(kw)
    if i < 0: continue
    if result.idx < 0 or i < result.idx or (i == result.idx and kw.len > bestLen):
      result = (i, op, rule)
      bestLen = kw.len

proc firstNumber(s: string, fromIdx: int): tuple[ok: bool, value: int64,
                                                 at: int, len: int] =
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

proc unitAfter(lower: string, fromIdx: int): string =
  var i = fromIdx
  while i < lower.len and lower[i] in {' ', '\t'}: inc i
  var best = ""
  for u in Units:
    if lower.len >= i + u.len and lower[i ..< i + u.len] == u:
      let after = i + u.len
      let boundaryOk = after >= lower.len or
                       not (lower[after] in {'a'..'z', '0'..'9'})
      if boundaryOk and u.len > best.len: best = u
  best

proc subjectOf(prefix: string): string =
  var t = prefix.strip()
  var changed = true
  while changed:
    changed = false
    for art in ["the ", "a ", "an "]:
      if t.len > art.len and t[0 ..< art.len].toLowerAscii == art:
        t = t[art.len .. ^1].strip()
        changed = true
  while t.len > 0 and t[^1] in {',', ';', ':', ' '}: t.setLen(t.len - 1)
  var start = t.len
  while start > 0 and t[start-1] notin {' ', '\t'}: dec start
  var subj = t[start .. ^1].strip()
  while subj.len > 0 and subj[^1] in {',', ';', ':'}: subj.setLen(subj.len - 1)
  subj

# ---------------------------------------------------------------------------
# Extraction
# ---------------------------------------------------------------------------

proc addNode(res: var LangResult, docId, reqId, rule, kind, subj, op: string,
             value: int64, unit: string, span: SourceSpan, counter: var int,
             flags: seq[string] = @[]) =
  inc counter
  var node = ExtractedNode(
    nodeId: docId & "-n" & $counter, requirementId: reqId, kind: kind,
    subject: subj, op: op, value: value, unit: unit, flags: flags,
    provenance: LangProvenance(requirementId: reqId, span: span,
                               derivedBy: "rule:" & rule))
  res.nodes.add node

proc addConflict(res: var LangResult, i, j: int, key: string) =
  ## Records A4 on both nodes. Kept top-level: a closure over `result`
  ## would capture a seq-bearing var and Nim refuses that (memory safety).
  res.nodes[i].flags.add "conflict"
  if j >= 0: res.nodes[j].flags.add "conflict"
  res.clarifications.add Clarification(code: acConflict,
    requirementId: res.nodes[i].requirementId,
    span: res.nodes[i].provenance.span,
    detail: "conflicting-bounds:" & key)

proc parseRequirements*(docId, doc: string,
                        boundary: GrammarBoundary = defaultBoundary()): LangResult =
  result = LangResult(docId: docId, boundaryDigest: boundary.digest,
                      corpusDigest: Digest(sha256Hex(doc)))
  let sents = splitSentences(doc)
  var counter = 0

  for si, (sent, s, e) in sents:
    let reqId = docId & "#" & $si
    let span = SourceSpan(docId: docId, startIdx: s, endIdx: e)
    let lower = toLowerAscii(sent)

    var ambiguous = ""
    if containsWord(lower, "it") or containsWord(lower, "they") or
        lower.contains("該模組") or lower.contains("此模組"):
      ambiguous = "A1"
    elif containsWord(lower, "some") or containsWord(lower, "any") or
        lower.contains("某些") or lower.contains("若干") or lower.contains("部分"):
      ambiguous = "A2"
    elif containsWord(lower, "then") or containsWord(lower, "before") or
        containsWord(lower, "after") or lower.contains("然後") or
        lower.contains("之後") or lower.contains("之前") or lower.contains("接著"):
      ambiguous = "A3"
    if ambiguous.len > 0:
      result.clarifications.add Clarification(
        code: (if ambiguous == "A1": acReferent
               elif ambiguous == "A2": acQuantifier else: acOrdering),
        requirementId: reqId, span: span,
        detail: "ambiguous-sentence:" & ambiguous)
      result.refusals.add "ambiguous-sentence:" & ambiguous & ":" & reqId
      continue

    if lower.contains("must exist") or lower.contains("必須存在") or
        lower.contains("shall exist"):
      if "existence" notin boundary.supported:
        result.clarifications.add Clarification(code: acOutOfBound,
          requirementId: reqId, span: span, detail: "unsupported:existence")
        result.refusals.add "unsupported-feature:existence:" & reqId
      else:
        addNode(result, docId, reqId, "existence", "existence", "", "exists",
                0, "", span, counter)
      continue

    if lower.contains("between"):
      let n1 = firstNumber(sent, 0)
      let n2: tuple[ok: bool, value: int64, at: int, len: int] =
        if n1.ok: firstNumber(sent, n1.at + n1.len)
        else: (false, 0'i64, -1, 0)
      if n1.ok and n2.ok:
        var prefix = sent[0 ..< lower.find("between")].strip()
        for tail in ["must be", "shall be", "must remain"]:
          if prefix.len > tail.len and
              toLowerAscii(prefix).endsWith(tail):
            prefix = prefix[0 ..< prefix.len - tail.len].strip()
        let subj = subjectOf(prefix)
        let u = unitAfter(lower, n2.at + n2.len)
        addNode(result, docId, reqId, "bound-lower", "bound", subj, ">=",
                n1.value, u, span, counter)
        addNode(result, docId, reqId, "bound-upper", "bound", subj, "<=",
                n2.value, u, span, counter)
        continue

    let rel = findRelation(lower)
    if rel.idx >= 0:
      let num = firstNumber(sent, rel.idx)
      if not num.ok:
        result.clarifications.add Clarification(code: acMissingBound,
          requirementId: reqId, span: span, detail: "missing-bound")
        result.refusals.add "missing-bound:" & reqId
        continue
      let subj = subjectOf(sent[0 ..< rel.idx])
      if subj.len == 0:
        result.clarifications.add Clarification(code: acReferent,
          requirementId: reqId, span: span, detail: "missing-subject")
        result.refusals.add "missing-subject:" & reqId
        continue
      if rel.rule notin boundary.supported:
        result.clarifications.add Clarification(code: acOutOfBound,
          requirementId: reqId, span: span,
          detail: "unsupported:" & rel.rule)
        result.refusals.add "unsupported-feature:" & rel.rule & ":" & reqId
        continue
      let unit = unitAfter(lower, num.at + num.len)
      var flags: seq[string]
      if unit.len == 0:
        flags.add "missing-unit"
        result.clarifications.add Clarification(code: acMissingBound,
          requirementId: reqId, span: span,
          detail: "missing-unit:" & docId & "#" & $si)
      addNode(result, docId, reqId, rel.rule,
              (if rel.op == "=": "equality" else: "bound"),
              subj, rel.op, num.value, unit, span, counter, flags)
      continue

    var vague = false
    for w in ["fast", "quick", "slow", "large", "small", "stable",
              "secure", "sufficient"]:
      if containsWord(lower, w): vague = true
    for w in ["快速", "緩慢", "穩定", "安全", "足夠", "過大", "過小"]:
      if lower.contains(w): vague = true
    if vague:
      result.clarifications.add Clarification(code: acMissingBound,
        requirementId: reqId, span: span, detail: "missing-bound")
      result.refusals.add "missing-bound:" & reqId
      continue

    result.clarifications.add Clarification(code: acOutOfBound,
      requirementId: reqId, span: span, detail: "unsupported-sentence")
    result.refusals.add "unsupported-sentence:" & reqId

  # --- A4: conflicting bounds on the same subject ------------------------
  var lo = initTable[string, (int64, int)]()
  var hi = initTable[string, (int64, int)]()
  for i in 0 ..< result.nodes.len:
    let n = result.nodes[i]
    let key = toLowerAscii(n.subject)
    case n.op
    of ">=":
      if hi.hasKey(key) and hi[key][0] < n.value:
        addConflict(result, i, hi[key][1], key)
      lo[key] = (n.value, i)
    of "<=":
      if lo.hasKey(key) and lo[key][0] > n.value:
        addConflict(result, i, lo[key][1], key)
      hi[key] = (n.value, i)
    of "=":
      if lo.hasKey(key) and lo[key][0] > n.value:
        addConflict(result, i, lo[key][1], key)
      if hi.hasKey(key) and hi[key][0] < n.value:
        addConflict(result, i, hi[key][1], key)
      lo[key] = (n.value, i)
      hi[key] = (n.value, i)
    else: discard

# ---------------------------------------------------------------------------
# Provenance audit — the machine check behind G5.1 / G5.5
# ---------------------------------------------------------------------------

proc provenanceAudit*(r: LangResult, doc: string): seq[string] =
  for n in r.nodes:
    let sp = n.provenance.span
    if sp.startIdx < 0 or sp.endIdx > doc.len or sp.startIdx >= sp.endIdx:
      result.add "span-out-of-range:" & n.nodeId
      continue
    let slice = doc[sp.startIdx ..< sp.endIdx]
    if slice.strip().len == 0: result.add "empty-span:" & n.nodeId
    if sp.docId != r.docId: result.add "span-doc-mismatch:" & n.nodeId
    if n.provenance.derivedBy.len == 0: result.add "no-rule:" & n.nodeId
    if n.provenance.requirementId.len == 0: result.add "no-requirement:" & n.nodeId
    if n.provenance.requirementId != n.requirementId:
      result.add "requirement-mismatch:" & n.nodeId
    if n.kind != "existence":
      if not slice.contains($n.value):
        result.add "number-not-in-source:" & n.nodeId
    if n.unit.len > 0 and not slice.toLowerAscii.contains(n.unit.toLowerAscii):
      result.add "unit-not-in-source:" & n.nodeId

proc checkZeroFabrication*(r: LangResult, doc: string) =
  let problems = provenanceAudit(r, doc)
  if problems.len > 0:
    raise newSchemaViolation("provenance",
      "nodes without a faithful source span: " & problems.join(", "))

# ---------------------------------------------------------------------------
# Seeded corpus scoring (G5.3). The corpus digest travels with the number.
# ---------------------------------------------------------------------------

proc corpusDigest*(cases: seq[LangCase]): Digest =
  var arr = newJArray()
  for c in cases:
    arr.add %*{"text": c.text, "conflict": c.expectConflict}
  contentDigestJson(arr)

proc scoreConflictDetection*(cases: seq[LangCase],
                             docId: string): ConflictScore =
  for c in cases:
    let r = parseRequirements(docId, c.text)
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
