## Canonical JSON + versioned envelope codec.
##
## Pillar 1 support: serialization must preserve type, version and
## provenance across module boundaries — no dropped fields, no semantic
## drift. Status: NOT_EXECUTED.

import std/[json, jsonutils, options, strutils, tables]
import ./core
import ./ir
import ./sha256

# ---------------------------------------------------------------------------
# Canonical JSON — sorted keys, compact separators, deterministic numbers.
# ---------------------------------------------------------------------------

proc canon*(n: JsonNode): string =
  case n.kind
  of JNull: result = "null"
  of JBool: result = (if n.getBool: "true" else: "false")
  of JInt: result = $n.getInt
  of JFloat: result = $n.getFloat
  of JString: result = $n              ## $JsonNode escapes correctly
  of JArray:
    result = "["
    for i, item in n.elems:
      if i > 0: result.add ','
      result = result & canon(item)
    result.add ']'
  of JObject:
    var keys: seq[string]
    for k, _ in n.pairs: keys.add k
    # insertion sort — canonical key order, no std/algorithm dependency
    for i in 1 ..< keys.len:
      var j = i
      while j > 0 and keys[j] < keys[j-1]:
        swap(keys[j], keys[j-1])
        dec j
    result = "{"
    var first = true
    for k in keys:
      if not first: result.add ','
      first = false
      result = result & canon(%k) & ":" & canon(n[k])
    result.add '}'

proc canonicalJsonOf*(obj: JsonNode): string = canon(obj)

proc contentDigestJson*(obj: JsonNode): Digest =
  Digest(sha256Hex(canon(obj)))

# ---------------------------------------------------------------------------
# Field access helpers — every missing/mistyped field is a SchemaViolation.
# ---------------------------------------------------------------------------

proc field*(n: JsonNode, name: string): JsonNode =
  if not n.hasKey(name):
    raise newSchemaViolation(name, "missing required field: " & name)
  n[name]

proc reqStr*(n: JsonNode, name: string): string =
  let f = n.field(name)
  if f.kind != JString:
    raise newSchemaViolation(name, "field " & name & " must be a string")
  f.getStr

proc optStr*(n: JsonNode, name: string, default: string = ""): string =
  if n.hasKey(name) and n[name].kind == JString: n[name].getStr else: default

proc reqInt*(n: JsonNode, name: string): int64 =
  let f = n.field(name)
  if f.kind != JInt:
    raise newSchemaViolation(name, "field " & name & " must be an int")
  f.getInt

proc optInt*(n: JsonNode, name: string, default: int64 = 0): int64 =
  if n.hasKey(name) and n[name].kind == JInt: n[name].getInt else: default

proc reqObj*(n: JsonNode, name: string): JsonNode =
  let f = n.field(name)
  if f.kind != JObject:
    raise newSchemaViolation(name, "field " & name & " must be an object")
  f

proc optObj*(n: JsonNode, name: string): JsonNode =
  if n.hasKey(name) and n[name].kind == JObject: n[name] else: newJNull()

# ---------------------------------------------------------------------------
# Provenance + Version codec
# ---------------------------------------------------------------------------

proc versionToJson*(v: Version): JsonNode =
  %*{"major": int(v.major), "minor": int(v.minor),
     "patch": int(v.patch), "build": v.build}

proc parseVersion*(n: JsonNode): Version =
  result.major = uint32(reqInt(n, "major"))
  result.minor = uint32(reqInt(n, "minor"))
  result.patch = uint32(reqInt(n, "patch"))
  result.build = optStr(n, "build")

proc provenanceToJson*(p: Provenance): JsonNode =
  %*{"source": p.source, "version": versionToJson(p.version)}

proc parseProvenance*(n: JsonNode): Provenance =
  result.source = reqStr(n, "source")
  result.version = parseVersion(n.reqObj("version"))

