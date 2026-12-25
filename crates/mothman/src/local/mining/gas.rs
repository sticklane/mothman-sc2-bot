//! Opt-in assignment of local workers to owned gas structures.

use crate::{
    economy::WorkerRace,
    perception::LOCAL_WORKER_RADIUS,
    world::{Unit, World},
};
use serde::Serialize;
use std::collections::{HashMap, HashSet};

pub(super) const GATHER: u32 = 3666;
const GAS_WORKERS: u32 = crate::economy::GasProduction::WORKERS_PER_SITE;
// Give a successful command two four-loop match observations to become visible.
const CONFIRM_LOOPS: u32 = 8;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct GasOccupancy {
    pub assigned: u32,
    pub hidden: u32,
}

#[derive(Default)]
pub(super) struct GasMining {
    pub(super) builder: Option<(u64, u64, f32, f32)>,
    pending: HashMap<u64, (u32, u64)>,
    jobs: HashMap<u64, u64>,
    tick: Option<u32>,
    transfer_tick: Option<u32>,
}

pub fn resume_gas(idle: bool, carrying: bool, reserved: bool, pending: bool) -> bool {
    idle && carrying && !reserved && !pending
}

impl GasMining {
    pub(super) fn record(&mut self, tick: u32, worker: u64, target: u64) {
        self.pending.insert(worker, (tick, target));
    }

    pub(super) fn observe(&mut self, world: &World, race: WorkerRace) {
        if self.tick.is_some_and(|tick| world.tick < tick) {
            *self = Self::default();
        }
        self.tick = Some(world.tick);
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        let fields = extractors(world, &dead);
        let failed: HashSet<_> = world
            .action_errors
            .iter()
            .filter_map(|error| {
                (error.ability == Some(u64::from(GATHER))
                    && error.result.is_some_and(|r| !r.accepted()))
                .then_some(error.unit_tag)
                .flatten()
            })
            .collect();
        self.pending.retain(|tag, (tick, target)| {
            !dead.contains(tag)
                && !failed.contains(tag)
                && world.tick.saturating_sub(*tick) < CONFIRM_LOOPS
                && (fields.contains_key(target)
                    || world
                        .neutral
                        .get(target)
                        .is_some_and(|u| u.mineral_contents > 0))
                && !world.allies.get(tag).is_some_and(|u| {
                    !ready(u, *tag)
                        || u.kind != worker(race)
                        || u.orders
                            .iter()
                            .any(|o| is_gather(o.ability) && o.target == *target)
                })
        });
        self.jobs.retain(|tag, target| {
            fields.contains_key(target)
                && !dead.contains(tag)
                && world
                    .allies
                    .get(tag)
                    .is_none_or(|u| ready(u, *tag) && u.kind == worker(race) && returning_gas(u))
        });
        for (&tag, unit) in &world.allies {
            if !ready(unit, tag) || unit.kind != worker(race) || dead.contains(&tag) {
                continue;
            }
            if let Some(order) = unit
                .orders
                .iter()
                .find(|o| is_gather(o.ability) && fields.contains_key(&o.target))
            {
                self.jobs.insert(tag, order.target);
            }
        }
        // A Probe can already be inside on the completion frame. An SCV
        // may still target the original geyser while changing to gather.
        // Reserve that worker once until its actual job becomes visible.
        if let Some((tag, geyser, x, y)) = self.builder {
            let field = fields.values().find(|u| (u.x - x).hypot(u.y - y) <= 0.5);
            if dead.contains(&tag) || failed.contains(&tag) || self.jobs.contains_key(&tag) {
                self.builder = None;
            } else if let Some(field) = field {
                let builder = world.allies.get(&tag);
                if builder.is_none_or(|u| {
                    ready(u, tag)
                        && u.kind == worker(race)
                        && u.orders
                            .first()
                            .is_some_and(|o| o.target == geyser || o.target == field.tag)
                }) {
                    self.jobs.insert(tag, field.tag);
                } else {
                    self.builder = None;
                }
            }
        }
        // An admitted gather can move the worker inside before a raw order is
        // sampled. Keep that positive evidence until the worker returns or dies.
        for (&tag, &(_, target)) in &self.pending {
            if fields.contains_key(&target) && !world.allies.contains_key(&tag) {
                self.jobs.insert(tag, target);
            }
        }
    }

    pub(super) fn occupancy(&self, world: &World) -> GasOccupancy {
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        let fields = extractors(world, &dead);
        let jobs = self.assignments(&fields);
        let mut result = GasOccupancy::default();
        for (tag, _) in jobs {
            if !dead.contains(&tag) {
                result.assigned += 1;
                result.hidden += u32::from(!world.allies.contains_key(&tag));
            }
        }
        result
    }

