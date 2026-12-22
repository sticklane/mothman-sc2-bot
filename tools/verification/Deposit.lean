-- Two visible patches with clear approaches. Only the near patch has
-- an exposed deposit leg. An escape leads out of every shooter's reach.
inductive Choice where
  | wait | near | far | escape
  deriving DecidableEq, Repr

def choose (near far lethal idle escaping : Bool) : Choice :=
  if near && !lethal then .near
  else if far then .far
  else if near && idle && escaping then .escape
  else .wait

-- A delayed visit can change the order from Move to idle. It must
-- never turn a rejected return into an ordinary mining assignment.
theorem delay (near far lethal escaping : Bool) :
    choose near far lethal true escaping = choose near far lethal false escaping ∨
    (near && !far && lethal && escaping) = true := by
  decide +revert

theorem escapeOnly (near far lethal idle escaping : Bool) :
    choose near far lethal idle escaping = .escape ↔
      (near && !far && lethal && idle && escaping) = true := by
  decide +revert

theorem alternative (near idle escaping : Bool) :
    choose near true true idle escaping = .far := by
  decide +revert

-- Concrete fixture in check-deposit.rkt. Each Stalker deals 13 damage
-- to a Drone. Only the closer Stalker can also hit its initial position.
def main : IO Unit := do
  for hp in [2, 13, 15, 26, 40] do
    for n in [0:32] do
      let near := n.testBit 0
      let far := n.testBit 1
      let idle := n.testBit 2
      let close := n.testBit 3
      let other := n.testBit 4
      let damage := (if close then 13 else 0) + (if other then 13 else 0)
      let action := choose near far (decide (hp ≤ damage)) idle (close && !other)
      let patch := match action with
        | .near | .escape => 800
        | .far => 801
        | .wait => 0
      IO.println s!"({hp} {n} {patch})"
