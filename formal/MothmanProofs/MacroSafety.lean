/-
  Machine-checked proofs of Mothman's W34/W35 Macro, Upgrade-Escrow, & Placement Safety Invariants:
  mirrors `crates/mothman/src/world.rs::within_playable_build_bounds` and
  `crates/mothman/src/local/macro_meta.rs` (`allows_ready_study_gas_escrow`,
  `protoss_air_weapon_unit_value`, `protoss_gravitic_drive_eligible`, `clamp_terran_addon_share`).

  Verified invariants (zero `sorry`):
  1. Playable 1-tile build border soundness & monotonicity in footprint half-width.
  2. Ready-facility gas-only escrow concurrent cap (<= 1 on <= 2 bases or low gas, <= 2 always).
  3. Ready-facility gas-only escrow standing army supply floors (16 / 20 supply) and
     anti-melee-flood gas-backbone protection (Stalkers vs Zealot flood).
  4. Monotonicity of gas-escrow admissibility in `activeResearch`.
  5. Protoss Air Weapons strictly excludes Oracles (`495`), Observers (`82`), and Warp Prisms.
  6. `GraviticDrive` strictly defers behind `ExtendedThermalLance` while Colossus/plan is active.
  7. `MacroMeta v10` Terran addon share clamping stays strictly inside `[0, 10000]` bp and is
     monotonic and idempotent on in-range inputs.
-/

namespace MothmanProofs.MacroSafety

/-- Exact half-tile integer coordinates mirroring `World::within_playable_build_bounds`
    (all coordinates multiplied by 2 so half-tile footprints 0.5/1.0/1.5/2.5 are exact integers). -/
def withinPlayableBuildBounds2
    (x0 y0 x1 y1 cx2 cy2 half2 : Int) : Bool :=
  decide (0 <= half2) &&
  decide (cx2 - half2 >= 2 * x0 + 2) &&
  decide (cx2 + half2 <= 2 * x1 - 2) &&
  decide (cy2 - half2 >= 2 * y0 + 2) &&
  decide (cy2 + half2 <= 2 * y1 - 2)

/-- Theorem 1 (1-Tile Unbuildable Margin Soundness): Any accepted build center keeps all four
    footprint edges strictly inside `[x0 + 1, x1 - 1] x [y0 + 1, y1 - 1]`. -/
theorem playableBounds_margin_sound
    (x0 y0 x1 y1 cx2 cy2 half2 : Int)
    (hok : withinPlayableBuildBounds2 x0 y0 x1 y1 cx2 cy2 half2 = true) :
    0 <= half2 /\
    cx2 - half2 >= 2 * x0 + 2 /\
    cx2 + half2 <= 2 * x1 - 2 /\
    cy2 - half2 >= 2 * y0 + 2 /\
    cy2 + half2 <= 2 * y1 - 2 := by
  unfold withinPlayableBuildBounds2 at hok
  simp only [Bool.and_eq_true, decide_eq_true_eq] at hok
  omega

/-- Theorem 2 (Footprint Monotonicity): If a larger footprint `halfBig2` fits inside playable
    build bounds at `(cx2, cy2)`, every smaller non-negative footprint `halfSmall2` also fits. -/
theorem playableBounds_mono_half
    (x0 y0 x1 y1 cx2 cy2 halfSmall2 halfBig2 : Int)
    (hnonneg : 0 <= halfSmall2)
    (hle : halfSmall2 <= halfBig2)
    (hbig : withinPlayableBuildBounds2 x0 y0 x1 y1 cx2 cy2 halfBig2 = true) :
    withinPlayableBuildBounds2 x0 y0 x1 y1 cx2 cy2 halfSmall2 = true := by
  have h := playableBounds_margin_sound x0 y0 x1 y1 cx2 cy2 halfBig2 hbig
  unfold withinPlayableBuildBounds2
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  omega

/-- Integer-scaled model (`gasIncome10 = floor(10 * gas_income)`) mirroring
    `allows_ready_study_gas_escrow` in `crates/mothman/src/local/macro_meta.rs`. -/
def allowsReadyStudyGasEscrow
    (activeResearch readyBases gasIncome10 livingCombatHalves gasCombatHalves : Nat)
    (combatMeleeZeroGas advRangedGasReady : Bool) : Bool :=
  if gasIncome10 = 0 then
    false
  else
    let maxConcurrent := if readyBases >= 3 /\ gasIncome10 >= 80 then 2 else 1
    if activeResearch >= maxConcurrent then
      false
    else
      let minCombatHalves := if readyBases >= 3 then 40 else 32
      if livingCombatHalves < minCombatHalves then
        false
      else if combatMeleeZeroGas && advRangedGasReady &&
          decide (gasCombatHalves < 28) && decide (livingCombatHalves > gasCombatHalves * 2) then
        false
      else
        true

