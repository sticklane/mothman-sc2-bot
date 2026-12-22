-- Scope: the air exception alone, after the common rotation guards.
-- 'active' means a group evacuation is already in progress.
structure Evidence where
  hallHit : Bool
  workersHit : Bool
  onePending : Bool  -- all outstanding tags known and exactly one left
  canWait : Bool
  safeTransfer : Bool

def permit (active : Bool) (e : Evidence) : Bool :=
  e.hallHit && (!active || (!e.workersHit && e.onePending)) &&
  e.canWait && !e.safeTransfer

-- Even a previously valid release cannot authorize a later unsafe tick.
theorem necessary (a : Bool) (e : Evidence) (h : permit a e = true) :
    e.hallHit = true ∧ e.canWait = true ∧ e.safeTransfer = false := by
  simp [permit] at h
  exact ⟨h.1.1.1, h.1.2, h.2⟩

-- A raid that never obtains clearance must keep its reservation through
-- any number of observations, assuming no other controller releases it.
def stillReserved : List Evidence → Bool
  | [] => true
  | e :: es => !permit true e && stillReserved es

theorem hold (es : List Evidence)
    (blocked : ∀ e ∈ es, e.workersHit = true ∨ e.onePending = false) :
    stillReserved es = true := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    have rest := ih (fun x hx => blocked x (List.mem_cons_of_mem _ hx))
    rcases blocked e (by simp) with hit | missing <;>
      simp [stillReserved, permit, *]

-- A healthy group can resume even after a precautionary evacuation.
theorem resume (active : Bool) :
    permit active ⟨true, false, true, true, false⟩ = true := by
  cases active <;> rfl

-- Emit every Boolean input for comparison against the production expression.
def main : IO Unit := do
  for n in [0:64] do
    let bit := fun i => n.testBit i
    let e := Evidence.mk (bit 1) (bit 2) (bit 3) (bit 4) (bit 5)
    IO.println (if permit (bit 0) e then "1" else "0")
