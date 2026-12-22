-- Reinforcements between volleys, just outside immediate weapon range.
-- No artillery, dodges, or other commitments. Another fight is retreating.
structure Contact where
  winning : Bool
  ready : Bool
  oneStep : Bool
  visible : Bool
  alone : Bool
  evacuation : Bool
  orderedBack : Bool
  nearbyRetreat : Bool
  onScreen : Bool
  armed : Bool

def engage (c : Contact) : Bool :=
  c.winning && c.ready && c.oneStep && c.visible && c.alone &&
  !c.evacuation && !c.orderedBack && !c.nearbyRetreat && c.onScreen && c.armed

-- Unrelated withdrawals are harmless when the escort could otherwise fire.
theorem remote (c : Contact) (safe : ¬c.evacuation) (other : ¬c.orderedBack)
    (far : ¬c.nearbyRetreat) :
    engage c = (c.winning && c.ready && c.oneStep && c.visible &&
                c.alone && c.onScreen && c.armed) := by
  simp [engage, safe, other, far]

theorem local_exit (c : Contact) (h : c.evacuation ∨ c.orderedBack ∨ c.nearbyRetreat) :
    engage c = false := by
  rcases h with h | h | h <;> simp [engage, h]

theorem cannot_chase (c : Contact) (h : ¬c.visible ∨ ¬c.onScreen ∨ ¬c.oneStep) :
    engage c = false := by
  rcases h with h | h | h <;> simp [engage, h]

def main : IO Unit := do
  for n in [:1024] do
    let f := n.testBit
    let c : Contact := ⟨f 0, f 1, f 2, f 3, f 4, f 5, f 6, f 7, f 8, f 9⟩
    IO.println s!"({n} {if engage c then 1 else 0})"
