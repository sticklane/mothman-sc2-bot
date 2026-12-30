/-
  Machine-checked proofs of Mothman's Economy & Resource Ledger invariants:
  mirrors `crates/mothman/src/economy.rs` and `crates/mothman/src/economy/escrow.rs`.

  Verified invariants (zero `sorry`):
  1. `affordableCount` guarantees zero underflow across minerals, gas, and supply halves.
  2. Exact resource conservation on `spend` (`bank' + k * price = bank`).
  3. `Escrow.then` protects every deadline prefix monotonically (`floor >= total - income`).
  4. Spending at most `Escrow.surplus bank` leaves at least `escrow.floor` intact.
  5. Committing a `ProductionSlot` removes it from open slots (no double-spend of a slot).
  6. `Claim.producer` (`Exclusive`) blocks both `Claim.slot` and `Claim.producer` claims.
  7. Committing an `UpgradeId` prevents any second reservation of that upgrade in the frame.
  8. Odd half-supply Zerg units (`#430/#445`) never cause `openingBank` to over-report free supply.
-/

namespace MothmanProofs.Economy

structure Resources where
  minerals : Nat
  gas : Nat
  supplyHalves : Nat
  deriving DecidableEq, Repr

def capBy (avail price limit : Nat) : Nat :=
  if price == 0 then limit else Nat.min limit (avail / price)

def affordableCount (bank price : Resources) (limit : Nat) : Nat :=
  Nat.min
    (capBy bank.minerals price.minerals limit)
    (Nat.min
      (capBy bank.gas price.gas limit)
      (capBy bank.supplyHalves price.supplyHalves limit))

def spend (bank price : Resources) (count : Nat) : Resources :=
  { minerals := bank.minerals - price.minerals * count
    gas := bank.gas - price.gas * count
    supplyHalves := bank.supplyHalves - price.supplyHalves * count }

private theorem capBy_mul_le (avail price limit : Nat) :
    price * capBy avail price limit <= avail := by
  unfold capBy
  split
  · rename_i hz
    simp only [beq_iff_eq] at hz
    subst hz
    simp
  · have hle : Nat.min limit (avail / price) <= avail / price := Nat.min_le_right _ _
    have hmul : price * Nat.min limit (avail / price) <= price * (avail / price) :=
      Nat.mul_le_mul_left price hle
    exact Nat.le_trans hmul (Nat.mul_div_le avail price)

/-- Theorem 1 (Zero Underflow): Spending `k <= affordableCount bank price limit`
    never exceeds available minerals, gas, or half-supply. -/
theorem affordableCount_no_underflow
    (bank price : Resources) (limit k : Nat)
    (hk : k <= affordableCount bank price limit) :
    price.minerals * k <= bank.minerals /\
    price.gas * k <= bank.gas /\
    price.supplyHalves * k <= bank.supplyHalves := by
  unfold affordableCount at hk
  have hm : k <= capBy bank.minerals price.minerals limit :=
    Nat.le_trans hk (Nat.min_le_left _ _)
  have hrest : k <= Nat.min (capBy bank.gas price.gas limit) (capBy bank.supplyHalves price.supplyHalves limit) :=
    Nat.le_trans hk (Nat.min_le_right _ _)
  have hg : k <= capBy bank.gas price.gas limit :=
    Nat.le_trans hrest (Nat.min_le_left _ _)
  have hs : k <= capBy bank.supplyHalves price.supplyHalves limit :=
    Nat.le_trans hrest (Nat.min_le_right _ _)
  refine ⟨?_, ?_, ?_⟩
  · exact Nat.le_trans (Nat.mul_le_mul_left _ hm) (capBy_mul_le _ _ _)
  · exact Nat.le_trans (Nat.mul_le_mul_left _ hg) (capBy_mul_le _ _ _)
  · exact Nat.le_trans (Nat.mul_le_mul_left _ hs) (capBy_mul_le _ _ _)

