//! Measure mining gaps and route idle worker proposals through the scheduler.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    economy::{ProductionSlot, WorkerRace, idle_mining_orders},
    scheduler::{Batch, Candidate},
    world::World,
};
use serde::Serialize;
use std::{collections::HashSet, num::NonZeroU32};

const MINING: u32 = u32::MAX;
#[derive(Default, Serialize)]
pub struct Mining {
    pub builder: Option<u64>,
    pub builder_resumed: Option<u32>,
    pub accepted: Vec<(u32, u64, u64)>,
    pub idle_worker_intervals: u32,
    pub idle_at_end: u32,
    #[serde(skip)]
    pub holds_builder: bool,
}

impl Mining {
    pub fn observe(&mut self, world: &World, worker: u32) {
        self.idle_worker_intervals += self.idle_at_end;
        self.idle_at_end = world
            .allies
            .values()
            .filter(|u| {
                u.kind == worker && u.health > 0. && u.progress >= 1. && u.orders.is_empty()
            })
            .count() as u32;
        if !self.holds_builder
            && let Some(u) = self.builder.and_then(|t| world.allies.get(&t))
            && u.orders.first().is_some_and(|o| {
                matches!(o.ability, 1 | 295 | 298 | 3666)
                    && world
                        .neutral
                        .get(&o.target)
                        .is_some_and(|m| m.mineral_contents > 0)
            })
        {
            self.builder_resumed.get_or_insert(world.tick);
        }
    }

    pub fn propose(
        &self,
        world: &World,
        race: WorkerRace,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
    ) {
        if world.tick == 0 {
            return;
        }
        let mut excluded: HashSet<_> = reserved.iter().map(|s| s.producer.0).collect();
        excluded.extend(orders.iter().flat_map(|order| order.tags.iter().copied()));
        if self.holds_builder {
            excluded.extend(self.builder);
        }
        for action in idle_mining_orders(world, race, &excluded) {
            if let Action::UnitCommand {
                ability,
                tags,
                target,
                queue: false,
            } = action
            {
                orders.push(Candidate {
                    source: MINING,
                    intent: Intent::Routine,
                    ability,
                    tags,
                    target,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }

    pub fn record(&mut self, tick: u32, batch: &Batch) {
        for (action, origin) in batch.actions().iter().zip(batch.origins()) {
            if origin.is_some_and(|o| o.source == MINING)
                && let Action::UnitCommand {
                    tags,
                    target: Target::Unit(patch),
                    ..
                } = action
            {
                self.accepted.push((tick, tags[0], *patch));
            }
        }
    }
}
