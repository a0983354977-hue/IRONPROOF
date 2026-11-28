#!/usr/bin/env python3
"""PROMETHEUS offline observational console — read-only local server.

Zero LLM, zero external API, zero CDN. Standard library only.

The server is a *transport* for evidence that already exists:
  * it serves one static page (ui/index.html);
  * it returns the latest `prometheus.ui.snapshot/1` (whose `observation`
    field is the frozen `prometheus.observation/1` document);
  * it can start the sanctioned command-line entry points (snapshot export,
    P5 suites, full regression) and stream their raw output;
  * it can show log files and the blueprint.

It NEVER computes `overall`, never rewrites a verdict, never hides a reason.
If no snapshot exists it says so; it does not invent one.

Usage:
    python ui/serve_ui.py [--port 8765] [--open] [--rebuild]

Binds 127.0.0.1 only.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs

UI_DIR = Path(__file__).resolve().parent
ROOT = UI_DIR.parent
NIM = ROOT / "nim"
OUT = NIM / "outs" / "ui"
SNAPSHOT = OUT / "latest.json"
JOBS_DIR = OUT / "jobs"
LOGS = NIM / "outs" / "logs"
BLUEPRINT = ROOT / "PROMETHEUS_BLUEPRINT.md"

MAX_TEXT = 8000
MAX_LOG_CHARS = 200_000
JOB_TAIL_CHARS = 40_000

JOBS = {}
JOBS_LOCK = threading.Lock()
RUN_LOCK = threading.Lock()


# ---------------------------------------------------------------------------
# Toolchain resolution (never guesses a path that is then reported as success)
# ---------------------------------------------------------------------------

def nim_exe() -> Path:
    win = os.name == "nt"
    ver = "nim-2.2.12" if win else "nim-2.2.12-linux"
    return ROOT / "nim-toolchain" / ver / "bin" / ("nim.exe" if win else "nim")


def console_bin() -> Path:
    return OUT / "bin" / ("prometheus_console.exe" if os.name == "nt"
                          else "prometheus_console")


def bash_path():
    candidates = []
    if os.name != "nt":
        candidates = [shutil.which("bash"), "/bin/bash", "/usr/bin/bash"]
    else:
        candidates = [
            shutil.which("bash"),
            r"C:\Program Files\Git\bin\bash.exe",
            r"C:\Program Files (x86)\Git\bin\bash.exe",
        ]
    for c in candidates:
        if c and Path(c).exists() and "system32" not in str(c).lower():
            return c
    return None


def build_argv() -> list:
    return [
        str(nim_exe()), "c", "--hints:off", "--warnings:off",
        "--nimcache:outs/ui/nimcache",
        "-o:" + str(console_bin().relative_to(NIM)).replace("\\", "/"),
        "src/tools/prometheus_console.nim",
    ]


def needs_build() -> bool:
    b = console_bin()
    src = NIM / "src" / "tools" / "prometheus_console.nim"
    if not b.exists():
        return True
    try:
        return src.stat().st_mtime > b.stat().st_mtime
    except OSError:
        return True


# ---------------------------------------------------------------------------
# Jobs: one at a time, raw output preserved on disk
# ---------------------------------------------------------------------------

def _tail(path: Path, limit: int) -> str:
    try:
        data = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""
    return data if len(data) <= limit else data[-limit:]


def _run_job(job_id: str, steps: list):
    log_path = JOBS_DIR / (job_id + ".log")
    JOBS_DIR.mkdir(parents=True, exist_ok=True)
    job = JOBS[job_id]
    with RUN_LOCK:
        job["status"] = "running"
        job["started"] = time.time()
        try:
            with log_path.open("w", encoding="utf-8") as log:
                for argv in steps:
                    job["step"] = " ".join(argv)
                    log.write("$ " + " ".join(argv) + "\n")
                    log.flush()
                    env = dict(os.environ)
                    env.setdefault("PYTHONIOENCODING", "utf-8")
                    proc = subprocess.Popen(
                        argv, cwd=str(NIM), stdout=log, stderr=subprocess.STDOUT,
                        stdin=subprocess.DEVNULL, env=env,
                        creationflags=(subprocess.CREATE_NO_WINDOW
                                       if os.name == "nt" else 0),
                    )
                    job["pid"] = proc.pid
                    code = proc.wait()
                    job["last_code"] = code
                    log.write(f"\n[exit {code}]\n")
                    log.flush()
                    if code != 0:
                        job["status"] = "failed"
                        job["returncode"] = code
                        return
            job["status"] = "done"
            job["returncode"] = 0
        except Exception as err:  # noqa: BLE001 - reported, not swallowed
            job["status"] = "failed"
            job["error"] = f"{type(err).__name__}: {err}"
            try:
                with log_path.open("a", encoding="utf-8") as log:
                    log.write(f"\n[server error] {job['error']}\n")
            except OSError:
                pass
        finally:
            job["ended"] = time.time()


def start_job(kind: str, steps: list):
    busy = [j for j in JOBS.values() if j.get("status") in ("queued", "running")]
    if busy:
        return None, busy[0]["id"]
    job_id = uuid.uuid4().hex[:12]
    JOBS[job_id] = {
        "id": job_id, "kind": kind, "status": "queued",
        "created": time.time(), "log": str(JOBS_DIR / (job_id + ".log")),
    }
    threading.Thread(target=_run_job, args=(job_id, steps), daemon=True).start()
    return job_id, None


# ---------------------------------------------------------------------------
# Regression log summary (parsed from the script's own SUMMARY line)
# ---------------------------------------------------------------------------

SUMMARY_RE = re.compile(r"SUMMARY tag=(\S+) pass=(\d+) fail=(\d+)(?: failed:(.*))?")


def regression_summary():
    if not LOGS.exists():
        return None
    best = None
    for p in LOGS.glob("*.out"):
        if "regress" not in p.name:
            continue
        try:
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        lines = [ln for ln in text.splitlines() if SUMMARY_RE.search(ln)]
        if not lines:
            continue
        m = SUMMARY_RE.search(lines[-1])
        item = {
            "file": p.name, "mtime": p.stat().st_mtime,
            "tag": m.group(1), "pass": int(m.group(2)),
            "fail": int(m.group(3)),
            "failed": [x for x in (m.group(4) or "").split() if x],
        }
        if best is None or item["mtime"] > best["mtime"]:
            best = item
    return best


def list_logs():
    items = []
    if not LOGS.exists():
        return items
    for p in sorted(LOGS.rglob("*")):
        if not p.is_file():
            continue
        if p.suffix not in (".log", ".out", ".txt", ".jsonl"):
            continue
        try:
            st = p.stat()
        except OSError:
            continue
        items.append({
            "name": str(p.relative_to(LOGS)).replace("\\", "/"),
            "size": st.st_size, "mtime": st.st_mtime,
        })
    items.sort(key=lambda x: x["mtime"], reverse=True)
    return items[:300]


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "PrometheusConsole/1"

    def log_message(self, fmt, *args):  # keep the console quiet but factual
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    # -- helpers ----------------------------------------------------------
    def send_json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_text(self, text, ctype="text/plain; charset=utf-8", code=200):
        body = text.encode("utf-8", errors="replace")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def read_body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return {}
        if n <= 0 or n > 2_000_000:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode("utf-8") or "{}")
        except (ValueError, UnicodeDecodeError):
            return {}

    # -- routes -----------------------------------------------------------
    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        if u.path in ("/", "/index.html"):
            page = UI_DIR / "index.html"
            if not page.exists():
                return self.send_text("ui/index.html is missing", code=500)
            return self.send_text(page.read_text(encoding="utf-8"),
                                  "text/html; charset=utf-8")
        if u.path == "/favicon.ico":
            self.send_response(204)
            self.end_headers()
            return
        if u.path == "/api/latest":
            if not SNAPSHOT.exists():
                return self.send_json({"ok": False, "reason": "no-snapshot"})
            try:
                data = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
            except (OSError, ValueError) as err:
                return self.send_json(
                    {"ok": False, "reason": "snapshot-unreadable",
                     "detail": str(err)})
            return self.send_json({"ok": True, "snapshot": data,
                                   "path": str(SNAPSHOT)})
        if u.path == "/api/state":
            return self.send_json({
                "ok": True,
                "root": str(ROOT),
                "nim_exe": str(nim_exe()),
                "nim_exe_exists": nim_exe().exists(),
                "console_bin": str(console_bin()),
                "console_bin_exists": console_bin().exists(),
                "bash": bash_path(),
                "snapshot": str(SNAPSHOT),
                "snapshot_exists": SNAPSHOT.exists(),
                "jobs": [
                    {k: v.get(k) for k in
                     ("id", "kind", "status", "created", "ended", "returncode",
                      "step", "error")}
                    for v in sorted(JOBS.values(), key=lambda x: x["created"],
                                    reverse=True)[:10]
                ],
                "regression": regression_summary(),
            })
        if u.path == "/api/logs":
            return self.send_json({"ok": True, "logs": list_logs(),
                                   "regression": regression_summary()})
        if u.path == "/api/log":
            name = (q.get("name") or [""])[0]
            target = (LOGS / name).resolve()
            try:
                target.relative_to(LOGS.resolve())
            except ValueError:
                return self.send_json({"ok": False, "reason": "outside-logs"},
                                      code=403)
            if not target.is_file():
                return self.send_json({"ok": False, "reason": "not-found"},
                                      code=404)
            return self.send_json({"ok": True, "name": name,
                                   "text": _tail(target, MAX_LOG_CHARS),
                                   "truncated": target.stat().st_size > MAX_LOG_CHARS})
        if u.path == "/api/job":
            jid = (q.get("id") or [""])[0]
            job = JOBS.get(jid)
            if not job:
                return self.send_json({"ok": False, "reason": "unknown-job"},
                                      code=404)
            out = dict(job)
            out["ok"] = True
            lp = Path(job["log"]) if job.get("log") else None
            out["tail"] = _tail(lp, JOB_TAIL_CHARS) if lp else ""
            out["elapsed"] = round(
                (job.get("ended") or time.time()) - job.get("created", time.time()), 1)
            return self.send_json(out)
        if u.path == "/api/blueprint":
            if not BLUEPRINT.exists():
                return self.send_json({"ok": False, "reason": "missing"},
                                      code=404)
            return self.send_json({"ok": True,
                                   "text": _tail(BLUEPRINT, MAX_LOG_CHARS)})
        return self.send_json({"ok": False, "reason": "not-found"}, code=404)

    def do_POST(self):
        u = urlparse(self.path)
        body = self.read_body()

        if u.path == "/api/run-pipeline":
            text = str(body.get("text") or "")[:MAX_TEXT]
            mode = body.get("mode") or "reason"
            policy = body.get("policy") or "default"
            if mode not in ("reason", "synth", "repair"):
                return self.send_json({"ok": False, "reason": "bad-mode"},
                                      code=400)
            if policy not in ("default", "both", "z3-only", "prolog-only"):
                return self.send_json({"ok": False, "reason": "bad-policy"},
                                      code=400)
            if not text.strip():
                return self.send_json({"ok": False, "reason": "empty-text"},
                                      code=400)
            steps = []
            if needs_build():
                steps.append(build_argv())
            steps.append([
                str(console_bin()), "--text", text, "--mode", mode,
                "--policy", policy, "--out", str(SNAPSHOT), "--root", str(NIM),
            ])
            jid, busy = start_job("pipeline", steps)
            if busy:
                return self.send_json({"ok": False, "reason": "busy",
                                       "job": busy}, code=409)
            return self.send_json({"ok": True, "job": jid})

        if u.path == "/api/run-p5":
            b = bash_path()
            if not b:
                return self.send_json({"ok": False, "reason": "no-bash"},
                                      code=503)
            win = os.name == "nt"
            steps = [[b, str(NIM / "outs" / "p5_suites.sh"),
                      "ui-p5", str(nim_exe()), ".exe" if win else "",
                      str(LOGS / "ui-p5")]]
            jid, busy = start_job("p5", steps)
            if busy:
                return self.send_json({"ok": False, "reason": "busy",
                                       "job": busy}, code=409)
            return self.send_json({"ok": True, "job": jid})

        if u.path == "/api/run-regress":
            b = bash_path()
            if not b:
                return self.send_json({"ok": False, "reason": "no-bash"},
                                      code=503)
            steps = [[b, str(ROOT / "run_regress.sh"), "ui"]]
            jid, busy = start_job("regress", steps)
            if busy:
                return self.send_json({"ok": False, "reason": "busy",
                                       "job": busy}, code=409)
            return self.send_json({"ok": True, "job": jid})

        return self.send_json({"ok": False, "reason": "not-found"}, code=404)


def main():
    ap = argparse.ArgumentParser(description="PROMETHEUS offline console")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--open", action="store_true", help="open the browser")
    ap.add_argument("--rebuild", action="store_true",
                    help="delete and rebuild the snapshot exporter first")
    args = ap.parse_args()

    OUT.mkdir(parents=True, exist_ok=True)
    if args.rebuild and console_bin().exists():
        try:
            console_bin().unlink()
        except OSError as err:
            print(f"[warn] could not remove {console_bin()}: {err}")

    if not nim_exe().exists():
        print(f"[warn] Nim toolchain not found at {nim_exe()}; the console can "
              "still display an existing snapshot, but cannot run a pipeline.")

    url = f"http://127.0.0.1:{args.port}/"
    try:
        httpd = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    except OSError as err:
        print(f"[error] cannot bind {url}: {err}")
        print("        close the other console or pass --port <n>.")
        return 1

    print(f"[PROMETHEUS] read-only console: {url}")
    print(f"[PROMETHEUS] project: {ROOT}")
    print(f"[PROMETHEUS] snapshot: {SNAPSHOT} "
          f"({'present' if SNAPSHOT.exists() else 'not yet generated'})")
    print("[PROMETHEUS] zero LLM / zero external API / offline; bind 127.0.0.1")
    if args.open:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n[PROMETHEUS] stopped")
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
