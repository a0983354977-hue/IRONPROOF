## PROMETHEUS core — schema, versioning, provenance, error taxonomy.
##
## Pillar 1 (Core Schema & Versioned IR) lives here.
## Status: NOT_EXECUTED — awaits Nim toolchain. Mirrors oracle/prometheus_oracle.py.

import std/[json, options, sets, strutils, tables]

type
  Version* = object
    major*, minor*, patch*: uint32
    build*: string            ## e.g. git sha; "" = unreleased

  RequirementId* = distinct string
  TaskId* = distinct string
  SnapshotId* = distinct string
  EvidenceId* = distinct string
  RunId* = distinct string
  Digest* = distinct string   ## lowercase hex content hash

const SchemaV1* = Version(major: 1'u32, minor: 0'u32, patch: 0'u32)
const ZeroDigest* = Digest("0000000000000000000000000000000000000000000000000000000000000000")

# distinct types do not inherit operators — define the comparisons the
# hash-chain verification paths actually need.
proc `==`*(a, b: Digest): bool = string(a) == string(b)
proc `!=`*(a, b: Digest): bool = string(a) != string(b)
proc `==`*(a, b: TaskId): bool = string(a) == string(b)
proc `!=`*(a, b: TaskId): bool = string(a) != string(b)

proc `$`*(x: RequirementId): string = string(x)
proc `$`*(x: TaskId): string = string(x)
proc `$`*(x: SnapshotId): string = string(x)
proc `$`*(x: EvidenceId): string = string(x)
proc `$`*(x: RunId): string = string(x)

# ---------------------------------------------------------------------------
# Errors — explicit taxonomy. Nothing is silently swallowed or downgraded.
# ---------------------------------------------------------------------------

type
  PrometheusError* = object of CatchableError
  SchemaViolation* = object of PrometheusError
    field*: string
  IllegalTransition* = object of PrometheusError
    detail*: string
  UnverifiedError* = object of PrometheusError
  SnapshotNotFound* = object of PrometheusError
  SnapshotTampered* = object of PrometheusError
  LedgerTampered* = object of PrometheusError
  PathViolation* = object of PrometheusError
  BudgetExceeded* = object of PrometheusError
    dimension*: string
    limit*, used*: int64

proc newSchemaViolation*(field, msg: string): ref SchemaViolation =
  result = newException(SchemaViolation, msg)
  result.field = field

proc newIllegalTransition*(detail: string): ref IllegalTransition =
  result = newException(IllegalTransition, detail)
  result.detail = detail

proc newBudgetExceeded*(dim: string, limit, used: int64): ref BudgetExceeded =
  result = newException(BudgetExceeded,
    "budget exceeded: " & dim & " used=" & $used & " limit=" & $limit)
  result.dimension = dim
  result.limit = limit
  result.used = used

# ---------------------------------------------------------------------------
# Enums — serialized via explicit toStr/parse (no implicit ordinal leaks).
# ---------------------------------------------------------------------------

type
  TaskState* = enum
    tsPlanned, tsReady, tsRunning, tsVerifying, tsRepairing,
    tsBlocked, tsFailed, tsVerified, tsAborted

  EventKind* = enum
    ekRelease, ekStart, ekSuspend, ekVerifyPass, ekVerifyFail,
    ekRequeue, ekBlock, ekUnblock, ekFail, ekAbort, ekRetry, ekRollback

  ExecStatus* = enum
    esCompleted, esTimeout, esOutOfMemory, esKilled, esSpawnFailed,
    esPathViolation, esNotExecuted, esUnverified

  ConstraintStrength* = enum csHard, csSoft
  RequirementKind* = enum rkFunctional, rkConstraint, rkQuality
  DepKind* = enum dkData, dkControl

proc toStr*(s: TaskState): string =
  case s
  of tsPlanned: "planned"
  of tsReady: "ready"
  of tsRunning: "running"
  of tsVerifying: "verifying"
  of tsRepairing: "repairing"
  of tsBlocked: "blocked"
  of tsFailed: "failed"
  of tsVerified: "verified"
  of tsAborted: "aborted"

proc parseTaskState*(s: string): TaskState =
  case s
  of "planned": tsPlanned
  of "ready": tsReady
  of "running": tsRunning
  of "verifying": tsVerifying
  of "repairing": tsRepairing
  of "blocked": tsBlocked
  of "failed": tsFailed
  of "verified": tsVerified
  of "aborted": tsAborted
  else: raise newSchemaViolation("state", "unknown TaskState: " & s)

proc toStr*(e: EventKind): string =
  case e
  of ekRelease: "release"
  of ekStart: "start"
  of ekSuspend: "suspend"
  of ekVerifyPass: "verify_pass"
  of ekVerifyFail: "verify_fail"
  of ekRequeue: "requeue"
  of ekBlock: "block"
  of ekUnblock: "unblock"
  of ekFail: "fail"
  of ekAbort: "abort"
  of ekRetry: "retry"
  of ekRollback: "rollback"

proc parseEventKind*(s: string): EventKind =
  case s
  of "release": ekRelease
  of "start": ekStart
  of "suspend": ekSuspend
  of "verify_pass": ekVerifyPass
  of "verify_fail": ekVerifyFail
  of "requeue": ekRequeue
  of "block": ekBlock
  of "unblock": ekUnblock
  of "fail": ekFail
  of "abort": ekAbort
  of "retry": ekRetry
  of "rollback": ekRollback
  else: raise newSchemaViolation("event", "unknown EventKind: " & s)

proc toStr*(s: ExecStatus): string =
  case s
  of esCompleted: "completed"
  of esTimeout: "timeout"
  of esOutOfMemory: "out_of_memory"
  of esKilled: "killed"
  of esSpawnFailed: "spawn_failed"
  of esPathViolation: "path_violation"
  of esNotExecuted: "not_executed"
  of esUnverified: "unverified"

proc parseExecStatus*(s: string): ExecStatus =
  case s
  of "completed": esCompleted
  of "timeout": esTimeout
  of "out_of_memory": esOutOfMemory
  of "killed": esKilled
  of "spawn_failed": esSpawnFailed
  of "path_violation": esPathViolation
  of "not_executed": esNotExecuted
  of "unverified": esUnverified
  else: raise newSchemaViolation("status", "unknown ExecStatus: " & s)

proc isExecuted*(s: ExecStatus): bool =
  ## Statuses that represent a process that actually ran (any outcome).
  s in {esCompleted, esTimeout, esOutOfMemory, esKilled, esUnverified}

# ---------------------------------------------------------------------------
# Core records — every node carries provenance; nothing enters core without it.
# ---------------------------------------------------------------------------

type
  Provenance* = object
    source*: string          ## e.g. "user-input:v2", "spec:REQ-7"
    version*: Version

  Requirement* = object
    id*: RequirementId
    text*: string
    kind*: RequirementKind
    provenance*: Provenance

  Constraint* = object
    id*: string
    expr*: string            ## reference into IR / formal expression id
    strength*: ConstraintStrength   ## csHard may NEVER be relaxed silently
    provenance*: Provenance

  TaskNode* = object
    id*: TaskId
    title*: string
    specRef*: string         ## id of the IR node this task realises
    state*: TaskState
    iteration*: uint32
    provenance*: Provenance

  DepEdge* = object
    src*, dst*: TaskId       ## src must complete before dst may start
    kind*: DepKind

  IRNode* = object
    id*: string
    kind*: string            ## "expr" | "type" | "spec-fragment" | ...
    payloadJson*: string     ## canonical JSON; shape governed by schemaRef
    schemaRef*: string       ## e.g. "ir/expr@1"
    parents*: seq[string]    ## upstream IR node ids
    provenance*: Provenance

  Budget* = object
    maxWallMs*: int64        = 60_000
    maxIterations*: uint32   = 3
    maxCandidates*: int64    = 1_000
    maxDepth*: uint32        = 32

  BudgetUsed* = object
    wallMs*: int64           = 0
    iterations*: uint32      = 0
    candidates*: int64       = 0
    depth*: uint32           = 0

  ExecSpec* = object
    runId*: RunId
    argv*: seq[string]
    workdir*: string         ## must resolve inside fsRoot
    fsRoot*: string
    timeoutMs*: int64        = 5_000
    envAllowlist*: seq[string]
    extraEnv*: seq[(string, string)]
    maxOutputBytes*: int64   = 1_048_576
    memBytes*: int64         = 0    ## 0 = no cap requested
    cpuMs*: int64            = 0

  ExecOutcome* = object
    status*: ExecStatus
    exitCode*: int32         ## -1 when no process existed
    durationNs*: int64
    stdoutDigest*, stderrDigest*: Digest
    stdoutPath*, stderrPath*: string
    stdoutBytes*, stderrBytes*: int64
    stdoutTruncated*, stderrTruncated*: bool
    termReason*: string
    enforcedQuotas*: seq[string]
    unverifiedQuotas*: seq[string]   ## honestly reported, never faked
    envFingerprint*: Digest
    workdir*: string
    peakMemBytes*: int64             ## measured peak job memory (0 = unknown)

# ---------------------------------------------------------------------------
# Validation — reject illegal/incomplete structures BEFORE they enter core.
# ---------------------------------------------------------------------------

proc require*(cond: bool, field, msg: string) =
  if not cond:
    raise newSchemaViolation(field, msg)

proc validateProvenance*(p: Provenance, owner: string) =
  require(p.source.strip() != "", "provenance.source",
         owner & ": empty provenance.source")
  require(p.version.major >= 0, "provenance.version",
         owner & ": malformed version")

proc validateRequirement*(r: Requirement) =
  require(string(r.id).strip() != "", "id", "Requirement.id empty")
  require(r.text.strip() != "", "text", "Requirement " & string(r.id) & ": empty text")
  validateProvenance(r.provenance, "Requirement " & string(r.id))

proc validateConstraint*(c: Constraint) =
  require(c.id.strip() != "", "id", "Constraint.id empty")
  require(c.expr.strip() != "", "expr", "Constraint " & c.id & ": empty expr")
  validateProvenance(c.provenance, "Constraint " & c.id)

proc validateTaskNode*(t: TaskNode) =
  require(string(t.id).strip() != "", "id", "TaskNode.id empty")
  require(t.title.strip() != "", "title", "TaskNode " & string(t.id) & ": empty title")
  require(t.specRef.strip() != "", "specRef",
         "TaskNode " & string(t.id) & ": missing specRef (untraceable)")
  validateProvenance(t.provenance, "TaskNode " & string(t.id))

proc canonicalJsonOk*(s: string): bool =
  ## True iff `s` parses as JSON. Canonical *form* is enforced by codec.nim;
  ## this is the cheap integrity gate used at the validation boundary.
  try:
    discard parseJson(s)
    true
  except CatchableError:
    false

proc validateIRNode*(n: IRNode) =
  require(n.id.strip() != "", "id", "IRNode.id empty")
  require(n.kind.strip() != "", "kind", "IRNode " & n.id & ": empty kind")
  require(n.schemaRef.strip() != "", "schemaRef",
         "IRNode " & n.id & ": missing schemaRef")
  require(canonicalJsonOk(n.payloadJson), "payloadJson",
         "IRNode " & n.id & ": payload is not valid canonical JSON")
  for p in n.parents:
    require(p.strip() != "", "parents", "IRNode " & n.id & ": empty parent ref")
  validateProvenance(n.provenance, "IRNode " & n.id)

proc validateDependencyGraph*(edges: seq[DepEdge], knownIds: seq[string]) =
  ## Endpoints must exist, no self-loops, graph must be acyclic (Kahn).
  let known = toHashSet(knownIds)
  var indeg = initTable[string, int]()
  var adj = initTable[string, seq[string]]()
  for id in knownIds:
    indeg[id] = 0
    adj[id] = @[]
  for e in edges:
    require(string(e.src) in known and string(e.dst) in known,
            "DepEdge", "unknown endpoint in edge " & string(e.src) & "->" & string(e.dst))
    require(string(e.src) != string(e.dst), "DepEdge", "self-loop on " & string(e.src))
    adj[string(e.src)].add string(e.dst)
    indeg[string(e.dst)] = indeg[string(e.dst)] + 1
  var queue = newSeqOfCap[string](knownIds.len)
  for id, d in indeg:
    if d == 0: queue.add id
  var seen = 0
  while queue.len > 0:
    let n = queue.pop()
    inc seen
    for m in adj[n]:
      dec indeg[m]
      if indeg[m] == 0: queue.add m
  require(seen == knownIds.len, "DepEdge", "dependency graph contains a cycle")

# ---------------------------------------------------------------------------
# Budget charging — exceeding any ceiling raises BudgetExceeded with reason.
# ---------------------------------------------------------------------------

proc chargeBudget*(b: Budget, used: var BudgetUsed,
                   wallMs: int64 = 0, candidates: int64 = 0,
                   depth: uint32 = 0) =
  used.wallMs += wallMs
  used.candidates += candidates
  if depth > used.depth: used.depth = depth
  if used.wallMs > b.maxWallMs:
    raise newBudgetExceeded("wall_ms", b.maxWallMs, used.wallMs)
  if used.candidates > b.maxCandidates:
    raise newBudgetExceeded("candidates", b.maxCandidates, used.candidates)
  if used.depth > b.maxDepth:
    raise newBudgetExceeded("depth", int64(b.maxDepth), int64(used.depth))
