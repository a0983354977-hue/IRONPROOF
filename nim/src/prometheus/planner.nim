## M4.1 — HTN planning: versioned method library, decomposition into a
## dependency network, ready() semantics, budgets, cycle refusal and
## failure cascade.
##
## Scope discipline: the planner arranges TASKS and DEPENDENCIES. It never
## edits an IrSpec, never relaxes a precondition and never runs an engine.
## Decomposition is a deterministic function of (library, spec, root task,
## budget): same inputs -> same node ids, same order, same digest.
##
## Frozen contract (version 1):
##   * a method declares ONE compound task, its ordered subtasks, optional
##     typed edges, a rationale (mandatory) and an engine hint.
##   * a subtask name with no method is a PRIMITIVE leaf.
##   * duplicate compound definitions, duplicate ids, unknown edge
##     endpoints, self edges and intra-method cycles are REFUSED at load
##     time — a library that cannot be a DAG never enters the planner.
##   * recursive expansion is refused (PlanCycle), depth and node budgets
##     raise BudgetExceeded — never a silent truncation.
##   * ready(node) requires EVERY incoming edge's source to be VERIFIED.
##     An UNKNOWN / ERROR / UNSAT upstream is not "good enough" (I2).
##   * a failure cascades only to reachable descendants and each blocked
##     node records the cause, so "who killed this task" is answerable (I9).
##
## Honest limit: HTN decomposition correctness has no formal guarantee
## (GAP-002). The planner can prove its graph is well-formed; it cannot
## prove the method library is the right decomposition of the problem.

import std/[algorithm, json, sets, strutils, tables]
import ./core
import ./codec
import ./ir
import ./fsm

type
  PlanCycle* = object of PrometheusError
    path*: seq[string]

  PlanEdgeKind* = enum
    pekData, pekPrecondition, pekOrdering

  PlanEdge* = object
    src*: string
    dst*: string
    kind*: PlanEdgeKind
    requiredVerdict*: string     ## "sat" only; anything else is not satisfiable here

  HtnMethod* = object
    id*: string
    compound*: string
    subtasks*: seq[string]
    edges*: seq[PlanEdge]
    sequential*: bool            ## add ordering edges between consecutive subtasks
    rationale*: string
    engine*: string              ## "z3" | "prolog" | "none"

  MethodLibrary* = object
    version*: int
    methods*: seq[HtnMethod]
    digest*: Digest

  PlanNode* = object
    nodeId*: string
    compound*: string
    primitive*: bool
    methodId*: string
    parentId*: string
    requirementIds*: seq[string]
    engine*: string

  Plan* = object
    rootTask*: string
    nodes*: seq[PlanNode]
    edges*: seq[PlanEdge]
    order*: seq[string]
    libraryDigest*: Digest
    specDigest*: Digest
    maxDepthSeen*: int

  FailureCascade* = object
    blocked*: seq[string]
    causes*: Table[string, string]
    reasons*: Table[string, string]

# ---------------------------------------------------------------------------
# Enum codecs (explicit, never ordinal leaks)
# ---------------------------------------------------------------------------

proc toStr*(k: PlanEdgeKind): string =
  case k
  of pekData: "data"
  of pekPrecondition: "precondition"
  of pekOrdering: "ordering"

proc parsePlanEdgeKind*(s: string): PlanEdgeKind =
  case s
  of "data": pekData
  of "precondition": pekPrecondition
  of "ordering": pekOrdering
  else: raise newSchemaViolation("kind", "unknown plan edge kind: " & s)

proc newPlanCycle*(path: seq[string]): ref PlanCycle =
  result = newException(PlanCycle, "recursive HTN expansion: " & path.join("->"))
  result.path = path

# ---------------------------------------------------------------------------
# Method library JSON
# ---------------------------------------------------------------------------

proc methodToJson*(m: HtnMethod): JsonNode =
  var edges = newJArray()
  for e in m.edges:
    edges.add %*{"from": e.src, "to": e.dst, "kind": toStr(e.kind),
                 "required_verdict": e.requiredVerdict}
  %*{"id": m.id, "compound": m.compound, "subtasks": m.subtasks,
     "edges": edges, "sequential": m.sequential,
     "rationale": m.rationale, "engine": m.engine}

