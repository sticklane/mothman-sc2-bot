//! Deterministic native opening milestones. This owns the drill objectives,
//! while legality, prices and reservations belong to economy.
use super::{
    army::FirstArmy,
    building::FirstBuilding,
    mining::Mining,
    production::{Admission, FirstSupply, PurchasePlan},
};
use mothman::{
    economy::*,
    transport::game::LocalGame,
    world::{UnitData, World},
};
use std::collections::BTreeSet;
use std::error::Error;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum Goal {
    #[default]
    Worker,
    Supply,
    Production,
    Army,
    SecondArmy,
}

impl Goal {
    pub fn limit(self) -> u32 {
        match self {
            Self::Worker => 560,
            Self::Supply => 1800,
            Self::Production | Self::Army => 4000,
            Self::SecondArmy => 6000,
        }
    }
}

// Preserve the first cycle's evidence as its orders leave the active plan.
pub struct Checkpoint {
    pub tick: u32,
    pub workers: u32,
    pub orders: u32,
    pub food_cap: u32,
    pub food_used: u32,
    pub demand_halves: u32,
    pub supply: FirstSupply,
    pub army: FirstArmy,
    pub worker_accepted: Option<u32>,
    worker_tags: BTreeSet<u64>,
    pub worker_losses: u32,
    pub worker_receipts: Vec<(u32, u32)>,
}

fn workers(world: &World, worker: u32) -> impl Iterator<Item = u64> + '_ {
    world
        .allies
        .values()
        .filter(move |u| {
            u.kind == worker
                && u.progress >= 1.
                && u.health > 0.
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
        })
        .map(|u| u.tag)
}

impl Checkpoint {
    pub fn new_worker(&self, world: &World, worker: u32) -> Result<u64, &'static str> {
        let mut new = workers(world, worker).filter(|tag| !self.worker_tags.contains(tag));
        let tag = new.next().ok_or("missing new worker")?;
        if self.worker_accepted.is_none() || new.next().is_some() {
            return Err("worker batch does not match the admitted order");
        }
        Ok(tag)
    }
}

pub struct BuildOrder {
    race: WorkerRace,
    goal: Goal,
    queen_enabled: bool,
    pending_queen_allowed: bool,
    queen_pending: bool,
    pool_first: bool,
    start: u32,
    target: u32,
    forecast_supply: bool,
    early_supply: Option<FirstSupply>,
    pub checkpoint: Option<Checkpoint>,
    pub supply: Option<FirstSupply>,
    pub first: Option<FirstBuilding>,
    pub pool: Option<FirstBuilding>,
    pub army: Option<FirstArmy>,
    pub queen: Option<FirstArmy>,
    pub reinforcements: Vec<FirstArmy>,
    pub mining: Mining,
    pub workers_accepted: u32,
    pub issued: Option<u32>,
}

pub struct Frame {
    pub(super) workers: WorkerProduction,
    supply: Option<SupplyProduction>,
    buildings: Vec<(OpeningBuilding, ProductionBuilding)>,
    pub(super) army: Option<CombatProduction>,
    queen: Option<CombatProduction>,
}

impl Frame {
    pub fn ledger(&self, world: &World) -> ResourceLedger {
        ResourceLedger::new(
            Resources::opening_bank(world, self.army.as_ref()),
            self.workers
                .open_slots()
                .chain(self.supply.iter().flat_map(SupplyProduction::open_slots))
                .chain(self.buildings.iter().flat_map(|(_, b)| b.open_slots()))
                .chain(
                    self.army
                        .iter()
                        .chain(&self.queen)
                        .flat_map(CombatProduction::open_slots),
                ),
            self.workers.occupied_producers().chain(
                self.army
                    .iter()
                    .chain(&self.queen)
                    .flat_map(CombatProduction::occupied_producers),
            ),
            [],
        )
    }
}

