"""PROMETHEUS M3 — Z3 engine driver.

Spawned by engine_z3.nim through ExecSpec/executor, inside the workdir jail.
This is the ONLY place that touches the z3 Python binding; the Nim core
never interprets engine output beyond parsing this canonical JSON result.

Contract (frozen — engine_z3.nim depends on every field):
  argv[1]  manifest JSON written by the adapter, inside the jail:
           {"spec": {"id","rev","digest"},
            "decls":  [{"name","sort"}, ...],
            "asserts":[{"id","term"}, ...]}
  argv[2]  output JSON path (written here, inside the jail)
  argv[3]  rlimit (0 = unlimited)

Result JSON, keys sorted + compact:
  {"verdict": "sat"|"unsat"|"unknown"|"error",
   "reason":  "<text>",                    # empty unless unknown/error
   "core":    ["<constraint id>", ...],    # unsat only, exact tracked names
   "model":   {"<declared const>": "<value>", ...},  # sat only
   "engine":  "z3",
   "engine_version": "<version of the library that actually ran>",
   "python_version": "<runtime version, part of the tool fingerprint>",
   "assert_count": <int>}

Honesty rules enforced here:
  * `unknown` is NEVER converted into sat/unsat.
  * a parse failure is `error`, never a silently empty assertion set.
  * unsat cores come from assert_and_track, so every element is a
    constraint id the adapter supplied — never a back-filled guess.
  * duplicate constraint ids are rejected rather than letting one shadow
    the other in the core.
  * the version is read from the running library, never hardcoded.
"""

import json
import platform
import sys

SORT_CTORS = ("Int", "Bool", "Real")


def _fail(out, verdict, reason):
    out["verdict"] = verdict
    out["reason"] = reason
    return out


def main() -> int:
    if len(sys.argv) != 4:
        sys.stderr.write("usage: driver.py <manifest.json> <out.json> <rlimit>\n")
        return 2

    manifest_path, out_path, rlimit_raw = sys.argv[1], sys.argv[2], sys.argv[3]

    out = {
        "verdict": "error",
        "reason": "",
        "core": [],
        "model": {},
        "engine": "z3",
        "engine_version": "",
        "python_version": platform.python_version(),
        "assert_count": 0,
    }

    try:
        import z3

        out["engine_version"] = z3.get_version_string()

        rlimit = int(rlimit_raw)
        if rlimit > 0:
            z3.set_param("rlimit", rlimit)

        with open(manifest_path, "r", encoding="utf-8") as fh:
            manifest = json.load(fh)

        decls_raw = manifest.get("decls", [])
        asserts_raw = manifest.get("asserts", [])

        # Duplicate ids would make the unsat core ambiguous -> reject, never
        # silently keep the last one.
        seen = set()
        for a in asserts_raw:
            cid = a["id"]
            if cid in seen:
                _fail(out, "error", "duplicate_constraint_id: %s" % cid)
                raise SystemExit(0)
            seen.add(cid)

        decls = {}
        for d in decls_raw:
            ctor = SORT_CTORS
            if d["sort"] not in ctor:
                _fail(out, "error", "unsupported_sort: %s" % d["sort"])
                raise SystemExit(0)
            decls[d["name"]] = {"Int": z3.Int, "Bool": z3.Bool, "Real": z3.Real}[
                d["sort"]
            ](d["name"])

        solver = z3.Solver()
        for a in asserts_raw:
            try:
                expr = z3.parse_smt2_string("(assert %s)" % a["term"], decls=decls)[0]
            except z3.Z3Exception as exc:
                _fail(out, "error", "term_parse[%s]: %s" % (a["id"], exc))
                raise SystemExit(0)
            solver.assert_and_track(expr, a["id"])

        out["assert_count"] = len(asserts_raw)

        result = solver.check()
        if result == z3.sat:
            out["verdict"] = "sat"
            model = solver.model()
            for decl in model.decls():
                name = str(decl)
                # Tracking literals appear in the model; only declared
                # constants are reported.
                if name in decls:
                    out["model"][name] = str(model[decl])
        elif result == z3.unsat:
            out["verdict"] = "unsat"
            out["core"] = sorted(str(c) for c in solver.unsat_core())
        else:
            out["verdict"] = "unknown"
            out["reason"] = solver.reason_unknown()
    except SystemExit:
        pass
    except Exception as exc:  # noqa: BLE001 - every failure must be reported
        _fail(out, "error", "%s: %s" % (type(exc).__name__, exc))

    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(out, fh, sort_keys=True, separators=(",", ":"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
