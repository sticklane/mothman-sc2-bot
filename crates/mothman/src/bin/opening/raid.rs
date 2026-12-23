//! Track a raid through the player's observations after native production.
use mothman::{
    actions::{Action, Target},
    perception::enemy_visible,
    scheduler::Batch,
    transport::game::Spawn,
    world::{MapInfo, Unit, World},
};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

const ENEMY_PLAYER: u32 = 2;
const RAID_GROUP: u32 = 2;
const SUPPORT_GROUP: u32 = 3;
const MINERAL_LINE_RADIUS: f32 = 8.0;

type ObservedOrder = (u32, u64, Option<(f32, f32)>);
type ObservedUnit = (u64, f32, f32, f32, f32, f32, Option<ObservedOrder>);

#[derive(Serialize)]
struct Sample(u32, Vec<ObservedUnit>, Vec<ObservedUnit>, Vec<ObservedUnit>);

#[derive(Serialize)]
pub struct Raid {
    pub center: (f32, f32),
    pub started_tick: u32,
    pub commands: u32,
    pub support_commands: u32,
    pub minimum_worker_clearance: Option<f32>,
    workers_at_start: BTreeSet<u64>,
    workers_completed: BTreeSet<u64>,
    workers_visible_at_end: usize,
    worker_deaths: BTreeMap<u64, u32>,
    guards_at_start: BTreeSet<u64>,
    guards_completed: BTreeSet<u64>,
    guards_visible_at_end: usize,
    guard_deaths: BTreeMap<u64, u32>,
    requested_raiders: u32,
    raiders_seen: BTreeSet<u64>,
    raiders_visible_at_end: usize,
    known_raider_kills: BTreeMap<u64, u32>,
    first_contact: Option<u32>,
    contact_frames: u32,
    first_guard_shot: Option<u32>,
    first_raider_shot: Option<u32>,
    first_observed_raider_threat: Option<(u32, u64, u64)>,
    samples: Vec<Sample>,
    first_order: Option<u32>,
    orders: Vec<Value>,
    support_orders: Vec<Value>,
    #[serde(skip)]
    worker_kind: u32,
    #[serde(skip)]
    raider_cooldowns: BTreeMap<u64, f32>,
    #[serde(skip)]
    combat_kind: u32,
    #[serde(skip)]
    additional_kind: Option<u32>,
    #[serde(skip)]
    raider_kind: u32,
    #[serde(skip)]
    previous_cooldown: BTreeMap<u64, f32>,
    #[serde(skip)]
    existing_enemies: BTreeSet<u64>,
    #[serde(skip)]
    last_tick: u32,
}