proc libraryToJson*(lib: MethodLibrary): JsonNode =
  var ms = newJArray()
  for m in lib.methods: ms.add methodToJson(m)
  %*{"version": lib.version, "methods": ms}

proc parsePlanEdge*(n: JsonNode): PlanEdge =
  result.src = reqStr(n, "from")
  result.dst = reqStr(n, "to")
  result.kind = parsePlanEdgeKind(optStr(n, "kind", "data"))
  result.requiredVerdict = optStr(n, "required_verdict", "sat")

proc parseHtnMethod*(n: JsonNode): HtnMethod =
  result.id = reqStr(n, "id")
  result.compound = reqStr(n, "compound")
  result.rationale = optStr(n, "rationale")
  result.engine = optStr(n, "engine", "none")
  result.sequential = true
  if n.hasKey("sequential") and n["sequential"].kind == JBool:
    result.sequential = n["sequential"].getBool
  if n.hasKey("subtasks") and n["subtasks"].kind == JArray:
    for s in n["subtasks"].elems:
      if s.kind != JString:
        raise newSchemaViolation("subtasks", "subtask names must be strings")
      result.subtasks.add s.getStr
  if n.hasKey("edges") and n["edges"].kind == JArray:
    for e in n["edges"].elems:
      if e.kind != JObject:
        raise newSchemaViolation("edges", "each edge must be an object")
      result.edges.add parsePlanEdge(e)

proc validateLibrary*(lib: MethodLibrary) =
  require(lib.version == 1, "version",
          "unsupported method library version: " & $lib.version)
  var ids = initHashSet[string]()
  var compounds = initHashSet[string]()
  for m in lib.methods:
    require(m.id.strip() != "", "id", "method id empty")
    require(m.id notin ids, "id", "duplicate method id: " & m.id)
    ids.incl m.id
    require(m.compound.strip() != "", "compound",
            "method " & m.id & ": empty compound task")
    require(m.rationale.strip() != "", "rationale",
            "method " & m.id & ": rationale required (why this decomposition)")
    require(m.subtasks.len > 0, "subtasks",
            "method " & m.id & ": no subtasks")
    require(m.compound notin compounds, "compound",
            "method " & m.id & ": duplicate compound " & m.compound)
    compounds.incl m.compound
    var seen = initHashSet[string]()
    for s in m.subtasks:
      require(s.strip() != "", "subtasks",
              "method " & m.id & ": empty subtask")
      require(s notin seen, "subtasks",
              "method " & m.id & ": duplicate subtask " & s)
      seen.incl s
    for e in m.edges:
      require(e.src in seen and e.dst in seen, "edges",
              "method " & m.id & ": edge endpoint outside subtasks: " &
              e.src & "->" & e.dst)
      require(e.src != e.dst, "edges",
              "method " & m.id & ": self edge on " & e.src)
    # intra-method cycle: refused at contract time (Kahn)
    var indeg = initTable[string, int]()
    for s in m.subtasks: indeg[s] = 0
    for e in m.edges: inc indeg[e.dst]
    var q: seq[string]
    for s in m.subtasks:
      if indeg[s] == 0: q.add s
    var visited = 0
    while q.len > 0:
      let x = q.pop()
      inc visited
      for e in m.edges:
        if e.src == x:
          dec indeg[e.dst]
          if indeg[e.dst] == 0: q.add e.dst
    require(visited == m.subtasks.len, "edges",
            "method " & m.id & ": dependency cycle inside method")

proc parseMethodLibrary*(n: JsonNode): MethodLibrary =
  require(n.kind == JObject, "library", "method library must be a JSON object")
  result.version = int(optInt(n, "version", 1))
  if n.hasKey("methods") and n["methods"].kind == JArray:
    for m in n["methods"].elems:
      if m.kind != JObject:
        raise newSchemaViolation("methods", "each method must be an object")
      result.methods.add parseHtnMethod(m)
  result.methods.sort(proc(a, b: HtnMethod): int = cmp(a.id, b.id))
  validateLibrary(result)
  result.digest = contentDigestJson(libraryToJson(result))

proc loadMethodLibrary*(path: string): MethodLibrary =
  parseMethodLibrary(parseJson(readFile(path)))

# ---------------------------------------------------------------------------
# Graph helpers
# ---------------------------------------------------------------------------

