## Phase 3 · Step 4 — the admission token and its guard (lowest layer).
##
## Kept free of engine / FSM dependencies so the CONTROLLED-EXECUTION entry
## (executor.nim) can enforce admission without importing the whole reasoning
## stack. That import would form a cycle: gate -> engine_z3 -> executor.
##
## A `GateTicket` is issued by `gate.issueTicket` ONLY for an ALLOWED gate, and
## it binds ONE exact IrSpec revision by digest. `requireAdmission` is the guard
## the synthesis / execution boundary calls FIRST: an unissued or mis-bound
## ticket raises `AdmissionDenied` before anything is compiled or spawned.
##
## Honest limit: the ticket is STRUCTURAL, not signed. It proves "a gate that
## saw this exact spec revision allowed it", not "the holder is authorised" —
## a hand-forged ticket carrying the right spec digest would pass. A signature
## (Ed25519) is the future hardening; registered in the blueprint gap list.

import ./core
import ./codec
import ./ir

type
  GateTicket* = object
    specDigest*: Digest        ## the spec revision this ticket is valid for
    evidenceSeqs*: seq[int]    ## every evidenceSeq the gate accepted
    digest*: Digest            ## self-digest of the ticket

  AdmissionDenied* = object of PrometheusError
    reason*: string

proc newAdmissionDenied*(reason: string): ref AdmissionDenied =
  result = newException(AdmissionDenied, reason)
  result.reason = reason

proc specDigestOf*(spec: IrSpec): Digest =
  ## The digest that binds any ticket to ONE exact spec revision.
  contentDigestJson(irSpecToJson(spec))

proc requireAdmission*(t: GateTicket, spec: IrSpec) =
  ## The guard synthesis/execution call FIRST. An unissued ticket, or a ticket
  ## bound to a different spec revision, is refused.
  if string(t.digest).len == 0:
    raise newAdmissionDenied("no admission ticket presented")
  let want = specDigestOf(spec)
  if t.specDigest != want:
    raise newAdmissionDenied("ticket bound to spec " & string(t.specDigest) &
                             " but presented for " & string(want))
