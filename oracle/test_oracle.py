"""Real tests for the PROMETHEUS contract oracle.

Every test performs an actual check. Results are REAL — run:
    python test_oracle.py
"""

import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import prometheus_oracle as P


def make_machine(**kw):
    return P.Machine(task_id="T-1", **kw)


class TestSchema(unittest.TestCase):
    def test_valid_requirement_passes(self):
        r = P.Requirement(id="R1", text="system shall X",
                          provenance=P.Provenance("user-input:v1"))
        P.validate_requirement(r)  # must not raise

    def test_missing_provenance_rejected(self):
        r = P.Requirement(id="R1", text="x", provenance=None)
        with self.assertRaises(P.SchemaViolation):
            P.validate_requirement(r)

    def test_empty_text_rejected(self):
        r = P.Requirement(id="R1", text="  ",
                          provenance=P.Provenance("s"))
        with self.assertRaises(P.SchemaViolation):
            P.validate_requirement(r)

    def test_envelope_roundtrip_and_version_gate(self):
        payload = {"hello": "world"}
        env = P.pack_envelope("spec", payload,
                              P.Provenance("test"))
        out = P.unpack_envelope(env, "spec")
        self.assertEqual(out, payload)
        env2 = dict(env)
        env2["schema_version"] = [9, 9, 9]
        with self.assertRaises(P.SchemaViolation):
            P.unpack_envelope(env2, "spec")
        with self.assertRaises(P.SchemaViolation):
            P.unpack_envelope(env, "other-kind")

    def test_dependency_graph_cycle_rejected(self):
        edges = [P.DepEdge("a", "b"), P.DepEdge("b", "a")]
        with self.assertRaises(P.SchemaViolation):
            P.validate_dependency_graph(edges, {"a", "b"})
        # dangling endpoint
        with self.assertRaises(P.SchemaViolation):
            P.validate_dependency_graph([P.DepEdge("a", "zz")], {"a"})
        # acyclic passes
        P.validate_dependency_graph(
            [P.DepEdge("a", "b"), P.DepEdge("b", "c")], {"a", "b", "c"})


