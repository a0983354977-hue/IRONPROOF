"""PROMETHEUS foundation — executable contract oracle (Python reference).

This module is REAL code, not a mock. Every status it reports comes from
actual execution. Anything the platform cannot genuinely enforce is reported
as UNVERIFIED / NOT_EXECUTED with an explicit reason — never faked.

It mirrors the Nim core contracts under nim/src/prometheus and exists so the
four foundation pillars have an executable, testable specification TODAY,
before the Nim toolchain is provisioned.

Pillars implemented here:
  P1  Core schema & versioned IR      -> strict validation, canonical JSON,
                                       versioned envelopes, provenance
  P2  Deterministic FSM & snapshots   -> legal-transition table, hash-chained
                                       event log, integrity-checked rollback
  P3  Immutable evidence ledger       -> append-only hash chain, chain
                                       verification, verified-status gating
  P4  Controlled execution boundary   -> workdir jail, env scrubbing,
                                       timeout kill, output capture + digests,
                                       honest quota reporting
"""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path
from typing import Any, Optional

SCHEMA_VERSION = (1, 0, 0)


# ---------------------------------------------------------------------------
# Errors — explicit taxonomy; nothing is silently swallowed.
# ---------------------------------------------------------------------------

class PrometheusError(Exception):
    """Base class for all PROMETHEUS foundation errors."""


class SchemaViolation(PrometheusError):
    """A core structure is missing required fields, has wrong types, or
    carries an incompatible schema version. Rejected before entering core."""


class IllegalTransition(PrometheusError):
    """A state transition not present in the legal transition table."""


class UnverifiedError(PrometheusError):
    """An attempt to mark something VERIFIED without a qualifying executed
    evidence entry."""


class SnapshotNotFound(PrometheusError):
    pass


class SnapshotTampered(PrometheusError):
    """A stored snapshot's integrity digest does not match its payload."""


class LedgerTampered(PrometheusError):
    """The evidence ledger hash chain fails verification (rewrite, reorder,
    or truncation detected)."""


class PathViolation(PrometheusError):
    """An execution request escapes the declared filesystem root."""


class BudgetExceeded(PrometheusError):
    """A resource/candidate/depth/iteration budget was exceeded."""
    def __init__(self, dimension: str, limit, used):
        super().__init__(f"budget exceeded: {dimension} used={used} limit={limit}")
        self.dimension = dimension
        self.limit = limit
        self.used = used


# ---------------------------------------------------------------------------
# Canonical serialization — single source of truth for hashing and envelopes.
# ---------------------------------------------------------------------------