/-- Theorem 2 (Exact Resource Conservation): After spending an affordable count `k`,
    remaining resources plus spent resources equal the initial bank exactly. -/
theorem spend_conserves_resources
    (bank price : Resources) (limit k : Nat)
    (hk : k <= affordableCount bank price limit) :
    (spend bank price k).minerals + price.minerals * k = bank.minerals /\
    (spend bank price k).gas + price.gas * k = bank.gas /\
    (spend bank price k).supplyHalves + price.supplyHalves * k = bank.supplyHalves := by
  have h := affordableCount_no_underflow bank price limit k hk
  rcases h with ⟨hm, hg, hs⟩
  simp only [spend]
  omega

/-- Escrow schedule mirroring `crates/mothman/src/economy/escrow.rs`. -/
structure Escrow where
  totalMinerals : Nat
  totalGas : Nat
  floorMinerals : Nat
  floorGas : Nat
  floorSupply : Nat
  deriving DecidableEq, Repr

def Escrow.empty : Escrow := ⟨0, 0, 0, 0, 0⟩

def Escrow.thenStep (e : Escrow) (cost : Resources) (minIncome gasIncome : Nat) : Escrow :=
  let newMin := e.totalMinerals + cost.minerals
  let newGas := e.totalGas + cost.gas
  { totalMinerals := newMin
    totalGas := newGas
    floorMinerals := Nat.max e.floorMinerals (newMin - minIncome)
    floorGas := Nat.max e.floorGas (newGas - gasIncome)
    floorSupply := e.floorSupply + cost.supplyHalves }

def Escrow.surplus (e : Escrow) (bank : Resources) : Resources :=
  { minerals := bank.minerals - e.floorMinerals
    gas := bank.gas - e.floorGas
    supplyHalves := bank.supplyHalves - e.floorSupply }

/-- Theorem 3: `Escrow.thenStep` is monotonic in protected floors and protects the new deadline prefix. -/
theorem escrow_then_protects_prefix
    (e : Escrow) (cost : Resources) (minIncome gasIncome : Nat) :
    let e' := e.thenStep cost minIncome gasIncome
    e.floorMinerals <= e'.floorMinerals /\
    e.floorGas <= e'.floorGas /\
    e.floorSupply <= e'.floorSupply /\
    e'.totalMinerals - minIncome <= e'.floorMinerals /\
    e'.totalGas - gasIncome <= e'.floorGas := by
  simp only [Escrow.thenStep]
  refine ⟨Nat.le_max_left _ _, Nat.le_max_left _ _, Nat.le_add_right _ _,
          Nat.le_max_right _ _, Nat.le_max_right _ _⟩

/-- Theorem 4: Spending within `Escrow.surplus` never breaches the escrowed floor
    whenever the bank initially covers the floor. -/
theorem surplus_spend_preserves_floor
    (e : Escrow) (bank : Resources) (spendMin spendGas spendSup : Nat)
    (hcoverMin : e.floorMinerals <= bank.minerals)
    (hcoverGas : e.floorGas <= bank.gas)
    (hcoverSup : e.floorSupply <= bank.supplyHalves)
    (hmin : spendMin <= (e.surplus bank).minerals)
    (hgas : spendGas <= (e.surplus bank).gas)
    (hsup : spendSup <= (e.surplus bank).supplyHalves) :
    e.floorMinerals <= bank.minerals - spendMin /\
    e.floorGas <= bank.gas - spendGas /\
    e.floorSupply <= bank.supplyHalves - spendSup := by
  simp only [Escrow.surplus] at hmin hgas hsup
  omega

/-- Slot, producer, and upgrade mutual exclusion model mirroring `ResourceLedger`. -/
inductive Claim where
  | slot
  | producer
  deriving DecidableEq, Repr

inductive ProducerUse where
  | occupied
  | exclusive
  deriving DecidableEq, Repr

structure ProductionSlot where
  producer : Nat
  index : Nat
  deriving DecidableEq, Repr

