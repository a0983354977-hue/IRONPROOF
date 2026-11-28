## Phase 3 · Step 3 — the admission hard gate.
##
## ONE gate, ONE evidence rule, applied BEFORE synthesis or execution.
##
## Four signal sources that used to be reviewed separately now collapse into a
## single admission verdict:
##   * IrSpec.gaps / IrSpec.conflicts    (ir.nim, analyzeIrSpec)
##   * Z3 verdicts    sat | unsat | unknown | error   (engine_z3.nim)
##   * Prolog verdicts, incl. closed-world UNSAT and BLOCKED (engine_prolog.nim)
##   * the Evidence Ledger               (ledger.nim) — the only proof accepted
##
## The single rule — `traceableEvidence` — is: a claim counts as PASSED only
## when the ledger holds an entry that (a) targets the same subject, (b) ran
## (an executed status), (c) produced an output digest, (d) carries the
## EXPECTED advance verdict (sat), and (e) bound the SAME engine input digest
## (which binds the IrSpec identity). Every other shape is a BLOCK.
##
## Anti-simulation guarantees (each has a counter-example in test_m12_gate):
##   G1  unknown — including a solve timeout or an undecidable range — means
##       "cannot be proven satisfiable". It is NEVER treated as sat.
##   G2  a claim of sat with no traceable evidenceSeq is REFUSED: nobody may
##       assert a pass the ledger cannot prove.
##   G3  gaps, a hard conflict, unsat and undetermined all block before any
##       synthesis or execution is attempted.
##   G4  a GateTicket is bound to the exact spec digest; presenting it for a
##       different spec revision raises AdmissionDenied.
##
## Honest limit: the gate decides ADMISSION from the signals handed to it. It
## does not itself run an engine, and it does not prove the HTN decomposition
## is the right one (that stays GAP-002). The ticket type and its guard now live
## in the lower `admission.nim` module (so executor.nim can enforce them without
## an import cycle); `requireAdmission` is wired into the controlled-execution
## entry (`executor.runAdmitted`) and the synthesis/execution boundary
## (`sandbox.compileAndTest`) as of Step 4. The FSM-level bridge
## (`evidenceGateFor`) is also available.

import std/[algorithm, json, strutils, tables]
import ./core
import ./codec
import ./ir
import ./admission
import ./fsm
import ./ledger
import ./engine_z3

export admission

type
  GateBlockKind* = enum
    gbSpecGaps        ## the spec still has unresolved gaps
    gbHardConflict    ## a conflict touches a hard constraint
    gbUnsat           ## a slice is unsatisfiable — never synthesise around it
    gbUndetermined    ## unknown / error / timeout — cannot prove satisfiable
    gbUnbacked        ## a sat claim with no traceable evidenceSeq
    gbIncomplete      ## fewer engine claims than the caller required

  GateBlock* = object
    kind*: GateBlockKind
    subject*: string
    detail*: string

  GateDecision* = enum
    gdAllowed, gdBlocked

  EvidenceRef* = object
    engine*: string
    subject*: string
    evidenceSeq*: int          ## the ledger seq that justifies this pass

  ReasoningClaim* = object
    engine*: string            ## "z3" | "prolog"
    subject*: string           ## ledger subject (see engine_z3.evidenceSubject)
    inputDigest*: Digest       ## must match the ledger entry's input digest
    verdict*: EngineVerdict

  AdmissionGate* = object
    decision*: GateDecision
    blocks*: seq[GateBlock]
    evidence*: seq[EvidenceRef]

proc toStr*(d: GateDecision): string =
  case d
  of gdAllowed: "allowed"
  of gdBlocked: "blocked"

proc toStr*(k: GateBlockKind): string =
  case k
  of gbSpecGaps: "spec-gaps"
  of gbHardConflict: "hard-conflict"
  of gbUnsat: "unsat"
  of gbUndetermined: "undetermined"
  of gbUnbacked: "unbacked-claim"
  of gbIncomplete: "incomplete-engines"

proc isAllowed*(g: AdmissionGate): bool = g.decision == gdAllowed

proc blockReasons*(g: AdmissionGate): seq[string] =
  for b in g.blocks:
    result.add toStr(b.kind) & ":" & b.subject & ":" & b.detail

# ---------------------------------------------------------------------------
# The single evidence-review rule
# ---------------------------------------------------------------------------