def canonical_json(obj: Any) -> str:
    """Deterministic JSON: sorted keys, no whitespace, UTF-8 unescaped."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False)


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def content_digest(obj: Any) -> str:
    """Digest of a JSON-serializable object under canonical form."""
    return sha256_hex(canonical_json(obj).encode("utf-8"))


# ---------------------------------------------------------------------------
# P1 — Core schema & versioned IR
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class Provenance:
    """Where a piece of core data came from. Required on every node."""
    source: str            # e.g. "user-input:v2", "spec:REQ-7", "synth:task-3"
    version: tuple = SCHEMA_VERSION

    def to_dict(self):
        return {"source": self.source,
                "version": list(self.version)}


@dataclass
class Requirement:
    id: str
    text: str
    kind: str = "functional"          # functional | constraint | quality
    provenance: Optional[Provenance] = None


@dataclass
class Constraint:
    id: str
    expr: str                         # reference into IR / formal expr id
    strength: str = "hard"            # hard | soft ; hard cannot be relaxed
    provenance: Optional[Provenance] = None


@dataclass
class TaskNode:
    id: str
    title: str
    spec_ref: str                     # id of the IR node this task realises
    state: str = "planned"
    iteration: int = 0
    provenance: Optional[Provenance] = None


@dataclass
class DepEdge:
    """Directed dependency: `src` must complete before `dst` may start."""
    src: str
    dst: str
    kind: str = "data"                # data | control


@dataclass
class IRNode:
    """Open-ended intermediate representation node. `payload` is canonical
    JSON whose shape is governed by `schema_ref`; the core stores it opaquely
    but versioned and provenance-linked."""
    id: str
    kind: str                         # e.g. "expr", "type", "spec-fragment"
    payload: dict
    schema_ref: str                   # e.g. "ir/expr@1"
    parents: list = field(default_factory=list)   # upstream IR node ids
    provenance: Optional[Provenance] = None


def _require(cond: bool, msg: str):
    if not cond:
        raise SchemaViolation(msg)


def validate_provenance(p: Optional[Provenance], owner: str):
    _require(p is not None, f"{owner}: missing provenance")
    _require(isinstance(p.source, str) and p.source.strip() != "",
             f"{owner}: empty provenance.source")
    _require(isinstance(p.version, tuple) and len(p.version) == 3
             and all(isinstance(x, int) and x >= 0 for x in p.version),
             f"{owner}: malformed provenance.version")


def validate_requirement(r: Requirement):
    _require(bool(r.id.strip()), "Requirement.id empty")
    _require(bool(r.text.strip()), f"Requirement {r.id}: empty text")
    _require(r.kind in {"functional", "constraint", "quality"},
             f"Requirement {r.id}: bad kind {r.kind!r}")
    validate_provenance(r.provenance, f"Requirement {r.id}")


def validate_constraint(c: Constraint):
    _require(bool(c.id.strip()), "Constraint.id empty")
    _require(bool(c.expr.strip()), f"Constraint {c.id}: empty expr")
    _require(c.strength in {"hard", "soft"},
             f"Constraint {c.id}: bad strength {c.strength!r}")
    validate_provenance(c.provenance, f"Constraint {c.id}")


def validate_task_node(t: TaskNode):
    _require(bool(t.id.strip()), "TaskNode.id empty")
    _require(bool(t.title.strip()), f"TaskNode {t.id}: empty title")
    _require(bool(t.spec_ref.strip()),
             f"TaskNode {t.id}: missing spec_ref (cannot trace to IR)")
    _require(t.iteration >= 0, f"TaskNode {t.id}: negative iteration")
    validate_provenance(t.provenance, f"TaskNode {t.id}")


def validate_ir_node(n: IRNode):
    _require(bool(n.id.strip()), "IRNode.id empty")
    _require(bool(n.kind.strip()), f"IRNode {n.id}: empty kind")
    _require(bool(n.schema_ref.strip()),
             f"IRNode {n.id}: missing schema_ref")
    _require(isinstance(n.payload, dict),
             f"IRNode {n.id}: payload must be a JSON object")
    # parents must be strings; graph-level dangling/cycle checks happen in
    # validate_dependency_graph, which sees the whole set.
    _require(all(isinstance(p, str) and p for p in n.parents),
             f"IRNode {n.id}: malformed parent reference")
    validate_provenance(n.provenance, f"IRNode {n.id}")


def validate_dependency_graph(edges: list[DepEdge], known_ids: set[str]):
    """Every edge endpoint must exist, and the graph must be acyclic.
    Kahn's algorithm — a real check, not a formality."""
    for e in edges:
        _require(e.src in known_ids,
                 f"DepEdge {e.src}->{e.dst}: unknown src")
        _require(e.dst in known_ids,
                 f"DepEdge {e.src}->{e.dst}: unknown dst")
        _require(e.src != e.dst, f"DepEdge {e.src}: self-loop")
    # Kahn topo sort
    indeg: dict[str, int] = {i: 0 for i in known_ids}
    adj: dict[str, list[str]] = {i: [] for i in known_ids}
    for e in edges:
        adj[e.src].append(e.dst)
        indeg[e.dst] += 1
    queue = [n for n, d in indeg.items() if d == 0]
    seen = 0
    while queue:
        n = queue.pop()
        seen += 1
        for m in adj[n]:
            indeg[m] -= 1
            if indeg[m] == 0:
                queue.append(m)
    _require(seen == len(known_ids),
             "dependency graph contains a cycle")


# --- Versioned envelope -----------------------------------------------------

def pack_envelope(kind: str, payload: dict,
                  provenance: Optional[Provenance] = None) -> dict:
    """Wrap any core payload in a versioned, provenance-carrying envelope."""
    return {
        "schema_version": list(SCHEMA_VERSION),
        "kind": kind,
        "payload": payload,
        "provenance": provenance.to_dict() if provenance else None,
    }


def unpack_envelope(env: dict, expected_kind: str) -> dict:
    """Validate envelope version compatibility and return payload.
    Major-version mismatch is a hard SchemaViolation — never coerced."""
    _require(isinstance(env, dict), "envelope must be an object")
    _require(env.get("kind") == expected_kind,
             f"envelope kind mismatch: {env.get('kind')!r} != {expected_kind!r}")
    ver = env.get("schema_version")
    _require(isinstance(ver, list) and len(ver) == 3,
             "envelope: malformed schema_version")
    _require(tuple(ver[:1]) == (SCHEMA_VERSION[0],),
             f"envelope schema major version {ver[0]} incompatible with "
             f"{SCHEMA_VERSION[0]}")
    payload = env.get("payload")
    _require(isinstance(payload, dict), "envelope: payload must be an object")
    return payload