impl Raid {
    pub fn start(
        world: &World,
        worker: u32,
        combat: u32,
        additional_kind: Option<u32>,
        raider_kind: u32,
        number: u32,
    ) -> Result<(Self, Spawn), &'static str> {
        if worker == 0 || combat == 0 || worker == combat || raider_kind == 0 || number == 0 {
            return Err("invalid raid unit types or count");
        }
        let workers: Vec<_> = world
            .allies
            .values()
            .filter(|u| completed(u, worker) && !world.dead_units.contains(&u.tag))
            .collect();
        let (x, y) =
            mineral_line(world, &workers).ok_or("no original workers near visible minerals")?;
        let guards: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                (completed(u, combat) || additional_kind.is_some_and(|k| completed(u, k)))
                    && !world.dead_units.contains(&u.tag)
            })
            .collect();
        if guards.is_empty() {
            return Err("raid needs at least one completed combat unit");
        }
        let workers_at_start: BTreeSet<_> = workers.iter().map(|u| u.tag).collect();
        let guards_at_start: BTreeSet<_> = guards.iter().map(|u| u.tag).collect();
        let spawn = Spawn {
            kind: raider_kind,
            owner: ENEMY_PLAYER,
            x,
            y,
            count: number,
        };
        Ok((
            Self {
                center: (x, y),
                started_tick: world.tick,
                commands: 0,
                support_commands: 0,
                minimum_worker_clearance: None,
                workers_completed: workers_at_start.clone(),
                workers_at_start,
                workers_visible_at_end: workers.len(),
                worker_deaths: BTreeMap::new(),
                guards_completed: guards_at_start.clone(),
                guards_at_start,
                guards_visible_at_end: guards.len(),
                guard_deaths: BTreeMap::new(),
                requested_raiders: number,
                raiders_seen: BTreeSet::new(),
                raiders_visible_at_end: 0,
                known_raider_kills: BTreeMap::new(),
                first_contact: None,
                contact_frames: 0,
                first_guard_shot: None,
                first_raider_shot: None,
                first_observed_raider_threat: None,
                samples: vec![Sample(
                    world.tick,
                    unit_samples(guards.iter().copied()),
                    Vec::new(),
                    unit_samples(workers.iter().copied()),
                )],
                first_order: None,
                orders: Vec::new(),
                support_orders: Vec::new(),
                worker_kind: worker,
                raider_cooldowns: BTreeMap::new(),
                combat_kind: combat,
                additional_kind,
                raider_kind,
                previous_cooldown: guards.iter().map(|u| (u.tag, u.cooldown)).collect(),
                existing_enemies: world.enemies.keys().copied().collect(),
                last_tick: world.tick,
            },
            spawn,
        ))
    }

    pub fn all_seen(&self) -> bool {
        self.raiders_seen.len() == self.requested_raiders as usize
    }

    /// Move the spawn to a visible, walkable edge of the same mineral line.
    /// The line center stays fixed for camera focus and raider association.
    pub fn approach(
        &mut self,
        spawn: &mut Spawn,
        world: &World,
        map: &MapInfo,
    ) -> Result<(), &'static str> {
        let (x, y) = self
            .approach_point(spawn.kind, world, |x, y| {
                world.visibility(x, y) == Some(2) && map.pathable(x, y)
            })
            .ok_or("no visible, walkable raid approach clear of the mineral line")?;
        spawn.x = x;
        spawn.y = y;
        Ok(())
    }

    fn approach_point(
        &self,
        raider_kind: u32,
        world: &World,
        usable: impl Fn(f32, f32) -> bool,
    ) -> Option<(f32, f32)> {
        let (cx, cy) = self.center;
        let workers: Vec<_> = world
            .allies
            .values()
            .filter(|u| completed(u, self.worker_kind) && !world.dead_units.contains(&u.tag))
            .collect();
        let blockers: Vec<_> = world
            .neutral
            .values()
            .chain(
                world
                    .allies
                    .values()
                    .chain(world.enemies.values())
                    .filter(|u| u.health > 0.0),
            )
            .filter(|u| !u.flying && !world.dead_units.contains(&u.tag))
            .collect();
        // A matching visible unit supplies the actual footprint when available.
        // Otherwise use a half-tile placement margin and measure after spawning.
        let radius = blockers
            .iter()
            .filter(|u| u.kind == raider_kind)
            .map(|u| u.radius)
            .filter(|r| r.is_finite() && *r > 0.0)
            .reduce(f32::max)
            .unwrap_or(0.5);
        // An earlier building can close the approach near the original
        // anchor. Keep the same clearance from workers and check the rest
        // of this line before giving up. Prefer the original local search.
        let limit = (MINERAL_LINE_RADIUS * 2.) as i32;
        let mut best = None;
        for dx in -limit..=limit {
            for dy in -limit..=limit {
                let (dx, dy) = (dx as f32 * 0.5, dy as f32 * 0.5);
                let offset = dx.hypot(dy);
                if offset + radius > MINERAL_LINE_RADIUS {
                    continue;
                }
                let (x, y) = (cx + dx, cy + dy);
                let nearest = workers
                    .iter()
                    .map(|u| (u.x - x).hypot(u.y - y))
                    .reduce(f32::min)?;
                if !(2.0..=3.0).contains(&nearest)
                    || ![
                        (0.0, 0.0),
                        (radius, 0.0),
                        (-radius, 0.0),
                        (0.0, radius),
                        (0.0, -radius),
                    ]
                    .into_iter()
                    .all(|(a, b)| usable(x + a, y + b))
                    || blockers.iter().any(|u| {
                        let footprint = if u.radius > 0.0 { u.radius } else { 0.5 };
                        (u.x - x).hypot(u.y - y) <= footprint + radius
                    })
                {
                    continue;
                }
                let score = (offset > 3.0, (nearest - 2.5).abs());
                if best.is_none_or(|(current, _)| score < current) {
                    best = Some((score, (x, y)));
                }
            }
        }
        best.map(|(_, point)| point)
    }

    pub fn worker_losses(&self) -> u32 {
        self.worker_deaths.len() as u32
    }

    /// Includes reinforcements that later went missing or died.
    pub fn new_workers(&self) -> Vec<u64> {
        self.workers_completed
            .difference(&self.workers_at_start)
            .copied()
            .collect()
    }

    pub fn guards(&self, world: &World) -> Vec<u64> {
        let mut guards: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                (completed(u, self.combat_kind)
                    || self.additional_kind.is_some_and(|k| completed(u, k)))
                    && !self.guard_deaths.contains_key(&u.tag)
                    && !world.dead_units.contains(&u.tag)
            })
            .map(|u| u.tag)
            .collect();
        guards.sort_unstable();
        guards
    }

    pub fn observe(&mut self, world: &World) {
        if world.tick <= self.last_tick {
            return;
        }
        let first_after_spawn = self.last_tick == self.started_tick;
        self.last_tick = world.tick;
        let workers: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                completed(u, self.worker_kind)
                    && !world.dead_units.contains(&u.tag)
                    && !self.worker_deaths.contains_key(&u.tag)
            })
            .collect();
        self.workers_completed.extend(workers.iter().map(|u| u.tag));
        self.workers_visible_at_end = workers.len();
        let guards = self.guards(world);
        self.guards_completed.extend(guards.iter().copied());
        self.guards_visible_at_end = guards.len();
        let mut cooldowns = BTreeMap::new();
        for &tag in &guards {
            let cooldown = world.allies[&tag].cooldown;
            if cooldown > 0.0 && cooldown > self.previous_cooldown.get(&tag).copied().unwrap_or(0.0)
            {
                self.first_guard_shot.get_or_insert(world.tick);
            }
            cooldowns.insert(tag, cooldown);
        }
        self.previous_cooldown = cooldowns;

        let mut visible_raiders = Vec::new();
        for unit in world.enemies.values() {
            if unit.kind != self.raider_kind
                || unit.health <= 0.0
                || unit.hallucination
                || self.existing_enemies.contains(&unit.tag)
                || world.dead_units.contains(&unit.tag)
                || !enemy_visible(world, unit)
            {
                continue;
            }
            if !self.raiders_seen.contains(&unit.tag)
                && (unit.x - self.center.0).hypot(unit.y - self.center.1) > MINERAL_LINE_RADIUS
            {
                continue;
            }
            visible_raiders.push(unit);
        }
        if first_after_spawn {
            self.minimum_worker_clearance = visible_raiders
                .iter()
                .flat_map(|raider| {
                    workers
                        .iter()
                        .map(move |worker| distance(raider, worker) - raider.radius - worker.radius)
                })
                .filter(|clearance| clearance.is_finite())
                .reduce(f32::min);
        }
        self.raiders_visible_at_end = visible_raiders.len();
        if !visible_raiders.is_empty() {
            self.first_contact.get_or_insert(world.tick);
            self.contact_frames += 1;
        }

        visible_raiders.sort_unstable_by_key(|unit| unit.tag);
        let mut raider_cooldowns = BTreeMap::new();
        for unit in &visible_raiders {
            let first_seen = self.raiders_seen.insert(unit.tag);
            let rose = self
                .raider_cooldowns
                .get(&unit.tag)
                .is_some_and(|&previous| unit.cooldown > previous);
            if unit.cooldown > 0.0 && (first_seen || rose) {
                self.first_raider_shot.get_or_insert(world.tick);
            }
            raider_cooldowns.insert(unit.tag, unit.cooldown);
            if let Some(order) = unit.orders.first()
                && matches!(order.ability, 23 | 3674)
                && world.allies.get(&order.target).is_some_and(|target| {
                    target.health > 0.0
                        && (target.kind == self.worker_kind || guards.contains(&target.tag))
                })
            {
                self.first_observed_raider_threat.get_or_insert((
                    world.tick,
                    unit.tag,
                    order.target,
                ));
            }
        }
        self.raider_cooldowns = raider_cooldowns;
        self.samples.push(Sample(
            world.tick,
            unit_samples(guards.iter().map(|tag| &world.allies[tag])),
            unit_samples(visible_raiders),
            unit_samples(workers),
        ));

        for &tag in &world.dead_units {
            if self.workers_completed.contains(&tag) {
                self.worker_deaths.entry(tag).or_insert(world.tick);
            }
            if self.guards_completed.contains(&tag) {
                self.guard_deaths.entry(tag).or_insert(world.tick);
            }
            if self.raiders_seen.contains(&tag) {
                self.known_raider_kills.entry(tag).or_insert(world.tick);
            }
        }
    }

    pub fn record(&mut self, tick: u32, batch: &Batch) {
        for (action, origin) in batch.actions().iter().zip(batch.origins()) {
            if let (
                Action::UnitCommand {
                    ability,
                    target,
                    tags,
                    queue,
                },
                Some(origin),
            ) = (action, origin)
            {
                let (commands, orders) = match origin.source {
                    RAID_GROUP => {
                        self.first_order.get_or_insert(tick);
                        (&mut self.commands, &mut self.orders)
                    }
                    SUPPORT_GROUP => (&mut self.support_commands, &mut self.support_orders),
                    _ => continue,
                };
                *commands += 1;
                let target = match target {
                    Target::None => Value::Null,
                    Target::Unit(tag) => json!(tag),
                    Target::Point { x, y } => json!([x, y]),
                };
                orders.push(json!([tick, ability, tags, target, queue]));
            }
        }
    }
}