# ---------------------------------------------------------------------------
# P1 record codecs — toJson / parse pairs. Parse NEVER defaults a required
# field; absence is a SchemaViolation, not a silent zero.
# ---------------------------------------------------------------------------

proc requirementToJson*(r: Requirement): JsonNode =
  %*{"id": string(r.id), "text": r.text,
     "kind": $r.kind, "provenance": provenanceToJson(r.provenance)}

proc parseRequirementKind*(s: string): RequirementKind =
  case s
  of "functional": rkFunctional
  of "constraint": rkConstraint
  of "quality": rkQuality
  else: raise newSchemaViolation("kind", "bad RequirementKind: " & s)

proc parseRequirement*(n: JsonNode): Requirement =
  result.id = RequirementId(reqStr(n, "id"))
  result.text = reqStr(n, "text")
  result.kind = parseRequirementKind(reqStr(n, "kind"))
  result.provenance = parseProvenance(n.reqObj("provenance"))
  validateRequirement(result)

proc constraintStrengthToJson*(s: ConstraintStrength): string =
  (if s == csHard: "hard" else: "soft")

proc parseConstraintStrength*(s: string): ConstraintStrength =
  case s
  of "hard": csHard
  of "soft": csSoft
  else: raise newSchemaViolation("strength", "bad ConstraintStrength: " & s)

proc constraintToJson*(c: Constraint): JsonNode =
  %*{"id": c.id, "expr": c.expr,
     "strength": constraintStrengthToJson(c.strength),
     "provenance": provenanceToJson(c.provenance)}

proc parseConstraint*(n: JsonNode): Constraint =
  result.id = reqStr(n, "id")
  result.expr = reqStr(n, "expr")
  result.strength = parseConstraintStrength(reqStr(n, "strength"))
  result.provenance = parseProvenance(n.reqObj("provenance"))
  validateConstraint(result)

proc taskNodeToJson*(t: TaskNode): JsonNode =
  %*{"id": string(t.id), "title": t.title, "specRef": t.specRef,
     "state": toStr(t.state), "iteration": int(t.iteration),
     "provenance": provenanceToJson(t.provenance)}

proc parseTaskNode*(n: JsonNode): TaskNode =
  result.id = TaskId(reqStr(n, "id"))
  result.title = reqStr(n, "title")
  result.specRef = reqStr(n, "specRef")
  result.state = parseTaskState(optStr(n, "state", "planned"))
  result.iteration = uint32(optInt(n, "iteration", 0))
  result.provenance = parseProvenance(n.reqObj("provenance"))
  validateTaskNode(result)

proc depKindToJson*(k: DepKind): string = (if k == dkData: "data" else: "control")

proc parseDepKind*(s: string): DepKind =
  case s
  of "data": dkData
  of "control": dkControl
  else: raise newSchemaViolation("kind", "bad DepKind: " & s)

proc depEdgeToJson*(e: DepEdge): JsonNode =
  %*{"src": string(e.src), "dst": string(e.dst), "kind": depKindToJson(e.kind)}

proc parseDepEdge*(n: JsonNode): DepEdge =
  result.src = TaskId(reqStr(n, "src"))
  result.dst = TaskId(reqStr(n, "dst"))
  result.kind = parseDepKind(optStr(n, "kind", "data"))

proc irNodeToJson*(x: IRNode): JsonNode =
  %*{"id": x.id, "kind": x.kind, "payload": parseJson(x.payloadJson),
     "schemaRef": x.schemaRef, "parents": x.parents,
     "provenance": provenanceToJson(x.provenance)}

proc parseIRNode*(n: JsonNode): IRNode =
  result.id = reqStr(n, "id")
  result.kind = reqStr(n, "kind")
  result.payloadJson = canon(n.reqObj("payload"))
  result.schemaRef = reqStr(n, "schemaRef")
  if n.hasKey("parents") and n["parents"].kind == JArray:
    for p in n["parents"].elems:
      if p.kind == JString: result.parents.add p.getStr
      else: raise newSchemaViolation("parents", "parent refs must be strings")
  result.provenance = parseProvenance(n.reqObj("provenance"))
  validateIRNode(result)

