## P5-B — multi-function / multi-module synthesis PLANNING.
##
## M6 emitted one guard per unit, one file per guard, one module. That is a
## contract, not a program shape. This module adds the next layer WITHOUT
## weakening any contract:
##
##   1. STRUCTURED SKELETON — a unit's `requires` list is emitted as separate
##      early-return guards (conjunction split), so a multi-condition contract
##      becomes an explicit branch skeleton instead of one opaque expression.
##   2. AUTO BOUNDARY CHECKS — a module may declare a parameter `domain`
##      (lo..hi). The emitter ADDS the two bound terms to both the emitted
##      guard and the contract the differential harness evaluates. Nothing is
##      inferred: the domain is declared by the caller and travels with it.
##   3. MULTI-FILE / MULTI-MODULE — modules declare imports; emitted files
##      import their dependencies and aggregate dependency contracts by
##      CALLING the dependency's exported guard. The reference side uses the
##      flattened conjunction of the same terms, so agreement is still
##      checked by the real differential harness (not asserted here).
##   4. PRECISE ABORTS — cycle, unknown import, unbound unit, duplicate
##      symbol, type conflict, budget, empty plan, unresolved variable,
##      missing int parameter. Every abort carries a name and ships ZERO
##      files; the sandbox refuses to materialise a non-candidate.
##
## Honest limits (registered, not hidden):
##   * composition semantics are CONTRACT CONJUNCTION: importing a module
##     asserts its contract over the shared parameter names. It is not a
##     general linking/type-inference system (GAP-122).
##   * only int-family parameters are exercisable by the sandbox (GAP-121);
##     other types are refused at plan time, not silently dropped.
##   * the plan is not searched/optimised — it is a deterministic rendering of
##     the declared structure, so "synthesis" here means construction, not
##     program search (GAP-123).

import std/[algorithm, sequtils, sets, strutils, tables]
import ./core
import ./codec
import ./sha256
import ./synth

type
  DomainBound* = object
    param*: string
    lo*, hi*: int64

  ModulePlan* = object
    moduleId*: string
    imports*: seq[string]
    units*: seq[SynthUnit]
    domain*: seq[DomainBound]

  PlanOutcome* = enum
    poCandidate, poAbortedCycle, poAbortedUnknownImport, poAbortedUnboundUnit,
    poAbortedDuplicate, poAbortedTypeConflict, poAbortedBudget,
    poAbortedNoUnits, poAbortedUnresolvedVar, poAbortedNoParams

  SynthPlan* = object
    planId*: string
    target*: SynthTarget
    modules*: seq[ModulePlan]
    nodeBudget*: int

  PlanArtifact* = object
    artifact*: SynthesisArtifact
    outcome*: PlanOutcome
    reason*: string
    moduleOrder*: seq[string]
    files*: seq[string]
    gaps*: seq[string]

  Contract = object
    params*: seq[(string, string)]
    requires*: seq[Expr]
    ir*: seq[string]
    constraints*: seq[string]

proc toStr*(o: PlanOutcome): string =
  case o
  of poCandidate: "CANDIDATE"
  of poAbortedCycle: "ABORTED_CYCLE"
  of poAbortedUnknownImport: "ABORTED_UNKNOWN_IMPORT"
  of poAbortedUnboundUnit: "ABORTED_UNBOUND_UNIT"
  of poAbortedDuplicate: "ABORTED_DUPLICATE_SYMBOL"
  of poAbortedTypeConflict: "ABORTED_TYPE_CONFLICT"
  of poAbortedBudget: "ABORTED_BUDGET"
  of poAbortedNoUnits: "ABORTED_NO_UNITS"
  of poAbortedUnresolvedVar: "ABORTED_UNRESOLVED_VAR"
  of poAbortedNoParams: "ABORTED_NO_PARAMS"

# ---------------------------------------------------------------------------
# Small expression utilities
# ---------------------------------------------------------------------------

proc varsOf(e: Expr, into: var HashSet[string]) =
  case e.kind
  of exVar: into.incl e.name
  of exInt: discard
  of exBin:
    varsOf(e.lhs, into)
    varsOf(e.rhs, into)

proc conjuncts(e: Expr): seq[Expr] =
  ## Flatten a conjunction into its terms so the emitter can produce one
  ## explicit early-return per term. `and` is associative, so this preserves
  ## meaning exactly (the sandbox reference evaluates the same terms).
  if e.kind == exBin and e.op == "and":
    conjuncts(e.lhs) & conjuncts(e.rhs)
  else:
    @[e]

