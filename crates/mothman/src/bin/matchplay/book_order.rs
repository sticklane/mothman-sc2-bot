//! Apply the book's next milestone to observed production slots in a local trial.
//! All purchases still pass through the same ledger, scheduler and receipts.
use super::*;
use mothman::books::{Step as Instruction, StepKind, TriggerKind, symbols};

#[derive(Clone, Copy)]
pub(in super::super) struct Job {
    pub step: &'static Instruction,
    pub following: Option<&'static Instruction>,
    pub triggered: bool,
    pub ready: bool,
}

impl Job {
    // Supply, gas and expansions use their own placement searches.
    pub(super) fn building(self) -> Option<OpeningBuilding> {
        use OpeningBuilding::*;
        let kind = symbols::kind(&self.step.target_sym)?;
        [
            Barracks,
            Factory,
            Starport,
            EngineeringBay,
            Gateway,
            Forge,
            Stargate,
            RoboticsFacility,
            RoboticsBay,
            TwilightCouncil,
            CyberneticsCore,
            ShieldBattery,
            EvolutionChamber,
            BanelingNest,
            RoachWarren,
            SpawningPool,
        ]
        .into_iter()
        .find(|building| building.kind() == kind)
    }

    // Use the book's own recipe for ordinary production. Larva, town
    // halls and units needing an attached add-on have dedicated checks.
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
            || step
                .prereqs
                .iter()
                .any(|p| p.ends_with("-techlab") || p.ends_with("-reactor"))
        {
            return None;
        }
        let kind = symbols::kind(&step.target_sym)?;
        let producer = symbols::kind(&step.producer_slot)?;
        let plan = CombatProduction::observe_unit(world, data, kind, producer, race)?;
        (plan.ability() == symbols::command(&step.target_sym)?).then_some(plan)
    }

    // Reserve room for the next purchase and its immediate successor.
    // An explicit provider still has its own place in the sequence.
    pub(super) fn needs_room(self, cap: u32) -> bool {
        std::iter::once(self.step)
            .chain(self.following)
            .take_while(|s| s.tech.supply_provided == 0.)
            .any(|s| {
                s.trigger.kind == TriggerKind::Supply
                    && s.trigger.threshold + s.tech.supply_cost >= f64::from(cap)
            })
    }
}

pub(in super::super) struct Opening {
    through: f64,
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
            research: None,
            release: None,
        }
    }

    pub fn observe(&mut self, world: &World, job: Option<Job>, danger: bool) -> Option<Job> {
        if self.release.is_none() {
            if danger {
                self.release = Some((world.tick, "pressure"));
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
    // Include book producers and sites before the ledger snapshots slots.
    pub(in super::super) fn prepare_book_sites(
        &mut self,
        opening: &mut Opening,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
    ) -> Result<(), Box<dyn Error>> {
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
                "spawning-pool" => Site::Structure(OpeningBuilding::SpawningPool),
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
            && plan.open_slots().next().is_some()
        {
            self.book_product = if job.step.kind == StepKind::Addon {
                mothman::local::building::available_lab(game, world, plan)?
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
                    || job.needs_room(world.food_cap)));
        let save = |price: Resources| {
            bank.minerals < price.minerals
                && bank.gas >= price.gas
                && income::observe(world, self.race).mineral_workers > 0
        };
        if supply_due && self.supply.can_start(1) && self.supply.open_slots().next().is_some() {
            if save(self.supply.price()) {
                return Ok(Some(Choice::Save));
            }
            let target = FirstSupply::new(self.race, world.food_cap, &self.supply).target(
                game,
                world,
                data,
                self.race,
                &self.supply,
            )?;
            return Ok(target.map(|t| Choice::Supply(&self.supply, t)));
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
                return Ok(Some(Choice::Save));
            }
            return Ok(None);
        }
        if !job.triggered || !job.ready {
            return Ok(None);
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
                return Ok(Some(Choice::Save));
            }
            if bank.gas < price.gas || bank.minerals < price.minerals {
                return Ok(None);
            }
            let mut other = FirstBuilding::default();
            let placement = if kind == natural {
                &mut *expansion
            } else {
                &mut other
            };
            let site = placement.find_placement(game, world, data, plan, kind == natural)?;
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
