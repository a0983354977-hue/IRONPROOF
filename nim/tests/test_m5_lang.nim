## M5 tests — grammar boundary, rule extraction, ambiguity detectors,
## provenance audit and seeded-corpus conflict scoring.
##
## The recall number in G5.3 is computed here from real detector runs over a
## labelled corpus. The corpus is authored with the rules (GAP-110), so the
## number describes THAT corpus and nothing broader.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m5_lang.nim

import std/[strutils, unittest]
import ../src/prometheus/prometheus

proc parse1(doc: string): LangResult = parseRequirements("doc-1", doc)

proc codes(r: LangResult): seq[string] =
  for c in r.clarifications: result.add toStr(c.code)

suite "m5 grammar boundary":

  test "the boundary is versioned with a digest":
    let b = defaultBoundary()
    check b.grammarId == "prometheus/req-grammar@1"
    check b.rejectedByDefault
    check string(b.digest).len == 64
    check "bound-upper" in b.supported
    check "existence" in b.supported

  test "a document digest binds the input":
    let a = parse1("The latency must be at most 5 ms.")
    let b = parse1("The latency must be at most 6 ms.")
    check a.corpusDigest != b.corpusDigest
    check a.boundaryDigest == defaultBoundary().digest

suite "m5 extraction (node or refusal, never a guess)":

  test "an upper bound yields one bound node with exact provenance":
    let doc = "The latency must be at most 200 ms."
    let r = parse1(doc)
    check r.nodes.len == 1
    check r.nodes[0].op == "<="
    check r.nodes[0].value == 200
    check r.nodes[0].subject == "latency"
    check r.nodes[0].unit == "ms"
    check r.nodes[0].provenance.derivedBy == "rule:bound-upper"
    let sp = r.nodes[0].provenance.span
    check doc[sp.startIdx ..< sp.endIdx] == "The latency must be at most 200 ms"
    check provenanceAudit(r, doc).len == 0

  test "a Chinese lower bound is extracted with its unit":
    let r = parse1("延遲至少 100 毫秒")
    check r.nodes.len == 1
    check r.nodes[0].op == ">="
    check r.nodes[0].value == 100
    check r.nodes[0].unit == "毫秒"
    check r.nodes[0].subject == "延遲"

  test "an equality is its own node kind":
    let r = parse1("The retry count must equal 3")
    check r.nodes.len == 1
    check r.nodes[0].kind == "equality"
    check r.nodes[0].op == "="
    check r.nodes[0].value == 3

  test "existence needs no number and carries a rule id":
    let r = parse1("A lock file must exist")
    check r.nodes.len == 1
    check r.nodes[0].kind == "existence"
    check r.nodes[0].provenance.derivedBy == "rule:existence"

  test "a between-range produces both bounds on one subject":
    let r = parse1("The batch size must be between 10 and 20")
    check r.nodes.len == 2
    check r.codes().len == 0
    var haveLower, haveUpper = false
    for n in r.nodes:
      if n.op == ">=" and n.value == 10: haveLower = true
      if n.op == "<=" and n.value == 20: haveUpper = true
    check haveLower
    check haveUpper

  test "a missing unit is A5, not an assumed unit":
    let r = parse1("The latency must be at most 200.")
    check r.nodes.len == 1
    check r.nodes[0].unit == ""
    check "missing-unit" in r.nodes[0].flags
    check "A5" in r.codes()

  test "an unsupported sentence is refused, not half-parsed":
    let r = parse1("The module talks to the database.")
    check r.nodes.len == 0
    check r.refusals.len == 1
    check r.refusals[0].startsWith("unsupported-sentence")
    check "A6" in r.codes()

