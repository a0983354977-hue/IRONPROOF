## Fixture suite — fails (unhandled division by zero) until REQ-DIV-1 holds.

import std/os
import ../src/safe_div

var failures = 0

proc check(cond: bool, label: string) =
  if not cond:
    inc failures
    echo "FAIL ", label

check(safeDiv(6, 2) == 3, "quotient")
check(safeDiv(5, 0) == 0, "zero_divisor")

if failures > 0:
  echo "TESTS FAILED ", failures
  quit(1)

echo "TESTS OK 2"
