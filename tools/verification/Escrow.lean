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

-- The provider, worker starts and defender are paid from current cash.
-- Only the unpaid portion of the later expansion requires a hold.
-- This assumes the forecast income arrives before that deadline.
theorem fund_round (cash supply workers defender base income : Nat) :
    supply + floor [⟨workers, 0⟩, ⟨defender, 0⟩, ⟨base, income⟩] ≤ cash ↔
      supply + workers + defender + (base - income) ≤ cash := by
  simp [floor, holdFrom]
  omega

end Escrow
