-- Only changes attributable to the requested Tank transition.
inductive Route where
  | deploy | remoteDeploy | remoteExit | escape | advance | clear | wave
  deriving DecidableEq

def Route.ability : Route → Nat
  | .deploy | .remoteDeploy => 388
  | _ => 390

structure History where
  mode : Nat
  remote : Nat
  contact : Nat
  unroot : Nat
  recallStart : Option Nat
  outOfRange : Option Nat
  blind : Option Nat

structure Tick where
  frame : Nat
  request : Nat → Option Route
  issued : List (Nat × Nat)

def record (h : History) (f : Nat) : Route → History
  | .deploy => {h with mode := f, contact := f}
  | .remoteDeploy => {h with mode := f, remote := f, contact := f}
  | .remoteExit => {h with unroot := f, recallStart := none}
  | .escape => {h with mode := f}
  | .advance => {h with mode := f, outOfRange := none}
  | .clear | .wave => {h with mode := f, outOfRange := none, blind := none}

def step (tag : Nat) (h : History) (t : Tick) : History :=
  match t.request tag with
  | none => h
  | some r =>
    if (tag, r.ability) ∈ t.issued then record h t.frame r else h

-- A different Tank or the opposite direction cannot start this timer.
theorem unchanged (tag : Nat) (h : History) (ts : List Tick)
    (miss : ∀ t ∈ ts, ∀ r, t.request tag = some r → (tag, r.ability) ∉ t.issued) :
    ts.foldl (step tag) h = h := by
  induction ts with
  | nil => rfl
  | cons t ts ih =>
    have skip : step tag h t = h := by
      cases req : t.request tag with
      | none => simp [step, req]
      | some r => simp [step, req, miss t (by simp) r req]
    rw [List.foldl_cons, skip]
    exact ih fun u hu => miss u (by simp [hu])

def timersReady (h : History) (now : Nat) : Prop :=
  h.mode + 36 ≤ now ∧ h.remote + 16 ≤ now ∧ h.unroot + 36 ≤ now

theorem dwell (tag : Nat) (h : History) (t : Tick) (r : Route)
    (requested : t.request tag = some r) (sent : (tag, r.ability) ∈ t.issued)
    (clock : h.remote ≤ t.frame ∧ h.unroot ≤ t.frame ∧ h.mode ≤ t.frame) (now : Nat) :
    timersReady (step tag h t) now ↔ t.frame + 36 ≤ now := by
  simp only [step, requested, sent]
  cases r <;> simp [timersReady, record] <;> omega

theorem remote_retry (tag : Nat) (h : History) (t : Tick)
    (requested : t.request tag = some .remoteExit) (sent : (tag, 390) ∈ t.issued) :
    (step tag h t).unroot = t.frame := by
  simp [step, requested, Route.ability, sent, record]

-- Unlike the per-Tank timers, the leapfrog clock is shared by the line.
def waveClock (old : Nat) (t : Tick) : Nat :=
  if t.issued.any (fun (tag, ab) => ab == 390 && t.request tag == some .wave)
  then t.frame else old

theorem wave_advanced (old : Nat) (t : Tick) (later : old < t.frame) :
    old < waveClock old t ↔ ∃ tag, (tag, 390) ∈ t.issued ∧ t.request tag = some .wave := by
  simp [waveClock, List.any_eq_true]
  split <;> simp_all
  · rename_i existsOrder
    obtain ⟨tag, _, issued, rfl, req⟩ := existsOrder
    exact ⟨tag, issued, req⟩
  · rename_i absent
    exact fun tag issued => absent tag 390 issued rfl

def routes : Array (Option Route) :=
  #[none, some .deploy, some .remoteDeploy, some .remoteExit,
    some .escape, some .advance, some .clear, some .wave]

def main : IO Unit := do
  for a in [:routes.size] do
    for b in [:routes.size] do
      for n in [:16] do
        let issued := [(1,388), (2,388), (1,390), (2,390)].zipIdx.filterMap
          fun (sig, i) => if n.testBit i then some sig else none
        let t : Tick := ⟨140, fun tag => routes[if tag == 1 then a else b]?.join, issued⟩
        for tag in [1, 2] do
          let h := step tag ⟨10 + tag, 20 + tag, 30 + tag, 40 + tag,
            some (50 + tag), some (60 + tag), some (70 + tag)⟩ t
          IO.println s!"({a} {b} {n} {tag} {h.mode} {h.remote} {h.contact} {h.unroot} {h.recallStart.getD 0} {h.outOfRange.getD 0} {h.blind.getD 0} {waveClock 80 t})"
