-- One caster. The observation already refers to the stored actor and target.
namespace LockOn

inductive State where
  | idle | watch | pending | active | cooling
  deriving DecidableEq
open State

structure Observation where
  age : Nat
  broken : Bool
  marked : Bool
  matching : Bool

inductive Event where
  | proposal | emitted | automatic | observe (o : Observation)
open Event

def step (s : State) : Event → State
  | proposal => s
  | emitted => pending
  | automatic => if s = idle then watch else s
  | observe o =>
    match s with
    | pending =>
      if o.broken || o.age >= 36 then idle
      else if 1 ≤ o.age ∧ o.age ≤ 8 ∧ o.marked ∧ o.matching then active
      else pending
    | watch => if o.broken || !o.marked then idle else watch
    | active => if o.broken || !o.marked then cooling else active
    | other => other

-- Even arbitrary interleavings of planning, automatic fire and sightings
-- cannot grant a tether or its cooldown without an admitted command.
theorem noEmission (es : List Event) (h : emitted ∉ es)
    (s : State) (hs : s = idle ∨ s = watch) :
    es.foldl step s = idle ∨ es.foldl step s = watch := by
  induction es generalizing s with
  | nil => exact hs
  | cons e es ih =>
    simp only [List.mem_cons, not_or] at h
    apply ih h.2
    rcases hs with rfl | rfl <;> cases e <;> simp_all [step]
    all_goals grind

theorem confirmation (o : Observation) :
    step pending (observe o) = active ↔
      o.broken = false ∧ 1 ≤ o.age ∧ o.age ≤ 8 ∧ o.marked ∧ o.matching := by
  simp [step]
  split <;> simp_all
  intro intact _ within
  simp [intact] at *
  omega

theorem retry (o : Observation) (expired : o.age ≥ 36) :
    step pending (observe o) = idle := by simp [step, expired]

theorem release (o : Observation) (lost : o.broken ∨ o.marked = false) :
    step active (observe o) = cooling ∧ step watch (observe o) = idle := by
  rcases lost with h | h <;> simp [step, h]

end LockOn

-- Tabulate the observable state after one attempt. Pending and watch
-- are deliberately invisible to callers deciding whether to steer.
open LockOn in
def main : IO Unit := do
  for age in [0, 1, 4, 8, 9, 35, 36] do
    for sent in [false, true] do
      for marked in [false, true] do
        for dead in [false, true] do
          for evidence in ["engaged", "attacking", "different", "moving"] do
            let matching := evidence == "engaged" || evidence == "attacking"
            let events := [Event.proposal] ++ (if sent then [Event.emitted] else []) ++
              [Event.observe ⟨age, dead, marked, matching⟩]
            let active := events.foldl step State.idle == State.active
            IO.println s!"({age} {sent} {marked} {dead} {evidence} {active})"
