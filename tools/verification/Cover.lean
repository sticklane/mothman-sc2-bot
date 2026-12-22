-- Offscreen Tank decisions at the point where a camera visit supplies
-- the current squad. Other conditions can still prevent an order.
structure Contact where
  dwell : Bool
  overrun : Bool
  threat : Bool
  recent : Bool
  visible : Bool
  exchange : Bool

def hold (lookup : Bool) (main : Option Bool) (focus : Bool) (c : Contact) : Bool :=
  let retreat := if lookup then main.getD focus else focus
  c.dwell || if retreat then c.visible && c.exchange
             else !c.overrun && (c.threat || c.recent)

-- Given the owning squad, a camera switch cannot change the decision.
theorem independent (m a b : Bool) (c : Contact) :
    hold true (some m) a c = hold true (some m) b c := by
  simp [hold]

theorem covering (a : Bool) (c : Contact)
    (seen : c.visible = true) (exchange : c.exchange = true) :
    hold true (some true) a c = true := by
  simp [hold, seen, exchange]

-- An enemy in the blind spot alone cannot pin a retreating Tank.
theorem free (a : Bool) (c : Contact)
    (ready : c.dwell = false) (clear : c.exchange = false) :
    hold true (some true) a c = false := by
  simp [hold, ready, clear]

def main : IO Unit := do
  for n in [:1024] do
    let b := n.testBit
    let c : Contact := ⟨b 4, b 5, b 6, b 7, b 8, b 9⟩
    let owner := if b 1 then some (b 2) else none
    IO.println s!"({n} {hold (b 0) owner (b 3) c})"
