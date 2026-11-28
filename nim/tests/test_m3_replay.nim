## M3 closing tests — replay records, verdict field, head anchor.
##
## The central test here is "legal prefix truncation is detected": a ledger
## with its tail cut off still passes the hash-chain check (every remaining
## link is valid), so chain verification ALONE can never notice it. That is
## blueprint honest gap #5, and the anchor is the mechanism that closes it.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m3_replay.nim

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

let root = getCurrentDir() / "out" / "m3r"
let fixture = getCurrentDir() / "tests" / "fixtures" / "legacy_ledger_v1.jsonl"
let driver = getCurrentDir() / "src" / "prometheus" / "engine_z3_driver.py"

## Host-specific Python interpreter for the z3 driver.
const pyExe =
  when defined(windows): "python" else: "python3"

proc prov(): Provenance = Provenance(source: "test:m3r", version: SchemaV1)

proc appendOne(l: var Ledger, subject: string,
               verdict: string = ""): EvidenceEntry =
  l.append(runId = RunId("run-test"), subject = subject, kind = "test",
           status = esCompleted, tool = "unit", toolVersion = "1",
           envFingerprint = Digest("env"), inputDigest = Digest("in"),
           outputDigest = Digest("out"), exitCode = 0, verdict = verdict)

proc freshCopy(tag: string): string =
  createDir(root)
  result = root / (tag & ".jsonl")
  if fileExists(result): removeFile(result)
  let anc = result & ".anchor"
  if fileExists(anc): removeFile(anc)
  copyFile(fixture, result)

proc freshLedgerPath(tag: string): string =
  createDir(root)
  result = root / (tag & ".jsonl")
  if fileExists(result): removeFile(result)
  let anc = result & ".anchor"
  if fileExists(anc): removeFile(anc)

proc truncateTo(path: string, keep: int) =
  var lines: seq[string]
  for ln in readFile(path).splitLines():
    if ln.strip().len > 0: lines.add ln
  var kept = ""
  for i in 0 ..< keep:
    kept.add lines[i] & "\n"
  writeFile(path, kept)

suite "ledger verdict field (additive, chain-compatible)":

  test "a chain written before the verdict field still verifies":
    let p = freshCopy("legacy")
    var l = openLedger(p)
    check l.verify() == 1
    check l.entries[0].verdict == ""        # legacy entry: field absent
    check l.entries[0].kind == "engine.z3.sat"   # legacy kind encoding
    check l.checkAnchor() == asMissing      # old data has no anchor

  test "a new entry carries the verdict and verifies":
    var l = openLedger(freshLedgerPath("verdict"))
    let e = appendOne(l, "task:A", verdict = "sat")
    check e.verdict == "sat"
    check l.verify() == 1
    var reopened = openLedger(l.path)
    discard reopened.verify()
    check reopened.entries[0].verdict == "sat"

  test "mixed chain: legacy entry followed by a verdict entry":
    let p = freshCopy("mixed")
    var l = openLedger(p)
    check l.verify() == 1
    let e = appendOne(l, "task:B", verdict = "unsat")
    check e.seq == 1
    check l.verify() == 2
    check l.entries[1].prevHash == l.entries[0].entryHash
    check l.entries[0].verdict == ""
    check l.entries[1].verdict == "unsat"

  test "editing the verdict on disk is detected":
    var l = openLedger(freshLedgerPath("tamper-verdict"))
    discard appendOne(l, "task:C", verdict = "sat")
    let raw = readFile(l.path)
    check raw.contains("\"verdict\":\"sat\"")
    writeFile(l.path, raw.replace("\"verdict\":\"sat\"", "\"verdict\":\"unsat\""))
    expectRaises(LedgerTampered) do:
      discard openLedger(l.path)

