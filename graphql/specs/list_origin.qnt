// Input list origin for two equal occurrences of one root list argument.
// Kind, route and inclusion are replay inputs. Bits are derived only by the
// wrap, revalidate and merge transitions. The history is computed apart from
// those transitions and the engine is compared with both.
module list_origin {
  var phase: str
  var op: str
  var a_kind: str // "list" or "single"
  var a_route: str // "literal", "variable" or "nested"
  var a_inc: bool
  var b_present: bool
  var b_kind: str
  var b_route: str
  var b_inc: bool
  var a_bit: bool
  var b_bit: bool
  var copies: int
  var observed: bool
  var hist: bool

  pure def wraps(kind: str): bool = kind == "single"
  // Independent history over included occurrences, from input kinds only.
  pure def history(ak: str, ai: bool, bp: bool, bk: str, bi: bool): bool =
    (ai and ak == "single") or (bp and bi and bk == "single")

  action init: bool = all {
    phase' = "start", op' = "init",
    a_kind' = "list", a_route' = "literal", a_inc' = true,
    b_present' = false, b_kind' = "list", b_route' = "literal", b_inc' = true,
    a_bit' = false, b_bit' = false, copies' = 0, observed' = false, hist' = false,
  }
  action choose(ak: str, ar: str, ai: bool, bp: bool, bk: str, br: str, bi: bool): bool = all {
    phase == "start",
    // A literal list is always explicit. Only a scalar input can wrap.
    a_kind' = ak, a_route' = ar, a_inc' = ai,
    b_present' = bp, b_kind' = bk, b_route' = br, b_inc' = bi,
    a_bit' = false, b_bit' = false, copies' = 0, observed' = false,
    hist' = history(ak, ai, bp, bk, bi),
    phase' = "chosen", op' = "choose",
  }
  // Singleton coercion sets the bit. Existing lists keep false.
  action wrap: bool = all {
    phase == "chosen",
    a_kind' = a_kind, a_route' = a_route, a_inc' = a_inc,
    b_present' = b_present, b_kind' = b_kind, b_route' = b_route, b_inc' = b_inc,
    a_bit' = wraps(a_kind), b_bit' = (b_present and wraps(b_kind)),
    copies' = 0, observed' = false, hist' = hist,
    phase' = "wrapped", op' = "wrap",
  }
  // A nested variable is copied by coercion. The bit is preserved.
  action revalidate: bool = all {
    phase == "wrapped" or phase == "revalidated",
    copies < 2,
    a_kind' = a_kind, a_route' = a_route, a_inc' = a_inc,
    b_present' = b_present, b_kind' = b_kind, b_route' = b_route, b_inc' = b_inc,
    a_bit' = a_bit, b_bit' = b_bit,
    copies' = copies + 1, observed' = false, hist' = hist,
    phase' = "revalidated", op' = "revalidate",
  }
  // Included occurrences are ORed. Skipped ones are ignored.
  action merge: bool = all {
    phase == "wrapped" or phase == "revalidated",
    a_kind' = a_kind, a_route' = a_route, a_inc' = a_inc,
    b_present' = b_present, b_kind' = b_kind, b_route' = b_route, b_inc' = b_inc,
    a_bit' = a_bit, b_bit' = b_bit, copies' = copies, hist' = hist,
    observed' = ((a_inc and a_bit) or (b_present and b_inc and b_bit)),
    phase' = "resolved", op' = "merge",
  }
  action nondet_choose: bool = {
    nondet ak = Set("list", "single").oneOf()
    nondet ar = Set("literal", "variable", "nested").oneOf()
    nondet ai = Set(true, false).oneOf()
    nondet bp = Set(true, false).oneOf()
    nondet bk = Set("list", "single").oneOf()
    nondet br = Set("literal", "variable", "nested").oneOf()
    nondet bi = Set(true, false).oneOf()
    choose(ak, ar, ai, bp, bk, br, bi)
  }
  action stay: bool = all {
    phase == "resolved",
    phase' = phase, op' = op, a_kind' = a_kind, a_route' = a_route, a_inc' = a_inc,
    b_present' = b_present, b_kind' = b_kind, b_route' = b_route, b_inc' = b_inc,
    a_bit' = a_bit, b_bit' = b_bit, copies' = copies, observed' = observed, hist' = hist,
  }
  action step: bool = any {
    nondet_choose, wrap, revalidate, merge, stay,
  }

  val safe = and {
    (phase == "resolved") implies (observed == hist),
    (phase == "wrapped" or phase == "revalidated" or phase == "resolved") implies
      ((a_bit == wraps(a_kind)) and (b_bit == (b_present and wraps(b_kind)))),
    (a_kind == "list") implies not(a_bit),
    copies <= 2,
  }
  // Seeded witnesses.
  val w_explicit_masks_nothing = not(phase == "resolved" and a_kind == "list" and a_inc and b_present and b_inc and b_kind == "single" and observed)
  val w_implicit_wins = not(phase == "resolved" and a_kind == "single" and a_inc and b_present and b_inc and b_kind == "list" and observed)
  val w_skipped_implicit = not(phase == "resolved" and a_kind == "list" and a_inc and b_present and not(b_inc) and b_kind == "single" and not(observed))
  val w_revalidated = not(phase == "resolved" and copies == 2 and a_kind == "single" and a_inc and observed)
  val w_all_skipped = not(phase == "resolved" and not(a_inc) and a_kind == "single" and not(observed))
  val w_nested_scalar = not(phase == "resolved" and a_route == "nested" and a_kind == "single" and a_inc and not(b_present) and observed)

  run explicitFirstTest = init.then(choose("list", "literal", true, true, "single", "variable", true)).then(wrap).then(merge).expect(observed and hist)
  run skippedTest = init.then(choose("single", "literal", false, true, "list", "literal", true)).then(wrap).then(merge).expect(not(observed) and not(hist))
  run revalidatedTest = init.then(choose("single", "nested", true, false, "list", "literal", true)).then(wrap).then(revalidate).then(revalidate).then(merge).expect(observed and copies == 2)
  run implicitWinsTest = init.then(choose("single", "literal", true, true, "list", "variable", true)).then(wrap).then(merge).expect(not(w_implicit_wins))
  run skippedImplicitTest = init.then(choose("list", "literal", true, true, "single", "literal", false)).then(wrap).then(merge).expect(not(w_skipped_implicit))
}
