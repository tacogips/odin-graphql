-- Budget accounting contract for the embedded GraphQL server (graphql/budget.odin).
--
-- Mathematical contract (on Nat): with limit L and prior usage u <= L, charging
-- cost c succeeds iff u + c <= L and then yields u + c; a refused charge keeps u.
-- A successful sequence of charges ends at u + sum costs and never exceeds L.
-- The executable UInt64 guard `u <= L && c <= L - u` is proved equal to that
-- decision, so neither the subtraction underflows nor the addition overflows.

set_option linter.unusedSimpArgs false

/-- Total roots include skipped occurrences, before response-key merging. -/
def policyAdmission (ordinary single : Bool) (total included : Nat) (hasAlias : Bool) : Bool :=
  ordinary && (!single || (decide (total = 1) && decide (included = 1) && !hasAlias))

theorem policyAdmission_iff (ordinary single : Bool) (total included : Nat) (hasAlias : Bool) :
    policyAdmission ordinary single total included hasAlias = true ↔
      ordinary = true ∧ (single = false ∨ (total = 1 ∧ included = 1 ∧ hasAlias = false)) := by
  simp [policyAdmission, and_assoc]

theorem generalPolicy (ordinary : Bool) (total included : Nat) (hasAlias : Bool) :
    policyAdmission ordinary false total included hasAlias = ordinary := by
  simp [policyAdmission]

/-- Single mode retains ordinary admission and checks the pre-merge facts. -/
theorem singlePolicy_iff (ordinary : Bool) (total included : Nat) (hasAlias : Bool) :
    policyAdmission ordinary true total included hasAlias = true ↔
      ordinary = true ∧ total = 1 ∧ included = 1 ∧ hasAlias = false := by
  simp [policyAdmission, and_assoc]

/-- Two expanded occurrences are denied even if one is skipped or they merge. -/
theorem singlePolicy_two_roots (ordinary : Bool) (included : Nat) (hasAlias : Bool) :
    policyAdmission ordinary true 2 included hasAlias = false := by
  simp [policyAdmission]

/-- Alias evidence covers every reachable field, independently of inclusion. -/
theorem singlePolicy_alias (ordinary : Bool) (total included : Nat) :
    policyAdmission ordinary true total included true = false := by
  simp [policyAdmission]

/-- An ordinarily admitted, included, unaliased single root is accepted. -/
theorem singlePolicy_witness : policyAdmission true true 1 1 false = true := by
  decide

/-- Mathematical charge on naturals. -/
def charge (L u c : Nat) : Option Nat :=
  if u + c ≤ L then some (u + c) else none

/-- Usage after one attempted charge: a refusal preserves usage. -/
def step (L u c : Nat) : Nat :=
  match charge L u c with
  | some v => v
  | none => u

/-- Charge a sequence of costs; the first refusal fails the whole sequence. -/
def chargeAll (L : Nat) : Nat → List Nat → Option Nat
  | u, [] => some u
  | u, c :: cs =>
    match charge L u c with
    | some v => chargeAll L v cs
    | none => none

/-- The guard shared with production Odin. -/
def canCharge (limit used cost : UInt64) : Bool :=
  decide (used ≤ limit) && decide (cost ≤ limit - used)

/-- Usage after the guarded charge. -/
def nextUsed (limit used cost : UInt64) : UInt64 :=
  if canCharge limit used cost then used + cost else used

-- PROOFS

theorem charge_some_iff (L u c v : Nat) (_h : u ≤ L) :
    charge L u c = some v ↔ u + c ≤ L ∧ v = u + c := by
  unfold charge
  split <;> simp_all [eq_comm] <;> omega

theorem charge_none_iff (L u c : Nat) :
    charge L u c = none ↔ ¬ (u + c ≤ L) := by
  unfold charge
  split <;> simp_all

theorem step_refused (L u c : Nat) (h : ¬ (u + c ≤ L)) : step L u c = u := by
  unfold step
  rw [(charge_none_iff L u c).2 h]

theorem step_accepted (L u c : Nat) (h : u + c ≤ L) : step L u c = u + c := by
  unfold step charge
  simp [h]

theorem charge_le (L u c v : Nat) (h : charge L u c = some v) : v ≤ L := by
  unfold charge at h
  split at h <;> simp_all