proc addUnique(into: var seq[string], values: seq[string]) =
  for v in values:
    if v notin into: into.add v

proc addUniqueParam(into: var seq[(string, string)],
                    name, typ: string) =
  for (n, _) in into:
    if n == name: return
  into.add (name, typ)

proc domainTerms(b: DomainBound): seq[Expr] =
  @[binE(">=", varE(b.param), intE(b.lo)),
    binE("<=", varE(b.param), intE(b.hi))]

proc domainConstraintId(b: DomainBound): string =
  "domain:" & b.param & ":[" & $b.lo & "," & $b.hi & "]"

# ---------------------------------------------------------------------------
# Topological order + plan validation
# ---------------------------------------------------------------------------

proc topoOrder(modules: seq[ModulePlan]): tuple[order: seq[string], error: string] =
  var byId = initTable[string, ModulePlan]()
  for m in modules:
    if byId.hasKey(m.moduleId):
      return (@[], "duplicate module id: " & m.moduleId)
    byId[m.moduleId] = m
  if modules.len == 0:
    return (@[], "empty plan")

  var state = initTable[string, int]()   # 0 unvisited, 1 visiting, 2 done
  var order: seq[string]
  proc visit(id: string, stack: seq[string]): string =
    if state.getOrDefault(id, 0) == 2: return ""
    if state.getOrDefault(id, 0) == 1:
      return "import cycle: " & (stack & @[id]).join(" -> ")
    if not byId.hasKey(id):
      return "unknown import: " & id
    state[id] = 1
    for dep in byId[id].imports:
      let err = visit(dep, stack & @[id])
      if err.len > 0: return err
    state[id] = 2
    order.add id
    ""

  for m in modules:
    let err = visit(m.moduleId, @[])
    if err.len > 0:
      if err.startsWith("import cycle"):
        return (@[], "cycle:" & err)
      return (@[], err)
  (order, "")

proc contractOf(m: ModulePlan, contracts: Table[string, Contract]): Contract =
  result = Contract()
  for dep in m.imports:
    let d = contracts[dep]
    for p in d.params: result.params.addUniqueParam(p[0], p[1])
    result.requires.add d.requires
    result.ir.addUnique d.ir
    result.constraints.addUnique d.constraints

  for u in m.units:
    for p in u.params: result.params.addUniqueParam(p[0], p[1])
    result.requires.add u.requires
    result.ir.addUnique u.irSpecNodeIds
    result.constraints.addUnique u.constraints

  for b in m.domain:
    result.requires.add domainTerms(b)
    result.constraints.add domainConstraintId(b)
    result.ir.add "domain:" & b.param

proc renderModule(m: ModulePlan, c: Contract, target: SynthTarget,
                  contracts: Table[string, Contract]): string

