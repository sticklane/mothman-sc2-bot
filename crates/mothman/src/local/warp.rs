//! Warp Gate production uses live ability availability and a checked point.
//! Resource and producer claims still belong to the shared ledger.
use crate::{
    books::symbols,
    economy::{CombatProduction, ProducerTag, ProductionSlot},
    local::macro_meta::MACRO_META_MIN_TICK,
    owm::EnemyStructureHistory,
    transport::game::LocalGame,
    world::{MapInfo, Unit, UnitData, World},
};
use std::error::Error;

const WARP_GATE: u32 = 133;
const WARP_PRISM_PHASING: u32 = 136;
const WARP_IN_STALKER_ABILITY: u32 = 1414;
const RECENT_WARP_TTL_LOOPS: u32 = 20;
const RECENT_WARP_CLEARANCE: f32 = 1.8;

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

fn tile_pathable_margin(map: &MapInfo, x: f32, y: f32) -> bool {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    if hi_x > lo_x
        && hi_y > lo_y
        && (x < lo_x as f32 + 1.0
            || x > hi_x as f32 - 1.0
            || y < lo_y as f32 + 1.0
            || y > hi_y as f32 - 1.0)
    {
        return false;
    }
    const R: f32 = 0.65;
    map.pathable(x, y)
        && map.pathable(x + R, y)
        && map.pathable(x - R, y)
        && map.pathable(x, y + R)
        && map.pathable(x, y - R)
}

#[cfg(test)]
fn sites(
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    focus: Option<(f32, f32)>,
) -> Vec<(f32, f32)> {
    sites_with_map(world, data, history, None, focus, &[])
}

