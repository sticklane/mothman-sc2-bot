namespace Escrow

-- Commitments arrive in deadline order. Income is cumulative from now.
structure Commitment where
  cost : Nat
  incomeByDeadline : Nat

def holdFrom (committed : Nat) : List Commitment → Nat
  | [] => 0
  | next :: later =>
    let due := committed + next.cost
    max (due - next.incomeByDeadline) (holdFrom due later)

def floor (queue : List Commitment) : Nat := holdFrom 0 queue

def MeetsDeadlines (cash committed : Nat) : List Commitment → Prop
  | [] => True
  | next :: later =>
    let due := committed + next.cost
    due ≤ cash + next.incomeByDeadline ∧ MeetsDeadlines cash due later

-- This exposes both directions of minimality for any opening cash balance.
theorem hold_spec (cash committed : Nat) (queue : List Commitment) :
    holdFrom committed queue ≤ cash ↔ MeetsDeadlines cash committed queue := by
  induction queue generalizing committed with
  | nil => simp [holdFrom, MeetsDeadlines]
  | cons next later ih =>
    rw [holdFrom, MeetsDeadlines, Nat.max_le, Nat.sub_le_iff_le_add, ih]

theorem floor_spec (bank : Nat) (queue : List Commitment) :
    floor queue ≤ bank ↔ MeetsDeadlines bank 0 queue :=
  hold_spec bank 0 queue

-- The bill comes out of the current bank before projected income arrives.
theorem optional_purchase (bank cost : Nat) (queue : List Commitment) :
    cost + floor queue ≤ bank ↔ cost ≤ bank ∧ MeetsDeadlines (bank - cost) 0 queue := by
  rw [← floor_spec]
  omega

theorem optional_no_borrow (bank cost : Nat) (queue : List Commitment)
    (safe : cost + floor queue ≤ bank) : cost ≤ bank :=
  (optional_purchase bank cost queue).mp safe |>.1

-- A worker can start while a foundation finishes if it clears the hall
-- by the morph deadline and both jobs remain funded. Apply the cash
-- condition separately to minerals and gas, with a single income estimate.
theorem worker_before_unlock (bank worker train morph income cycle wait : Nat)
    (available : worker + floor [⟨train, income⟩, ⟨morph, income⟩] ≤ bank)
    (clears : cycle ≤ wait) :
    worker ≤ bank ∧ train + morph ≤ bank - worker + income ∧ cycle ≤ wait := by
  simp only [floor, holdFrom, Nat.zero_add, Nat.max_zero] at available
  omega

-- Switching to cheaper supply leaves every already funded deadline
-- covered. The deferred production site must qualify again when retried.
theorem replace_optional (bank site supply : Nat) (queue : List Commitment)
    (cheaper : supply ≤ site) (funded : site + floor queue ≤ bank) :
    supply ≤ bank ∧ MeetsDeadlines (bank - supply) 0 queue := by
  apply (optional_purchase bank supply queue).mp
  omega

-- An underfunded hold leaves zero available for optional spending.
theorem saturating_admission (bank cost : Nat) (queue : List Commitment) :
    cost ≤ bank - floor queue ↔ cost = 0 ∨ cost + floor queue ≤ bank := by
  omega

-- A retry after a supply order uses the new observed balance. Admission
-- for a positive site cost covers every commitment in the current plan.
theorem retry_after_supply (cash site : Nat) (queue : List Commitment)
    (positive : 0 < site) :
    site ≤ cash - floor queue ↔
      site ≤ cash ∧ MeetsDeadlines (cash - site) 0 queue := by
  rw [saturating_admission, ← optional_purchase]
  omega

theorem saturating_preserves_shortfall (bank cost : Nat) (queue : List Commitment)
    (admitted : cost ≤ bank - floor queue) :
    floor queue - (bank - cost) = floor queue - bank := by
  omega

def cumulativeCost (committed : Nat) (queue : List Commitment) : Nat :=
  queue.foldl (fun total next => total + next.cost) committed

theorem hold_append (committed : Nat) (earlier later : List Commitment) :
    holdFrom committed (earlier ++ later) =
      max (holdFrom committed earlier) (holdFrom (cumulativeCost committed earlier) later) := by
  induction earlier generalizing committed with
  | nil => simp [holdFrom, cumulativeCost]
  | cons next earlier ih =>
    simp [holdFrom, cumulativeCost, ih, Nat.max_assoc]

theorem earlier_hold_preserved (earlier later : List Commitment) :
    floor earlier ≤ floor (earlier ++ later) := by
  simp only [floor, hold_append]
  exact Nat.le_max_left _ _

-- A fully covered later deadline adds zero to the required hold.
theorem covered_deadline_preserves_hold (earlier : List Commitment) (next : Commitment)
    (covered : cumulativeCost 0 earlier + next.cost ≤ next.incomeByDeadline) :
    floor (earlier ++ [next]) = floor earlier := by
  simp [floor, hold_append, holdFrom, Nat.sub_eq_zero_of_le covered]

-- Bills with the same cumulative income can share one deadline entry.
theorem hold_merge_same_income (committed first second income : Nat)
    (earlier later : List Commitment) :
    holdFrom committed (earlier ++ [⟨first, income⟩, ⟨second, income⟩] ++ later) =
      holdFrom committed (earlier ++ [⟨first + second, income⟩] ++ later) := by
  simp only [List.append_assoc, List.cons_append, List.nil_append, hold_append, holdFrom]
  have first_le :
      cumulativeCost committed earlier + first - income ≤
        cumulativeCost committed earlier + first + second - income := by omega
  rw [← Nat.add_assoc, Nat.max_eq_right (Nat.le_trans first_le (Nat.le_max_left _ _))]

