//! Enemy structure sightings from the player observation stream.
//!
//! Follows structure ingestion and sight clearing in lib/opponent-world-model.rkt
//! (Steps B and C). Use the raw visibility grid to verify sight clearing.

use crate::world::{Unit, UnitData, World};
use std::collections::{BTreeMap, HashSet};

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
pub struct EnemyStructure {
    pub tag: u64,
    pub kind: u32,
    pub x: f32,
    pub y: f32,
    pub radius: f32,
    pub progress: f32,
    pub first_seen_tick: u32,
    pub estimated_start_tick: Option<u32>,
    pub last_seen_tick: u32,
    pub visible: bool,
    pub flying: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize)]
pub struct EnemyStructureEvidence {
    pub visible: usize,
    /// Current and fog-retained records.
    pub retained: usize,
    /// Cumulative known structure tags removed by explicit SC2 death events.
    pub reported_dead: u32,
    /// Cumulative static sites cleared by sight alone.
    pub sight_cleared_static: u32,
}

#[derive(Debug, Default)]
pub struct EnemyStructureHistory {
    records: BTreeMap<u64, EnemyStructure>,
    reported_dead: u32,
    sight_cleared_static: u32,
    last_tick: Option<u32>,
}

impl EnemyStructureHistory {
    /// Records are ordered by tag. Inspect `visible` to distinguish current sightings.
    pub fn records(&self) -> impl ExactSizeIterator<Item = &EnemyStructure> + '_ {
        self.records.values()
    }

    /// Known static weapons still cover a build site when the builder retreats
    /// into fog. A death or a fresh view of the empty tile clears the sighting.
    pub fn under_fire(&self, data: &UnitData, site: &Unit) -> bool {
        self.records().any(|gun| {
            !gun.flying
                && data.units.get(&gun.kind).is_some_and(|k| {
                    k.ground_range > 0.
                        && (gun.x - site.x).hypot(gun.y - site.y)
                            <= k.ground_range + gun.radius + site.radius
                })
        })
    }

    /// Process one player observation. Use fresh history when beginning a match.
    /// A reversed clock also clears the history.
    pub fn observe(&mut self, world: &World, data: &UnitData) -> EnemyStructureEvidence {
        if self.last_tick.is_some_and(|tick| world.tick < tick) {
            *self = Self::default();
        }
        self.last_tick = Some(world.tick);

        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        for tag in &dead {
            if self.records.remove(tag).is_some() {
                self.reported_dead = self.reported_dead.saturating_add(1);
            }
        }
        self.records.retain(|tag, record| {
            record.visible = false;
            !world.allies.contains_key(tag)
        });

        let current: BTreeMap<_, _> = world
            .enemies
            .iter()
            .filter(|&(&tag, unit)| {
                tag != 0
                    && tag == unit.tag
                    && !dead.contains(&tag)
                    && !world.allies.contains_key(&tag)
                    && !unit.hallucination
                    && unit.cloak != 1
                    && unit.x.is_finite()
                    && unit.y.is_finite()
                    && unit.progress.is_finite()
                    && crate::perception::enemy_visible(world, unit)
            })
            .map(|(&tag, unit)| (tag, unit))
            .collect();

        for (&tag, unit) in &current {
            if !scout_structure(unit.kind, data) {
                self.records.remove(&tag);
                continue;
            }
            let old = self.records.remove(&tag).or_else(|| {
                let old_tag = self.alias(unit, &current)?;
                self.records.remove(&old_tag)
            });
            let mut progress = unit.progress.clamp(0.0, 1.0);
            if let Some(old) = old.filter(|old| old.kind == unit.kind) {
                progress = progress.max(old.progress);
            }
            self.records.insert(
                tag,
                EnemyStructure {
                    tag,
                    kind: unit.kind,
                    x: unit.x,
                    y: unit.y,
                    radius: unit.radius,
                    progress,
                    first_seen_tick: old.map_or(world.tick, |old| old.first_seen_tick),
                    estimated_start_tick: old
                        .and_then(|record| record.estimated_start_tick)
                        .or_else(|| estimate_start(unit.kind, progress, world.tick)),
                    last_seen_tick: world.tick,
                    visible: true,
                    flying: unit.flying,
                },
            );
        }

        self.records.retain(|_, record| {
            if record.visible || !clear_site(record, world, data) {
                return true;
            }
            if !mobile_structure(record.kind) {
                self.sight_cleared_static = self.sight_cleared_static.saturating_add(1);
            }
            false
        });
        EnemyStructureEvidence {
            visible: self.records.values().filter(|rec| rec.visible).count(),
            retained: self.records.len(),
            reported_dead: self.reported_dead,
            sight_cleared_static: self.sight_cleared_static,
        }
    }

    fn alias(&self, unit: &Unit, current: &BTreeMap<u64, &Unit>) -> Option<u64> {
        let unit_family = family(unit.kind);
        self.records
            .values()
            .filter_map(|old| {
                if current.contains_key(&old.tag) || family(old.kind) != unit_family {
                    return None;
                }
                let d2 = distance_squared(old.x, old.y, unit.x, unit.y);
                let same_site = if tumor(unit.kind) {
                    old.x.floor() == unit.x.floor() && old.y.floor() == unit.y.floor()
                } else {
                    d2 <= alias_radius_squared(unit_family)
                };
                same_site.then_some((old.tag, d2))
            })
            .min_by(|a, b| a.1.total_cmp(&b.1).then(a.0.cmp(&b.0)))
            .map(|(tag, _)| tag)
    }
}

