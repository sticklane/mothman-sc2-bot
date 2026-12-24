//! Route surplus mineral workers between completed resource lines.

use crate::{
    economy::WorkerRace,
    perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS},
    world::{Unit, World},
};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap, HashSet};

const PATCH_LIMIT: usize = 8;
const WORKERS_PER_PATCH: u32 = 2;
const CONFIRM_LOOPS: u32 = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct BaseOccupancy {
    pub base: u64,
    pub patches: usize,
    pub ideal: u32,
    /// Observed or acknowledged mineral jobs targeting this line, including in transit.
    pub assigned: u32,
    pub in_transit: u32,
    pub idle_nearby: u32,
}

#[derive(Default)]
pub(super) struct Expansion {
    pending: HashMap<u64, (u32, u64)>,
    tick: Option<u32>,
    proposed_tick: Option<u32>,
}

struct Census<'a> {
    bases: Vec<&'a Unit>,
    patches: HashMap<u64, (&'a Unit, usize)>,
    workers: Vec<&'a Unit>,
    jobs: HashMap<u64, u64>,
    occupancy: Vec<BaseOccupancy>,
}

impl Expansion {
    pub(super) fn record(&mut self, tick: u32, worker: u64, patch: u64) {
        self.pending.insert(worker, (tick, patch));
    }

