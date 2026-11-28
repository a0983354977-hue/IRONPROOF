## P5-C (part 1) tests — contextual requirement parsing.
##
## What is proven here, all by real runs:
##   * a pronoun is resolved ONLY when exactly one antecedent subject exists;
##     zero or two candidates is A1 and produces no node;
##   * the four declared clause shapes (conditional, exception, fallback,
##     priority) are recognised and recorded with spans and status;
##   * a missing fallback value / priority number becomes a gap, never a
##     defaulted value;
##   * the projection to IrSpec produces hard constraints for unconditional
##     bounds, soft constraints for scoped ones, and a HARD CONFLICT for a
##     contradictory pair;
##   * the external corpus (a real file on disk, every case naming its source
##     document family) meets the declared recall / false-positive thresholds.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_p5_lang_context.nim

import std/[json, os, strutils, tables, unittest]
import ../src/prometheus/prometheus

let corpusPath = getCurrentDir() / "fixtures" / "m5_corpus" /
                 "external_corpus.json"

proc nodesOn(r: CtxResult, subject: string): seq[ExtractedNode] =
  for n in r.nodes:
    if toLowerAscii(n.subject) == toLowerAscii(subject): result.add n

proc hasCode(r: CtxResult, code: AmbiguityCode): bool =
  for c in r.clarifications:
    if c.code == code: return true

suite "p5c cross-sentence reference":

  test "a single antecedent is resolved with a declared policy": 
    echo "P5C-REF-OK"
    let doc = "The latency must be at most 200 ms. Its lower bound must be at least 50 ms."
    let r = parseContext("d-ref", doc)
    check r.resolutions.len == 1
    check r.resolutions[0].pronoun == "its"
    check r.resolutions[0].antecedent == "latency"
    check r.nodes.len == 2
    for n in r.nodes:
      check n.subject == "latency"
    # only the rewritten sentence carries the declared policy
    check r.nodes[1].provenance.assumedPolicy == PronounPolicy
    check r.nodes[1].provenance.assumedReason == "antecedent:latency"
    check "resolved" in r.nodes[1].flags
    check "resolved" notin r.nodes[0].flags
    check nodesOn(r, "latency").len == 2
    check not hasCode(r, acConflict)
    check provenanceAudit(
      LangResult(docId: r.docId, nodes: r.nodes), doc).len == 0

  test "two candidate antecedents is A1 and produces no node": 
    echo "P5C-REF-AMBIG"
    let doc = "The latency must be at most 200 ms. The timeout must be at most 50 ms. It must be at least 10 ms."
    let r = parseContext("d-ambig", doc)
    check r.nodes.len == 2
    check r.resolutions.len == 0
    check hasCode(r, acReferent)
    for c in r.clarifications:
      if c.code == acReferent:
        check c.detail.startsWith("ambiguous-antecedent:it")

  test "no antecedent at all is A1, never an invented subject": 
    echo "P5C-REF-NONE"
    let r = parseContext("d-none", "It must be at most 5 ms.")
    check r.nodes.len == 0
    check hasCode(r, acReferent)
    for c in r.clarifications:
      if c.code == acReferent:
        check c.detail.startsWith("unresolved-antecedent:it")

suite "p5c compound conditions":

  test "conditional, fallback and priority are recorded with scopes": 
    echo "P5C-COMPOUND"
    let doc = "Priority 2: the latency must be at most 200 ms. " &
              "If the mode must equal 1, the latency must be at most 5 ms. " &
              "Otherwise the latency must equal 0."
    let r = parseContext("d-comp", doc)
    var kinds = initTable[ClauseKind, int]()
    for c in r.compounds:
      kinds[c.kind] = kinds.getOrDefault(c.kind) + 1
    check kinds.getOrDefault(ckPriority) == 1
    check kinds.getOrDefault(ckConditional) == 1
    check kinds.getOrDefault(ckFallback) == 1
    for c in r.compounds:
      check c.status == "bound"
      check c.span.endIdx > c.span.startIdx
    check r.nodes.len == 3
    var scoped = 0
    for n in r.nodes:
      for f in n.flags:
        if f.startsWith("scope:"): inc scoped
    check scoped == 2                  # conditional + fallback

  test "an exception is evidence-only and never conflicts with the default": 
    echo "P5C-EXCEPTION"
    let doc = "The latency must be at most 200 ms unless the latency must be at least 500 ms."
    let r = parseContext("d-exc", doc)
    check r.nodes.len == 2
    check not hasCode(r, acConflict)
    var sawException = false
    for c in r.compounds:
      if c.kind == ckException:
        sawException = true
        check c.condition.contains("must be at least 500 ms")
    check sawException
    var proj = contextToIrSpec("IR-EXC", r)
    check proj.spec.hardConstraints.len == 1     # the default bound
    check proj.spec.softConstraints.len == 1     # the exception, recorded
    analyzeIrSpec(proj.spec, proj.registry, @[])
    check proj.spec.isClean()

  test "a fallback without a value is a gap, not a default": 
    echo "P5C-FALLBACK-MISSING"
    let doc = "The latency must be at most 200 ms. Otherwise the latency must be stable."
    let r = parseContext("d-fb", doc)
    check hasCode(r, acMissingBound)
    var needs = 0
    for c in r.compounds:
      if c.kind == ckFallback:
        check c.status == "needs-clarification"
        inc needs
    check needs == 1
    var proj = contextToIrSpec("IR-FB", r)
    var found = false
    for g in proj.spec.gaps:
      if g.contains("fallback-without-value"): found = true
    check found