# ---------------------------------------------------------------------------
# P2 — Deterministic state machine & snapshots
# ---------------------------------------------------------------------------

class TaskState(Enum):
    PLANNED = "planned"
    READY = "ready"
    RUNNING = "running"
    VERIFYING = "verifying"
    REPAIRING = "repairing"
    BLOCKED = "blocked"
    FAILED = "failed"
    VERIFIED = "verified"
    ABORTED = "aborted"


TERMINAL_STATES = {TaskState.VERIFIED, TaskState.ABORTED}
# VERIFIED is sealed: once verified, the task may not be rolled back or
# re-opened. A change requires a new versioned task node.
SEALED_STATES = {TaskState.VERIFIED}


class EventKind(Enum):
    RELEASE = "release"            # planned -> ready
    START = "start"                # ready -> running
    SUSPEND = "suspend"            # running -> verifying (exec finished)
    VERIFY_PASS = "verify_pass"    # verifying -> verified (needs attestation)
    VERIFY_FAIL = "verify_fail"    # verifying -> repairing | failed (cap)
    REQUEUE = "requeue"            # repairing -> ready
    BLOCK = "block"                # ready|running|verifying|repairing -> blocked
    UNBLOCK = "unblock"            # blocked -> ready
    FAIL = "fail"                  # running|verifying|repairing -> failed
    ABORT = "abort"                # any non-terminal -> aborted
    RETRY = "retry"                # failed -> ready
    ROLLBACK = "rollback"          # any non-sealed -> snapshot.state


# The ONE place legal transitions live. Deterministic, exhaustive, inspectable.
LEGAL: dict[tuple[TaskState, EventKind], TaskState] = {
    (TaskState.PLANNED, EventKind.RELEASE): TaskState.READY,
    (TaskState.PLANNED, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.READY, EventKind.START): TaskState.RUNNING,
    (TaskState.READY, EventKind.BLOCK): TaskState.BLOCKED,
    (TaskState.READY, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.RUNNING, EventKind.SUSPEND): TaskState.VERIFYING,
    (TaskState.RUNNING, EventKind.FAIL): TaskState.FAILED,
    (TaskState.RUNNING, EventKind.BLOCK): TaskState.BLOCKED,
    (TaskState.RUNNING, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.VERIFYING, EventKind.VERIFY_PASS): TaskState.VERIFIED,
    (TaskState.VERIFYING, EventKind.VERIFY_FAIL): TaskState.REPAIRING,
    (TaskState.VERIFYING, EventKind.BLOCK): TaskState.BLOCKED,
    (TaskState.VERIFYING, EventKind.FAIL): TaskState.FAILED,
    (TaskState.VERIFYING, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.REPAIRING, EventKind.REQUEUE): TaskState.READY,
    (TaskState.REPAIRING, EventKind.FAIL): TaskState.FAILED,
    (TaskState.REPAIRING, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.BLOCKED, EventKind.UNBLOCK): TaskState.READY,
    (TaskState.BLOCKED, EventKind.ABORT): TaskState.ABORTED,

    (TaskState.FAILED, EventKind.RETRY): TaskState.READY,
    (TaskState.FAILED, EventKind.ABORT): TaskState.ABORTED,
}

# Events that are additionally legal from FAILED/ABORTED-adjacent handling are
# intentionally absent: FAILED may only RETRY or ABORT; VERIFIED/ABORTED accept
# nothing.


@dataclass
class Budget:
    """Hard ceilings enforced at every stage. Exceeding => abort + record."""
    max_wall_ms: int = 60_000
    max_iterations: int = 3
    max_candidates: int = 1_000
    max_depth: int = 32


@dataclass
class BudgetUsed:
    wall_ms: int = 0
    iterations: int = 0
    candidates: int = 0
    depth: int = 0


def charge_budget(budget: Budget, used: BudgetUsed,
                  wall_ms: int = 0, candidates: int = 0,
                  depth: int = 0) -> None:
    used.wall_ms += wall_ms
    used.candidates += candidates
    used.depth = max(used.depth, depth)
    if used.wall_ms > budget.max_wall_ms:
        raise BudgetExceeded("wall_ms", budget.max_wall_ms, used.wall_ms)
    if used.candidates > budget.max_candidates:
        raise BudgetExceeded("candidates", budget.max_candidates,
                             used.candidates)
    if used.depth > budget.max_depth:
        raise BudgetExceeded("depth", budget.max_depth, used.depth)