fn unit_samples<'a>(units: impl IntoIterator<Item = &'a Unit>) -> Vec<ObservedUnit> {
    let mut samples: Vec<_> = units
        .into_iter()
        .map(|unit| {
            let order = unit
                .orders
                .first()
                .map(|order| (order.ability, order.target, order.point));
            (
                unit.tag,
                unit.x,
                unit.y,
                unit.health,
                unit.shield,
                unit.cooldown,
                order,
            )
        })
        .collect();
    samples.sort_unstable_by_key(|unit| unit.0);
    samples
}

fn completed(unit: &Unit, kind: u32) -> bool {
    unit.kind == kind && unit.health > 0.0 && unit.progress >= 1.0 && !unit.hallucination
}

fn distance(a: &Unit, b: &Unit) -> f32 {
    (a.x - b.x).hypot(a.y - b.y)
}

fn mineral_line(world: &World, workers: &[&Unit]) -> Option<(f32, f32)> {
    let patches: Vec<_> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0)
        .collect();
    let associated: Vec<_> = workers
        .iter()
        .filter_map(|&worker| {
            let patch = worker
                .orders
                .first()
                .and_then(|order| world.neutral.get(&order.target))
                .filter(|patch| patch.mineral_contents > 0)
                .or_else(|| {
                    patches
                        .iter()
                        .copied()
                        .filter(|patch| distance(worker, patch) <= MINERAL_LINE_RADIUS)
                        .min_by(|a, b| {
                            distance(worker, a)
                                .total_cmp(&distance(worker, b))
                                .then_with(|| a.tag.cmp(&b.tag))
                        })
                })?;
            Some((worker, patch))
        })
        .collect();

    let &(_, busiest) = associated.iter().max_by_key(|(_, patch)| {
        let workers_near_line = associated
            .iter()
            .filter(|(_, assigned)| distance(patch, assigned) <= MINERAL_LINE_RADIUS)
            .count();
        (workers_near_line, std::cmp::Reverse(patch.tag))
    })?;
    // Spawn on a worker's observed ground position rather than inside a
    // mineral patch. The API has no placement map at this point.
    associated
        .iter()
        .filter(|(_, patch)| distance(patch, busiest) <= MINERAL_LINE_RADIUS)
        .map(|(worker, _)| *worker)
        .min_by(|a, b| {
            distance(a, busiest)
                .total_cmp(&distance(b, busiest))
                .then_with(|| a.tag.cmp(&b.tag))
        })
        .map(|worker| (worker.x, worker.y))
}