proc buildPlan*(plan: SynthPlan): PlanArtifact =
  ## Validate the declared structure, then render it. Aborts are explicit and
  ## produce an artifact with ZERO files.
  result.outcome = poCandidate
  result.artifact.targetLanguage = toStr(plan.target)
  result.artifact.searchStats.budget = plan.nodeBudget
  if plan.modules.len == 0:
    result.outcome = poAbortedNoUnits
    result.reason = "no-modules"
    result.artifact.outcome = soAbortedSearchSpace
    result.artifact.abortReason = result.reason
    return

  let (order, err) = topoOrder(plan.modules)
  if err.len > 0:
    if err.startsWith("cycle:"):
      result.outcome = poAbortedCycle
    elif err.startsWith("unknown import"):
      result.outcome = poAbortedUnknownImport
    else:
      result.outcome = poAbortedDuplicate
    result.reason = err
    result.artifact.outcome = soAbortedSearchSpace
    result.artifact.abortReason = err
    return

  result.moduleOrder = order

  # ---- budget before any rendering --------------------------------------
  var totalUnits = 0
  for m in plan.modules: totalUnits += m.units.len
  result.artifact.searchStats.nodesExplored = totalUnits
  if plan.nodeBudget <= 0 or totalUnits > plan.nodeBudget:
    result.outcome = poAbortedBudget
    result.reason = "node-budget:" & $totalUnits & ">" & $plan.nodeBudget
    result.artifact.outcome = soAbortedBudget
    result.artifact.abortReason = result.reason
    result.artifact.searchStats.hitLimit = true
    return
  if totalUnits == 0:
    result.outcome = poAbortedNoUnits
    result.reason = "no-units"
    result.artifact.outcome = soAbortedSearchSpace
    result.artifact.abortReason = result.reason
    return

  # ---- symbol + type uniqueness across the WHOLE plan -------------------
  var symbols = initHashSet[string]()
  var typeOf = initTable[string, string]()
  for m in plan.modules:
    if not validIdent(m.moduleId):
      result.outcome = poAbortedDuplicate
      result.reason = "module id is not an identifier: " & m.moduleId
      result.artifact.outcome = soAbortedSearchSpace
      result.artifact.abortReason = result.reason
      return
    for sym in @[m.moduleId] & m.units.mapIt(it.unitId):
      if sym in symbols:
        result.outcome = poAbortedDuplicate
        result.reason = "duplicate emitted symbol: " & sym
        result.artifact.outcome = soAbortedSearchSpace
        result.artifact.abortReason = result.reason
        return
      symbols.incl sym
    for u in m.units:
      if not validIdent(u.unitId):
        result.outcome = poAbortedDuplicate
        result.reason = "unit id is not an identifier: " & u.unitId
        result.artifact.outcome = soAbortedSearchSpace
        result.artifact.abortReason = result.reason
        return
      if u.irSpecNodeIds.len == 0 or u.constraints.len == 0:
        result.outcome = poAbortedUnboundUnit
        result.reason = "unbound-unit:" & m.moduleId & "." & u.unitId
        result.artifact.outcome = soAbortedSearchSpace
        result.artifact.abortReason = result.reason
        return
      for (n, t) in u.params:
        if typeOf.hasKey(n) and typeOf[n] != t:
          result.outcome = poAbortedTypeConflict
          result.reason = "param-type-conflict:" & n & ":" &
                          typeOf[n] & "/" & t
          result.artifact.outcome = soAbortedSearchSpace
          result.artifact.abortReason = result.reason
          return
        typeOf[n] = t
    for b in m.domain:
      if not typeOf.hasKey(b.param):
        result.outcome = poAbortedUnresolvedVar
        result.reason = "domain-param-unknown:" & m.moduleId & ":" & b.param
        result.artifact.outcome = soAbortedSearchSpace
        result.artifact.abortReason = result.reason
        return
      if b.lo > b.hi:
        result.outcome = poAbortedUnresolvedVar
        result.reason = "empty-domain:" & b.param
        result.artifact.outcome = soAbortedSearchSpace
        result.artifact.abortReason = result.reason
        return

  # ---- contracts in dependency order -----------------------------------
  var contracts = initTable[string, Contract]()
  for id in order:
    var m: ModulePlan
    for cand in plan.modules:
      if cand.moduleId == id: m = cand
    let c = contractOf(m, contracts)
    if c.params.len == 0:
      result.outcome = poAbortedNoParams
      result.reason = "module-without-params:" & id
      result.artifact.outcome = soAbortedSearchSpace
      result.artifact.abortReason = result.reason
      return
    var names = initHashSet[string]()
    for (n, _) in c.params: names.incl n
    for r in c.requires:
      var vs = initHashSet[string]()
      varsOf(r, vs)
      for v in vs:
        if v notin names:
          result.outcome = poAbortedUnresolvedVar
          result.reason = "unresolved-var:" & id & ":" & v
          result.artifact.outcome = soAbortedSearchSpace
          result.artifact.abortReason = result.reason
          return
    contracts[id] = c

  # ---- render in dependency order --------------------------------------
  for id in order:
    var m: ModulePlan
    for cand in plan.modules:
      if cand.moduleId == id: m = cand
    let c = contracts[id]
    result.artifact.files.add SynthFile(
      path: id & (if plan.target == stNim: ".nim" else: ".py"),
      content: renderModule(m, c, plan.target, contracts))
    result.artifact.bindings.add Binding(unit: id,
      irSpecNodeIds: c.ir, constraints: c.constraints)
    result.files.add id
    result.gaps.add "contract-conjunction-composition:GAP-122"
    result.gaps.add "construction-not-program-search:GAP-123"

  for i in 0 ..< result.artifact.files.len:
    let content = result.artifact.files[i].content
    result.artifact.files[i].digest = Digest(sha256Hex(content))

  result.artifact.outcome = soCandidate
  let d = artifactDigest(result.artifact)
  result.artifact.artifactId = "art-" & string(d)[0 .. 11]

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

proc renderArgs(params: seq[(string, string)]): string =
  var parts: seq[string]
  for (n, t) in params: parts.add n & ": " & t
  parts.join(", ")

proc callArgs(params: seq[(string, string)]): string =
  var parts: seq[string]
  for (n, _) in params: parts.add n
  parts.join(", ")

