inductive HttpPhase where
  | preflight | identity | body | admitted | executing | terminal
  deriving DecidableEq

structure HttpState where
  phase : HttpPhase
  calls : Nat
  deriving DecidableEq

inductive HttpStep : HttpState → HttpState → Prop where
  | preflightOk : HttpStep ⟨.preflight, 0⟩ ⟨.identity, 0⟩
  | preflightReject : HttpStep ⟨.preflight, 0⟩ ⟨.terminal, 0⟩
  | allow : HttpStep ⟨.identity, 0⟩ ⟨.body, 0⟩
  | deny : HttpStep ⟨.identity, 0⟩ ⟨.terminal, 0⟩
  | bodyComplete : HttpStep ⟨.body, 0⟩ ⟨.admitted, 0⟩
  | bodyMissing : HttpStep ⟨.body, 0⟩ ⟨.terminal, 0⟩
  | dispatch : HttpStep ⟨.admitted, 0⟩ ⟨.executing, 1⟩
  | finish : HttpStep ⟨.executing, 1⟩ ⟨.terminal, 1⟩
  | stutter (n : Nat) : HttpStep ⟨.terminal, n⟩ ⟨.terminal, n⟩

inductive HttpReachable : HttpState → Prop where
  | initial : HttpReachable ⟨.preflight, 0⟩
  | next {s t} : HttpReachable s → HttpStep s t → HttpReachable t

def HttpSafe (s : HttpState) : Prop :=
  s.calls ≤ 1 ∧ (s.phase = .admitted → s.calls = 0) ∧
    (s.phase = .executing → s.calls = 1)

theorem http_reachable_safe {s : HttpState} (h : HttpReachable s) : HttpSafe s := by
  induction h with
  | initial => simp [HttpSafe]
  | next reachable step ih =>
    cases step <;> simp_all [HttpSafe]

theorem http_dispatch_bound {s : HttpState} (h : HttpReachable s) : s.calls ≤ 1 :=
  (http_reachable_safe h).1

theorem http_admitted_once {s t : HttpState} (h : HttpStep s t)
    (admitted : s.phase = .admitted) : t.calls = 1 := by
  cases h <;> simp_all

theorem http_terminal_preserves_count {s t : HttpState} (h : HttpStep s t)
    (terminal : s.phase = .terminal) : t.calls = s.calls := by
  cases h <;> simp_all
