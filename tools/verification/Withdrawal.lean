-- One base, visible ranged attackers and a guard still in range.
-- The output remembers whether miners can continue to return home.
def holdRecall (held same outgoing danger : Bool) : Bool :=
  !danger && (outgoing || (held && same))

theorem breach (held same outgoing : Bool) :
    holdRecall held same outgoing true = false := by simp [holdRecall]

theorem replacement (held danger : Bool) :
    holdRecall held false false danger = false := by simp [holdRecall]

-- Any number of pauses to fire by the same pack outside the line.
def pauses (n : Nat) (held : Bool) : Bool :=
  match n with
  | 0 => held
  | k + 1 => holdRecall (pauses k held) true false false

theorem noChase (n : Nat) : pauses n true = true := by
  induction n with
  | zero => rfl
  | succ k ih => simp [pauses, ih, holdRecall]

-- Each transition is followed by a stationary pack. An intervening
-- breach or a new contact must not leave an old withdrawal active.
def main : IO Unit := do
  for n in [0:256] do
    let held := n.testBit 0
    let same := !(n.testBit 1)
    let outgoing := n.testBit 2
    let breachNow := n.testBit 3 || n.testBit 4 || n.testBit 5 || n.testBit 7
    let danger := breachNow || (n.testBit 6 && !(held && same))
    let next := holdRecall held same outgoing danger
    let pause := holdRecall next true false false
    IO.println s!"({n} {next.toNat} {pause.toNat})"
