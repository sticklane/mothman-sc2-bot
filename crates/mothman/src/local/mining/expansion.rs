//! Route surplus mineral workers between completed resource lines.

use crate::{
    economy::WorkerRace,
    perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS},
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap, HashSet};

const PATCH_LIMIT: usize = 8;
const WORKERS_PER_PATCH: u32 = 2;
const CONFIRM_LOOPS: u32 = 8;
// Ten seconds of fog can hide a force that just destroyed the source of vision.
const CONTACT_LOOPS: u32 = 224;
const ROUTE_RETRY_LOOPS: u32 = 24;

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
    // Acknowledged inter-base orders, retained only during the trip.
    travelling: BTreeMap<u64, u64>,
    pending: HashMap<u64, (u32, u64)>,
    tick: Option<u32>,
    proposed_tick: Option<u32>,
    retry: HashMap<(u64, u64), u32>,
    hazards: HashMap<u64, (f32, f32, u32)>,
}

struct Transfer<'a> {
    worker: &'a Unit,
    patch: &'a Unit,
    destination: &'a Unit,
    origin: u64,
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
        self.travelling.insert(worker, patch);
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
                order
                    .target_tag()
                    .filter(|tag| is_gather(order.ability) && patches.contains_key(tag))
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

    // Only an unbroken expansion gather is ours to redirect.
    pub(super) fn divert(
        &mut self,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        excluded: &HashSet<u64>,
    ) -> Vec<(u64, u64)> {
        if self.tick.is_some_and(|t| world.tick < t) {
            self.travelling.clear();
        }
        self.travelling.retain(|tag, target| {
            let Some(w) = world.allies.get(tag) else {
                return false;
            };
            let [order] = w.orders.as_slice() else {
                return false;
            };
            ready(w, *tag)
                && w.kind == worker_kind(race)
                && !w.lifted()
                && !carrying(w)
                && !world.dead_units.contains(tag)
                && is_gather(order.ability)
                && order.targets_unit(*target)
                && world.neutral.get(target).is_some_and(|p| {
                    p.mineral_contents > 0 && distance2(w, p) > MINERAL_RADIUS.powi(2)
                })
        });
        if self.travelling.is_empty() || world.enemies.is_empty() {
            return vec![];
        }
        let census = self.census(world, race);
        let mut out = Vec::new();
        for (&tag, patch) in &self.travelling {
            if excluded.contains(&tag) {
                continue;
            }
            let Some(&(job, idx)) = census.patches.get(patch) else {
                continue;
            };
            let worker = &world.allies[&tag];
            let hall = census.bases[idx];
            if !super::exposed(world, data, hall, job) {
                continue;
            }
            // A safe oversaturated line is preferable to an open job under fire.
            let best = census
                .patches
                .values()
                .filter(|&&(p, i)| {
                    i != idx
                        && safe_route(world, worker, p)
                        && safe_route(world, worker, census.bases[i])
                })
                .min_by(|(a, _), (b, _)| {
                    distance2(worker, a)
                        .total_cmp(&distance2(worker, b))
                        .then(a.tag.cmp(&b.tag))
                });
            if let Some((p, _)) = best {
                out.push((tag, p.tag));
            }
        }
        out
    }

    pub(super) fn transfer(
        &mut self,
        world: &World,
        race: WorkerRace,
        excluded: &HashSet<u64>,
        path: impl FnOnce(u64, (f32, f32)) -> Result<f32, Box<dyn std::error::Error>>,
    ) -> Result<Option<(u64, u64)>, Box<dyn std::error::Error>> {
        let Some(t) = self.select(world, race, excluded) else {
            return Ok(None);
        };
        if !self.hazards.is_empty() {
            // Mineral centers are unpathable. Sample the approach on the drop-off side.
            let d = distance2(t.destination, t.patch).sqrt() as f32;
            let offset = 1.75_f32.min(d * 0.5);
            if offset <= 0. {
                return Ok(None);
            }
            let edge = (
                t.patch.x + (t.destination.x - t.patch.x) * offset / d,
                t.patch.y + (t.destination.y - t.patch.y) * offset / d,
            );
            let length = path(t.worker.tag, edge)?;
            // For a path entering an enemy's radius, the sum of distances to
            // that enemy cannot exceed path length plus twice the radius.
            let unsafe_route = self.hazards.values().any(|&(x, y, _)| {
                let dist = |u: &Unit| (u.x - x).hypot(u.y - y);
                dist(t.worker) + dist(t.patch) <= length + offset + 2. * MINERAL_RADIUS as f32
            });
            if !length.is_finite() || length <= 0. || unsafe_route {
                // Budget one SC2 query per step. Try another pair next step.
                self.retry.insert(
                    (t.origin, t.destination.tag),
                    world.tick.saturating_add(ROUTE_RETRY_LOOPS),
                );
                return Ok(None);
            }
        }
        Ok(Some((t.worker.tag, t.patch.tag)))
    }

    fn select<'a>(
        &mut self,
        world: &'a World,
        race: WorkerRace,
        excluded: &HashSet<u64>,
    ) -> Option<Transfer<'a>> {
        if self.tick.is_some_and(|tick| world.tick < tick) {
            *self = Self::default();
        }
        self.tick = Some(world.tick);
        self.hazards.retain(|tag, &mut (x, y, tick)| {
            world.tick - tick <= CONTACT_LOOPS
                && !world.dead_units.contains(tag)
                && world.visibility(x, y) != Some(2)
        });
        for e in world.enemies.values() {
            if e.health > 0. && !e.hallucination && !world.dead_units.contains(&e.tag) {
                self.hazards.insert(e.tag, (e.x, e.y, world.tick));
            }
        }
        self.retry
            .retain(|_, tick| !self.hazards.is_empty() && world.tick < *tick);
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
                        .any(|o| is_gather(o.ability) && o.targets_unit(*patch))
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
            let present = source.assigned.saturating_sub(source.in_transit);
            if source.ideal == 0 || present < source.ideal {
                continue;
            }
            let idle = unit.orders.is_empty();
            let mineral = match unit.orders.as_slice() {
                [order] => {
                    is_gather(order.ability)
                        && order
                            .target_tag()
                            .and_then(|tag| census.patches.get(&tag))
                            .is_some_and(|&(_, line)| line == origin)
                }
                _ => false,
            };
            if !idle && !(mineral && present > source.ideal) {
                continue;
            }
            for (&tag, &(patch, line)) in &census.patches {
                let load = loads.get(&tag).copied().unwrap_or_default();
                let destination = census.occupancy[line];
                if destination.assigned < destination.ideal
                    && load < WORKERS_PER_PATCH
                    && !self.retry.contains_key(&(source.base, destination.base))
                    && safe_route(world, unit, patch)
                    && safe_route(world, unit, census.bases[line])
                {
                    options.push((
                        line,
                        !idle,
                        load,
                        distance2(unit, patch),
                        unit.tag,
                        tag,
                        source.base,
                    ));
                }
            }
        }
        let (line, _, _, _, worker, patch, origin) = options.into_iter().min_by(|a, b| {
            a.0.cmp(&b.0)
                .then(a.1.cmp(&b.1))
                .then(a.2.cmp(&b.2))
                .then(a.3.total_cmp(&b.3))
                .then(a.4.cmp(&b.4))
                .then(a.5.cmp(&b.5))
        })?;
        self.proposed_tick = Some(world.tick);
        Some(Transfer {
            worker: &world.allies[&worker],
            patch: census.patches[&patch].0,
            destination: census.bases[line],
            origin,
        })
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

