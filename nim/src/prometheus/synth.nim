## M6 — proof-guided synthesis, narrowly: generate guarded units from an
## IrSpec slice, with every artifact bound back to IR node ids and
## constraint ids, and every failure an explicit abort.
##
## What this module really does: enumerates ONE candidate per requested unit
## and emits precondition guards. It does not invent algorithms, does not
## search a program space, and does not claim the emitted code is correct.
## The value is the CONTRACT: bindings, honest aborts, loose-spec detection,
## and no write path to verification results.
##
## Frozen outcomes (no fifth "probably fine"):
##   CANDIDATE | ABORTED_CONFLICT | ABORTED_SEARCH_SPACE | ABORTED_UNSAT
##   | ABORTED_BUDGET | SPEC_TOO_LOOSE
##
## A non-CANDIDATE artifact carries ZERO files: a half-product that "looks
## right" is exactly what G6.2 forbids.

import std/[algorithm, json, sets, strutils]
import ./core
import ./codec
import ./sha256

type
  SynthTarget* = enum
    stNim, stPython

  SynthOutcome* = enum
    soCandidate, soAbortedConflict, soAbortedSearchSpace, soAbortedUnsat,
    soAbortedBudget, soSpecTooLoose

  ExprKind* = enum
    exVar, exInt, exBin

  Expr* = ref object
    case kind*: ExprKind
    of exVar:
      name*: string
    of exInt:
      value*: int64
    of exBin:
      op*: string
      lhs*, rhs*: Expr

  SynthUnit* = object
    unitId*: string
    irSpecNodeIds*: seq[string]
    constraints*: seq[string]
    params*: seq[(string, string)]     ## (name, type)
    requires*: seq[Expr]

  SynthRequest* = object
    specId*: string
    target*: SynthTarget
    units*: seq[SynthUnit]
    conflicts*: seq[string]
    nodeBudget*: int

  SearchStats* = object
    nodesExplored*: int
    budget*: int
    hitLimit*: bool

  SynthFile* = object
    path*: string
    digest*: Digest
    content*: string

  Binding* = object
    unit*: string
    irSpecNodeIds*: seq[string]
    constraints*: seq[string]

  SynthesisArtifact* = object
    artifactId*: string
    targetLanguage*: string
    files*: seq[SynthFile]
    bindings*: seq[Binding]
    searchStats*: SearchStats
    outcome*: SynthOutcome
    abortReason*: string
    specDigest*: Digest

proc toStr*(o: SynthOutcome): string =
  case o
  of soCandidate: "CANDIDATE"
  of soAbortedConflict: "ABORTED_CONFLICT"
  of soAbortedSearchSpace: "ABORTED_SEARCH_SPACE"
  of soAbortedUnsat: "ABORTED_UNSAT"
  of soAbortedBudget: "ABORTED_BUDGET"
  of soSpecTooLoose: "SPEC_TOO_LOOSE"

proc toStr*(t: SynthTarget): string =
  case t
  of stNim: "nim"
  of stPython: "python"

# ---------------------------------------------------------------------------
# Expression builders + renderers
# ---------------------------------------------------------------------------

proc varE*(name: string): Expr = Expr(kind: exVar, name: name)
proc intE*(value: int64): Expr = Expr(kind: exInt, value: value)
proc binE*(op: string, lhs, rhs: Expr): Expr =
  Expr(kind: exBin, op: op, lhs: lhs, rhs: rhs)

proc render*(e: Expr, target: SynthTarget): string =
  ## Fully parenthesised so neither backend's precedence can change meaning.
  case e.kind
  of exVar: e.name
  of exInt: $e.value
  of exBin:
    "(" & render(e.lhs, target) & " " & e.op & " " &
      render(e.rhs, target) & ")"

proc validIdent*(s: string): bool =
  if s.len == 0: return false
  if s[0] notin {'a'..'z', 'A'..'Z', '_'}: return false
  for c in s:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}: return false
  true

# ---------------------------------------------------------------------------
# Emission
# ---------------------------------------------------------------------------

proc emitNim(u: SynthUnit): string =
  var lines: seq[string]
  var params: seq[string]
  for (n, t) in u.params: params.add n & ": " & t
  lines.add "proc guard_" & u.unitId & "(" & params.join(", ") & "): bool ="
  lines.add "  ## ir: " & u.irSpecNodeIds.join(",") &
            " | constraints: " & u.constraints.join(",")
  for c in u.requires:
    lines.add "  if not " & render(c, stNim) & ":"
    lines.add "    return false"
  lines.add "  true"
  lines.join("\n") & "\n"

proc emitPython(u: SynthUnit): string =
  var lines: seq[string]
  var params: seq[string]
  for (n, t) in u.params: params.add n & ": " & t
  lines.add "def guard_" & u.unitId & "(" & params.join(", ") & ") -> bool:"
  lines.add "    # ir: " & u.irSpecNodeIds.join(",") &
            " | constraints: " & u.constraints.join(",")
  for c in u.requires:
    lines.add "    if not " & render(c, stPython) & ":"
    lines.add "        return False"
  lines.add "    return True"
  lines.join("\n") & "\n"

proc sortedUnits(units: seq[SynthUnit]): seq[SynthUnit] =
  result = units
  result.sort(proc(a, b: SynthUnit): int = cmp(a.unitId, b.unitId))

