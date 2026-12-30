/-
  Machine-checked proofs of Mothman's Layer-1 Control Plane invariants:
  mirrors `crates/mothman/src/arbitration.rs` and `crates/mothman/src/scheduler.rs`.

  Verified invariants (zero `sorry`):
  1. Unfunded intents never emit.
  2. Recovery protection: Routine, Reinforce, and Production never interrupt recovery.
  3. OwnedDecision.intoDecision is behavior-identical to legacy `decide`.
  4. Single Primary Owner Per Tick: every unit tag is emitted at most once as a
     primary (non-queue) order in any frame, across arbitrary candidate lists.
  5. Queue intents never mutate primary ownership claims.
  6. Queue append causality and chain exclusivity (`canAppend`).
  7. Sliding-window APM/EPM/burst budget soundness.
-/

namespace MothmanProofs.Arbitration

inductive Intent where
  | routine
  | reinforce
  | production
  | escape
  | readyShot
  | queue
  deriving DecidableEq, Repr

inductive Decision where
  | noBudget
  | claimed
  | continueRecovery
  | append
  | issue
  deriving DecidableEq, Repr

inductive OwnedDecision where
  | noBudget
  | claimed (owner : Nat)
  | continueRecovery
  | append
  | issue
  deriving DecidableEq, Repr

def Intent.protectsRecovery : Intent -> Bool
  | .routine => true
  | .reinforce => true
  | .production => true
  | .escape => false
  | .readyShot => false
  | .queue => false

def Intent.metered : Intent -> Bool
  | .production => false
  | _ => true

def Decision.emits : Decision -> Bool
  | .issue => true
  | .append => true
  | _ => false

def OwnedDecision.emits : OwnedDecision -> Bool
  | .issue => true
  | .append => true
  | _ => false

def OwnedDecision.intoDecision : OwnedDecision -> Decision
  | .noBudget => .noBudget
  | .claimed _ => .claimed
  | .continueRecovery => .continueRecovery
  | .append => .append
  | .issue => .issue

def canAppend (primaryAllows chainAllows blocked : Bool) : Bool :=
  primaryAllows && chainAllows && !blocked

def decide (intent : Intent) (funded claimed recovering : Bool) : Decision :=
  if !funded then
    .noBudget
  else if intent == .queue then
    .append
  else if claimed then
    .claimed
  else if recovering && intent.protectsRecovery then
    .continueRecovery
  else
    .issue

/-- Frame ownership state mapping each claimed unit tag to its owning source ID. -/
structure Frame where
  ownerOf : Nat -> Option Nat

def Frame.empty : Frame :=
  { ownerOf := fun _ => none }

def Frame.admitWithOwner
    (f : Frame) (tag source : Nat) (intent : Intent) (funded recovering : Bool)
    : Frame × OwnedDecision :=
  if !funded then
    (f, .noBudget)
  else if intent == .queue then
    (f, .append)
  else
    match f.ownerOf tag with
    | some owner => (f, .claimed owner)
    | none =>
      if recovering && intent.protectsRecovery then
        (f, .continueRecovery)
      else
        ({ ownerOf := fun t => if t == tag then some source else f.ownerOf t }, .issue)

/-- Theorem 1: Unfunded candidates never emit. -/
theorem decide_unfunded (intent : Intent) (claimed recovering : Bool) :
    decide intent false claimed recovering = .noBudget := by
  simp [decide]

/-- Theorem 2: Recovery-protecting intents never interrupt a recovering unit. -/
theorem recovery_protected
    (intent : Intent) (funded claimed : Bool)
    (hprot : intent.protectsRecovery = true) :
    (decide intent funded claimed true).emits = false := by
  cases intent <;> cases funded <;> cases claimed <;> simp_all [Intent.protectsRecovery, decide, Decision.emits]