    fn assignments(&self, fields: &HashMap<u64, &Unit>) -> HashMap<u64, u64> {
        self.jobs
            .iter()
            .map(|(&tag, &field)| (tag, field))
            .chain(self.pending.iter().map(|(&tag, &(_, field))| (tag, field)))
            .filter(|(_, field)| fields.contains_key(field))
            .collect()
    }

    pub(super) fn propose(
        &mut self,
        world: &World,
        data: &crate::world::UnitData,
        race: WorkerRace,
        excluded: &mut HashSet<u64>,
    ) -> Vec<(u64, u64)> {
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        let fields = extractors(world, &dead);
        // A builder can finish with cargo but no return order. It still
        // occupies its gas slot. Restore only the confirmed job when idle.
        let mut orders: Vec<_> = self
            .jobs
            .iter()
            .filter_map(|(&tag, &field)| {
                let unit = world.allies.get(&tag)?;
                (ready(unit, tag)
                    && unit.kind == worker(race)
                    && resume_gas(
                        unit.orders.is_empty(),
                        returning_gas(unit),
                        excluded.contains(&tag),
                        self.pending.contains_key(&tag),
                    )
                    && !unit.lifted()
                    && !dead.contains(&tag)
                    && fields.contains_key(&field))
                .then_some((tag, field))
            })
            .collect();
        orders.sort_unstable();
        excluded.extend(self.jobs.keys().chain(self.pending.keys()).copied());
        if fields.is_empty() {
            return Vec::new();
        }
        let mut loads: HashMap<_, _> = fields.keys().map(|&tag| (tag, 0)).collect();
        for field in self.assignments(&fields).values() {
            *loads.get_mut(field).expect("assigned extractor exists") += 1;
        }
        let mut options = Vec::new();
        for (&tag, unit) in &world.allies {
            if !ready(unit, tag)
                || unit.kind != worker(race)
                || dead.contains(&tag)
                || excluded.contains(&tag)
                || unit.buffs.iter().any(|b| matches!(b, 271..=275))
            {
                continue;
            }
            let transfer = match unit.orders.as_slice() {
                [] => false,
                [order]
                    if is_gather(order.ability)
                        && world
                            .neutral
                            .get(&order.target)
                            .is_some_and(|m| m.mineral_contents > 0) =>
                {
                    true
                }
                _ => continue,
            };
            for (&field, extractor) in &fields {
                let distance = f64::from((unit.x - extractor.x).hypot(unit.y - extractor.y));
                if distance <= LOCAL_WORKER_RADIUS
                    && loads[&field] < GAS_WORKERS
                    && !super::exposed(world, data, unit, extractor)
                {
                    options.push((transfer, distance, tag, field));
                }
            }
        }
        options.sort_unstable_by(|a, b| {
            a.0.cmp(&b.0)
                .then(a.1.total_cmp(&b.1))
                .then(a.2.cmp(&b.2))
                .then(a.3.cmp(&b.3))
        });
        for (transfer, _, tag, field) in options {
            if transfer && self.transfer_tick == Some(world.tick) {
                break;
            }
            let load = loads.get_mut(&field).expect("candidate extractor exists");
            if *load < GAS_WORKERS && excluded.insert(tag) {
                orders.push((tag, field));
                *load += 1;
                if transfer {
                    self.transfer_tick = Some(world.tick);
                }
            }
        }
        orders
    }
}

fn worker(race: WorkerRace) -> u32 {
    match race {
        WorkerRace::Terran => 45,
        WorkerRace::Protoss => 84,
        WorkerRace::Zerg => 104,
    }
}

fn is_gather(ability: u32) -> bool {
    matches!(ability, 1 | 295 | 298 | 1183 | GATHER)
}

fn returning_gas(unit: &Unit) -> bool {
    unit.buffs.iter().any(|b| matches!(b, 273..=275))
        || unit
            .orders
            .first()
            .is_some_and(|o| matches!(o.ability, 296 | 299 | 1184 | 3667))
}

fn ready(unit: &Unit, tag: u64) -> bool {
    tag != 0
        && unit.tag == tag
        && unit.x.is_finite()
        && unit.y.is_finite()
        && unit.health.is_finite()
        && unit.health > 0.0
        && unit.progress.is_finite()
        && unit.progress >= 1.0
        && !unit.hallucination
        && !unit.flying
}

fn extractors<'a>(world: &'a World, dead: &HashSet<u64>) -> HashMap<u64, &'a Unit> {
    world
        .allies
        .iter()
        .filter_map(|(&tag, unit)| {
            (matches!(unit.kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
                && ready(unit, tag)
                && unit.vespene_contents > 0
                && !dead.contains(&tag))
            .then_some((tag, unit))
        })
        .collect()
}
