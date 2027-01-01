//! Apply the book's next milestone to observed production slots in a local trial.
//! All purchases still pass through the same ledger, scheduler and receipts.
use super::*;
use mothman::books::{Step as Instruction, StepKind, TriggerKind, symbols};

/// Advance a book's own scheduled post-1st-provider supply building when remaining
/// headroom can no longer absorb one worker plus one basic unit (`combat_supply_halves + 2`),
/// curing the unforced Protoss `23/23` supply block (`PvT` 22-Pylon, `PvZ`/`PvP` 21-Pylon
/// queued behind Assimilator #2 while a Chrono-Boosted Probe + 2-supply Adept/Stalker fill
/// 23/23 during the 20s Pylon walk+build window).
///
/// Strictly requires `forecasting == true` (1st provider already completed, leaving 13/14
/// openings verbatim) and never invents extra buildings beyond the book's own next supply step.
fn advance_scheduled_supply(
    forecasting: bool,
    race: WorkerRace,
    food_used: u32,
    food_cap: u32,
    job: Job,
    supply_ability: u32,
    combat_supply_halves: u32,
) -> bool {
    if !forecasting {
        return false;
    }
    let trigger = &job.step.trigger;
    let below = trigger.kind == TriggerKind::Supply && f64::from(food_used) < trigger.threshold;
    if !below {
        return false;
    }
    let free_halves = food_cap.saturating_sub(food_used).saturating_mul(2);
    let tight_headroom = free_halves <= combat_supply_halves.saturating_add(2);
    if !tight_headroom {
        return false;
    }
    if symbols::command(&job.step.target_sym) == Some(supply_ability) {
        return true;
    }
    // For Protoss (`20/23` waiting on `#5 supply@21 assimilator` right before `#6 pylon #2`),
    // start the immediately following scheduled Pylon while still below the gas trigger so
    // Pylon #2 finishes before Chrono Probes + Adept/Stalker hit `23/23`.
    race == WorkerRace::Protoss
        && job
            .following
            .first()
            .is_some_and(|next| symbols::command(&next.target_sym) == Some(supply_ability))
}

/// Whether a supply-triggered opening book step is far enough ahead in mid-opening
/// (`threshold > 24` and >= 4 supply remaining) that busy town halls must NOT freeze
/// non-worker production (`Factory`/`Starport`/`Robo`/`Stargate`/`Gateway`/`Barracks`
/// tech/addons/units) behind `Choice::Save` (#786).
pub(super) fn below_wide_supply_gap(food_used: u32, threshold: f64) -> bool {
    threshold > 24.0 && f64::from(food_used) + 3.0 < threshold
}

#[derive(Clone, Copy)]
pub(in super::super) struct Job {
    pub step: &'static Instruction,
    pub following: &'static [Instruction],
    pub triggered: bool,
    pub ready: bool,
}

fn payment(step: &Instruction) -> Resources {
    Resources {
        minerals: step.tech.mineral_cost,
        gas: step.tech.gas_cost,
        supply_halves: (step.tech.supply_cost * 2.).ceil() as u32,
    }
}

impl Job {
    // A gas wait on one producer must not give a fallback order the
    // other producer. Keep the first job's entire payment in escrow.
    pub(in super::super) fn prefer_parallel(self, next: Self, bank: Resources) -> Self {
        if self.step.directives.parallel
            && self.triggered
            && self.ready
            && next.triggered
            && next.ready
            && self.step.producer_slot != next.step.producer_slot
            && self.payment().gas > bank.gas
            && Escrow::now(self.payment()).permits(bank, next.payment())
        {
            next
        } else {
            self
        }
    }

    fn unlock_in(self, world: &World, data: &UnitData) -> Option<f32> {
        if self.triggered || self.step.trigger.kind != TriggerKind::MilestoneReady {
            return None;
        }
        let kind = symbols::kind(self.step.trigger.milestone_sym.as_deref()?)?;
        let site = data.units.get(&kind)?;
        if !site.structure || site.build_loops <= 0. {
            return None;
        }
        world
            .allies
            .values()
            .filter(|u| {
                u.kind == kind
                    && u.health > 0.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && (0.0..=1.0).contains(&u.progress)
            })
            .map(|u| (1. - u.progress) * site.build_loops)
            .reduce(f32::min)
            .filter(|t| *t > 0. && t.is_finite())
    }

    pub(super) fn payment(self) -> Resources {
        payment(self.step)
    }

    // Independent jobs unlocked together share one income forecast.
    // A second order on a reserved slot gets another production cycle.
    fn linked_bill(self, earned: u32) -> Escrow {
        let mut schedule = Escrow::default().then(self.payment(), earned, 0);
        for (i, step) in self.following.iter().enumerate() {
            if step.trigger.kind != TriggerKind::MilestoneReady
                || step.trigger.milestone_sym != self.step.trigger.milestone_sym
                || step.producer_slot == self.step.producer_slot
                || self.following[..i]
                    .iter()
                    .any(|s| s.producer_slot == step.producer_slot)
            {
                break;
            }
            schedule = schedule.then(payment(step), earned, 0);
        }
        schedule
    }

    pub(super) fn schedules(self, ability: u32) -> bool {
        std::iter::once(self.step)
            .chain(self.following)
            .any(|step| symbols::command(&step.target_sym) == Some(ability))
    }

    fn allows_addon(self, parent: u32, ability: u32) -> bool {
        std::iter::once(self.step)
            .chain(self.following)
            .find(|step| {
                step.kind == StepKind::Addon && symbols::kind(&step.producer_slot) == Some(parent)
            })
            .is_none_or(|step| symbols::command(&step.target_sym) == Some(ability))
    }

