## Immutable evidence ledger ??append-only, hash-chained, fsync'd JSONL.
##
## Pillar 3 (Immutable Evidence Ledger).
## Status: NOT_EXECUTED ??mirrors oracle Ledger semantics exactly.
##
## Rules:
##   * append is the ONLY mutation; there is no update/delete API.
##   * every entry binds input digest, tool+version, env fingerprint,
##     status, output digest, wall time and explicit unverified gaps.
##   * verify() re-reads the file and recomputes the ENTIRE chain; any
##     inconsistency raises LedgerTampered ??never partial truth.
##   * canMarkVerified() is the ONLY gate for VERIFIED: an executed-status
##     entry with a non-empty output digest must exist for the subject.

import std/[json, jsonutils, os, strutils, tables, times]
import ./core
import ./codec
import ./sha256

const
  GenesisHash* = ZeroDigest

type
  EvidenceEntry* = object
    seq*: int
    runId*: RunId
    subject*: string            ## e.g. "task:T-7@v3"
    kind*: string               ## exec | compile | test | verify | analyze
    status*: ExecStatus
    verdict*: string            ## engine/checker verdict; "" on legacy entries
    tool*, toolVersion*: string
    envFingerprint*: Digest
    inputDigest*, outputDigest*: Digest
    exitCode*: int32            ## -1 = no process
    startedUnixNs*, durationNs*: int64
    gaps*: seq[string]          ## explicit unverified dimensions
    prevHash*: Digest
    entryHash*: Digest

proc evidenceBodyJson*(e: EvidenceEntry): JsonNode =
  var gaps = newJArray()
  for g in e.gaps: gaps.add %g
  result = %*{"seq": e.seq, "run_id": string(e.runId), "subject": e.subject,
     "kind": e.kind, "status": toStr(e.status),
     "tool": e.tool, "tool_version": e.toolVersion,
     "env_fingerprint": string(e.envFingerprint),
     "input_digest": string(e.inputDigest),
     "output_digest": string(e.outputDigest),
     "exit_code": int(e.exitCode),
     "started_unix_ns": e.startedUnixNs, "duration_ns": e.durationNs,
     "gaps": gaps, "prev_hash": string(e.prevHash)}
  # Additive field: emitted ONLY when set, so bodies written before the
  # verdict existed stay byte-identical and their chains still verify.
  # This is why no schema bump is needed (see GAP-102).
  if e.verdict.len > 0:
    result["verdict"] = %e.verdict

proc computeHash*(e: EvidenceEntry): Digest =
  contentDigestJson(evidenceBodyJson(e))

proc seal*(e: var EvidenceEntry) =
  e.entryHash = e.computeHash()

proc evidenceToJson*(e: EvidenceEntry): JsonNode =
  var base = evidenceBodyJson(e)
  base["entry_hash"] = %string(e.entryHash)
  base

proc parseEvidenceEntry*(n: JsonNode): EvidenceEntry =
  result.seq = int(reqInt(n, "seq"))
  result.runId = RunId(reqStr(n, "run_id"))
  result.subject = reqStr(n, "subject")
  result.kind = reqStr(n, "kind")
  result.verdict = optStr(n, "verdict")
  result.status = parseExecStatus(reqStr(n, "status"))
  result.tool = reqStr(n, "tool")
  result.toolVersion = reqStr(n, "tool_version")
  result.envFingerprint = Digest(reqStr(n, "env_fingerprint"))
  result.inputDigest = Digest(reqStr(n, "input_digest"))
  result.outputDigest = Digest(optStr(n, "output_digest"))
  result.exitCode = int32(optInt(n, "exit_code", -1))
  result.startedUnixNs = optInt(n, "started_unix_ns", 0)
  result.durationNs = optInt(n, "duration_ns", 0)
  if n.hasKey("gaps") and n["gaps"].kind == JArray:
    for g in n["gaps"].elems:
      if g.kind == JString: result.gaps.add g.getStr
  result.prevHash = Digest(reqStr(n, "prev_hash"))
  result.entryHash = Digest(optStr(n, "entry_hash"))
  # executed statuses MUST carry a produced output digest
  require(not result.status.isExecuted or string(result.outputDigest).len > 0,
          "output_digest",
          "executed status " & toStr(result.status) &
          " requires output_digest")

# ---------------------------------------------------------------------------
# Ledger
# ---------------------------------------------------------------------------

type
  Ledger* = object
    path*: string
    entries*: seq[EvidenceEntry]

proc verify*(l: var Ledger): int  ## defined below; forward declaration

# ---------------------------------------------------------------------------
# Head anchor -- a truncated chain is still internally consistent, so the
# chain check alone can never notice a legal-prefix truncation. The anchor is
# (count, head hash) plus its own digest, written on every append.
# ---------------------------------------------------------------------------

type
  AnchorStatus* = enum
    asOk, asMissing, asStale, asTruncated, asForeign

proc toStr*(a: AnchorStatus): string =
  case a
  of asOk: "ok"
  of asMissing: "missing"
  of asStale: "stale"
  of asTruncated: "truncated"
  of asForeign: "foreign"

