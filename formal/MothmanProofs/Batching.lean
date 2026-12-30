/-
  Machine-checked proofs of Mothman's Combat Batching & Throttling invariants:
  mirrors `crates/mothman/src/defense/pro_policy.rs` (`BatchOrder`, `batch_proposals`,
  and `throttle_front_proposals`).

  Verified invariants (zero `sorry`):
  1. Architecture Invariant #4 (B1): Every point-targeted spell (`ability != ATTACK /\ ability != MOVE`)
     is classified as `ExactPointSpell` and emitted as a singleton with its EXACT unmodified
     `(x, y)` coordinates, never centroid-averaged.
  2. Archon merge safety: `MERGE_ARCHON (1766)` is never emitted with fewer than 2 units.
  3. Architecture Invariant #1 (B5): `throttleFrontProposals` unconditionally preserves
     every spell and every `Intent.escape` proposal, and strictly bounds non-high proposals
     by `maxRoutine`.
-/

namespace MothmanProofs.Batching

def ABILITY_MOVE : Nat := 16
def ABILITY_ATTACK : Nat := 23
def ABILITY_ATTACK_ALT : Nat := 3674
def ABILITY_MOVE_ALT : Nat := 3794
def ABILITY_HOLD : Nat := 18
def ABILITY_HOLD_ALT : Nat := 3793
def ABILITY_STOP : Nat := 4
def ABILITY_MERGE_ARCHON : Nat := 1766

inductive Intent where
  | escape
  | readyShot
  | routine
  | reinforce
  | production
  | queue
  deriving DecidableEq, Repr

inductive Target where
  | none
  | unit (targetTag : Nat)
  | point (x y : Int)
  deriving DecidableEq, Repr

/-- Typed partition mirroring `BatchOrder` in `crates/mothman/src/defense/pro_policy.rs`. -/
inductive BatchOrder where
  | noTarget (ability : Nat)
  | unitTarget (ability targetTag : Nat)
  | exactPointSpell (ability : Nat) (x y : Int)
  | batchablePoint (ability : Nat) (x y : Int)
  deriving DecidableEq, Repr

def BatchOrder.classify (ability : Nat) (target : Target) : BatchOrder :=
  match target with
  | .none => .noTarget ability
  | .unit t => .unitTarget ability t
  | .point x y =>
    if ability == ABILITY_ATTACK || ability == ABILITY_MOVE then
      .batchablePoint ability x y
    else
      .exactPointSpell ability x y

/-- Theorem 1 (Compile-Time B1 Classification): Any non-ATTACK, non-MOVE point order
    unconditionally classifies as `exactPointSpell` with identical coordinates. -/
theorem b1_spell_classified_exact
    (ability : Nat) (x y : Int)
    (hnotAtk : ability != ABILITY_ATTACK)
    (hnotMov : ability != ABILITY_MOVE) :
    BatchOrder.classify ability (.point x y) = .exactPointSpell ability x y := by
  have ha : (ability == ABILITY_ATTACK) = false := by
    simp_all [bne_iff_ne]
  have hm : (ability == ABILITY_MOVE) = false := by
    simp_all [bne_iff_ne]
  simp [BatchOrder.classify, ha, hm]

structure Decision where
  tag : Nat
  ability : Nat
  target : Target
  intent : Intent
  deriving DecidableEq, Repr

structure Proposal where
  tags : List Nat
  ability : Nat
  target : Target
  intent : Intent
  deriving DecidableEq, Repr

/-- Exact point-spell extraction pass mirroring `exact_points` in `batch_proposals`. -/
def extractExactPointSpells : List Decision -> List Proposal
  | [] => []
  | d :: ds =>
    match BatchOrder.classify d.ability d.target with
    | .exactPointSpell ability x y =>
      { tags := [d.tag], ability := ability, target := .point x y, intent := d.intent }
        :: extractExactPointSpells ds
    | _ => extractExactPointSpells ds