    // Supply, gas and expansions use their own placement searches.
    pub(super) fn building(self) -> Option<OpeningBuilding> {
        use OpeningBuilding::*;
        let kind = symbols::kind(&self.step.target_sym)?;
        [
            Barracks,
            Factory,
            Starport,
            EngineeringBay,
            Armory,
            GhostAcademy,
            Bunker,
            Gateway,
            Forge,
            Stargate,
            RoboticsFacility,
            RoboticsBay,
            TwilightCouncil,
            CyberneticsCore,
            TemplarArchive,
            ShieldBattery,
            PhotonCannon,
            EvolutionChamber,
            BanelingNest,
            RoachWarren,
            SpawningPool,
            HydraliskDen,
            LurkerDen,
            SpineCrawler,
            SporeCrawler,
        ]
        .into_iter()
        .find(|building| building.kind() == kind)
    }

    // Use the book's own recipe for ordinary production, including Tech Lab
    // units (`siege-tank`, `marauder`, `cyclone`, `raven`). Larva and town
    // halls use dedicated checks.
    pub(super) fn product(
        self,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
    ) -> Option<CombatProduction> {
        let step = self.step;
        if !self.triggered
            || !self.ready
            || !matches!(step.kind, StepKind::Train | StepKind::Addon)
            || matches!(step.producer_slot.as_str(), "larva" | "townhall")
        {
            return None;
        }
        let kind = symbols::kind(&step.target_sym)?;
        let producer = symbols::kind(&step.producer_slot)?;
        let mut plan = CombatProduction::observe_unit(world, data, kind, producer, race)?;
        let needs_tech_lab = step.prereqs.iter().any(|p| p.ends_with("-techlab"));
        if step.kind == StepKind::Train && needs_tech_lab {
            plan.retain_producers(|slot| {
                world
                    .allies
                    .get(&slot.producer.0)
                    .is_some_and(|u| has_completed_tech_lab(world, u))
            });
        } else if race == WorkerRace::Terran && step.kind == StepKind::Train {
            plan = plan.with_reactor_lane(world);
        }
        (plan.ability() == symbols::command(&step.target_sym)?).then_some(plan)
    }

    // Reserve room for the next purchase and its immediate successor.
    // An explicit provider still has its own place in the sequence.
    pub(super) fn needs_room(self, cap: u32) -> bool {
        std::iter::once(self.step)
            .chain(self.following.first())
            .take_while(|s| s.tech.supply_provided == 0.)
            .any(|s| {
                s.trigger.kind == TriggerKind::Supply
                    && s.trigger.threshold + s.tech.supply_cost >= f64::from(cap)
            })
    }
}

pub(in super::super) struct Opening {
    through: f64,
    original: Option<String>,
    defensive: bool,
    defensive_since: Option<u32>,
    last_step: Option<(u32, u32)>,
    goals: super::continuation::Goals,
    research: Option<mothman::world::Upgrade>,
    pub release: Option<(u32, &'static str)>,
}

impl Opening {
    pub fn new(book: Option<&mothman::books::Playbook>) -> Self {
        let through = book
            .into_iter()
            .flat_map(|b| b.steps.iter())
            .filter(|s| s.trigger.kind == TriggerKind::Supply)
            .map(|s| s.trigger.threshold)
            .fold(50., f64::max);
        Self {
            through,
            original: book.map(|b| b.id.clone()),
            defensive: book.is_some_and(|b| b.id.contains("-ANTI-")),
            defensive_since: None,
            last_step: None,
            goals: super::continuation::Goals::new(book),
            research: None,
            release: None,
        }
    }

    pub fn check_branch(&mut self, active: &str) {
        let now_defensive = active.contains("-ANTI-");
        if now_defensive != self.defensive {
            self.defensive = now_defensive;
            self.defensive_since = None;
            self.last_step = None;
        }
        if self.original.as_deref() != Some(active) {
            self.goals.stop();
        }
    }

    /// Re-anchor the opening release ceiling and continuation goals after switching
    /// to the true matchup playbook (e.g. when a Random opponent's race is revealed).
    pub fn switch_book(&mut self, book: &'static mothman::books::Playbook) {
        self.through = book
            .steps
            .iter()
            .filter(|s| s.trigger.kind == TriggerKind::Supply)
            .map(|s| s.trigger.threshold)
            .fold(50., f64::max);
        self.original = Some(book.id.clone());
        self.defensive = book.id.contains("-ANTI-");
        self.defensive_since = None;
        self.last_step = None;
        self.goals = super::continuation::Goals::new(Some(book));
        self.research = None;
    }

    pub fn force_release(&mut self, tick: u32, reason: &'static str) {
        self.goals.stop();
        self.release.get_or_insert((tick, reason));
    }

    pub fn note_hellion_order(&mut self, count: u32) {
        self.goals.note_hellion_order(count);
    }

