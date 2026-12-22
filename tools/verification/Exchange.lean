-- One confirmed tag can be in several local observations. Its death
-- contributes at most once, before applying the squad withdrawal rule.
def credit (nearby : List Bool) (reported present : Bool) (value : Nat) : Nat :=
  if reported && !present && nearby.any id then value else 0

theorem overlap (xs ys : List Bool) (r p : Bool) (v : Nat) :
    credit (xs ++ true :: ys) r p v = credit [true] r p v := by
  simp [credit, List.any_append]

theorem unconfirmed (xs : List Bool) (r p : Bool) (v : Nat) (h : r = false ∨ p = true) :
    credit xs r p v = 0 := by
  rcases h with h | h <;> simp [credit, h]

theorem unrelated (xs : List Bool) (r p : Bool) (v : Nat)
    (h : ∀ x ∈ xs, x = false) : credit xs r p v = 0 := by
  have no : xs.any id = false := by
    induction xs with
    | nil => rfl
    | cons x xs ih =>
      simp [h x (by simp), ih (fun y hy => h y (by simp [hy]))]
  simp [credit, no]

-- One continuous engagement, no expiry, emergency overrides or previous
-- latch. The staging step records the same casualties as a committed step.
structure Trade where
  lost : Nat
  killed : Nat

def record (before event : Trade) : Trade :=
  ⟨before.lost + event.lost, before.killed + event.killed⟩

def withdraw (eligible : Bool) (start : Nat) (t : Trade) : Bool :=
  eligible && decide (start ≥ 400 ∧ 4 * t.lost ≥ start ∧ 5 * t.killed < 3 * t.lost)

theorem stage_waits (start : Nat) (t : Trade) : withdraw false start t = false := by
  simp [withdraw]

theorem opening_included (start : Nat) (a b : Trade) :
    withdraw true start (record a b) = withdraw true start (record b a) := by
  simp [record, Nat.add_comm]

theorem enough_return (t : Trade) (start : Nat) (h : 5 * t.killed ≥ 3 * t.lost) :
    withdraw true start t = false := by
  simp [withdraw, Nat.not_lt.mpr h]

-- Ten Stalkers, a full-health Carrier and an optional reinforcement
-- that forces a new decision after the opening exchange.
def main : IO Unit := do
  for layout in [:3] do
    for ship in [:3] do
      for n in [:16] do
        let observations := match layout with
          | 0 => [ship == 1]
          | 1 => [ship == 0 || ship == 1, ship == 1 || ship == 2]
          | _ => [ship == 0, ship == 2]
        let kills := credit observations (n.testBit 0) (n.testBit 1) 600
        let loss := if n.testBit 2 then 525 else 0
        let opening : Trade := ⟨loss, kills⟩
        let staged := n.testBit 3
        let outcome := if staged then record opening ⟨0, 0⟩ else opening
        IO.println s!"({layout} {ship} {n} {kills} {if withdraw true 1750 outcome then 1 else 0})"
