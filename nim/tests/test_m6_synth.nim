## M6 tests — bindings, honest aborts, loose-spec detection, authority.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m6_synth.nim

import std/[strutils, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

proc unitOf(id: string, nodes, cons: seq[string],
            requires: seq[Expr]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: nodes, constraints: cons,
            params: @[("x", "int")], requires: requires)

proc req(t: SynthTarget, units: seq[SynthUnit],
         conflicts: seq[string] = @[], budget: int = 100): SynthRequest =
  SynthRequest(specId: "IR-M6", target: t, units: units,
               conflicts: conflicts, nodeBudget: budget)

proc sampleUnits(): seq[SynthUnit] =
  @[unitOf("alpha", @["ir-1"], @["c-upper"],
           @[binE("<=", varE("x"), intE(200))]),
    unitOf("beta", @["ir-2"], @["c-lower"],
           @[binE(">=", varE("x"), intE(5))])]

suite "m6 synthesis (candidate or explicit abort)":

  test "a bound spec produces a fully bound candidate":
    let a = synth(req(stNim, sampleUnits()))
    check a.outcome == soCandidate
    check a.targetLanguage == "nim"
    check a.files.len == 2
    check a.bindings.len == 2
    check a.searchStats.nodesExplored == 2
    check not a.searchStats.hitLimit
    check a.artifactId.startsWith("art-")
    check a.files[0].path == "guard_alpha.nim"
    check a.files[0].content.contains("ir: ir-1 | constraints: c-upper")
    check a.files[0].content.contains("(x <= 200)")
    validateArtifact(a)

  test "the same request is deterministic":
    let a = synth(req(stNim, sampleUnits()))
    let b = synth(req(stNim, sampleUnits()))
    check artifactDigest(a) == artifactDigest(b)
    check a.artifactId == b.artifactId

  test "both backends carry identical bindings (G6.5)":
    let a = synth(req(stNim, sampleUnits()))
    let b = synth(req(stPython, sampleUnits()))
    check a.bindings.len == b.bindings.len
    for i in 0 ..< a.bindings.len:
      check a.bindings[i].unit == b.bindings[i].unit
      check a.bindings[i].irSpecNodeIds == b.bindings[i].irSpecNodeIds
      check a.bindings[i].constraints == b.bindings[i].constraints
    check b.files[0].path.endsWith(".py")
    check b.files[0].content.contains("return True")
    check a.files[0].content != b.files[0].content
    validateArtifact(a)
    validateArtifact(b)

  test "a conflicting spec aborts with zero files":
    let a = synth(req(stNim, sampleUnits(), conflicts = @["c-upper-vs-c-lower"]))
    check a.outcome == soAbortedConflict
    check a.files.len == 0
    check a.abortReason.contains("c-upper-vs-c-lower")
    validateArtifact(a)

  test "a spec with no verifiable property is SPEC_TOO_LOOSE":
    let loose = @[unitOf("gamma", @["ir-3"], @[], @[])]
    let a = synth(req(stNim, loose))
    check a.outcome == soSpecTooLoose
    check a.files.len == 0
    validateArtifact(a)

  test "a budget overrun aborts instead of emitting a partial set":
    let a = synth(req(stNim, sampleUnits(), budget = 1))
    check a.outcome == soAbortedBudget
    check a.searchStats.hitLimit
    check a.files.len == 0
    validateArtifact(a)

  test "an empty request aborts as an exhausted search space":
    let a = synth(req(stNim, @[]))
    check a.outcome == soAbortedSearchSpace
    check a.abortReason == "no-units"

  test "a unit without IR bindings is refused, never shipped unbound":
    let bad = @[unitOf("delta", @[], @["c1"],
                      @[binE("<=", varE("x"), intE(1))])]
    let a = synth(req(stNim, bad))
    check a.outcome == soAbortedSearchSpace
    check a.abortReason.contains("unbound-unit:delta")
    check a.files.len == 0

  test "an invalid or duplicate unit id is refused at the contract":
    let bad = @[unitOf("not an ident", @["ir-1"], @["c1"],
                       @[binE("<=", varE("x"), intE(1))])]
    expectRaises(SchemaViolation) do:
      discard synth(req(stNim, bad))
    let dup = @[unitOf("same", @["ir-1"], @["c1"], @[]),
                unitOf("same", @["ir-2"], @["c2"], @[])]
    expectRaises(SchemaViolation) do:
      discard synth(req(stNim, dup))

  test "an aborted artifact carrying files is rejected by validation":
    var a = synth(req(stNim, sampleUnits(), conflicts = @["c1"]))
    a.files.add SynthFile(path: "guard_x.nim", digest: Digest("d"),
                          content: "half product")
    expectRaises(SchemaViolation) do:
      validateArtifact(a)

  test "a tampered file digest is rejected":
    var a = synth(req(stNim, sampleUnits()))
    a.files[0].content = a.files[0].content & "\n# edited after the fact\n"
    expectRaises(SchemaViolation) do:
      validateArtifact(a)

  test "orphan detection names unbound files and units":
    var a = synth(req(stNim, sampleUnits()))
    a.files.add SynthFile(path: "stray.nim", digest: Digest("x"), content: "x")
    let orphans = a.orphanReport()
    check orphans.len >= 1
    check orphans[0].startsWith("orphan-file:stray.nim")

suite "m6 authority separation (G6.3, runtime capability check)":

  test "only a verifier capability may write verification results":
    var store = newAuthorityStore()
    let verifier = store.issue(arVerifier)
    let synthCap = store.issue(arSynthesizer)
    check store.canWriteVerification(verifier)
    check not store.canWriteVerification(synthCap)
    requireVerifier(store, verifier)     # must not raise

  test "a forged capability is rejected":
    var store = newAuthorityStore()
    discard store.issue(arVerifier)
    let forged = Capability(role: arVerifier, nonce: "")
    check not store.canWriteVerification(forged)
    expectRaises(PrometheusError) do:
      requireVerifier(store, forged)
    let unknown = Capability(role: arVerifier, nonce: "deadbeef")
    check not store.canWriteVerification(unknown)

  test "the synthesizer cannot become the verifier by relabelling":
    var store = newAuthorityStore()
    let synthCap = store.issue(arSynthesizer)
    var relabelled = synthCap
    relabelled.role = arVerifier
    check not store.canWriteVerification(relabelled)

  test "evidence appends require a ledger capability":
    var store = newAuthorityStore()
    let ledgerCap = store.issue(arLedger)
    check store.canAppendEvidence(ledgerCap)
    check not store.canAppendEvidence(store.issue(arRepair))