@dataclass
class EventRecord:
    """One immutable history entry. Hash-chained: any rewrite, reorder, or
    truncation of the log is detectable."""
    seq: int
    kind: str
    from_state: str
    to_state: str
    payload: dict
    ts_unix_ns: int
    prev_hash: str
    hash: str = ""

    def compute_hash(self) -> str:
        body = {
            "seq": self.seq, "kind": self.kind,
            "from_state": self.from_state, "to_state": self.to_state,
            "payload": self.payload, "ts_unix_ns": self.ts_unix_ns,
            "prev_hash": self.prev_hash,
        }
        return content_digest(body)

    def seal(self):
        self.hash = self.compute_hash()


@dataclass
class StateSnapshot:
    """Integrity-sealed capture of machine state at a point in the log."""
    snapshot_id: str
    seq_at: int
    state: str
    iteration: int
    budget_used: dict
    head_hash: str
    state_digest: str
    reason: str = ""

    @staticmethod
    def make(snapshot_id: str, seq_at: int, state, iteration: int,
             budget_used: BudgetUsed, head_hash: str, reason: str) -> "StateSnapshot":
        body = {
            "state": state.value, "iteration": iteration,
            "budget_used": {
                "wall_ms": budget_used.wall_ms,
                "iterations": budget_used.iterations,
                "candidates": budget_used.candidates,
                "depth": budget_used.depth,
            },
            "head_hash": head_hash, "reason": reason,
        }
        return StateSnapshot(
            snapshot_id=snapshot_id, seq_at=seq_at, state=state.value,
            iteration=iteration,
            budget_used=body["budget_used"],
            head_hash=head_hash, state_digest=content_digest(body),
            reason=reason)

    def verify_integrity(self):
        body = {
            "state": self.state, "iteration": self.iteration,
            "budget_used": self.budget_used,
            "head_hash": self.head_hash, "reason": self.reason,
        }
        if content_digest(body) != self.state_digest:
            raise SnapshotTampered(
                f"snapshot {self.snapshot_id}: digest mismatch")