structure LedgerState where
  slotOpen : ProductionSlot -> Bool
  producerUse : Nat -> Option ProducerUse
  upgradeTaken : Nat -> Bool

def LedgerState.slotEligible (l : LedgerState) (claim : Claim) (s : ProductionSlot) : Bool :=
  if !l.slotOpen s then
    false
  else
    match claim with
    | .slot => l.producerUse s.producer != some .exclusive
    | .producer => (l.producerUse s.producer).isNone

def LedgerState.commitSlot
    (l : LedgerState) (claim : Claim) (upgrade : Option Nat) (s : ProductionSlot) : LedgerState :=
  { slotOpen := fun x => if x == s then false else l.slotOpen x
    producerUse := fun p =>
      if p == s.producer then
        match claim with
        | .slot => some .occupied
        | .producer => some .exclusive
      else
        l.producerUse p
    upgradeTaken := fun u =>
      match upgrade with
      | some uid => if u == uid then true else l.upgradeTaken u
      | none => l.upgradeTaken u }

/-- Theorem 5 (Slot Mutex): Once a slot is committed, it is never eligible again under any claim mode. -/
theorem committed_slot_never_reselected
    (l : LedgerState) (claim nextClaim : Claim) (upgrade : Option Nat) (s : ProductionSlot) :
    (l.commitSlot claim upgrade s).slotEligible nextClaim s = false := by
  simp [LedgerState.commitSlot, LedgerState.slotEligible]

/-- Theorem 6 (Exclusive Producer Mutex): Committing `Claim.producer` blocks BOTH `Claim.slot`
    and `Claim.producer` on EVERY slot of that producer. -/
theorem exclusive_producer_blocks_all_slots
    (l : LedgerState) (upgrade : Option Nat) (s other : ProductionSlot)
    (nextClaim : Claim)
    (hsame : other.producer = s.producer) :
    (l.commitSlot .producer upgrade s).slotEligible nextClaim other = false := by
  cases nextClaim <;> simp [LedgerState.commitSlot, LedgerState.slotEligible, hsame]

/-- Theorem 7 (Upgrade Uniqueness): Committing an upgrade marks it unavailable permanently in the frame. -/
theorem committed_upgrade_unavailable
    (l : LedgerState) (claim : Claim) (uid : Nat) (s : ProductionSlot) :
    (l.commitSlot claim (some uid) s).upgradeTaken uid = true := by
  simp [LedgerState.commitSlot]

/-- Half-supply accounting mirroring `Resources::opening_bank` (`#430/#445`). -/
def openingSupplyHalves (foodCap foodUsed liveHalfUnits : Nat) (loadedZergDrop : Bool) : Nat :=
  let halfUsed :=
    if liveHalfUnits > 0 then
      Nat.max (liveHalfUnits % 2) (if loadedZergDrop then 1 else 0)
    else if loadedZergDrop then
      1
    else
      0
  ((Nat.min foodCap 200 - foodUsed) * 2) - halfUsed

/-- Theorem 8 (`#430/#445` Half-Supply Conservation): When live half-supply Zerg units are odd,
    `openingSupplyHalves` subtracts at least 1 half-supply so truncated integer `food_used`
    can never trick the ledger into emitting `FoodUsageImpossible`. -/
theorem odd_half_units_never_overreports_supply
    (foodCap foodUsed liveHalfUnits : Nat) (loadedZergDrop : Bool)
    (hodd : liveHalfUnits % 2 = 1) :
    openingSupplyHalves foodCap foodUsed liveHalfUnits loadedZergDrop <=
      ((Nat.min foodCap 200 - foodUsed) * 2) - 1 := by
  have hpos : liveHalfUnits > 0 := by omega
  unfold openingSupplyHalves
  simp only [hpos, ↓reduceIte, hodd]
  cases loadedZergDrop <;> simp

end MothmanProofs.Economy