/-- Theorem 3: `admitWithOwner` matches `decide` identically for all inputs. -/
theorem admitWithOwner_matches_decide
    (f : Frame) (tag source : Nat) (intent : Intent) (funded recovering : Bool) :
    (f.admitWithOwner tag source intent funded recovering).2.intoDecision =
      decide intent funded (f.ownerOf tag).isSome recovering := by
  cases funded <;> cases intent <;> cases h : f.ownerOf tag <;> cases recovering <;>
    simp [Frame.admitWithOwner, decide, OwnedDecision.intoDecision, Intent.protectsRecovery, h]

/-- Theorem 4: Queue intents never mutate primary ownership claims. -/
theorem queue_preserves_primary_claims
    (f : Frame) (tag source : Nat) (funded recovering : Bool) :
    (f.admitWithOwner tag source .queue funded recovering).1 = f := by
  cases funded <;> simp [Frame.admitWithOwner]

/-- Theorem 5: Primary ownership is sticky once claimed for a tag. -/
theorem claimed_owner_persists
    (f : Frame) (tag source otherTag otherSource : Nat)
    (intent : Intent) (funded recovering : Bool)
    (hown : f.ownerOf tag = some source) :
    (f.admitWithOwner otherTag otherSource intent funded recovering).1.ownerOf tag = some source := by
  cases funded <;> cases intent <;> cases hother : f.ownerOf otherTag <;> cases recovering <;>
    simp [Frame.admitWithOwner, Intent.protectsRecovery, hother, hown]
  all_goals
    by_cases heq : tag = otherTag
    · subst heq; rw [hown] at hother; cases hother
    · simp [heq]

/-- Theorem 6: Once a tag is claimed, no subsequent primary admission can emit for it. -/
theorem claimed_blocks_subsequent_primary
    (f : Frame) (tag source nextSource : Nat)
    (intent : Intent) (funded recovering : Bool)
    (hown : f.ownerOf tag = some source)
    (hprim : intent != .queue) :
    (f.admitWithOwner tag nextSource intent funded recovering).2.emits = false := by
  cases funded
  · simp [Frame.admitWithOwner, OwnedDecision.emits]
  · cases intent <;> simp_all [Frame.admitWithOwner, OwnedDecision.emits]

/-- A candidate admission step in a frame for a given tag. -/
structure Admission where
  tag : Nat
  source : Nat
  intent : Intent
  funded : Bool
  recovering : Bool