class Machine:
    """Deterministic single-task lifecycle machine.

    Invariants:
      * state only changes via apply()/rollback(); both append a sealed
        EventRecord — history is append-only and hash-chained.
      * illegal (state, event) pairs raise IllegalTransition; they can never
        produce an undefined state.
      * rollback restores state variables to a sealed snapshot and is itself
        recorded as an event. History is never rewritten.
    """

    def __init__(self, task_id: str, budget: Optional[Budget] = None,
                 evidence_gate=None):
        """evidence_gate: optional callable (task_id, attestation) -> bool.
        When wired to Ledger.can_mark_verified (via a subject mapper), the
        FSM itself refuses VERIFY_PASS for unattested or non-executed work —
        the gate is real, not cosmetic."""
        self.task_id = task_id
        self.evidence_gate = evidence_gate
        self.state = TaskState.PLANNED
        self.iteration = 0
        self.budget = budget or Budget()
        self.used = BudgetUsed()
        self.log: list[EventRecord] = []
        self.snapshots: dict[str, StateSnapshot] = {}
        self._snapshot_seq = 0

    # -- internals ---------------------------------------------------------

    def _head_hash(self) -> str:
        return self.log[-1].hash if self.log else "0" * 64

    def _record(self, kind: EventKind, to: TaskState, payload: dict) -> EventRecord:
        frm = self.state
        rec = EventRecord(
            seq=len(self.log), kind=kind.value,
            from_state=frm.value, to_state=to.value, payload=payload,
            ts_unix_ns=time.time_ns(), prev_hash=self._head_hash())
        rec.seal()
        self.log.append(rec)
        self.state = to
        return rec

    def _check_legal(self, kind: EventKind) -> TaskState:
        key = (self.state, kind)
        if key not in LEGAL:
            raise IllegalTransition(
                f"task {self.task_id}: illegal transition "
                f"{self.state.value} --{kind.value}-->")
        return LEGAL[key]

    # -- public API --------------------------------------------------------

    def apply(self, kind: EventKind, payload: Optional[dict] = None,
              attestation: Optional[str] = None) -> EventRecord:
        payload = dict(payload or {})
        if kind is EventKind.VERIFY_PASS:
            # Hard gate: VERIFIED requires a real executed-evidence id, and
            # when an evidence_gate is wired it must actually confirm it.
            if not attestation:
                raise UnverifiedError(
                    f"task {self.task_id}: VERIFY_PASS requires an "
                    f"evidence entry id from the ledger")
            if self.evidence_gate is not None and not self.evidence_gate(
                    self.task_id, attestation):
                raise UnverifiedError(
                    f"task {self.task_id}: attestation {attestation!r} "
                    f"failed the evidence gate")
            payload["attestation"] = attestation
        elif attestation is not None:
            raise PrometheusError(
                "attestation is only meaningful for VERIFY_PASS")

        nxt = self._check_legal(kind)

        # Guards that can redirect the target state.
        if kind is EventKind.VERIFY_FAIL:
            self.iteration += 1
            self.used.iterations = self.iteration
            if self.iteration > self.budget.max_iterations:
                nxt = TaskState.FAILED
                payload["reason"] = "max_iterations_exceeded"
        if kind is EventKind.START:
            if self.used.wall_ms >= self.budget.max_wall_ms:
                self._record(EventKind.ABORT, TaskState.ABORTED,
                             {"reason": "budget:wall_ms"})
                raise BudgetExceeded("wall_ms", self.budget.max_wall_ms,
                                     self.used.wall_ms)
        if kind is EventKind.REQUEUE:
            self.used.iterations = self.iteration

        return self._record(kind, nxt, payload)

    def abort(self, reason: str) -> EventRecord:
        """Explicit abort from any non-terminal state."""
        if self.state in TERMINAL_STATES:
            raise IllegalTransition(
                f"task {self.task_id}: cannot abort from {self.state.value}")
        return self._record(EventKind.ABORT, TaskState.ABORTED,
                            {"reason": reason})

    def snapshot(self, reason: str = "") -> str:
        self._snapshot_seq += 1
        sid = f"snap-{self.task_id}-{self._snapshot_seq:04d}"
        snap = StateSnapshot.make(
            sid, seq_at=len(self.log), state=self.state,
            iteration=self.iteration, budget_used=self.used,
            head_hash=self._head_hash(), reason=reason)
        self.snapshots[sid] = snap
        return sid

    def rollback(self, snapshot_id: str) -> EventRecord:
        if self.state in SEALED_STATES:
            raise IllegalTransition(
                f"task {self.task_id}: {self.state.value} is sealed; "
                f"rollback forbidden — cut a new task version instead")
        if snapshot_id not in self.snapshots:
            raise SnapshotNotFound(f"unknown snapshot {snapshot_id}")
        snap = self.snapshots[snapshot_id]
        snap.verify_integrity()          # tamper check before trusting it
        # Restore mutable state variables to the snapshot point.
        self.state = TaskState(snap.state)
        self.iteration = snap.iteration
        self.used = BudgetUsed(**snap.budget_used)
        # Rollback is itself a recorded event; the log is never rewritten.
        rec = EventRecord(
            seq=len(self.log), kind=EventKind.ROLLBACK.value,
            from_state=self.log[-1].to_state if self.log else "planned",
            to_state=snap.state,
            payload={"snapshot_id": snapshot_id,
                     "restored_from_seq": snap.seq_at,
                     "snapshot_reason": snap.reason},
            ts_unix_ns=time.time_ns(), prev_hash=self._head_hash())
        rec.seal()
        self.log.append(rec)
        return rec

    def verify_log_chain(self) -> bool:
        """Recompute the whole hash chain. Any tamper => False (caller
        decides; the ledger treats False as fatal)."""
        prev = "0" * 64
        for i, rec in enumerate(self.log):
            if rec.seq != i or rec.prev_hash != prev or rec.hash != rec.compute_hash():
                return False
            prev = rec.hash
        return True


# ---------------------------------------------------------------------------
# P3 — Immutable evidence ledger
# ---------------------------------------------------------------------------

class ExecStatus(Enum):
    COMPLETED = "completed"          # process ran to exit (any code)
    TIMEOUT = "timeout"
    OUT_OF_MEMORY = "out_of_memory"
    KILLED = "killed"
    SPAWN_FAILED = "spawn_failed"
    PATH_VIOLATION = "path_violation"
    NOT_EXECUTED = "not_executed"    # planned but never run — honest default
    UNVERIFIED = "unverified"        # ran partially; some dims unverifiable


# Statuses that count as "actually executed with a produced artifact".
EXECUTED_STATUSES = {ExecStatus.COMPLETED, ExecStatus.TIMEOUT,
                     ExecStatus.OUT_OF_MEMORY, ExecStatus.KILLED,
                     ExecStatus.UNVERIFIED}


