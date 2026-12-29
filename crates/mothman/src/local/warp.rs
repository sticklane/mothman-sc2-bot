//! Warp Gate production uses live ability availability and a checked point.
//! Resource and producer claims still belong to the shared ledger.
use crate::{
    books::symbols,
    economy::{CombatProduction, ProducerTag, ProductionSlot},
    owm::EnemyStructureHistory,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use std::error::Error;

const WARP_GATE: u32 = 133;
const WARP_PRISM_PHASING: u32 = 136;

fn online(world: &World, u: &Unit) -> bool {
    u.tag != 0
        && u.progress >= 1.
        && u.progress.is_finite()
        && u.health > 0.
        && u.health.is_finite()
        && !u.hallucination
        && !u.flying
        && !world.dead_units.contains(&u.tag)
}

fn online_prism(world: &World, u: &Unit) -> bool {
    u.tag != 0
        && u.kind == WARP_PRISM_PHASING
        && u.progress >= 1.
        && u.progress.is_finite()
        && u.health > 0.
        && u.health.is_finite()
        && !u.hallucination
        && !world.dead_units.contains(&u.tag)
}

fn is_fast_warp_pylon(world: &World, pylon: &Unit) -> bool {
    world.allies.values().any(|u| {
        matches!(u.kind, 59 | 62 | 133)
            && online(world, u)
            && (u.x - pylon.x).hypot(u.y - pylon.y) <= 6.5
    })
}

fn sites(
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    focus: Option<(f32, f32)>,
) -> Vec<(f32, f32)> {
    // 1. Check if any friendly Nexus is under active local threat -> defensive fast-warp first!
    let threatened_base: Option<(f32, f32)> = world
        .allies
        .values()
        .filter(|u| u.kind == 59 && online(world, u))
        .find(|base| {
            world.enemies.values().any(|e| {
                e.health > 0.
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && (e.x - base.x).hypot(e.y - base.y) <= 16.0
                    && data
                        .units
                        .get(&e.kind)
                        .is_some_and(|k| !k.structure && (k.ground_range > 0. || k.air_range > 0.))
            })
        })
        .map(|b| (b.x, b.y));

    let home = super::building::home_hall(world).map(|h| (h.x, h.y));
    let mut sources: Vec<(u8, u32, u64, f32, f32, bool)> = Vec::new();

    // Tier 0 (defensive fast-warp) & Tier 2 (safe fast-warp forward/home Pylons).
    for p in world
        .allies
        .values()
        .filter(|u| matches!(u.kind, 60 | 894) && online(world, u) && !history.under_fire(data, u))
    {
        let fast = is_fast_warp_pylon(world, p);
        let (tier, dist_score) = if let Some((bx, by)) = threatened_base
            && (p.x - bx).hypot(p.y - by) <= 14.5
        {
            (if fast { 0 } else { 1 }, (p.x - bx).hypot(p.y - by) as u32)
        } else if let Some((fx, fy)) = focus {
            (if fast { 3 } else { 4 }, (p.x - fx).hypot(p.y - fy) as u32)
        } else {
            (
                if fast { 3 } else { 4 },
                home.map_or(0, |(hx, hy)| (hx - p.x).hypot(hy - p.y) as u32),
            )
        };
        sources.push((tier, dist_score, p.tag, p.x, p.y, false));
    }

    // Tier 1/2: Safe phased Warp Prism (136) gives 4-second fast forward warp-ins anywhere!
    for prism in world.allies.values().filter(|u| online_prism(world, u)) {
        let under_aa = world.enemies.values().any(|e| {
            e.health > 0.
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && data.units.get(&e.kind).is_some_and(|k| {
                    k.air_range > 0.
                        && (e.x - prism.x).hypot(e.y - prism.y) <= k.air_range + e.radius + 1.5
                })
        });
        if under_aa {
            continue;
        }
        let tier = if threatened_base.is_some() { 2 } else { 1 };
        let dist_score = focus
            .or(home)
            .map_or(0, |(fx, fy)| (prism.x - fx).hypot(prism.y - fy) as u32);
        sources.push((tier, dist_score, prism.tag, prism.x, prism.y, true));
    }

    sources.sort_by_key(|&(tier, d, tag, _, _, _)| (tier, d, tag));

    let mut points = Vec::new();
    for (_, _, _, sx, sy, is_prism) in sources {
        let offsets: &[(f32, f32)] = if is_prism {
            &[
                (2.2, 0.),
                (-2.2, 0.),
                (0., 2.2),
                (0., -2.2),
                (1.6, 1.6),
                (-1.6, 1.6),
                (1.6, -1.6),
                (-1.6, -1.6),
            ]
        } else {
            &[
                (3., 0.),
                (-3., 0.),
                (0., 3.),
                (0., -3.),
                (2., 2.),
                (-2., 2.),
                (2., -2.),
                (-2., -2.),
            ]
        };
        for &(a, b) in offsets {
            let (x, y) = (sx + a, sy + b);
            // Warp placement queries can accept occupied ground. Leave room
            // for a full-sized ground unit, including around mineral lines.
            if world
                .allies
                .values()
                .chain(world.neutral.values())
                .chain(world.enemies.values())
                .any(|u| {
                    !u.flying
                        && !world.dead_units.contains(&u.tag)
                        && (x - u.x).hypot(y - u.y) < u.radius + 1.
                })
            {
                continue;
            }
            if world.enemies.values().any(|e| {
                data.units.get(&e.kind).is_some_and(|k| {
                    k.ground_range > 0.
                        && (e.x - x).hypot(e.y - y) <= k.ground_range + e.radius + 1.
                })
            }) {
                continue;
            }
            points.push((x, y));
        }
        if points.len() >= 32 {
            break;
        }
    }
    points
}

fn idle_gate(world: &World, u: &Unit) -> bool {
    u.kind == WARP_GATE && u.powered && online(world, u) && !u.contaminated() && u.orders.is_empty()
}

pub fn prepare<'a>(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    lines: impl Iterator<Item = &'a mut CombatProduction>,
) -> Result<(), Box<dyn Error>> {
    prepare_with_focus(game, world, data, history, None, lines)
}