proc requestDigest*(req: SynthRequest): Digest =
  var arr = newJArray()
  for u in sortedUnits(req.units):
    arr.add %*{"unit": u.unitId, "ir": u.irSpecNodeIds,
               "constraints": u.constraints}
  contentDigestJson(%*{"spec": req.specId, "target": toStr(req.target),
                       "units": arr})

proc artifactBody(a: SynthesisArtifact): JsonNode =
  var files = newJArray()
  for f in a.files:
    files.add %*{"path": f.path, "digest": string(f.digest)}
  var binds = newJArray()
  for b in a.bindings:
    binds.add %*{"unit": b.unit, "ir": b.irSpecNodeIds,
                 "constraints": b.constraints}
  %*{"target": a.targetLanguage, "files": files, "bindings": binds,
     "outcome": toStr(a.outcome), "abort": a.abortReason,
     "nodes_explored": a.searchStats.nodesExplored,
     "budget": a.searchStats.budget, "hit_limit": a.searchStats.hitLimit,
     "spec_digest": string(a.specDigest)}

proc artifactDigest*(a: SynthesisArtifact): Digest =
  contentDigestJson(artifactBody(a))

# ---------------------------------------------------------------------------
# Synthesis
# ---------------------------------------------------------------------------

proc synth*(req: SynthRequest): SynthesisArtifact =
  result.targetLanguage = toStr(req.target)
  result.specDigest = requestDigest(req)
  result.searchStats = SearchStats(nodesExplored: 0,
    budget: req.nodeBudget, hitLimit: false)

  var seen = initHashSet[string]()
  var anyConstraint = false
  var anyRequire = false
  var looseSubjects: seq[SynthUnit]
  for u in req.units:
    if not validIdent(u.unitId):
      raise newSchemaViolation("unitId",
        "unit id is not an identifier: " & u.unitId)
    if u.unitId in seen:
      raise newSchemaViolation("unitId", "duplicate unit id: " & u.unitId)
    seen.incl u.unitId
    if u.constraints.len > 0: anyConstraint = true
    if u.requires.len > 0: anyRequire = true
    if u.irSpecNodeIds.len == 0 or u.constraints.len == 0:
      looseSubjects.add u

  if req.conflicts.len > 0:
    result.outcome = soAbortedConflict
    result.abortReason = "spec-conflict:" & req.conflicts[0]
    return
  if req.units.len == 0:
    result.outcome = soAbortedSearchSpace
    result.abortReason = "no-units"
    return
  if not anyConstraint and not anyRequire:
    result.outcome = soSpecTooLoose
    result.abortReason = "no-verifiable-property"
    return
  if req.nodeBudget <= 0 or req.units.len > req.nodeBudget:
    result.outcome = soAbortedBudget
    result.searchStats.nodesExplored = req.nodeBudget
    result.searchStats.hitLimit = true
    result.abortReason = "node-budget:" & $req.units.len & ">" & $req.nodeBudget
    return
  if looseSubjects.len > 0:
    # A unit with no IR binding is an orphan; emitting it would be an
    # unaccountable artifact. Refuse instead of producing a mixture.
    result.outcome = soAbortedSearchSpace
    result.abortReason = "unbound-unit:" & looseSubjects[0].unitId
    return

  result.searchStats.nodesExplored = req.units.len
  for u in sortedUnits(req.units):
    let content = if req.target == stNim: emitNim(u) else: emitPython(u)
    let name = if req.target == stNim:
                 "guard_" & u.unitId & ".nim"
               else: "guard_" & u.unitId & ".py"
    result.files.add SynthFile(path: name,
      digest: Digest(sha256Hex(content)), content: content)
    result.bindings.add Binding(unit: u.unitId,
      irSpecNodeIds: u.irSpecNodeIds, constraints: u.constraints)
  result.outcome = soCandidate
  let d = artifactDigest(result)
  result.artifactId = "art-" & string(d)[0 .. 11]

# ---------------------------------------------------------------------------
# Validation — the artifact must be as honest as the process
# ---------------------------------------------------------------------------

proc orphanReport*(a: SynthesisArtifact): seq[string] =
  for f in a.files:
    var matched = false
    for b in a.bindings:
      if f.path.contains(b.unit): matched = true
    if not matched: result.add "orphan-file:" & f.path
  for b in a.bindings:
    if b.irSpecNodeIds.len == 0: result.add "unbound-unit:" & b.unit
    if b.constraints.len == 0: result.add "unconstrained-unit:" & b.unit
    var seenFile = false
    for f in a.files:
      if f.path.contains(b.unit): seenFile = true
    if not seenFile: result.add "binding-without-file:" & b.unit

proc validateArtifact*(a: SynthesisArtifact) =
  ## Machine gate for G6.1/G6.2. Aborted artifacts must be empty; candidate
  ## artifacts must be fully bound and byte-honest.
  for f in a.files:
    require(f.content.len > 0, "file", "empty synthesized file " & f.path)
    require(Digest(sha256Hex(f.content)) == f.digest, "file",
            "file digest does not match content: " & f.path)
  if a.outcome != soCandidate:
    require(a.files.len == 0, "outcome",
            "aborted artifact must not ship half-products: " & toStr(a.outcome))
    require(a.abortReason.len > 0, "abort",
            "aborted artifact must name the reason")
  else:
    require(a.files.len == a.bindings.len, "bindings",
            "candidate artifact has unbound files")
    let orphans = a.orphanReport()
    require(orphans.len == 0, "bindings", orphans.join(", "))