/// Confirmed casualties and consumed builders have already been removed
/// from expected. Do not order a replacement for a delayed observation.
pub fn request_workers(expected: u32, observed: u32, target: u32) -> bool {
    observed >= expected && observed < target
}

fn forecast_demand(remaining_workers: u32, worker: u32, batch: u32) -> Option<u32> {
    remaining_workers
        .checked_add(1)?
        .checked_mul(worker)?
        .checked_add(batch)
}

impl BuildOrder {
    pub fn new(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        start: u32,
        goal: Goal,
        forecast_supply: bool,
    ) -> Result<Self, &'static str> {
        let supply = if goal >= Goal::Supply {
            let current =
                SupplyProduction::observe(world, data, race).ok_or("missing supply data")?;
            Some(FirstSupply::new(race, world.food_cap, &current))
        } else {
            None
        };
        let army = if goal >= Goal::Army {
            Some(FirstArmy::new(
                &CombatProduction::observe(world, data, race).ok_or("missing army data")?,
            )?)
        } else {
            None
        };
        // Keep room below the first increased cap for the combat order.
        let target = match &supply {
            None => start + 1,
            Some(s) if goal == Goal::Supply => s.start_cap + 1,
            Some(s) => (s.start_cap + s.capacity)
                .checked_sub(army.as_ref().map_or(0, |a| a.supply_halves.div_ceil(2)))
                .ok_or("invalid combat supply")?,
        };
        Ok(Self {
            race,
            goal,
            queen_enabled: false,
            pending_queen_allowed: false,
            queen_pending: false,
            pool_first: false,
            start,
            target,
            forecast_supply,
            early_supply: None,
            checkpoint: None,
            supply,
            army,
            queen: None,
            reinforcements: Vec::new(),
            first: (goal >= Goal::Production).then(FirstBuilding::default),
            pool: (goal >= Goal::Army && race == WorkerRace::Zerg).then(FirstBuilding::default),
            mining: Mining::default(),
            workers_accepted: 0,
            issued: None,
        })
    }

    pub fn enable_queen(&mut self) -> Result<(), &'static str> {
        if self.race != WorkerRace::Zerg
            || self.goal != Goal::SecondArmy
            || self.issued.is_some()
            || self.checkpoint.is_some()
        {
            return Err("Queen requires a fresh Zerg second army opening");
        }
        self.queen_enabled = true;
        Ok(())
    }

    pub fn allow_pending_queen(&mut self) -> Result<(), &'static str> {
        if !self.queen_enabled || self.checkpoint.is_some() {
            return Err("pending Queen start requires a Queen opening without a checkpoint");
        }
        self.pending_queen_allowed = true;
        Ok(())
    }

    pub fn pool_before_hatch(&mut self) -> Result<(), &'static str> {
        if !self.pending_queen_allowed
            || self.issued.is_some()
            || self
                .first
                .as_ref()
                .is_some_and(|hatch| hatch.accepted.is_some())
            || self
                .pool
                .as_ref()
                .is_some_and(|pool| pool.accepted.is_some())
            || self.checkpoint.is_some()
        {
            return Err("Pool-first requires a fresh pending-Queen opening");
        }
        self.pool_first = true;
        Ok(())
    }

    fn building_trigger(&self, kind: OpeningBuilding, default: u32) -> Option<u32> {
        if kind == OpeningBuilding::SpawningPool {
            if self.pool_first {
                let supply = self.supply.as_ref()?;
                return supply.accepted.map(|_| supply.start_cap);
            }
            self.first.as_ref()?.started?;
        } else if self.pool_first {
            self.pool.as_ref()?.started?;
        }
        Some(default)
    }

    fn queen_ready_for_checkpoint(&self) -> bool {
        !self.queen_enabled
            || self.queen.as_ref().is_some_and(|queen| {
                queen.accepted.is_some()
                    && (queen.completed.is_some()
                        || (self.pending_queen_allowed && self.queen_pending))
            })
    }

    fn observe_queen(
        &mut self,
        world: &World,
        data: &UnitData,
    ) -> Result<Option<CombatProduction>, &'static str> {
        if !self.queen_enabled || self.queen.as_ref().is_some_and(|q| q.completed.is_some()) {
            return Ok(None);
        }
        let current = CombatProduction::observe_queen(world, data).ok_or("missing Queen data")?;
        if self.queen.is_none() {
            let queen = FirstArmy::queen(&current)?;
            let supply = self.supply.as_ref().ok_or("missing supply state")?;
            let ling_supply = self
                .army
                .as_ref()
                .ok_or("missing first army")?
                .supply_halves;
            let guard_supply = ling_supply
                .checked_add(queen.supply_halves)
                .ok_or("invalid Queen supply")?;
            let cap = supply
                .start_cap
                .checked_add(supply.capacity)
                .ok_or("invalid opening supply")?;
            let max_workers = cap
                .checked_sub(guard_supply.div_ceil(2))
                .ok_or("invalid Queen supply")?;
            self.target = self.target.min(max_workers);
            self.queen = Some(queen);
        }
        self.queen
            .as_mut()
            .expect("initialized Queen state")
            .observe(&current, world.tick)?;
        self.queen_pending = current.observed_pending();
        Ok(Some(current))
    }

    pub fn begin_next(
        &mut self,
        frame: &Frame,
        world: &World,
        worker: u32,
    ) -> Result<(), &'static str> {
        let tags: BTreeSet<_> = workers(world, worker).collect();
        if self.checkpoint.is_some()
            || !self.finished(tags.len() as u32)
            || frame.workers.workers_including_orders() != self.target
        {
            return Err("second batch requires a settled opening");
        }
        let army = FirstArmy::next(frame.army.as_ref().ok_or("missing army data")?)?;
        let demand_halves = army
            .supply_halves
            .checked_add(frame.workers.price().supply_halves)
            .ok_or("invalid demand")?;
        let provider = frame.supply.as_ref().ok_or("missing supply data")?;
        // Carry the paid order across the checkpoint, including a builder
        // still walking to the foundation. Never buy the same supply twice.
        let next = match self.early_supply.take().filter(|s| s.accepted.is_some()) {
            Some(state) => Some(state),
            None if provider.observed_pending() => return Err("unexpected pending supply"),
            None => FirstSupply::for_demand(
                self.race,
                world,
                provider,
                Resources::opening_bank(world, frame.army.as_ref()),
                demand_halves,
            ),
        };
        self.checkpoint = Some(Checkpoint {
            tick: world.tick,
            workers: self.target,
            orders: self.workers_accepted,
            food_cap: world.food_cap,
            food_used: world.food_used,
            demand_halves,
            army: self.army.replace(army).ok_or("missing first army")?,
            supply: std::mem::replace(&mut self.supply, next).ok_or("missing first supply")?,
            worker_accepted: None,
            worker_tags: tags,
            worker_losses: 0,
            worker_receipts: Vec::new(),
        });
        self.target += 1;
        Ok(())
    }

    /// Arm another combat train after the current batch has fully completed.
    /// Use the frame from the current observation before making reservations.
    pub fn reinforce(&mut self, frame: &Frame) -> Result<bool, &'static str> {
        if self.checkpoint.is_none() || self.supply.as_ref().is_some_and(|s| !s.finished()) {
            return Ok(false);
        }
        let prior = self.active_army().ok_or("missing prior army batch")?;
        let plan = frame.army.as_ref().ok_or("missing reinforcement data")?;
        let Some(reinforcement) = FirstArmy::reinforcement(plan, prior)? else {
            return Ok(false);
        };
        self.reinforcements.push(reinforcement);
        Ok(true)
    }

    fn active_army(&self) -> Option<&FirstArmy> {
        self.reinforcements.last().or(self.army.as_ref())
    }

    fn active_army_mut(&mut self) -> Option<&mut FirstArmy> {
        self.reinforcements.last_mut().or(self.army.as_mut())
    }

    pub fn consumed(&self) -> u32 {
        if self.race != WorkerRace::Zerg {
            return 0;
        }
        self.first
            .iter()
            .chain(&self.pool)
            .filter(|b| b.started.is_some())
            .count() as u32
    }

    fn expected_workers(&self) -> u32 {
        // A confirmed casualty reopens one production slot. A missing
        // worker, including one in transit, still counts toward demand.
        self.start + self.workers_accepted
            - self.consumed()
            - self.checkpoint.as_ref().map_or(0, |c| c.worker_losses)
    }

    pub fn finished(&self, workers: u32) -> bool {
        workers == self.target
            && self.expected_workers() == self.target
            && self.issued.is_some()
            && self.supply.as_ref().is_none_or(FirstSupply::finished)
            && self
                .first
                .as_ref()
                .is_none_or(|b| b.settled(self.pool_first))
            && self.pool.as_ref().is_none_or(|b| b.settled(false))
            && self.army.as_ref().is_none_or(|a| a.completed.is_some())
            && self.queen_ready_for_checkpoint()
    }

    /// Settled purchases, independent of the command budget and mining orders.
    pub fn production_orders(&self) -> u32 {
        self.workers_accepted
            + 2 * u32::from(self.checkpoint.is_some())
            + u32::from(self.supply.as_ref().is_some_and(|s| s.accepted.is_some()))
            + u32::from(self.first.is_some())
            + u32::from(self.pool.is_some())
            + u32::from(self.army.as_ref().is_some_and(|a| a.accepted.is_some()))
            + u32::from(self.queen.as_ref().is_some_and(|a| a.accepted.is_some()))
            + self
                .reinforcements
                .iter()
                .filter(|a| a.accepted.is_some())
                .count() as u32
    }

    pub fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        worker: u32,
    ) -> Result<Frame, &'static str> {
        FirstArmy::expire_unaccepted(&mut self.reinforcements);
        let race = self.race;
        let workers =
            WorkerProduction::observe(world, data, race, WorkerObservation::default(), |_| 0)
                .ok_or("missing worker data")?;
        let supply = if let Some(state) = &mut self.supply {
            let current =
                SupplyProduction::observe(world, data, race).ok_or("missing supply data")?;
            state.observe(world, current.ability());
            self.mining.holds_builder = state.builder_busy(race);
            Some(current)
        } else {
            None
        };
        let mut buildings = vec![];
        let mut opening_buildings = [
            (OpeningBuilding::first(race), &mut self.first),
            (OpeningBuilding::SpawningPool, &mut self.pool),
        ];
        if self.pool_first {
            opening_buildings.swap(0, 1);
        }
        for (kind, slot) in opening_buildings {
            if let Some(state) = slot {
                let current = ProductionBuilding::observe(world, data, kind)
                    .ok_or("missing building data")?;
                state.observe(world, &current)?;
                if state.accepted.is_some() && self.checkpoint.is_none() {
                    self.mining.holds_builder = match race {
                        WorkerRace::Terran => state.completed.is_none(),
                        WorkerRace::Protoss | WorkerRace::Zerg => state.started.is_none(),
                    };
                }
                buildings.push((kind, current));
            }
        }
        if let (Some(early), Some(current)) = (&mut self.early_supply, &supply) {
            early.observe(world, current.ability());
            self.mining.holds_builder |= early.builder_busy(race);
        }
        if supply.is_some() || self.checkpoint.is_some() {
            self.mining.observe(world, worker);
        }
        let army = if let Some(state) = self.active_army_mut() {
            let current =
                CombatProduction::observe(world, data, race).ok_or("missing combat data")?;
            state.observe(&current, world.tick)?;
            Some(current)
        } else {
            None
        };
        let queen = self.observe_queen(world, data)?;
        Ok(Frame {
            workers,
            supply,
            buildings,
            army,
            queen,
        })
    }

    // The first combat order and queued workers already consume supply
    // when observed. Forecast the remaining growth and one more batch.
    fn forecast(&self, frame: &Frame, world: &World) -> Option<FirstSupply> {
        if !self.forecast_supply
            || self.checkpoint.is_some()
            || !self.supply.as_ref()?.finished()
            || self
                .first
                .iter()
                .chain(&self.pool)
                .any(|b| b.completed.is_none())
        {
            return None;
        }
        let army = frame.army.as_ref()?;
        let supply = frame.supply.as_ref()?;
        if self.army.as_ref()?.accepted.is_none()
            || !(army.observed_pending() || army.completed_units() > 0)
            || supply.observed_pending()
            || frame
                .queen
                .as_ref()
                .is_some_and(|queen| !queen.observed_pending() && queen.completed_units() == 0)
        {
            return None;
        }
        let worker = frame.workers.price();
        let left = self
            .target
            .saturating_sub(frame.workers.workers_including_orders());
        let demand = forecast_demand(left, worker.supply_halves, army.price().supply_halves)?;
        // This early purchase must leave enough for the next worker.
        if left > 0
            && (world.minerals.saturating_sub(supply.price().minerals) < worker.minerals
                || world.vespene.saturating_sub(supply.price().gas) < worker.gas)
        {
            return None;
        }
        FirstSupply::for_demand(
            self.race,
            world,
            supply,
            Resources::opening_bank(world, Some(army)),
            demand,
        )
    }

    pub fn reserve<'a>(
        &mut self,
        frame: &Frame,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        ledger: &'a mut ResourceLedger,
    ) -> Result<Option<PurchasePlan<'a>>, Box<dyn Error>> {
        if self
            .early_supply
            .as_ref()
            .is_none_or(|s| s.accepted.is_none())
        {
            self.early_supply = self.forecast(frame, world);
        }
        if let Some(state) = self
            .early_supply
            .as_mut()
            .or(self.supply.as_mut())
            .filter(|s| s.due(world))
        {
            let provider = frame.supply.as_ref().ok_or("missing provider")?;
            let cost = provider.price();
            if world.minerals < cost.minerals
                || world.vespene < cost.gas
                || provider.observed_pending()
            {
                return Ok(None);
            }
            return Ok(state
                .target(game, world, data, self.race, provider)?
                .and_then(|target| provider.reserve(ledger, target))
                .map(PurchasePlan::Supply));
        }
        for &(kind, ref current) in &frame.buildings {
            let Some(trigger_supply) = self.building_trigger(kind, current.trigger_supply()) else {
                continue;
            };
            let state = if kind == OpeningBuilding::SpawningPool {
                &mut self.pool
            } else {
                &mut self.first
            }
            .as_mut()
            .ok_or("missing building step")?;
            if state.accepted.is_none() && world.food_used >= trigger_supply {
                return Ok(state
                    .reserve(game, world, data, current, trigger_supply, ledger)?
                    .map(|r| PurchasePlan::Building(kind, r)));
            }
        }
        if let Some(plan) = &frame.queen
            && self.queen.as_ref().is_some_and(|a| a.accepted.is_none())
            && plan.prerequisites_ready()
            && !plan.observed_pending()
            && plan.open_slots().next().is_some()
            && plan.price().supply_halves <= ledger.available().supply_halves
        {
            // Save for the Queen only while she has a usable lane and supply.
            // Once accepted, the independent Larva lane may train the Lings.
            return Ok(plan.reserve(ledger).map(PurchasePlan::Army));
        }
        if let Some(plan) = &frame.army
            && plan.prerequisites_ready()
            && self.active_army().is_some_and(|a| a.accepted.is_none())
        {
            if self.checkpoint.is_none() {
                return Ok(plan.reserve(ledger).map(PurchasePlan::Army));
            }
            if self.reinforcements.is_empty()
                || !ledger
                    .preview(Purchase {
                        price: plan.price(),
                        count: 1,
                        candidates: &plan.open_slots().collect::<Vec<_>>(),
                        claim: Claim::Producer,
                        upgrade: None,
                    })
                    .is_empty()
            {
                return Ok(plan.reserve_next(ledger).map(PurchasePlan::Army));
            }
        }
        Ok(frame
            .workers
            .reserve_workers(ledger, self.worker_plan(frame))
            .map(PurchasePlan::Workers))
    }

    pub fn worker_plan(&self, frame: &Frame) -> WorkerPlan {
        WorkerPlan {
            target: self.target,
            priority: if request_workers(
                self.expected_workers(),
                frame.workers.workers_including_orders(),
                self.target,
            ) {
                WorkerPriority::Normal
            } else {
                WorkerPriority::Paused
            },
            home_under_attack: false,
            below_army_safety_floor: false,
            keep_available: Resources::default(),
            preserve_bare_command_centers: false,
        }
    }

    pub fn settle(
        &mut self,
        purchase: PurchasePlan<'_>,
        slots: &[ProductionSlot],
        tick: u32,
    ) -> Result<(), &'static str> {
        let Some(admission) = purchase.settle(slots)? else {
            return Ok(());
        };
        match admission {
            Admission::Research(_) => return Err("unexpected research in mineral opening"),
            Admission::Morph(..) => return Err("unexpected hall morph in mineral opening"),
            Admission::Gas { .. } => return Err("unexpected gas order in mineral opening"),
            Admission::Workers(count) => {
                if let Some(ref mut checkpoint) = self.checkpoint {
                    let already = self.workers_accepted - checkpoint.orders;
                    if count == 0 || already + count > 1 + checkpoint.worker_losses {
                        return Err("worker orders exceed growth and confirmed losses");
                    }
                    checkpoint.worker_accepted.get_or_insert(tick);
                    checkpoint.worker_receipts.push((tick, count));
                }
                self.workers_accepted += count;
                self.issued.get_or_insert(tick);
            }
            Admission::Supply(producer) => {
                if self.race != WorkerRace::Zerg {
                    self.mining.builder = Some(producer.0);
                    self.mining.builder_resumed = None;
                }
                self.early_supply
                    .as_mut()
                    .or(self.supply.as_mut())
                    .ok_or("missing supply state")?
                    .record(SupplyEvent::AcceptedOrder, tick);
            }
            Admission::Building(kind) => {
                let state = if kind == OpeningBuilding::SpawningPool {
                    &mut self.pool
                } else {
                    &mut self.first
                }
                .as_mut()
                .ok_or("missing building state")?;
                state.accepted = Some(tick);
                self.mining.builder = state.builder;
                self.mining.builder_resumed = None;
                self.mining.holds_builder = true;
            }
            Admission::Army { producer, kind } => {
                let state = if self.queen.as_ref().is_some_and(|a| a.kind == kind) {
                    self.queen.as_mut()
                } else {
                    self.active_army_mut().filter(|a| a.kind == kind)
                }
                .ok_or("missing army state")?;
                state.accept(producer, tick)?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forecast_includes_unordered_growth_and_the_next_batch_once() {
        assert_eq!(forecast_demand(0, 2, 4), Some(6));
        assert_eq!(forecast_demand(3, 2, 2), Some(10));
        assert_eq!(forecast_demand(u32::MAX, 2, 2), None);
    }

    #[test]
    fn queen_uses_the_hall_and_keeps_ling_receipts_independent() {
        use mothman::world::{Order, Unit, UnitType};

        let unit = |tag, kind| Unit {
            tag,
            kind,
            progress: 1.0,
            health: 40.0,
            ..Unit::default()
        };
        let mut world = World {
            food_cap: 14,
            food_used: 12,
            minerals: 200,
            allies: [(1, unit(1, 86)), (2, unit(2, 89)), (3, unit(3, 151))].into(),
            ..World::default()
        };
        let data = UnitData {
            units: [
                (104, 1342, 50, 1., 0.),
                (105, 1343, 25, 0.5, 0.),
                (106, 1344, 100, 0., 8.),
                (126, 1632, 150, 2., 0.),
            ]
            .into_iter()
            .map(
                |(kind, ability, mineral_cost, food_required, food_provided)| {
                    (
                        kind,
                        UnitType {
                            ability,
                            mineral_cost,
                            food_required,
                            food_provided,
                            ..UnitType::default()
                        },
                    )
                },
            )
            .collect(),
            ..UnitData::default()
        };
        let mut build =
            BuildOrder::new(&world, &data, WorkerRace::Zerg, 12, Goal::SecondArmy, false).unwrap();
        assert_eq!(build.target, 21);
        assert!(build.observe_queen(&world, &data).unwrap().is_none());
        assert!(build.allow_pending_queen().is_err());
        assert!(build.pool_before_hatch().is_err());
        build.enable_queen().unwrap();
        assert!(build.pool_before_hatch().is_err());
        build.allow_pending_queen().unwrap();
        build.pool_before_hatch().unwrap();
        let pool_kind = OpeningBuilding::SpawningPool;
        let hatch_kind = OpeningBuilding::Hatchery;
        assert_eq!(
            build.building_trigger(pool_kind, pool_kind.trigger_supply()),
            None
        );
        build
            .supply
            .as_mut()
            .unwrap()
            .record(SupplyEvent::AcceptedOrder, 20);
        assert_eq!(
            build.building_trigger(pool_kind, pool_kind.trigger_supply()),
            Some(14)
        );
        assert_eq!(
            build.building_trigger(hatch_kind, hatch_kind.trigger_supply()),
            None
        );
        build.pool.as_mut().unwrap().accepted = Some(84);
        assert_eq!(
            build.building_trigger(hatch_kind, hatch_kind.trigger_supply()),
            None
        );
        build.pool.as_mut().unwrap().started = Some(88);
        assert_eq!(
            build.building_trigger(hatch_kind, hatch_kind.trigger_supply()),
            Some(16)
        );
        assert!(!build.queen_ready_for_checkpoint());
        let queen = build.observe_queen(&world, &data).unwrap().unwrap();
        assert_eq!(build.target, 19);
        let army = CombatProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
        world.food_cap = 22;
        let frame = Frame {
            workers: WorkerProduction::observe(
                &world,
                &data,
                WorkerRace::Zerg,
                WorkerObservation::default(),
                |_| 0,
            )
            .unwrap(),
            supply: None,
            buildings: Vec::new(),
            army: Some(army),
            queen: Some(queen),
        };
        let mut ledger = frame.ledger(&world);
        let prior_orders = build.production_orders();
        let queen = frame.queen.as_ref().unwrap();
        let purchase = queen.reserve(&mut ledger).unwrap();
        assert_eq!(purchase.slot().producer, ProducerTag(1));
        build
            .settle(PurchasePlan::Army(purchase), &[], 100)
            .unwrap();
        assert_eq!(build.production_orders(), prior_orders);

        let purchase = queen.reserve(&mut ledger).unwrap();
        let slot = purchase.slot();
        build
            .settle(PurchasePlan::Army(purchase), &[slot], 104)
            .unwrap();
        assert!(build.army.as_ref().unwrap().accepted.is_none());
        assert_eq!(build.production_orders(), prior_orders + 1);
        assert_eq!(ledger.available().minerals, 50);
        assert!(!build.queen_ready_for_checkpoint());

        world.allies.get_mut(&1).unwrap().orders = vec![Order {
            ability: queen.ability(),
            ..Order::default()
        }];
        world.tick = 108;
        assert!(
            build
                .observe_queen(&world, &data)
                .unwrap()
                .unwrap()
                .observed_pending()
        );
        assert!(build.queen_ready_for_checkpoint());
        let purchase = frame.army.as_ref().unwrap().reserve(&mut ledger).unwrap();
        let slot = purchase.slot();
        assert_eq!(slot.producer, ProducerTag(3));
        build
            .settle(PurchasePlan::Army(purchase), &[slot], 108)
            .unwrap();
        assert_eq!(build.army.as_ref().unwrap().accepted, Some(108));
        assert!(build.queen.as_ref().unwrap().completed.is_none());

        world.tick = 500;
        world.food_used = 22;
        world
            .allies
            .extend((10..29).map(|tag| (tag, unit(tag, 104))));
        world.allies.insert(5, unit(5, 105));
        world.allies.insert(6, unit(6, 105));
        let army = CombatProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
        let army_state = build.army.as_mut().unwrap();
        army_state
            .record(
                ArmyEvent::Observation {
                    pending: true,
                    completed: 0,
                },
                112,
            )
            .unwrap();
        army_state.observe(&army, world.tick).unwrap();
        let supply = build.supply.as_mut().unwrap();
        supply.record(SupplyEvent::AcceptedOrder, 20);
        supply.record(SupplyEvent::ObservedStart, 24);
        supply.record(SupplyEvent::CapacityGrew, 80);
        build.pool.as_mut().unwrap().completed = Some(100);
        let hatch = build.first.as_mut().unwrap();
        hatch.accepted = Some(96);
        // A placement command still in transit cannot open the checkpoint.
        build.workers_accepted = 9;
        build.issued = Some(4);
        let frame = Frame {
            workers: WorkerProduction::observe(
                &world,
                &data,
                WorkerRace::Zerg,
                WorkerObservation::default(),
                |_| 0,
            )
            .unwrap(),
            supply: SupplyProduction::observe(&world, &data, WorkerRace::Zerg),
            buildings: Vec::new(),
            army: Some(army),
            queen: build.observe_queen(&world, &data).unwrap(),
        };
        assert!(!build.finished(19));
        build.first.as_mut().unwrap().started = Some(120);
        assert!(build.finished(19));
        build.pool_first = false;
        assert!(!build.finished(19));
        build.pool_first = true;
        build.begin_next(&frame, &world, 104).unwrap();
        assert_eq!(build.consumed(), 2);
        assert!(build.first.as_ref().unwrap().completed.is_none());
        assert!(build.queen.as_ref().unwrap().completed.is_none());
        assert_eq!(build.checkpoint.as_ref().unwrap().army.kind, 105);

        world.allies.get_mut(&1).unwrap().orders.clear();
        world.tick = 504;
        build.observe_queen(&world, &data).unwrap();
        assert!(!build.queen_ready_for_checkpoint());
        world.allies.insert(4, unit(4, 126));
        world.tick = 700;
        build.observe_queen(&world, &data).unwrap();
        assert_eq!(build.target, 20);
        assert!(build.queen_ready_for_checkpoint());
        world.allies.remove(&4);
        world.dead_units.push(4);
        world.tick = 704;
        assert!(build.observe_queen(&world, &data).unwrap().is_none());
        assert!(build.queen_ready_for_checkpoint());
        assert_eq!(
            serde_json::to_value(&build.queen).unwrap(),
            serde_json::json!({
                "kind":126, "count":1, "minerals":150, "supply_halves":4,
                "producer":1, "accepted":104, "observed":108, "completed":700, "completed_tags":[4]
            })
        );
    }

    #[test]
    fn only_a_confirmed_loss_releases_the_worker_reservation() {
        // A worker disappears, then its death arrives. The replacement is
        // accepted one observation before it becomes visible in production.
        assert!(!request_workers(23, 22, 23));
        assert!(request_workers(22, 22, 23));
        assert!(!request_workers(23, 22, 23));
        assert!(!request_workers(23, 23, 23));
        assert!(!request_workers(22, 23, 23));
        assert!(request_workers(19, 20, 23));
    }
}
