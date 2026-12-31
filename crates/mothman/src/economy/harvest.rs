//! Local mineral recovery from lib/plan/worker-saturation-policy.rkt.

use std::collections::{HashMap, HashSet};

use crate::{
    actions::{Action, Target},
    world::{Unit, World},
};

use super::WorkerRace;

// SC2 ability for a unit-target mineral gather; shared across the three races.
const HARVEST_GATHER: u32 = 3666;
use crate::perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS};
const PATCHES_PER_BASE: usize = 8;
const MAX_MINERS_PER_PATCH: u8 = 3;

#[derive(Clone, Copy)]
struct Patch<'a> {
    unit: &'a Unit,
    base_distance: f64,
}

struct MineralLine<'a> {
    base: &'a Unit,
    patches: Vec<Patch<'a>>,
}

/// Suggest one unqueued Gather for each eligible idle worker at a completed
/// owned base. Exclude tags held by another plan, including builders awaiting
/// acknowledgement. Each call accounts for observed jobs and its own new jobs.
/// A return order with no visible mineral target has no patch attribution.
pub fn idle_mining_orders(world: &World, race: WorkerRace, excluded: &HashSet<u64>) -> Vec<Action> {
    let dead: HashSet<_> = world.dead_units.iter().copied().collect();
    let mut lines = Vec::new();
    let mut workers = Vec::new();
    let mut doors = Vec::new();
    for (&tag, unit) in &world.allies {
        if tag != unit.tag || !ready_ground_unit(unit) || dead.contains(&tag) {
            continue;
        }
        match (race, unit.kind) {
            (WorkerRace::Terran, 47)
                if world
                    .wall
                    .as_ref()
                    .is_some_and(|wall| wall.supply.contains(&(unit.x, unit.y))) =>
            {
                doors.push((unit.x, unit.y));
            }
            (WorkerRace::Terran, 18 | 130 | 132)
            | (WorkerRace::Protoss, 59)
            | (WorkerRace::Zerg, 86 | 100 | 101) => lines.push(MineralLine {
                base: unit,
                patches: Vec::new(),
            }),
            (WorkerRace::Terran, 45) | (WorkerRace::Protoss, 84) | (WorkerRace::Zerg, 104) => {
                workers.push(unit);
            }
            _ => {}
        }
    }
    if workers.is_empty() || lines.is_empty() {
        return Vec::new();
    }

    for (&tag, patch) in &world.neutral {
        if tag != patch.tag
            || tag == 0
            || patch.mineral_contents <= 0
            || !patch.x.is_finite()
            || !patch.y.is_finite()
            || dead.contains(&tag)
        {
            continue;
        }
        if let Some((index, base_distance)) =
            nearest_line(&lines, (patch.x, patch.y), MINERAL_RADIUS)
        {
            lines[index].patches.push(Patch {
                unit: patch,
                base_distance,
            });
        }
    }
    let mut loads = HashMap::new();
    for line in &mut lines {
        line.patches.sort_unstable_by(|a, b| {
            a.base_distance
                .total_cmp(&b.base_distance)
                .then_with(|| a.unit.tag.cmp(&b.unit.tag))
        });
        line.patches.truncate(PATCHES_PER_BASE);
        loads.extend(line.patches.iter().map(|patch| (patch.unit.tag, 0_u8)));
    }
    let mut long_distance_patches: Vec<Patch<'_>> = Vec::new();
    let any_mined_out_base = lines.iter().any(|l| l.patches.is_empty());
    if loads.is_empty() || any_mined_out_base {
        let enemy_threats: Vec<(f64, f64, f64)> = world
            .enemies
            .values()
            .filter(|e| {
                e.tag != 0
                    && e.health > 0.0
                    && !e.hallucination
                    && e.cloak != 1
                    && e.x.is_finite()
                    && e.y.is_finite()
                    && !dead.contains(&e.tag)
                    && !matches!(e.kind, 45 | 84 | 104 | 106 | 129 | 82)
            })
            .map(|e| (f64::from(e.x), f64::from(e.y), 10.0 + f64::from(e.radius)))
            .collect();
        for (&tag, patch) in &world.neutral {
            if tag != patch.tag
                || tag == 0
                || patch.mineral_contents <= 0
                || !patch.x.is_finite()
                || !patch.y.is_finite()
                || dead.contains(&tag)
                || loads.contains_key(&tag)
            {
                continue;
            }
            let px = f64::from(patch.x);
            let py = f64::from(patch.y);
            let contested = enemy_threats.iter().any(|&(ex, ey, r)| {
                let dx = px - ex;
                let dy = py - ey;
                dx * dx + dy * dy <= r * r
            });
            if contested {
                continue;
            }
            let best_base_dist = lines
                .iter()
                .map(|l| distance_to_point(l.base, patch.x, patch.y))
                .fold(f64::INFINITY, f64::min);
            if best_base_dist.is_finite() {
                long_distance_patches.push(Patch {
                    unit: patch,
                    base_distance: best_base_dist,
                });
            }
        }
        long_distance_patches.sort_unstable_by(|a, b| {
            a.base_distance
                .total_cmp(&b.base_distance)
                .then_with(|| a.unit.tag.cmp(&b.unit.tag))
        });
        long_distance_patches.truncate(PATCHES_PER_BASE * 2);
        if loads.is_empty() {
            loads.extend(
                long_distance_patches
                    .iter()
                    .map(|patch| (patch.unit.tag, 0_u8)),
            );
        }
    }
    if loads.is_empty() {
        return Vec::new();
    }

    for worker in &workers {
        // A raw queue can include a return followed by the original Gather.
        // Count one job even if the same target appears in several orders.
        let job = worker.orders.iter().find_map(|order| match order.ability {
            // SMART and the race-specific and generic Gather abilities.
            1 | 295 | 298 | 1183 | HARVEST_GATHER => {
                order.target_tag().filter(|tag| loads.contains_key(tag))
            }
            _ => None,
        });
        if let Some(tag) = job {
            loads
                .entry(tag)
                .and_modify(|load| *load = load.saturating_add(1));
        }
    }

    workers.sort_unstable_by_key(|w| w.tag);
    let beams: Vec<_> = crate::perception::visible_beams(world).collect();
    let mut ground_hazards: Vec<((f64, f64), f64)> = Vec::new();
    for ef in &world.effects {
        if let Some(radius) = ef.ground_hazard_radius() {
            for &(ex, ey) in &ef.positions {
                ground_hazards.push(((f64::from(ex), f64::from(ey)), radius));
            }
        }
    }
    for e in world.enemies.values() {
        if matches!(e.kind, 732 | 733) && e.health > 0.0 && !dead.contains(&e.tag) {
            ground_hazards.push(((f64::from(e.x), f64::from(e.y)), 4.5));
        }
    }
    let mut actions = Vec::new();
    for worker in workers {
        if !worker.orders.is_empty()
            || excluded.contains(&worker.tag)
            || crate::perception::in_stasis(worker)
        {
            continue;
        }
        // A wall builder can finish beyond the mineral line's normal radius.
        // Return an idle blocker to work before the Depot needs to close.
        let local = nearest_line(&lines, (worker.x, worker.y), LOCAL_WORKER_RADIUS);
        let assigned_line = local.or_else(|| {
            // The inside end of the passage still needs a nearby live base.
            let inside = *world.wall.as_ref()?.passage.last()?;
            if !doors.iter().any(|&p| worker.overlaps_square(p, 1.)) {
                return None;
            }
            nearest_line(&lines, inside, LOCAL_WORKER_RADIUS)
        });
        // Long-distance fallback when ALL owned bases have mined out (e.g. outer bases lost
        // and main depleted with < 400m banked) or when the worker's local base is mined out
        // and no local patches remain anywhere near it.
        let use_long_distance =
            !long_distance_patches.is_empty() && lines.iter().all(|l| l.patches.is_empty());
        let Some((index, _)) = assigned_line.or_else(|| {
            use_long_distance.then(|| {
                lines
                    .iter()
                    .enumerate()
                    .map(|(i, l)| (i, distance_squared(worker, l.base)))
                    .min_by(|&(a, d1), &(b, d2)| {
                        d1.total_cmp(&d2)
                            .then_with(|| lines[a].base.tag.cmp(&lines[b].base.tag))
                    })
            })?
        }) else {
            continue;
        };
        // The worker may just have escaped a raid or ground hazard (Liberator AG,
        // Storm, Bile, Nuke, Stasis). Check both mining legs so idle workers mine
        // safe patches instead of walking straight back into active AoE hazards.
        let safe = |patch: &Unit| {
            let xy = |u: &Unit| (f64::from(u.x), f64::from(u.y));
            let wp = xy(worker);
            let pp = xy(patch);
            let bp = xy(lines[index].base);
            beams.iter().all(|u| {
                let r = f64::from(crate::perception::PULSAR_RANGE + u.radius + worker.radius);
                crate::perception::clears(wp, pp, xy(u), r)
                    && crate::perception::clears(pp, bp, xy(u), r)
            }) && ground_hazards.iter().all(|&(hp, hr)| {
                let r = hr + f64::from(worker.radius);
                crate::perception::clears(wp, pp, hp, r) && crate::perception::clears(pp, bp, hp, r)
            })
        };
        let pool: &[Patch<'_>] = if !lines[index].patches.is_empty() {
            &lines[index].patches
        } else if use_long_distance {
            &long_distance_patches
        } else {
            // Worker sits at a mined-out base while another owned base still has patches:
            // transfer to the nearest owned base that still has mineral patches.
            let Some(other) = lines
                .iter()
                .filter(|l| !l.patches.is_empty())
                .min_by(|a, b| {
                    distance_squared(worker, a.base)
                        .total_cmp(&distance_squared(worker, b.base))
                        .then_with(|| a.base.tag.cmp(&b.base.tag))
                })
            else {
                continue;
            };
            &other.patches
        };
        let selected_patch = select_best_patch(pool, &loads, worker, safe);
        if let Some(target) = selected_patch {
            loads.entry(target).and_modify(|load| *load += 1);
            actions.push(Action::UnitCommand {
                ability: HARVEST_GATHER,
                target: Target::Unit(target),
                tags: vec![worker.tag],
                queue: false,
            });
        }
    }
    actions
}