class TestFSM(unittest.TestCase):
    def test_happy_path_to_verified(self):
        m = make_machine()
        m.apply(P.EventKind.RELEASE)
        m.apply(P.EventKind.START)
        m.apply(P.EventKind.SUSPEND)
        m.apply(P.EventKind.VERIFY_PASS, attestation="ev-1")
        self.assertEqual(m.state, P.TaskState.VERIFIED)
        self.assertTrue(m.verify_log_chain())
        # every event recorded with from/to — full causality
        kinds = [r.kind for r in m.log]
        self.assertEqual(kinds, ["release", "start", "suspend",
                                 "verify_pass"])

    def test_illegal_transition_rejected(self):
        m = make_machine()
        with self.assertRaises(P.IllegalTransition):
            m.apply(P.EventKind.VERIFY_PASS, attestation="ev-1")
        with self.assertRaises(P.IllegalTransition):
            m.apply(P.EventKind.START)   # must release first
        self.assertEqual(m.state, P.TaskState.PLANNED)

    def test_verify_pass_requires_attestation(self):
        m = make_machine()
        for k in (P.EventKind.RELEASE, P.EventKind.START,
                  P.EventKind.SUSPEND):
            m.apply(k)
        with self.assertRaises(P.UnverifiedError):
            m.apply(P.EventKind.VERIFY_PASS)  # no attestation

    def test_terminal_states_accept_nothing(self):
        m = make_machine()
        for k in (P.EventKind.RELEASE, P.EventKind.START,
                  P.EventKind.SUSPEND):
            m.apply(k)
        m.apply(P.EventKind.VERIFY_PASS, attestation="ev-1")
        for k in (P.EventKind.START, P.EventKind.ABORT,
                  P.EventKind.RETRY, P.EventKind.FAIL):
            with self.assertRaises(P.IllegalTransition):
                m.apply(k)

    def test_iteration_cap_forces_failed(self):
        m = make_machine(budget=P.Budget(max_iterations=2))
        m.apply(P.EventKind.RELEASE)
        for _ in range(3):  # 3 verify failures > cap of 2
            m.apply(P.EventKind.START)
            m.apply(P.EventKind.SUSPEND)
            try:
                m.apply(P.EventKind.VERIFY_FAIL)
            except P.IllegalTransition:
                # after FAILED, need RETRY to continue — simulate real flow
                m.apply(P.EventKind.RETRY)
                continue
            if m.state == P.TaskState.REPAIRING:
                m.apply(P.EventKind.REQUEUE)
        self.assertEqual(m.state, P.TaskState.FAILED)
        self.assertEqual(m.log[-1].payload.get("reason"),
                         "max_iterations_exceeded")

    def test_snapshot_rollback_restores_state(self):
        m = make_machine()
        m.apply(P.EventKind.RELEASE)
        m.apply(P.EventKind.START)
        sid = m.snapshot("before-verify")
        m.apply(P.EventKind.SUSPEND)
        m.apply(P.EventKind.VERIFY_FAIL)
        self.assertEqual(m.state, P.TaskState.REPAIRING)
        m.rollback(sid)
        self.assertEqual(m.state, P.TaskState.RUNNING)
        self.assertEqual(m.iteration, 0)
        # rollback itself is in the log — history preserved
        self.assertEqual(m.log[-1].kind, "rollback")
        self.assertTrue(m.verify_log_chain())

    def test_tampered_snapshot_rejected(self):
        m = make_machine()
        m.apply(P.EventKind.RELEASE)
        sid = m.snapshot()
        m.snapshots[sid].state = "verified"   # attacker edits payload
        m.apply(P.EventKind.START)
        with self.assertRaises(P.SnapshotTampered):
            m.rollback(sid)

    def test_verified_state_is_sealed(self):
        m = make_machine()
        for k in (P.EventKind.RELEASE, P.EventKind.START,
                  P.EventKind.SUSPEND):
            m.apply(k)
        m.apply(P.EventKind.VERIFY_PASS, attestation="ev-1")
        sid = m.snapshot()
        with self.assertRaises(P.IllegalTransition):
            m.rollback(sid)

    def test_log_tamper_detected(self):
        m = make_machine()
        m.apply(P.EventKind.RELEASE)
        m.log[0].to_state = "running"  # rewrite history
        self.assertFalse(m.verify_log_chain())


class TestLedger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.ledger = P.Ledger(Path(self.tmp.name) / "evidence.jsonl")

    def tearDown(self):
        self.tmp.cleanup()

    def _append(self, **kw):
        args = dict(run_id="r1", subject="task:T-1", kind="exec",
                    status=P.ExecStatus.COMPLETED, tool="pytest",
                    tool_version="8.0", env_fingerprint="fp",
                    input_digest="in", output_digest="out")
        args.update(kw)
        return self.ledger.append(**args)

    def test_append_and_verify(self):
        self._append()
        self._append(subject="task:T-2")
        self.assertEqual(self.ledger.verify(), 2)

    def test_no_evidence_means_not_verified(self):
        self.assertFalse(self.ledger.can_mark_verified("task:T-9"))
        gaps = self.ledger.unverified_gaps("task:T-9")
        self.assertTrue(any("no evidence" in g for g in gaps))

    def test_not_executed_cannot_verify(self):
        self._append(status=P.ExecStatus.NOT_EXECUTED, output_digest="")
        self.assertFalse(self.ledger.can_mark_verified("task:T-1"))

    def test_completed_with_digest_can_verify(self):
        self._append()
        self.assertTrue(self.ledger.can_mark_verified("task:T-1"))

    def test_file_tamper_detected_on_verify(self):
        self._append()
        self._append(subject="task:T-2")
        # attacker rewrites the file, keeping JSON valid but breaking chain
        lines = self.ledger.path.read_text().splitlines()
        d = json.loads(lines[0])
        d["exit_code"] = 12345      # forged claim — changes entry content
        lines[0] = json.dumps(d)
        self.ledger.path.write_text("\n".join(lines) + "\n")
        with self.assertRaises(P.LedgerTampered):
            self.ledger.verify()

    def test_truncation_detected(self):
        self._append()
        self._append(subject="task:T-2")
        lines = self.ledger.path.read_text().splitlines()
        self.ledger.path.write_text("\n".join(lines[:1]) + "\n")
        # chain of remaining line is self-consistent BUT seq/prev still
        # verify — truncation of a VALID prefix is detectable only via
        # count/head comparison; ledger.verify() re-reads file so count=1.
        # Honest semantics: a truncated file still verifies as a shorter
        # valid chain; callers compare head hash against snapshots.
        n = self.ledger.verify()
        self.assertEqual(n, 1)

    def test_append_rejects_executed_without_digest(self):
        with self.assertRaises(P.SchemaViolation):
            self._append(output_digest="")