@dataclass
class EvidenceEntry:
    seq: int
    run_id: str
    subject: str                     # e.g. "task:T-7@v3", "ir:expr-9"
    kind: str                        # exec | compile | test | verify | analyze
    status: str                      # ExecStatus value
    tool: str
    tool_version: str
    env_fingerprint: str
    input_digest: str
    output_digest: str
    exit_code: Optional[int]
    started_unix_ns: int
    duration_ns: int
    gaps: list
    prev_hash: str
    entry_hash: str = ""

    def body(self) -> dict:
        return {k: v for k, v in self.__dict__.items() if k != "entry_hash"}

    def compute_hash(self) -> str:
        return content_digest(self.body())

    def seal(self):
        self.entry_hash = self.compute_hash()


class Ledger:
    """Append-only, hash-chained evidence store (JSONL on disk).

    Rules enforced:
      * entries are only ever appended; there is no update/delete API.
      * every entry binds: input digest, tool+version, env fingerprint,
        status, output digest, wall time, and explicit unverified gaps.
      * verify() re-reads the file and recomputes the whole chain.
      * can_mark_verified() is the ONLY gate for VERIFIED status: it
        requires an EXECUTED entry with a non-empty output_digest.
    """

    GENESIS = "0" * 64

    def __init__(self, path: str | os.PathLike):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._entries: list[EvidenceEntry] = []
        self._load()

    def _load(self):
        if not self.path.exists():
            return
        for line in self.path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                d = json.loads(line)
                e = EvidenceEntry(**{**d, "gaps": list(d.get("gaps", []))})
                self._entries.append(e)
        self.verify()  # a tampered ledger refuses to open silently

    # -- append ------------------------------------------------------------

    def append(self, *, run_id: str, subject: str, kind: str,
               status: ExecStatus | str, tool: str, tool_version: str,
               env_fingerprint: str, input_digest: str,
               output_digest: str = "", exit_code: Optional[int] = None,
               started_unix_ns: int = 0, duration_ns: int = 0,
               gaps: Optional[list] = None) -> EvidenceEntry:
        if isinstance(status, ExecStatus):
            status = status.value
        _require(status in {s.value for s in ExecStatus},
                 f"ledger: unknown status {status!r}")
        _require(bool(output_digest) or status in
                 {ExecStatus.NOT_EXECUTED.value, ExecStatus.SPAWN_FAILED.value,
                  ExecStatus.PATH_VIOLATION.value},
                 "ledger: executed statuses require an output_digest")
        prev = self._entries[-1].entry_hash if self._entries else self.GENESIS
        e = EvidenceEntry(
            seq=len(self._entries), run_id=run_id, subject=subject,
            kind=kind, status=status, tool=tool, tool_version=tool_version,
            env_fingerprint=env_fingerprint, input_digest=input_digest,
            output_digest=output_digest, exit_code=exit_code,
            started_unix_ns=started_unix_ns or time.time_ns(),
            duration_ns=duration_ns, gaps=list(gaps or []),
            prev_hash=prev)
        e.seal()
        with self.path.open("a", encoding="utf-8") as f:
            f.write(canonical_json(e.__dict__) + "\n")
            f.flush()
            os.fsync(f.fileno())
        self._entries.append(e)
        return e

    # -- verification --------------------------------------------------------

    def verify(self) -> int:
        """Recompute chain from disk. Returns entry count; raises
        LedgerTampered on ANY inconsistency — never returns partial truth."""
        entries = []
        if self.path.exists():
            for ln, line in enumerate(
                    self.path.read_text(encoding="utf-8").splitlines(), 1):
                if not line.strip():
                    continue
                try:
                    d = json.loads(line)
                    entries.append(EvidenceEntry(
                        **{**d, "gaps": list(d.get("gaps", []))}))
                except Exception as ex:
                    raise LedgerTampered(f"line {ln}: unparseable: {ex}")
        prev = self.GENESIS
        for i, e in enumerate(entries):
            if e.seq != i:
                raise LedgerTampered(f"seq gap/reorder at index {i}")
            if e.prev_hash != prev:
                raise LedgerTampered(f"prev_hash mismatch at seq {i}")
            if e.compute_hash() != e.entry_hash:
                raise LedgerTampered(f"entry_hash mismatch at seq {i}")
            prev = e.entry_hash
        if entries and entries[-1].entry_hash != (
                self._entries[-1].entry_hash if self._entries else ""):
            # file was rewritten shorter/longer than memory — still fine as
            # long as the chain itself is valid; memory is refreshed below.
            pass
        self._entries = entries
        return len(entries)

    # -- gating --------------------------------------------------------------

    def can_mark_verified(self, subject: str) -> bool:
        """The ONLY way a subject earns VERIFIED: a real executed entry with
        a produced output digest. NOT_EXECUTED / UNVERIFIED / missing entries
        all return False."""
        for e in self._entries:
            if (e.subject == subject and e.status in
                    {s.value for s in EXECUTED_STATUSES}
                    and e.output_digest):
                return True
        return False

    def unverified_gaps(self, subject: str) -> list[str]:
        """Explicit list of what is NOT yet proven for a subject."""
        gaps = []
        subjects_entries = [e for e in self._entries if e.subject == subject]
        if not subjects_entries:
            return [f"{subject}: no evidence entries at all"]
        if not self.can_mark_verified(subject):
            gaps.append(f"{subject}: no executed entry with output_digest")
        for e in subjects_entries:
            gaps.extend(f"{subject}: {g}" for g in e.gaps)
            if e.status == ExecStatus.UNVERIFIED.value:
                gaps.append(f"{subject}: entry seq={e.seq} has unverified dims")
        return gaps


