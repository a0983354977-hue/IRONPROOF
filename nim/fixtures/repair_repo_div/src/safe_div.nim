## Deliberately buggy: REQ-DIV-1 requires 0 for a zero divisor.

proc safeDiv*(a, b: int): int =
  a div b          # BUG: no zero-divisor guard