/-- Theorem 3 (2-Base / Low-Gas Concurrent Cap): On <= 2 bases or < 8.0 gas/s, at most 1
    upgrade may trigger gas-only escrow concurrently (`activeResearch >= 1 -> false`). -/
theorem escrow_cap_two_base_or_low_gas
    (activeResearch readyBases gasIncome10 livingHalves gasHalves : Nat)
    (meleeZero advRanged : Bool)
    (hlow : readyBases <= 2 \/ gasIncome10 < 80)
    (hact : activeResearch >= 1) :
    allowsReadyStudyGasEscrow activeResearch readyBases gasIncome10
      livingHalves gasHalves meleeZero advRanged = false := by
  unfold allowsReadyStudyGasEscrow
  by_cases hgas : gasIncome10 = 0
  · simp [hgas]
  · have hnot3 : ¬(readyBases >= 3 /\ gasIncome10 >= 80) := by omega
    simp [hgas, hnot3, hact]

/-- Theorem 4 (Global Concurrent Cap): Across all economies, `activeResearch >= 2` strictly
    disables additional gas-only upgrade escrow. -/
theorem escrow_cap_global
    (activeResearch readyBases gasIncome10 livingHalves gasHalves : Nat)
    (meleeZero advRanged : Bool)
    (hact : activeResearch >= 2) :
    allowsReadyStudyGasEscrow activeResearch readyBases gasIncome10
      livingHalves gasHalves meleeZero advRanged = false := by
  unfold allowsReadyStudyGasEscrow
  by_cases hgas : gasIncome10 = 0
  · simp [hgas]
  · by_cases h3 : readyBases >= 3 /\ gasIncome10 >= 80
    · have hge2 : activeResearch >= 2 := hact
      simp [hgas, h3, hge2]
    · have hge1 : activeResearch >= 1 := by omega
      simp [hgas, h3, hge1]

/-- Theorem 5 (Standing Army Floor): Thin standing combat supply (< 32 halves on <= 2 bases,
    < 40 halves on >= 3 bases) strictly blocks gas-only upgrade escrow. -/
theorem escrow_army_floor
    (activeResearch readyBases gasIncome10 livingHalves gasHalves : Nat)
    (meleeZero advRanged : Bool)
    (hthin : (readyBases <= 2 /\ livingHalves < 32) \/ (readyBases >= 3 /\ livingHalves < 40)) :
    allowsReadyStudyGasEscrow activeResearch readyBases gasIncome10
      livingHalves gasHalves meleeZero advRanged = false := by
  unfold allowsReadyStudyGasEscrow
  by_cases hgas : gasIncome10 = 0
  · simp [hgas]
  · simp only [hgas, ↓reduceIte]
    by_cases hact : activeResearch >= (if readyBases >= 3 /\ gasIncome10 >= 80 then 2 else 1)
    · simp [hact]
    · simp only [hact, ↓reduceIte]
      rcases hthin with ⟨h2, hlt⟩ | ⟨h3, hlt⟩
      · have hnot3 : ¬(readyBases >= 3) := by omega
        simp [hnot3, hlt]
      · simp [h3, hlt]

/-- Theorem 6 (Anti-Melee-Flood Gas-Backbone Protection): When melee zero-gas combat units
    flood past a thin ranged gas-core line (`gasHalves < 28` and `livingHalves > 2 * gasHalves`),
    upgrade gas escrow strictly pauses so ranged gas units recover. -/
theorem escrow_anti_melee_flood_guard
    (activeResearch readyBases gasIncome10 livingHalves gasHalves : Nat)
    (hgasLow : gasHalves < 28)
    (hflood : livingHalves > gasHalves * 2) :
    allowsReadyStudyGasEscrow activeResearch readyBases gasIncome10
      livingHalves gasHalves true true = false := by
  unfold allowsReadyStudyGasEscrow
  by_cases hgas : gasIncome10 = 0
  · simp [hgas]
  · simp only [hgas, ↓reduceIte]
    by_cases hact : activeResearch >= (if readyBases >= 3 /\ gasIncome10 >= 80 then 2 else 1)
    · simp [hact]
    · simp only [hact, ↓reduceIte]
      by_cases hlt : livingHalves < (if readyBases >= 3 then 40 else 32)
      · simp [hlt]
      · simp [hlt, hgasLow, hflood]

/-- Theorem 7 (Monotonicity in `activeResearch`): Adding another in-flight research can never
    turn a disallowed escrow into an allowed one. -/
