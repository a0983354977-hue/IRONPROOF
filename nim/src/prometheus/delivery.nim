## M8 — delivery report: the artifact that says what was built, what was
## proven, what was NOT proven, and which gaps are still open.
##
## Gates implemented here:
##   * every verification matrix must be valid (PASS carries evidence);
##   * every gap carries the five mandatory fields and a decision;
##   * every unverified item names a registered gap, and every blocking gap
##     appears in `unverified` (G8.5 traffic in both directions);
##   * an absolute "no bugs / fully correct" claim fails the report
##     (G8.6) — confidence is not evidence;
##   * placeholder limitations ("無", "none") are rejected;
##   * a non-reproducible build must explain the difference;
##   * every ledger gap must surface somewhere in the report.
##
## The delivery key binds code digests, spec mapping and verification
## statuses, so two builds of the same inputs produce the same key.

import std/[json, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./verify_matrix
import ./replay
import ./ledger

const
  ValidStages* = ["M3", "M4", "M5", "M6", "M7", "M8"]
  ValidDecisions* = ["narrow_scope", "add_constraint", "add_mechanism",
                     "accept_risk"]
  ForbiddenClaims* = ["絕對無 bug", "絕對無bug", "完全正確", "零缺陷",
                      "no bugs", "bug-free", "bug free", "100% correct"]

type
  DeliveryFile* = object
    path*: string
    digest*: Digest

  SpecMapping* = object
    requirementId*: string
    irSpecNodeIds*: seq[string]
    checks*: seq[string]

  UnverifiedItem* = object
    item*: string
    reason*: string
    gapId*: string

  GapEntry* = object
    id*: string
    stage*: string
    description*: string
    impact*: string
    trigger*: string
    decision*: string
    blocksVerification*: bool
    reevaluateWhen*: string

  EnvFingerprint* = object
    os*: string
    sandboxId*: string
    quotas*: seq[(string, int64)]

  BuildInfo* = object
    command*: string
    reproducible*: bool
    diffExplained*: string

  DeliveryReport* = object
    deliveryKey*: string
    code*: seq[DeliveryFile]
    specMapping*: seq[SpecMapping]
    verification*: seq[VerificationMatrix]
    replay*: seq[ReplayRecord]
    tools*: seq[(string, string)]
    environment*: EnvFingerprint
    build*: BuildInfo
    unverified*: seq[UnverifiedItem]
    gaps*: seq[GapEntry]
    knownLimitations*: seq[string]

# ---------------------------------------------------------------------------
# Construction
# ---------------------------------------------------------------------------

proc deliverFiles*(files: seq[(string, string)]): seq[DeliveryFile] =
  ## Path -> sha256(content). Byte-identical content => identical digest.
  for (p, c) in files:
    result.add DeliveryFile(path: p, digest: Digest(sha256Hex(c)))

proc codeToJson(code: seq[DeliveryFile]): JsonNode =
  var arr = newJArray()
  for f in code:
    arr.add %*{"path": f.path, "digest": string(f.digest)}
  arr

proc mappingToJson(mapping: seq[SpecMapping]): JsonNode =
  var arr = newJArray()
  for m in mapping:
    arr.add %*{"requirement": m.requirementId, "ir": m.irSpecNodeIds,
               "checks": m.checks}
  arr

proc verificationToJson(v: seq[VerificationMatrix]): JsonNode =
  var arr = newJArray()
  for m in v:
    var checks = newJArray()
    for c in m.checks:
      checks.add %*{"id": c.checkId, "kind": toStr(c.kind),
                    "status": toStr(c.status), "evidence": c.evidenceSeq}
    arr.add %*{"requirement": m.requirementId, "checks": checks}
  arr

proc computeDeliveryKey*(code: seq[DeliveryFile],
                         mapping: seq[SpecMapping],
                         verification: seq[VerificationMatrix]): string =
  ## Full sha256; no truncated keys.
  string(contentDigestJson(%*{"code": codeToJson(code),
                              "mapping": mappingToJson(mapping),
                              "verification": verificationToJson(verification)}))

proc assembleDelivery*(code: seq[DeliveryFile],
                       mapping: seq[SpecMapping],
                       verification: seq[VerificationMatrix],
                       replay: seq[ReplayRecord],
                       tools: seq[(string, string)],
                       environment: EnvFingerprint,
                       build: BuildInfo,
                       unverified: seq[UnverifiedItem],
                       gaps: seq[GapEntry],
                       knownLimitations: seq[string]): DeliveryReport =
  result = DeliveryReport(code: code, specMapping: mapping,
    verification: verification, replay: replay, tools: tools,
    environment: environment, build: build, unverified: unverified,
    gaps: gaps, knownLimitations: knownLimitations)
  result.deliveryKey = computeDeliveryKey(code, mapping, verification)

proc deliveryToJson*(r: DeliveryReport): JsonNode =
  var tools = newJArray()
  for (n, v) in r.tools: tools.add %*{"name": n, "version": v}
  var quotas = newJArray()
  for (n, v) in r.environment.quotas: quotas.add %*{"name": n, "value": v}
  var unv = newJArray()
  for u in r.unverified:
    unv.add %*{"item": u.item, "reason": u.reason, "gap": u.gapId}
  var gaps = newJArray()
  for g in r.gaps:
    gaps.add %*{"id": g.id, "stage": g.stage, "description": g.description,
                "impact": g.impact, "trigger": g.trigger,
                "decision": g.decision, "blocks": g.blocksVerification,
                "reevaluate": g.reevaluateWhen}
  var lims = newJArray()
  for l in r.knownLimitations: lims.add %l
  %*{"delivery_key": r.deliveryKey, "code": codeToJson(r.code),
     "mapping": mappingToJson(r.specMapping),
     "verification": verificationToJson(r.verification),
     "tools": tools,
     "environment": {"os": r.environment.os,
                     "sandbox": r.environment.sandboxId, "quotas": quotas},
     "build": {"command": r.build.command,
               "reproducible": r.build.reproducible,
               "diff_explained": r.build.diffExplained},
     "unverified": unv, "gaps": gaps, "known_limitations": lims}

proc reportDigest*(r: DeliveryReport): Digest =
  contentDigestJson(deliveryToJson(r))

# ---------------------------------------------------------------------------
# Gates
# ---------------------------------------------------------------------------

proc gapCoverageProblems*(r: DeliveryReport): seq[string] =
  var ids = initHashSet[string]()
  for g in r.gaps:
    if g.id.strip() == "":
      result.add "gap-without-id"
      continue
    if not g.id.startsWith("GAP-"):
      result.add "gap-id-not-canonical:" & g.id
    if g.id in ids: result.add "duplicate-gap-id:" & g.id
    ids.incl g.id
    if g.stage notin ValidStages: result.add "gap-stage-invalid:" & g.id
    if g.description.strip() == "": result.add "gap-description-empty:" & g.id
    if g.impact.strip() == "": result.add "gap-impact-empty:" & g.id
    if g.trigger.strip() == "": result.add "gap-trigger-empty:" & g.id
    if g.decision notin ValidDecisions:
      result.add "gap-decision-invalid:" & g.id
    if g.reevaluateWhen.strip() == "":
      result.add "gap-reevaluate-empty:" & g.id
  for u in r.unverified:
    if u.item.strip() == "": result.add "unverified-item-empty"
    if u.reason.strip() == "": result.add "unverified-reason-empty:" & u.item
    if u.gapId notin ids:
      result.add "unverified-unknown-gap:" & u.item & ":" & u.gapId
  for g in r.gaps:
    if g.blocksVerification:
      var covered = false
      for u in r.unverified:
        if u.gapId == g.id: covered = true
      if not covered:
        result.add "blocking-gap-not-disclosed:" & g.id

proc honestyProblems*(r: DeliveryReport): seq[string] =
  if r.knownLimitations.len == 0:
    result.add "known-limitations-empty (an empty list is a claim of none)"
  for l in r.knownLimitations:
    let t = l.strip().toLowerAscii()
    if t in ["無", "none", "n/a", "-"]:
      result.add "known-limitation-placeholder:" & l
  var haystack = r.knownLimitations.join("\n") & "\n" &
                 r.build.diffExplained & "\n"
  for g in r.gaps: haystack.add g.description & "\n"
  for u in r.unverified: haystack.add u.reason & "\n"
  let low = haystack.toLowerAscii()
  for claim in ForbiddenClaims:
    if low.contains(claim.toLowerAscii()):
      result.add "absolute-correctness-claim:" & claim
  if r.build.command.strip() == "":
    result.add "build-command-empty"
  if not r.build.reproducible and r.build.diffExplained.strip() == "":
    result.add "non-reproducible-build-unexplained"

proc checkReport*(r: DeliveryReport): seq[string] =
  ## Raises on an invalid matrix (a report generator must not even format a
  ## PASS without evidence); returns the remaining integrity problems.
  for m in r.verification:
    validateMatrix(m)
  result = gapCoverageProblems(r)
  result.add honestyProblems(r)

proc checkLedgerSync*(r: DeliveryReport, l: Ledger): seq[string] =
  ## G8.5: every gap string the ledger recorded must appear somewhere in the
  ## report. A ledger that says "unverified-quota:mem_bytes" while the report
  ## is silent is drift, not documentation.
  var coverage = r.knownLimitations.join("\n") & "\n" &
                 r.build.diffExplained & "\n"
  for g in r.gaps: coverage.add g.description & "\n" & g.trigger & "\n"
  for u in r.unverified: coverage.add u.item & "\n" & u.reason & "\n"
  var seen = initHashSet[string]()
  for e in l.entries:
    for g in e.gaps:
      if g in seen: continue
      seen.incl g
      if not coverage.contains(g):
        result.add "ledger-gap-not-in-report:" & g
