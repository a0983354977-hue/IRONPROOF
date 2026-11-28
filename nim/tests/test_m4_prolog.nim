## M4.2 tests — the Prolog adapter boundary, executed for real.
##
## Part 1 exercises the REFUSAL path with a real process spawn attempt: a
## nonexistent executable must produce esSpawnFailed, an empty output digest, a
## ledger entry that cannot satisfy the verification gate, and a named gap.
##
## Part 2 (suite "m4.2 forward derivation") runs the POSITIVE path when a real
## Prolog is found (PATH or a well-known install prefix): real forward
## derivation, closed-world UNSAT, a caught error term, a timeout and the
## evidence chain. Nothing here is stubbed either way.
##
## Run from the `nim/` directory:
##   ../nim-toolchain/nim-2.2.12/bin/nim.exe c -r tests/test_m4_prolog.nim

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

let root = getCurrentDir() / "out" / "m4p"

proc prov(): Provenance = Provenance(source: "test:m4p", version: SchemaV1)

proc spec(): IrSpec =
  result = newIrSpec("IR-M4P", """{"op":"derive"}""", prov())
  result.inputs = @["x:Int"]
  result.outputs = @["y:Int"]
  result.requirementIds = @[RequirementId("REQ-2")]

proc freshLedger(tag: string): Ledger =
  createDir(root)
  let p = root / (tag & ".jsonl")
  if fileExists(p): removeFile(p)
  let a = p & ".anchor"
  if fileExists(a): removeFile(a)
  openLedger(p)

suite "m4.2 host probe":

  test "the probe reports a real search list, not an assumption":
    createDir(root)
    let p = probeProlog(root, root / "probe")
    for name in CandidateExes:
      check p.searched.contains(name)
    check p.searched.len >= CandidateExes.len
    if p.found:
      check p.exe.len > 0
      check prologBlocker(p) == ""
    else:
      check p.exe == ""
      check prologBlocker(p).startsWith(PrologGapId)
      check prologBlocker(p).contains("swipl")

suite "m4.2 program contract":

  test "a well-formed program is accepted with a stable digest":
    let a = buildProgram("p1", @["parent(tom, bob).",
                                 "ancestor(X, Y) :- parent(X, Y)."],
                         "ancestor(tom, X)")
    let b = buildProgram("p1", @["parent(tom, bob).",
                                 "ancestor(X, Y) :- parent(X, Y)."],
                         "ancestor(tom, X)")
    check a.ok
    check a.refusals.len == 0
    check a.digest == b.digest
    check prologSource(a).contains("ancestor(X, Y) :- parent(X, Y).")

  test "an unterminated clause is refused":
    let p = buildProgram("p1", @["parent(tom, bob)"], "parent(tom, X)")
    check not p.ok
    check p.refusals[0].startsWith("clause-missing-terminator")

  test "a query with a trailing dot is refused (swipl -g would fail)":
    let p = buildProgram("p1", @["parent(tom, bob)."], "parent(tom, X).")
    check not p.ok
    check "query-must-not-end-with-dot" in p.refusals

  test "an empty program or query is refused":
    check not buildProgram("p1", @[], "true").ok
    check not buildProgram("p1", @["p(a)."], "  ").ok
    check not buildProgram(" ", @["p(a)."], "p(X)").ok

  test "different queries produce different input digests":
    let a = buildProgram("p1", @["p(a)."], "p(X)")
    let b = buildProgram("p1", @["p(a)."], "p(Y)")
    check a.digest != b.digest

suite "m4.2 execution boundary (no engine -> no verdict)":

  test "a refused program is never run":
    let p = buildProgram("p1", @["p(a)"], "p(X)")
    expectRaises(SchemaViolation) do:
      discard runProlog(p, PrologConfig(runId: RunId("run-refused"),
                                        fsRoot: root, workdir: root / "refused",
                                        exe: "definitely-no-prolog-9999",
                                        timeoutMs: 3_000))

  test "a missing executable yields esSpawnFailed, never a fabricated answer":
    let p = buildProgram("p1", @["p(a)."], "p(X)")
    let run = runProlog(p, PrologConfig(runId: RunId("run-absent"),
                                        fsRoot: root, workdir: root / "absent",
                                        exe: "definitely-no-prolog-9999",
                                        timeoutMs: 3_000))
    check run.outcome.status == esSpawnFailed
    check run.verdict == evError
    check run.reason == "spawn_failed"
    check string(run.outputDigest) == ""
    check run.solutions.len == 0
    check run.inputDigest == p.digest

  test "the ledger records the failed attempt and no gate can pass on it":
    var l = freshLedger("prolog")
    let s = spec()
    let p = buildProgram("p1", @["p(a)."], "p(X)")
    let run = runProlog(p, PrologConfig(runId: RunId("run-absent2"),
                                        fsRoot: root, workdir: root / "absent2",
                                        exe: "definitely-no-prolog-9999",
                                        timeoutMs: 3_000))
    let e = recordPrologRun(l, TaskId("T-1"), s, run)
    check e.status == esSpawnFailed
    check e.verdict == "error"
    check e.kind == "engine.prolog"
    check e.outputDigest == Digest("")
    check "GAP-109:prolog-unavailable" in e.gaps
    check l.verify() == 1
    let subject = evidenceSubject(TaskId("T-1"), s)
    check not l.canMarkVerified(subject)
    check not l.canMarkVerifiedFor(subject, p.digest, evSat)
    check not prologGatePasses(l, subject, p.digest)

  test "an unavailable probe names the gap and every candidate searched":
    let probe = probeProlog(root, root / "probe2")
    if not probe.found:
      let b = prologBlocker(probe)
      check b.contains(PrologGapId)
      for name in CandidateExes:
        check b.contains(name)