fn estimate_start(kind: u32, progress: f32, tick: u32) -> Option<u32> {
    // Match structure-build-frames in lib/opponent-world-model.rkt.
    let build_loops = match kind {
        86 => 1600.0,
        89 => 1040.0,
        _ => return None,
    };
    Some(tick.saturating_sub((f64::from(progress) * build_loops).round_ties_even() as u32))
}

fn scout_structure(kind: u32, data: &UnitData) -> bool {
    // Temporary summons can have the Structure attribute in the game data.
    !matches!(kind, 11 | 31 | 732 | 830 | 1913)
        && (data.units.get(&kind).is_some_and(|kind| kind.structure)
            || matches!(kind, 36 | 43 | 44 | 46 | 87 | 134 | 137 | 138 | 139 | 140))
}

fn family(kind: u32) -> u32 {
    match kind {
        36 | 130 | 132 | 134 => 18,         // Command Center and morphs
        47 => 19,                           // Supply Depot
        46 => 21,                           // Barracks
        43 => 27,                           // Factory
        44 => 28,                           // Starport
        894 => 60,                          // Pylon
        133 => 62,                          // Gateway / Warp Gate
        100 | 101 => 86,                    // Hatchery / Lair / Hive
        137 | 138 => 87,                    // Creep Tumor
        102 => 92,                          // Spire / Greater Spire
        139 => 98,                          // Spine Crawler
        140 => 99,                          // Spore Crawler
        61 | 88 | 1943 | 1994 | 1995 => 20, // Gas extraction on a geyser
        _ => kind,
    }
}

fn alias_radius_squared(kind: u32) -> f32 {
    match kind {
        18 | 20 | 59 | 86 => 16.0, // Town halls and geysers
        19 | 23 | 25 | 60 | 66 | 69 | 98 | 99 | 1910 => 2.25, // 2x2
        _ => 6.25,
    }
}

fn tumor(kind: u32) -> bool {
    matches!(kind, 87 | 137 | 138)
}

fn mobile_structure(kind: u32) -> bool {
    matches!(
        kind,
        18 | 21 | 27 | 28 | 36 | 43 | 44 | 46 | 98 | 99 | 132 | 134 | 139 | 140
    )
}

fn clear_site(record: &EnemyStructure, world: &World, data: &UnitData) -> bool {
    // Visibility of terrain alone cannot clear a burrowed tumor.
    if record.flying
        || matches!(record.kind, 36 | 43 | 44 | 46 | 134 | 139 | 140)
        || tumor(record.kind)
        || world.visibility(record.x, record.y) != Some(2)
    {
        return false;
    }
    let geyser = family(record.kind) == 20;
    world.allies.values().any(|scout| {
        if scout_structure(scout.kind, data) {
            return false;
        }
        let reach_squared = match (geyser, scout.flying) {
            (true, true) => 25.0,
            (true, false) => 12.25,
            (false, true) => 49.0,
            (false, false) => 16.0,
        };
        distance_squared(record.x, record.y, scout.x, scout.y) <= reach_squared
    })
}

fn distance_squared(ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    (ax - bx).powi(2) + (ay - by).powi(2)
}