pub(super) fn town_hall(race: WorkerRace, kind: u32) -> bool {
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

    impl Expansion {
        fn propose(
            &mut self,
            world: &World,
            race: WorkerRace,
            excluded: &HashSet<u64>,
        ) -> Option<(u64, u64)> {
            self.select(world, race, excluded)
                .map(|t| (t.worker.tag, t.patch.tag))
        }
    }
    fn fixture() -> World {
        let gather = |tag| Unit {
            orders: vec![Order::unit(3666, 10)],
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
    fn divert_only_acknowledged_transfers_to_a_safe_line() {
        let mut world = fixture();
        let mut state = Expansion::default();
        let mut data = UnitData::default();
        let race = WorkerRace::Zerg;
        let none = HashSet::new();
        world.allies.get_mut(&1).unwrap().orders[0].target =
            crate::world::OrderTarget::from_unit_raw(11);
        world.enemies.insert(99, unit(99, 105, 31., 5.));
        data.units.insert(
            105,
            crate::world::UnitType {
                ground_range: 1.,
                ..Default::default()
            },
        );
        assert!(state.divert(&world, &data, race, &none).is_empty());
        state.record(world.tick, 1, 11);
        world.tick += 8;
        assert!(
            state
                .divert(&world, &UnitData::default(), race, &none)
                .is_empty()
        );
        world.enemies.get_mut(&99).unwrap().hallucination = true;
        assert!(state.divert(&world, &data, race, &none).is_empty());
        world.enemies.get_mut(&99).unwrap().hallucination = false;
        assert!(
            state
                .divert(&world, &data, race, &HashSet::from([1]))
                .is_empty()
        );
        world.enemies.insert(98, unit(98, 105, 5., 5.));
        assert!(state.divert(&world, &data, race, &none).is_empty());
        world.enemies.remove(&98);
        assert_eq!(state.divert(&world, &data, race, &none), [(1, 10)]);
        world.allies.remove(&100);
        assert!(state.divert(&world, &data, race, &none).is_empty());
    }

    #[test]
    fn arrival_or_superseding_orders_end_transfer_ownership() {
        for reason in ["arrival", "other target", "queued", "move", "carrying"] {
            let mut world = fixture();
            let mut state = Expansion::default();
            state.record(world.tick, 1, 11);
            world.tick += 8;
            let w = world.allies.get_mut(&1).unwrap();
            w.orders[0].target = crate::world::OrderTarget::from_unit_raw(11);
            match reason {
                "arrival" => w.x = 30.,
                "other target" => w.orders[0].target = crate::world::OrderTarget::from_unit_raw(10),
                "queued" => w.orders.push(Order::unit(3666, 10)),
                "move" => w.orders[0].ability = 16,
                "carrying" => w.buffs.push(271),
                _ => unreachable!(),
            }
            state.divert(
                &world,
                &UnitData::default(),
                WorkerRace::Zerg,
                &HashSet::new(),
            );
            assert!(state.travelling.is_empty(), "{reason}");
        }
    }

    #[test]
    fn idle_worker_goes_first_and_accepted_transfers_fill_natural_capacity() {
        let mut world = fixture();
        let mut mining = Mining::default();
        let mut orders = Vec::new();
        mining
            .propose_expansion(
                &world,
                &UnitData::default(),
                WorkerRace::Zerg,
                &[],
                &mut orders,
                |_, _| unreachable!(),
            )
            .unwrap();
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
        mining
            .propose_expansion(
                &world,
                &UnitData::default(),
                WorkerRace::Zerg,
                &[],
                &mut orders,
                |_, _| unreachable!(),
            )
            .unwrap();
        assert_eq!(orders[0].tags, [1]);
        let batch = scheduler
            .schedule(world.tick, &orders, &controlled, &HashSet::new(), None)
            .unwrap();
        mining.record_accepted(world.tick, &batch, &ack);
        world.tick += 2;
        orders.clear();
        mining
            .propose_expansion(
                &world,
                &UnitData::default(),
                WorkerRace::Zerg,
                &[],
                &mut orders,
                |_, _| unreachable!(),
            )
            .unwrap();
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
        world
            .allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(Order::unit(23, 300));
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
            world.allies.get_mut(&3).unwrap().orders[0].target =
                crate::world::OrderTarget::from_unit_raw(11);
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
    fn arriving_evacuees_do_not_displace_settled_miners() {
        let mut world = fixture();
        world.allies.remove(&4);
        world.allies.get_mut(&3).unwrap().x = 24.;
        let mut e = Expansion::default();
        assert_eq!(e.occupancy(&world, WorkerRace::Zerg)[0].in_transit, 1);
        assert_eq!(e.propose(&world, WorkerRace::Zerg, &HashSet::new()), None);
        world.allies.get_mut(&3).unwrap().x = 5.;
        assert!(
            e.propose(&world, WorkerRace::Zerg, &HashSet::new())
                .is_some()
        );
    }

    #[test]
    fn detour_rejection_leaves_an_alternate_route_next_step() {
        let mut world = fixture();
        add_third_base(&mut world);
        world.enemies.insert(300, unit(300, 48, 32., 24.));
        let mut e = Expansion::default();
        let excluded = HashSet::new();
        let race = WorkerRace::Zerg;
        let result = e
            .transfer(&world, race, &excluded, |worker, point| {
                assert_eq!(worker, 4);
                assert_eq!(point, (31., 5.5));
                Ok(55.)
            })
            .unwrap();
        assert!(result.is_none());
        world.tick += 4;
        assert_eq!(
            e.transfer(&world, race, &excluded, |_, point| {
                assert_eq!(point, (5., 31.5));
                Ok(27.)
            })
            .unwrap(),
            Some((4, 12))
        );
    }

    #[test]
    fn fog_does_not_immediately_reopen_a_dangerous_transfer() {
        for dead in [true, false] {
            let mut world = fixture();
            let mut e = Expansion::default();
            world.enemies.insert(300, unit(300, 48, 18., 5.));
            let excluded = HashSet::new();
            let race = WorkerRace::Zerg;
            assert_eq!(
                e.transfer(&world, race, &excluded, |_, _| unreachable!())
                    .unwrap(),
                None
            );
            world.enemies.clear();
            world.tick += 4;
            assert_eq!(
                e.transfer(&world, race, &excluded, |_, _| Ok(26.)).unwrap(),
                None
            );
            if dead {
                world.dead_units.push(300);
            } else {
                world.tick += CONTACT_LOOPS;
            }
            world.tick += 4;
            assert_eq!(
                e.transfer(&world, race, &excluded, |_, _| unreachable!())
                    .unwrap(),
                Some((4, 11))
            );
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