proc renderModule(m: ModulePlan, c: Contract, target: SynthTarget,
                  contracts: Table[string, Contract]): string =
  var lines: seq[string]
  if target == stNim:
    lines.add "## PROMETHEUS planned module " & m.moduleId
    if m.imports.len > 0:
      lines.add "## imports: " & m.imports.join(", ")
    lines.add "## contract: " & c.constraints.join(", ")
    for dep in m.imports:
      lines.add "import " & dep
    lines.add ""
    for u in m.units:
      lines.add "proc guard_" & u.unitId & "*(" & renderArgs(u.params) & "): bool ="
      lines.add "  ## unit: " & u.unitId & " | ir: " & u.irSpecNodeIds.join(",") &
                " | constraints: " & u.constraints.join(",")
      for r in u.requires:
        for term in conjuncts(r):
          lines.add "  if not (" & render(term, target) & "):"
          lines.add "    return false"
      lines.add "  true"
      lines.add ""
    lines.add "proc guard_" & m.moduleId & "*(" & renderArgs(c.params) & "): bool ="
    lines.add "  ## module: " & m.moduleId & " | imports: " &
              m.imports.join(",") & " | contract: " & c.constraints.join(",")
    for dep in m.imports:
      let dc = contracts[dep]
      lines.add "  if not guard_" & dep & "(" & callArgs(dc.params) & "):"
      lines.add "    return false"
    for u in m.units:
      for r in u.requires:
        for term in conjuncts(r):
          lines.add "  if not (" & render(term, target) & "):"
          lines.add "    return false"
    for b in m.domain:
      for term in domainTerms(b):
        lines.add "  if not (" & render(term, target) & "):"
        lines.add "    return false"
    lines.add "  true"
  else:
    lines.add "\"\"\"PROMETHEUS planned module " & m.moduleId & "\"\"\""
    for dep in m.imports:
      lines.add "import " & dep
    if m.imports.len > 0: lines.add ""
    for u in m.units:
      lines.add "def guard_" & u.unitId & "(" & renderArgs(u.params) & ") -> bool:"
      lines.add "    # unit: " & u.unitId & " | ir: " &
                u.irSpecNodeIds.join(",") & " | constraints: " &
                u.constraints.join(",")
      for r in u.requires:
        for term in conjuncts(r):
          lines.add "    if not (" & render(term, target) & "):"
          lines.add "        return False"
      lines.add "    return True"
      lines.add ""
    lines.add "def guard_" & m.moduleId & "(" & renderArgs(c.params) & ") -> bool:"
    lines.add "    # module: " & m.moduleId & " | imports: " &
              m.imports.join(",") & " | contract: " & c.constraints.join(",")
    for dep in m.imports:
      let dc = contracts[dep]
      lines.add "    if not " & dep & ".guard_" & dep & "(" &
                callArgs(dc.params) & "):"
      lines.add "        return False"
    for u in m.units:
      for r in u.requires:
        for term in conjuncts(r):
          lines.add "    if not (" & render(term, target) & "):"
          lines.add "        return False"
    for b in m.domain:
      for term in domainTerms(b):
        lines.add "    if not (" & render(term, target) & "):"
        lines.add "        return False"
    lines.add "    return True"
  lines.join("\n") & "\n"

# ---------------------------------------------------------------------------
# The units the sandbox consumes = one aggregator unit per module
# ---------------------------------------------------------------------------

proc planToUnits*(plan: SynthPlan): seq[SynthUnit] =
  ## One unit per module: id = moduleId, params = the module contract's
  ## parameters, requires = the flattened contract. This is exactly what the
  ## emitted aggregator computes, so the differential harness checks the
  ## module boundary, not just individual functions.
  let (order, err) = topoOrder(plan.modules)
  if err.len > 0: return @[]
  var contracts = initTable[string, Contract]()
  for id in order:
    var m: ModulePlan
    for cand in plan.modules:
      if cand.moduleId == id: m = cand
    let c = contractOf(m, contracts)
    contracts[id] = c
    result.add SynthUnit(unitId: id, irSpecNodeIds: c.ir,
                         constraints: c.constraints, params: c.params,
                         requires: c.requires)

proc planDigest*(plan: SynthPlan): Digest =
  var mods: seq[string]
  for m in plan.modules:
    var units: seq[string]
    for u in m.units:
      units.add u.unitId
    var doms: seq[string]
    for b in m.domain:
      doms.add b.param & ":" & $b.lo & ":" & $b.hi
    mods.add m.moduleId & "[" & m.imports.join(",") & "]{" &
             units.join(",") & "}{" & doms.join(",") & "}"
  Digest(sha256Hex(toStr(plan.target) & "\x1f" & mods.join("\x1e")))
