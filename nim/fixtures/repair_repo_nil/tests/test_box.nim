## Fixture suite — fails (nil dereference) until REQ-NIL-1 holds.

import std/os
import ../src/box

var failures = 0

proc check(cond: bool, label: string) =
  if not cond:
    inc failures
    echo "FAIL ", label

check(labelOf(Box(name: "ok")) == "ok", "present_box")
check(labelOf(nil) == "missing", "nil_box")

if failures > 0:
  echo "TESTS FAILED ", failures
  quit(1)

echo "TESTS OK 2"
