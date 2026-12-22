-- Ordinary field squads, after special-role and endgame overrides.
-- Each input is a guard value at one evaluation of the registry.
inductive Mode where
  | regroup | stage | commit | retreat
  deriving DecidableEq, Repr

structure Inputs where
  previous : Bool
  eligible : Bool
  escaped : Bool
  recovered : Bool
  beforeMinimum : Bool
  nearby : Bool
  losingCharge : Bool
  collapse : Bool
  smallDefense : Bool
  stealthBlocked : Bool
  losingGround : Bool
  outsideSiege : Bool
  linkup : Bool
  pullback : Bool
  wipe : Bool
  outnumbered : Bool
  defensiveStage : Bool
  withdrawal : Bool
  wantsCommit : Bool
  alternate : Bool
  mustAssemble : Bool
  casterRetreat : Bool
  -- The rest of the decision tree can choose any mode, differently on every tick.
  fallback : Mode

-- BEGIN registry
def redirectClear (i : Inputs) : Bool :=
  (i.alternate && !i.stealthBlocked && !i.mustAssemble && !i.casterRetreat && !i.losingGround && i.outsideSiege)

def latched (i : Inputs) : Bool :=
  (i.previous && i.eligible && !i.escaped && !i.recovered && !(redirectClear i) && (i.beforeMinimum || i.nearby || i.losingCharge || i.collapse || i.losingGround)) ||
  (!i.previous && i.eligible && !i.smallDefense && (i.losingCharge || i.collapse || i.losingGround))

def step (s : Mode) (i : Inputs) : Mode :=
  match s with
  | .regroup =>
    if i.linkup then .regroup else
    if i.wipe then .retreat else
    if i.outnumbered then (if i.defensiveStage then .stage else .retreat) else
    if i.withdrawal then .retreat else
    i.fallback
  | .stage =>
    if i.wipe then .retreat else
    if i.outnumbered then (if i.defensiveStage then .stage else .retreat) else
    if i.withdrawal then .retreat else
    i.fallback
  | .commit =>
    if i.pullback then .regroup else
    if i.wipe then .retreat else
    if i.outnumbered then (if i.defensiveStage then .stage else .retreat) else
    if i.withdrawal then .retreat else
    i.fallback
  | .retreat =>
    if i.wipe then .retreat else
    if i.outnumbered then (if i.defensiveStage then .stage else .retreat) else
    if i.withdrawal then .retreat else
    if (i.wantsCommit && i.alternate && !i.mustAssemble && !i.casterRetreat) then .commit else
    i.fallback
-- END registry

-- Even if other inputs and the lower-priority choice change on every tick,
-- no ordinary field squad can launch an attack during a forced withdrawal.
theorem noCommit (s : Mode) (i : Inputs) (held : i.withdrawal = true) :
    step s i ≠ .commit := by
  cases s <;> simp [step, held]
  all_goals repeat' split
  all_goals simp_all

theorem safeTrace (s : Mode) (ticks : List Inputs)
    (held : ∀ i ∈ ticks, i.withdrawal = true) (initial : s ≠ .commit) :
    ticks.foldl step s ≠ .commit := by
  induction ticks generalizing s with
  | nil => exact initial
  | cons i rest ih =>
    simp only [List.forall_mem_cons] at held
    exact ih _ held.2 (noCommit s i held.1)

-- While retreating, a newly visible alternate base must wait for release.
theorem stayBack (i : Inputs) (held : i.withdrawal = true)
    (ordinary : i.outnumbered = false) : step .retreat i = .retreat := by
  simp [step, held, ordinary]

-- A fix that always retreats would satisfy safety and strand the squad.
theorem release (i : Inputs) (clear : i.withdrawal = false) (alive : i.wipe = false)
    (ordinary : i.outnumbered = false) (go : i.wantsCommit = true)
    (target : i.alternate = true) (ready : i.mustAssemble = false)
    (caster : i.casterRetreat = false) : step .retreat i = .commit := by
  simp [step, clear, alive, ordinary, go, target, ready, caster]

-- Compose the two decisions. A prior latch is active only while its
-- recorded timeout is valid. The environment can change at every step.
def advance (s : Mode) (i : Inputs) : Mode :=
  step s {i with withdrawal := latched i}

theorem protectedRetreat (i : Inputs) (active : i.previous = true)
    (eligible : i.eligible = true) (exposed : i.escaped = false)
    (weak : i.recovered = false) (danger : i.outsideSiege = false)
    (waiting : i.beforeMinimum = true) (ordinary : i.outnumbered = false) :
    advance .retreat i = .retreat := by
  apply stayBack
  · simp [latched, redirectClear, active, eligible, exposed, weak, danger, waiting]
  · exact ordinary

theorem safeBypass (i : Inputs) (active : i.previous = true)
    (route : redirectClear i = true) (alive : i.wipe = false)
    (ordinary : i.outnumbered = false) (go : i.wantsCommit = true) :
    advance .retreat i = .commit := by
  have cleared : latched i = false := by simp [latched, route, active]
  simp [redirectClear] at route
  simp [advance, step, cleared, alive, ordinary, go, route]