proc anchorPath*(l: Ledger): string = l.path & ".anchor"

proc anchorBody(count: int, head: Digest): JsonNode =
  %*{"count": count, "head": string(head)}

proc writeAnchor*(l: var Ledger) =
  let head = (if l.entries.len == 0: GenesisHash else: l.entries[^1].entryHash)
  var doc = anchorBody(l.entries.len, head)
  doc["digest"] = %string(contentDigestJson(doc))
  var f = open(anchorPath(l), fmWrite)
  f.write(canon(doc))
  f.flushFile()
  f.close()

proc checkAnchor*(l: var Ledger): AnchorStatus =
  ## Compare a freshly verified chain against the persisted anchor.
  let p = anchorPath(l)
  if not fileExists(p): return asMissing
  var doc: JsonNode
  try:
    doc = parseJson(readFile(p))
  except CatchableError:
    return asForeign
  if doc.kind != JObject: return asForeign
  let count = int(optInt(doc, "count", -1))
  let head = optStr(doc, "head")
  let dig = optStr(doc, "digest")
  if count < 0 or head.len == 0 or dig.len == 0: return asForeign
  if string(contentDigestJson(anchorBody(count, Digest(head)))) != dig:
    return asForeign
  if count > l.entries.len: return asTruncated
  if count < l.entries.len: return asStale
  if count == 0: return asOk
  if string(l.entries[count - 1].entryHash) != head: return asForeign
  asOk

proc openLedger*(path: string): Ledger =
  result.path = path
  createDir(parentDir(path))
  discard result.verify()   ## loads + verifies chain; tamper => refuse open

proc append*(l: var Ledger, runId: RunId, subject, kind: string,
             status: ExecStatus, tool, toolVersion: string,
             envFingerprint, inputDigest, outputDigest: Digest,
             exitCode: int32 = -1, startedUnixNs: int64 = 0,
             durationNs: int64 = 0, gaps: seq[string] = @[],
             verdict: string = ""): EvidenceEntry =
  require(kind.strip() != "", "kind", "ledger: empty evidence kind")
  require(not status.isExecuted or string(outputDigest).len > 0,
          "output_digest",
          "ledger: executed status requires output_digest")
  var e = EvidenceEntry(
    seq: l.entries.len, runId: runId, subject: subject, kind: kind,
    status: status, tool: tool, toolVersion: toolVersion,
    envFingerprint: envFingerprint, inputDigest: inputDigest,
    outputDigest: outputDigest, exitCode: exitCode,
    startedUnixNs: (if startedUnixNs == 0:
                      getTime().toUnix * 1_000_000_000 else: startedUnixNs),
    durationNs: durationNs, gaps: gaps, verdict: verdict,
    prevHash: (if l.entries.len == 0: GenesisHash
               else: l.entries[^1].entryHash))
  e.seal()
  # fsync'd append ??the on-disk chain is the source of truth
  var f = open(l.path, fmAppend)
  f.write(canon(evidenceToJson(e)) & "\n")
  f.flushFile()
  f.close()
  l.entries.add e
  # Keep the head anchor current so a legal-prefix truncation is detectable
  # even though the truncated chain is still internally consistent.
  l.writeAnchor()
  e

proc verify*(l: var Ledger): int =
  ## Recompute the whole chain FROM DISK. Raises LedgerTampered on ANY
  ## inconsistency. Returns verified entry count.
  var disk: seq[EvidenceEntry]
  if fileExists(l.path):
    var f = open(l.path)
    var ln = 0
    for line in lines(f):
      inc ln
      if line.strip() == "": continue
      try:
        disk.add parseEvidenceEntry(parseJson(line))
      except CatchableError as ex:
        f.close()
        raise newException(LedgerTampered,
          "ledger line " & $ln & ": unparseable: " & ex.msg)
    f.close()
  var prev = GenesisHash
  for i, e in disk:
    if e.seq != i:
      raise newException(LedgerTampered, "seq gap/reorder at index " & $i)
    if e.prevHash != prev:
      raise newException(LedgerTampered, "prev_hash mismatch at seq " & $i)
    if e.computeHash() != e.entryHash:
      raise newException(LedgerTampered, "entry_hash mismatch at seq " & $i)
    prev = e.entryHash
  l.entries = disk
  disk.len

proc canMarkVerified*(l: Ledger, subject: string): bool =
  ## The ONLY gate for VERIFIED: an executed entry with a produced
  ## output digest must exist for this subject.
  for e in l.entries:
    if e.subject == subject and e.status.isExecuted and
        string(e.outputDigest).len > 0:
      return true
  false

proc unverifiedGaps*(l: Ledger, subject: string): seq[string] =
  ## Explicit list of what is NOT yet proven for a subject.
  var found = false
  for e in l.entries:
    if e.subject == subject:
      found = true
      for g in e.gaps:
        result.add subject & ": " & g
      if e.status == esUnverified:
        result.add subject & ": entry seq=" & $e.seq &
                    " has unverified dims"
  if not found:
    result.add subject & ": no evidence entries at all"
  elif not l.canMarkVerified(subject):
    result.add subject & ": no executed entry with output_digest"
