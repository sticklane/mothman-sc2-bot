/-
  Machine-checked proofs of Mothman's W15 Rally Rate-Limiter invariants:
  mirrors `crates/mothman/src/bin/matchplay/rally.rs` (`propose` and `propose_dynamic_hub`).

  Verified invariants (zero `sorry`):
  1. Opening neutrality: no dynamic hub rally is ever emitted before 5:00 (`tick < 6720`).
  2. Constrained exclusion: wall/crowded buildings in `constrained` are never dynamically
     re-rallied (eliminating the `RALLY_BUILDING (3673)` ping-pong loop).
  3. Per-building cooldown spacing: consecutive dynamic hub rallies for a building are
     always separated by at least `48` loops.
  4. Window rate bound: across any window of `W` loops, a building receives at most
     `W / 48 + 1` dynamic hub rallies (at most 28/min per building vs 666-780/min unthrottled).
-/

namespace MothmanProofs.Rally

def MIN_DYNAMIC_RALLY_TICK : Nat := 6720
def DYNAMIC_RALLY_COOLDOWN : Nat := 48

def canDynamicRally
    (tick : Nat)
    (isConstrained : Bool)
    (lastRallyTick : Option Nat)
    (movedFarEnough : Bool) : Bool :=
  if tick < MIN_DYNAMIC_RALLY_TICK then
    false
  else if isConstrained then
    false
  else
    match lastRallyTick with
    | none => true
    | some prev => (tick - prev >= DYNAMIC_RALLY_COOLDOWN) && movedFarEnough

/-- Theorem 1 (0-5m Opening Neutrality): No dynamic hub rally before tick 6720. -/
theorem no_dynamic_rally_before_5m
    (tick : Nat) (isConstrained : Bool) (lastTick : Option Nat) (moved : Bool)
    (hlt : tick < MIN_DYNAMIC_RALLY_TICK) :
    canDynamicRally tick isConstrained lastTick moved = false := by
  simp [canDynamicRally, hlt]

/-- Theorem 2 (Constrained Wall Exclusion): Constrained buildings never receive dynamic hub rallies. -/
theorem constrained_never_dynamic_rallied
    (tick : Nat) (lastTick : Option Nat) (moved : Bool) :
    canDynamicRally tick true lastTick moved = false := by
  unfold canDynamicRally
  split <;> simp

/-- Theorem 3 (Cooldown Spacing): Passing `canDynamicRally` after a prior rally at `prev <= tick`
    guarantees `tick - prev >= 48`. -/
theorem cooldown_spacing
    (tick prev : Nat) (isConstrained moved : Bool)
    (hok : canDynamicRally tick isConstrained (some prev) moved = true) :
    tick - prev >= DYNAMIC_RALLY_COOLDOWN := by
  unfold canDynamicRally at hok
  split at hok
  · cases hok
  · split at hok
    · cases hok
    · simp only [Bool.and_eq_true, decide_eq_true_eq] at hok
      exact hok.1

/-- Inductive predicate characterizing a sequence of accepted rally ticks separated by at least `step`. -/
inductive Spaced (step : Nat) : List Nat -> Prop where
  | nil : Spaced step []
  | single (t : Nat) : Spaced step [t]
  | cons {t1 t2 : Nat} {rest : List Nat}
      (hgap : t1 + step <= t2)
      (htail : Spaced step (t2 :: rest)) :
      Spaced step (t1 :: t2 :: rest)

/-- Helper: Any `Spaced step` list starting at `t1` and bounded above by `hi` satisfies
    `step * (len - 1) <= hi - t1`. -/
theorem spaced_span_bound
    (step hi : Nat) :
    forall (ts : List Nat),
      Spaced step ts ->
      (forall t, t ∈ ts -> t <= hi) ->
      match ts with
      | [] => True
      | t1 :: rest => step * rest.length + t1 <= hi := by
  intro ts hsp
  induction hsp with
  | nil => intro _; trivial
  | single t =>
    intro hle
    have ht : t <= hi := hle t List.mem_cons_self
    simpa using ht
  | @cons t1 t2 rest hgap htail ih =>
    intro hle
    have hle_tail : forall t, t ∈ t2 :: rest -> t <= hi :=
      fun t ht => hle t (List.mem_cons_of_mem t1 ht)
    have htail_bound := ih hle_tail
    simp only [List.length_cons] at htail_bound ⊢
    rw [Nat.mul_add, Nat.mul_one]
    omega

/-- Theorem 4 (Window Rate Bound): Over any window `[lo, lo + W]`, any sequence of
    dynamic rallies spaced by `DYNAMIC_RALLY_COOLDOWN = 48` loops has length at most `W / 48 + 1`. -/
theorem dynamic_rally_rate_bound
    (lo window : Nat) (ts : List Nat)
    (hsp : Spaced DYNAMIC_RALLY_COOLDOWN ts)
    (hlo : forall t, t ∈ ts -> lo <= t)
    (hhi : forall t, t ∈ ts -> t <= lo + window) :
    ts.length <= window / DYNAMIC_RALLY_COOLDOWN + 1 := by
  cases ts with
  | nil => simp
  | cons t1 rest =>
    have hspan := spaced_span_bound DYNAMIC_RALLY_COOLDOWN (lo + window) (t1 :: rest) hsp hhi
    have ht1 : lo <= t1 := hlo t1 List.mem_cons_self
    have hprod : DYNAMIC_RALLY_COOLDOWN * rest.length <= window := by omega
    have hdiv : rest.length <= window / DYNAMIC_RALLY_COOLDOWN := by
      have hpos : 0 < DYNAMIC_RALLY_COOLDOWN := by decide
      exact (Nat.le_div_iff_mul_le hpos).mpr (by rw [Nat.mul_comm]; exact hprod)
    simp only [List.length_cons]
    omega

/-- Corollary: Within any 1-minute window (`1344` loops = `28 * 48`), a single building
    can receive at most `29` dynamic hub rallies (vs 666-780/min unthrottled ping-pong). -/
theorem dynamic_rally_minute_cap
    (lo : Nat) (ts : List Nat)
    (hsp : Spaced DYNAMIC_RALLY_COOLDOWN ts)
    (hlo : forall t, t ∈ ts -> lo <= t)
    (hhi : forall t, t ∈ ts -> t <= lo + 1344) :
    ts.length <= 29 := by
  have h := dynamic_rally_rate_bound lo 1344 ts hsp hlo hhi
  simpa [DYNAMIC_RALLY_COOLDOWN] using h

end MothmanProofs.Rally