    pub(super) fn pending_workers(&self) -> impl Iterator<Item = u64> + '_ {
        self.pending.keys().copied()
    }

    pub(super) fn occupancy(&self, world: &World, race: WorkerRace) -> Vec<BaseOccupancy> {
        self.census(world, race).occupancy
    }

    fn census<'a>(&self, world: &'a World, race: WorkerRace) -> Census<'a> {
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        let mut bases: Vec<_> = world
            .allies
            .iter()
            .filter_map(|(&tag, unit)| {
                (ready(unit, tag) && !dead.contains(&tag) && town_hall(race, unit.kind))
                    .then_some(unit)
            })
            .collect();
        bases.sort_unstable_by_key(|unit| unit.tag);
        let mut fields = vec![Vec::new(); bases.len()];
        for (&tag, patch) in &world.neutral {
            if patch.tag != tag || tag == 0 || patch.mineral_contents <= 0 || dead.contains(&tag) {
                continue;
            }
            if let Some(index) = nearest(&bases, patch, MINERAL_RADIUS) {
                fields[index].push(patch);
            }
        }
        let mut patches = HashMap::new();
        let mut occupancy = Vec::new();
        for (index, (base, fields)) in bases.iter().zip(&mut fields).enumerate() {
            fields.sort_unstable_by(|a, b| {
                distance2(base, a)
                    .total_cmp(&distance2(base, b))
                    .then(a.tag.cmp(&b.tag))
            });
            fields.truncate(PATCH_LIMIT);
            patches.extend(fields.iter().map(|&patch| (patch.tag, (patch, index))));
            occupancy.push(BaseOccupancy {
                base: base.tag,
                patches: fields.len(),
                ideal: fields.len() as u32 * WORKERS_PER_PATCH,
                assigned: 0,
                in_transit: 0,
                idle_nearby: 0,
            });
        }
        let mut workers = Vec::new();
        let mut jobs = HashMap::new();
        for (&tag, unit) in &world.allies {
            if !ready(unit, tag) || unit.kind != worker_kind(race) || dead.contains(&tag) {
                continue;
            }
            workers.push(unit);
            let order = unit.orders.iter().find_map(|order| {
                (is_gather(order.ability) && patches.contains_key(&order.target))
                    .then_some(order.target)
            });
            let pending = self.pending.get(&tag).and_then(|&(tick, patch)| {
                (world.tick >= tick
                    && world.tick - tick < CONFIRM_LOOPS
                    && patches.contains_key(&patch))
                .then_some(patch)
            });
            if let Some(patch) = pending.or(order) {
                jobs.insert(tag, patch);
                let (target, index) = patches[&patch];
                let line = &mut occupancy[index];
                line.assigned += 1;
                line.in_transit += u32::from(
                    pending.is_some() && pending != order
                        || distance2(unit, target) > MINERAL_RADIUS * MINERAL_RADIUS,
                );
            } else if let Some(index) = nearest(&bases, unit, LOCAL_WORKER_RADIUS) {
                let line = &mut occupancy[index];
                if unit.buffs.iter().any(|buff| matches!(buff, 271 | 272))
                    && unit
                        .orders
                        .first()
                        .is_some_and(|order| matches!(order.ability, 296 | 299 | 1184 | 3667))
                {
                    line.assigned += 1;
                } else if unit.orders.is_empty() && !carrying(unit) {
                    line.idle_nearby += 1;
                }
            }
        }
        Census {
            bases,
            patches,
            workers,
            jobs,
            occupancy,
        }
    }

    pub(super) fn propose(
        &mut self,
        world: &World,
        race: WorkerRace,
        excluded: &HashSet<u64>,
    ) -> Option<(u64, u64)> {
        if self.tick.is_some_and(|tick| world.tick < tick) {
            *self = Self::default();
        }
        self.tick = Some(world.tick);
        let census = self.census(world, race);
        self.pending.retain(|tag, (tick, patch)| {
            world.tick.saturating_sub(*tick) < CONFIRM_LOOPS
                && census.patches.contains_key(patch)
                && !world.dead_units.contains(tag)
                && !world.action_errors.iter().any(|e| {
                    e.unit_tag == Some(*tag)
                        && e.ability == Some(3666)
                        && e.result.is_some_and(|r| !r.accepted())
                })
                && !world.allies.get(tag).is_some_and(|u| {
                    u.orders
                        .iter()
                        .any(|o| is_gather(o.ability) && o.target == *patch)
                })
        });
        if self.proposed_tick == Some(world.tick)
            || !census
                .occupancy
                .iter()
                .any(|line| line.assigned < line.ideal)
        {
            return None;
        }

        let mut loads = BTreeMap::new();
        for &patch in census.jobs.values() {
            *loads.entry(patch).or_insert(0_u32) += 1;
        }
        let mut options = Vec::new();
        for unit in census.workers.iter().copied() {
            if carrying(unit)
                || excluded.contains(&unit.tag)
                || self.pending.contains_key(&unit.tag)
            {
                continue;
            }
            let Some(origin) = nearest(&census.bases, unit, LOCAL_WORKER_RADIUS) else {
                continue;
            };
            let source = census.occupancy[origin];
            if source.ideal == 0 || source.assigned < source.ideal {
                continue;
            }
            let idle = unit.orders.is_empty();
            let mineral = match unit.orders.as_slice() {
                [order] => {
                    is_gather(order.ability)
                        && census
                            .patches
                            .get(&order.target)
                            .is_some_and(|&(_, line)| line == origin)
                }
                _ => false,
            };
            if !idle && !(mineral && source.assigned > source.ideal) {
                continue;
            }
            for (&tag, &(patch, line)) in &census.patches {
                let load = loads.get(&tag).copied().unwrap_or_default();
                let destination = census.occupancy[line];
                if destination.assigned < destination.ideal
                    && load < WORKERS_PER_PATCH
                    && safe_route(world, unit, patch)
                {
                    options.push((line, !idle, load, distance2(unit, patch), unit.tag, tag));
                }
            }
        }
        let (_, _, _, _, worker, patch) = options.into_iter().min_by(|a, b| {
            a.0.cmp(&b.0)
                .then(a.1.cmp(&b.1))
                .then(a.2.cmp(&b.2))
                .then(a.3.total_cmp(&b.3))
                .then(a.4.cmp(&b.4))
                .then(a.5.cmp(&b.5))
        })?;
        self.proposed_tick = Some(world.tick);
        Some((worker, patch))
    }
}

pub(super) fn safe_route(world: &World, from: &Unit, to: &Unit) -> bool {
    let x = f64::from(from.x);
    let y = f64::from(from.y);
    let dx = f64::from(to.x) - x;
    let dy = f64::from(to.y) - y;
    let length2 = dx * dx + dy * dy;
    // The current raw observation can still contain attackers when their
    // tiles enter fog. A worker needs a safe route even when no weapon
    // can target the contact directly.
    !world.enemies.values().any(|enemy| {
        if enemy.health <= 0.0 || enemy.hallucination || world.dead_units.contains(&enemy.tag) {
            return false;
        }
        let ex = f64::from(enemy.x) - x;
        let ey = f64::from(enemy.y) - y;
        let s = if length2 > 0.0 {
            ((ex * dx + ey * dy) / length2).clamp(0.0, 1.0)
        } else {
            0.0
        };
        // Without weapon or pathing data, require a clear corridor as wide
        // as the local mineral line association radius.
        (ex - dx * s).hypot(ey - dy * s) <= MINERAL_RADIUS
    })
}

