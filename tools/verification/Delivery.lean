-- One actor and one mode command. An army group and a saved wing may
-- overlap. A building can reclaim its hotkey before the order goes out.
namespace Delivery

structure State where
  army : Bool
  wing : Bool
  last : Nat
  deriving DecidableEq

structure Tick where
  frame : Nat
  alive : Bool
  seen : Bool       -- in the fixated viewport before any jump
  excluded : Bool   -- leave this actor out of the army box
  reserved : Bool   -- prior wing uses a slot reserved for a separate role
  reclaim : Bool    -- a regular binding took the old wing key
  save : Bool       -- the batcher chose to save this local box
  requested : Bool
  granted : Bool    -- downstream gates may withhold any legal order

def armyAfter (s : State) (t : Tick) : Bool :=
  t.alive && (if t.seen then !t.excluded && (s.army || !t.reserved) else s.army)

def issue (s : State) (t : Tick) : Bool :=
  t.alive && (t.seen || s.army || (s.wing && !t.reclaim)) && t.requested && t.granted

def step (s : State) (t : Tick) : State :=
  let army := armyAfter s t
  let wing := t.alive && ((s.wing && !t.reclaim) || (t.save && t.seen && army))
  ⟨army, wing, if issue s t then t.frame else s.last⟩

-- Even a long sequence of camera bids cannot make an unseen actor
-- selectable. A lost binding starts this guarantee again.
theorem unseen (s : State) (ts : List Tick) (free : s.army = false ∧ s.wing = false)
    (away : ∀ t ∈ ts, t.seen = false) : ts.foldl step s = s := by
  induction ts with
  | nil => rfl
  | cons t ts ih =>
    have hold : step s t = s := by
      cases s
      simp_all [step, armyAfter, issue, away t (by simp)]
    rw [List.foldl_cons, hold]
    exact ih fun u hu => away u (by simp [hu])

theorem newWing (s : State) (t : Tick) (absent : s.wing = false)
    (saved : (step s t).wing = true) : t.seen = true ∧ (step s t).army = true := by
  simp [step, absent] at saved
  exact ⟨saved.2.1.2, saved.2.2⟩

theorem lost (s : State) (t : Tick) (dead : t.alive = false) :
    step s t = ⟨false, false, s.last⟩ := by simp [step, armyAfter, issue, dead]

theorem exclusion (s : State) (t : Tick)
    (here : t.seen = true) (out : t.excluded = true) (alive : t.alive = true) :
    (step s t).army = false ∧ (step s t).wing = (s.wing && !t.reclaim) := by
  simp [step, armyAfter, here, out, alive]

theorem remote (s : State) (t : Tick) (away : t.seen = false) :
    issue s t = true ↔ t.alive = true ∧ (s.army = true ∨ (s.wing = true ∧ t.reclaim = false)) ∧
      t.requested = true ∧ t.granted = true := by
  simp [issue, away, and_assoc]

theorem reclaim (s : State) (t : Tick) (away : t.seen = false)
    (spareOnly : s.army = false) (taken : t.reclaim = true) :
    step s t = ⟨false, false, s.last⟩ := by
  simp [step, armyAfter, issue, away, spareOnly, taken]

theorem denied (s : State) (ts : List Tick)
    (drop : ∀ t ∈ ts, t.granted = false) : (ts.foldl step s).last = s.last := by
  induction ts generalizing s with
  | nil => rfl
  | cons t ts ih =>
    rw [List.foldl_cons, ih _ (fun u hu => drop u (by simp [hu]))]
    simp [step, issue, drop t (by simp)]

theorem advance (s : State) (t : Tick) (fresh : s.last < t.frame) :
    s.last < (step s t).last ↔ issue s t = true := by
  simp [step]
  split <;> simp_all

end Delivery

-- The Racket driver carries the actual frame numbers. Use two distinct
-- timestamps here to encode keep vs replace for every Boolean input.
open Delivery in
def main : IO Unit := do
  for n in [:1024] do
    let s : State := ⟨n.testBit 0, n.testBit 1, 0⟩
    let t : Tick := ⟨1, n.testBit 2, n.testBit 3, n.testBit 4, n.testBit 5,
                      n.testBit 6, n.testBit 7, n.testBit 8, n.testBit 9⟩
    let next := step s t
    IO.println s!"({n} {next.army.toNat} {next.wing.toNat} {next.last})"
