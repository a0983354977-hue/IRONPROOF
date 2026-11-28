## M13 tests — admission wired into the controlled-execution entry and the
## synthesis/execution boundary (Phase 3 · Step 4).
##
## Counter-example driven: every guarantee below is proven by the failure case
## it must refuse — an unissued or mis-bound ticket must DENY before anything is
## created or run. The ledger is a REAL hash-chained ledger on disk, the sandbox
## uses the REAL toolchain (no mock, no stub).
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m13_admission.nim
##
##   E1  runAdmitted refuses an unissued ticket and creates no workdir/process
##   E2  runAdmitted refuses a ticket bound to a different spec revision
##   E3  a ticket issued for an ALLOWED gate admits and the process really runs
##   S1  the admitted compileAndTest refuses with no ticket, materialising nothing
##   S2  a properly issued ticket lets the admitted sandbox compile and pass

import std/[os, strutils, tables, unittest]
import ../src/prometheus/prometheus

template expectRaises(T: typedesc, body: untyped) =
  block:
    var raised = false
    try:
      body
    except T:
      raised = true
    check raised

## Host-specific real toolchain (mirrors test_m6_exec / test_prometheus).
const nimBin = when defined(windows): "nim.exe" else: "nim"
const nimVerDir = when defined(windows): "nim-2.2.12" else: "nim-2.2.12-linux"
const pyExe = when defined(windows): "python" else: "python3"
let nimExe = getCurrentDir() / ".." / "nim-toolchain" / nimVerDir /
             "bin" / nimBin

const allowEnv =
  when defined(windows):
    @["PATH", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP",
      "COMSPEC", "PATHEXT", "NUMBER_OF_PROCESSORS", "USERPROFILE",
      "LOCALAPPDATA"]
  else:
    @["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME"]

let root = getCurrentDir() / "out" / "m13"

## Recursive wipe so a re-run (incl. the Win/Linux shared directory) cannot
## make "nothing was written" pass spuriously on a leftover tree.
proc wipeDir(dir: string) =
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    case kind
    of pcFile, pcLinkToFile: removeFile(path)
    of pcDir: wipeDir(path)
    of pcLinkToDir: discard
  removeDir(dir)

# ---------------------------------------------------------------------------
# Fixtures — a real ledger + a clean, admit-able spec
# ---------------------------------------------------------------------------

proc prov(): Provenance = Provenance(source: "test:m13", version: SchemaV1)

proc mkC(id, expr: string, strength = csHard): Constraint =
  Constraint(id: id, expr: expr, strength: strength, provenance: prov())

proc registry(): Table[string, Constraint] =
  result = initTable[string, Constraint]()
  result["c1"] = mkC("c1", "(>= x 0)")
  result["c2"] = mkC("c2", "(<= x 10)")

