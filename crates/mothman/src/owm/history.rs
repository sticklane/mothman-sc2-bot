//! Player-visible worker sightings and confirmed attrition evidence for OWM.

use crate::world::{Unit, UnitData, World};
use std::collections::{BTreeMap, HashMap, HashSet};

const WORKER_RETENTION_LOOPS: u32 = 2464;
const LOOPS_PER_SECOND: f64 = 22.4;
const WORKER_HALF_LIFE_SECONDS: f64 = 90.0;
const REENTRY_LIMIT_LOOPS: u32 = 224;
const MORPH_RADIUS_SQUARED: f64 = 25.0;

#[derive(Debug, Default, Clone, Copy, PartialEq, serde::Serialize)]
pub struct EnemyWorkerEvidence {
    pub visible_enemy_workers: u32,
    pub retained_enemy_workers: u32,
    pub confirmed_enemy_workers_killed: u32,
    pub decayed_seen_enemy_workers: f64,
}

#[derive(Debug, Default)]
pub struct EnemyWorkerHistory {
    workers: BTreeMap<u64, Sighting>,
    known_foundations: HashMap<u64, u32>,
    dead_tags: HashSet<u64>,
    confirmed_kills: u32,
    last_tick: Option<u32>,
}

#[derive(Debug, Clone, Copy)]
struct Sighting {
    kind: u32,
    x: f32,
    y: f32,
    tick: u32,
}

impl EnemyWorkerHistory {
    /// Consume only current enemy contacts and explicit death tags. A reversed
    /// game clock starts a new match. Provide a fresh history for a new match
    /// that begins at the same loop.
    pub fn observe(&mut self, world: &World, data: &UnitData) -> EnemyWorkerEvidence {
        if self.last_tick.is_some_and(|tick| world.tick < tick) {
            *self = Self::default();
        }
        self.last_tick = Some(world.tick);
        let vanished: Vec<_> = world
            .dead_units
            .iter()
            .filter_map(|&tag| {
                self.dead_tags.insert(tag);
                self.known_foundations.remove(&tag);
                self.workers.remove(&tag).map(|record| (tag, record))
            })
            .collect();
        let visible: BTreeMap<_, _> = world
            .enemies
            .iter()
            .filter(|(tag, unit)| genuine_contact(**tag, unit) && !self.dead_tags.contains(*tag))
            .map(|(&tag, unit)| (tag, unit))
            .collect();
        let changed = self.morphs(&vanished, &visible, data);
        self.confirmed_kills = self
            .confirmed_kills
            .saturating_add((vanished.len() - changed) as u32);
        self.workers.retain(|tag, _| {
            !world.allies.contains_key(tag) && visible.get(tag).is_none_or(|unit| worker(unit.kind))
        });

        let mut visible_count = 0;
        for (&tag, &unit) in &visible {
            if foundation(unit, data) {
                self.known_foundations.insert(tag, unit.kind);
            }
            if !worker(unit.kind) {
                continue;
            }
            visible_count += 1;
            if !self.workers.contains_key(&tag)
                && let Some(old_tag) = self.reentry_alias(unit, world.tick, &visible)
            {
                self.workers.remove(&old_tag);
            }
            self.workers.insert(
                tag,
                Sighting {
                    kind: unit.kind,
                    x: unit.x,
                    y: unit.y,
                    tick: world.tick,
                },
            );
        }
        self.workers
            .retain(|_, record| world.tick - record.tick <= WORKER_RETENTION_LOOPS);
        EnemyWorkerEvidence {
            visible_enemy_workers: visible_count,
            retained_enemy_workers: self.workers.len() as u32,
            confirmed_enemy_workers_killed: self.confirmed_kills,
            decayed_seen_enemy_workers: self
                .workers
                .values()
                .map(|record| {
                    let age = f64::from(world.tick - record.tick) / LOOPS_PER_SECOND;
                    0.5_f64.powf(age / WORKER_HALF_LIFE_SECONDS)
                })
                .sum(),
        }
    }

    fn reentry_alias(&self, unit: &Unit, tick: u32, visible: &BTreeMap<u64, &Unit>) -> Option<u64> {
        self.workers
            .iter()
            .filter_map(|(&tag, &old)| {
                let age = tick - old.tick;
                if age == 0 || age > REENTRY_LIMIT_LOOPS || visible.contains_key(&tag) {
                    return None;
                }
                let reach = (4.0 * (f64::from(age) / LOOPS_PER_SECOND)).clamp(3.5, 18.0);
                let distance = distance_squared(old, unit);
                (distance <= reach * reach).then_some((tag, distance))
            })
            .min_by(|(a, da), (b, db)| da.total_cmp(db).then_with(|| a.cmp(b)))
            .map(|(tag, _)| tag)
    }

    /// Match one vanished Drone to each newly observed foundation within the
    /// Racket morph radius. Nearby candidates share the nearest-pair rule.
    fn morphs(
        &self,
        vanished: &[(u64, Sighting)],
        visible: &BTreeMap<u64, &Unit>,
        data: &UnitData,
    ) -> usize {
        if vanished.is_empty() {
            return 0;
        }
        let mut pairs = Vec::new();
        for (&tag, &unit) in visible {
            let new_foundation = foundation(unit, data)
                && unit.progress.is_finite()
                && unit.progress < 0.65
                && self.known_foundations.get(&tag) != Some(&unit.kind);
            let new_drone_mode = matches!(unit.kind, 104 | 116) && !self.workers.contains_key(&tag);
            if !new_foundation && !new_drone_mode {
                continue;
            }
            for &(old_tag, old) in vanished {
                let drone = matches!(old.kind, 104 | 116);
                if drone && (new_foundation || old.kind != unit.kind) {
                    let distance = distance_squared(old, unit);
                    if distance <= MORPH_RADIUS_SQUARED {
                        pairs.push((distance, tag, old_tag));
                    }
                }
            }
        }
        pairs.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        let mut consumed = HashSet::new();
        let mut destinations = HashSet::new();
        for (_, tag, old_tag) in pairs {
            if !destinations.contains(&tag) && consumed.insert(old_tag) {
                destinations.insert(tag);
            }
        }
        consumed.len()
    }
}

fn genuine_contact(tag: u64, unit: &Unit) -> bool {
    tag != 0
        && tag == unit.tag
        && !unit.hallucination
        && unit.cloak != 1
        && unit.x.is_finite()
        && unit.y.is_finite()
}

fn worker(kind: u32) -> bool {
    // SCV, Probe, Drone and burrowed Drone. MULEs expire and are not workers in OWM.
    matches!(kind, 45 | 84 | 104 | 116)
}

fn foundation(unit: &Unit, data: &UnitData) -> bool {
    // Worker-consuming build/expand destinations in the Racket transition graph.
    matches!(
        unit.kind,
        86 | 88 | 89 | 90 | 91 | 92 | 93 | 94 | 95 | 96 | 97 | 98 | 99 | 504 | 1995
    ) && data.units.get(&unit.kind).is_none_or(|kind| kind.structure)
}

fn distance_squared(earlier: Sighting, current: &Unit) -> f64 {
    let dx = f64::from(earlier.x) - f64::from(current.x);
    let dy = f64::from(earlier.y) - f64::from(current.y);
    dx * dx + dy * dy
}
