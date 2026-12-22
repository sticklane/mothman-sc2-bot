-- One ordinary kite waypoint in a favorable exchange. An engagement
-- can still reference the previous victim on the frame it dies.
structure Shooter where
  attacking : Bool
  engagedHere : Bool
  deathReported : Bool
  orderConflicts : Bool
  inRange : Bool

structure Contact where
  loneRanged : Bool
  leavesRange : Bool

def covering (s : Shooter) : Bool :=
  s.attacking && s.inRange &&
    (s.engagedHere || (s.deathReported && !s.orderConflicts))

-- True means suppress this shared Move and keep existing orders.
def hold (c : Contact) (group : List Shooter) : Bool :=
  c.loneRanged && c.leavesRange && group.all covering

theorem member_safe (c : Contact) (group : List Shooter) (s : Shooter)
    (kept : hold c group) (member : s ∈ group) : covering s := by
  simp [hold, List.all_eq_true] at kept
  exact kept.2 s member

theorem no_stale_transfer (s : Shooter) (other : s.engagedHere = false)
    (conflict : s.orderConflicts) : covering s = false := by
  simp [covering, other, conflict]

theorem transfer (s : Shooter) (a : s.attacking) (r : s.inRange)
    (k : s.deathReported) (ok : s.orderConflicts = false) :
    covering s := by simp [covering, a, r, k, ok]

theorem step_still_in_range (c : Contact) (group : List Shooter)
    (safe : c.leavesRange = false) : hold c group = false := by
  simp [hold, safe]

-- A report is an observation, not a latch. Losing the report releases
-- the group while the shooter still names the old victim.
theorem release (c : Contact) (s : Shooter) (rest : List Shooter)
    (other : s.engagedHere = false) :
    hold c ({s with deathReported := false} :: rest) = false := by
  simp [hold, covering, other]

-- Counterexample to the stronger claim that every explicit attack
-- target must match the engagement. This is the live-target path.
example : hold ⟨true, true⟩ [⟨true, true, false, true, true⟩] = true := by
  decide

def main : IO Unit := do
  -- Bit 9 also tests the absence of an explicit target when no conflict is set.
  for n in [:1024] do
    let bit := n.testBit
    let s : Shooter := ⟨bit 0, bit 1, bit 2, bit 3, bit 4⟩
    let mate : Shooter := ⟨bit 5, true, false, false, true⟩
    let contact : Contact := ⟨bit 6 && !bit 7, bit 8⟩
    let step := fun shooter => if hold contact [shooter, mate] then 1 else 0
    IO.println s!"({n} {step s} {step {s with deathReported := false}})"