/// Pure deterministic patch selector: chooses an unsaturated (`< MAX_MINERS_PER_PATCH`),
/// valid (`tag != 0`), finite-distance mineral patch with lowest load then shortest distance.
pub fn select_best_patch_candidate(candidates: &[(u64, u8, f64, f64)]) -> Option<u64> {
    candidates
        .iter()
        .copied()
        .filter(|&(tag, load, base_d, worker_d)| {
            tag != 0
                && load < MAX_MINERS_PER_PATCH
                && base_d.is_finite()
                && base_d >= 0.0
                && worker_d.is_finite()
                && worker_d >= 0.0
        })
        .min_by(|a, b| {
            a.1.cmp(&b.1)
                .then_with(|| a.2.total_cmp(&b.2))
                .then_with(|| a.3.total_cmp(&b.3))
                .then_with(|| a.0.cmp(&b.0))
        })
        .map(|(tag, _, _, _)| tag)
}

fn select_best_patch(
    pool: &[Patch<'_>],
    loads: &HashMap<u64, u8>,
    worker: &Unit,
    safe: impl Fn(&Unit) -> bool,
) -> Option<u64> {
    let candidates: Vec<(u64, u8, f64, f64)> = pool
        .iter()
        .filter_map(|p| {
            let load = loads
                .get(&p.unit.tag)
                .copied()
                .unwrap_or(MAX_MINERS_PER_PATCH);
            (load < MAX_MINERS_PER_PATCH && safe(p.unit)).then(|| {
                (
                    p.unit.tag,
                    load,
                    p.base_distance,
                    distance_squared(worker, p.unit),
                )
            })
        })
        .collect();
    select_best_patch_candidate(&candidates)
}

fn ready_ground_unit(unit: &Unit) -> bool {
    unit.tag != 0
        && unit.x.is_finite()
        && unit.y.is_finite()
        && unit.health.is_finite()
        && unit.health > 0.0
        && unit.progress >= 0.999
        && unit.progress.is_finite()
        && !unit.flying
        && !unit.hallucination
}

fn nearest_line(
    lines: &[MineralLine<'_>],
    (x, y): (f32, f32),
    radius: f64,
) -> Option<(usize, f64)> {
    lines
        .iter()
        .enumerate()
        .map(|(index, line)| (index, distance_to_point(line.base, x, y)))
        .filter(|&(_, distance)| distance <= radius * radius)
        .min_by(|&(a, d1), &(b, d2)| {
            d1.total_cmp(&d2)
                .then_with(|| lines[a].base.tag.cmp(&lines[b].base.tag))
        })
}

fn distance_squared(a: &Unit, b: &Unit) -> f64 {
    distance_to_point(a, b.x, b.y)
}

fn distance_to_point(a: &Unit, x: f32, y: f32) -> f64 {
    let dx = f64::from(a.x) - f64::from(x);
    let dy = f64::from(a.y) - f64::from(y);
    dx * dx + dy * dy
}

/// Mineral-line exposure for the workers present near a ready base at start.
/// Per-state worker loops use the previous observation over each sample interval.
#[derive(Debug, serde::Serialize)]
pub struct MiningDisruption {
    worker_kind: u32,
    start_tick: u32,
    end_tick: u32,
    initial_workers: usize,
    income_source: &'static str,
    collected_minerals_delta: Option<f32>,
    collected_vespene_delta: Option<f32>,
    net_mineral_bank_change: i64,
    worker_loops: MiningExposure,
    samples: Vec<MiningSample>,
    uncertainties: [&'static str; 3],
    #[serde(skip)]
    start_minerals: u32,
    #[serde(skip)]
    score_counters: [Option<(f32, f32)>; 2],
    #[serde(skip)]
    perspective: Option<(u32, i32)>,
    #[serde(skip)]
    workers: Vec<u64>,
    #[serde(skip)]
    dead: HashSet<u64>,
}

#[derive(Clone, Copy, Debug, Default, serde::Serialize)]
struct MiningExposure {
    gathering: u64,
    returning_minerals: u64,
    idle: u64,
    other_order: u64,
    missing: u64,
    confirmed_dead: u64,
}

#[derive(Debug, serde::Serialize)]
struct MiningSample {
    tick: u32,
    workers: MiningExposure,
    mineral_bank: u32,
}

impl MiningDisruption {
    pub fn start(world: &World, worker: u32) -> Self {
        let town_halls: &[u32] = match worker {
            45 => &[18, 130, 132],
            84 => &[59],
            104 => &[86, 100, 101],
            _ => &[],
        };
        let bases: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                town_halls.contains(&u.kind)
                    && ready_ground_unit(u)
                    && !world.dead_units.contains(&u.tag)
                    && world.neutral.values().any(|patch| {
                        patch.mineral_contents > 0
                            && distance_squared(u, patch) <= MINERAL_RADIUS.powi(2)
                    })
            })
            .collect();
        let mut workers: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == worker
                    && ready_ground_unit(u)
                    && !world.dead_units.contains(&u.tag)
                    && bases
                        .iter()
                        .any(|base| distance_squared(u, base) <= LOCAL_WORKER_RADIUS.powi(2))
            })
            .map(|u| u.tag)
            .collect();
        workers.sort_unstable();
        workers.dedup();
        let (perspective, counters) = collection_score(world);
        let mut tracker = Self {
            worker_kind: worker,
            start_tick: world.tick,
            end_tick: world.tick,
            initial_workers: workers.len(),
            income_source: "net_mineral_bank_change",
            collected_minerals_delta: None,
            collected_vespene_delta: None,
            net_mineral_bank_change: 0,
            worker_loops: MiningExposure::default(),
            samples: Vec::new(),
            start_minerals: world.minerals,
            score_counters: counters.map(|v| v.map(|v| (v, v))),
            perspective,
            workers,
            dead: HashSet::new(),
            uncertainties: [
                "Collection score is player-wide. Mineral bank change includes spending and is not gross mining income.",
                "A missing worker is not a confirmed death. Only the observation death feed confirms death.",
                "Orders and mineral cargo indicate mining activity, not deposits. Cohort is fixed at start, with previous samples held across intervals.",
            ],
        };
        tracker.observe(world);
        tracker
    }

    pub fn observe(&mut self, world: &World) {
        if let Some(previous) = self.samples.last() {
            if world.tick <= previous.tick {
                return;
            }
            let dt = u64::from(world.tick - previous.tick);
            let prior = previous.workers;
            self.worker_loops.gathering += dt * prior.gathering;
            self.worker_loops.returning_minerals += dt * prior.returning_minerals;
            self.worker_loops.idle += dt * prior.idle;
            self.worker_loops.other_order += dt * prior.other_order;
            self.worker_loops.missing += dt * prior.missing;
            self.worker_loops.confirmed_dead += dt * prior.confirmed_dead;
        }
        self.end_tick = world.tick;
        self.net_mineral_bank_change = i64::from(world.minerals) - i64::from(self.start_minerals);
        let (perspective, counters) = collection_score(world);
        let deltas = std::array::from_fn(|index| {
            if perspective.is_none() || perspective != self.perspective {
                return None;
            }
            let current = counters[index]?;
            let (baseline, last) = self.score_counters[index]?;
            if current < last {
                self.score_counters[index] = None;
                return None;
            }
            self.score_counters[index] = Some((baseline, current));
            Some(current - baseline)
        });
        [self.collected_minerals_delta, self.collected_vespene_delta] = deltas;
        self.income_source = if self.collected_minerals_delta.is_some() {
            "player_collection_score"
        } else {
            "net_mineral_bank_change"
        };
        for &tag in &world.dead_units {
            if self.workers.binary_search(&tag).is_ok() {
                self.dead.insert(tag);
            }
        }
        let mut exposure = MiningExposure::default();
        for tag in &self.workers {
            if self.dead.contains(tag) {
                exposure.confirmed_dead += 1;
                continue;
            }
            let Some(unit) = world
                .allies
                .get(tag)
                .filter(|u| u.kind == self.worker_kind && u.health > 0.0)
            else {
                exposure.missing += 1;
                continue;
            };
            match unit.orders.first() {
                None => exposure.idle += 1,
                Some(order)
                    if matches!(order.ability, 1 | 295 | 298 | 1183 | HARVEST_GATHER)
                        && order
                            .target_tag()
                            .and_then(|tag| world.neutral.get(&tag))
                            .is_some_and(|patch| patch.mineral_contents > 0) =>
                {
                    exposure.gathering += 1
                }
                Some(_) if crate::perception::returning_minerals(unit) => {
                    exposure.returning_minerals += 1
                }
                Some(_) => exposure.other_order += 1,
            }
        }
        self.samples.push(MiningSample {
            tick: world.tick,
            workers: exposure,
            mineral_bank: world.minerals,
        });
    }
}

