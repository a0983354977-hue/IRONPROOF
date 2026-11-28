## Sample project for the M7 repair-loop drill.
##
## REQ-CLAMP-1 says clampAdd must cap the sum at `limit`. The implementation
## below does not, and the test suite really fails. This file is intentionally
## buggy: it is the "before" state of a real repair attempt.

proc clampAdd*(a, b, limit: int): int =
  a + b          # BUG: the cap required by REQ-CLAMP-1 is missing
