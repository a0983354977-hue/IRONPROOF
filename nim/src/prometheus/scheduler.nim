## Multi-task dependency graph & scheduling contract.
##
## Goal 3: sits ABOVE the single-task FSM. Owns:
##   * the task set (each task is still an independent Machine)
##   * DepEdge readiness: PLANNED -> READY only when ALL predecessors
##     reach tsVerified — a task can never run ahead of its deps
##   * failure cascade: when a task reaches FAILED/ABORTED, every
##     transitive dependent is aborted with reason "upstream_failed:<id>"
##     and the invalidation is recorded — no "upstream rolled back while
##     downstream pretends done" state split is representable
##   * re-release: when a task verifies, dependents whose OTHER deps are
##     also verified become releasable on the next releaseReady pass
##
## What it does NOT do: solve, plan, or mutate task internals. It only
## moves machines along their legal FSM transitions.
##
## Status: VERIFIED by nim/tests/test_prometheus.nim scheduler suite.

import std/[json, jsonutils, tables, sets, strutils]
import ./core
import ./fsm

type
  Invalidation* = object
    taskId*: TaskId
    cause*: TaskId          ## the upstream task whose failure cascaded
    reason*: string

  Scheduler* = object
    machines*: Table[string, Machine]
    edges*: seq[DepEdge]
    preds*: Table[string, seq[string]]   ## dst -> src ids
    succs*: Table[string, seq[string]]   ## src -> dst ids
    invalidations*: seq[Invalidation]

proc newScheduler*(edges: seq[DepEdge]): Scheduler =
  result.edges = edges
  for e in edges:
    result.preds.mgetOrPut(string(e.dst), @[]).add string(e.src)
    result.succs.mgetOrPut(string(e.src), @[]).add string(e.dst)

proc addTask*(s: var Scheduler, m: Machine) =
  ## Register a machine. Its id must match a node in the dep graph when
  ## edges reference it; isolated tasks (no edges) are always allowed.
  s.machines[string(m.taskId)] = m

proc taskMachine*(s: Scheduler, id: TaskId): Machine =
  let key = string(id)
  if key notin s.machines:
    raise newException(KeyError, "unknown task " & key)
  s.machines[key]

proc allPredsVerified*(s: Scheduler, id: TaskId): bool =
  ## Every predecessor of `id` must be tsVerified. Missing machine for a
  ## predecessor counts as NOT verified (fail closed).
  for p in s.preds.getOrDefault(string(id)):
    if p notin s.machines or s.machines[p].state != tsVerified:
      return false
  true

proc releaseReady*(s: var Scheduler) =
  ## Move every PLANNED task whose predecessors are ALL verified to READY.
  ## Iterates to fixpoint so diamond deps release in one pass.
  var progressed = true
  while progressed:
    progressed = false
    for key in s.machines.keys:
      if s.machines[key].state == tsPlanned and
          s.allPredsVerified(TaskId(key)):
        discard s.machines[key].apply(ekRelease)
        progressed = true

proc dependentsOf*(s: Scheduler, id: TaskId): seq[string] =
  ## Transitive closure of successors (BFS). Cycle-free by graph validation.
  var seen = initHashSet[string]()
  var queue = s.succs.getOrDefault(string(id))
  while queue.len > 0:
    let n = queue.pop()
    if n in seen: continue
    seen.incl n
    for m in s.succs.getOrDefault(n):
      queue.add m
  for x in seen: result.add x

proc cascadeInvalidate*(s: var Scheduler, failed: TaskId,
                        reason: string) =
  ## Abort every non-terminal transitive dependent and record the
  ## invalidation — the audit trail for "why is this task dead".
  for dep in s.dependentsOf(failed):
    if dep in s.machines and not s.machines[dep].state.isTerminal:
      try:
        discard s.machines[dep].apply(ekAbort,
          %*{"reason": reason, "cause": string(failed)})
      except IllegalTransition:
        discard   ## raced to terminal between check and apply — fine
      s.invalidations.add Invalidation(
        taskId: TaskId(dep), cause: failed, reason: reason)

proc onTerminal*(s: var Scheduler, id: TaskId, succeeded: bool) =
  ## Call when a task reaches a terminal state.
  ## success=false -> cascade-invalidate all dependents.
  ## either way -> re-evaluate readiness for the rest of the graph.
  if not succeeded:
    s.cascadeInvalidate(id, "upstream_failed:" & string(id))
  s.releaseReady()

proc wasInvalidated*(s: Scheduler, id: TaskId): bool =
  for inv in s.invalidations:
    if inv.taskId == id: return true
  false

proc readinessReport*(s: Scheduler): seq[(string, string)] =
  ## (taskId, bucket) for every registered machine:
  ##   verified | in-flight | ready-pending | planned-blocked-by-deps |
  ##   failed | aborted | invalidated-upstream
  for key, m in s.machines:
    let bucket =
      case m.state
      of tsVerified: "verified"
      of tsFailed: "failed"
      of tsAborted:
        (if s.wasInvalidated(TaskId(key)):
           "invalidated-upstream"
         else: "aborted")
      of tsReady, tsRunning, tsVerifying, tsRepairing: "in-flight"
      of tsBlocked: "blocked"
      of tsPlanned:
        (if s.allPredsVerified(TaskId(key)): "ready-pending-release"
         else: "planned-blocked-by-deps")
    result.add (key, bucket)

proc validateGraph*(s: Scheduler, knownIds: seq[string]) =
  ## Endpoints must exist in the task set and graph must be acyclic.
  validateDependencyGraph(s.edges, knownIds)
