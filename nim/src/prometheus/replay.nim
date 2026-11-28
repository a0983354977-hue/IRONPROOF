## Replay records — what is needed to re-run a decision and check it again.
##
## Closes G3.6 (M3 replay). The ledger head anchor lives in ledger.nim
## (writeAnchor/checkAnchor) because it must be written on append.
##
## Contract:
##   * a record is identified by `replayKey` = digest over
##     (task, subject, specDigest, inputDigest, seed, tool fingerprint).
##     Same key => the same decision was asked for under the same tools.
##   * `replayable = false` REQUIRES a `replayBlocker` string. There is no
##     "probably fine" middle state; if we cannot say what pins the run,
##     the run is not reproducible and must say so.
##   * the store is append-only JSONL, canonical JSON, no update/delete.

import std/[json, options, os, strutils, times]
import ./core
import ./codec
import ./sha256

type
  ToolFingerprint* = object
    name*: string            ## "z3"
    version*: string         ## version the engine itself reported
    toolchain*: string       ## transport/runtime, e.g. "python-3.12.9"
    driverDigest*: Digest    ## digest of the adapter/driver that ran
    os*: string              ## host OS at run time

  ReplayRecord* = object
    replayKey*: string
    taskId*: string
    subject*: string
    specDigest*: Digest
    inputDigest*: Digest
    seed*: int64
    tool*: ToolFingerprint
    firstEvidenceSeq*: int
    lastEvidenceSeq*: int
    verdict*: string
    replayable*: bool
    replayBlocker*: string
    createdAtUnixNs*: int64

  ReplayStore* = object
    path*: string
    records*: seq[ReplayRecord]

const GenesisReplaySeed* = 0'i64

proc toolFingerprintJson*(t: ToolFingerprint): JsonNode =
  %*{"name": t.name, "version": t.version, "toolchain": t.toolchain,
     "driver": string(t.driverDigest), "os": t.os}

proc parseToolFingerprint*(n: JsonNode): ToolFingerprint =
  result.name = reqStr(n, "name")
  result.version = optStr(n, "version")
  result.toolchain = optStr(n, "toolchain")
  result.driverDigest = Digest(optStr(n, "driver"))
  result.os = optStr(n, "os")

proc computeReplayKey*(taskId, subject: string, specDigest,
                       inputDigest: Digest, seed: int64,
                       tool: ToolFingerprint): string =
  let body = %*{
    "task": taskId, "subject": subject,
    "spec": string(specDigest), "input": string(inputDigest),
    "seed": seed, "tool": toolFingerprintJson(tool),
  }
  string(contentDigestJson(body))

proc toJson*(r: ReplayRecord): JsonNode =
  %*{"replay_key": r.replayKey, "task": r.taskId, "subject": r.subject,
     "spec_digest": string(r.specDigest),
     "input_digest": string(r.inputDigest), "seed": r.seed,
     "tool": toolFingerprintJson(r.tool),
     "evidence_first": r.firstEvidenceSeq,
     "evidence_last": r.lastEvidenceSeq,
     "verdict": r.verdict, "replayable": r.replayable,
     "replay_blocker": r.replayBlocker,
     "created_unix_ns": r.createdAtUnixNs}

proc parseReplayRecord*(n: JsonNode): ReplayRecord =
  result.replayKey = reqStr(n, "replay_key")
  result.taskId = reqStr(n, "task")
  result.subject = reqStr(n, "subject")
  result.specDigest = Digest(reqStr(n, "spec_digest"))
  result.inputDigest = Digest(reqStr(n, "input_digest"))
  result.seed = optInt(n, "seed", GenesisReplaySeed)
  result.tool = parseToolFingerprint(n.reqObj("tool"))
  result.firstEvidenceSeq = int(optInt(n, "evidence_first", -1))
  result.lastEvidenceSeq = int(optInt(n, "evidence_last", -1))
  result.verdict = reqStr(n, "verdict")
  result.replayable = n.hasKey("replayable") and
                      n["replayable"].kind == JBool and
                      n["replayable"].getBool
  result.replayBlocker = optStr(n, "replay_blocker")
  result.createdAtUnixNs = optInt(n, "created_unix_ns", 0)
  require(result.replayKey.len > 0, "replay_key", "empty replay key")
  require(result.replayable or result.replayBlocker.len > 0, "replay_blocker",
          "record claims reproducible without naming what pins it")

proc seal*(r: var ReplayRecord) =
  ## Recompute the key from the record's own material so a hand-edited file
  ## cannot claim "same key, different inputs".
  r.replayKey = computeReplayKey(r.taskId, r.subject, r.specDigest,
                                 r.inputDigest, r.seed, r.tool)

proc newReplayRecord*(taskId, subject: string, specDigest,
                      inputDigest: Digest, seed: int64,
                      tool: ToolFingerprint, evidenceSeq: int,
                      verdict: string, blocker: string): ReplayRecord =
  result = ReplayRecord(
    taskId: taskId, subject: subject, specDigest: specDigest,
    inputDigest: inputDigest, seed: seed, tool: tool,
    firstEvidenceSeq: evidenceSeq, lastEvidenceSeq: evidenceSeq,
    verdict: verdict, replayable: blocker.len == 0, replayBlocker: blocker,
    createdAtUnixNs: getTime().toUnix * 1_000_000_000)
  result.seal()
  require(result.replayable or result.replayBlocker.len > 0,
          "replay_blocker", "non-replayable record must state the blocker")

# ---------------------------------------------------------------------------
# Append-only store
# ---------------------------------------------------------------------------

proc openReplayStore*(path: string): ReplayStore =
  result.path = path
  createDir(parentDir(path))
  if fileExists(path):
    var f = open(path)
    var ln = 0
    for line in lines(f):
      inc ln
      if line.strip() == "": continue
      try:
        result.records.add parseReplayRecord(parseJson(line))
      except CatchableError as ex:
        f.close()
        raise newSchemaViolation("replay",
          "replay store line " & $ln & ": " & ex.msg)
    f.close()

proc append*(s: var ReplayStore, r: ReplayRecord) =
  var recomputed = r
  recomputed.seal()
  require(recomputed.replayKey == r.replayKey, "replay_key",
          "replay key does not match its own material (tampered record)")
  var f = open(s.path, fmAppend)
  f.write(canon(r.toJson()) & "\n")
  f.flushFile()
  f.close()
  s.records.add r

proc recordsForKey*(s: ReplayStore, key: string): seq[ReplayRecord] =
  for r in s.records:
    if r.replayKey == key: result.add r

proc outcomesAgree*(a, b: ReplayRecord): bool =
  ## Two replays of the same key agree iff the verdict matches. Tool and
  ## input equality is already implied by the key.
  a.verdict == b.verdict
