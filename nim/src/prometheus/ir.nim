## Core IR skeleton & requirement/constraint traceability model.
##
## Goal 4: the language-agnostic interchange object between
##   Phase 2 (Language Intelligence) and Phase 3 (Reasoning & Planning).
##
## An IrSpec binds together:
##   * goal        — what operation is intended (canonical JSON expr)
##   * inputs/outputs — IO boundary
##   * hard/soft constraints — references into the Constraint registry;
##     csHard constraints may NEVER be relaxed silently downstream
##   * pre/postconditions — references to other spec ids or expr refs
##   * requirementIds — upstream Requirement traceability
##   * evidenceIds   — ledger entries backing claims about this spec
##   * provenance    — where this spec came from, at which version
##   * gaps/conflicts— EXPLICIT unresolved items; nothing is guessed
##
## Contract:
##   * structural violations (missing id, bad JSON, missing provenance)
##     raise SchemaViolation — rejected before entering core.
##   * semantic gaps (unknown constraint ref, unknown precondition,
##     duplicate ids, strength mismatch) are RECORDED in gaps/conflicts —
##     the IR layer marks them and lets upstream clarification or the
##     reasoning layer block; it never silently patches them.
##
## Status: VERIFIED by nim/tests/test_prometheus.nim ir suite.

import std/[json, sets, strutils, tables]
import ./core

type
  IrSpec* = object
    id*: string
    rev*: uint32                    ## spec revision; bump on any change
    goalJson*: string               ## canonical JSON describing the goal
    inputs*, outputs*: seq[string]
    hardConstraints*, softConstraints*: seq[string]  ## constraint ids
    preconditions*, postconditions*: seq[string]     ## spec ids / expr refs
    requirementIds*: seq[RequirementId]
    evidenceIds*: seq[string]
    provenance*: Provenance
    gaps*: seq[string]              ## explicit unresolved items
    conflicts*: seq[string]         ## detected contradictions

proc newIrSpec*(id: string, goalJson: string,
                provenance: Provenance): IrSpec =
  result = IrSpec(id: id, rev: 1, goalJson: goalJson,
                  provenance: provenance)

proc validateIrSpec*(s: IrSpec,
                     constraintRegistry: Table[string, Constraint],
                     knownSpecIds: seq[string]) =
  ## Structural gate — raises SchemaViolation on illegal shapes.
  ## Semantic issues are appended to s.gaps/s.conflicts (caller sees them).
  require(s.id.strip() != "", "id", "IrSpec.id empty")
  require(canonicalJsonOk(s.goalJson), "goalJson",
         "IrSpec " & s.id & ": goal is not valid JSON")
  validateProvenance(s.provenance, "IrSpec " & s.id)

proc analyzeIrSpec*(s: var IrSpec,
                    constraintRegistry: Table[string, Constraint],
                    knownSpecIds: seq[string]) =
  ## Fill gaps/conflicts — the honest "what is NOT yet proven" report.
  ## Never mutates constraints, requirements, or goal content.
  s.gaps.setLen(0)
  s.conflicts.setLen(0)
  let knownSpecs = toHashSet(knownSpecIds)

  # --- constraint references ---------------------------------------------
  var seenConstraints = initHashSet[string]()
  var exprOwner = initTable[string, string]()   ## expr -> constraint id
  for cid in s.hardConstraints & s.softConstraints:
    if cid in seenConstraints:
      s.conflicts.add "duplicate-constraint:" & cid
      continue
    seenConstraints.incl cid
    if cid notin constraintRegistry:
      s.gaps.add "unknown-constraint:" & cid
      continue
    let c = constraintRegistry[cid]
    # strength consistency: same expr must not appear with mixed strength
    if c.expr in exprOwner and exprOwner[c.expr] != cid:
      s.conflicts.add "shared-expr-different-constraint:" & c.expr
    else:
      exprOwner[c.expr] = cid
    # a hard constraint id listed under softConstraints is a downgrade
    # attempt — flag it, never allow silently.
    if c.strength == csHard and cid in s.softConstraints:
      s.conflicts.add "hard-constraint-declared-soft:" & cid
    if c.strength == csSoft and cid in s.hardConstraints:
      s.conflicts.add "soft-constraint-declared-hard:" & cid

  # --- precondition references --------------------------------------------
  for pre in s.preconditions:
    # precondition may be "spec:<id>" or an expr ref "expr:<id>"
    if pre.startsWith("spec:"):
      let pid = pre[5 .. ^1]
      if pid notin knownSpecs:
        s.gaps.add "unknown-precondition-spec:" & pid

  # --- traceability ---------------------------------------------------------
  if s.requirementIds.len == 0:
    s.gaps.add "no-requirement-traceability"
  for rid in s.requirementIds:
    if string(rid).strip() == "":
      s.gaps.add "empty-requirement-id"

  # --- IO boundary ------------------------------------------------------------
  if s.inputs.len == 0 and s.outputs.len == 0:
    s.gaps.add "empty-io-boundary"

proc hasHardConflicts*(s: IrSpec): bool =
  ## True if any recorded conflict involves hard constraints —
  ## reasoning layer MUST block downstream work on these.
  for c in s.conflicts:
    if c.startsWith("hard-constraint") or c.startsWith("duplicate"):
      return true
  false

proc isClean*(s: IrSpec): bool =
  ## No gaps AND no conflicts — the only state downstream may treat
  ## as fully specified. Anything else is UNVERIFIED by definition.
  s.gaps.len == 0 and s.conflicts.len == 0
