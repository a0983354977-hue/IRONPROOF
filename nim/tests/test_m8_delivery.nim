## M8 tests — delivery key reproducibility, report gates, ledger gap sync,
## and a real quota boundary.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m8_delivery.nim

import std/[os, osproc, strutils, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

let root = getCurrentDir() / "out" / "m8"

## Host-specific interpreter + env allowlist (Windows ships `python` and needs
## the SystemRoot machinery; POSIX ships `python3` and needs HOME/LANG).
const pyExe =
  when defined(windows): "python" else: "python3"
const hostAllowEnv =
  when defined(windows):
    @["PATH", "SystemRoot", "WINDIR"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

proc gap107(): GapEntry =
  GapEntry(id: "GAP-107", stage: "M8",
           description: "peak memory is trend data, not containment proof",
           impact: "quota claims", trigger: "any mem containment claim",
           decision: "accept_risk", blocksVerification: false,
           reevaluateWhen: "kernel-level accounting available")

proc passMatrix(req: string): VerificationMatrix =
  VerificationMatrix(requirementId: req,
    checks: @[Check(checkId: req & "-c1", kind: ckProperty,
                    status: csPass, evidenceSeq: 3)])

proc mapping(): seq[SpecMapping] =
  @[SpecMapping(requirementId: "REQ-1", irSpecNodeIds: @["ir-1"],
                checks: @["REQ-1-c1"])]

const sampleFiles = [("src/a.nim", "echo one\n"), ("src/b.nim", "echo two\n")]

proc report(files: seq[(string, string)],
            extra: seq[UnverifiedItem] = @[],
            lims: seq[string] = @["posix execution path not verified"],
            build: BuildInfo = BuildInfo(command: "nim c -d:release",
                                         reproducible: true),
            gaps: seq[GapEntry] = @[]): DeliveryReport =
  assembleDelivery(deliverFiles(files), mapping(), @[passMatrix("REQ-1")],
    @[], @[("nim", "2.2.12"), ("z3", "5.1.0.0")],
    EnvFingerprint(os: "windows", sandboxId: "job-object",
                   quotas: @[("mem_bytes", 83_886_080'i64)]),
    build, extra, (if gaps.len > 0: gaps else: @[gap107()]), lims)

suite "m8 delivery key and reproducibility (G8.1)":

  test "the same inputs produce the same delivery key and digest":
    let a = report(@sampleFiles)
    let b = report(@sampleFiles)
    check a.deliveryKey == b.deliveryKey
    check string(a.deliveryKey).len == 64
    check reportDigest(a) == reportDigest(b)
    check a.code.len == 2
    check string(a.code[0].digest).len == 64

  test "a single changed byte changes the key":
    var changed = @sampleFiles
    changed[1] = ("src/b.nim", "echo two!\n")
    let a = report(@sampleFiles)
    let b = report(changed)
    check a.deliveryKey != b.deliveryKey
    check a.code[1].digest != b.code[1].digest

  test "a clean report has no integrity problems":
    check checkReport(report(@sampleFiles)).len == 0

  test "a non-reproducible build must explain the difference":
    let bare = BuildInfo(command: "nim c", reproducible: false)
    let problems = checkReport(report(@sampleFiles, build = bare))
    check "non-reproducible-build-unexplained" in problems
    let explained = BuildInfo(command: "nim c", reproducible: false,
                              diffExplained: "timestamps embedded in the binary")
    check "non-reproducible-build-unexplained" notin
          checkReport(report(@sampleFiles, build = explained))

suite "m8 report gates (G8.5/G8.6)":

  test "a PASS without evidence is refused by the report generator":
    var bad = report(@sampleFiles)
    bad.verification = @[VerificationMatrix(requirementId: "REQ-1",
      checks: @[Check(checkId: "x", kind: ckProperty, status: csPass,
                      evidenceSeq: -1)])]
    expectRaises(SchemaViolation) do:
      discard checkReport(bad)

  test "an unverified item must name a registered gap":
    let problems = checkReport(report(@sampleFiles,
      extra = @[UnverifiedItem(item: "macOS run", reason: "no host",
                               gapId: "GAP-999")]))
    check "unverified-unknown-gap:macOS run:GAP-999" in problems

  test "a blocking gap must be disclosed as unverified":
    var blocking = gap107()
    blocking.id = "GAP-120"
    blocking.blocksVerification = true
    let problems = checkReport(report(@sampleFiles, gaps = @[blocking]))
    check "blocking-gap-not-disclosed:GAP-120" in problems
    let disclosed = report(@sampleFiles,
      extra = @[UnverifiedItem(item: "quota containment", reason: "GAP-120",
                               gapId: "GAP-120")],
      gaps = @[blocking])
    check "blocking-gap-not-disclosed:GAP-120" notin checkReport(disclosed)

  test "a gap without a re-evaluation condition is refused":
    var bad = gap107()
    bad.reevaluateWhen = " "
    let problems = checkReport(report(@sampleFiles, gaps = @[bad]))
    check "gap-reevaluate-empty:GAP-107" in problems

  test "an absolute no-bug claim fails the honesty gate":
    let problems = checkReport(report(@sampleFiles, lims = @["絕對無 Bug"]))
    check problems.len == 1
    check problems[0].startsWith("absolute-correctness-claim")

  test "an English bug-free claim also fails":
    let problems = checkReport(report(@sampleFiles,
      lims = @["the build is bug-free"]))
    check problems[0].startsWith("absolute-correctness-claim")

  test "placeholder limitations are refused":
    let problems = checkReport(report(@sampleFiles, lims = @["無"]))
    check "known-limitation-placeholder:無" in problems

  test "an empty limitation list is itself a claim of none":
    let problems = checkReport(report(@sampleFiles, lims = @[]))
    check "known-limitations-empty (an empty list is a claim of none)" in problems

suite "m8 ledger gap sync (G8.5)":

  test "a ledger gap absent from the report is drift":
    createDir(root)
    let p = root / "sync.jsonl"
    if fileExists(p): removeFile(p)
    let a = p & ".anchor"
    if fileExists(a): removeFile(a)
    var l = openLedger(p)
    discard l.append(runId = RunId("run-m8"), subject = "task:T-1",
      kind = "test", status = esUnverified, tool = "unit", toolVersion = "1",
      envFingerprint = Digest("env"), inputDigest = Digest("in"),
      outputDigest = Digest("out"), gaps = @["unverified-quota:mem_bytes"])
    let silent = report(@sampleFiles)
    let problems = checkLedgerSync(silent, l)
    check problems == @["ledger-gap-not-in-report:unverified-quota:mem_bytes"]
    let disclosed = report(@sampleFiles,
      extra = @[UnverifiedItem(item: "mem quota accounting",
                               reason: "unverified-quota:mem_bytes",
                               gapId: "GAP-107")])
    check checkLedgerSync(disclosed, l).len == 0

proc buildOnce(nimExe, src, dest: string): int =
  var args = @["c", "-d:release", "--hints:off", "--warnings:off",
               "--nimcache:" & (dest.parentDir / "nimcache")]
  when defined(windows):
    ## MinGW's PE header carries a link timestamp; pin it out of the header.
    args.add "--passL:-Wl,--no-insert-timestamp"
  args.add "-o:" & dest
  args.add src
  let p = startProcess(nimExe, workingDir = getCurrentDir(),
    args = args, options = {poUsePath, poStdErrToStdOut})
  result = p.waitForExit()
  p.close()

const nimBin =
  when defined(windows): "nim.exe" else: "nim"
const nimVerDir =
  when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
const reproExe =
  when defined(windows): "repro.exe" else: "repro"

suite "m8 binary reproducibility (G8.1, real compiler)":
  ## Measured per host: two `nim c -d:release` builds of the same source must
  ## be byte-identical under the recipe below. On Windows the PE header
  ## timestamp must be suppressed (`-Wl,--no-insert-timestamp`); the ELF path
  ## is timestamp-free by default. This locks the recipe for THIS host's
  ## linker; it does not claim cross-linker identity.
  test "two builds with the pinned recipe are byte-identical":
    let binDir = root / "bin"
    createDir(binDir)
    let src = binDir / "repro.nim"
    writeFile(src, "echo \"prometheus-repro\"\n")
    let exe = binDir / reproExe
    let nimExe = getCurrentDir().parentDir / "nim-toolchain" /
                 nimVerDir / "bin" / nimBin
    check fileExists(nimExe)
    let rc1 = buildOnce(nimExe, src, exe)
    check rc1 == 0
    let d1 = sha256Hex(readFile(exe))
    sleep(1_100)                      # cross a timestamp tick on purpose
    let rc2 = buildOnce(nimExe, src, exe)
    check rc2 == 0
    let d2 = sha256Hex(readFile(exe))
    check d1 == d2
    check readFile(exe).len > 0
    echo "REPRO-HASH[", hostOS, "]: ", d1

suite "m8 quota boundary (G8.2, real process)":
  ## The executor kills a real child at the wall-clock boundary; the outcome
  ## is an explicit timeout, never a silent success.
  test "a real timeout is reported as esTimeout with a reason":
    createDir(root)
    let spec = ExecSpec(runId: RunId("quota-timeout"),
      argv: @[pyExe, "-c", "import time; time.sleep(5)"],
      workdir: root / "quota", fsRoot: root, timeoutMs: 300,
      envAllowlist: hostAllowEnv,
      maxOutputBytes: 4096)
    let o = runControlled(spec)
    check o.status == esTimeout
    check o.termReason.contains("timeout")
    check o.exitCode != 0
