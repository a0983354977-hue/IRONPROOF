## M12 tests — the admission hard gate (Phase 3 · Step 3).
##
## Counter-example driven: every guarantee R/G below is proven by the failure
## case it must refuse, using a REAL hash-chained ledger on disk (not a mock).
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m12_gate.nim
##
##   G1  unknown (incl. timeout) is NEVER sat
##   G2  a sat claim with no traceable evidenceSeq is refused
##   G3  gaps / hard conflict / unsat block before synthesis or execution
##   G4  a GateTicket is bound to one exact spec digest

import std/[json, os, strutils, tables, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

proc prov(): Provenance = Provenance(source: "test:m12", version: SchemaV1)

proc mkC(id, expr: string, strength = csHard): Constraint =
  Constraint(id: id, expr: expr, strength: strength, provenance: prov())

proc registry(): Table[string, Constraint] =
  result = initTable[string, Constraint]()
  result["c1"] = mkC("c1", "(>= x 0)")
  result["c2"] = mkC("c2", "(<= x 10)")

proc cleanSpec(id = "IR-G1"): IrSpec =
  result = newIrSpec(id, """{"op":"gate"}""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["r:Int"]
  result.hardConstraints = @["c1"]
  result.requirementIds = @[RequirementId("REQ-1")]

proc satClaim(subject: string, dig: Digest, engine = "z3"): ReasoningClaim =
  ReasoningClaim(engine: engine, subject: subject, inputDigest: dig,
                 verdict: evSat)

proc hasBlock(g: AdmissionGate, k: GateBlockKind): bool =
  for b in g.blocks:
    if b.kind == k: return true
  false

let root = getCurrentDir() / "out" / "m12"

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  openLedger(p)

proc addSat(l: var Ledger, subject: string, dig: Digest, engine = "z3"): int =
  let e = l.append(
    runId = RunId("run-z3"), subject = subject, kind = "engine." & engine,
    status = esCompleted, tool = engine, toolVersion = "test",
    envFingerprint = Digest(""), inputDigest = dig,
    outputDigest = Digest(sha256Hex("""{"verdict":"sat"}""")), verdict = "sat")
  e.seq

const DigHex = "1111111111111111111111111111111111111111111111111111111111111111"

# ---------------------------------------------------------------------------

suite "m12 clean spec + traceable sat admits (G2 positive)":

  test "a backed sat claim opens the gate with its evidenceSeq recorded":
    echo "GATE-CLEAN"
    var l = freshLedger("clean")
    let dig = Digest(DigHex)
    let seqNo = l.addSat("task:T-1", dig)
    let g = admit(cleanSpec(), registry(), @[], l, @[satClaim("task:T-1", dig)])
    check g.decision == gdAllowed
    check g.evidence.len == 1
    check g.evidence[0].evidenceSeq == seqNo
    check g.gateEvent() == ekVerifyPass

suite "m12 gaps block (G3)":

  test "an unresolved gap blocks admission":
    echo "GATE-GAPS"
    var l = freshLedger("gaps")
    let dig = Digest(DigHex)
    discard l.addSat("task:T-1", dig)
    var spec = cleanSpec()
    spec.hardConstraints = @["c-missing"]          # not in the registry
    let g = admit(spec, registry(), @[], l, @[satClaim("task:T-1", dig)])
    check g.decision == gdBlocked
    check g.hasBlock(gbSpecGaps)
    check g.gateEvent() == ekBlock

suite "m12 hard conflict blocks (G3)":

  test "a constraint declared both hard and soft is a hard conflict":
    echo "GATE-CONFLICT"
    var l = freshLedger("conflict")
    let dig = Digest(DigHex)
    discard l.addSat("task:T-1", dig)
    var spec = cleanSpec()
    spec.softConstraints = @["c1"]                 # c1 is csHard
    let g = admit(spec, registry(), @[], l, @[satClaim("task:T-1", dig)])
    check g.decision == gdBlocked
    check g.hasBlock(gbHardConflict)

suite "m12 unsat blocks (G3)":

  test "an unsat slice is never synthesised around":
    echo "GATE-UNSAT"
    var l = freshLedger("unsat")
    var claim = satClaim("task:T-1", Digest(DigHex))
    claim.verdict = evUnsat
    let g = admit(cleanSpec(), registry(), @[], l, @[claim])
    check g.decision == gdBlocked
    check g.hasBlock(gbUnsat)

suite "m12 unknown never passes (G1)":

  test "unknown is blocked, never treated as sat":
    echo "GATE-UNKNOWN"
    var l = freshLedger("unknown")
    var claim = satClaim("task:T-1", Digest(DigHex))
    claim.verdict = evUnknown
    let g = admit(cleanSpec(), registry(), @[], l, @[claim])
    check g.decision == gdBlocked
    check g.hasBlock(gbUndetermined)
    check g.gateEvent() == ekBlock
    check g.gateEvent() != ekVerifyPass

  test "a real timeout ledger entry is never traceable as sat":
    echo "GATE-TIMEOUT"
    var l = freshLedger("timeout")
    let dig = Digest(DigHex)
    # the honest timeout record: executed (ran), but undecided
    discard l.append(
      runId = RunId("run-z3"), subject = "task:T-1", kind = "engine.z3",
      status = esUnverified, tool = "z3", toolVersion = "test",
      envFingerprint = Digest(""), inputDigest = dig,
      outputDigest = Digest(sha256Hex("timeout")), verdict = "unknown")
    check traceableEvidence(l, "task:T-1", dig, evSat) == -1
    check traceableEvidence(l, "task:T-1", dig, evUnknown) >= 0

suite "m12 unbacked claim is refused (G2)":

  test "sat with an empty ledger is refused":
    echo "GATE-UNBACKED"
    var l = freshLedger("unbacked")
    let g = admit(cleanSpec(), registry(), @[], l,
                  @[satClaim("task:T-1", Digest(DigHex))])
    check g.decision == gdBlocked
    check g.hasBlock(gbUnbacked)

  test "a sat entry for a DIFFERENT engine input is not traceable":
    echo "GATE-DIGEST"
    var l = freshLedger("digest-mismatch")
    discard l.addSat("task:T-1", Digest(DigHex))
    let other = Digest("2222222222222222222222222222222222222222222222222222222222222222")
    let g = admit(cleanSpec(), registry(), @[], l, @[satClaim("task:T-1", other)])
    check g.decision == gdBlocked
    check g.hasBlock(gbUnbacked)

suite "m12 incomplete engines (G3)":

  test "fewer engine claims than required is incomplete":
    echo "GATE-INCOMPLETE"
    var l = freshLedger("incomplete")
    let dig = Digest(DigHex)
    discard l.addSat("task:T-1", dig)
    let g = admit(cleanSpec(), registry(), @[], l, @[], requiredEngines = 1)
    check g.decision == gdBlocked
    check g.hasBlock(gbIncomplete)
    # one claim but two required engines
    let g2 = admit(cleanSpec(), registry(), @[], l,
                   @[satClaim("task:T-1", dig)], requiredEngines = 2)
    check g2.decision == gdBlocked
    check g2.hasBlock(gbIncomplete)

suite "m12 ticket is bound to the spec (G4)":

  test "a ticket may not be replayed against another spec revision":
    echo "GATE-TICKET"
    var l = freshLedger("ticket")
    let dig = Digest(DigHex)
    discard l.addSat("task:T-1", dig)
    let spec = cleanSpec()
    let g = admit(spec, registry(), @[], l, @[satClaim("task:T-1", dig)])
    let t = issueTicket(spec, g)
    check t.evidenceSeqs == @[0]
    requireAdmission(t, spec)                      # same spec: accepted
    expectRaises(AdmissionDenied) do:
      requireAdmission(t, cleanSpec("IR-OTHER"))   # different revision
    expectRaises(AdmissionDenied) do:
      requireAdmission(GateTicket(), spec)         # never issued
    var blocked = g
    blocked.decision = gdBlocked
    expectRaises(AdmissionDenied) do:
      discard issueTicket(spec, blocked)

suite "m12 FSM bridge enforces the traceable evidenceSeq (G2)":

  test "VERIFY_PASS needs an attestation the ledger can prove":
    echo "GATE-FSM"
    var l = freshLedger("fsm")
    let dig = Digest(DigHex)
    let seqNo = l.addSat("task:T-1", dig)
    let claims = @[satClaim("task:T-1", dig)]
    var m = newMachine(TaskId("T-1"), Budget(), evidenceGateFor(l, claims))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    expectRaises(UnverifiedError) do:
      discard m.apply(ekVerifyPass, attestation = "9999")   # fabricated
    discard m.apply(ekVerifyPass, attestation = $seqNo)     # traceable
    check m.state == tsVerified

  test "a claim the ledger cannot trace is refused at the gate":
    var l = freshLedger("fsm-untraced")
    let claims = @[satClaim("task:T-1", Digest(DigHex))]     # no entry added
    var m = newMachine(TaskId("T-1"), Budget(), evidenceGateFor(l, claims))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    discard m.apply(ekSuspend)
    expectRaises(UnverifiedError) do:
      discard m.apply(ekVerifyPass, attestation = "0")

suite "m12 determinism":

  test "the same signals yield the same gate and the same ticket":
    echo "GATE-DETERMINISM"
    var l = freshLedger("determinism")
    let dig = Digest(DigHex)
    discard l.addSat("task:T-1", dig)
    let spec = cleanSpec()
    let claims = @[satClaim("task:T-1", dig)]
    let a = admit(spec, registry(), @[], l, claims)
    let b = admit(spec, registry(), @[], l, claims)
    check a.decision == b.decision
    check a.evidence == b.evidence
    check issueTicket(spec, a).digest == issueTicket(spec, b).digest
