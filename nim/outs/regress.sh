#!/usr/bin/env bash
# Full regression: compile and run every Nim test, one nimcache per test.
# Usage: bash outs/regress.sh <tag> <nim-exe> <exe-suffix> <logdir>
set -u
tag="$1"; nim="$2"; suffix="$3"; logdir="$4"
mkdir -p "$logdir" out/nimcache
pass=0; fail=0; failed=""
for f in tests/test_*.nim; do
  name="$(basename "$f" .nim)"
  cache="out/nimcache/${tag}-${name}"
  bin="out/nimcache/${name}${suffix}"
  rm -rf "$cache"
  if "$nim" c --hints:off --warnings:off --nimcache:"$cache" -o:"$bin" "$f" \
       > "$logdir/${name}.compile.log" 2>&1; then
    if "$bin" > "$logdir/${name}.log" 2>&1; then
      echo "PASS $name"; pass=$((pass+1))
    else
      echo "FAIL $name (run)"; fail=$((fail+1)); failed="$failed $name"
    fi
  else
    echo "FAIL $name (compile)"; fail=$((fail+1)); failed="$failed $name"
  fi
done
echo "SUMMARY tag=$tag pass=$pass fail=$fail failed:$failed"
