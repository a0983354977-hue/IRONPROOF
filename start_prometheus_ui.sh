#!/usr/bin/env bash
# PROMETHEUS - one-click offline observational console (Linux / WSL).
# Read-only UI: binds 127.0.0.1, no external requests, no LLM, no API keys.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

echo "[PROMETHEUS] Offline Observational Console (POSIX)"
echo "[PROMETHEUS] project: $SCRIPT_DIR"

if [ ! -f "ui/index.html" ]; then
  echo "[ERROR] ui/index.html not found. Run from the project root." >&2
  exit 1
fi

PY=""
if command -v python3 >/dev/null 2>&1; then
  PY="python3"
elif command -v python >/dev/null 2>&1; then
  PY="python"
else
  echo "[ERROR] Python 3 not found. Install python3, then retry." >&2
  exit 1
fi

if [ "$(id -u)" = "0" ] && [ -n "${SUDO_USER:-}" ]; then
  echo "[WARN] running as root via sudo; the console will read files as root." >&2
fi

echo "[INFO] launching read-only console at http://127.0.0.1:8765/"
exec "$PY" "ui/serve_ui.py" --open