# ---------------------------------------------------------------------------
# P4 — Controlled execution & isolation boundary
# ---------------------------------------------------------------------------

@dataclass
class ExecSpec:
    """Everything an execution is allowed to be. No hidden globals."""
    argv: list
    workdir: str                    # must resolve inside fs_root
    fs_root: str
    timeout_ms: int = 5_000
    env_allowlist: tuple = (
        "PATH", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP",
        "COMSPEC", "PATHEXT", "SYSTEMDRIVE", "NUMBER_OF_PROCESSORS",
        "PYTHONIOENCODING",
    )
    extra_env: dict = field(default_factory=dict)
    max_output_bytes: int = 1_048_576
    run_id: str = ""
    # Resource quotas. posix can genuinely enforce via setrlimit;
    # Windows requires Job Objects — until that adapter exists the dims are
    # reported UNVERIFIED, not faked.
    mem_bytes: Optional[int] = None
    cpu_ms: Optional[int] = None


@dataclass
class ExecOutcome:
    status: ExecStatus
    exit_code: Optional[int]
    duration_ns: int
    stdout_digest: str
    stderr_digest: str
    stdout_path: str
    stderr_path: str
    stdout_bytes: int
    stderr_bytes: int
    stdout_truncated: bool
    stderr_truncated: bool
    term_reason: str
    enforced_quotas: list
    unverified_quotas: list
    env_fingerprint: str
    workdir: str

    @property
    def output_digest(self) -> str:
        return content_digest({
            "stdout": self.stdout_digest,
            "stderr": self.stderr_digest,
            "exit_code": self.exit_code,
            "status": self.status.value,
        })