suite "m5 ambiguity detectors":

  test "A1 pronoun reference stops extraction":
    let r = parse1("It must be at most 5 ms.")
    check r.nodes.len == 0
    check "A1" in r.codes()

  test "A2 quantifier ambiguity stops extraction":
    let r = parse1("Some requests must be at most 5 ms.")
    check r.nodes.len == 0
    check "A2" in r.codes()

  test "A3 ordering ambiguity stops extraction":
    let r = parse1("Build then deploy must be at most 5 s.")
    check r.nodes.len == 0
    check "A3" in r.codes()

  test "A4 conflicting bounds on one subject are flagged, not averaged":
    let r = parse1("The latency must be at least 10 ms. The latency must be at most 5 ms.")
    check r.nodes.len == 2
    check "A4" in r.codes()
    for n in r.nodes:
      check "conflict" in n.flags

  test "A4 does not fire on a satisfiable range":
    let r = parse1("The latency must be at least 5 ms. The latency must be at most 10 ms.")
    check r.nodes.len == 2
    check "A4" notin r.codes()

  test "A5 fires on a qualitative requirement":
    let r = parse1("The system must be fast.")
    check r.nodes.len == 0
    check "A5" in r.codes()

  test "a bound outside the declared boundary is refused (G5.2)":
    var narrow = defaultBoundary()
    narrow.supported = @["bound-upper"]
    let r = parseRequirements("doc-n", "The latency must be at least 5 ms.", narrow)
    check r.nodes.len == 0
    check "A6" in r.codes()
    check r.refusals[0].startsWith("unsupported-feature:bound-lower")

suite "m5 zero fabrication (G5.1/G5.5)":

  test "100 generated requirements produce 100 traceable nodes and 0 violations":
    var doc = ""
    for i in 0 ..< 100:
      let n = (i * 7) mod 500
      doc.add "The metric" & $i & " must be at most " & $n & " ms. "
    let r = parse1(doc)
    check r.nodes.len == 100
    check provenanceAudit(r, doc).len == 0
    for n in r.nodes:
      check n.provenance.requirementId.len > 0
      check n.provenance.derivedBy.startsWith("rule:")
    checkZeroFabrication(r, doc)      # must not raise

  test "a node whose number is absent from its span fails the audit":
    var r = parse1("The latency must be at most 200 ms.")
    r.nodes[0].value = 999            # forge a value after extraction
    let problems = provenanceAudit(r, "The latency must be at most 200 ms.")
    check problems.len == 1
    check problems[0].startsWith("number-not-in-source")

  test "a span outside the document fails the audit":
    var r = parse1("The latency must be at most 200 ms.")
    r.nodes[0].provenance.span.endIdx = 10_000
    check provenanceAudit(r, "The latency must be at most 200 ms.").len > 0

suite "m5 conflict corpus (G5.3, measured on this corpus only)":

  test "recall and false-positive rate meet the pre-declared thresholds":
    let cases = @[
      LangCase(text: "The latency must be at least 10 ms. The latency must be at most 5 ms.", expectConflict: true),
      LangCase(text: "The count must equal 5. The count must be at most 4.", expectConflict: true),
      LangCase(text: "The timeout must be at least 30 s. The timeout must be at most 20 s.", expectConflict: true),
      LangCase(text: "The retries must be at least 3. The retries must be at most 1.", expectConflict: true),
      LangCase(text: "The latency must be at least 5 ms. The latency must be at most 10 ms.", expectConflict: false),
      LangCase(text: "The count must equal 5. The count must be at most 5.", expectConflict: false),
      LangCase(text: "The timeout must be at least 20 s. The timeout must be at most 30 s.", expectConflict: false),
      LangCase(text: "The latency must be at most 5 ms.", expectConflict: false),
      LangCase(text: "The retries must be at least 3.", expectConflict: false),
      LangCase(text: "The buffer must equal 64.", expectConflict: false),
      LangCase(text: "The latency must be at least 1 ms. The count must be at most 5.", expectConflict: false),
      LangCase(text: "The batch must be between 10 and 20.", expectConflict: false)]
    let s = scoreConflictDetection(cases, "corpus-1")
    check s.truePos == 4
    check s.falseNeg == 0
    check s.falsePos == 0
    check s.trueNeg == 8
    check s.recall >= MinConflictRecall
    check s.falsePositiveRate <= MaxConflictFalsePositiveRate

  test "the corpus digest is stable and content-bound":
    let a = @[LangCase(text: "x at most 1", expectConflict: false)]
    let b = @[LangCase(text: "x at most 1", expectConflict: false)]
    let c = @[LangCase(text: "x at most 2", expectConflict: false)]
    check corpusDigest(a) == corpusDigest(b)
    check corpusDigest(a) != corpusDigest(c)
