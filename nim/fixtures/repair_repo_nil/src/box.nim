## Deliberately buggy: REQ-NIL-1 requires "missing" for a nil box.

type Box* = ref object
  name*: string

proc labelOf*(b: Box): string =
  b.name          # BUG: nil dereference