fn sites_with_map(
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    map: Option<&MapInfo>,
    focus: Option<(f32, f32)>,
    recent_warps: &[(u32, (f32, f32))],
) -> Vec<(f32, f32)> {
    let post_opening = world.tick >= MACRO_META_MIN_TICK || world.upgrades.contains(&84);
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

    let mut per_source_pts: Vec<Vec<(f32, f32)>> = Vec::new();
    for (_, _, _, sx, sy, is_prism) in sources {
        // Sample both inner (r=3.0) and outer (r=4.6) power-field offsets; round-robin up to 2
        // points per Pylon/Prism first so up to 12 distinct Pylons across ALL bases are covered
        // while still capping total query points <= 24 to prevent SC2 query storms (#445).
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
                (0., 4.6),
                (-3., 0.),
                (0., -4.6),
                (0., 3.),
                (4.6, 0.),
                (0., -3.),
                (-4.6, 0.),
                (2.5, 2.5),
                (-2.5, -2.5),
                (-2.5, 2.5),
                (2.5, -2.5),
            ]
        };
        let mut src_pts = Vec::new();
        for &(a, b) in offsets {
            let (x, y) = (sx + a, sy + b);
            if post_opening {
                if let Some(m) = map
                    && !tile_pathable_margin(m, x, y)
                {
                    continue;
                }
                if recent_warps.iter().any(|&(t, (wx, wy))| {
                    world.tick.saturating_sub(t) < RECENT_WARP_TTL_LOOPS
                        && (x - wx).hypot(y - wy) < RECENT_WARP_CLEARANCE
                }) {
                    continue;
                }
            }
            // Warp placement queries can accept occupied ground. Leave room
            // for a full-sized ground unit, including around mineral lines.
            if world
                .allies
                .values()
                .chain(world.neutral.values())
                .chain(world.enemies.values())
                .any(|u| {
                    if u.flying || world.dead_units.contains(&u.tag) {
                        return false;
                    }
                    let margin = if !post_opening {
                        1.0
                    } else if u.mineral_contents > 0
                        || u.vespene_contents > 0
                        || data.units.get(&u.kind).is_some_and(|k| k.structure)
                    {
                        1.15
                    } else {
                        1.35
                    };
                    (x - u.x).hypot(y - u.y) < u.radius + margin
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
            src_pts.push((x, y));
        }
        if !src_pts.is_empty() {
            per_source_pts.push(src_pts);
        }
        if per_source_pts.len() >= 12 {
            break;
        }
    }
    let mut points = Vec::with_capacity(24);
    for round in 0..8 {
        let mut progressed = false;
        for src_pts in &per_source_pts {
            if let Some(&pt) = src_pts.get(round) {
                points.push(pt);
                progressed = true;
                if points.len() >= 24 {
                    return points;
                }
            }
        }
        if !progressed {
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
    let mut cooldown_until = 0u32;
    prepare_with_focus(game, world, data, history, None, &mut cooldown_until, lines)
}

pub fn prepare_with_focus<'a>(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    focus: Option<(f32, f32)>,
    cooldown_until: &mut u32,
    lines: impl Iterator<Item = &'a mut CombatProduction>,
) -> Result<(), Box<dyn Error>> {
    prepare_with_map(
        game,
        world,
        data,
        history,
        None,
        focus,
        &[],
        cooldown_until,
        lines,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn prepare_with_map<'a>(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    map: Option<&MapInfo>,
    focus: Option<(f32, f32)>,
    recent_warps: &[(u32, (f32, f32))],
    cooldown_until: &mut u32,
    lines: impl Iterator<Item = &'a mut CombatProduction>,
) -> Result<(), Box<dyn Error>> {
    let post_opening = world.tick >= MACRO_META_MIN_TICK || world.upgrades.contains(&84);
    // Fast-path skip (#425/#430): never query SC2 when on gate-reload throttle, supply-capped
    // (< 2 free supply), or when no Warp-In line is actually affordable right now.
    if world.tick < *cooldown_until {
        return Ok(());
    }
    let free_supply_halves = world
        .food_cap
        .min(200)
        .saturating_sub(world.food_used)
        .saturating_mul(2);
    if free_supply_halves < 2 {
        return Ok(());
    }
    let mut eligible: Vec<(&mut CombatProduction, u32)> = Vec::new();
    for line in lines {
        if !line.prerequisites_ready() || line.open_slots().next().is_some() {
            continue;
        }
        let price = line.price();
        if world.minerals < price.minerals
            || world.vespene < price.gas
            || free_supply_halves < price.supply_halves
        {
            continue;
        }
        let Some(ability) = symbols::unit(line.kind()).and_then(symbols::warp_in_command) else {
            continue;
        };
        eligible.push((line, ability));
    }
    if eligible.is_empty() {
        return Ok(());
    }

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
    let mut any_gate_ready = false;
    let mut points = None;
    // Share ONE verified warp point across identical-footprint ground warp lines this tick.
    // Past 5:00, validate larger Stalker footprints (1414, r=0.625) separately from smaller
    // Gateway units (r=0.5) so a tight Zealot tile never causes ActionResult(41) on Stalkers.
    let mut shared_valid_point: Option<(f32, f32)> = None;
    let mut valid_large_point: Option<(f32, f32)> = None;
    for (line, ability) in eligible {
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
        any_gate_ready = true;
        let cached_pt = if post_opening {
            if ability == WARP_IN_STALKER_ABILITY {
                valid_large_point
            } else {
                valid_large_point.or(shared_valid_point)
            }
        } else {
            shared_valid_point
        };
        if let Some(pt) = cached_pt {
            let mut probe = vec![pt];
            world.placement_failures.exclude(ability, &mut probe);
            if post_opening {
                world.placement_failures.exclude_warp_in(&mut probe);
            }
            if !probe.is_empty() {
                line.use_warp_gates(ability, pt, slots);
                continue;
            }
        }
        let mut pts = points
            .get_or_insert_with(|| sites_with_map(world, data, history, map, focus, recent_warps))
            .clone();
        world.placement_failures.exclude(ability, &mut pts);
        if post_opening {
            world.placement_failures.exclude_warp_in(&mut pts);
        }
        if pts.is_empty() {
            continue;
        }
        let valid = game.placements(ability, first.producer.0, &pts)?;
        if let Some(i) = valid.iter().position(|v| *v) {
            if ability == WARP_IN_STALKER_ABILITY {
                valid_large_point = Some(pts[i]);
            }
            shared_valid_point = Some(pts[i]);
            line.use_warp_gates(ability, pts[i], slots);
        }
    }
    if !any_gate_ready {
        *cooldown_until = world.tick.saturating_add(16);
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

    #[test]
    fn w10_warp_sites_capped_at_24_even_with_many_pylons() {
        let mut w = World::default();
        let data = UnitData::default();
        let history = EnemyStructureHistory::default();
        for i in 1..=20 {
            let mut p = unit(i, 60);
            p.x = (i as f32) * 8.0;
            p.y = 10.0;
            w.allies.insert(i, p);
        }
        let pts = sites(&w, &data, &history, Some((40.0, 10.0)));
        assert!(
            pts.len() <= 24,
            "warp candidate points must be capped <= 24 to prevent SC2 query storms, got {}",
            pts.len()
        );
        assert!(!pts.is_empty());
    }

    #[test]
    fn post_opening_warp_sites_respect_pathability_and_recent_warps() {
        let mut w = World {
            tick: MACRO_META_MIN_TICK + 100,
            ..World::default()
        };
        let data = UnitData::default();
        let history = EnemyStructureHistory::default();
        let mut p = unit(1, 60);
        p.x = 8.0;
        p.y = 8.0;
        w.allies.insert(1, p);
        // 16x16 map where left columns are pathable and rightmost columns (x >= 12) are cliff.
        let mut pathing = [0u8; 32];
        for row in 0..16 {
            pathing[row * 2] = 0xff; // x = 0..8 pathable
            pathing[row * 2 + 1] = 0xf0; // x = 8..12 pathable, x = 12..16 unpathable (MSB first)
        }
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend(pathing);
        let map = MapInfo::decode(&raw).unwrap();
        assert!(map.pathable(7.5, 8.0));
        assert!(!map.pathable(13.5, 8.0));
        let pts = sites_with_map(&w, &data, &history, Some(&map), None, &[]);
        assert!(!pts.is_empty());
        assert!(
            pts.iter().all(|&(x, y)| tile_pathable_margin(&map, x, y)),
            "unpathable cliff warp points must be excluded post-5:00"
        );
        // Recording a recent warp at pts[0] removes pts[0] for RECENT_WARP_TTL_LOOPS.
        let recent = vec![(w.tick.saturating_sub(4), pts[0])];
        let next_pts = sites_with_map(&w, &data, &history, Some(&map), None, &recent);
        assert!(
            !next_pts.contains(&pts[0]),
            "recent in-flight warp tile must be fanned out to a fresh tile"
        );
    }
}