/-- Theorem 2 (Architecture Invariant #4 / B1 Exact Coordinate Preservation):
    Every point-targeted spell decision in `ds` appears in `extractExactPointSpells ds`
    as a singleton `[d.tag]` with its EXACT unmodified `(x, y)` coordinates. -/
theorem b1_exact_point_spell_preserved
    (ds : List Decision) (d : Decision) (x y : Int)
    (hmem : d ∈ ds)
    (htgt : d.target = .point x y)
    (hnotAtk : d.ability != ABILITY_ATTACK)
    (hnotMov : d.ability != ABILITY_MOVE) :
    ({ tags := [d.tag], ability := d.ability, target := .point x y, intent := d.intent } : Proposal)
      ∈ extractExactPointSpells ds := by
  induction ds with
  | nil => cases hmem
  | cons hd tl ih =>
    simp only [extractExactPointSpells]
    rcases List.mem_cons.mp hmem with rfl | htl
    · rw [htgt, b1_spell_classified_exact d.ability x y hnotAtk hnotMov]
      exact List.mem_cons_self
    · cases BatchOrder.classify hd.ability hd.target
      · exact ih htl
      · exact ih htl
      · exact List.mem_cons_of_mem _ (ih htl)
      · exact ih htl

/-- Exact Archon-merge filter mirroring `batch_proposals` line 788 (`ability == 1766 && tags.len() < 2`). -/
def filterArchonGroups (groups : List Proposal) : List Proposal :=
  groups.filter (fun p => !(p.ability == ABILITY_MERGE_ARCHON && p.tags.length < 2))

/-- Theorem 3 (Archon Merge Safety): No emitted proposal ever invokes `MERGE_ARCHON (1766)`
    with fewer than 2 units. -/
theorem archon_merge_requires_two
    (groups : List Proposal) (p : Proposal)
    (hmem : p ∈ filterArchonGroups groups)
    (harchon : p.ability = ABILITY_MERGE_ARCHON) :
    p.tags.length >= 2 := by
  simp only [filterArchonGroups, List.mem_filter, Bool.not_eq_true',
             Bool.and_eq_false_iff, beq_eq_false_iff_ne, decide_eq_false_iff_not] at hmem
  rcases hmem with ⟨_, hcond⟩
  rcases hcond with hne | hge
  · exact absurd harchon hne
  · omega

/-- High-priority predicate mirroring `throttle_front_proposals`. -/
def isBasicOrder (ability : Nat) : Bool :=
  ability == ABILITY_ATTACK || ability == ABILITY_ATTACK_ALT ||
  ability == ABILITY_MOVE || ability == ABILITY_MOVE_ALT ||
  ability == ABILITY_HOLD || ability == ABILITY_HOLD_ALT ||
  ability == ABILITY_STOP

def isHighPriority (p : Proposal) : Bool :=
  !isBasicOrder p.ability || p.intent == .escape

/-- Abstract model of `throttle_front_proposals` parameterized by any routine-selection
    sublist `selectRoutine` bounded by `maxRoutine`. -/
def throttleFront
    (proposals : List Proposal)
    (maxRoutine : Nat)
    (selectRoutine : List Proposal -> Nat -> List Proposal)
    : List Proposal :=
  let high := proposals.filter isHighPriority
  let routine := proposals.filter (fun p => !isHighPriority p)
  high ++ selectRoutine routine maxRoutine

/-- Theorem 4 (B5 High-Priority Preservation): Every spell and every `Intent.escape`
    proposal is unconditionally preserved by `throttleFront`, regardless of `maxRoutine`. -/
theorem throttle_preserves_all_high
    (proposals : List Proposal) (maxRoutine : Nat)
    (selectRoutine : List Proposal -> Nat -> List Proposal)
    (p : Proposal)
    (hmem : p ∈ proposals)
    (hhigh : isHighPriority p = true) :
    p ∈ throttleFront proposals maxRoutine selectRoutine := by
  unfold throttleFront
  exact List.mem_append_left _ (List.mem_filter.mpr ⟨hmem, hhigh⟩)

/-- Theorem 5 (B5 Non-High Cap): Whenever `selectRoutine` emits at most `maxRoutine`
    elements, `throttleFront` emits at most `maxRoutine` non-high proposals. -/
theorem throttle_bounds_non_high
    (proposals : List Proposal) (maxRoutine : Nat)
    (selectRoutine : List Proposal -> Nat -> List Proposal)
    (hbound : (selectRoutine (proposals.filter (fun p => !isHighPriority p)) maxRoutine).length <= maxRoutine) :
    ((throttleFront proposals maxRoutine selectRoutine).filter (fun p => !isHighPriority p)).length <= maxRoutine := by
  unfold throttleFront
  rw [List.filter_append]
  have hhighEmpty :
      (proposals.filter isHighPriority).filter (fun p => !isHighPriority p) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro q hq
    have hh := (List.mem_filter.mp hq).2
    simp [hh]
  rw [hhighEmpty, List.nil_append]
  exact Nat.le_trans (List.length_filter_le _ _) hbound

/-- Typed wire-validated `OrderTarget` mirroring `crates/mothman/src/ids.rs::ValidatedTarget`
    (`world::OrderTarget`): eliminates dual unit+point states and sentinel-0 unit tags. -/
inductive OrderTarget where
  | none
  | unit (tag : Nat) (hpos : tag > 0)
  | point (x y : Int)
  deriving DecidableEq

/-- Decode raw protobuf `oneof` target into validated `OrderTarget` (zero tag collapses to `none`). -/
def OrderTarget.fromRawTarget : Target -> OrderTarget
  | .none => .none
  | .unit t =>
    if h : t > 0 then .unit t h else .none
  | .point x y => .point x y

/-- Total lossless conversion back to wire `Target`. -/
def OrderTarget.toTarget : OrderTarget -> Target
  | .none => .none
  | .unit t _ => .unit t
  | .point x y => .point x y

def OrderTarget.unitTag : OrderTarget -> Option Nat
  | .unit t _ => Option.some t
  | _ => Option.none

def OrderTarget.pointXY : OrderTarget -> Option (Int × Int)
  | .point x y => Option.some (x, y)
  | _ => Option.none

/-- Theorem 6 (OrderTarget Mutual Exclusion & Nonzero Tag): No `OrderTarget` can ever carry
    both a unit tag and a point, and any extracted unit tag is strictly positive (`> 0`). -/
theorem orderTarget_exclusive_and_nonzero (ot : OrderTarget) :
    (ot.unitTag.isSome = false ∨ ot.pointXY.isSome = false) ∧
    (∀ t, ot.unitTag = Option.some t -> t > 0) := by
  cases ot with
  | none =>
    simp [OrderTarget.unitTag, OrderTarget.pointXY]
  | unit t hpos =>
    constructor
    · right; rfl
    · intro t' ht
      simp [OrderTarget.unitTag] at ht
      subst ht
      exact hpos
  | point x y =>
    simp [OrderTarget.unitTag, OrderTarget.pointXY]

/-- Theorem 7 (OrderTarget Wire Roundtrip): Decoding any valid wire target (nonzero unit tag
    or finite point) into `OrderTarget` and encoding back to `Target` is an exact identity;
    sentinel-0 unit targets collapse cleanly to `.none`. -/
theorem orderTarget_wire_roundtrip (t : Target) :
    (t ≠ .unit 0 -> (OrderTarget.fromRawTarget t).toTarget = t) ∧
    (OrderTarget.fromRawTarget (.unit 0) = .none) := by
  constructor
  · intro hne
    cases t with
    | none => rfl
    | point x y => rfl
    | unit tag =>
      have hpos : tag > 0 := by
        cases tag with
        | zero => exact absurd rfl hne
        | succ n => omega
      simp [OrderTarget.fromRawTarget, OrderTarget.toTarget, hpos]
  · simp [OrderTarget.fromRawTarget]

end MothmanProofs.Batching
