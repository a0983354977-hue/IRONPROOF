## Phase 2.5 / Goal 4 — adversarial tests: no state split, no silent ledger
## repair, rollback that is idempotent, and restore that converges.
##
## These go past the friendly corpora: random event storms against the FSM,
## a byte-by-byte truncation sweep of a real ledger file, repeated rollback to
## the same snapshot, and repeated restore of a dirtied tree.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m9_chaos.nim

import std/[os, strutils, tables, unittest]
import ../src/prometheus/prometheus

type
  Rng = object
    s: uint64

proc next(r: var Rng): uint64 =
  r.s = r.s * 6364136223846793005'u64 + 1442695040888963407'u64 + 1'u64
  r.s

proc pick(r: var Rng, n: int): int = int(next(r) mod uint64(n))

let root = getCurrentDir() / "out" / "m9"

## The storm deliberately excludes ABORT: an ABORT drawn at random terminates a
## walk after a single transition, which caps the exercise depth. ABORT is
## still covered — every non-terminal machine is aborted explicitly at the end
## of its walk, and the sealed/terminal guards are asserted there.
const ChaosEvents = [ekRelease, ekStart, ekSuspend, ekVerifyPass,
                     ekVerifyFail, ekRequeue, ekBlock, ekUnblock, ekFail,
                     ekRetry, ekRollback]

