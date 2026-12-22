-- Object scalar admission contract (graphql/coerce.odin, mount.odin).
--
-- `compatible` mirrors `types_compatible`: a `Shape` is a `Type_Ref` without
-- consecutive Non_Null wrappers, and `excused` is the variable's non-null
-- default or the location's default. `admits` mirrors the leaf guard of
-- `coerce_value`: registration lookup, object shape, then opaque processing,
-- which is a premise here. Odin memory and IO are outside this model.

inductive Shape where
  | leaf : String → Bool → Shape
  | list : Bool → Shape → Shape

/-- The registered name under every wrapper. -/
def Shape.base : Shape → String
  | .leaf name _ => name
  | .list _ item => item.base

def Shape.nonNull : Shape → Bool
  | .leaf _ nn => nn
  | .list nn _ => nn

def nullOk (var : Shape) (excused locNonNull : Bool) : Bool :=
  !locNonNull || var.nonNull || excused

def compatible : Shape → Bool → Shape → Bool
  | .leaf vn vnn, excused, .leaf ln lnn => nullOk (.leaf vn vnn) excused lnn && (vn == ln)
  | .list vnn v, excused, .list lnn l => nullOk (.list vnn v) excused lnn && compatible v false l
  | .leaf _ _, _, .list _ _ => false
  | .list _ _, _, .leaf _ _ => false

/-- Declarative specification, independent of the decision procedure. Default
    exceptions apply to the outermost layer only. -/
inductive Fits : Shape → Bool → Shape → Prop where
  | leaf (name : String) (vnn excused lnn : Bool) :
      (lnn = true → vnn = true ∨ excused = true) →
      Fits (.leaf name vnn) excused (.leaf name lnn)
  | list (vnn excused lnn : Bool) (v l : Shape) :
      (lnn = true → vnn = true ∨ excused = true) →
      Fits v false l →
      Fits (.list vnn v) excused (.list lnn l)

theorem nullOk_iff (var : Shape) (excused locNonNull : Bool) :
    nullOk var excused locNonNull = true ↔
      (locNonNull = true → var.nonNull = true ∨ excused = true) := by
  cases locNonNull <;> simp [nullOk]

theorem compatible_sound (v : Shape) :
    ∀ (excused : Bool) (l : Shape), compatible v excused l = true → Fits v excused l := by
  induction v with
  | leaf vn vnn =>
    intro excused l h
    cases l with
    | leaf ln lnn =>
      simp only [compatible, Bool.and_eq_true, beq_iff_eq] at h
      obtain ⟨hn, rfl⟩ := h
      exact .leaf _ _ _ _ ((nullOk_iff _ _ _).mp hn)
    | list lnn item => simp [compatible] at h
  | list vnn v ih =>
    intro excused l h
    cases l with
    | leaf ln lnn => simp [compatible] at h
    | list lnn item =>
      simp only [compatible, Bool.and_eq_true] at h
      exact .list _ _ _ _ _ ((nullOk_iff _ _ _).mp h.1) (ih _ _ h.2)

theorem compatible_complete {v : Shape} {excused : Bool} {l : Shape}
    (h : Fits v excused l) : compatible v excused l = true := by
  induction h with
  | leaf name vnn excused lnn hn =>
    simp only [compatible, Bool.and_eq_true]
    exact ⟨(nullOk_iff _ _ _).mpr hn, beq_self_eq_true name⟩
  | list vnn excused lnn v l hn _ ih =>
    simp only [compatible, Bool.and_eq_true]
    exact ⟨(nullOk_iff _ _ _).mpr hn, ih⟩

theorem fits_preserves_base {v : Shape} {excused : Bool} {l : Shape}
    (h : Fits v excused l) : v.base = l.base := by
  induction h with
  | leaf => rfl
  | list _ _ _ _ _ _ _ ih => exact ih

/-- A compatible substitution never changes the registered base name. -/
theorem substitution_preserves_base (v : Shape) (excused : Bool) (l : Shape)
    (h : compatible v excused l = true) : v.base = l.base :=
  fits_preserves_base (compatible_sound v excused l h)

theorem cross_name_rejected (v : Shape) (excused : Bool) (l : Shape)
    (h : v.base ≠ l.base) : compatible v excused l = false := by
  cases hc : compatible v excused l with
  | false => rfl
  | true => exact absurd (substitution_preserves_base v excused l hc) h

inductive Registration where
  | object
  | inputObject
  | enum
  | jsonObject

inductive Wire where
  | null
  | bool
  | int
  | float
  | string
  | enum
  | list
  | object

def admits (registered : Option Registration) (value : Wire) (opaqueOk : Bool) : Bool :=
  match registered, value with
  | some .jsonObject, .object => opaqueOk
  | _, _ => false

/-- A present non-null leaf passes exactly when its name is registered as an
    object scalar, it is an object and opaque processing succeeds. -/
theorem admits_iff (registered : Option Registration) (value : Wire) (opaqueOk : Bool) :
    admits registered value opaqueOk = true ↔
      registered = some .jsonObject ∧ value = .object ∧ opaqueOk = true := by
  cases registered with
  | none => simp [admits]
  | some kind => cases kind <;> cases value <;> simp [admits]

theorem non_object_rejected (registered : Option Registration) (value : Wire) (opaqueOk : Bool)
    (h : value ≠ .object) : admits registered value opaqueOk = false := by
  cases hc : admits registered value opaqueOk with
  | false => rfl
  | true => exact absurd ((admits_iff registered value opaqueOk).mp hc).2.1 h

/-- A borrowed direct variable, checked under its declaration, passes the same
    leaf rule at every compatible location. -/
theorem borrowed_keeps_admission (lookup : String → Option Registration)
    (v : Shape) (excused : Bool) (l : Shape) (value : Wire) (opaqueOk : Bool)
    (h : compatible v excused l = true) :
    admits (lookup v.base) value opaqueOk = admits (lookup l.base) value opaqueOk := by
  rw [substitution_preserves_base v excused l h]
