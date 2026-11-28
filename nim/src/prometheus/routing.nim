## M4 — engine routing, cross-engine arbitration and evidence linking.
##
## Three separate concerns, deliberately not merged:
##   1. RoutingTable: WHICH engine owns a constraint / derivation /
##      precondition. A rule without a rationale is refused, because
##      "why did this go to Prolog" must be auditable (G4.1).
##   2. arbitrate(): what two engine conclusions together mean. Agreement
##      on SAT is the only advance evidence; disagreement is a
##      BLOCKED_CONTRADICTION, never "pick the newer one" (G4.7).
##   3. linkEvidence(): Z3 unsat cores and Prolog derivations are joined by
##      EXACT constraint id. No substring matching, no fuzzy edit distance —
##      "c1" must not link to "c10" (G4.5).

import std/[json, sets, strutils, tables]
import ./core
import ./codec

type
  RouteSubjectKind* = enum
    rokConstraint, rokDerivation, rokPrecondition

  RouteEngine* = enum
    reZ3, reProlog

  RoutingRule* = object
    ruleId*: string
    appliesTo*: RouteSubjectKind
    target*: RouteEngine
    rationale*: string
    fallback*: string            ## "none" | "other"

  RoutingTable* = object
    rules*: seq[RoutingRule]
    digest*: Digest

  RouteDecision* = object
    ok*: bool
    subjectId*: string
    target*: RouteEngine
    ruleId*: string
    crossCheck*: bool
    reason*: string

  EngineConclusion* = object
    engine*: string
    verdict*: string             ## "sat" | "unsat" | "unknown" | "error"

  ArbitrationOutcome* = enum
    aoAgreeSat, aoAgreeUnsat, aoConflict, aoUndetermined, aoIncomplete

  Arbitration* = object
    outcome*: ArbitrationOutcome
    blocking*: bool
    reason*: string

  DerivedFact* = object
    factId*: string
    constraintId*: string        ## structural link key (exact id)
    term*: string

  LinkReport* = object
    linked*: seq[(string, string)]   ## (constraintId, factId)
    unlinkedCore*: seq[string]
    unlinkedFacts*: seq[string]

proc toStr*(k: RouteSubjectKind): string =
  case k
  of rokConstraint: "constraint"
  of rokDerivation: "derivation"
  of rokPrecondition: "precondition"

proc parseRouteSubjectKind*(s: string): RouteSubjectKind =
  case s
  of "constraint": rokConstraint
  of "derivation": rokDerivation
  of "precondition": rokPrecondition
  else: raise newSchemaViolation("appliesTo", "unknown route subject: " & s)

proc toStr*(e: RouteEngine): string =
  case e
  of reZ3: "z3"
  of reProlog: "prolog"

proc parseRouteEngine*(s: string): RouteEngine =
  case s
  of "z3": reZ3
  of "prolog": reProlog
  else: raise newSchemaViolation("targetEngine", "unknown engine: " & s)

proc toStr*(a: ArbitrationOutcome): string =
  case a
  of aoAgreeSat: "agree_sat"
  of aoAgreeUnsat: "agree_unsat"
  of aoConflict: "conflict"
  of aoUndetermined: "undetermined"
  of aoIncomplete: "incomplete"

# ---------------------------------------------------------------------------
# Routing table
# ---------------------------------------------------------------------------

proc ruleToJson*(r: RoutingRule): JsonNode =
  %*{"ruleId": r.ruleId, "appliesTo": toStr(r.appliesTo),
     "targetEngine": toStr(r.target), "rationale": r.rationale,
     "fallback": r.fallback}

proc tableToJson*(t: RoutingTable): JsonNode =
  var rs = newJArray()
  for r in t.rules: rs.add ruleToJson(r)
  %*{"rules": rs}

proc parseRoutingTable*(n: JsonNode): RoutingTable =
  require(n.kind == JObject, "rules", "routing table must be an object")
  var seenKinds = initHashSet[RouteSubjectKind]()
  var seenIds = initHashSet[string]()
  if n.hasKey("rules") and n["rules"].kind == JArray:
    for r in n["rules"].elems:
      if r.kind != JObject:
        raise newSchemaViolation("rules", "each rule must be an object")
      var rule = RoutingRule(
        ruleId: reqStr(r, "ruleId"),
        appliesTo: parseRouteSubjectKind(reqStr(r, "appliesTo")),
        target: parseRouteEngine(reqStr(r, "targetEngine")),
        rationale: optStr(r, "rationale"),
        fallback: optStr(r, "fallback", "none"))
      require(rule.ruleId.strip() != "", "ruleId", "empty routing rule id")
      require(rule.ruleId notin seenIds, "ruleId",
              "duplicate routing rule id " & rule.ruleId)
      seenIds.incl rule.ruleId
      require(rule.rationale.strip() != "", "rationale",
              "routing rule " & rule.ruleId & ": rationale required")
      require(rule.fallback in ["none", "other"], "fallback",
              "routing rule " & rule.ruleId & ": bad fallback " & rule.fallback)
      require(rule.appliesTo notin seenKinds, "appliesTo",
              "ambiguous routing: more than one rule for " & toStr(rule.appliesTo))
      seenKinds.incl rule.appliesTo
      result.rules.add rule
  require(result.rules.len > 0, "rules", "routing table has no rules")
  result.digest = contentDigestJson(tableToJson(result))

