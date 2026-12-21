-- Input list origin contract (graphql/types.odin, coerce.odin, plan.odin).
--
-- An input list wrapper is implicit exactly when singleton coercion made it.
-- Copies and revalidation keep the bit. Equal included occurrences merge by OR
-- at each path. Skipped occurrences contribute nothing.

set_option linter.unusedSimpArgs false

/-- Origin tree of one input value. Non-lists carry no bit. -/
inductive Origin where
  | leaf : Origin
  | list : Bool → List Origin → Origin

/-- Coercion of a value that is already a list keeps its bit. A singleton wraps
    its coerced element and sets the bit. -/
def wrap (e : Origin) : Origin := .list true [e]

def explicitList (xs : List Origin) : Origin := .list false xs

/-- Revalidation of an existing value is an identity on origin. -/
def revalidate : Origin → Origin := fun o => o

theorem wrap_implicit (e : Origin) : wrap e = .list true [e] := rfl

theorem explicit_not_implicit (xs : List Origin) : explicitList xs = .list false xs := rfl

theorem revalidate_preserves (o : Origin) : revalidate o = o := rfl

/-- Repeated revalidation, as when a variable is borrowed and then re-coerced. -/
def revalidateN : Nat → Origin → Origin
  | 0, o => o
  | n + 1, o => revalidate (revalidateN n o)

theorem revalidate_iterate (n : Nat) (o : Origin) : revalidateN n o = o := by
  induction n with
  | zero => rfl
  | succ n ih => simp [revalidateN, revalidate, ih]

/-- The bit reported at the top of a value. -/
def topBit : Origin → Bool
  | .leaf => false
  | .list b _ => b

theorem wrap_topBit (e : Origin) : topBit (wrap e) = true := rfl

theorem explicit_topBit (xs : List Origin) : topBit (explicitList xs) = false := rfl

/-- Children keep their own bits under a new wrapper. -/
theorem wrap_child_independent (xs : List Origin) :
    topBit (wrap (explicitList xs)) = true ∧ topBit (explicitList xs) = false := by
  simp [wrap, explicitList, topBit]

/-- Merge decision at one list path over included occurrences. -/
def mergeBit (base : Bool) (included : Bool) (other : Bool) : Bool :=
  base || (included && other)

theorem merge_true_if_included_implicit (base other : Bool) :
    mergeBit base true other = (base || other) := by
  simp [mergeBit]

theorem merge_skipped_ignored (base other : Bool) :
    mergeBit base false other = base := by
  simp [mergeBit]

theorem merge_explicit_first_no_mask (other : Bool) :
    mergeBit false true other = other := by
  simp [mergeBit]

theorem merge_comm_included (a b : Bool) :
    mergeBit (mergeBit false true a) true b = mergeBit (mergeBit false true b) true a := by
  cases a <;> cases b <;> simp [mergeBit]

theorem merge_monotone (base inc other : Bool) (h : base = true) :
    mergeBit base inc other = true := by
  simp [mergeBit, h]

/-- Two occurrences with a possible skip. The first occurrence seeds from its own
    inclusion, so a skipped first never leaks its bit. -/
def twoOccurrences (aInc aBit bInc bBit : Bool) : Bool :=
  mergeBit (mergeBit false aInc aBit) bInc bBit

theorem two_included_is_or (a b : Bool) : twoOccurrences true a true b = (a || b) := by
  simp [twoOccurrences, mergeBit]

theorem two_skipped_first (a b : Bool) : twoOccurrences false a true b = b := by
  simp [twoOccurrences, mergeBit]

theorem two_skipped_last (a b : Bool) : twoOccurrences true a false b = a := by
  simp [twoOccurrences, mergeBit]

theorem two_all_skipped (a b : Bool) : twoOccurrences false a false b = false := by
  simp [twoOccurrences, mergeBit]

theorem two_swap (aInc a bInc b : Bool) :
    twoOccurrences aInc a bInc b = twoOccurrences bInc b aInc a := by
  cases aInc <;> cases a <;> cases bInc <;> cases b <;> simp [twoOccurrences, mergeBit]
