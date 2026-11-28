#!/usr/bin/env bash
# PROMETHEUS - full regression shortcut (Windows Git Bash and Linux / WSL).
#
# Detects the host toolchain, runs nim/outs/regress.sh for EVERY test, and
# tees the summary to nim/outs/logs/ so the console can display the last
# SUMMARY line without recomputing anything.
#
# Usage: bash run_regress.sh [tag]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

TAG_IN="${1:-ui}"
LOGDIR="$ROOT/nim/outs/logs"
mkdir -p "$LOGDIR"

WIN_NIM="$ROOT/nim-toolchain/nim-2.2.12/bin/nim.exe"
LINUX_NIM="$ROOT/nim-toolchain/nim-2.2.12-linux/bin/nim"

if [ -x "$WIN_NIM" ] && uname -s 2>/dev/null | grep -qiE 'mingw|msys|cygwin'; then
  NIM="$WIN_NIM"; SUFFIX=".exe"; HOST="win"
elif [ -x "$LINUX_NIM" ]; then
  NIM="$LINUX_NIM"; SUFFIX=""; HOST="linux"
elif [ -x "$WIN_NIM" ]; then
  NIM="$WIN_NIM"; SUFFIX=".exe"; HOST="win"
else
  echo "[ERROR] no Nim toolchain found under nim-toolchain/" >&2
  echo "        expected: $WIN_NIM or $LINUX_NIM" >&2
  exit 1
fi

TAG="${TAG_IN}-${HOST}"
OUT="$LOGDIR/${TAG}-regress.out"
REGRESS_DIR="$LOGDIR/${TAG}-regress"

echo "[PROMETHEUS] regression on $HOST with $NIM"
echo "[PROMETHEUS] log: $OUT"

set -o pipefail
bash "$ROOT/nim/outs/regress.sh" "$TAG" "$NIM" "$SUFFIX" "$REGRESS_DIR" 2>&1 | tee "$OUT"
CODE=${PIPESTATUS[0]}
echo "[PROMETHEUS] exit=$CODE (raw SUMMARY above is authoritative)"
exit "$CODE"
