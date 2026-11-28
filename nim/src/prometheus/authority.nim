## Capability separation (I6) — who may write what.
##
## The verifier may write verification results; the synthesizer and the
## repairer may only PROPOSE. A capability is a nonce issued by a store; a
## struct-literal capability with an empty or unknown nonce is rejected. This
## is a runtime guard inside one process, NOT an OS permission boundary —
## that honest limitation is recorded as GAP-113.

import std/[strutils, tables, times]
import ./core
import ./sha256

type
  AuthorityRole* = enum
    arPlanner, arVerifier, arRepair, arSynthesizer, arLedger

  Capability* = object
    role*: AuthorityRole
    nonce*: string

  AuthorityStore* = object
    issued*: Table[string, AuthorityRole]
    counter*: int64

proc toStr*(r: AuthorityRole): string =
  case r
  of arPlanner: "planner"
  of arVerifier: "verifier"
  of arRepair: "repair"
  of arSynthesizer: "synthesizer"
  of arLedger: "ledger"

proc newAuthorityStore*(): AuthorityStore =
  AuthorityStore(issued: initTable[string, AuthorityRole](), counter: 0)

proc issue*(s: var AuthorityStore, role: AuthorityRole): Capability =
  inc s.counter
  let material = "cap:" & toStr(role) & ":" & $s.counter & ":" &
                 $getTime().toUnix
  let nonce = sha256Hex(material)
  s.issued[nonce] = role
  Capability(role: role, nonce: nonce)

proc isIssued*(s: AuthorityStore, c: Capability): bool =
  c.nonce.len > 0 and s.issued.hasKey(c.nonce) and s.issued[c.nonce] == c.role

proc canWriteVerification*(s: AuthorityStore, c: Capability): bool =
  c.role == arVerifier and s.isIssued(c)

proc canAppendEvidence*(s: AuthorityStore, c: Capability): bool =
  c.role == arLedger and s.isIssued(c)

proc requireVerifier*(s: AuthorityStore, c: Capability) =
  if not s.canWriteVerification(c):
    raise newException(PrometheusError,
      "authority: a " & toStr(c.role) &
      " capability may not write verification results")

proc requireLedger*(s: AuthorityStore, c: Capability) =
  if not s.canAppendEvidence(c):
    raise newException(PrometheusError,
      "authority: a " & toStr(c.role) & " capability may not append evidence")
