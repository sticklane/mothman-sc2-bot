-- An exact repeat within the spam window. The middle click is the
-- opposite order (point Move or targeted Attack) on a second selection.
inductive Order where
  | move | attack
  deriving DecidableEq

def opposite : Order → Order
  | .move => .attack
  | .attack => .move

structure Click where
  selected : Nat → Bool
  queued : Bool
  admitted : Bool

def update (prior : Nat → Order) (c : Click) (order : Order) (t : Nat) : Order :=
  if c.admitted && !c.queued && c.selected t then order else prior t

def retry (tags : List Nat) (history : Nat → Order) (order : Order)
    (liveMatch budget : Bool) : Bool :=
  budget && !liveMatch && tags.any (fun t => history t != order)

theorem interrupted (tags : List Nat) (o : Order) (c : Click)
    (t : Nat) (inGroup : t ∈ tags) (selected : c.selected t)
    (paid : c.admitted) (now : c.queued = false) :
    retry tags (update (fun _ => o) c (opposite o)) o false true := by
  simp only [retry, Bool.not_false, Bool.true_and, List.any_eq_true]
  exact ⟨t, inGroup, by cases o <;> simp [update, selected, paid, now, opposite]⟩

theorem preserved (prior : Nat → Order) (c : Click) (o : Order) (t : Nat)
    (unchanged : c.admitted = false ∨ c.queued = true ∨ c.selected t = false) :
    update prior c o t = prior t := by
  rcases unchanged with h | h | h <;> simp [update, h]

theorem denied (tags : List Nat) (history : Nat → Order) (o : Order)
    (live budget : Bool) (stop : live = true ∨ budget = false) :
    retry tags history o live budget = false := by
  rcases stop with h | h <;> simp [retry, h]

def main : IO Unit := do
  for n in [:256] do
    let bit := n.testBit
    let o := if bit 0 then Order.attack else Order.move
    let tags := if bit 1 then [1, 2] else [1]
    let c : Click := ⟨fun t => if t == 1 then bit 2 else if t == 2 then bit 3 else true,
                      bit 4, !bit 5⟩
    let history := update (fun _ => o) c (opposite o)
    let send := retry tags history o (bit 6) (!bit 7)
    IO.println s!"({n} {if send then 1 else 0})"