/-- Count how many primary (non-queue) emissions occur for `targetTag` across a sequence. -/
def primaryEmissions (targetTag : Nat) : Frame -> List Admission -> Nat
  | _, [] => 0
  | f, a :: rest =>
    let (f', d) := f.admitWithOwner a.tag a.source a.intent a.funded a.recovering
    let hit := if a.tag == targetTag && d == .issue then 1 else 0
    hit + primaryEmissions targetTag f' rest

/-- Helper: Once `targetTag` is already owned, zero additional primary emissions occur. -/
theorem primaryEmissions_zero_when_claimed
    (targetTag owner : Nat) (f : Frame) (steps : List Admission)
    (hown : f.ownerOf targetTag = some owner) :
    primaryEmissions targetTag f steps = 0 := by
  induction steps generalizing f with
  | nil => rfl
  | cons a rest ih =>
    simp only [primaryEmissions]
    have hpersist :
        (f.admitWithOwner a.tag a.source a.intent a.funded a.recovering).1.ownerOf targetTag = some owner :=
      claimed_owner_persists f targetTag owner a.tag a.source a.intent a.funded a.recovering hown
    have hrest := ih (f.admitWithOwner a.tag a.source a.intent a.funded a.recovering).1 hpersist
    have hnotissue : ¬ (a.tag == targetTag && (f.admitWithOwner a.tag a.source a.intent a.funded a.recovering).2 == .issue) = true := by
      intro hboth
      simp only [Bool.and_eq_true, beq_iff_eq] at hboth
      rcases hboth with ⟨htag, hissue⟩
      subst htag
      unfold Frame.admitWithOwner at hissue
      split at hissue
      · cases hissue
      · split at hissue
        · cases hissue
        · rw [hown] at hissue
          cases hissue
    have hhit : (if (a.tag == targetTag && (f.admitWithOwner a.tag a.source a.intent a.funded a.recovering).2 == .issue) = true then 1 else 0) = 0 := by
      simp [hnotissue]
    omega

private theorem admitWithOwner_issue_sets_owner
    (f : Frame) (tag source : Nat) (intent : Intent) (funded recovering : Bool)
    (hissue : (f.admitWithOwner tag source intent funded recovering).2 = .issue) :
    (f.admitWithOwner tag source intent funded recovering).1.ownerOf tag = some source := by
  cases funded <;> cases intent <;> cases hcur : f.ownerOf tag <;> cases recovering <;>
    simp_all [Frame.admitWithOwner, Intent.protectsRecovery]

/-- Theorem 7 (Architecture Invariant #1: Single Unit Owner Per Tick):
    For EVERY arbitrary list of candidate admissions, every unit tag is emitted as a
    primary order at most ONCE per frame. -/
theorem single_primary_owner_per_tick
    (targetTag : Nat) (f : Frame) (steps : List Admission) :
    primaryEmissions targetTag f steps <= 1 := by
  induction steps generalizing f with
  | nil => simp [primaryEmissions]
  | cons a rest ih =>
    simp only [primaryEmissions]
    by_cases hhit : (a.tag == targetTag && (f.admitWithOwner a.tag a.source a.intent a.funded a.recovering).2 == .issue) = true
    · simp only [hhit, ↓reduceIte]
      have hparts := hhit
      simp only [Bool.and_eq_true, beq_iff_eq] at hparts
      rcases hparts with ⟨htag, hissue⟩
      subst htag
      have howned := admitWithOwner_issue_sets_owner f a.tag a.source a.intent a.funded a.recovering hissue
      have hzero := primaryEmissions_zero_when_claimed a.tag a.source _ rest howned
      omega
    · simp only [hhit, Bool.false_eq_true, ↓reduceIte, Nat.zero_add]
      exact ih _

/-- Theorem 8: Queue append causality and exclusivity (`canAppend`). -/
theorem canAppend_iff (primaryAllows chainAllows blocked : Bool) :
    canAppend primaryAllows chainAllows blocked = true <->
      (primaryAllows = true /\ chainAllows = true /\ blocked = false) := by
  cases primaryAllows <;> cases chainAllows <;> cases blocked <;> simp [canAppend]

/-- Budget accounting structures mirroring `scheduler.rs`. -/
structure Usage where
  events : Nat
  effective : Nat
  deriving DecidableEq, Repr

def Usage.le (u lim : Usage) : Prop :=
  u.events <= lim.events /\ u.effective <= lim.effective

def Usage.fits (used lim : Usage) (cost : Nat) : Bool :=
  (used.events + cost <= lim.events) && (used.effective + 1 <= lim.effective)

def Usage.charge (used : Usage) (cost : Nat) : Usage :=
  { events := used.events + cost, effective := used.effective + 1 }

/-- Theorem 9 (Budget Conservation): Any metered emission admitted by `fits`
    strictly preserves APM and EPM caps. -/
theorem budget_charge_preserves_limits
    (used lim : Usage) (cost : Nat)
    (hfits : Usage.fits used lim cost = true) :
    Usage.le (Usage.charge used cost) lim := by
  simp only [Usage.fits, Bool.and_eq_true, decide_eq_true_eq] at hfits
  exact hfits

/-- Theorem 10: Burst and minute room minimum respects both caps simultaneously. -/
theorem min_room_respects_both_caps
    (minUsed minLim burstUsed burstLim cost : Nat)
    (hmin : minUsed <= minLim)
    (hburst : burstUsed <= burstLim)
    (hfit : cost <= Nat.min (minLim - minUsed) (burstLim - burstUsed)) :
    minUsed + cost <= minLim /\ burstUsed + cost <= burstLim := by
  have h1 : cost <= minLim - minUsed := Nat.le_trans hfit (Nat.min_le_left _ _)
  have h2 : cost <= burstLim - burstUsed := Nat.le_trans hfit (Nat.min_le_right _ _)
  omega

end MothmanProofs.Arbitration