fn collection_score(world: &World) -> (Option<(u32, i32)>, [Option<f32>; 2]) {
    let Some(score) = &world.score else {
        return (None, [None; 2]);
    };
    (
        score.player_id.zip(score.score_type),
        [score.collected_minerals, score.collected_vespene]
            .map(|value| value.filter(|&counter| counter.is_finite() && counter >= 0.0)),
    )
}

/// Two miners per accessible mineral patch. Count each visible, nonempty
/// patch once even if two finished town halls share a mineral line.
pub fn mineral_target(world: &World) -> u32 {
    let bases: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            matches!(u.kind, 18 | 130 | 132 | 59 | 86 | 100 | 101)
                && ready_ground_unit(u)
                && !world.dead_units.contains(&u.tag)
        })
        .collect();
    let patches = world
        .neutral
        .values()
        .filter(|patch| {
            patch.mineral_contents > 0
                && bases.iter().any(|hall| {
                    f64::from((hall.x - patch.x).hypot(hall.y - patch.y)) <= MINERAL_RADIUS
                })
        })
        .count();
    (patches.min(bases.len() * PATCHES_PER_BASE) * 2) as u32
}

#[cfg(test)]
mod hazard_mining_tests {
    use super::*;
    use crate::world::Effect;

    #[test]
    fn idle_mining_skips_patches_inside_enemy_liberator_zone() {
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 20.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 84,
                x: 24.0,
                y: 20.0,
                radius: 0.375,
                health: 20.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Patch 10 is closer to Nexus (would normally be chosen first) but sits inside an enemy
        // Liberator Defender Zone; Patch 11 is completely clear.
        world.neutral.insert(
            10,
            Unit {
                tag: 10,
                kind: 341,
                x: 20.0,
                y: 26.0,
                mineral_contents: 900,
                ..Default::default()
            },
        );
        world.neutral.insert(
            11,
            Unit {
                tag: 11,
                kind: 341,
                x: 20.0,
                y: 13.0,
                mineral_contents: 900,
                ..Default::default()
            },
        );
        world.effects.push(Effect {
            id: 8,
            alliance: 4,
            radius: 5.0,
            positions: vec![(20.0, 27.0)],
            ..Default::default()
        });
        let actions = idle_mining_orders(&world, WorkerRace::Protoss, &HashSet::new());
        assert_eq!(actions.len(), 1);
        assert_eq!(
            actions[0],
            Action::UnitCommand {
                ability: HARVEST_GATHER,
                target: Target::Unit(11),
                tags: vec![2],
                queue: false,
            },
            "idle Probe must pick safe patch 11 instead of walking back into Liberator Zone patch 10"
        );
    }