pub fn prepare_with_focus<'a>(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    focus: Option<(f32, f32)>,
    lines: impl Iterator<Item = &'a mut CombatProduction>,
) -> Result<(), Box<dyn Error>> {
    let mut gates: Vec<_> = world
        .allies
        .values()
        .filter(|u| idle_gate(world, u))
        .map(|u| u.tag)
        .collect();
    if gates.is_empty() {
        return Ok(());
    }
    gates.sort_unstable();
    // Ignoring resources also ignores charges on reloading Warp Gates.
    let ready = game.available_abilities(&gates, false)?;
    let mut points = None;
    for line in lines {
        if !line.prerequisites_ready() || line.open_slots().next().is_some() {
            continue;
        }
        let Some(ability) = symbols::unit(line.kind()).and_then(symbols::warp_in_command) else {
            continue;
        };
        let slots: Vec<_> = gates
            .iter()
            .copied()
            .filter(|tag| ready.get(tag).is_some_and(|a| a.contains(&ability)))
            .map(|tag| ProductionSlot {
                producer: ProducerTag(tag),
                index: 0,
            })
            .collect();
        let Some(first) = slots.first() else { continue };
        let mut points = points
            .get_or_insert_with(|| sites(world, data, history, focus))
            .clone();
        world.placement_failures.exclude(ability, &mut points);
        let valid = game.placements(ability, first.producer.0, &points)?;
        if let Some(i) = valid.iter().position(|v| *v) {
            line.use_warp_gates(ability, points[i], slots);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        actions::{Action, Target},
        economy::{ResourceLedger, WorkerRace},
        world::{Order, UnitType},
    };

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 100.,
            powered: true,
            progress: 1.,
            ..Default::default()
        }
    }

    #[test]
    fn deployment_avoids_occupied_ground_and_enemy_fire() {
        let mut w = World::default();
        let mut data = UnitData::default();
        let history = EnemyStructureHistory::default();
        let p = unit(1, 60);
        w.allies.insert(1, p);
        let first = sites(&w, &data, &history, None)[0];
        let mut blocker = unit(2, 341);
        blocker.x = first.0;
        blocker.y = first.1;
        w.neutral.insert(2, blocker);
        assert!(!sites(&w, &data, &history, None).contains(&first));
        w.neutral.clear();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        w.enemies.insert(3, unit(3, 48));
        assert!(sites(&w, &data, &history, None).is_empty());
        w.enemies.clear();
        w.dead_units.push(1);
        assert!(sites(&w, &data, &history, None).is_empty());

        // Phased Warp Prism (136) unlocks forward warp points ahead of distant home Pylons.
        let mut w2 = World::default();
        let mut pylon = unit(10, 60);
        pylon.x = 10.0;
        pylon.y = 10.0;
        let mut prism = unit(11, WARP_PRISM_PHASING);
        prism.flying = true;
        prism.x = 70.0;
        prism.y = 70.0;
        w2.allies.insert(10, pylon);
        w2.allies.insert(11, prism);
        let pts = sites(&w2, &data, &history, Some((75.0, 75.0)));
        assert!(!pts.is_empty());
        assert!(
            (pts[0].0 - 70.0).hypot(pts[0].1 - 70.0) <= 3.5,
            "phased Warp Prism should rank first for forward warp-ins, got {:?}",
            pts[0]
        );
    }

    #[test]
    fn warp_in_uses_one_paid_slot_and_rolls_back_a_refusal() {
        let mut w = World::default();
        let mut gate = unit(7, WARP_GATE);
        assert!(idle_gate(&w, &gate));
        gate.powered = false;
        assert!(!idle_gate(&w, &gate));
        gate.powered = true;
        gate.orders.push(Order::default());
        assert!(!idle_gate(&w, &gate));
        gate.orders.clear();
        w.allies.insert(7, gate);
        let mut data = UnitData::default();
        data.units.insert(
            73,
            UnitType {
                ability: 916,
                mineral_cost: 100,
                food_required: 2.,
                ..Default::default()
            },
        );
        let plan = |w: &World| {
            let mut plan = CombatProduction::observe(w, &data, WorkerRace::Protoss).unwrap();
            let slot = ProductionSlot {
                producer: ProducerTag(7),
                index: 0,
            };
            plan.use_warp_gates(1413, (8., 9.), vec![slot]);
            plan
        };
        let warp = plan(&w);
        let price = warp.price();
        let mut ledger = ResourceLedger::new(price, warp.open_slots(), [], []);
        let order = warp.reserve(&mut ledger).unwrap();
        assert_eq!(
            order.action(),
            Action::UnitCommand {
                ability: 1413,
                tags: vec![7],
                target: Target::Point { x: 8., y: 9. },
                queue: false
            }
        );
        order.commit(false);
        assert_eq!(ledger.available(), price);
        warp.reserve(&mut ledger).unwrap().commit(true);
        assert_eq!(ledger.available(), Default::default());
        assert!(warp.reserve_idle(&mut ledger).is_none());

        w.allies.insert(8, unit(8, 62));
        let mixed = plan(&w);
        let mut ledger = ResourceLedger::new(price, mixed.open_slots(), [], []);
        assert_eq!(
            mixed.reserve(&mut ledger).unwrap().action(),
            Action::UnitCommand {
                ability: 916,
                tags: vec![8],
                target: Target::None,
                queue: false
            }
        );
    }
}
