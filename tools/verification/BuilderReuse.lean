namespace BuilderReuse

abbrev Point := Nat × Nat

structure Job where
  ability : Nat
  target : Nat
  point : Option Point

structure Site where
  tag : Nat
  mapKey : Nat
  kind : Nat
  point : Point
  living : Bool
  -- The observation reports a finite completed build progress.
  completed : Bool
  grounded : Bool

-- The catalog returns an ability only for known structures.
abbrev Catalog := Nat → Option Nat

def buildingKind (kind : Nat) : Nat :=
  if kind = 47 then 19 else kind

def matchSite (job : Job) (site : Site) : Bool :=
  if job.target = 0 then job.point == some site.point
  else job.target == site.tag

def completedMatch (catalog : Catalog) (job : Job) (site : Site) : Bool :=
  site.tag != 0 && site.tag == site.mapKey && site.living &&
    site.completed && site.grounded && matchSite job site &&
    catalog (buildingKind site.kind) == some job.ability

def reuse (catalog : Catalog) (scv : Bool) (jobs : List Job) (allies : List Site) : Bool :=
  match jobs with
  | [job] => scv && job.ability != 0 && allies.any (completedMatch catalog job)
  | _ => false

def Confirmed (catalog : Catalog) (job : Job) (site : Site) : Prop :=
  site.tag ≠ 0 ∧ site.tag = site.mapKey ∧ site.living = true ∧
    site.completed = true ∧ site.grounded = true ∧
    (if job.target = 0 then job.point = some site.point else job.target = site.tag) ∧
    catalog (buildingKind site.kind) = some job.ability

theorem completed_match_spec (catalog : Catalog) (job : Job) (site : Site) :
    completedMatch catalog job site = true ↔ Confirmed catalog job site := by
  by_cases tagged : job.target = 0 <;>
    simp [completedMatch, Confirmed, matchSite, tagged, Bool.and_eq_true, and_assoc]

-- Reuse requires an exact construction witness from the controlled site list.
-- Idle or gathering eligibility is a separate caller path.
theorem reuse_spec (catalog : Catalog) (scv : Bool) (jobs : List Job) (allies : List Site) :
    reuse catalog scv jobs allies = true ↔
      scv = true ∧ ∃ job site, jobs = [job] ∧ job.ability ≠ 0 ∧
        site ∈ allies ∧ Confirmed catalog job site := by
  cases jobs with
  | nil => simp [reuse]
  | cons job remaining =>
    cases remaining with
    | nil =>
      simp [reuse, List.any_eq_true, completed_match_spec, and_assoc]
    | cons next later => simp [reuse]

theorem explicit_target_requires_tag (job : Job) (site : Site) (targeted : job.target ≠ 0) :
    matchSite job site = true ↔ job.target = site.tag := by
  simp [matchSite, targeted]

theorem point_order_requires_exact_center (job : Job) (site : Site) (untagged : job.target = 0) :
    matchSite job site = true ↔ job.point = some site.point := by
  simp [matchSite, untagged]

theorem lowered_depot_reuses_original_catalog (catalog : Catalog) (job : Job) (site : Site) :
    completedMatch catalog job { site with kind := 47 } =
      completedMatch catalog job { site with kind := 19 } := by
  simp [completedMatch, buildingKind, matchSite]

theorem queued_followup_retains_builder (catalog : Catalog) (scv : Bool)
    (job followup : Job) (remaining : List Job) (allies : List Site) :
    reuse catalog scv (job :: followup :: remaining) allies = false := by
  rfl

end BuilderReuse