proc computeOrder*(nodes: seq[PlanNode], edges: seq[PlanEdge]): seq[string] =
  ## Deterministic Kahn: lexicographically smallest ready node first.
  var indeg = initTable[string, int]()
  var adj = initTable[string, seq[string]]()
  for n in nodes:
    indeg[n.nodeId] = 0
    adj[n.nodeId] = @[]
  for e in edges:
    if e.src notin indeg or e.dst notin indeg: continue
    adj[e.src].add e.dst
    inc indeg[e.dst]
  var q: seq[string]
  for n in nodes:
    if indeg[n.nodeId] == 0: q.add n.nodeId
  q.sort()
  while q.len > 0:
    let n = q[0]
    q.delete(0)
    result.add n
    for m in adj[n]:
      dec indeg[m]
      if indeg[m] == 0: q.add m
    q.sort()

proc validatePlan*(p: Plan) =
  var ids = initHashSet[string]()
  for n in p.nodes:
    require(n.nodeId.strip() != "", "node", "plan node with empty id")
    require(n.nodeId notin ids, "node", "duplicate plan node " & n.nodeId)
    ids.incl n.nodeId
  for e in p.edges:
    require(e.src in ids and e.dst in ids, "edges",
            "plan edge endpoint unknown: " & e.src & "->" & e.dst)
    require(e.src != e.dst, "edges", "plan self edge on " & e.src)
  let order = computeOrder(p.nodes, p.edges)
  require(order.len == p.nodes.len, "plan",
          "plan dependency graph contains a cycle")

proc planToJson*(p: Plan): JsonNode =
  var nodes = newJArray()
  for n in p.nodes:
    nodes.add %*{"node": n.nodeId, "compound": n.compound,
                 "primitive": n.primitive, "method": n.methodId,
                 "parent": n.parentId, "requirements": n.requirementIds,
                 "engine": n.engine}
  var edges = newJArray()
  for e in p.edges:
    edges.add %*{"from": e.src, "to": e.dst, "kind": toStr(e.kind),
                 "required_verdict": e.requiredVerdict}
  %*{"root": p.rootTask, "nodes": nodes, "edges": edges, "order": p.order,
     "library_digest": string(p.libraryDigest),
     "spec_digest": string(p.specDigest), "max_depth": p.maxDepthSeen}

proc planDigest*(p: Plan): Digest = contentDigestJson(planToJson(p))

proc primitiveIds*(p: Plan): seq[string] =
  for n in p.nodes:
    if n.primitive: result.add n.nodeId

proc findNode*(p: Plan, id: string): int =
  for i, n in p.nodes:
    if n.nodeId == id: return i
  -1

# ---------------------------------------------------------------------------
# Decomposition
# ---------------------------------------------------------------------------