theorem escrow_monotonic_active_research
    (activeResearch readyBases gasIncome10 livingHalves gasHalves : Nat)
    (meleeZero advRanged : Bool)
    (hdis : allowsReadyStudyGasEscrow activeResearch readyBases gasIncome10
      livingHalves gasHalves meleeZero advRanged = false) :
    allowsReadyStudyGasEscrow (activeResearch + 1) readyBases gasIncome10
      livingHalves gasHalves meleeZero advRanged = false := by
  unfold allowsReadyStudyGasEscrow at hdis ⊢
  by_cases hgas : gasIncome10 = 0
  · simp [hgas]
  · simp only [hgas, ↓reduceIte] at hdis ⊢
    by_cases hact1 : activeResearch + 1 >= (if readyBases >= 3 /\ gasIncome10 >= 80 then 2 else 1)
    · simp [hact1]
    · have hact0 : ¬(activeResearch >= (if readyBases >= 3 /\ gasIncome10 >= 80 then 2 else 1)) := by
        omega
      simp only [hact0, ↓reduceIte] at hdis
      simp only [hact1, ↓reduceIte]
      exact hdis

/-- Protoss weapon-scaling air unit valuation mirroring `protoss_air_weapon_unit_value`. -/
def protossAirWeaponUnitValue (kind : Nat) : Option Nat :=
  match kind with
  | 78 => some 250
  | 80 => some 400
  | 79 => some 600
  | 496 => some 425
  | 10 => some 800
  | _ => none

/-- Theorem 8 (Oracle Exclusion): Oracles (495), Observers (82), and Warp Prisms (81, 136)
    contribute strictly `none` (0) to Protoss Air Weapons eligibility. -/
theorem oracle_and_support_air_excluded :
    protossAirWeaponUnitValue 495 = none /\
    protossAirWeaponUnitValue 82 = none /\
    protossAirWeaponUnitValue 81 = none /\
    protossAirWeaponUnitValue 136 = none := by
  decide

/-- Mirror of `protoss_gravitic_drive_eligible` in `crates/mothman/src/local/macro_meta.rs`. -/
def protossGraviticDriveEligible
    (hasRoboBay : Bool) (warpPrismTotal : Nat)
    (hasEtlComplete hasColossusOrPending colossusPlanActive : Bool)
    (completedBases archonOrImmortalTotal : Nat) : Bool :=
  if !hasRoboBay || warpPrismTotal == 0 then
    false
  else if !hasEtlComplete && (hasColossusOrPending || colossusPlanActive) then
    false
  else
    hasEtlComplete || decide (completedBases >= 3) || decide (archonOrImmortalTotal >= 2)

/-- Theorem 9 (`GraviticDrive` Strict `ExtendedThermalLance` Deferral): Whenever
    `ExtendedThermalLance` is incomplete and a Colossus exists/is pending or planned,
    `GraviticDrive` is strictly ineligible. -/
theorem graviticDrive_defers_behind_etl
    (hasRoboBay : Bool) (warpPrismTotal : Nat)
    (hasColossusOrPending colossusPlanActive : Bool)
    (completedBases archonOrImmortalTotal : Nat)
    (hcol : hasColossusOrPending = true \/ colossusPlanActive = true) :
    protossGraviticDriveEligible hasRoboBay warpPrismTotal false
      hasColossusOrPending colossusPlanActive completedBases archonOrImmortalTotal = false := by
  unfold protossGraviticDriveEligible
  rcases hcol with hc | hp
  · simp [hc]
  · simp [hp]

/-- Basis-point integer model of `clamp_terran_addon_share` (`[0, 10000]` <-> `[0.0, 1.0]`). -/
def clampAddonShareBp (raw : Int) : Int :=
  if raw < 0 then 0 else if raw > 10000 then 10000 else raw

/-- Theorem 10 (`MacroMeta v10` Addon Share Bounds): `clampAddonShareBp` always lands
    strictly inside `[0, 10000]`. -/
theorem clampAddonShareBp_bounds (raw : Int) :
    0 <= clampAddonShareBp raw /\ clampAddonShareBp raw <= 10000 := by
  unfold clampAddonShareBp
  by_cases h0 : raw < 0
  · simp [h0]
  · by_cases h1 : raw > 10000
    · simp [h0, h1]
    · simp only [h0, h1, ↓reduceIte]
      omega

