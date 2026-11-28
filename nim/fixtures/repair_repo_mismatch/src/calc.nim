## Deliberately buggy relative to its own tests (rollback drill).

proc clampAdd*(a, b, limit: int): int =
  a + b          # BUG: the suite expects a + b + 1, the spec expects a clamp
