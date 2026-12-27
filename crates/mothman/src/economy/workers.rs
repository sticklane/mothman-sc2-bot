//! Worker requests from lib/macro/worker-and-expand-governor.rkt and physical
//! matching from lib/macro/training-slots.rkt and lib/bot-runtime.rkt.

use std::collections::HashSet;

use crate::{
    actions::{Action, Target},
    world::{Unit, UnitData, World},
};

use super::{
    Claim, InvalidReceipt, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger,
    Resources,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WorkerRace {
    Zerg,
    Terran,
    Protoss,
}

impl WorkerRace {
    fn index(self) -> usize {
        match self {
            Self::Zerg => 0,
            Self::Terran => 1,
            Self::Protoss => 2,
        }
    }

    pub fn worker_type(self) -> u32 {
        // SC2 UnitTypeId: Drone, SCV, Probe.
        match self {
            Self::Zerg => 104,
            Self::Terran => 45,
            Self::Protoss => 84,
        }
    }

    fn producer(self, kind: u32) -> bool {
        // SC2 UnitTypeId: Larva, CommandCenter/Orbital/Planetary, Nexus.
        match self {
            Self::Zerg => kind == 151,
            Self::Terran => matches!(kind, 18 | 132 | 130),
            Self::Protoss => kind == 59,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct WorkerObservation<'a> {
    /// Protocol or frame-perception harvester count, if already available.
    pub harvesters: u32,
    /// Count from an existing worker census including observed orders.
    /// Overlapping observed counts are reconciled by taking the larger count.
    pub workers_including_orders: u32,
    /// Admitted worker commands still awaiting visible confirmation. Reconcile
    /// completed and failed commands before supplying this list.
    pub unobserved: &'a [ProducerTag],
}

#[derive(Clone, Copy, Debug, Default)]
pub enum WorkerPriority {
    #[default]
    Normal,
    /// Defend-worker-rush posture or another upstream physical refusal.
    Paused,
    /// Pace a catch-up or contested high-tech phase.
    AtMost(u32),
    /// Divide currently affordable Larva with combat before the top-off pass.
    AffordableLarvaShare { quota: u32, worker_fraction: f64 },
}

#[derive(Clone, Copy, Debug)]
pub struct WorkerPlan {
    pub target: u32,
    pub priority: WorkerPriority,
    /// A defended base can pause Probe and SCV requests when the army is below
    /// its safety floor and fewer than 100 minerals remain.
    pub home_under_attack: bool,
    pub below_army_safety_floor: bool,
    /// Earlier production or morph priorities protected during this pass.
    pub keep_available: Resources,
    /// Keep bare Command Centers eligible for a pending Orbital/PF morph.
    pub preserve_bare_command_centers: bool,
}

#[derive(Clone, Copy, Debug)]
struct WorkerProducer {
    slot: ProductionSlot,
    available: bool,
    kind: u32,
    rank: u32,
}

#[derive(Debug)]
pub struct WorkerProduction {
    race: WorkerRace,
    ability: u32,
    price: Resources,
    workers_including_orders: u32,
    producers: Vec<WorkerProducer>,
    occupied: Vec<ProducerTag>,
}

impl WorkerProduction {
    /// Observe real worker queues and match-specific creation data. The rank
    /// callback can prefer a local safe vacancy or a bound/on-screen producer.
    /// Return None when the game data cannot price or issue this worker.
    pub fn observe(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        observation: WorkerObservation<'_>,
        mut rank: impl FnMut(&Unit) -> u32,
    ) -> Option<Self> {
        let worker_type = race.worker_type();
        let worker = data.units.get(&worker_type)?;
        let supply_halves = f64::from(worker.food_required) * 2.0;
        if worker.ability == 0
            || worker.mineral_cost == 0
            || !(1.0..=f64::from(u32::MAX)).contains(&supply_halves)
            || supply_halves.fract() != 0.0
        {
            return None;
        }
        let price = Resources {
            minerals: worker.mineral_cost,
            gas: worker.vespene_cost,
            supply_halves: supply_halves as u32,
        };

        let mut completed = 0_u32;
        let mut observed_orders = 0_u32;
        let mut unobserved: HashSet<_> = observation.unobserved.iter().copied().collect();
        unobserved.remove(&ProducerTag(0));
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for unit in world.allies.values().filter(|u| {
            u.tag != 0 && !u.hallucination && u.health > 0.0 && !world.dead_units.contains(&u.tag)
        }) {
            // SC2 can reject training on the last frame before completion.
            let ready = unit.progress >= 1.0;
            if unit.kind == worker_type {
                if ready {
                    completed += 1;
                } else {
                    observed_orders += 1;
                }
                continue;
            }
            let is_producer = race.producer(unit.kind);
            let is_egg = race == WorkerRace::Zerg && unit.kind == 103;
            if !is_producer && !is_egg {
                continue;
            }
            let tag = ProducerTag(unit.tag);
            let orders = unit
                .orders
                .iter()
                .filter(|order| order.ability == worker.ability)
                .count() as u32;
            if orders > 0 {
                // A Larva or Egg can represent at most one worker morph.
                observed_orders += if race == WorkerRace::Zerg { 1 } else { orders };
                unobserved.remove(&tag);
            }
            if is_producer && ready && !unit.flying {
                if !unit.contaminated() && unit.orders.is_empty() && !unobserved.contains(&tag) {
                    producers.push(WorkerProducer {
                        available: true,
                        slot: ProductionSlot {
                            producer: tag,
                            index: 0,
                        },
                        kind: unit.kind,
                        rank: rank(unit),
                    });
                } else {
                    occupied.push(tag);
                }
            }
        }
        producers.sort_unstable_by_key(|p| (p.rank, p.slot.producer.0));

        let observed_population = completed
            .max(observation.harvesters)
            .saturating_add(observed_orders)
            .max(observation.workers_including_orders);
        let workers_including_orders = observed_population.saturating_add(unobserved.len() as u32);
        Some(Self {
            race,
            ability: worker.ability,
            price,
            workers_including_orders,
            producers,
            occupied,
        })
    }

    pub fn price(&self) -> Resources {
        self.price
    }

    pub fn workers_including_orders(&self) -> u32 {
        self.workers_including_orders
    }

    /// Include these slots in the shared frame ledger. Other macro requests
    /// must use the same slot IDs for these producers.
    pub fn physical_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.producers.iter().map(|p| p.slot)
    }

    /// Restrict worker purchases for this observation. Other uses of the
    /// same producer, including army morphs, still have a physical slot.
    pub fn allow_workers(&mut self, allowed: impl Fn(ProducerTag) -> bool) {
        for p in &mut self.producers {
            p.available = allowed(p.slot.producer);
        }
    }

    /// Worker capacity before reserving specific town halls for morphs.
    pub fn open_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.eligible_slots(false)
    }

    /// Producer choices after reserving any Command Centers for upgrades.
    pub fn eligible_slots(
        &self,
        preserve_bare_command_centers: bool,
    ) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.producers
            .iter()
            .filter(move |p| {
                worker_slot_allowed(
                    p.available,
                    preserve_bare_command_centers,
                    self.race == WorkerRace::Terran && p.kind == 18,
                )
            })
            .map(|p| p.slot)
    }

    /// The shared ledger can use these tags to block other whole-producer claims.
    pub fn occupied_producers(&self) -> impl Iterator<Item = ProducerTag> + '_ {
        self.occupied.iter().copied()
    }

    /// Request workers using the same ledger for each pass. The caller supplies
    /// the target and any matchup-specific protection derived upstream.
    pub fn reserve_workers<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
        plan: WorkerPlan,
    ) -> Option<WorkerReservation<'a>> {
        let population = self
            .workers_including_orders
            .saturating_add(ledger.admitted_workers[self.race.index()]);
        let deficit = plan.target.saturating_sub(population);
        let bank = ledger.available();
        let acute_non_zerg_pause = self.race != WorkerRace::Zerg
            && plan.home_under_attack
            && plan.below_army_safety_floor
            && bank.minerals < 100;
        if deficit == 0 || acute_non_zerg_pause || matches!(plan.priority, WorkerPriority::Paused) {
            return None;
        }

        let candidates: Vec<_> = self
            .eligible_slots(plan.preserve_bare_command_centers)
            .collect();
        let request = Purchase {
            price: self.price,
            count: deficit,
            candidates: &candidates,
            claim: Claim::Producer,
            upgrade: None,
        };
        let max_batch = match plan.priority {
            WorkerPriority::Normal => deficit,
            WorkerPriority::Paused => 0,
            WorkerPriority::AtMost(count) => count,
            WorkerPriority::AffordableLarvaShare {
                quota,
                worker_fraction,
            } => {
                if self.race != WorkerRace::Zerg || !worker_fraction.is_finite() {
                    return None;
                }
                let affordable = ledger
                    .preview_after(
                        Purchase {
                            count: u32::MAX,
                            ..request
                        },
                        plan.keep_available,
                    )
                    .len();
                quota.min((affordable as f64 * worker_fraction.clamp(0.0, 1.0)).floor() as u32)
            }
        };
        let count = deficit.min(max_batch);
        ledger
            .reserve_after(Purchase { count, ..request }, plan.keep_available)
            .map(|reservation| WorkerReservation {
                reservation,
                race: self.race,
                ability: self.ability,
            })
    }
}

#[must_use = "settle the reservation with the worker commands admitted for emission"]
#[derive(Debug)]
pub struct WorkerReservation<'a> {
    reservation: Reservation<'a>,
    race: WorkerRace,
    ability: u32,
}

impl WorkerReservation<'_> {
    /// Keep each action associated with its physical slot through admission.
    /// Emit one unqueued command per Larva or Town Hall.
    pub fn commands(&self) -> impl Iterator<Item = (ProductionSlot, Action)> + '_ {
        self.reservation.slots().iter().copied().map(|slot| {
            (
                slot,
                Action::UnitCommand {
                    ability: self.ability,
                    target: Target::None,
                    tags: vec![slot.producer.0],
                    queue: false,
                },
            )
        })
    }

    pub fn commit(self, admitted: &[ProductionSlot]) -> Result<(), InvalidReceipt> {
        let ledger = self.reservation.settle(admitted)?;
        let count = &mut ledger.admitted_workers[self.race.index()];
        *count = count.saturating_add(admitted.len() as u32);
        Ok(())
    }
}

/// A safe producer must also respect a pending town hall upgrade.
pub fn worker_slot_allowed(available: bool, preserve: bool, bare: bool) -> bool {
    available && !(preserve && bare)
}
