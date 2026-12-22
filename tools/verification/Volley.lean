-- One selected ranged attacker in a reinforcement group. The destination
-- is nearby. No rally, explicit disengagement, point target or recent kill.
structure Contact where
  split : Bool
  winning : Bool
  reachable : Bool
  ready : Bool
  engaged : Bool
  otherWinning : Bool

inductive Order where
  | attack | move | idle
  deriving DecidableEq

-- Which order remains if a proposed group Move reaches this filter?
def step (o : Order) (c : Contact) (withdraw : Bool) : Order :=
  if o == .attack && withdraw && c.split && c.winning && c.reachable &&
      (c.ready || c.engaged) then .attack else .move

theorem preserves_reload (c : Contact) (s : c.split) (w : c.winning)
    (r : c.reachable) (e : c.engaged) :
    step .attack c true = .attack := by simp [step, s, w, r, e]

theorem independent (o : Order) (c : Contact) (w b : Bool) :
    step o {c with otherWinning := b} w = step o c w := by rfl

-- No latch. If a forecast turns or range opens on the next observation,
-- the next short retreat is admitted regardless of the previous order.
theorem release (o : Order) (a b : Contact) (w : Bool)
    (h : b.winning = false ∨ b.reachable = false ∨ b.split = false) :
    step (step o a w) b true = .move := by
  rcases h with h | h | h <;> simp [step, h]

theorem no_resume (c : Contact) (w : Bool) :
    step .move c w = .move ∧ step .idle c w = .move := by simp [step]

def main : IO Unit := do
  for i in [:3] do
    let o := if i == 0 then Order.attack else if i == 1 then .move else .idle
    for n in [:128] do
      let bit := n.testBit
      let c : Contact := ⟨bit 0, bit 1, bit 2, bit 3, bit 4, bit 5⟩
      IO.println s!"({i} {n} {if step o c (bit 6) == .move then 1 else 0})"