suite "m9 chaos: random event storms never split state from log":

  test "200 random event sequences keep the log chain and state in sync":
    var rng = Rng(s: 20261126'u64)
    var transitions = 0
    for i in 0 ..< 200:
      var m = newMachine(TaskId("T-" & $i), Budget(maxIterations: 2))
      var snaps: seq[SnapshotId] = @[]
      for step in 0 ..< 12:
        let e = ChaosEvents[rng.pick(ChaosEvents.len)]
        try:
          case e
          of ekRollback:
            if snaps.len == 0:
              snaps.add m.snapshot("chaos")
            else:
              m.rollback(snaps[rng.pick(snaps.len)])
          of ekVerifyPass:
            discard m.apply(e, attestation = "evidence:chaos")
          else:
            discard m.apply(e)
          inc transitions
        except IllegalTransition:
          discard
        except UnverifiedError:
          discard
        except BudgetExceeded:
          discard
        except SnapshotNotFound:
          discard
        check m.verifyLogChain()
        if m.log.len > 0:
          # zero state split: the machine state IS the log's last target
          check m.state == m.log[^1].toState
        if m.state.isSealed:
          # sealed means sealed: a rollback must be refused
          var raised = false
          try:
            if snaps.len > 0: m.rollback(snaps[0])
          except IllegalTransition:
            raised = true
          check raised
          break
      if not m.state.isTerminal:
        m.abort("chaos-end")
      check m.state.isTerminal
      check m.verifyLogChain()
    check transitions > 400   # the storm really executed deep walks

  test "rollback to the same snapshot three times is idempotent":
    var m = newMachine(TaskId("T-RB"), Budget(maxIterations: 4))
    discard m.apply(ekRelease)
    discard m.apply(ekStart)
    let sid = m.snapshot("before-work")
    discard m.apply(ekSuspend)
    discard m.apply(ekVerifyFail)
    check m.state == tsRepairing
    let lenBefore = m.log.len
    for i in 0 ..< 3:
      m.rollback(sid)
      check m.state == tsRunning
      check m.iteration == 0
      check m.log[^1].kind == ekRollback
      check m.verifyLogChain()
    check m.log.len == lenBefore + 3

suite "m9 chaos: byte-level ledger truncation sweep":

  test "every cut is either a hard refusal or a verified record-boundary prefix":
    createDir(root)
    let path = root / "chaos.jsonl"
    if fileExists(path): removeFile(path)
    if fileExists(path & ".anchor"): removeFile(path & ".anchor")
    var l = openLedger(path)
    for i in 0 ..< 5:
      discard l.append(
        runId = RunId("chaos-" & $i), subject = "task:T-1",
        kind = "test.chaos", status = esCompleted, tool = "chaos",
        toolVersion = "1", envFingerprint = Digest(""),
        inputDigest = Digest(sha256Hex("in")),
        outputDigest = Digest(sha256Hex("out" & $i)), exitCode = 0)
    check l.verify() == 5
    let full = readFile(path)
    let anchorData = readFile(path & ".anchor")
    let cutPath = root / "cut.jsonl"
    var refused = 0
    var boundary = 0
    for cut in 0 .. full.len:
      # A cut that keeps every record byte lands on a record boundary: the
      # prefix is whole `{...}\n` records, optionally minus the final `\n`.
      # Cutting right before or right after a `\n` loses no record content.
      let atBoundary = cut == 0 or cut == full.len or
                       full[cut - 1] == '\n' or full[cut] == '\n'
      writeFile(cutPath, full[0 ..< cut])
      writeFile(cutPath & ".anchor", anchorData)
      var tl = Ledger(path: cutPath)
      if atBoundary:
        inc boundary
        check tl.verify() <= 5
        # whole records only: the anchor agrees, or is visibly ahead
        if tl.entries.len == 5: check tl.checkAnchor() == asOk
        else: check tl.checkAnchor() == asTruncated
      else:
        # any cut through a record's bytes must be a hard refusal
        var loaded = true
        try:
          discard tl.verify()
        except LedgerTampered:
          loaded = false
          inc refused
        check not loaded
    check refused > 0
    check boundary > 0
    # every cut point is classified exactly once
    check refused + boundary == full.len + 1

  test "a mid-record cut is always a hard refusal, never a short truth":
    let path = root / "chaos.jsonl"
    let full = readFile(path)
    let cutPath = root / "cut-mid.jsonl"
    var midCuts = 0
    for cut in 1 ..< full.len:
      if full[cut - 1] == '\n': continue      # boundary: after a record
      if full[cut] == '\n': continue          # boundary: before the trailing LF
      writeFile(cutPath, full[0 ..< cut])
      writeFile(cutPath & ".anchor", readFile(path & ".anchor"))
      var tl = Ledger(path: cutPath)
      var raised = false
      try:
        discard tl.verify()
      except LedgerTampered:
        raised = true
      check raised
      inc midCuts
    check midCuts > 0

suite "m9 chaos: restore converges on the snapshot digest":

  test "three dirtied restores all land on the same tree digest":
    let fixture = getCurrentDir() / "fixtures" / "repair_repo"
    let live = root / "live"
    if dirExists(live): removeDir(live)
    let snap = snapshotRepo(fixture, root / "snapstore")
    restoreSnapshot(snap, live)
    check treeDigest(live) == snap.digest
    for i in 0 ..< 3:
      writeFile(live / "src" / "calc.nim", "proc clampAdd*(a, b, limit: int): int =\n  " & $i & "\n")
      writeFile(live / "stray.txt", "leftover " & $i)
      restoreSnapshot(snap, live)
      check treeDigest(live) == snap.digest
      check not fileExists(live / "stray.txt")

## ---------------------------------------------------------------------------
## Phase 2.5 / Goal 4 — adversarial extensions past the friendly corpora.
## Host-specific interpreter + env allowlist for the real killed writer
## (Windows `python` + SystemRoot, POSIX `python3` + HOME/LANG).
## ---------------------------------------------------------------------------

const hostOS =
  when defined(windows): "windows" else: "linux"
const pyExe =
  when defined(windows): "python" else: "python3"
const hostAllowEnv =
  when defined(windows):
    @["PATH", "SystemRoot", "WINDIR"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

proc buildKillPool(dir: string, n: int): string =
  ## Build a pool of REAL committed ledger records plus the matching head
  ## anchors, straight out of the live ledger. The child replays this pool
  ## over the exact on-disk protocol (record bytes, then LF, then anchor) and
  ## is killed at a random deadline. This is a GENUINE random kill over the
  ## real append protocol, not a pre-baked torn template (GAP-114).
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  let src = dir / "src.jsonl"
  var l = openLedger(src)
  for k in 0 ..< n:
    discard l.append(runId = RunId("pool"), subject = "task:P" & $k,
      kind = "test.kill", status = esCompleted, tool = "pool",
      toolVersion = "1", envFingerprint = Digest("env"),
      inputDigest = Digest(sha256Hex("in" & $k)),
      outputDigest = Digest(sha256Hex("out" & $k)), exitCode = 0)
    let all = readFile(src)
    let lines = all[0 ..< all.len - 1].split('\n')
    writeFile(dir / ("line" & $k & ".txt"), lines[k])
    copyFile(src & ".anchor", dir / ("anchor" & $k & ".txt"))
  dir

proc seedEmptyLedger(path: string) =
  ## A verified empty ledger with a count-0 anchor: a kill before the first
  ## committed record is a legal, recoverable state, not a missing file.
  if fileExists(path): removeFile(path)
  if fileExists(path & ".anchor"): removeFile(path & ".anchor")
  var l = openLedger(path)
  l.writeAnchor()

suite "m9 chaos: random kill injection (GAP-114)":

  test "100 kills at random deadlines are always honestly recoverable":
    createDir(root)
    let n = 16
    let pool = buildKillPool(root / "killpool", n)
    let script =
      "import sys, time\n" &
      "pool, target, n = sys.argv[1], sys.argv[2], int(sys.argv[3])\n" &
      "for k in range(n):\n" &
      "    b = open(pool + '/line' + str(k) + '.txt', 'rb').read()\n" &
      "    a = open(pool + '/anchor' + str(k) + '.txt', 'rb').read()\n" &
      "    f = open(target, 'ab'); f.write(b); f.close()\n" &
      "    time.sleep(0.002)\n" &
      "    f = open(target, 'ab'); f.write(b'\\n'); f.close()\n" &
      "    f = open(target + '.anchor', 'wb'); f.write(a); f.close()\n" &
      "    time.sleep(0.006)\n" &
      "time.sleep(10)\n"
    var rng = Rng(s: 20261127'u64)
    var killed = 0
    var clean = 0
    var stale = 0
    var torn = 0
    var mismatch = 0
    var blocked = 0
    var totalCommitted = 0
    for i in 0 ..< 100:
      let target = root / ("kill-" & $i & ".jsonl")
      seedEmptyLedger(target)
      let wdir = root / ("kill-" & $i)
      createDir(wdir)
      # iteration 0 gets a generous deadline so it surely commits records;
      # the rest are killed at a random point inside the append protocol.
      let deadline = if i == 0: 900 else: 60 + rng.pick(300)
      let spec = ExecSpec(runId: RunId("kill-" & $i),
        argv: @[pyExe, "-c", script, pool, target, $n], workdir: wdir,
        fsRoot: root, timeoutMs: deadline,
        envAllowlist: hostAllowEnv, maxOutputBytes: 4096)
      let o = runControlled(spec)
      check o.status == esTimeout          # the writer really died mid-flight
      inc killed
      let r = recoverLedger(target)
      check r.status in {rsClean, rsTornTailRepaired, rsAnchorStaleRepaired,
                         rsAnchorMismatch, rsBlocked}
      # The one impossible outcome: committed bytes silently accepted as
      # intact when they are not. Interior corruption must never be repaired.
      check not (r.status == rsBlocked and r.detail.contains("interior"))
      totalCommitted += r.committedEntries
      case r.status
      of rsClean: inc clean
      of rsTornTailRepaired: inc torn
      of rsAnchorStaleRepaired: inc stale
      of rsAnchorMismatch: inc mismatch
      of rsBlocked: inc blocked
      # whatever the kill hit, the recovered file must be internally consistent
      if r.status in {rsClean, rsTornTailRepaired, rsAnchorStaleRepaired}:
        var re = openLedger(target)
        check re.verify() == r.committedEntries
        check re.checkAnchor() == asOk
      elif r.status == rsAnchorMismatch:
        var re = openLedger(target)
        check re.verify() == r.committedEntries
        check re.checkAnchor() in {asTruncated, asForeign}
    check killed == 100
    check totalCommitted > 0               # real bytes were really committed
    echo "KILL-INJECT[", hostOS, "]: kills=", killed, " clean=", clean,
         " stale=", stale, " torn=", torn, " mismatch=", mismatch,
         " blocked=", blocked, " committed=", totalCommitted

suite "m9 chaos: scheduler keeps zero state split under interruption":

  test "a mid-flight failure aborts exactly the dependents, never a sibling":
    let edges = @[
      DepEdge(src: TaskId("a"), dst: TaskId("b"), kind: dkData),
      DepEdge(src: TaskId("a"), dst: TaskId("c"), kind: dkData),
      DepEdge(src: TaskId("b"), dst: TaskId("d"), kind: dkControl),
      DepEdge(src: TaskId("c"), dst: TaskId("d"), kind: dkControl)]
    var s = newScheduler(edges)
    for id in ["a", "b", "c", "d"]:
      s.addTask(newMachine(TaskId(id)))
    s.validateGraph(@["a", "b", "c", "d"])
    s.releaseReady()
    check s.machines["a"].state == tsReady
    check s.machines["b"].state == tsPlanned
    discard s.machines["a"].apply(ekStart)
    discard s.machines["a"].apply(ekSuspend)
    discard s.machines["a"].apply(ekVerifyPass, attestation = "evidence:a")
    s.onTerminal(TaskId("a"), true)
    check s.machines["b"].state == tsReady
    check s.machines["c"].state == tsReady
    check s.machines["d"].state == tsPlanned
    # b flies then dies mid-verify
    discard s.machines["b"].apply(ekStart)
    discard s.machines["b"].apply(ekSuspend)
    discard s.machines["b"].apply(ekVerifyFail)
    discard s.machines["b"].apply(ekFail)
    s.onTerminal(TaskId("b"), false)
    check s.machines["b"].state == tsFailed
    check s.machines["d"].state == tsAborted     # the dependent cascades
    check s.wasInvalidated(TaskId("d"))
    check s.machines["c"].state == tsReady       # the sibling survives
    check not s.wasInvalidated(TaskId("c"))

  test "200 random event storms never split a dependency from its deps":
    let ids = ["a", "b", "c", "d"]
    let edges = @[
      DepEdge(src: TaskId("a"), dst: TaskId("b"), kind: dkData),
      DepEdge(src: TaskId("a"), dst: TaskId("c"), kind: dkData),
      DepEdge(src: TaskId("b"), dst: TaskId("d"), kind: dkControl),
      DepEdge(src: TaskId("c"), dst: TaskId("d"), kind: dkControl)]
    var rng = Rng(s: 20261128'u64)
    var ops = 0
    var verifications = 0
    var invalidations = 0
    for round in 0 ..< 200:
      var s = newScheduler(edges)
      for id in ids:
        s.addTask(newMachine(TaskId(id), Budget(maxIterations: 3)))
      s.releaseReady()
      var snaps = initTable[string, seq[SnapshotId]]()
      for step in 0 ..< 30:
        let id = ids[rng.pick(ids.len)]
        if s.machines[id].state.isTerminal: continue
        let before = s.machines[id].state
        try:
          # ekFail is included so the failure cascade (a real dependency
          # invalidation) is exercised, not just the happy transitions.
          case rng.pick(7)
          of 0: discard s.machines[id].apply(ekStart)
          of 1: discard s.machines[id].apply(ekSuspend)
          of 2:
            discard s.machines[id].apply(ekVerifyPass,
                                          attestation = "evidence:m9")
          of 3: discard s.machines[id].apply(ekVerifyFail)
          of 4: discard s.machines[id].apply(ekFail)
          of 5:
            snaps.mgetOrPut(id, @[]).add s.machines[id].snapshot("s" & $step)
            discard s.machines[id].apply(ekSuspend)
          else:
            let ls = snaps.getOrDefault(id)
            if ls.len > 0: s.machines[id].rollback(ls[rng.pick(ls.len)])
          inc ops
        except IllegalTransition: discard
        except UnverifiedError: discard
        except BudgetExceeded: discard
        except SnapshotNotFound: discard
        let after = s.machines[id].state
        if after != before:
          if after == tsVerified:
            s.onTerminal(TaskId(id), true)
            inc verifications
          elif after in {tsFailed, tsAborted}:
            # tsFailed is NOT terminal in the FSM (it can ekRetry), but for
            # scheduling it is a failed outcome: the orchestrator must tell
            # the scheduler so the failure cascade runs (see test_prometheus
            # "upstream failure cascades").
            s.onTerminal(TaskId(id), false)
        # ---- the zero-state-split invariants, checked after EVERY step ----
        for t in ids:
          let st = s.machines[t].state
          # S1/S3: a verified or in-flight task has every predecessor verified
          if st in {tsReady, tsRunning, tsVerifying, tsRepairing, tsVerified}:
            check s.allPredsVerified(TaskId(t))
          # S2: an invalidated task is always terminal (never "dead but flying")
          if s.wasInvalidated(TaskId(t)):
            check s.machines[t].state.isTerminal
          # S4: the per-task event chain never breaks
          check s.machines[t].verifyLogChain()
      for inv in s.invalidations: inc invalidations
    check ops > 0
    check verifications > 0
    check invalidations > 0

suite "m9 chaos: the ledger stays exact under hostile input":

  test "hostile payloads round-trip byte-exact and keep the chain valid":
    createDir(root)
    let p = root / "hostile.jsonl"
    if fileExists(p): removeFile(p)
    if fileExists(p & ".anchor"): removeFile(p & ".anchor")
    var l = openLedger(p)
    let subjects = @[
      "task:newline\ninjected",
      "task:quote\"brace{\"a\":1}",
      "task:utf8-漢字-é-✓",
      "task:tab\tand trailing spaces   ",
      "task:long-" & "x".repeat(5000)]
    for s in subjects:
      discard l.append(runId = RunId("h"), subject = s, kind = "test.hostile",
        status = esCompleted, tool = "h", toolVersion = "1",
        envFingerprint = Digest("env"), inputDigest = Digest(sha256Hex(s)),
        outputDigest = Digest(sha256Hex("out" & s)), exitCode = 0)
    check l.verify() == subjects.len
    var re = openLedger(p)
    check re.verify() == subjects.len
    for i, s in subjects:
      check re.entries[i].subject == s      # byte-exact, no escaping loss
    check re.checkAnchor() == asOk

  test "an executed entry with no output digest is refused before any write":
    createDir(root)
    let p = root / "refuse.jsonl"
    if fileExists(p): removeFile(p)
    if fileExists(p & ".anchor"): removeFile(p & ".anchor")
    var l = openLedger(p)
    discard l.append(runId = RunId("h"), subject = "task:ok", kind = "test",
      status = esCompleted, tool = "h", toolVersion = "1",
      envFingerprint = Digest("env"), inputDigest = Digest("in"),
      outputDigest = Digest(sha256Hex("out")), exitCode = 0)
    let before = readFile(p)
    var raised = false
    try:
      discard l.append(runId = RunId("h"), subject = "task:bad", kind = "test",
        status = esCompleted, tool = "h", toolVersion = "1",
        envFingerprint = Digest("env"), inputDigest = Digest("in"),
        outputDigest = Digest(""), exitCode = 0)
    except SchemaViolation:
      raised = true
    check raised
    check readFile(p) == before            # the refusal wrote nothing
    var re = openLedger(p)
    check re.verify() == 1

  test "swapping two committed records is a hard tamper, not a renumbering":
    createDir(root)
    let p = root / "reorder.jsonl"
    if fileExists(p): removeFile(p)
    if fileExists(p & ".anchor"): removeFile(p & ".anchor")
    var l = openLedger(p)
    for k in 0 ..< 3:
      discard l.append(runId = RunId("h"), subject = "task:R" & $k,
        kind = "test.reorder", status = esCompleted, tool = "h",
        toolVersion = "1", envFingerprint = Digest("env"),
        inputDigest = Digest(sha256Hex("in" & $k)),
        outputDigest = Digest(sha256Hex("out" & $k)), exitCode = 0)
    var lines: seq[string]
    for ln in readFile(p).splitLines():
      if ln.strip().len > 0: lines.add ln
    writeFile(p, lines[1] & "\n" & lines[0] & "\n" & lines[2] & "\n")
    var raised = false
    try:
      var t = Ledger(path: p)
      discard t.verify()
    except LedgerTampered:
      raised = true
    check raised