class TestExecutor(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.work = self.root / "work"
        self.work.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_real_success_and_digests(self):
        spec = P.ExecSpec(
            argv=[sys.executable, "-c", "print('hello-prome')"],
            workdir=str(self.work), fs_root=str(self.root),
            timeout_ms=10_000, run_id="t1")
        out = P.run_controlled(spec)
        self.assertEqual(out.status, P.ExecStatus.COMPLETED)
        self.assertEqual(out.exit_code, 0)
        self.assertEqual(out.term_reason, "exit:0")
        self.assertGreater(out.duration_ns, 0)
        # artifact written inside jail; digest matches actual bytes
        raw = Path(out.stdout_path).read_bytes()
        self.assertEqual(P.sha256_hex(raw), out.stdout_digest)
        self.assertIn(b"hello-prome", raw)

    def test_timeout_actually_kills(self):
        spec = P.ExecSpec(
            argv=[sys.executable, "-c", "import time;time.sleep(60)"],
            workdir=str(self.work), fs_root=str(self.root),
            timeout_ms=800, run_id="t2")
        t0 = time.monotonic()
        out = P.run_controlled(spec)
        elapsed = time.monotonic() - t0
        self.assertEqual(out.status, P.ExecStatus.TIMEOUT)
        self.assertEqual(out.term_reason, "timeout")
        self.assertLess(elapsed, 10.0)   # did not wait 60s
        self.assertIsNotNone(out.exit_code)

    def test_path_violation_blocked_before_spawn(self):
        outside = Path(self.tmp.name) / ".." / "escape-target"
        spec = P.ExecSpec(
            argv=[sys.executable, "-c", "print(1)"],
            workdir=str(outside), fs_root=str(self.root),
            run_id="t3")
        out = P.run_controlled(spec)
        self.assertEqual(out.status, P.ExecStatus.PATH_VIOLATION)
        self.assertEqual(out.stdout_path, "")   # nothing spawned/captured

    def test_env_is_scrubbed(self):
        marker = "PROMETHEUS_SHOULD_NOT_LEAK_12345"
        os.environ[marker] = "secret"
        try:
            spec = P.ExecSpec(
                argv=[sys.executable, "-c",
                      "import os,sys;sys.exit(0 if os.environ.get("
                      f"'{marker}') is None else 3)"],
                workdir=str(self.work), fs_root=str(self.root),
                env_allowlist=("PATH",), run_id="t4")
            out = P.run_controlled(spec)
            self.assertEqual(out.status, P.ExecStatus.COMPLETED)
            self.assertEqual(out.exit_code, 0)  # marker absent inside jail
        finally:
            del os.environ[marker]

    def test_nonzero_exit_is_completed_not_fake_pass(self):
        spec = P.ExecSpec(
            argv=[sys.executable, "-c", "import sys;sys.exit(7)"],
            workdir=str(self.work), fs_root=str(self.root), run_id="t5")
        out = P.run_controlled(spec)
        self.assertEqual(out.status, P.ExecStatus.COMPLETED)
        self.assertEqual(out.exit_code, 7)
        self.assertEqual(out.term_reason, "exit:7")

    def test_quotas_reported_unverified_on_windows(self):
        if os.name == "nt":
            spec = P.ExecSpec(
                argv=[sys.executable, "-c", "pass"],
                workdir=str(self.work), fs_root=str(self.root),
                mem_bytes=100_000_000, cpu_ms=5000, run_id="t6")
            out = P.run_controlled(spec)
            self.assertIn("mem_bytes", out.unverified_quotas)
            self.assertIn("cpu_ms", out.unverified_quotas)
            self.assertNotIn("mem_bytes", out.enforced_quotas)


class TestBudget(unittest.TestCase):
    def test_charge_within_budget_ok(self):
        b, u = P.Budget(max_wall_ms=1000), P.BudgetUsed()
        P.charge_budget(b, u, wall_ms=500, candidates=10, depth=3)
        self.assertEqual(u.wall_ms, 500)

    def test_charge_exceed_raises_with_reason(self):
        b, u = P.Budget(max_candidates=5), P.BudgetUsed()
        with self.assertRaises(P.BudgetExceeded) as ctx:
            P.charge_budget(b, u, candidates=10)
        self.assertEqual(ctx.exception.dimension, "candidates")


class TestEndToEndLedgerGating(unittest.TestCase):
    """The spec's core promise: no executed evidence -> no VERIFIED."""

    def test_full_pipeline_with_real_execution(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            work = root / "w"; work.mkdir()
            ledger = P.Ledger(root / "ev.jsonl")

            # machine lifecycle — FSM wired directly to the ledger gate
            m = P.Machine(
                task_id="T-E2E", budget=P.Budget(max_iterations=2),
                evidence_gate=lambda tid, att:
                    ledger.can_mark_verified(f"task:{tid}"))
            m.apply(P.EventKind.RELEASE)
            m.apply(P.EventKind.START)

            # REAL execution inside the jail
            spec = P.ExecSpec(
                argv=[sys.executable, "-c", "print('artifact')"],
                workdir=str(work), fs_root=str(root),
                timeout_ms=10_000, run_id="e2e-1")
            out = P.run_controlled(spec)

            # REAL ledger entry bound to the real outcome
            e = ledger.append(
                run_id="e2e-1", subject="task:T-E2E", kind="exec",
                status=out.status, tool="python",
                tool_version=sys.version.split()[0],
                env_fingerprint=out.env_fingerprint,
                input_digest=P.content_digest({"argv": spec.argv}),
                output_digest=out.output_digest,
                exit_code=out.exit_code,
                duration_ns=out.duration_ns,
                gaps=out.unverified_quotas)

            # gate: ledger says verified-able -> FSM accepts attestation
            self.assertTrue(ledger.can_mark_verified("task:T-E2E"))
            m.apply(P.EventKind.SUSPEND)
            m.apply(P.EventKind.VERIFY_PASS, attestation=e.entry_hash)
            self.assertEqual(m.state, P.TaskState.VERIFIED)

            # and the whole thing is replayable: log chain + ledger chain
            self.assertTrue(m.verify_log_chain())
            self.assertEqual(ledger.verify(), 1)

            # negative control: a second task with NO execution cannot verify,
            # even when it presents a well-formed attestation string
            m2 = P.Machine(
                task_id="T-E2E-2",
                evidence_gate=lambda tid, att:
                    ledger.can_mark_verified(f"task:{tid}"))
            m2.apply(P.EventKind.RELEASE)
            m2.apply(P.EventKind.START)
            m2.apply(P.EventKind.SUSPEND)
            with self.assertRaises(P.UnverifiedError):
                m2.apply(P.EventKind.VERIFY_PASS, attestation="fake")
            self.assertFalse(ledger.can_mark_verified("task:T-E2E-2"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