    #[test]
    fn idle_mining_falls_back_to_long_distance_patches_when_owned_bases_mine_out() {
        let mut world = World::default();
        // Mined-out Terran Orbital Command at (20, 20) with 0 local mineral patches.
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 132,
                x: 20.0,
                y: 20.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for tag in 2..=5 {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 45,
                    x: 21.0 + (tag as f32),
                    y: 20.0,
                    radius: 0.375,
                    health: 45.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        // Contested closer expansion at (50, 20) with enemy Roach guarding it.
        world.neutral.insert(
            10,
            Unit {
                tag: 10,
                kind: 341,
                x: 50.0,
                y: 20.0,
                mineral_contents: 1200,
                ..Default::default()
            },
        );
        world.enemies.insert(
            99,
            Unit {
                tag: 99,
                kind: 110,
                x: 52.0,
                y: 20.0,
                radius: 0.625,
                health: 145.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Safe uncontested expansion patches at (65, 20) & (66, 21).
        world.neutral.insert(
            11,
            Unit {
                tag: 11,
                kind: 341,
                x: 65.0,
                y: 20.0,
                mineral_contents: 1200,
                ..Default::default()
            },
        );
        world.neutral.insert(
            12,
            Unit {
                tag: 12,
                kind: 341,
                x: 66.0,
                y: 21.0,
                mineral_contents: 1200,
                ..Default::default()
            },
        );
        let actions = idle_mining_orders(&world, WorkerRace::Terran, &HashSet::new());
        assert_eq!(
            actions.len(),
            4,
            "all 4 idle SCVs must resume long-distance mining instead of freezing at 0 income"
        );
        for action in &actions {
            let Action::UnitCommand {
                ability, target, ..
            } = action
            else {
                panic!("expected UnitCommand");
            };
            assert_eq!(*ability, HARVEST_GATHER);
            assert!(
                matches!(target, Target::Unit(11 | 12)),
                "must skip enemy-contested patch 10 and mine safe patches 11/12, got {target:?}"
            );
        }
    }
}
