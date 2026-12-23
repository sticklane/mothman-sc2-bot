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
    start: u32,
    target: u32,
    forecast_supply: bool,
    early_supply: Option<FirstSupply>,
    pub checkpoint: Option<Checkpoint>,
    pub supply: Option<FirstSupply>,
    pub first: Option<FirstBuilding>,
    pub pool: Option<FirstBuilding>,
    pub army: Option<FirstArmy>,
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
}

impl Frame {
    pub fn ledger(&self, world: &World) -> ResourceLedger {
        ResourceLedger::new(
            Resources {
                minerals: world.minerals,
                gas: world.vespene,
                supply_halves: world.food_cap.saturating_sub(world.food_used) * 2,
            },
            self.workers
                .open_slots()
                .chain(self.supply.iter().flat_map(SupplyProduction::open_slots))
                .chain(self.buildings.iter().flat_map(|(_, b)| b.open_slots()))
                .chain(self.army.iter().flat_map(CombatProduction::open_slots)),
            self.workers.occupied_producers().chain(
                self.army
                    .iter()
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
            start,
            target,
            forecast_supply,
            early_supply: None,
            checkpoint: None,
            supply,
            army,
            reinforcements: Vec::new(),
            first: (goal >= Goal::Production).then(FirstBuilding::default),
            pool: (goal >= Goal::Army && race == WorkerRace::Zerg).then(FirstBuilding::default),
            mining: Mining::default(),
            workers_accepted: 0,
            issued: None,
        })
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
            None => FirstSupply::for_demand(self.race, world, provider, demand_halves),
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
                .iter()
                .chain(&self.pool)
                .all(|b| b.completed.is_some())
            && self.army.as_ref().is_none_or(|a| a.completed.is_some())
    }

    pub fn charged(&self) -> u32 {
        self.workers_accepted
            + 2 * u32::from(self.checkpoint.is_some())
            + u32::from(self.supply.as_ref().is_some_and(|s| s.accepted.is_some()))
            + u32::from(self.first.is_some())
            + u32::from(self.pool.is_some())
            + u32::from(self.army.as_ref().is_some_and(|a| a.accepted.is_some()))
            + self
                .reinforcements
                .iter()
                .filter(|a| a.accepted.is_some())
                .count() as u32
            + self.mining.accepted.len() as u32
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
        for (kind, slot) in [
            (OpeningBuilding::first(race), &mut self.first),
            (OpeningBuilding::SpawningPool, &mut self.pool),
        ] {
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
        Ok(Frame {
            workers,
            supply,
            buildings,
            army,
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
        FirstSupply::for_demand(self.race, world, supply, demand)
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
                .target(game, world, self.race, provider)?
                .and_then(|target| provider.reserve(ledger, target))
                .map(PurchasePlan::Supply));
        }
        for &(kind, ref current) in &frame.buildings {
            let state = if kind == OpeningBuilding::SpawningPool {
                if self.first.as_ref().is_none_or(|b| b.started.is_none()) {
                    break;
                }
                &mut self.pool
            } else {
                &mut self.first
            }
            .as_mut()
            .ok_or("missing building step")?;
            if state.accepted.is_none() && world.food_used >= current.trigger_supply() {
                return Ok(state
                    .reserve(game, world, data, current, ledger)?
                    .map(|r| PurchasePlan::Building(kind, r)));
            }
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
            Admission::Army(producer) => {
                let state = self.active_army_mut().ok_or("missing army state")?;
                state.record(ArmyEvent::Receipt, tick)?;
                state.producer = Some(producer.0);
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
