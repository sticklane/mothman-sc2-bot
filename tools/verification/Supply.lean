namespace Supply

-- A provider delivery can unlock additional supply purchases while
-- the matchup book still owns production. Only the latter is modeled here.
structure BookSample where
  used : Nat
  lastTrigger : Nat
  pressure : Bool
  pending : Bool

def keepBook (active : Bool) (sample : BookSample) : Bool :=
  active && !sample.pressure && sample.pending && decide (sample.used ≤ max 50 sample.lastTrigger)

theorem through_fifty (used lastTrigger : Nat) (within : used ≤ 50 ∨ used ≤ lastTrigger) :
    keepBook true ⟨used, lastTrigger, false, true⟩ = true := by
  simp only [keepBook, Bool.true_and, Bool.not_false, decide_eq_true_eq]
  omega

theorem release_is_final (sample : BookSample) (later : List BookSample)
    (released : sample.pressure = true ∨ sample.pending = false ∨ max 50 sample.lastTrigger < sample.used) :
    (sample :: later).foldl keepBook true = false := by
  have stop : keepBook true sample = false := by
    rcases released with pressure | done | past
    · simp [keepBook, pressure]
    · simp [keepBook, done]
    · simp [keepBook, Nat.not_le_of_gt past]
  rw [List.foldl_cons, stop]
  induction later with
  | nil => rfl
  | cons next rest ih =>
    rw [List.foldl_cons]
    exact ih

-- SupplyOpening::observe records the first rise over the initial cap.
-- Later observations include lost providers as well as new deliveries.
def observeCap (start : Nat) (first : Option Nat) (sample : Nat × Nat) : Option Nat :=
  if sample.2 > start then first.or (some sample.1) else first

theorem opening_waits (start tick cap : Nat) (pending : cap ≤ start) :
    observeCap start none (tick, cap) = none := by
  simp [observeCap, Nat.not_lt_of_ge pending]

theorem forecast_keeps_first_rise (start tick cap : Nat) (later : List (Nat × Nat))
    (delivered : start < cap) :
    ((tick, cap) :: later).foldl (observeCap start) none = some tick := by
  have keep (xs : List (Nat × Nat)) :
      xs.foldl (observeCap start) (some tick) = some tick := by
    induction xs with
    | nil => rfl
    | cons p xs ih =>
      rw [List.foldl_cons]
      have same : observeCap start (some tick) p = some tick := by
        unfold observeCap
        split <;> rfl
      rwa [same]
  rw [List.foldl_cons]
  have first : observeCap start none (tick, cap) = some tick := by
    simp [observeCap, delivered]
  rw [first, keep]

-- Natural numbers model the Rust arithmetic when the products and sum fit in u32.
def funded (slots gas cost : Nat) : Nat :=
  if cost = 0 then slots else min slots (gas / cost)

def sharedDemand (slots basic advanced gas cost : Nat) : Nat :=
  slots * basic + funded slots gas cost * (advanced - basic)

-- The chosen count is the greatest count that fits both budgets.
theorem funded_spec (slots gas cost count : Nat) :
    count ≤ funded slots gas cost ↔ count ≤ slots ∧ count * cost ≤ gas := by
  by_cases free : cost = 0
  · simp [funded, free]
  · rw [funded, ite_eq_right free, Nat.le_min, Nat.le_div_iff_mul_le (Nat.pos_of_ne_zero free)]

theorem funded_fits (slots gas cost : Nat) :
    funded slots gas cost ≤ slots ∧ funded slots gas cost * cost ≤ gas :=
  (funded_spec slots gas cost _).mp (Nat.le_refl _)

theorem slot_partition (slots gas cost : Nat) :
    slots - funded slots gas cost + funded slots gas cost = slots :=
  Nat.sub_add_cancel (funded_fits slots gas cost).1

-- Each funded slot replaces one basic slot. Saturation keeps the basic
-- requirement when the advanced requirement is smaller.
theorem demand_mixture (slots basic advanced gas cost : Nat) :
    sharedDemand slots basic advanced gas cost =
      (slots - funded slots gas cost) * basic + funded slots gas cost * max basic advanced := by
  have effective : basic + (advanced - basic) = max basic advanced := by
    by_cases upgrade : basic ≤ advanced
    · rw [Nat.add_sub_of_le upgrade, Nat.max_eq_right upgrade]
    · have lower := Nat.le_of_lt (Nat.lt_of_not_ge upgrade)
      simp [Nat.sub_eq_zero_of_le lower, Nat.max_eq_left lower]
  let paid := funded slots gas cost
  have basicSplit : (slots - paid) * basic + paid * basic = slots * basic := by
    rw [← Nat.add_mul, slot_partition]
  change slots * basic + paid * (advanced - basic) =
    (slots - paid) * basic + paid * max basic advanced
  rw [← basicSplit, ← effective, Nat.mul_add, Nat.add_assoc]

theorem demand_bounds (slots basic advanced gas cost : Nat) :
    slots * basic ≤ sharedDemand slots basic advanced gas cost ∧
      sharedDemand slots basic advanced gas cost ≤ slots * max basic advanced := by
  constructor
  · exact Nat.le_add_right _ _
  · rw [demand_mixture]
    calc
      _ ≤ (slots - funded slots gas cost) * max basic advanced +
          funded slots gas cost * max basic advanced :=
        Nat.add_le_add (Nat.mul_le_mul_left _ (Nat.le_max_left _ _)) (Nat.le_refl _)
      _ = slots * max basic advanced := by rw [← Nat.add_mul, slot_partition]