suite "head anchor (legal-prefix truncation)":
  ## Blueprint gap #5: a truncated chain is still self-consistent.

  test "anchor is written on append and matches the head":
    var l = openLedger(freshLedgerPath("anchor-ok"))
    discard appendOne(l, "task:D")
    discard appendOne(l, "task:E")
    check l.verify() == 2
    check l.checkAnchor() == asOk

  test "legal prefix truncation is detected even though the chain verifies":
    var l = openLedger(freshLedgerPath("truncated"))
    discard appendOne(l, "task:F")
    discard appendOne(l, "task:G")
    check l.verify() == 2
    truncateTo(l.path, 1)                 # cut the tail off
    var reopened = openLedger(l.path)
    check reopened.verify() == 1          # chain alone says "fine"
    check reopened.checkAnchor() == asTruncated   # anchor says otherwise

  test "a tampered anchor is reported as foreign":
    var l = openLedger(freshLedgerPath("anchor-tamper"))
    discard appendOne(l, "task:H")
    check l.checkAnchor() == asOk
    writeFile(l.path & ".anchor",
      """{"count":1,"digest":"deadbeef","head":"00"}""")
    check l.checkAnchor() == asForeign

  test "absent anchor is reported, never silently treated as ok":
    var l = openLedger(freshLedgerPath("anchor-missing"))
    discard appendOne(l, "task:I")
    removeFile(l.path & ".anchor")
    check l.checkAnchor() == asMissing

suite "replay records":

  proc tool(): ToolFingerprint =
    ToolFingerprint(name: "z3", version: "5.1.0", toolchain: "python-3.12.9",
                    driverDigest: Digest("drv"), os: "windows")

  test "identical material produces the identical key":
    let a = newReplayRecord("task:J", "task:J@spec:IR-1@r1",
                            Digest("spec"), Digest("input"), 0, tool(),
                            3, "sat", "")
    let b = newReplayRecord("task:J", "task:J@spec:IR-1@r1",
                            Digest("spec"), Digest("input"), 0, tool(),
                            9, "sat", "")
    check a.replayKey == b.replayKey     # evidence seq is not part of the key
    check a.replayable
    check outcomesAgree(a, b)

  test "a different seed is a different replay key":
    let a = newReplayRecord("task:J", "s", Digest("spec"), Digest("input"),
                            0, tool(), 1, "sat", "")
    let b = newReplayRecord("task:J", "s", Digest("spec"), Digest("input"),
                            7, tool(), 1, "sat", "")
    check a.replayKey != b.replayKey

  test "a non-reproducible record must name its blocker":
    # A stored record that declares itself non-reproducible without saying
    # why is rejected on load -- "we cannot pin this" is never silent.
    let line = """{"replay_key":"k","task":"t","subject":"s","spec_digest":"a",
"input_digest":"b","seed":0,"tool":{"name":"z3"},"evidence_first":0,
"evidence_last":0,"verdict":"unknown","replayable":false,
"replay_blocker":"","created_unix_ns":0}""".replace("\n", "")
    expectRaises(SchemaViolation) do:
      discard parseReplayRecord(parseJson(line))
    let r = newReplayRecord("task:K", "s", Digest("spec"), Digest("input"),
                            0, tool(), 1, "unknown", "python-version-unknown")
    check not r.replayable
    check r.replayBlocker == "python-version-unknown"

  test "store appends, reloads and groups by key":
    let p = freshLedgerPath("replay-store")
    var s = openReplayStore(p)
    let a = newReplayRecord("task:L", "s", Digest("spec"), Digest("input"),
                            0, tool(), 1, "sat", "")
    let b = newReplayRecord("task:L", "s", Digest("spec"), Digest("input"),
                            0, tool(), 2, "sat", "")
    s.append(a)
    s.append(b)
    var reopened = openReplayStore(p)
    check reopened.records.len == 2
    check reopened.recordsForKey(a.replayKey).len == 2
    check outcomesAgree(reopened.recordsForKey(a.replayKey)[0],
                        reopened.recordsForKey(a.replayKey)[1])

  test "a record whose key does not match its material is rejected":
    var s = openReplayStore(freshLedgerPath("replay-tamper"))
    var a = newReplayRecord("task:M", "s", Digest("spec"), Digest("input"),
                            0, tool(), 1, "sat", "")
    a.inputDigest = Digest("other")      # key no longer matches
    expectRaises(SchemaViolation) do:
      s.append(a)