suite "m4.2 forward derivation (real engine)":
  ## These run the POSITIVE path against a real Prolog found by the adapter's
  ## own probe (PATH or a well-known install prefix). If no engine is present
  ## the suite degrades to asserting the honest gap — never a fabricated pass.

  let probe = probeProlog(root, root / "probe-pos")

  if probe.found:

    test "ancestor(tom, X) derives every solution with its binding":
      let p = buildProgram("anc",
        @["parent(tom, bob).", "parent(tom, ann).", "parent(bob, carl).",
          "ancestor(X, Y) :- parent(X, Y).",
          "ancestor(X, Y) :- parent(X, Z), ancestor(Z, Y)."],
        "ancestor(tom, X)")
      check p.ok
      let run = runProlog(p, PrologConfig(runId: RunId("pos-anc"),
                                          fsRoot: root, workdir: root / "pos-anc",
                                          exe: probe.exe, timeoutMs: 8_000))
      check run.outcome.status == esCompleted
      check run.verdict == evSat
      check run.reason == "solutions"
      check run.solutions.len == 3
      var xs: seq[string]
      for s in run.solutions:
        for (k, v) in s:
          if k == "X": xs.add v
      check xs == @["bob", "ann", "carl"]
      check string(run.outputDigest).len == 64

    test "a ground goal true/false is SAT / closed-world UNSAT":
      let yes = buildProgram("g-yes", @["parent(tom, bob)."], "parent(tom, bob)")
      let ry = runProlog(yes, PrologConfig(runId: RunId("pos-g-yes"),
                                          fsRoot: root, workdir: root / "pos-g-yes",
                                          exe: probe.exe, timeoutMs: 8_000))
      check ry.verdict == evSat
      let no = buildProgram("g-no", @["parent(tom, bob)."], "parent(tom, ann)")
      let rn = runProlog(no, PrologConfig(runId: RunId("pos-g-no"),
                                          fsRoot: root, workdir: root / "pos-g-no",
                                          exe: probe.exe, timeoutMs: 8_000))
      check rn.verdict == evUnsat
      check rn.reason == "no_solution_closed_world"
      check rn.solutions.len == 0

    test "an undefined predicate is an ERROR, never a silent no-solution":
      let p = buildProgram("err", @["p(a)."], "nope(X)")
      let run = runProlog(p, PrologConfig(runId: RunId("pos-err"),
                                          fsRoot: root, workdir: root / "pos-err",
                                          exe: probe.exe, timeoutMs: 8_000))
      check run.outcome.status == esCompleted
      check run.verdict == evError
      check run.reason.startsWith("prolog_error:")
      check run.reason.contains("existence_error")

    test "a diverging goal is UNKNOWN by timeout, never a pass":
      let p = buildProgram("spin", @["spin :- repeat, fail."], "spin")
      let run = runProlog(p, PrologConfig(runId: RunId("pos-timeout"),
                                          fsRoot: root, workdir: root / "pos-timeout",
                                          exe: probe.exe, timeoutMs: 1_500))
      check run.outcome.status in {esTimeout, esKilled}
      check run.verdict == evUnknown
      check run.verdict != evSat

    test "a real derivation is recorded and satisfies the SAT gate":
      var l = freshLedger("prolog-pos")
      let s = spec()
      let p = buildProgram("anc2",
        @["parent(tom, bob).", "ancestor(X, Y) :- parent(X, Y)."],
        "ancestor(tom, X)")
      let run = runProlog(p, PrologConfig(runId: RunId("pos-led"),
                                          fsRoot: root, workdir: root / "pos-led",
                                          exe: probe.exe, timeoutMs: 8_000))
      check run.verdict == evSat
      let e = recordPrologRun(l, TaskId("T-P"), s, run)
      check e.status == esCompleted
      check e.verdict == "sat"
      check e.kind == "engine.prolog"
      check "sat-is-not-correctness-proof" in e.gaps
      check l.verify() == 1
      let subject = evidenceSubject(TaskId("T-P"), s)
      check prologGatePasses(l, subject, p.digest)
      # Evidence binds the exact program digest: a different input must not pass.
      check not prologGatePasses(l, subject, Digest("deadbeef"))

  else:

    test "no engine present: the gap is named, nothing is fabricated":
      check prologBlocker(probe).startsWith(PrologGapId)