fn town_hall(race: WorkerRace, kind: u32) -> bool {
    matches!(
        (race, kind),
        (WorkerRace::Terran, 18 | 130 | 132)
            | (WorkerRace::Protoss, 59)
            | (WorkerRace::Zerg, 86 | 100 | 101)
    )
}
fn worker_kind(race: WorkerRace) -> u32 {
    match race {
        WorkerRace::Terran => 45,
        WorkerRace::Protoss => 84,
        WorkerRace::Zerg => 104,
    }
}
pub(super) fn is_gather(ability: u32) -> bool {
    matches!(ability, 1 | 295 | 298 | 1183 | 3666)
}
pub(super) fn carrying(unit: &Unit) -> bool {
    unit.buffs.iter().any(|buff| matches!(buff, 271..=275))
}
pub(super) fn ready(unit: &Unit, tag: u64) -> bool {
    tag != 0
        && unit.tag == tag
        && unit.x.is_finite()
        && unit.y.is_finite()
        && unit.health.is_finite()
        && unit.health > 0.0
        && unit.progress.is_finite()
        && unit.progress >= 1.0
        && !unit.flying
        && !unit.hallucination
}
fn nearest(bases: &[&Unit], unit: &Unit, limit: f64) -> Option<usize> {
    bases
        .iter()
        .enumerate()
        .map(|(index, base)| (index, distance2(base, unit)))
        .filter(|(_, d)| *d <= limit * limit)
        .min_by(|a, b| a.1.total_cmp(&b.1).then(a.0.cmp(&b.0)))
        .map(|(i, _)| i)
}
fn distance2(a: &Unit, b: &Unit) -> f64 {
    (f64::from(a.x) - f64::from(b.x)).powi(2) + (f64::from(a.y) - f64::from(b.y)).powi(2)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        actions::{ActionAck, ActionResult, Target},
        local::mining::Mining,
        scheduler::{Caps, Scheduler},
        world::Order,
    };

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 40.,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn fixture() -> World {
        let gather = |tag| Unit {
            orders: vec![Order {
                ability: 3666,
                target: 10,
                point: None,
            }],
            ..unit(tag, 104, 5., 5.)
        };
        World {
            tick: 40,
            allies: [
                unit(100, 86, 5., 5.),
                unit(101, 86, 31., 5.),
                gather(1),
                gather(2),
                gather(3),
                unit(4, 104, 5.2, 5.),
            ]
            .into_iter()
            .map(|u| (u.tag, u))
            .collect(),
            neutral: [
                Unit {
                    mineral_contents: 1000,
                    ..unit(10, 341, 5., 6.)
                },
                Unit {
                    mineral_contents: 1000,
                    ..unit(11, 341, 31., 6.)
                },
            ]
            .into_iter()
            .map(|u| (u.tag, u))
            .collect(),
            ..World::default()
        }
    }

    fn add_third_base(world: &mut World) {
        world.allies.insert(102, unit(102, 86, 5., 31.));
        world.neutral.insert(
            12,
            Unit {
                mineral_contents: 1000,
                ..unit(12, 341, 5., 32.)
            },
        );
    }

    #[test]
    fn idle_worker_goes_first_and_accepted_transfers_fill_natural_capacity() {
        let mut world = fixture();
        let mut mining = Mining::default();
        let mut orders = Vec::new();
        mining.propose_expansion(&world, WorkerRace::Zerg, &[], &mut orders);
        assert_eq!(orders[0].tags, [4]);
        assert_eq!(orders[0].target, Target::Unit(11));
        let mut scheduler = Scheduler::new(Caps {
            apm: 300.,
            epm: 300.,
            burst_apm: 300.,
        })
        .unwrap();
        let controlled = HashSet::from([1, 2, 3, 4]);
        let batch = scheduler
            .schedule(world.tick, &orders, &controlled, &HashSet::new(), None)
            .unwrap();
        let ack = ActionAck {
            id: None,
            status: None,
            results: vec![ActionResult(1)],
        };
        mining.record_accepted(world.tick, &batch, &ack);
        let lines = mining.base_occupancy(&world, WorkerRace::Zerg);
        assert_eq!(
            (lines[0].assigned, lines[1].assigned, lines[1].in_transit),
            (3, 1, 1)
        );

        world.tick += 4;
        orders.clear();
        mining.propose_expansion(&world, WorkerRace::Zerg, &[], &mut orders);
        assert_eq!(orders[0].tags, [1]);
        let batch = scheduler
            .schedule(world.tick, &orders, &controlled, &HashSet::new(), None)
            .unwrap();
        mining.record_accepted(world.tick, &batch, &ack);
        world.tick += 2;
        orders.clear();
        mining.propose_expansion(&world, WorkerRace::Zerg, &[], &mut orders);
        assert!(orders.is_empty());
        mining.propose(&world, WorkerRace::Zerg, &[], &mut orders);
        assert!(!orders.iter().any(|order| order.tags.contains(&4)));
        let lines = mining.base_occupancy(&world, WorkerRace::Zerg);
        assert_eq!((lines[0].assigned, lines[1].assigned), (2, 2));
    }

    #[test]
    fn route_screen_and_worker_exclusions_leave_unsafe_or_busy_workers_alone() {
        let mut world = fixture();
        let mut expansion = Expansion::default();
        world.allies.get_mut(&101).unwrap().progress = 0.8;
        assert_eq!(
            expansion.propose(&world, WorkerRace::Zerg, &HashSet::new()),
            None
        );
        world.allies.get_mut(&101).unwrap().progress = 1.0;
        world.enemies.insert(300, unit(300, 49, 18., 5.));
        assert_eq!(
            expansion.propose(&world, WorkerRace::Zerg, &HashSet::new()),
            None
        );
        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().buffs.push(271);
        world.allies.get_mut(&2).unwrap().orders.push(Order {
            ability: 23,
            target: 300,
            point: None,
        });
        assert_eq!(
            expansion.propose(&world, WorkerRace::Zerg, &HashSet::from([3, 4])),
            None
        );
        assert_eq!(
            expansion.propose(&world, WorkerRace::Zerg, &HashSet::from([4])),
            Some((3, 11))
        );
    }

    #[test]
    fn saturated_main_and_oversaturated_natural_send_a_natural_miner_to_the_third() {
        for (race, hall, worker, gather) in [
            (WorkerRace::Terran, 132, 45, 295),
            (WorkerRace::Protoss, 59, 84, 298),
            (WorkerRace::Zerg, 100, 104, 1183),
        ] {
            let mut world = fixture();
            add_third_base(&mut world);
            for tag in [100, 101, 102] {
                world.allies.get_mut(&tag).unwrap().kind = hall;
            }
            world.allies.remove(&4);
            world.allies.get_mut(&3).unwrap().x = 31.;
            world.allies.get_mut(&3).unwrap().orders[0].target = 11;
            for tag in [5, 6] {
                let mut miner = world.allies[&3].clone();
                miner.tag = tag;
                world.allies.insert(tag, miner);
            }
            for tag in [1, 2, 3, 5, 6] {
                let miner = world.allies.get_mut(&tag).unwrap();
                miner.kind = worker;
                miner.orders[0].ability = gather;
            }

            let mut expansion = Expansion::default();
            assert_eq!(
                expansion.propose(&world, race, &HashSet::new()),
                Some((3, 12))
            );
            expansion.record(world.tick, 3, 12);
            world.tick += 1;
            let lines = expansion.occupancy(&world, race);
            assert_eq!(
                lines.iter().map(|line| line.assigned).collect::<Vec<_>>(),
                [2, 2, 1]
            );
            assert_eq!(expansion.propose(&world, race, &HashSet::new()), None);
        }
    }

    #[test]
    fn unsafe_first_destination_does_not_block_a_safe_third() {
        let mut world = fixture();
        add_third_base(&mut world);
        world.enemies.insert(300, unit(300, 49, 18., 5.));
        let mut expansion = Expansion::default();
        assert_eq!(
            expansion.propose(&world, WorkerRace::Zerg, &HashSet::new()),
            Some((4, 12))
        );
    }
}