// Compare the initial and contact observations across fresh SC2 runs. An identical
// seed alone cannot guarantee the same mining assignments or combat positions.
pub fn snapshot(world: &World) -> Value {
    let units = |side: &std::collections::HashMap<u64, Unit>| {
        side.iter()
            .map(|(tag, u)| {
                let orders = u
                    .orders
                    .iter()
                    .map(|o| (o.ability, o.target, o.point))
                    .collect::<Vec<_>>();
                (
                    *tag,
                    (
                        u.kind,
                        u.x,
                        u.y,
                        u.health,
                        u.shield,
                        u.energy,
                        u.progress,
                        u.cooldown,
                        u.buffs.clone(),
                        orders,
                    ),
                )
            })
            .collect::<std::collections::BTreeMap<_, _>>()
    };
    json!({"tick":world.tick,"minerals":world.minerals,"gas":world.vespene,
        "allies":units(&world.allies),"enemies":units(&world.enemies),"score":world.score})
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Order;

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y: 10.0,
            health: 45.0,
            progress: 1.0,
            ..Unit::default()
        }
    }

    fn opening() -> World {
        let mut world = World {
            tick: 80,
            ..World::default()
        };
        for (tag, x) in [(10, 11.0), (11, 13.0), (12, 42.0)] {
            let patch = Unit {
                mineral_contents: 600,
                ..unit(tag, 341, x)
            };
            world.neutral.insert(tag, patch);
            let mut worker = unit(tag - 9, 45, x - 1.0);
            worker.orders.push(Order {
                target: tag,
                ..Order::default()
            });
            world.allies.insert(worker.tag, worker);
        }
        world.allies.insert(4, unit(4, 48, 20.0));
        world.allies.insert(
            5,
            Unit {
                progress: 0.5,
                ..unit(5, 48, 20.0)
            },
        );
        world
    }

    #[test]
    fn anchors_an_enemy_spawn_to_busiest_original_worker_line() {
        let world = opening();
        let (raid, spawn) = Raid::start(&world, 45, 48, None, 49, 3).unwrap();
        assert_eq!((spawn.owner, spawn.kind, spawn.count), (2, 49, 3));
        assert_eq!((spawn.x, spawn.y), (10.0, 10.0));
        assert_eq!(raid.guards(&world), [4]);
        assert_eq!(raid.workers_at_start, BTreeSet::from([1, 2, 3]));
        assert!(Raid::start(&world, 45, 311, None, 49, 3).is_err());
    }

    #[test]
    fn approach_stays_on_the_original_line_and_rejects_blocked_ground() {
        let mut world = opening();
        let (raid, spawn) = Raid::start(&world, 45, 48, None, 49, 3).unwrap();
        world.neutral.insert(
            50,
            Unit {
                radius: 1.0,
                ..unit(50, 342, 7.5)
            },
        );
        let open = |x, y| x >= 8.0 && y >= 8.0;
        let point = raid.approach_point(spawn.kind, &world, open).unwrap();
        assert_eq!(raid.approach_point(spawn.kind, &world, open), Some(point));
        assert!((2.0..=3.0).contains(&(point.0 - 10.0).hypot(point.1 - 10.0)));
        assert!((point.0 - 7.5).hypot(point.1 - 10.0) > 1.5);
        assert_eq!(raid.center, (10.0, 10.0));
        assert!(
            raid.approach_point(spawn.kind, &world, |_, _| false)
                .is_none()
        );
    }

    #[test]
    fn approach_can_go_around_a_blocked_anchor_on_the_same_line() {
        let mut world = opening();
        let (raid, spawn) = Raid::start(&world, 45, 48, None, 49, 1).unwrap();
        let worker = world.allies.get_mut(&2).unwrap();
        worker.x = 13.;
        worker.y = 10.;
        let point = raid
            .approach_point(spawn.kind, &world, |x, _| x >= 14.0)
            .unwrap();
        assert!((point.0 - raid.center.0).hypot(point.1 - raid.center.1) < MINERAL_LINE_RADIUS);
        assert!((2.0..=3.0).contains(&(point.0 - 13.).hypot(point.1 - 10.)));
        assert!(
            raid.approach_point(spawn.kind, &world, |x, _| x >= 19.)
                .is_none()
        );
    }

    #[test]
    fn clearance_uses_actual_radii_only_on_first_observation() {
        let mut world = opening();
        world.allies.get_mut(&2).unwrap().radius = 0.25;
        let (mut raid, _) = Raid::start(&world, 45, 48, None, 49, 2).unwrap();
        world.tick = 84;
        world.enemies.insert(
            20,
            Unit {
                radius: 0.5,
                ..unit(20, 49, 13.0)
            },
        );
        world.enemies.insert(21, unit(21, 49, 15.0));
        raid.observe(&world);
        assert_eq!(raid.minimum_worker_clearance, Some(0.25));
        world.tick = 88;
        world.enemies.get_mut(&20).unwrap().x = 12.0;
        raid.observe(&world);
        assert_eq!(raid.minimum_worker_clearance, Some(0.25));
    }

    #[test]
    fn tracks_new_guards_and_requires_death_evidence_after_visibility_loss() {
        let mut world = opening();
        world.enemies.insert(19, unit(19, 49, 10.0));
        let (mut raid, _) = Raid::start(&world, 45, 48, None, 49, 3).unwrap();
        world.tick = 84;
        world.enemies.insert(20, unit(20, 49, 12.0));
        world.enemies.insert(21, unit(21, 49, 50.0));
        world.allies.get_mut(&5).unwrap().progress = 1.0;
        world.allies.get_mut(&4).unwrap().cooldown = 10.0;
        raid.observe(&world);
        assert_eq!(raid.first_contact, Some(84));
        assert_eq!(raid.first_guard_shot, Some(84));
        assert_eq!(raid.guards(&world), [4, 5]);

        world.tick = 88;
        world.enemies.remove(&20);
        world.allies.remove(&1);
        raid.observe(&world);
        assert_eq!(raid.raiders_visible_at_end, 0);
        assert!(raid.known_raider_kills.is_empty());
        assert!(raid.worker_deaths.is_empty());

        world.tick = 92;
        world.dead_units = vec![1, 4, 19, 20, 21];
        raid.observe(&world);
        assert_eq!(raid.guards(&world), [5]);
        assert_eq!(raid.guard_deaths, BTreeMap::from([(4, 92)]));
        assert_eq!(raid.worker_deaths, BTreeMap::from([(1, 92)]));
        assert_eq!(raid.known_raider_kills, BTreeMap::from([(20, 92)]));
        assert_eq!(raid.contact_frames, 1);
    }
    #[test]
    fn counts_completed_reinforcements_and_only_confirms_explicit_deaths() {
        let mut world = opening();
        let (mut raid, _) = Raid::start(&world, 45, 48, None, 49, 1).unwrap();
        world.tick = 84;
        world.allies.insert(6, unit(6, 45, 10.0));
        world.allies.insert(
            7,
            Unit {
                progress: 0.9,
                ..unit(7, 45, 10.0)
            },
        );
        world.allies.get_mut(&5).unwrap().progress = 1.0;
        raid.observe(&world);
        assert_eq!(raid.workers_at_start, BTreeSet::from([1, 2, 3]));
        assert_eq!(raid.workers_completed, BTreeSet::from([1, 2, 3, 6]));
        assert_eq!(raid.workers_visible_at_end, 4);
        assert_eq!(raid.guards_at_start, BTreeSet::from([4]));
        assert_eq!(raid.guards_completed, BTreeSet::from([4, 5]));
        assert_eq!(raid.guards_visible_at_end, 2);
        let sample = raid.samples.last().unwrap();
        assert_eq!(sample.1.iter().map(|u| u.0).collect::<Vec<_>>(), [4, 5]);
        assert_eq!(
            sample.3.iter().map(|u| u.0).collect::<Vec<_>>(),
            [1, 2, 3, 6]
        );

        world.tick = 88;
        world.allies.remove(&6);
        world.allies.remove(&5);
        world.allies.remove(&7);
        raid.observe(&world);
        assert_eq!(raid.workers_visible_at_end, 3);
        assert_eq!(raid.guards_visible_at_end, 1);
        assert!(raid.worker_deaths.is_empty());
        assert!(raid.guard_deaths.is_empty());

        world.tick = 92;
        world.allies.insert(6, unit(6, 45, 10.0));
        world.allies.insert(5, unit(5, 48, 10.0));
        raid.observe(&world);
        assert_eq!(raid.workers_visible_at_end, 4);
        assert_eq!(raid.guards_visible_at_end, 2);

        world.tick = 96;
        world.dead_units = vec![1, 5, 6, 7];
        raid.observe(&world);
        assert_eq!(raid.worker_deaths, BTreeMap::from([(1, 96), (6, 96)]));
        assert_eq!(raid.worker_losses(), 2);
        assert_eq!(raid.new_workers(), [6]);
        assert_eq!(raid.guard_deaths, BTreeMap::from([(5, 96)]));
        assert_eq!(raid.workers_visible_at_end, 2);
        assert_eq!(raid.guards_visible_at_end, 1);

        world.tick = 100;
        world.dead_units.clear();
        raid.observe(&world);
        let report = serde_json::to_value(&raid).unwrap();
        assert_eq!(report["workers_at_start"], serde_json::json!([1, 2, 3]));
        assert_eq!(report["workers_completed"], serde_json::json!([1, 2, 3, 6]));
        assert_eq!(report["workers_visible_at_end"], 2);
        assert_eq!(report["guards_at_start"], serde_json::json!([4]));
        assert_eq!(report["guards_completed"], serde_json::json!([4, 5]));
        assert_eq!(report["guards_visible_at_end"], 1);
    }

    #[test]
    fn samples_visible_threats_and_routes_worker_commands_separately() {
        use mothman::{
            arbitration::Intent,
            scheduler::{Candidate, Caps, Scheduler},
        };
        use std::num::NonZeroU32;

        let mut world = opening();
        let (mut raid, _) = Raid::start(&world, 45, 48, None, 49, 1).unwrap();
        world.tick = 84;
        world.enemies.insert(
            20,
            Unit {
                shield: 5.0,
                cooldown: 10.0,
                orders: vec![Order {
                    ability: 23,
                    target: 1,
                    point: None,
                }],
                ..unit(20, 49, 12.0)
            },
        );
        world.allies.get_mut(&1).unwrap().health -= 5.0;
        raid.observe(&world);
        let proposal = |source, tag| Candidate {
            source,
            intent: Intent::Routine,
            ability: 23,
            target: Target::Unit(20),
            tags: vec![tag],
            value: 1,
            events: NonZeroU32::MIN,
        };
        let batch = Scheduler::new(Caps {
            apm: 540.0,
            epm: 260.0,
            burst_apm: 900.0,
        })
        .unwrap()
        .schedule(
            84,
            &[proposal(2, 4), proposal(3, 1), proposal(5, 2)],
            &[1, 2, 4].into_iter().collect(),
            &Default::default(),
            None,
        )
        .unwrap();
        raid.record(84, &batch);

        let report = serde_json::to_value(&raid).unwrap();
        assert_eq!(report["commands"], 1);
        assert_eq!(report["support_commands"], 1);
        assert_eq!(report["orders"][0], json!([84, 23, [4], 20, false]));
        assert_eq!(report["support_orders"][0], json!([84, 23, [1], 20, false]));
        assert_eq!(report["first_raider_shot"], 84);
        assert_eq!(report["first_observed_raider_threat"], json!([84, 20, 1]));
        assert_eq!(report["samples"][0][3][0][3], 45.0);
        assert_eq!(report["samples"][1][3][0][3], 40.0);
        assert_eq!(
            report["samples"][1][2][0],
            json!([20, 12.0, 10.0, 45.0, 5.0, 10.0, [23, 1, null]])
        );
    }
}
