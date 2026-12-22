-- Only the writes made by deployment requests. Other tactics can also
-- update contact or order a Tank to leave Siege Mode.
structure History where
  mode : Nat
  remote : Nat
  contact : Nat

structure Tick where
  frame : Nat
  request : Nat → Option Bool  -- none, viewport, control group
  issued : List (Nat × Nat)    -- actor and ability

def step (tag : Nat) (h : History) (t : Tick) : History :=
  match t.request tag with
  | none => h
  | some off =>
    if (tag, 388) ∈ t.issued then
      ⟨t.frame, if off then t.frame else h.remote, t.frame⟩
    else h

-- Missing one Tank from a group can happen over many camera visits.
theorem unchanged (tag : Nat) (h : History) (ts : List Tick)
    (miss : ∀ t ∈ ts, t.request tag = none ∨ (tag, 388) ∉ t.issued) :
    ts.foldl (step tag) h = h := by
  induction ts with
  | nil => rfl
  | cons t ts ih =>
    have skip : step tag h t = h := by
      rcases miss t (by simp) with no | no
      · simp [step, no]
      · unfold step
        split <;> simp [no]
    rw [List.foldl_cons, skip]
    exact ih fun u hu => miss u (by simp [hu])

-- Assume no other mode change and no more recent unroot attempt.
def timersReady (h : History) (now : Nat) : Prop :=
  h.mode + 36 ≤ now ∧ h.remote + 16 ≤ now

theorem dwell (tag : Nat) (h : History) (t : Tick) (off : Bool)
    (requested : t.request tag = some off) (sent : (tag, 388) ∈ t.issued)
    (clock : h.remote ≤ t.frame) (now : Nat) :
    timersReady (step tag h t) now ↔ t.frame + 36 ≤ now := by
  cases off <;> simp [timersReady, step, requested, sent] <;> omega

def route (n : Nat) : Option Bool :=
  if n == 0 then none else some (n == 2)

def main : IO Unit := do
  for a in [:3] do
    for b in [:3] do
      for n in [:16] do
        let sent := [(1,388), (2,388), (1,16), (2,390)].zipIdx.filterMap
          fun (sig, i) => if n.testBit i then some sig else none
        let t : Tick := ⟨140, fun tag => route (if tag == 1 then a else b), sent⟩
        for tag in [1, 2] do
          let h := step tag ⟨10 + tag, 20 + tag, 30 + tag⟩ t
          IO.println s!"({a} {b} {n} {tag} {h.mode} {h.remote} {h.contact})"