theorem chargeAll_sound (L : Nat) (cs : List Nat) :
    ∀ u v, u ≤ L → chargeAll L u cs = some v → v = u + cs.sum ∧ v ≤ L := by
  induction cs with
  | nil =>
    intro u v hu h
    simp [chargeAll] at h
    subst h
    simp [hu]
  | cons c cs ih =>
    intro u v hu h
    simp only [chargeAll] at h
    cases hc : charge L u c with
    | none => rw [hc] at h; simp at h
    | some w =>
      rw [hc] at h
      have hw := (charge_some_iff L u c w hu).1 hc
      have hwL : w ≤ L := by omega
      obtain ⟨h1, h2⟩ := ih w v hwL h
      refine ⟨?_, h2⟩
      rw [h1, hw.2]
      simp [List.sum_cons]
      omega

/-- The UInt64 guard accepts exactly when the prior state is valid and u + c <= L over Nat. -/
theorem canCharge_iff (limit used cost : UInt64) :
    canCharge limit used cost = true ↔
      used.toNat ≤ limit.toNat ∧ used.toNat + cost.toNat ≤ limit.toNat := by
  unfold canCharge
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · rintro ⟨h1, h2⟩
    have h1' : used.toNat ≤ limit.toNat := UInt64.le_iff_toNat_le.1 h1
    have h2' := UInt64.le_iff_toNat_le.1 h2
    rw [UInt64.toNat_sub_of_le _ _ h1] at h2'
    exact ⟨h1', by omega⟩
  · rintro ⟨h1, h2⟩
    have h1' : used ≤ limit := UInt64.le_iff_toNat_le.2 h1
    refine ⟨h1', UInt64.le_iff_toNat_le.2 ?_⟩
    rw [UInt64.toNat_sub_of_le _ _ h1']
    omega

/-- Invalid prior state (used > limit) is always refused before any subtraction matters. -/
theorem canCharge_invalid_prior (limit used cost : UInt64) (h : limit.toNat < used.toNat) :
    canCharge limit used cost = false := by
  cases hc : canCharge limit used cost
  · rfl
  · have := (canCharge_iff limit used cost).1 hc
    omega

/-- Accepted charges cannot overflow: the UInt64 sum equals the Nat sum. -/
theorem nextUsed_accepted (limit used cost : UInt64)
    (h : canCharge limit used cost = true) :
    (nextUsed limit used cost).toNat = used.toNat + cost.toNat := by
  have hc := (canCharge_iff limit used cost).1 h
  unfold nextUsed
  rw [ite_eq_left h, UInt64.toNat_add]
  have : used.toNat + cost.toNat < UInt64.size := by
    exact Nat.lt_of_le_of_lt hc.2 limit.toNat_lt
  exact Nat.mod_eq_of_lt this

theorem nextUsed_refused (limit used cost : UInt64)
    (h : canCharge limit used cost = false) : nextUsed limit used cost = used := by
  unfold nextUsed
  simp [h]

/-- For a valid prior state, nextUsed agrees with the Nat step and never exceeds the limit. -/
theorem nextUsed_matches_step (limit used cost : UInt64) (h : used.toNat ≤ limit.toNat) :
    (nextUsed limit used cost).toNat = step limit.toNat used.toNat cost.toNat ∧
    (nextUsed limit used cost).toNat ≤ limit.toNat := by
  by_cases hc : canCharge limit used cost = true
  · have h2 := (canCharge_iff limit used cost).1 hc
    rw [nextUsed_accepted limit used cost hc, step_accepted _ _ _ h2.2]
    exact ⟨rfl, h2.2⟩
  · have hf : canCharge limit used cost = false := by simpa using hc
    have hn : ¬ (used.toNat + cost.toNat ≤ limit.toNat) := by
      intro hh
      exact hc ((canCharge_iff limit used cost).2 ⟨h, hh⟩)
    rw [nextUsed_refused limit used cost hf, step_refused _ _ _ hn]
    exact ⟨rfl, h⟩

-- C ABI exports (scalar, consumed through raven-lean bindings.py).

@[export raven_budget_can_charge]
def exportCanCharge (limit used cost : UInt64) : Bool := canCharge limit used cost

@[export raven_budget_next_used]
def exportNextUsed (limit used cost : UInt64) : UInt64 := nextUsed limit used cost