proc route*(t: RoutingTable, kind: RouteSubjectKind,
            subjectId: string): RouteDecision =
  for r in t.rules:
    if r.appliesTo == kind:
      return RouteDecision(ok: true, subjectId: subjectId, target: r.target,
                           ruleId: r.ruleId, crossCheck: r.fallback == "other",
                           reason: r.rationale)
  RouteDecision(ok: false, subjectId: subjectId, target: reZ3, ruleId: "",
                crossCheck: false, reason: "no-route-rule:" & toStr(kind))

proc routeToJson*(d: RouteDecision): JsonNode =
  %*{"ok": d.ok, "subject": d.subjectId, "target": toStr(d.target),
     "rule": d.ruleId, "cross_check": d.crossCheck, "reason": d.reason}

# ---------------------------------------------------------------------------
# Arbitration
# ---------------------------------------------------------------------------

proc arbitrate*(conclusions: seq[EngineConclusion]): Arbitration =
  ## Two independent engines, one decision. Rules:
  ##   * fewer than two conclusions -> INCOMPLETE (a single engine is not a
  ##     cross-check, and fallback:"other" without a second answer proves
  ##     nothing);
  ##   * any unknown/error -> UNDETERMINED, even if the other said sat;
  ##   * sat + unsat -> CONFLICT -> the caller must block;
  ##   * all sat -> AGREE_SAT (advance evidence for this slice only);
  ##   * all unsat -> AGREE_UNSAT -> blocking (the slice is unsatisfiable).
  if conclusions.len < 2:
    return Arbitration(outcome: aoIncomplete, blocking: true,
                       reason: "fewer than two engine conclusions")
  var sats, unsats = 0
  for c in conclusions:
    case c.verdict
    of "sat": inc sats
    of "unsat": inc unsats
    else:
      return Arbitration(outcome: aoUndetermined, blocking: true,
        reason: "engine " & c.engine & " did not decide: " & c.verdict)
  if sats > 0 and unsats > 0:
    return Arbitration(outcome: aoConflict, blocking: true,
                       reason: "engines disagree (sat vs unsat)")
  if unsats > 0:
    return Arbitration(outcome: aoAgreeUnsat, blocking: true,
                       reason: "both engines report unsat")
  Arbitration(outcome: aoAgreeSat, blocking: false,
              reason: "both engines agree the slice is satisfiable")

proc isAdvanceEvidence*(a: Arbitration): bool =
  ## SAT agreement only, and only for the constraint slice it covers.
  a.outcome == aoAgreeSat and not a.blocking

proc fsmEvent*(a: Arbitration): EventKind =
  if a.blocking: ekBlock else: ekVerifyPass

# ---------------------------------------------------------------------------
# Evidence linking (exact ids only)
# ---------------------------------------------------------------------------

proc linkEvidence*(core: seq[string], facts: seq[DerivedFact]): LinkReport =
  ## Join by exact constraint id. A fact whose constraintId is not in the
  ## core is reported unlinked; nothing is fuzzy-matched. Duplicate ids on
  ## either side are reported as unlinked rather than silently de-duped.
  var coreCount = initTable[string, int]()
  for c in core: coreCount[c] = coreCount.getOrDefault(c) + 1
  var factByKey = initTable[string, DerivedFact]()
  for f in facts:
    let key = f.constraintId
    if factByKey.hasKey(key):
      result.unlinkedFacts.add f.factId & ":duplicate-link-target:" & key
      continue
    factByKey[key] = f
  for c in core:
    if coreCount[c] > 1:
      result.unlinkedCore.add c & ":duplicate-core-entry"
      continue
    if factByKey.hasKey(c):
      result.linked.add (c, factByKey[c].factId)
    else:
      result.unlinkedCore.add c
  for f in facts:
    if f.constraintId notin coreCount:
      result.unlinkedFacts.add f.factId & ":no-core-constraint:" & f.constraintId

proc linkToJson*(r: LinkReport): JsonNode =
  var pairs = newJArray()
  for (cid, fid) in r.linked:
    pairs.add %*{"constraint": cid, "fact": fid}
  %*{"linked": pairs, "unlinked_core": r.unlinkedCore,
     "unlinked_facts": r.unlinkedFacts}