suite "p5c projection to IrSpec":

  test "unconditional bounds become hard constraints with exact provenance": 
    echo "P5C-IR"
    let doc = "The latency must be at most 200 ms. The timeout must be at least 10 ms."
    let r = parseContext("d-ir", doc)
    var proj = contextToIrSpec("IR-OK", r)
    check proj.spec.hardConstraints.len == 2
    check proj.spec.softConstraints.len == 0
    check proj.bindings.len == 2
    check proj.spec.inputs.len == 2
    for b in proj.bindings:
      check b.symbol.startsWith("v")
      check proj.spec.inputs.contains(b.symbol & ":Int")
    for cid in proj.spec.hardConstraints:
      check proj.registry.hasKey(cid)
      check proj.registry[cid].expr.startsWith("(")
      check proj.registry[cid].strength == csHard
    analyzeIrSpec(proj.spec, proj.registry, @[])
    check proj.spec.isClean()
    check not proj.spec.hasHardConflicts()
    # the goal carries the corpus digest and every node's span
    let goal = parseJson(proj.spec.goalJson)
    check goal["corpus_digest"].getStr.len == 64
    check goal["nodes"].len == 2
    check goal["context_version"].getStr == ContextVersion

  test "contradictory unconditional bounds become a HARD conflict": 
    echo "P5C-IR-CONFLICT"
    let doc = "The latency must be at least 300 ms. The latency must be at most 200 ms."
    let r = parseContext("d-bad", doc)
    check hasCode(r, acConflict)
    var proj = contextToIrSpec("IR-BAD", r)
    check proj.spec.conflicts.len >= 1
    check proj.spec.hasHardConflicts()
    check proj.spec.gaps.len == 0
    # and the gate refuses it before anything runs
    var lpath = getCurrentDir() / "out" / "p5lang" / "conflict.ledger.jsonl"
    if fileExists(lpath): removeFile(lpath)
    if fileExists(lpath & ".anchor"): removeFile(lpath & ".anchor")
    var l = openLedger(lpath)
    let g = admit(proj.spec, proj.registry, @[], l, @[])
    check g.decision == gdBlocked
    var sawHard = false
    for b in g.blockReasons():
      if b.startsWith("hard-conflict"): sawHard = true
    check sawHard

suite "p5c external corpus (real file, per-case source)":
  test "the corpus is on disk, labelled, and meets the thresholds": 
    echo "P5C-CORPUS"
    check fileExists(corpusPath)
    let raw = readFile(corpusPath)
    check sha256Hex(raw).len == 64
    let doc = parseJson(raw)
    check doc["corpus"].getStr == "m5-external-corpus@1"
    check doc["cases"].kind == JArray
    var cases: seq[LangCase]
    var sources = initTable[string, int]()
    for c in doc["cases"].elems:
      let src = c["source"].getStr
      check src.strip().len > 0          # every case names its provenance
      sources[src] = sources.getOrDefault(src) + 1
      cases.add LangCase(text: c["text"].getStr,
                         expectConflict: c["expectConflict"].getBool)
    check cases.len == 14
    # no case is silently dropped: every one yields nodes or a clarification
    for c in cases:
      let r = parseContext("corpus", c.text)
      check r.nodes.len + r.clarifications.len > 0
    let s = scoreContextConflicts(cases, "corpus")
    check s.truePos == 7
    check s.falsePos == 0
    check s.falseNeg == 0
    check s.trueNeg == 7
    check s.recall >= MinConflictRecall
    check s.falsePositiveRate <= MaxConflictFalsePositiveRate
    let a = corpusDigest(cases)
    let b = corpusDigest(cases)
    check a == b
    check string(a).len == 64