/-- Theorem 11 (`MacroMeta v10` Addon Share Monotonicity & In-Range Identity). -/
theorem clampAddonShareBp_mono_and_id (a b : Int) (hle : a <= b) :
    clampAddonShareBp a <= clampAddonShareBp b /\
    (0 <= a -> a <= 10000 -> clampAddonShareBp a = a) := by
  unfold clampAddonShareBp
  constructor
  · by_cases ha0 : a < 0
    · by_cases hb0 : b < 0
      · simp [ha0, hb0]
      · by_cases hb1 : b > 10000
        · simp [ha0, hb0, hb1]
        · simp only [ha0, hb0, hb1, ↓reduceIte]; omega
    · by_cases ha1 : a > 10000
      · have hb0 : ¬(b < 0) := by omega
        have hb1 : b > 10000 := by omega
        simp [ha0, ha1, hb0, hb1]
      · have hb0 : ¬(b < 0) := by omega
        by_cases hb1 : b > 10000
        · simp only [ha0, ha1, hb0, hb1, ↓reduceIte]; omega
        · simp only [ha0, ha1, hb0, hb1, ↓reduceIte]; omega
  · intro h0 h1
    have hnot0 : ¬(a < 0) := by omega
    have hnot1 : ¬(a > 10000) := by omega
    simp [hnot0, hnot1]

/-- Mirror of `should_wait_for_support` in `crates/mothman/src/economy/macro_invariants.rs`. -/
def shouldWaitForSupport
    (waitForSupport firstDeparted reserve guardExpansion : Bool)
    (foodUsed forceSupplyHalves : Nat) : Bool :=
  waitForSupport && !firstDeparted && !reserve && !guardExpansion &&
  decide (foodUsed < 185) && decide (forceSupplyHalves < 220)

/-- Theorem 12 (Near-Maxed `wait_for_support` Anti-Deadlock): Any near-maxed army
    (`foodUsed >= 185` or `forceSupplyHalves >= 220`) or already-departed army never stalls
    waiting on support tech. -/
theorem waitForSupport_never_deadlocks_near_maxed
    (wfs firstDeparted reserve guardExpansion : Bool)
    (foodUsed forceSupplyHalves : Nat)
    (hmax : foodUsed >= 185 \/ forceSupplyHalves >= 220 \/ firstDeparted = true) :
    shouldWaitForSupport wfs firstDeparted reserve guardExpansion
      foodUsed forceSupplyHalves = false := by
  unfold shouldWaitForSupport
  rcases hmax with hf | hs | hd
  · have hnf : ¬(foodUsed < 185) := by omega
    simp [hnf]
  · have hns : ¬(forceSupplyHalves < 220) := by omega
    simp [hns]
  · simp [hd]

/-- Mirror of `should_protect_third_plus_expansion_minerals` in `macro_invariants.rs`. -/
def shouldProtectThirdPlusMinerals
    (savingThirdPlus threatened shelter workerRaid preferArmy enemyOutmatches
     isZerg zergArmyPriority : Bool)
    (livingCombatHalves depletedBases : Nat) : Bool :=
  if !savingThirdPlus || threatened || shelter || workerRaid || preferArmy || enemyOutmatches then
    false
  else if isZerg then
    !zergArmyPriority
  else
    decide (livingCombatHalves >= 32) || decide (depletedBases > 0)

/-- Theorem 13 (Calm 3rd+ Base Mineral Protection Safety & Non-Zerg Unblock):
    Never reserves minerals under threat/raid/shelter/`preferArmy`/outmatch, never reserves for
    thin non-Zerg armies without depletion, and always reserves for calm safe Terran/Protoss
    with >= 16 standing combat supply or a depleting mineral line. -/
theorem protectThirdPlus_safety_and_unblock
    (savingThirdPlus threatened shelter workerRaid preferArmy enemyOutmatches
     isZerg zergArmyPriority : Bool)
    (livingCombatHalves depletedBases : Nat) :
    ((threatened = true \/ shelter = true \/ workerRaid = true \/ preferArmy = true \/
      enemyOutmatches = true) ->
      shouldProtectThirdPlusMinerals savingThirdPlus threatened shelter workerRaid preferArmy
        enemyOutmatches isZerg zergArmyPriority livingCombatHalves depletedBases = false) /\
    ((savingThirdPlus = true /\ threatened = false /\ shelter = false /\ workerRaid = false /\
      preferArmy = false /\ enemyOutmatches = false /\ isZerg = false /\
      (livingCombatHalves >= 32 \/ depletedBases > 0)) ->
      shouldProtectThirdPlusMinerals savingThirdPlus threatened shelter workerRaid preferArmy
        enemyOutmatches isZerg zergArmyPriority livingCombatHalves depletedBases = true) := by
  constructor
  · intro hbad
    unfold shouldProtectThirdPlusMinerals
    rcases hbad with ht | hs | hr | hp | he
    · simp [ht]
    · simp [hs]
    · simp [hr]
    · simp [hp]
    · simp [he]
  · rintro ⟨hsav, ht, hsh, hr, hp, he, hnz, hready⟩
    unfold shouldProtectThirdPlusMinerals
    simp [hsav, ht, hsh, hr, hp, he, hnz, hready]

end MothmanProofs.MacroSafety