suite "engine replay integration (G3.6)":

  proc cfgFor(tag: string): EngineConfig =
    EngineConfig(runId: RunId("run-" & tag), fsRoot: root,
                 workdir: root / tag, pythonExe: pyExe,
                 driverPath: driver, timeoutMs: 20_000, rlimit: 0,
                 memBytes: 0)

  proc registry(): Table[string, Constraint] =
    result = initTable[string, Constraint]()
    result["c_gt5"] = Constraint(id: "c_gt5", expr: "(> x 5)",
                                 strength: csHard, provenance: prov())
    result["c_lt3"] = Constraint(id: "c_lt3", expr: "(< x 3)",
                                 strength: csHard, provenance: prov())

  proc specOf(hard: seq[string]): IrSpec =
    result = newIrSpec("IR-R", """{"op":"demo"}""", prov())
    result.inputs = @["x:Int"]
    result.outputs = @["r:Int"]
    result.hardConstraints = hard
    result.requirementIds = @[RequirementId("REQ-1")]

  test "two real runs of the same task produce one replay key":
    let reg = registry()
    let spec = specOf(@["c_gt5"])
    let m = translateIrSpec(spec, reg)
    let r1 = runEngine(m, cfgFor("replay-i1"))
    let r2 = runEngine(m, cfgFor("replay-i2"))
    check r1.verdict == evSat and r2.verdict == evSat
    check r1.engineVersion.len > 0
    check r1.pythonVersion.len > 0          # fingerprint is complete

    let rec1 = makeReplayRecord(TaskId("T-20"), spec, r1, 0, cfgFor("replay-i1"))
    let rec2 = makeReplayRecord(TaskId("T-20"), spec, r2, 1, cfgFor("replay-i2"))
    check rec1.replayKey == rec2.replayKey
    check rec1.replayable
    check rec1.replayBlocker == ""
    check rec1.tool.toolchain.startsWith("python-")
    check string(rec1.tool.driverDigest).len > 0
    check outcomesAgree(rec1, rec2)

  test "an unsat run records verdict unsat and stays reproducible":
    let reg = registry()
    let spec = specOf(@["c_gt5", "c_lt3"])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("replay-unsat"))
    check run.verdict == evUnsat
    let rec = makeReplayRecord(TaskId("T-21"), spec, run, 0, cfgFor("replay-unsat"))
    check rec.verdict == "unsat"
    check rec.replayable
    check rec.replayBlocker.len == 0

  test "an engine error is recorded as non-reproducible with a reason":
    let reg = registry()
    let spec = specOf(@["c_gt5"])
    var cfg = cfgFor("replay-err")
    cfg.workdir = getCurrentDir().parentDir / "escaped"
    let run = runEngine(translateIrSpec(spec, reg), cfg)
    check run.verdict == evError
    let rec = makeReplayRecord(TaskId("T-22"), spec, run, 0, cfg)
    check not rec.replayable
    check rec.replayBlocker.len > 0

  test "replay store round-trips a real record":
    let reg = registry()
    let spec = specOf(@["c_gt5"])
    let run = runEngine(translateIrSpec(spec, reg), cfgFor("replay-store"))
    let rec = makeReplayRecord(TaskId("T-23"), spec, run, 0,
                               cfgFor("replay-store"))
    var s = openReplayStore(freshLedgerPath("replay-real"))
    s.append(rec)
    var reopened = openReplayStore(s.path)
    check reopened.records.len == 1
    check reopened.records[0].verdict == "sat"
    check reopened.records[0].replayKey == rec.replayKey
    check reopened.records[0].tool.version == run.engineVersion
