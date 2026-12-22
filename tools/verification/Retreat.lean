-- Ordinary two or three fighter Moves with at least eight fighters alive.
-- Other combat orders in this model have at least four tags. A camera
-- visit, a macro order or a rejected proposal earns no combat credit.
structure History where
  orders : Nat
  tags : Nat
  small : Nat
  last : Int
  deriving Repr, DecidableEq

def fresh : History := ⟨0, 0, 0, -1000⟩

def large (h : History) (n : Nat) : History :=
  { h with orders := h.orders + 1, tags := h.tags + n }

def spacing (h : History) : Nat :=
  if h.tags ≥ 6 * h.orders then 12
  else if 5 * h.tags ≥ 24 * h.orders then 24 else 48

-- Cross-multiply the 4.6 mean and 32% small-order ceiling.
def funded (h : History) (n : Nat) : Prop :=
  h.orders > 0 ∧ 5 * (h.tags + n) ≥ 23 * (h.orders + 1) ∧
    25 * (h.small + 1) ≤ 8 * (h.orders + 1)

instance (h : History) (n : Nat) : Decidable (funded h n) := by
  unfold funded
  infer_instance

structure Request where
  size : Nat
  tick : Nat
  available : Bool  -- all other checks including selection and budget pass

def sent (h : History) (r : Request) : Bool :=
  r.available && decide (funded h r.size ∧ r.tick ≥ h.last + spacing h)

def step (h : History) (r : Request) : History :=
  if sent h r then ⟨h.orders + 1, h.tags + r.size, h.small + 1, r.tick⟩ else h

theorem no_credit_for_denial (h : History) (r : Request) (no : sent h r = false) :
    step h r = h := by simp [step, no]

theorem too_few (h : History) (n : Nat) (few : h.orders < 3) : ¬funded h n := by
  unfold funded
  omega

-- No amount of waiting or alternating between two fronts changes this.
theorem blocked (h : History) (rs : List Request)
    (short : ∀ r ∈ rs, ¬funded h r.size) :
    rs.foldl step h = h ∧ ∀ r ∈ rs, sent h r = false := by
  induction rs with
  | nil => simp
  | cons r rs ih =>
    have no : sent h r = false := by simp [sent, short r (by simp)]
    have rest := ih (fun q hq => short q (by simp [hq]))
    simp [no_credit_for_denial h r no, no, rest.1]
    exact rest.2

theorem opening (h : History) (rs : List Request) (few : h.orders < 3) :
    rs.foldl step h = h ∧ ∀ r ∈ rs, sent h r = false :=
  blocked h rs (fun r _ => too_few h r.size few)

theorem service (h : History) (r : Request) (ok : r.available = true)
    (credit : funded h r.size) (elapsed : r.tick ≥ h.last + 48) :
    sent h r = true := by
  have enough : r.tick ≥ h.last + spacing h := by
    unfold spacing
    split
    · omega
    · split <;> omega
  simp [sent, ok, credit, enough]

-- At loop 92 in the replay even an expired gap cannot rescue the trio.
example : ¬funded ([5,4,5,5].foldl large fresh) 3 := by decide
example : funded ([5,4,5,5,6].foldl large fresh) 3 := by decide

-- The first five requests are from a recorded input with a candidate
-- retreat policy. The final six-unit order and retry test recovery.
def replay : List Bool := Id.run do
  let mut h := fresh
  let mut results := []
  for (tick, n) in [(32,2), (40,2), (48,2), (64,5), (64,2), (72,4),
                    (80,5), (88,5), (92,3), (96,6), (100,3)] do
    if n ≥ 4 then
      h := large h n
    else
      let r : Request := ⟨n, tick, true⟩
      results := sent h r :: results
      h := step h r
  return results.reverse

example : replay = [false, false, false, false, false, true] := by decide

def snapshot (h : History) (r : Request) : String :=
  let t := step h r
  s!"({(sent h r).toNat} {t.orders} {t.tags} {t.small} {t.last})"

def main : IO Unit := do
  let histories := [[], [5], [5,4], [5,4,5], [5,4,5,5], [5,4,5,5,6],
                    [8,8], [7,7,7], [8,8,8,8,8,8], [6,6,6,6,6,6],
                    [5,5,5,5,6,6], [5,5,5,5,5,5,5,5,5], List.replicate 12 5]
  for sizes in histories do
    let h := sizes.foldl large fresh
    for n in [2,3] do
      for gap in [8,12,20,24,44,48] do
        for available in [false,true] do
          let a : Request := ⟨n, 800, available⟩
          let b : Request := ⟨5 - n, 800 + gap, true⟩
          let after := step h a
          let before := String.intercalate " " (sizes.map toString)
          IO.println s!"(({before}) {n} {gap} {available.toNat} {snapshot h a} {snapshot after b})"