proc traceableEvidence*(l: Ledger, subject: string, inputDigest: Digest,
                        verdict: EngineVerdict = evSat): int =
  ## THE rule. Returns the ledger seq of an entry that targets this subject,
  ## recorded the EXPECTED verdict, actually executed, produced an output
  ## digest, and bound the SAME engine input digest. -1 when none exists.
  ## Both engines (Z3, Prolog) are reviewed by this one function.
  for e in l.entries:
    if e.subject != subject: continue
    let kindMatches = (e.verdict == toStr(verdict)) or
                      (e.verdict.len == 0 and e.kind == evidenceKind(verdict))
    if kindMatches and e.status.isExecuted and
        string(e.outputDigest).len > 0 and e.inputDigest == inputDigest:
      return e.seq
  -1

# ---------------------------------------------------------------------------
# The gate
# ---------------------------------------------------------------------------

proc admit*(spec: IrSpec, registry: Table[string, Constraint],
            knownSpecIds: seq[string], l: Ledger,
            claims: seq[ReasoningClaim],
            requiredEngines: int = 1): AdmissionGate =
  ## Evaluate the spec and every engine claim under the single rule. The gate
  ## re-runs analyzeIrSpec so the gaps/conflicts it judges are current, but it
  ## MERGES rather than drops any gaps/conflicts the caller already recorded.
  var s = spec
  let preGaps = s.gaps
  let preConflicts = s.conflicts
  analyzeIrSpec(s, registry, knownSpecIds)
  for g in preGaps:
    if g notin s.gaps: s.gaps.add g
  for c in preConflicts:
    if c notin s.conflicts: s.conflicts.add c

  if s.gaps.len > 0:
    result.blocks.add GateBlock(kind: gbSpecGaps, subject: s.id,
                                detail: s.gaps.join(", "))
  if s.hasHardConflicts:
    result.blocks.add GateBlock(kind: gbHardConflict, subject: s.id,
                                detail: s.conflicts.join(", "))
  if claims.len < requiredEngines:
    result.blocks.add GateBlock(kind: gbIncomplete, subject: s.id,
      detail: "need " & $requiredEngines & " engine claim(s), got " & $claims.len)

  for c in claims:
    case c.verdict
    of evSat:
      let seqNo = traceableEvidence(l, c.subject, c.inputDigest, evSat)
      if seqNo < 0:
        result.blocks.add GateBlock(kind: gbUnbacked, subject: c.subject,
          detail: c.engine & " claims sat with no traceable evidence")
      else:
        result.evidence.add EvidenceRef(engine: c.engine, subject: c.subject,
                                        evidenceSeq: seqNo)
    of evUnsat:
      result.blocks.add GateBlock(kind: gbUnsat, subject: c.subject,
                                  detail: c.engine & " reports unsat")
    of evUnknown, evError:
      result.blocks.add GateBlock(kind: gbUndetermined, subject: c.subject,
        detail: c.engine & " did not decide: " & toStr(c.verdict))

  result.decision = (if result.blocks.len == 0: gdAllowed else: gdBlocked)

proc gateEvent*(g: AdmissionGate): EventKind =
  ## An admission verdict expressed as the FSM event it authorises. Only an
  ## ALLOWED gate may pass; anything else blocks — never "repair into being".
  if g.decision == gdAllowed: ekVerifyPass else: ekBlock

# ---------------------------------------------------------------------------
# Ticket — the guard the synthesis/execution boundary presents
# ---------------------------------------------------------------------------

proc issueTicket*(spec: IrSpec, g: AdmissionGate): GateTicket =
  ## A ticket may only be issued for an ALLOWED gate. The spec digest binds
  ## the ticket to one exact revision, so it cannot be replayed elsewhere.
  if g.decision != gdAllowed:
    raise newAdmissionDenied("cannot issue a ticket for a blocked gate: " &
                             g.blockReasons().join("; "))
  var seqs: seq[int]
  for e in g.evidence: seqs.add e.evidenceSeq
  seqs.sort()
  result = GateTicket(specDigest: specDigestOf(spec), evidenceSeqs: seqs)
  var arr = newJArray()
  for s in seqs: arr.add %s
  result.digest = contentDigestJson(%*{"spec": string(result.specDigest),
                                       "evidence": arr})

# ---------------------------------------------------------------------------
# FSM bridge — the rule enforced at VERIFY_PASS
# ---------------------------------------------------------------------------

proc evidenceGateFor*(l: Ledger, claims: seq[ReasoningClaim]): EvidenceGate =
  ## Bridge the gate into fsm.Machine: a VERIFY_PASS is allowed only when its
  ## attestation names a real evidenceSeq that this same rule traces back to
  ## an admitted sat claim. Structural / fabricated attestations are refused.
  result = proc(taskId: TaskId, attestation: string): bool =
    var want = -1
    try:
      want = parseInt(attestation)
    except ValueError:
      return false
    if want < 0: return false
    for c in claims:
      if c.verdict != evSat: continue
      if traceableEvidence(l, c.subject, c.inputDigest, evSat) == want:
        return true
    false