# ---------------------------------------------------------------------------
# IrSpec codec (P4 hand-off object — Goal 4)
# ---------------------------------------------------------------------------

proc irSpecToJson*(s: IrSpec): JsonNode =
  var reqs = newJArray()
  for r in s.requirementIds: reqs.add %string(r)
  var evs = newJArray()
  for e in s.evidenceIds: evs.add %e
  var gaps = newJArray()
  for g in s.gaps: gaps.add %g
  var conf = newJArray()
  for c in s.conflicts: conf.add %c
  %*{"id": s.id, "rev": int(s.rev), "goal": parseJson(s.goalJson),
     "inputs": s.inputs, "outputs": s.outputs,
     "hard_constraints": s.hardConstraints,
     "soft_constraints": s.softConstraints,
     "preconditions": s.preconditions,
     "postconditions": s.postconditions,
     "requirement_ids": reqs, "evidence_ids": evs,
     "provenance": provenanceToJson(s.provenance),
     "gaps": gaps, "conflicts": conf}

proc parseIrSpec*(n: JsonNode): IrSpec =
  result.id = reqStr(n, "id")
  result.rev = uint32(optInt(n, "rev", 1))
  result.goalJson = canon(n.reqObj("goal"))
  for f in ["inputs", "outputs", "hard_constraints", "soft_constraints",
            "preconditions", "postconditions"]:
    if n.hasKey(f) and n[f].kind == JArray:
      for e in n[f].elems:
        if e.kind == JString:
          case f
          of "inputs": result.inputs.add e.getStr
          of "outputs": result.outputs.add e.getStr
          of "hard_constraints": result.hardConstraints.add e.getStr
          of "soft_constraints": result.softConstraints.add e.getStr
          of "preconditions": result.preconditions.add e.getStr
          else: result.postconditions.add e.getStr
        else:
          raise newSchemaViolation(f, "entries must be strings")
  if n.hasKey("requirement_ids") and n["requirement_ids"].kind == JArray:
    for r in n["requirement_ids"].elems:
      if r.kind == JString:
        result.requirementIds.add RequirementId(r.getStr)
  if n.hasKey("evidence_ids") and n["evidence_ids"].kind == JArray:
    for e in n["evidence_ids"].elems:
      if e.kind == JString: result.evidenceIds.add e.getStr
  result.provenance = parseProvenance(n.reqObj("provenance"))
  for f in ["gaps", "conflicts"]:
    if n.hasKey(f) and n[f].kind == JArray:
      for e in n[f].elems:
        if e.kind == JString:
          (if f == "gaps": result.gaps.add e.getStr
           else: result.conflicts.add e.getStr)
  validateIrSpec(result, initTable[string, Constraint](), @[])

# ---------------------------------------------------------------------------
# Versioned envelope — the ONLY way payloads cross module boundaries.
# ---------------------------------------------------------------------------

proc packEnvelope*(kind: string, payload: JsonNode,
                   provenance: Provenance): JsonNode =
  %*{"schema_version": versionToJson(SchemaV1),
     "kind": kind, "payload": payload,
     "provenance": provenanceToJson(provenance)}

proc unpackEnvelope*(env: JsonNode, expectedKind: string): JsonNode =
  require(env.kind == JObject, "envelope", "envelope must be a JSON object")
  require(env.reqStr("kind") == expectedKind, "kind",
         "envelope kind mismatch: " & env.reqStr("kind") &
         " != " & expectedKind)
  let ver = parseVersion(env.reqObj("schema_version"))
  require(ver.major == SchemaV1.major, "schema_version",
         "envelope schema major " & $ver.major &
         " incompatible with " & $SchemaV1.major)
  env.reqObj("payload")
