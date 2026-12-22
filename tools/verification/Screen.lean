-- One visible target, one deployed gun, no hazard or forced evacuation.
-- Only escorts already moving away need a shot before turning.
structure Actor where
  tag : Nat
  leaving : Bool
  ready : Bool
  inReach : Bool

def selected (u : Actor) : Bool := !u.leaving || (u.ready && u.inReach)

def eligible (group : List Actor) : List Actor := group.filter selected

-- The gun fires separately. An ordinary main-army escort cannot get
-- a solo click in this squad of at least four combat units.
def volley (group : List Actor) : List Actor :=
  if (eligible group).length ≥ 2 then eligible group else []

-- Grouping with a ready gun can never enlist an unready withdrawing escort.
theorem safe_turn (group : List Actor) (u : Actor) (sent : u ∈ volley group)
    (back : u.leaving = true) : u.ready = true ∧ u.inReach = true := by
  unfold volley at sent
  split at sent
  · simpa [selected, back] using (List.mem_filter.mp sent).2
  · contradiction

-- A ready shooter joins whenever an escort batch is allowed.
theorem keep_shooter (group : List Actor) (u : Actor) (here : u ∈ group)
    (batch : (eligible group).length ≥ 2)
    (ready : u.ready = true) (close : u.inReach = true) : u ∈ volley group := by
  simp only [volley, batch, ↓reduceIte]
  exact List.mem_filter.mpr ⟨here, by simp [selected, ready, close]⟩

def main : IO Unit := do
  -- Each escort is idle, moving while reloading, or moving and ready.
  for n in [:1458] do
    let escorts : List Actor := (List.range 6).map fun i =>
      let state := n / 3^i % 3
      ⟨i + 2, state != 0, state != 1, decide (n ≥ 729)⟩
    let tags := (volley escorts).map fun u => toString u.tag
    IO.println s!"({n} {String.intercalate " " ("1" :: tags)})"
