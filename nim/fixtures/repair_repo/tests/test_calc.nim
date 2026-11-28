## Fixture test suite — a real failing test, not a stub.
## Exits 1 while REQ-CLAMP-1 is violated, exits 0 once it is satisfied.

import std/os
import ../src/calc

var failures = 0

proc check(cond: bool, label: string) =
  if not cond:
    inc failures
    echo "FAIL ", label

check(clampAdd(2, 3, 10) == 5, "sum_below_cap")
check(clampAdd(5, 5, 7) == 7, "sum_capped")

if failures > 0:
  echo "TESTS FAILED ", failures
  quit(1)

echo "TESTS OK 2"
