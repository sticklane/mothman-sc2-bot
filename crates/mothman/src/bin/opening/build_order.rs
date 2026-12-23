//! Deterministic native opening milestones. This owns the drill objectives,
//! while legality, prices and reservations belong to economy.
use super::{
    building::FirstBuilding,
    mining::Mining,
    production::{Admission, FirstSupply, PurchasePlan},
};
use mothman::{
    economy::*,
    transport::game::LocalGame,
    world::{UnitData, World},
};
use serde::Serialize;
use std::error::Error;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum Goal {
    #[default]
    Worker,
    Supply,
    Production,
    Army,
}

impl Goal {
    pub fn limit(self) -> u32 {
        match self {
            Self::Worker => 560,
            Self::Supply => 1800,
            Self::Production | Self::Army => 4000,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct FirstArmy {
    pub kind: u32,
    count: u32,
    minerals: u32,
    supply_halves: u32,
    producer: Option<u64>,
    accepted: Option<u32>,
    observed: Option<u32>,
    completed: Option<u32>,
}

impl FirstArmy {
    fn new(plan: &CombatProduction) -> Result<Self, &'static str> {
        if plan.observed_pending() || plan.completed_units() != 0 {
            return Err("first army requires an unmodified starting force");
        }
        Ok(Self {
            kind: plan.kind(),
            count: plan.units_per_command(),
            minerals: plan.price().minerals,
            supply_halves: plan.price().supply_halves,
            producer: None,
            accepted: None,
            observed: None,
            completed: None,
        })
    }

    fn phase(&self) -> ArmyPhase {
        if self.completed.is_some() {
            ArmyPhase::Complete
        } else if self.observed.is_some() {
            ArmyPhase::Observed
        } else if self.accepted.is_some() {
            ArmyPhase::Accepted
        } else {
            ArmyPhase::Planned
        }
    }

    fn record(&mut self, event: ArmyEvent, tick: u32) -> Result<(), &'static str> {
        let next = advance_army(self.phase(), event, self.count).map_err(|e| e.as_str())?;
        if next == ArmyPhase::Accepted {
            self.accepted.get_or_insert(tick);
        }
        if matches!(next, ArmyPhase::Observed | ArmyPhase::Complete) {
            self.observed.get_or_insert(tick);
        }
        if next == ArmyPhase::Complete {
            self.completed.get_or_insert(tick);
        }
        Ok(())
    }

    fn observe(&mut self, frame: &CombatProduction, tick: u32) -> Result<(), &'static str> {
        if frame.kind() != self.kind {
            return Err("unexpected combat production");
        }
        self.record(
            ArmyEvent::Observation {
                pending: frame.observed_pending(),
                completed: frame.completed_units(),
            },
            tick,
        )
    }
}

pub struct BuildOrder {
    race: WorkerRace,
    start: u32,
    target: u32,
    pub supply: Option<FirstSupply>,
    pub first: Option<FirstBuilding>,
    pub pool: Option<FirstBuilding>,
    pub army: Option<FirstArmy>,
    pub mining: Mining,
    pub workers_accepted: u32,
    pub issued: Option<u32>,
}

pub struct Frame {
    workers: WorkerProduction,
    supply: Option<SupplyProduction>,
    buildings: Vec<(OpeningBuilding, ProductionBuilding)>,
    army: Option<CombatProduction>,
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

impl BuildOrder {
    pub fn new(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        start: u32,
        goal: Goal,
    ) -> Result<Self, &'static str> {
        let supply = if goal >= Goal::Supply {
            let current =
                SupplyProduction::observe(world, data, race).ok_or("missing supply data")?;
            Some(FirstSupply::new(race, world.food_cap, &current))
        } else {
            None
        };
        let army = if goal == Goal::Army {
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
            supply,
            army,
            first: (goal >= Goal::Production).then(FirstBuilding::default),
            pool: (goal == Goal::Army && race == WorkerRace::Zerg).then(FirstBuilding::default),
            mining: Mining::default(),
            workers_accepted: 0,
            issued: None,
        })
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
        self.start + self.workers_accepted - self.consumed()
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
            + u32::from(self.supply.is_some())
            + u32::from(self.first.is_some())
            + u32::from(self.pool.is_some())
            + u32::from(self.army.is_some())
            + self.mining.accepted.len() as u32
    }

    pub fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        worker: u32,
    ) -> Result<Frame, &'static str> {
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
                if state.accepted.is_some() {
                    self.mining.holds_builder = match race {
                        WorkerRace::Terran => state.completed.is_none(),
                        WorkerRace::Protoss | WorkerRace::Zerg => state.started.is_none(),
                    };
                }
                buildings.push((kind, current));
            }
        }
        if supply.is_some() {
            self.mining.observe(world, worker);
        }
        let army = if let Some(state) = &mut self.army {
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

    pub fn reserve<'a>(
        &mut self,
        frame: &Frame,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        ledger: &'a mut ResourceLedger,
    ) -> Result<Option<PurchasePlan<'a>>, Box<dyn Error>> {
        if let Some(state) = self.supply.as_mut().filter(|s| s.due(world)) {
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
            && self.army.as_ref().is_some_and(|a| a.accepted.is_none())
        {
            return Ok(plan.reserve(ledger).map(PurchasePlan::Army));
        }
        let ordered = self.expected_workers();
        Ok(frame
            .workers
            .reserve_workers(
                ledger,
                WorkerPlan {
                    target: self.target,
                    priority: if frame.workers.workers_including_orders() < ordered
                        || ordered >= self.target
                    {
                        WorkerPriority::Paused
                    } else {
                        WorkerPriority::Normal
                    },
                    home_under_attack: false,
                    below_army_safety_floor: false,
                    keep_available: Resources::default(),
                    preserve_bare_command_centers: false,
                },
            )
            .map(PurchasePlan::Workers))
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
                self.workers_accepted += count;
                self.issued.get_or_insert(tick);
            }
            Admission::Supply(producer) => {
                if self.race != WorkerRace::Zerg {
                    self.mining.builder = Some(producer.0);
                }
                self.supply
                    .as_mut()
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
                let state = self.army.as_mut().ok_or("missing army state")?;
                state.record(ArmyEvent::Receipt, tick)?;
                state.producer = Some(producer.0);
            }
        }
        Ok(())
    }
}