proc cleanSpec(id = "IR-M13"): IrSpec =
  result = newIrSpec(id, """{"op":"gate"}""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["r:Int"]
  result.hardConstraints = @["c1"]
  result.requirementIds = @[RequirementId("REQ-1")]

proc satClaim(subject: string, dig: Digest, engine = "z3"): ReasoningClaim =
  ReasoningClaim(engine: engine, subject: subject, inputDigest: dig,
                 verdict: evSat)

proc freshLedger(tag: string): Ledger =
  let p = root / (tag & ".ledger.jsonl")
  if fileExists(p): removeFile(p)
  if fileExists(p & ".anchor"): removeFile(p & ".anchor")
  openLedger(p)

proc addSat(l: var Ledger, subject: string, dig: Digest, engine = "z3"): int =
  let e = l.append(
    runId = RunId("run-z3"), subject = subject, kind = "engine." & engine,
    status = esCompleted, tool = engine, toolVersion = "test",
    envFingerprint = Digest(""), inputDigest = dig,
    outputDigest = Digest(sha256Hex("""{"verdict":"sat"}""")), verdict = "sat")
  e.seq

const DigHex = "1111111111111111111111111111111111111111111111111111111111111111"

proc admittedTicket(l: var Ledger, spec: IrSpec): GateTicket =
  ## A ticket that a REAL allowed gate issues for exactly this spec revision.
  let dig = Digest(DigHex)
  discard l.addSat("task:T-1", dig)
  let g = admit(spec, registry(), @[], l, @[satClaim("task:T-1", dig)])
  doAssert g.decision == gdAllowed, "fixture gate must allow, got: " &
    g.blockReasons().join("; ")
  issueTicket(spec, g)

proc execSpec(tag: string, ws: string): ExecSpec =
  ExecSpec(runId: RunId("m13-" & tag),
           argv: @[pyExe, "-c", "print('m13-admitted')"],
           workdir: ws, fsRoot: root, timeoutMs: 15_000, envAllowlist: allowEnv)

proc unitOf(id: string, nodes, cons: seq[string], requires: seq[Expr],
            params: seq[(string, string)] = @[("x", "int")]): SynthUnit =
  SynthUnit(unitId: id, irSpecNodeIds: nodes, constraints: cons,
            params: params, requires: requires)

proc sampleUnits(): seq[SynthUnit] =
  @[unitOf("alpha", @["ir-1"], @["c-upper"],
           @[binE("<=", varE("x"), intE(200))]),
    unitOf("beta", @["ir-2"], @["c-lower"],
           @[binE(">=", varE("x"), intE(5))])]

proc cfg(tag: string): SandboxConfig =
  SandboxConfig(runId: RunId("sbx-" & tag), root: root / tag,
                nimExe: nimExe, pythonExe: pyExe,
                compileTimeoutMs: 180_000, runTimeoutMs: 30_000)

# ---------------------------------------------------------------------------
# E1–E3  the controlled-execution entry
# ---------------------------------------------------------------------------

suite "m13 runAdmitted — no ticket, no process":

  test "an unissued ticket is refused and no workdir is ever created":
    echo "M13-EXEC-DENY"
    let ws = root / "deny-exec"
    wipeDir(ws)
    let spec = execSpec("deny-exec", ws)
    expectRaises AdmissionDenied:
      discard runAdmitted(spec, GateTicket(), cleanSpec())
    check not dirExists(ws)

  test "a ticket bound to a different spec revision is refused":
    echo "M13-EXEC-MISBIND"
    var l = freshLedger("exec-misbind")
    let sp = cleanSpec("IR-M13-A")
    let ticket = admittedTicket(l, sp)
    let other = cleanSpec("IR-M13-B")            # a DIFFERENT revision
    check specDigestOf(other) != specDigestOf(sp)
    let ws = root / "misbind-exec"
    wipeDir(ws)
    let spec = execSpec("misbind-exec", ws)
    expectRaises AdmissionDenied:
      discard runAdmitted(spec, ticket, other)
    check not dirExists(ws)

  test "an issued ticket admits and the process really runs":
    echo "M13-EXEC-OK"
    var l = freshLedger("exec-ok")
    let sp = cleanSpec("IR-M13-OK")
    let ticket = admittedTicket(l, sp)
    let ws = root / "ok-exec"
    let spec = execSpec("ok-exec", ws)
    let o = runAdmitted(spec, ticket, sp)
    check o.status == esCompleted
    check o.exitCode == 0
    check fileExists(o.stdoutPath)

# ---------------------------------------------------------------------------
# S1–S2  the synthesis / execution boundary
# ---------------------------------------------------------------------------

suite "m13 sandbox boundary — admission gates materialisation":

  test "the admitted compileAndTest refuses with no ticket, writing nothing":
    echo "M13-SBX-DENY"
    let units = sampleUnits()
    let a = synth(SynthRequest(specId: "IR-M13", target: stNim, units: units,
                               nodeBudget: 64))
    check a.outcome == soCandidate
    let c = cfg("sbx-deny")
    wipeDir(c.root)
    expectRaises AdmissionDenied:
      discard compileAndTest(a, units, c, GateTicket(), cleanSpec())
    check not dirExists(c.root)

  test "an issued ticket lets the admitted sandbox compile and pass":
    echo "M13-SBX-OK"
    let units = sampleUnits()
    let a = synth(SynthRequest(specId: "IR-M13", target: stNim, units: units,
                               nodeBudget: 64))
    var l = freshLedger("sbx-ok")
    let sp = cleanSpec("IR-M13-SBX")
    let ticket = admittedTicket(l, sp)
    let r = compileAndTest(a, units, cfg("sbx-ok"), ticket, sp)
    check r.outcome == sboPassed
    check r.accepted
    check r.steps.len == 2
    check r.casesPassed == r.casesRun
    check acceptedFiles(a, r).len == a.files.len