-- Align the same bills and bound the cumulative overestimate at each deadline.
def IncomeWithin (margin : Nat) : List Commitment → List Commitment → Prop
  | expected :: forecast, received :: actual =>
    expected.cost = received.cost ∧
      expected.incomeByDeadline ≤ received.incomeByDeadline + margin ∧
      IncomeWithin margin forecast actual
  | [], [] => True
  | _, _ => False

theorem hold_income_margin (committed margin : Nat) (forecast actual : List Commitment)
    (bounded : IncomeWithin margin forecast actual) :
    holdFrom committed actual ≤ holdFrom committed forecast + margin := by
  induction forecast generalizing committed actual with
  | nil =>
    cases actual <;> simp_all [IncomeWithin, holdFrom]
  | cons expected forecast ih =>
    cases actual with
    | nil => simp [IncomeWithin] at bounded
    | cons received actual =>
      rcases bounded with ⟨same_cost, income_bound, rest⟩
      simp only [holdFrom]
      rw [← same_cost]
      apply Nat.max_le.mpr
      have first_le := Nat.le_max_left
        (committed + expected.cost - expected.incomeByDeadline)
        (holdFrom (committed + expected.cost) forecast)
      have later_le := Nat.le_max_right
        (committed + expected.cost - expected.incomeByDeadline)
        (holdFrom (committed + expected.cost) forecast)
      have later_bound := ih (committed + expected.cost) actual rest
      constructor <;> omega

-- One margin covers the largest cumulative error across the whole schedule.
theorem optional_purchase_with_margin (bank cost margin : Nat) (forecast actual : List Commitment)
    (bounded : IncomeWithin margin forecast actual)
    (funded : cost + floor forecast + margin ≤ bank) :
    cost ≤ bank ∧ MeetsDeadlines (bank - cost) 0 actual := by
  apply (optional_purchase bank cost actual).mp
  have hold_bound : floor actual ≤ floor forecast + margin :=
    hold_income_margin 0 margin forecast actual bounded
  omega

-- The second release gets another 5 minerals. A cumulative shortfall of
-- 10 minerals at each release still leaves both starts funded after spending 25.
example : 25 ≤ 130 ∧
    MeetsDeadlines (130 - 25) 0 [⟨75, 20⟩, ⟨50, 25⟩] := by
  exact optional_purchase_with_margin 130 25 10
    [⟨75, 30⟩, ⟨50, 35⟩] [⟨75, 20⟩, ⟨50, 25⟩]
    (by simp [IncomeWithin]) (by decide)

-- The provider, worker starts and defender are paid from current cash.
-- Only the unpaid portion of the later expansion requires a hold.
-- This assumes the forecast income arrives before that deadline.
theorem fund_round (cash supply workers defender base income : Nat) :
    supply + floor [⟨workers, 0⟩, ⟨defender, 0⟩, ⟨base, income⟩] ≤ cash ↔
      supply + workers + defender + (base - income) ≤ cash := by
  simp [floor, holdFrom]
  omega

-- A busy hall gives the worker a later deadline. Only receipts through
-- that deadline can reduce the cash hold. Supply still needs cash now.
theorem supply_before_worker (bank supply worker forecast actual : Nat)
    (paid : supply + floor [⟨worker, forecast⟩] ≤ bank)
    (received : forecast ≤ actual) :
    supply ≤ bank ∧ worker ≤ bank - supply + actual := by
  simp [floor, holdFrom] at paid
  omega

-- Each prefix step observes a new receipt before accepting a discretionary
-- spend. Unspent cash carries forward and the same hold applies at each step.
inductive DiscretionaryPrefix (hold : Nat) : Nat → List (Nat × Nat) → Nat → Prop where
  | done (bank : Nat) : DiscretionaryPrefix hold bank [] bank
  | spend {bank receipt cost closing : Nat} {later : List (Nat × Nat)}
      (admitted : cost ≤ bank + receipt - hold)
      (rest : DiscretionaryPrefix hold (bank + receipt - cost) later closing) :
      DiscretionaryPrefix hold bank ((receipt, cost) :: later) closing

theorem DiscretionaryPrefix.preserves_hold {hold opening closing : Nat}
    {steps : List (Nat × Nat)} (history : DiscretionaryPrefix hold opening steps closing)
    (funded : hold ≤ opening) : hold ≤ closing := by
  induction history with
  | done => exact funded
  | spend admitted _ ih => exact ih (by omega)

-- Reserve one designated urgent bill in cash alongside the target schedule.
-- Forecast and actual income are cumulative from after the prefix, so neither
-- can include a receipt already credited by a prefix step.
theorem urgent_after_discretionary_prefix (urgent margin opening closing : Nat)
    (forecast actual : List Commitment) (steps : List (Nat × Nat))
    (history : DiscretionaryPrefix (urgent + floor forecast + margin) opening steps closing)
    (funded : urgent + floor forecast + margin ≤ opening)
    (bounded : IncomeWithin margin forecast actual) :
    urgent ≤ closing ∧ MeetsDeadlines (closing - urgent) 0 actual := by
  exact optional_purchase_with_margin closing urgent margin forecast actual bounded
    (history.preserves_hold funded)

-- A supply purchase spends the opening surplus. An observed receipt then
-- pays for a newly enabled train without using cash held for either bill.
example : 150 ≤ 450 ∧ MeetsDeadlines (450 - 150) 0 [⟨400, 100⟩] := by
  apply urgent_after_discretionary_prefix 150 10 550 450 [⟨400, 110⟩]
    [⟨400, 100⟩] [(0, 100), (50, 50)]
  · exact .spend (by decide) (.spend (by decide) (.done 450))
  · decide
  · simp [IncomeWithin]

end Escrow
