//! Track a raid through the player's observations after native production.
use mothman::{
    actions::{Action, Target},
    perception::enemy_visible,
    scheduler::Batch,
    transport::game::Spawn,
    world::{Unit, World},
};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

const ENEMY_PLAYER: u32 = 2;
const RAID_GROUP: u32 = 2;
const MINERAL_LINE_RADIUS: f32 = 8.0;

#[derive(Serialize)]
pub struct Raid {
    pub center: (f32, f32),
    pub started_tick: u32,
    pub commands: u32,
    workers_at_start: BTreeSet<u64>,
    workers_visible_at_end: usize,
    worker_deaths: BTreeMap<u64, u32>,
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
    first_order: Option<u32>,
    orders: Vec<Value>,
    #[serde(skip)]
    combat_kind: u32,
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
        raider_kind: u32,
        number: u32,
    ) -> Result<(Self, Spawn), &'static str> {
        if worker == 0 || combat == 0 || worker == combat || raider_kind == 0 || number == 0 {
            return Err("invalid raid unit types or count");
        }
        let workers: Vec<_> = world
            .allies
            .values()
            .filter(|u| completed(u, worker))
            .collect();
        let (x, y) =
            mineral_line(world, &workers).ok_or("no original workers near visible minerals")?;
        let guards: Vec<_> = world
            .allies
            .values()
            .filter(|u| completed(u, combat))
            .collect();
        if guards.is_empty() {
            return Err("raid needs at least one completed combat unit");
        }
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
                workers_at_start: workers.iter().map(|u| u.tag).collect(),
                workers_visible_at_end: workers.len(),
                worker_deaths: BTreeMap::new(),
                guards_completed: guards.iter().map(|u| u.tag).collect(),
                guards_visible_at_end: guards.len(),
                guard_deaths: BTreeMap::new(),
                requested_raiders: number,
                raiders_seen: BTreeSet::new(),
                raiders_visible_at_end: 0,
                known_raider_kills: BTreeMap::new(),
                first_contact: None,
                contact_frames: 0,
                first_guard_shot: None,
                first_order: None,
                orders: Vec::new(),
                combat_kind: combat,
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

    pub fn guards(&self, world: &World) -> Vec<u64> {
        let mut guards: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                completed(u, self.combat_kind)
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
        self.last_tick = world.tick;
        let guards = self.guards(world);
        self.guards_completed.extend(guards.iter().copied());
        self.guards_visible_at_end = guards.len();
        let mut cooldowns = BTreeMap::new();
        for tag in guards {
            let cooldown = world.allies[&tag].cooldown;
            if cooldown > 0.0 && cooldown > self.previous_cooldown.get(&tag).copied().unwrap_or(0.0)
            {
                self.first_guard_shot.get_or_insert(world.tick);
            }
            cooldowns.insert(tag, cooldown);
        }
        self.previous_cooldown = cooldowns;

        self.raiders_visible_at_end = 0;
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
            self.raiders_seen.insert(unit.tag);
            self.raiders_visible_at_end += 1;
        }
        if self.raiders_visible_at_end > 0 {
            self.first_contact.get_or_insert(world.tick);
            self.contact_frames += 1;
        }

        for &tag in &world.dead_units {
            if self.workers_at_start.contains(&tag) {
                self.worker_deaths.entry(tag).or_insert(world.tick);
            }
            if self.guards_completed.contains(&tag) {
                self.guard_deaths.entry(tag).or_insert(world.tick);
            }
            if self.raiders_seen.contains(&tag) {
                self.known_raider_kills.entry(tag).or_insert(world.tick);
            }
        }
        self.workers_visible_at_end = self
            .workers_at_start
            .iter()
            .filter(|tag| {
                world.allies.get(tag).is_some_and(|u| u.health > 0.0)
                    && !self.worker_deaths.contains_key(tag)
            })
            .count();
    }

    pub fn record(&mut self, tick: u32, batch: &Batch) {
        for (action, origin) in batch.actions().iter().zip(batch.origins()) {
            if origin.is_some_and(|origin| origin.source == RAID_GROUP)
                && let Action::UnitCommand {
                    ability,
                    target,
                    tags,
                    queue,
                } = action
            {
                self.commands += 1;
                self.first_order.get_or_insert(tick);
                let target = match target {
                    Target::None => Value::Null,
                    Target::Unit(tag) => json!(tag),
                    Target::Point { x, y } => json!([x, y]),
                };
                self.orders
                    .push(json!([tick, ability, tags, target, queue]));
            }
        }
    }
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
        let (raid, spawn) = Raid::start(&world, 45, 48, 49, 3).unwrap();
        assert_eq!((spawn.owner, spawn.kind, spawn.count), (2, 49, 3));
        assert_eq!((spawn.x, spawn.y), (10.0, 10.0));
        assert_eq!(raid.guards(&world), [4]);
        assert_eq!(raid.workers_at_start, BTreeSet::from([1, 2, 3]));
        assert!(Raid::start(&world, 45, 311, 49, 3).is_err());
    }

    #[test]
    fn tracks_new_guards_and_requires_death_evidence_after_visibility_loss() {
        let mut world = opening();
        world.enemies.insert(19, unit(19, 49, 10.0));
        let (mut raid, _) = Raid::start(&world, 45, 48, 49, 3).unwrap();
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
}