    pub fn observe(&mut self, world: &World, job: Option<Job>, danger: bool) -> Option<Job> {
        if danger {
            self.goals.stop();
        }
        if self.defensive {
            self.defensive_since.get_or_insert(world.tick);
            if let Some(j) = job {
                let idx = j.step.index;
                match self.last_step {
                    Some((prev_idx, _)) if prev_idx == idx => {}
                    _ => self.last_step = Some((idx, world.tick)),
                }
            }
        }
        if self.release.is_none() {
            if danger && !self.defensive {
                self.release = Some((world.tick, "pressure"));
            } else if self.defensive {
                let has_cyber_core = world
                    .allies
                    .values()
                    .any(|u| u.kind == 72 && u.health > 0.0 && !world.dead_units.contains(&u.tag));
                let has_shield_battery = world.allies.values().any(|u| {
                    u.kind == 1910 && u.health > 0.0 && !world.dead_units.contains(&u.tag)
                });
                let awaiting_anti_battery = has_cyber_core
                    && !has_shield_battery
                    && job.is_some_and(|j| {
                        symbols::command("shield-battery").is_some_and(|ab| j.schedules(ab))
                    });
                let elapsed_anti = self
                    .defensive_since
                    .is_some_and(|s| world.tick.saturating_sub(s) >= 2240);
                // Waiting for an in-progress/ready Cybernetics Core (~806L) to unlock Shield
                // Battery #1 under `PvT-ANTI-1BASE-PROXY` must not prematurely exit at 2:02 (#668).
                let stall_limit = if awaiting_anti_battery { 960 } else { 448 };
                let step_stalled = self
                    .last_step
                    .is_some_and(|(_, since)| world.tick.saturating_sub(since) >= stall_limit)
                    && world.minerals >= 250;
                let banked_under_fire = !awaiting_anti_battery
                    && danger
                    && job.is_some_and(|j| !j.triggered)
                    && world.minerals >= 300;
                if world.tick >= 4480 || elapsed_anti || step_stalled || banked_under_fire {
                    self.release = Some((world.tick, "anti_handoff"));
                } else if f64::from(world.food_used) > self.through {
                    self.release = Some((world.tick, "past_opening"));
                } else if job.is_none() {
                    self.release = Some((world.tick, "handoff"));
                }
            } else if f64::from(world.food_used) > self.through {
                self.release = Some((world.tick, "past_opening"));
            } else if job.is_none() {
                self.release = Some((world.tick, "handoff"));
            }
        }
        self.release.is_none().then_some(job).flatten()
    }
}

pub(super) enum Choice<'a> {
    Save,
    Orbital(u32, Resources, Vec<ProductionSlot>),
    Lair(u32, Resources, ProductionSlot),
    Worker(&'a WorkerProduction, u32),
    Supply(&'a SupplyProduction, SupplyTarget),
    Gas(&'a GasProduction),
    Building(OpeningBuilding, &'a ProductionBuilding, BuildingPlacement),
    Army(&'a CombatProduction),
    Study(super::super::research::Goal, ProductionSlot),
}

impl Choice<'_> {
    pub fn name(&self) -> &'static str {
        match self {
            Self::Save => "save",
            Self::Orbital(..) => "orbital",
            Self::Lair(..) => "lair",
            Self::Worker(..) => "worker",
            Self::Supply(..) => "supply",
            Self::Gas(..) => "gas",
            Self::Building(..) => "building",
            Self::Army(..) => "army",
            Self::Study(..) => "research",
        }
    }

    pub fn reserve(self, ledger: &mut ResourceLedger) -> Option<PurchasePlan<'_>> {
        match self {
            Self::Save => None,
            Self::Orbital(ability, price, slots) => ledger
                .reserve(Purchase {
                    price,
                    count: 1,
                    candidates: &slots,
                    claim: Claim::Producer,
                    upgrade: None,
                })
                .map(|r| PurchasePlan::Morph(r, ability, HallMorph::Orbital)),
            Self::Lair(ability, price, slot) => ledger
                .reserve(Purchase {
                    price,
                    count: 1,
                    candidates: &[slot],
                    claim: Claim::Producer,
                    upgrade: None,
                })
                .map(|r| PurchasePlan::Morph(r, ability, HallMorph::Lair)),
            Self::Worker(workers, target) => workers
                .reserve_workers(
                    ledger,
                    WorkerPlan {
                        target,
                        priority: WorkerPriority::AtMost(1),
                        home_under_attack: false,
                        below_army_safety_floor: false,
                        keep_available: Resources::default(),
                        preserve_bare_command_centers: false,
                    },
                )
                .map(PurchasePlan::Workers),
            Self::Supply(plan, site) => plan.reserve(ledger, site).map(PurchasePlan::Supply),
            Self::Gas(plan) => plan.reserve(ledger).map(PurchasePlan::Gas),
            Self::Building(kind, plan, site) => plan
                .reserve(ledger, site)
                .map(|order| PurchasePlan::Building(kind, order)),
            Self::Army(plan) => plan.reserve_idle(ledger).map(PurchasePlan::Army),
            Self::Study(goal, slot) => goal.reserve(slot, ledger),
        }
    }
}

impl Frame {
    pub(super) fn allows_fallback_addon(&self, product: &CombatProduction) -> bool {
        self.book_order
            .zip(product.addon_parent())
            .is_none_or(|(job, parent)| job.allows_addon(parent, product.ability()))
    }

    fn independent_train(&self, job: Job) -> bool {
        self.race != WorkerRace::Zerg
            && !self.prefer_army
            && !self.worker_raid
            && !self.threatened
            && !self.shelter
            && job.step.kind == StepKind::Train
            && !matches!(job.step.producer_slot.as_str(), "larva" | "townhall")
    }

    // A single unit unlocking before a building has a separate producer
    // from both the worker and the builder. Keep linked purchases (such
    // as a unit and a morph or add-on) on the grouped schedule below.
    fn separate_lines(&self, job: Job) -> Option<u32> {
        let next = job.following.first()?;
        if !self.independent_train(job)
            || !matches!(next.kind, StepKind::Build | StepKind::Expand)
            || next.trigger.kind != TriggerKind::Supply
        {
            return None;
        }
        let halls = self.natural.as_ref()?.completed_count();
        (halls > 1).then_some(halls)
    }

    // Fallback purchases can use only what remains after the next army
    // order and one worker per independent hall still needing one.
    pub(super) fn pending_training(
        &self,
        world: &World,
        data: &UnitData,
        job: Job,
    ) -> Option<Resources> {
        let wait = job.unlock_in(world, data)?;
        if job.step.directives.parallel && self.independent_train(job) {
            let earned =
                (income::observe(world, self.race).minerals * f64::from(wait) / 22.4) as u32;
            return Some(job.linked_bill(earned).required());
        }
        let halls = self.separate_lines(job)?;
        let missing = self
            .workers_wanted
            .saturating_sub(self.workers.workers_including_orders());
        let mut reserve = Escrow::now(job.payment());
        for _ in 0..halls.min(missing) {
            reserve = reserve.then(self.workers.price(), 0, 0);
        }
        Some(reserve.required())
    }

    pub(super) fn upcoming_training(
        &self,
        world: &World,
        data: &UnitData,
        horizon: f32,
    ) -> Option<(Resources, u32)> {
        let job = self.book_order?;
        self.separate_lines(job)?;
        let wait = job.unlock_in(world, data)?;
        if wait > horizon || job.payment().supply_halves == 0 {
            return None;
        }
        let earned = (income::observe(world, self.race).minerals * f64::from(wait) / 22.4) as u32;
        Some((job.payment(), earned))
    }

    // Do not freeze both halls for the entire time it takes to save for
    // an expansion. Stop starting workers a cycle before the base is due.
    fn worker_while_saving(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        price: Resources,
    ) -> bool {
        let worker = self.workers.price();
        if self.race == WorkerRace::Zerg
            || self.prefer_army
            || self.workers.workers_including_orders() >= self.workers_wanted
            || self.workers.open_slots().next().is_none()
            || bank.supply_halves <= worker.supply_halves
            || bank.minerals < worker.minerals
        {
            return false;
        }
        let Some(unit) = data.units.get(&self.race.worker_type()) else {
            return false;
        };
        let mining = income::observe(world, self.race);
        let receipts = (mining.minerals * f64::from(unit.build_loops) / 22.4) as u32;
        mining.ready_bases > 1
            && receipts > 0
            && base_out_of_reach(bank.minerals, worker.minerals, receipts, price.minerals)
    }

    // A paid foundation can leave room for workers before the next job
    // unlocks. Respect the next explicit supply target and any hall morph.
    pub(super) fn worker_window(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        job: Job,
    ) -> Option<Choice<'_>> {
        let wait = job.unlock_in(world, data)?;
        let worker = self.workers.price();
        let rate = income::observe(world, self.race);
        let earned = (rate.minerals * f64::from(wait) / 22.4) as u32;
        let schedule = Escrow::default().then(job.payment(), earned, 0);
        if self.separate_lines(job).is_some()
            && self.workers.workers_including_orders() < self.workers_wanted
        {
            self.workers.open_slots().next()?;
            return Some(if schedule.permits(bank, worker) {
                Choice::Worker(&self.workers, self.workers_wanted)
            } else {
                Choice::Save
            });
        }
        let index = job
            .following
            .iter()
            .position(|s| s.trigger.kind == TriggerKind::Supply)?;
        let (before, next) = job.following.split_at(index);
        let demand = f64::from(world.food_used)
            + f64::from(job.payment().supply_halves + worker.supply_halves) / 2.;
        if matches!(job.step.producer_slot.as_str(), "larva" | "townhall") {
            return None;
        }
        let hall = before.iter().any(|s| s.producer_slot == "townhall");
        if demand > next[0].trigger.threshold
            || hall && data.units.get(&self.race.worker_type())?.build_loops > wait
        {
            return hall.then_some(Choice::Save);
        }
        let schedule = job.linked_bill(earned);
        if self.workers.open_slots().next().is_some() && schedule.permits(bank, worker) {
            return Some(Choice::Worker(
                &self.workers,
                self.workers.workers_including_orders() + 1,
            ));
        }
        None
    }

    // Include book producers and sites before the ledger snapshots slots.
    pub(in super::super) fn prepare_book_sites(
        &mut self,
        opening: &mut Opening,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
    ) -> Result<(), Box<dyn Error>> {
        // Prepare one worker for the first expansion while another
        // producer is training. Never let this displace a book building.
        // Later expansions already have their workers in the target.
        if self
            .book_order
            .is_some_and(|job| self.independent_train(job))
            && self
                .natural
                .as_ref()
                .is_some_and(|b| b.completed_count() == 1)
            && worker_due(world, data, self.race)
        {
            self.workers_wanted += 1;
        }
        if opening.release.is_some() {
            return opening.goals.prepare(self, game, world, data);
        }
        let Some(job) = self.book_order.filter(|j| j.triggered && j.ready) else {
            return Ok(());
        };
        if job.step.kind == StepKind::Research
            && let Some(id) = symbols::research(&job.step.target_sym)
        {
            use super::super::research::{Goal, Site};
            let facility = match job.step.producer_slot.as_str() {
                "cybernetics-core" => Site::Structure(OpeningBuilding::CyberneticsCore),
                "twilight-council" => Site::Structure(OpeningBuilding::TwilightCouncil),
                "barracks-techlab" => Site::BarracksLab,
                "factory-techlab" => Site::FactoryLab,
                "starport-techlab" => Site::StarportLab,
                "spawning-pool" => Site::Structure(OpeningBuilding::SpawningPool),
                "evolution-chamber" => Site::Structure(OpeningBuilding::EvolutionChamber),
                "baneling-nest" => Site::Structure(OpeningBuilding::BanelingNest),
                "roach-warren" => Site::Structure(OpeningBuilding::RoachWarren),
                "hatchery" | "lair" | "hive" | "townhall" => Site::ZergHall,
                "engineering-bay" => Site::Structure(OpeningBuilding::EngineeringBay),
                "forge" => Site::Structure(OpeningBuilding::Forge),
                _ => return Ok(()),
            };
            let upgrade = match opening.research {
                Some(u) if u.id == id => u,
                _ => *opening.research.insert(game.upgrade(id)?),
            };
            let goal = Goal { facility, upgrade };
            if let Some(slot) = goal.slot(world)
                && Some(upgrade.ability) == symbols::command(&job.step.target_sym)
            {
                self.mobility = Some(Step::Study(goal, slot));
            }
        }
        if let Some(plan) = job.product(world, data, self.race)
            && (job.step.kind != StepKind::Addon || plan.open_slots().next().is_some())
        {
            self.book_product = if job.step.kind == StepKind::Addon {
                self.available_lab_for(game, world, &plan)?
            } else {
                Some(plan)
            };
        }
        if job.step.kind == StepKind::Build
            && let Some(kind) = job.building()
        {
            self.book_site =
                ProductionBuilding::observe_batch(world, data, kind, job.step.target_count)
                    .map(|plan| (kind, plan));
        }
        if job.step.kind == StepKind::Expand && job.step.target_count > 2 && self.natural.is_some()
        {
            self.natural = ProductionBuilding::observe_goal(
                world,
                data,
                OpeningBuilding::expansion(self.race),
                job.step.target_count,
            );
        }
        if job.step.target_count > 1
            && self
                .gas
                .as_ref()
                .is_some_and(|g| Some(g.ability()) == symbols::command(&job.step.target_sym))
        {
            self.gas = Some(
                GasProduction::observe_goal(
                    world,
                    data,
                    self.race,
                    job.step.target_count,
                    |site| !structures.under_fire(data, site),
                )
                .ok_or("missing book gas data")?,
            );
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub(in super::super) fn prepare_warps(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
        map: &mothman::world::MapInfo,
        focus: Option<(f32, f32)>,
        recent_warps: &[(u32, (f32, f32))],
        cooldown_until: &mut u32,
    ) -> Result<(), Box<dyn Error>> {
        let starved = mothman::local::warp::prepare_with_map_status(
            game,
            world,
            data,
            structures,
            Some(map),
            focus,
            recent_warps,
            cooldown_until,
            std::iter::once(&mut self.combat)
                .chain(&mut self.advanced)
                .chain(self.comp_unit.as_mut().map(|p| &mut p.unit))
                .chain(
                    self.soft_candidates
                        .iter_mut()
                        .filter_map(|c| match &mut c.action {
                            super::SoftMacroAction::Support(p) => Some(&mut p.unit),
                            super::SoftMacroAction::Unit(u) => Some(u),
                            _ => None,
                        }),
                )
                .chain(&mut self.book_product)
                .chain(&mut self.continuation),
        )?;
        self.warp_pylon_needed = starved && self.early_midgame;
        Ok(())
    }

    pub(super) fn book_purchase(
        &self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        bank: Resources,
        job: Job,
        expansion: &mut FirstBuilding,
    ) -> Result<Option<Choice<'_>>, Box<dyn Error>> {
        if self.worker_raid || self.shelter || self.threatened {
            return Ok(None);
        }
        let trigger = &job.step.trigger;
        let below =
            trigger.kind == TriggerKind::Supply && f64::from(world.food_used) < trigger.threshold;
        // Some books leave extra supply implicit. Cover an unreachable
        // milestone with one delivery before spending on more workers.
        let supply_due = (job.triggered
            && job.ready
            && symbols::command(&job.step.target_sym) == Some(self.supply.ability()))
            || (below
                && (f64::from(world.food_cap) < trigger.threshold
                    || job.needs_room(world.food_cap)))
            || advance_scheduled_supply(
                self.forecasting,
                self.race,
                world.food_used,
                world.food_cap,
                job,
                self.supply.ability(),
                self.combat.price().supply_halves,
            );
        let save = |price: Resources| {
            bank.minerals < price.minerals
                && bank.gas >= price.gas
                && income::observe(world, self.race).mineral_workers > 0
        };
        if supply_due && self.supply.can_start(1) && self.supply.open_slots().next().is_some() {
            if save(self.supply.price()) {
                return Ok(Some(Choice::Save));
            }
            let target = match self.prepared_supply {
                Some(target) => Some(target),
                None => FirstSupply::new(self.race, world.food_cap, &self.supply).target(
                    game,
                    world,
                    data,
                    self.race,
                    &self.supply,
                )?,
            };
            return Ok(target.map(|t| Choice::Supply(&self.supply, t)));
        }
        // Let a second, independent hall train through a long research
        // or production wait. Do not claim a shared larva or a morph slot.
        let worker = self.workers.price();
        if self.race != WorkerRace::Zerg
            && !supply_due
            && job.step.producer_slot != "townhall"
            && self
                .natural
                .as_ref()
                .is_some_and(|hall| hall.completed_count() > 1)
            && self.workers.workers_including_orders() < self.workers_wanted
            && self.workers.open_slots().next().is_some()
            && bank.minerals >= worker.minerals
            && bank.supply_halves >= worker.supply_halves + job.payment().supply_halves
        {
            return Ok(Some(Choice::Worker(&self.workers, self.workers_wanted)));
        }
        if below {
            if bank.supply_halves < self.workers.price().supply_halves {
                return Ok(self.supply.observed_pending().then_some(Choice::Save));
            }
            if self.workers.open_slots().next().is_some() {
                return Ok(Some(Choice::Worker(
                    &self.workers,
                    self.workers.workers_including_orders() + 1,
                )));
            }
            if self
                .workers
                .occupied_producers()
                .any(|tag| release_in(world, data, tag, self.race.worker_type()).is_some())
            {
                let wide_gap = below_wide_supply_gap(world.food_used, trigger.threshold);
                let escrow = if wide_gap {
                    Escrow::now(self.workers.price())
                } else {
                    Escrow::now(job.payment()).then(self.workers.price(), 0, 0)
                };
                let slot_free = |plan: &CombatProduction| {
                    let cost = plan.price();
                    let fits = wide_gap
                        || f64::from(world.food_used) + f64::from(cost.supply_halves) / 2.
                            <= trigger.threshold;
                    plan.prerequisites_ready()
                        && fits
                        && escrow.permits(bank, cost)
                        && plan.open_slots().next().is_some_and(|slot| {
                            world.allies.get(&slot.producer.0).is_some_and(|u| {
                                let kind = if u.kind == 133 { 62 } else { u.kind };
                                symbols::unit(kind).is_some_and(|s| s != job.step.producer_slot)
                            })
                        })
                };
                let gas_unit_waiting_minerals = |plan: &CombatProduction| {
                    let cost = plan.price();
                    let fits = wide_gap
                        || f64::from(world.food_used) + f64::from(cost.supply_halves) / 2.
                            <= trigger.threshold;
                    cost.gas > 0
                        && bank.gas >= cost.gas.max(150)
                        && income::observe(world, self.race).minerals > 0.
                        && plan.prerequisites_ready()
                        && fits
                        && bank.supply_halves >= cost.supply_halves
                        && plan.open_slots().next().is_some_and(|slot| {
                            world.allies.get(&slot.producer.0).is_some_and(|u| {
                                let kind = if u.kind == 133 { 62 } else { u.kind };
                                symbols::unit(kind).is_some_and(|s| s != job.step.producer_slot)
                            })
                        })
                };
                if let Some(plan) = self
                    .support
                    .as_ref()
                    .filter(|s| s.building.goal_already_complete())
                    .map(|s| &s.unit)
                    .filter(|p| slot_free(p))
                {
                    return Ok(Some(Choice::Army(plan)));
                }
                if let Some(plan) = self
                    .advanced
                    .as_ref()
                    .filter(|_| !self.reaper_capped)
                    .filter(|p| slot_free(p))
                {
                    return Ok(Some(Choice::Army(plan)));
                }
                // Do not let pure-mineral basic combat (Zealot/Marine) snipe minerals or a shared
                // Gateway/Barracks slot while a funded gas unit (Tank/Immortal/Stalker/Marauder)
                // is only a few seconds of mineral mining away with >= 150 gas banked (#786).
                let defer_mineral_combat = self
                    .support
                    .as_ref()
                    .filter(|s| s.building.goal_already_complete())
                    .map(|s| &s.unit)
                    .is_some_and(gas_unit_waiting_minerals)
                    || self
                        .advanced
                        .as_ref()
                        .filter(|_| !self.reaper_capped)
                        .is_some_and(gas_unit_waiting_minerals);
                if !defer_mineral_combat && slot_free(&self.combat) {
                    return Ok(Some(Choice::Army(&self.combat)));
                }
                if wide_gap && !defer_mineral_combat {
                    // Wide mid-opening supply gap: fall through to `macro_plan::reserve()` so
                    // idle tech/addons/upgrades/production keep cycling while worker escrow
                    // stays protected in `macro_plan` (#786).
                    return Ok(None);
                }
                return Ok(Some(Choice::Save));
            }
            return Ok(None);
        }
        if !job.triggered || !job.ready {
            return Ok(self.worker_window(world, data, bank, job));
        }
        let Some(ability) = symbols::command(&job.step.target_sym) else {
            return Ok(None);
        };
        if data
            .units
            .get(&ORBITAL)
            .is_some_and(|unit| unit.ability == ability)
            && self.race == WorkerRace::Terran
            && self.support.is_some()
        {
            if let Some((command, price, slots)) =
                self.orbital_purchase(world, data, bank, super::super::natural::Action::Wait)
            {
                return Ok(Some(Choice::Orbital(command, price, slots)));
            }
            // Give the existing SCV order time to finish before morphing.
            if self.workers.occupied_producers().any(|tag| {
                world
                    .allies
                    .get(&tag.0)
                    .is_some_and(|u| u.kind == COMMAND_CENTER)
                    && release_in(world, data, tag, self.race.worker_type()).is_some()
            }) {
                return Ok(Some(Choice::Save));
            }
            return Ok(None);
        }
        if data
            .units
            .get(&100)
            .is_some_and(|unit| unit.ability == ability)
            && self.race == WorkerRace::Zerg
            && let Some(roach_tech::Plan::Lair {
                ability: lair_ability,
                price,
                slot,
            }) = roach_tech::Plan::lair(self, world, data, None)
        {
            if save(price) {
                return Ok(Some(Choice::Save));
            }
            if bank.minerals >= price.minerals && bank.gas >= price.gas {
                return Ok(Some(Choice::Lair(lair_ability, price, slot)));
            }
            return Ok(None);
        }
        if let Some(Step::Study(goal, slot)) = self.mobility.as_ref()
            && goal.upgrade.ability == ability
            && goal.upgrade.gas <= bank.gas
        {
            return Ok(Some(Choice::Study(*goal, *slot)));
        }
        if let Some(gas) = &self.gas
            && gas.ability() == ability
            && gas.open_slots().next().is_some()
            && self
                .gas_receipt
                .is_none_or(|t| world.tick.saturating_sub(t) > 4)
        {
            return Ok(Some(Choice::Gas(gas)));
        }
        let natural = OpeningBuilding::expansion(self.race);
        let buildings = self
            .book_site
            .iter()
            .map(|(kind, plan)| (*kind, plan))
            .chain(self.natural.as_ref().map(|b| (natural, b)));
        for (kind, plan) in buildings {
            if plan.ability() != ability
                || !plan.prerequisites_ready()
                || !plan.needs_site()
                || plan.open_slots().next().is_none()
            {
                continue;
            }
            let price = plan.price();
            if save(price) {
                if kind == natural && self.worker_while_saving(world, data, bank, price) {
                    return Ok(Some(Choice::Worker(&self.workers, self.workers_wanted)));
                }
                return Ok(Some(Choice::Save));
            }
            if bank.gas < price.gas || bank.minerals < price.minerals {
                return Ok(None);
            }
            let site = if kind == OpeningBuilding::Bunker
                && job.step.directives.placement == mothman::books::Placement::Natural
            {
                if let Some(anchor) =
                    super::super::air_site::Plan::observe_anchor(world, data, kind, 1, 1, true)
                    && let Some(nat_site) = anchor.target(game, world, data)?
                {
                    Some(nat_site)
                } else {
                    FirstBuilding::default().find_placement(game, world, data, plan, false)?
                }
            } else {
                let mut other = FirstBuilding::default();
                let placement = if kind == natural {
                    &mut *expansion
                } else {
                    &mut other
                };
                placement.find_placement(game, world, data, plan, kind == natural)?
            };
            return Ok(site.map(|s| Choice::Building(kind, plan, s)));
        }
        for plan in std::iter::once(&self.combat)
            .chain(&self.advanced)
            .chain(&self.queen)
            .chain(&self.book_product)
            .chain(self.support.iter().map(|p| &p.unit))
        {
            if plan.ability() == ability
                && plan.prerequisites_ready()
                && plan.open_slots().next().is_some()
                && bank.supply_halves >= plan.price().supply_halves
            {
                if bank.gas >= plan.price().gas {
                    return Ok(Some(Choice::Army(plan)));
                }
                // Protect a shared producer if the gas arrives before
                // its alternative would finish. Never credit future gas.
                if self.combat.open_slots().any(|slot| {
                    plan.open_slots()
                        .any(|other| other.producer == slot.producer)
                }) && let Some(unit) = data.units.get(&self.combat.kind())
                    && f64::from(plan.price().gas - bank.gas) * 22.4
                        <= income::observe(world, self.race).gas * f64::from(unit.build_loops)
                {
                    return Ok(Some(Choice::Save));
                }
            }
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_income_forecast_protects_each_independent_slot_once() {
        let book = mothman::books::catalog()
            .lookup("PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON")
            .unwrap();
        let first = book
            .steps
            .iter()
            .position(|step| step.target_sym == "adept")
            .unwrap();
        let job = Job {
            step: &book.steps[first],
            following: &book.steps[first + 1..],
            triggered: false,
            ready: false,
        };
        assert_eq!(job.following[2].target_sym, "adept");
        assert_eq!(
            job.linked_bill(100).required(),
            Resources {
                minerals: 200,
                gas: 225,
                supply_halves: 4
            }
        );
    }

    #[test]
    fn all_followup_structures_and_techlab_units_resolve_cleanly() {
        let cat = mothman::books::catalog();
        for book in cat.followups() {
            for step in &book.steps {
                if step.kind == StepKind::Build
                    && !matches!(
                        step.target_sym.as_str(),
                        "pylon" | "supply-depot" | "assimilator" | "refinery" | "extractor"
                    )
                {
                    let job = Job {
                        step,
                        following: &[],
                        triggered: true,
                        ready: true,
                    };
                    assert!(
                        job.building().is_some(),
                        "unhandled followup structure {} in {}",
                        step.target_sym,
                        book.id
                    );
                }
            }
        }
        // Verify Tech Lab unit step (`siege-tank` / `cyclone` / `raven` / `marauder`) resolves via Job::product
        // ONLY on producers with a completed Tech Lab!
        let tvt = cat.lookup("TvT-DOUBLE-GAS-111-RAVEN-TANK").unwrap();
        let cyc_step = tvt
            .steps
            .iter()
            .find(|s| s.target_sym == "cyclone")
            .expect("TvT cyclone step");
        let job = Job {
            step: cyc_step,
            following: &[],
            triggered: true,
            ready: true,
        };
        let mut data = UnitData::default();
        data.units.insert(
            692,
            mothman::world::UnitType {
                ability: 597,
                mineral_cost: 150,
                vespene_cost: 100,
                food_required: 3.0,
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.allies.insert(
            10,
            mothman::world::Unit {
                tag: 10,
                kind: 27,
                health: 1250.0,
                progress: 1.0,
                add_on_tag: 11,
                ..Default::default()
            },
        );
        world.allies.insert(
            11,
            mothman::world::Unit {
                tag: 11,
                kind: 39, // FactoryTechLab (40 is FactoryReactor)
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let plan = job
            .product(&world, &data, WorkerRace::Terran)
            .expect("cyclone product with Factory Tech Lab");
        assert_eq!(plan.ability(), 597);
        assert_eq!(plan.open_slots().count(), 1);

        // With FactoryReactor (40) or no addon, slot count drops to 0.
        world.allies.get_mut(&11).unwrap().kind = 40;
        let plan_reactor = job
            .product(&world, &data, WorkerRace::Terran)
            .expect("cyclone plan observes zero slots with reactor");
        assert_eq!(plan_reactor.open_slots().count(), 0);
        world.allies.get_mut(&10).unwrap().add_on_tag = 0;
        let plan_bare = job
            .product(&world, &data, WorkerRace::Terran)
            .expect("cyclone plan observes zero slots without tech lab");
        assert_eq!(plan_bare.open_slots().count(), 0);
    }

    #[test]
    fn later_book_addon_protects_the_parent_while_the_current_job_waits() {
        let book = mothman::books::catalog()
            .lookup("TvZ-REAPER-FE-111-BIO-TANK")
            .unwrap();
        let reactor = book
            .steps
            .iter()
            .position(|step| step.target_sym == "factory-reactor")
            .unwrap();
        let job = Job {
            step: &book.steps[reactor - 1],
            following: &book.steps[reactor..],
            triggered: false,
            ready: false,
        };
        let factory = symbols::kind("factory").unwrap();
        assert!(!job.allows_addon(factory, symbols::command("factory-techlab").unwrap()));
        assert!(job.allows_addon(factory, symbols::command("factory-reactor").unwrap()));
        let starport = symbols::kind("starport").unwrap();
        assert!(job.allows_addon(starport, symbols::command("starport-techlab").unwrap()));
    }

    #[test]
    fn anti_cheese_playbook_is_not_released_by_pressure_flag() {
        let macro_book = mothman::books::catalog()
            .lookup("PvT-19-NEXUS-BLINK-COLOSSUS")
            .unwrap();
        let anti_book = mothman::books::catalog()
            .lookup("PvT-ANTI-1BASE-PROXY")
            .unwrap();
        let mut opening = Opening::new(Some(macro_book));
        opening.check_branch(&anti_book.id);
        let job = Job {
            step: &anti_book.steps[0],
            following: &anti_book.steps[1..],
            triggered: true,
            ready: true,
        };
        let world = World {
            tick: 2192,
            food_used: 20,
            ..World::default()
        };
        let kept = opening.observe(&world, Some(job), true);
        assert!(
            kept.is_some() && opening.release.is_none(),
            "defensive *-ANTI-* playbook must not abort on pressure: release={:?}",
            opening.release
        );

        // Once the anti-cheese playbook stalls >= 448L with >= 250m banked (or exceeds 3:20),
        // it hands off cleanly with "anti_handoff" so macro defense can spend minerals on army.
        let stalled_world = World {
            tick: 2192 + 452,
            food_used: 20,
            minerals: 320,
            ..World::default()
        };
        let released = opening.observe(&stalled_world, Some(job), true);
        assert!(released.is_none());
        assert_eq!(opening.release, Some((2192 + 452, "anti_handoff")));
    }

    #[test]
    fn w21_pvt_anti_proxy_holds_past_448l_until_cyber_core_places_shield_battery() {
        use mothman::world::Unit;
        let macro_book = mothman::books::catalog()
            .lookup("PvT-19-NEXUS-BLINK-COLOSSUS")
            .unwrap();
        let anti_book = mothman::books::catalog()
            .lookup("PvT-ANTI-1BASE-PROXY")
            .unwrap();
        let mut opening = Opening::new(Some(macro_book));
        opening.check_branch(&anti_book.id);
        let job = Job {
            step: &anti_book.steps[7], // shield-battery (milestone-ready: cybernetics-core)
            following: &anti_book.steps[8..],
            triggered: false,
            ready: false,
        };
        let mut world = World {
            tick: 2116,
            food_used: 21,
            minerals: 320,
            ..World::default()
        };
        // In-progress Cybernetics Core (72), zero Shield Batteries (1910).
        world.allies.insert(
            5,
            Unit {
                tag: 5,
                kind: 72,
                health: 550.0,
                progress: 0.5,
                ..Default::default()
            },
        );
        assert!(opening.observe(&world, Some(job), true).is_some());

        // At 2116 + 616 = 2732L (2:02, > 448L), book MUST stay active awaiting Shield Battery #1!
        world.tick = 2732;
        assert!(
            opening.observe(&world, Some(job), true).is_some() && opening.release.is_none(),
            "PvT-ANTI-1BASE-PROXY must NOT exit anti_handoff before placing Shield Battery #1"
        );

        // Once Shield Battery #1 (1910) is placed, normal stall/banked handoff resumes cleanly.
        world.allies.insert(
            6,
            Unit {
                tag: 6,
                kind: 1910,
                health: 150.0,
                progress: 0.1,
                ..Default::default()
            },
        );
        world.tick = 2740;
        assert!(opening.observe(&world, Some(job), true).is_none());
        assert_eq!(opening.release, Some((2740, "anti_handoff")));
    }

    #[test]
    fn w31_below_wide_supply_gap_preserves_tight_openings_and_unlocks_mid_opening_gaps() {
        // Tight early openings (<= 24 supply) and imminent steps (<= 3 supply away) stay locked.
        assert!(!below_wide_supply_gap(13, 14.0));
        assert!(!below_wide_supply_gap(15, 19.0));
        assert!(!below_wide_supply_gap(18, 22.0));
        assert!(!below_wide_supply_gap(20, 24.0));
        assert!(!below_wide_supply_gap(31, 34.0));
        assert!(!below_wide_supply_gap(43, 46.0));

        // Mid-opening supply gaps (> 24 threshold and >= 4 supply remaining) unlock production.
        assert!(below_wide_supply_gap(28, 34.0));
        assert!(below_wide_supply_gap(34, 44.0));
        assert!(below_wide_supply_gap(38, 46.0));
        assert!(below_wide_supply_gap(42, 50.0));
    }

    #[test]
    fn w34_protoss_scheduled_pylon_advances_before_23_23_supply_block() {
        let pylon_ab = symbols::command("pylon").unwrap();
        let ov_ab = symbols::command("overlord").unwrap();

        // PvT-19-NEXUS-BLINK-COLOSSUS: #5 @21 assimilator -> #6 @22 pylon.
        let pvt = mothman::books::catalog()
            .lookup("PvT-19-NEXUS-BLINK-COLOSSUS")
            .unwrap();
        let pvt_job = |idx: usize| Job {
            step: &pvt.steps[idx],
            following: &pvt.steps[idx + 1..],
            triggered: false,
            ready: true,
        };
        // Never advances 1st Pylon before forecasting is active.
        assert!(!advance_scheduled_supply(
            false,
            WorkerRace::Protoss,
            13,
            15,
            pvt_job(0),
            pylon_ab,
            4,
        ));
        // At 19/23 (4 free supply) on #5 @21 assimilator: still plenty of headroom -> waits.
        assert!(!advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            19,
            23,
            pvt_job(5),
            pylon_ab,
            4,
        ));
        // At 20/23 (3 free supply) on #5 @21 assimilator (next step is #6 @22 pylon): advances Pylon #2!
        assert!(advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            20,
            23,
            pvt_job(5),
            pylon_ab,
            4,
        ));
        // At 21/23 on #6 @22 pylon directly: advances Pylon #2 instead of waiting for 22/23!
        assert!(advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            21,
            23,
            pvt_job(6),
            pylon_ab,
            4,
        ));

        // PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON: #5 @21 assimilator -> #6 @21 pylon.
        let pvz = mothman::books::catalog()
            .lookup("PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON")
            .unwrap();
        let pvz_gas2 = Job {
            step: &pvz.steps[5],
            following: &pvz.steps[6..],
            triggered: false,
            ready: true,
        };
        assert!(advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            20,
            23,
            pvz_gas2,
            pylon_ab,
            4,
        ));

        // PvP-2GATE-EXPAND-BLINK-IMMORTAL: #6 @20 assimilator fires at 20 (not below),
        // then #7 @21 pylon immediately advances at 20/23!
        let pvp = mothman::books::catalog()
            .lookup("PvP-2GATE-EXPAND-BLINK-IMMORTAL")
            .unwrap();
        let pvp_gas2 = Job {
            step: &pvp.steps[6],
            following: &pvp.steps[7..],
            triggered: true,
            ready: true,
        };
        assert!(!advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            20,
            23,
            pvp_gas2,
            pylon_ab,
            4,
        ));
        let pvp_pylon2 = Job {
            step: &pvp.steps[7],
            following: &pvp.steps[8..],
            triggered: false,
            ready: true,
        };
        assert!(advance_scheduled_supply(
            true,
            WorkerRace::Protoss,
            20,
            23,
            pvp_pylon2,
            pylon_ab,
            4,
        ));

        // Zerg #4 @19 overlord at 18/22 (4 free supply) is untouched.
        let zvt = mothman::books::catalog()
            .lookup("ZvT-16-HATCH-MACRO")
            .unwrap();
        let zvt_ov3 = Job {
            step: &zvt.steps[4],
            following: &zvt.steps[5..],
            triggered: false,
            ready: true,
        };
        assert!(!advance_scheduled_supply(
            true,
            WorkerRace::Zerg,
            18,
            22,
            zvt_ov3,
            ov_ab,
            2,
        ));
    }
}
