#!/usr/bin/env bash
# PROMETHEUS - P5 focused suites (context parsing, dual engines, single entry).
# Same contract as outs/regress.sh but only the two P5-C suites.
#
# Usage: bash outs/p5_suites.sh <tag> <nim-exe> <exe-suffix> <logdir>
set -u
tag="$1"; nim="$2"; suffix="$3"; logdir="$4"
mkdir -p "$logdir" out/nimcache
pass=0; fail=0; failed=""
for name in test_p5_lang_context test_p5_pipeline; do
  f="tests/${name}.nim"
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
[ "$fail" -eq 0 ]