-- A provider occupies one open Larva. Even if every projected arrival
-- is spent, no Larva can also count toward another production goal.
theorem larva_partition (available arrivals missing gas cost : Nat)
    (canStart : 0 < available) :
    let slots := available - 1 + arrivals
    let drones := min missing slots
    let fighters := slots - drones
    let advanced := funded fighters gas cost
    1 + drones + (fighters - advanced) + advanced = available + arrivals ∧
      advanced * cost ≤ gas := by
  intro slots drones fighters advanced
  have enough : drones ≤ slots := Nat.min_le_right _ _
  have paid : advanced ≤ fighters ∧ advanced * cost ≤ gas :=
    funded_fits fighters gas cost
  constructor
  · dsimp [fighters, slots] at *
    omega
  · exact paid.2

-- The independent buffer compares visible workers including orders
-- against a demand that already accounts for workers inside gas sites.
-- Adding the hidden workers back to both sides preserves the gate.
theorem staffing_gate (visible queued hidden demand headroom : Nat) :
    visible + queued < demand - headroom ↔
      visible + queued + hidden < demand + hidden - headroom := by
  omega

-- For a safe later foundation, count only the additional orders allowed
-- beyond staffing the existing bases. Committed includes queued workers.
def postWaveJobs (jobs halls workerSupply armySupply : Nat) : Nat :=
  if workerSupply < armySupply then min jobs halls else 0

theorem post_wave_orders (demand committed jobs halls workerSupply armySupply : Nat) :
    let extra := postWaveJobs jobs halls workerSupply armySupply
    let additional := (demand + extra - committed) - (demand - committed)
    additional = extra - (committed - demand) ∧
    additional ≤ jobs ∧ additional ≤ halls ∧
    (armySupply ≤ workerSupply → additional = 0) := by
  unfold postWaveJobs
  split <;> omega

-- For a positive provider price, passing the immediate escrow leaves
-- enough minerals for every hall and one basic defender. Estimated
-- income is only a gate. No mineral return is needed to pay this round.
theorem provider_keeps_round (bank provider halls worker defender : Nat)
    (costs : 0 < provider)
    (allowed : provider ≤ bank - (halls * worker + defender)) :
    halls * worker + defender ≤ bank - provider := by
  omega

-- During a hold the bank can rise from its initial balance to the price
-- of the provider. One upper bound covers every intermediate balance.
-- The projection here stays fixed. Rust recomputes it each observation.
theorem base_out_of_reach (bank provider receipts base : Nat) :
    max bank provider + receipts < base ↔
      ∀ cash, bank ≤ cash → cash ≤ max bank provider → cash + receipts < base := by
  constructor
  · intro h cash _ upper
    exact Nat.lt_of_le_of_lt (Nat.add_le_add_right upper receipts) h
  · intro h
    exact h _ (Nat.le_max_left bank provider) (Nat.le_refl _)

-- A saturating Rust addition cannot turn a reachable base into an
-- unreachable one when the base price fits the resource counter.
theorem saturated_forecast (bank provider receipts base limit : Nat)
    (fits : base ≤ limit) :
    min (max bank provider + receipts) limit < base ↔
      max bank provider + receipts < base := by
  omega

-- For a hall with one paid worker, release is the remaining train time.
-- Model exact whole loops. Rust reads fractional progress from the game.
def busyStarts (release cycle horizon : Nat) (allowRepeat : Bool) : Nat :=
  if allowRepeat && decide (cycle ≤ horizon) && decide (release ≤ horizon - cycle) then 2
  else if release ≤ horizon then 1 else 0

-- Only the starts due within the forecast count. The order already
-- in the queue consumes no extra supply when its worker finishes.
theorem busy_starts_spec (release cycle horizon n : Nat) (allowRepeat : Bool) :
    n ≤ busyStarts release cycle horizon allowRepeat ↔
      n ≤ 2 ∧ (1 ≤ n → release ≤ horizon) ∧
      (2 ≤ n → allowRepeat = true ∧ release + cycle ≤ horizon) := by
  cases allowRepeat <;> simp [busyStarts] <;> (repeat' split) <;> omega

-- Extra starts cannot push the worker forecast beyond the remaining
-- staffing goal or reduce the existing one-worker-per-hall reserve.
theorem worker_burst_bounds (halls missing starts extra : Nat) (gap : halls < missing) :
    let before := max halls (min missing starts)
    let after := max halls (min missing (starts + extra))
    before ≤ after ∧ after ≤ missing ∧ after ≤ before + extra := by
  dsimp
  omega

-- With more than a round of jobs outstanding, the worker bill is
-- still needed even after one start per hall. Buying the second
-- provider through the one-worker escrow preserves that payment.
theorem overlap_keeps_worker (wanted committed halls bank provider worker : Nat)
    (jobs : halls < wanted - committed) (costs : 0 < provider)
    (allowed : provider ≤ bank - worker) :
    committed + halls < wanted ∧ worker ≤ bank - provider := by
  omega

-- Rust measures lead in half units. If a provider is still required
-- below the limit and the forecast reaches the limit, even counting
-- every incoming provider leaves strictly less room than the forecast.
theorem final_provider_shortfall (used cap incoming limit lead : Nat)
    (within : used ≤ cap) (need : cap + incoming < limit)
    (forecast : 2 * (limit - used) ≤ lead) :
    2 * (cap - used) + 2 * incoming < lead := by
  omega

-- Emit tab-separated inputs and demand for a Rust parity check.
def printCases : IO Unit := do
  for slots in [:5] do
    for basic in [:5] do
      for advanced in [:5] do
        for gas in [:5] do
          for cost in [:5] do
            IO.println s!"{slots}\t{basic}\t{advanced}\t{gas}\t{cost}\t{sharedDemand slots basic advanced gas cost}"

end Supply

def main : IO Unit := Supply.printCases
