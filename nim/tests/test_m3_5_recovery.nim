## M3.5 tests — crash recovery: torn tail, anchor authority, snapshot resume,
## and a really killed writer process.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m3_5_recovery.nim

import std/[json, os, strutils, unittest]
import ../src/prometheus/prometheus

let root = getCurrentDir() / "out" / "m35"

## Host-specific interpreter + env allowlist for the "really killed writer"
## child (Windows `python` + SystemRoot, POSIX `python3` + HOME/LANG).
const pyExe =
  when defined(windows): "python" else: "python3"
const hostAllowEnv =
  when defined(windows):
    @["PATH", "SystemRoot", "WINDIR"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

proc fresh(tag: string): string =
  createDir(root)
  result = root / (tag & ".jsonl")
  if fileExists(result): removeFile(result)
  let a = result & ".anchor"
  if fileExists(a): removeFile(a)

proc appendOne(l: var Ledger, subject: string) =
  discard l.append(runId = RunId("run-m35"), subject = subject, kind = "test",
    status = esCompleted, tool = "unit", toolVersion = "1",
    envFingerprint = Digest("env"), inputDigest = Digest("in"),
    outputDigest = Digest("out"), exitCode = 0)

proc truncateToLines(path: string, keep: int) =
  var lines: seq[string]
  for ln in readFile(path).splitLines():
    if ln.strip().len > 0: lines.add ln
  var kept = ""
  for i in 0 ..< keep: kept.add lines[i] & "\n"
  writeFile(path, kept)

suite "m3.5 ledger recovery":

  test "a clean ledger recovers as clean":
    let p = fresh("clean")
    var l = openLedger(p)
    appendOne(l, "task:C1")
    appendOne(l, "task:C2")
    let r = recoverLedger(p)
    check r.status == rsClean
    check r.committedEntries == 2
    check r.discardedBytes == 0

  test "a torn last line is discarded when the anchor agrees":
    let p = fresh("torn")
    var l = openLedger(p)
    appendOne(l, "task:T1")
    appendOne(l, "task:T2")
    let clean = readFile(p)
    writeFile(p, clean & "{\"seq\":2,\"run_id\":")
    let r = recoverLedger(p)
    check r.status == rsTornTailRepaired
    check r.committedEntries == 2
    check r.discardedBytes == "{\"seq\":2,\"run_id\":".len
    check r.anchor == asOk
    var reopened = openLedger(p)
    check reopened.verify() == 2
    check readFile(p) == clean

  test "a tail loss beyond the anchor is reported and NOT repaired":
    let p = fresh("short")
    var l = openLedger(p)
    appendOne(l, "task:S1")
    appendOne(l, "task:S2")
    appendOne(l, "task:S3")
    truncateToLines(p, 2)
    let before = readFile(p)
    let r = recoverLedger(p)
    check r.status == rsAnchorMismatch
    check r.committedEntries == 2
    check readFile(p) == before        # untouched: no guessing
    var reopened = openLedger(p)
    check reopened.checkAnchor() == asTruncated

  test "a stale anchor is advanced, not treated as corruption":
    let p = fresh("stale")
    var l = openLedger(p)
    appendOne(l, "task:A1")
    let oldAnchor = readFile(p & ".anchor")
    appendOne(l, "task:A2")
    writeFile(p & ".anchor", oldAnchor)
    let r = recoverLedger(p)
    check r.status == rsAnchorStaleRepaired
    check r.committedEntries == 2
    check r.anchor == asOk
    var reopened = openLedger(p)
    check reopened.verify() == 2

  test "torn tail with a disagreeing anchor blocks instead of truncating":
    let p = fresh("torn-mismatch")
    var l = openLedger(p)
    appendOne(l, "task:M1")
    appendOne(l, "task:M2")
    appendOne(l, "task:M3")
    var lines: seq[string]
    for ln in readFile(p).splitLines():
      if ln.strip().len > 0: lines.add ln
    writeFile(p, lines[0] & "\n" & "{\"seq\":1")
    let before = readFile(p)
    let r = recoverLedger(p)
    check r.status == rsAnchorMismatch
    check r.committedEntries == 1
    check readFile(p) == before
    check r.detail.contains("anchor count 3")

suite "m3.5 snapshot resume":

  test "snapshots round-trip and resume the freshest state":
    var m = newMachine(TaskId("T-9"))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    let s1 = m.snapshot("pre-verify")
    discard m.apply(ekSuspend)
    let s2 = m.snapshot("in-verify")
    check string(s1) != string(s2)

    let path = root / "snapshots.jsonl"
    if fileExists(path): removeFile(path)
    m.saveSnapshots(path)
    let snaps = loadSnapshots(path)
    check snaps.len == 2

    var resumed = newMachine(TaskId("T-9"))
    let used = resumed.resumeFrom(snaps)
    check string(used.snapshotId) == string(s2)
    check resumed.state == tsVerifying
    check resumed.log.len == 1
    check resumed.log[^1].kind == ekRollback
    check resumed.verifyLogChain()

  test "a tampered snapshot is refused":
    var m = newMachine(TaskId("T-8"))
    discard m.apply(ekRelease)
    discard m.snapshot("only")
    let path = root / "snapshots-tamper.jsonl"
    if fileExists(path): removeFile(path)
    m.saveSnapshots(path)
    writeFile(path, readFile(path).replace("\"iteration\":0", "\"iteration\":7"))
    var raised = false
    try:
      discard loadSnapshots(path)
    except SnapshotTampered:
      raised = true
    check raised

suite "m3.5 recovery after a really killed writer (G8.3 preview)":

  test "a process killed mid-flight leaves a recoverable ledger":
    # Template: two committed entries plus a torn third line, with an anchor
    # that says exactly 2. A real child process copies it into place and is
    # killed at the wall-clock boundary by the executor.
    let src = fresh("kill-src")
    var l = openLedger(src)
    appendOne(l, "task:K1")
    appendOne(l, "task:K2")
    let clean = readFile(src)
    let tmpl = root / "kill-template.jsonl"
    writeFile(tmpl, clean & "{\"seq\":2,\"run_")
    let anchorSrc = root / "kill-anchor.json"
    copyFile(src & ".anchor", anchorSrc)

    let target = root / "killed.jsonl"
    let targetAnchor = target & ".anchor"
    if fileExists(target): removeFile(target)
    if fileExists(targetAnchor): removeFile(targetAnchor)
    createDir(root / "child")

    let script = "import shutil,time;" &
      "shutil.copy(r'" & tmpl & "',r'" & target & "');" &
      "shutil.copy(r'" & anchorSrc & "',r'" & targetAnchor & "');" &
      "time.sleep(30)"
    let spec = ExecSpec(runId: RunId("kill-child"),
      argv: @[pyExe, "-c", script], workdir: root / "child",
      fsRoot: root, timeoutMs: 1_500,
      envAllowlist: hostAllowEnv,
      maxOutputBytes: 4096)
    let o = runControlled(spec)
    check o.status == esTimeout          # the writer really died
    check fileExists(target)

    let r = recoverLedger(target)
    check r.status == rsTornTailRepaired
    check r.committedEntries == 2
    check r.discardedBytes > 0
    var reopened = openLedger(target)
    check reopened.verify() == 2
    check reopened.checkAnchor() == asOk
    check readFile(target) == clean