proc decompose*(lib: MethodLibrary, spec: IrSpec, rootTask: string,
                budget: Budget = Budget()): Plan =
  ## Expand `rootTask` against the library. Deterministic; refuses cycles
  ## and budget overruns instead of truncating.
  var plan = Plan(rootTask: rootTask, libraryDigest: lib.digest,
                  specDigest: contentDigestJson(irSpecToJson(spec)))
  var reqIds: seq[string]
  for r in spec.requirementIds: reqIds.add string(r)

  var byCompound = initTable[string, int]()
  for i, m in lib.methods:
    if m.compound notin byCompound: byCompound[m.compound] = i

  var stack: seq[string]
  var edgeKeys = initHashSet[string]()

  proc addEdge(src, dst: string, kind: PlanEdgeKind, req: string) =
    let key = src & "\x1f" & dst & "\x1f" & toStr(kind)
    if key in edgeKeys: return
    edgeKeys.incl key
    plan.edges.add PlanEdge(src: src, dst: dst, kind: kind,
                            requiredVerdict: req)

  proc expand(nodeId, compound, parentId: string, depth: int) =
    if depth > int(budget.maxDepth):
      raise newBudgetExceeded("depth", int64(budget.maxDepth), int64(depth))
    if plan.nodes.len >= int(budget.maxCandidates):
      raise newBudgetExceeded("nodes", budget.maxCandidates,
                              int64(plan.nodes.len + 1))
    if compound in stack:
      var p = stack
      p.add compound
      raise newPlanCycle(p)
    var node = PlanNode(nodeId: nodeId, compound: compound, primitive: true,
                        methodId: "", parentId: parentId, engine: "none",
                        requirementIds: reqIds)
    if depth > plan.maxDepthSeen: plan.maxDepthSeen = depth
    if compound notin byCompound:
      plan.nodes.add node
      return
    let m = lib.methods[byCompound[compound]]
    node.primitive = false
    node.methodId = m.id
    node.engine = m.engine
    plan.nodes.add node
    var childIds: seq[string]
    for i in 0 ..< m.subtasks.len:
      childIds.add nodeId & "." & $(i + 1)
    stack.add compound
    for i, sub in m.subtasks:
      expand(childIds[i], sub, nodeId, depth + 1)
    stack.setLen(stack.len - 1)
    # A compound node is a MILESTONE: it is only satisfied once every
    # subtask is satisfied. Without these edges a failure deep inside one
    # branch would never block the next sibling, which would be an unsound
    # plan (work would run after its own prerequisite collapsed).
    for cid in childIds:
      addEdge(cid, nodeId, pekPrecondition, "sat")
    if m.sequential:
      for i in 0 ..< childIds.len - 1:
        addEdge(childIds[i], childIds[i + 1], pekOrdering, "sat")
    for e in m.edges:
      let ci = m.subtasks.find(e.src)
      let cj = m.subtasks.find(e.dst)
      if ci >= 0 and cj >= 0:
        addEdge(childIds[ci], childIds[cj], e.kind, e.requiredVerdict)

  expand("root", rootTask, "", 0)
  plan.order = computeOrder(plan.nodes, plan.edges)
  validatePlan(plan)
  result = plan

proc assertSpecUnchanged*(before, after: Digest) =
  ## The planner has no write path into an IrSpec. This is the machine check
  ## that the spec digest entering and leaving planning is identical (G4.6).
  if before != after:
    raise newException(PrometheusError,
      "planner changed the IrSpec digest: " & string(before) &
      " -> " & string(after))

# ---------------------------------------------------------------------------
# Readiness — the only predicate that may release work
# ---------------------------------------------------------------------------

proc verdictSatisfied*(required: string, state: TaskState): bool =
  ## Only a VERIFIED upstream satisfies a requirement. UNKNOWN, ERROR,
  ## UNSAT and ABORTED are never "good enough" (I2).
  required == "sat" and state == tsVerified

proc readyNodes*(p: Plan, states: Table[string, TaskState]): seq[string] =
  ## Primitive nodes in `planned` whose every incoming edge is satisfied.
  for n in p.nodes:
    if not n.primitive: continue
    if states.getOrDefault(n.nodeId, tsPlanned) != tsPlanned: continue
    var ok = true
    for e in p.edges:
      if e.dst != n.nodeId: continue
      if not verdictSatisfied(e.requiredVerdict,
                              states.getOrDefault(e.src, tsPlanned)):
        ok = false
        break
    if ok: result.add n.nodeId
  result.sort()

proc dependenciesSatisfied*(p: Plan, id: string,
                            states: Table[string, TaskState]): bool =
  for e in p.edges:
    if e.dst == id and
        not verdictSatisfied(e.requiredVerdict,
                             states.getOrDefault(e.src, tsPlanned)):
      return false
  true

# ---------------------------------------------------------------------------
# Failure cascade with an auditable cause chain
# ---------------------------------------------------------------------------

proc cascadeFrom*(p: Plan, failed: string): FailureCascade =
  var seen = initHashSet[string]()
  var queue = @[failed]
  while queue.len > 0:
    let cur = queue.pop()
    for e in p.edges:
      if e.src != cur: continue
      if e.dst in seen or e.dst == failed: continue
      seen.incl e.dst
      result.causes[e.dst] = cur
      result.reasons[e.dst] = "upstream_failed:" & failed
      queue.add e.dst
  for x in seen: result.blocked.add x
  result.blocked.sort()

proc causeChain*(c: FailureCascade, node: string): seq[string] =
  ## node -> ... -> root cause. Bounded to defend against a malformed map.
  var cur = node
  result.add cur
  var guard = 0
  while c.causes.hasKey(cur):
    cur = c.causes[cur]
    result.add cur
    inc guard
    if guard > 10_000: break
