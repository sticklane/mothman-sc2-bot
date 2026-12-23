//! Local mineral recovery from lib/plan/worker-saturation-policy.rkt.

use std::collections::{HashMap, HashSet};

use crate::{
    actions::{Action, Target},
    world::{Unit, World},
};

use super::WorkerRace;

// SC2 ability for a unit-target mineral gather; shared across the three races.
const HARVEST_GATHER: u32 = 3666;
// Mineral lines come from the nearest eight patches within the source's
// classification radius. Only workers in the local owned-base area qualify.
const MINERAL_RADIUS: f64 = 11.5;
const LOCAL_WORKER_RADIUS: f64 = 14.5;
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
    for (&tag, unit) in &world.allies {
        if tag != unit.tag || !ready_ground_unit(unit) || dead.contains(&tag) {
            continue;
        }
        match (race, unit.kind) {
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
        if let Some((index, base_distance)) = nearest_line(&lines, patch, MINERAL_RADIUS) {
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
    if loads.is_empty() {
        return Vec::new();
    }

    for worker in &workers {
        // A raw queue can include a return followed by the original Gather.
        // Count one job even if the same target appears in several orders.
        let job = worker.orders.iter().find_map(|order| match order.ability {
            // SMART and the race-specific and generic Gather abilities.
            1 | 295 | 298 | 1183 | HARVEST_GATHER if loads.contains_key(&order.target) => {
                Some(order.target)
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
    let mut actions = Vec::new();
    for worker in workers {
        if !worker.orders.is_empty() || excluded.contains(&worker.tag) {
            continue;
        }
        let Some((index, _)) = nearest_line(&lines, worker, LOCAL_WORKER_RADIUS) else {
            continue;
        };
        let selected_patch = lines[index]
            .patches
            .iter()
            .filter(|p| loads[&p.unit.tag] < MAX_MINERS_PER_PATCH)
            .min_by(|a, b| {
                loads[&a.unit.tag]
                    .cmp(&loads[&b.unit.tag])
                    .then_with(|| a.base_distance.total_cmp(&b.base_distance))
                    .then_with(|| {
                        distance_squared(worker, a.unit)
                            .total_cmp(&distance_squared(worker, b.unit))
                    })
                    .then_with(|| a.unit.tag.cmp(&b.unit.tag))
            });
        if let Some(patch) = selected_patch {
            let target = patch.unit.tag;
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

fn nearest_line(lines: &[MineralLine<'_>], unit: &Unit, radius: f64) -> Option<(usize, f64)> {
    lines
        .iter()
        .enumerate()
        .map(|(index, line)| (index, distance_squared(line.base, unit)))
        .filter(|&(_, distance)| distance <= radius * radius)
        .min_by(|&(a, d1), &(b, d2)| {
            d1.total_cmp(&d2)
                .then_with(|| lines[a].base.tag.cmp(&lines[b].base.tag))
        })
}

fn distance_squared(a: &Unit, b: &Unit) -> f64 {
    let dx = f64::from(a.x) - f64::from(b.x);
    let dy = f64::from(a.y) - f64::from(b.y);
    dx * dx + dy * dy
}