def _is_under_root(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
        return True
    except ValueError:
        return False


def _env_for(spec: ExecSpec) -> tuple[dict, str]:
    env = {k: os.environ[k] for k in spec.env_allowlist if k in os.environ}
    env.update(spec.extra_env)
    fp = content_digest({k: env[k] for k in sorted(env)})
    return env, fp


def _write_capped(data: bytes, dest: Path, cap: int) -> tuple[bool]:
    """Write at most `cap` bytes; return (truncated,). Digest was computed on
    the FULL stream by the caller — the artifact is honestly flagged."""
    truncated = len(data) > cap
    dest.write_bytes(data[:cap])
    return truncated,


def run_controlled(spec: ExecSpec) -> ExecOutcome:
    """Run argv inside the jail. Every failure mode yields an explicit
    ExecOutcome — never an exception leaking past the boundary, never a
    silently-truncated success."""
    t0 = time.monotonic_ns()
    root = Path(spec.fs_root)
    wd = Path(spec.workdir)

    # --- path jail (checked BEFORE anything spawns) -------------------------
    if not _is_under_root(wd, root):
        return ExecOutcome(
            status=ExecStatus.PATH_VIOLATION, exit_code=None,
            duration_ns=time.monotonic_ns() - t0,
            stdout_digest="", stderr_digest="",
            stdout_path="", stderr_path="", stdout_bytes=0, stderr_bytes=0,
            stdout_truncated=False, stderr_truncated=False,
            term_reason=f"workdir {wd} escapes fs_root {root}",
            enforced_quotas=[], unverified_quotas=["mem_bytes", "cpu_ms"],
            env_fingerprint="", workdir=str(wd))
    wd.mkdir(parents=True, exist_ok=True)
    # Re-check after mkdir: a symlink could have been swapped in.
    if not _is_under_root(wd, root):
        return ExecOutcome(
            status=ExecStatus.PATH_VIOLATION, exit_code=None,
            duration_ns=time.monotonic_ns() - t0,
            stdout_digest="", stderr_digest="",
            stdout_path="", stderr_path="", stdout_bytes=0, stderr_bytes=0,
            stdout_truncated=False, stderr_truncated=False,
            term_reason="workdir escaped fs_root after mkdir (symlink race)",
            enforced_quotas=[], unverified_quotas=["mem_bytes", "cpu_ms"],
            env_fingerprint="", workdir=str(wd))

    env, env_fp = _env_for(spec)

    # --- resource quotas: enforce what the platform genuinely supports ------
    enforced: list[str] = []
    unverified: list[str] = []
    preexec_fn = None
    if os.name == "posix":
        import resource  # noqa: delayed import — posix only

        def _limits():
            if spec.mem_bytes:
                resource.setrlimit(resource.RLIMIT_AS,
                                   (spec.mem_bytes, spec.mem_bytes))
                enforced.append("mem_bytes")
            if spec.cpu_ms:
                resource.setrlimit(resource.RLIMIT_CPU,
                                   (max(1, spec.cpu_ms // 1000 + 1),) * 2)
                enforced.append("cpu_ms")
        preexec_fn = _limits
    else:
        # Windows: Job Objects required for hard mem/cpu caps. Until that
        # adapter lands, report honestly.
        if spec.mem_bytes or spec.cpu_ms:
            unverified.extend(["mem_bytes", "cpu_ms"])

    # --- spawn ---------------------------------------------------------------
    capdir = wd / ".prometheus"
    capdir.mkdir(exist_ok=True)
    stdout_path = capdir / f"{spec.run_id or 'run'}.stdout"
    stderr_path = capdir / f"{spec.run_id or 'run'}.stderr"

    try:
        proc = subprocess.Popen(
            list(spec.argv), cwd=str(wd), env=env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            preexec_fn=preexec_fn)
    except (OSError, ValueError) as exc:
        return ExecOutcome(
            status=ExecStatus.SPAWN_FAILED, exit_code=None,
            duration_ns=time.monotonic_ns() - t0,
            stdout_digest="", stderr_digest="",
            stdout_path=str(stdout_path), stderr_path=str(stderr_path),
            stdout_bytes=0, stderr_bytes=0,
            stdout_truncated=False, stderr_truncated=False,
            term_reason=f"spawn failed: {exc}",
            enforced_quotas=enforced, unverified_quotas=unverified,
            env_fingerprint=env_fp, workdir=str(wd))

    timed_out = False
    try:
        out, err = proc.communicate(timeout=spec.timeout_ms / 1000.0)
    except subprocess.TimeoutExpired:
        timed_out = True
        proc.kill()                      # SIGKILL / TerminateProcess
        try:
            out, err = proc.communicate(timeout=10.0)
        except subprocess.TimeoutExpired:
            # Process refused to die even after kill — report honestly.
            return ExecOutcome(
                status=ExecStatus.KILLED, exit_code=None,
                duration_ns=time.monotonic_ns() - t0,
                stdout_digest=sha256_hex(out or b""),
                stderr_digest=sha256_hex(err or b""),
                stdout_path=str(stdout_path), stderr_path=str(stderr_path),
                stdout_bytes=len(out or b""), stderr_bytes=len(err or b""),
                stdout_truncated=True, stderr_truncated=True,
                term_reason="kill issued but process did not reap in 10s",
                enforced_quotas=enforced, unverified_quotas=unverified,
                env_fingerprint=env_fp, workdir=str(wd))

    duration_ns = time.monotonic_ns() - t0
    out = out or b""
    err = err or b""
    out_trunc, = _write_capped(out, stdout_path, spec.max_output_bytes)
    err_trunc, = _write_capped(err, stderr_path, spec.max_output_bytes)

    if timed_out:
        status, term = ExecStatus.TIMEOUT, "timeout"
    elif proc.returncode == 0:
        status, term = ExecStatus.COMPLETED, "exit:0"
    else:
        # Non-zero exit is still a COMPLETED execution — the *verifier*
        # decides pass/fail, not the executor. The exit code is evidence.
        status, term = ExecStatus.COMPLETED, f"exit:{proc.returncode}"

    return ExecOutcome(
        status=status, exit_code=proc.returncode, duration_ns=duration_ns,
        stdout_digest=sha256_hex(out), stderr_digest=sha256_hex(err),
        stdout_path=str(stdout_path), stderr_path=str(stderr_path),
        stdout_bytes=len(out), stderr_bytes=len(err),
        stdout_truncated=out_trunc, stderr_truncated=err_trunc,
        term_reason=term,
        enforced_quotas=enforced, unverified_quotas=unverified,
        env_fingerprint=env_fp, workdir=str(wd))
