//! Player-visible evidence for opening and defense decisions.

use mothman::books::transitions::ScoutSignals;
use mothman::{
    perception::enemy_visible,
    world::{MapInfo, Unit, UnitData, UnitType, World},
};

const WORKER_RUSH_END: u32 = 4_704;
const CANNON_RUSH_END: u32 = 4_500;
const EARLY_POOL_END: u32 = 3_800;
const TWO_BASE_EARLY_POOL_END: u32 = 2_800;
const EARLY_RUSH_UNITS_END: u32 = 5_040;
const EARLY_ATTACK_END: u32 = 5_376;
const ONE_BASE_PRODUCTION_START: u32 = 1_008;
const ONE_BASE_GASLESS_PROD_START: u32 = 1_568;
const MISSING_MAIN_PROD_START: u32 = 1_680;
const MISSING_MAIN_PROD_ZERG_START: u32 = 2_016;
const TWO_BASE_PRODUCTION_START: u32 = 2_576;
const EARLY_THREE_PRODUCERS_END: u32 = 3_920;
const EARLY_FOUR_PRODUCERS_END: u32 = 5_152;
const HOME_BREACH_VALUE: u32 = 175;
const EARLY_ATTACK_VALUE: u32 = 200;

const HATCHERY: u32 = 86;
const SPAWNING_POOL: u32 = 89;
const ZEALOT: u32 = 73;
const MARAUDER: u32 = 51;
const BUNKER: u32 = 24;
const PHOTON_CANNON: u32 = 66;
const SPINE_CRAWLER: u32 = 98;
const PLANETARY_FORTRESS: u32 = 130;
const NYDUS_CANAL: u32 = 142;
const PYLON: u32 = 60;
const FORGE: u32 = 63;

type Point = (f32, f32);

pub(super) use mothman::perception::air_attacker;

// With no miners left, there may be nobody taking damage. The attackers
// can still occupy the only mineral line where a worker could restart.
pub(super) fn occupied_line(world: &World) -> Option<u64> {
    use mothman::perception::{MINERAL_RADIUS, town_hall};
    let mut halls = world
        .allies
        .values()
        .filter(|h| h.progress >= 1. && town_hall(h, world));
    let hall = halls.next()?;
    if halls.next().is_some() {
        return None;
    }
    let range = |e: &Unit| distance_sq(point(hall), point(e));
    world
        .enemies
        .values()
        .filter(|e| matches!(e.kind, 45 | 84 | 104) && live(world, e) && enemy_visible(world, e))
        .filter(|e| f64::from(range(e)) <= MINERAL_RADIUS.powi(2))
        .min_by(|a, b| range(a).total_cmp(&range(b)).then(a.tag.cmp(&b.tag)))
        .map(|e| e.tag)
}

pub(super) fn air_warning(
    world: &World,
    data: &UnitData,
    history: &mothman::owm::EnemyStructureHistory,
) -> bool {
    // Starport, Fleet Beacon, Stargate, Spire or Greater Spire. The
    // structure history clears destroyed and disproven sightings.
    history
        .records()
        .any(|r| matches!(r.kind, 28 | 64 | 67 | 92 | 102))
        || attacking_air(world, data).next().is_some()
}

pub(super) fn attacking_air<'a>(
    world: &'a World,
    data: &'a UnitData,
) -> impl Iterator<Item = &'a Unit> {
    world.enemies.values().filter(|u| {
        u.health > 0.
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && enemy_visible(world, u)
            && air_attacker(u, data)
    })
}

/// Detect an untargetable cloaked/burrowed raid hitting our mineral line when a worker near
/// an owned town hall loses health/shields or dies with ZERO visible enemy attackers nearby
/// and no active ground hazard covering that worker (#605 Target #5 / #5257861).
pub(super) fn unseen_mineral_line_attack(
    before: &World,
    now: &World,
    data: &UnitData,
) -> Option<Point> {
    let halls: Vec<Point> = now
        .allies
        .values()
        .filter(|u| live(now, u) && town_hall(u.kind) && !u.flying)
        .map(point)
        .collect();
    if halls.is_empty() {
        return None;
    }
    let visible_attackers: Vec<(&Unit, f32)> = now
        .enemies
        .values()
        .filter(|e| {
            live(now, e)
                && enemy_visible(now, e)
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|k| k.ground_range > 0.0 || k.air_range > 0.0)
        })
        .map(|e| {
            let r = data
                .units
                .get(&e.kind)
                .map_or(8.0, |k| k.ground_range.max(k.air_range) + e.radius + 4.0)
                .max(12.0);
            (e, r)
        })
        .collect();
    for (&tag, prev) in &before.allies {
        if !matches!(prev.kind, 45 | 84 | 104) || prev.health <= 0.0 || prev.hallucination {
            continue;
        }
        let wp = point(prev);
        if !halls
            .iter()
            .any(|&hp| distance_sq(wp, hp) <= 14.5_f32.powi(2))
        {
            continue;
        }
        let harmed = if now.dead_units.contains(&tag) {
            // Confirm it wasn't simply a Drone morphing into a structure.
            prev.orders.is_empty()
                || prev.orders.iter().all(|o| {
                    !data
                        .units
                        .values()
                        .any(|ty| ty.structure && ty.ability == o.ability)
                })
        } else if let Some(cur) = now.allies.get(&tag) {
            cur.health + cur.shield + 0.5 < prev.health + prev.shield
        } else {
            false
        };
        if !harmed {
            continue;
        }
        let in_hazard = now.effects.iter().any(|ef| {
            ef.ground_hazard_radius().is_some_and(|r| {
                let rad = (r as f32) + prev.radius + 1.0;
                ef.positions
                    .iter()
                    .any(|&ep| distance_sq(wp, ep) <= rad * rad)
            })
        });
        if in_hazard {
            continue;
        }
        let explained = visible_attackers
            .iter()
            .any(|&(e, r)| distance_sq(wp, point(e)) <= r * r);
        if !explained {
            return Some(wp);
        }
    }
    None
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Threats {
    pub workers: bool,
    pub cannons: bool,
    pub unsafe_natural: bool,
    pub rush: bool,
}

/// Fog-honest early proxy scout memory: latches when a live post-1:15 (1:30 Zerg) scout
/// explores the enemy main plateau and confirms 1 base with zero main production, and clears
/// immediately once production, a 2nd base, or the early-game window ends.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ProxyScoutMemory {
    pub missing_main_prod: bool,
}

/// Observe player-visible threats combined with fog-retained `EnemyStructureHistory`
/// and optional empty-main proxy scout memory.
pub fn observe_with_history(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    history: &mothman::owm::EnemyStructureHistory,
) -> Threats {
    let mut mem = ProxyScoutMemory::default();
    signals_with_map(world, data, map, history, &mut mem).0
}

#[cfg(test)]
fn observe_visible(world: &World, data: &UnitData, starts: &[Point]) -> Threats {
    signals_with_history(
        world,
        data,
        starts,
        &mothman::owm::EnemyStructureHistory::default(),
    )
    .0
}

pub fn signals_with_map(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    history: &mothman::owm::EnemyStructureHistory,
    proxy_memory: &mut ProxyScoutMemory,
) -> (Threats, ScoutSignals) {
    signals_inner(
        world,
        data,
        &map.start_locations,
        Some(map),
        history,
        proxy_memory,
    )
}

#[cfg(test)]
pub fn signals_with_history(
    world: &World,
    data: &UnitData,
    starts: &[Point],
    history: &mothman::owm::EnemyStructureHistory,
) -> (Threats, ScoutSignals) {
    let mut mem = ProxyScoutMemory::default();
    signals_inner(world, data, starts, None, history, &mut mem)
}

fn signals_inner(
    world: &World,
    data: &UnitData,
    starts: &[Point],
    map: Option<&MapInfo>,
    history: &mothman::owm::EnemyStructureHistory,
    proxy_memory: &mut ProxyScoutMemory,
) -> (Threats, ScoutSignals) {
    let mut halls: Vec<_> = world
        .allies
        .values()
        .filter(|unit| live(world, unit) && town_hall(unit.kind) && !unit.flying)
        .collect();
    halls.sort_unstable_by_key(|unit| unit.tag);
    let Some(&main) = halls.first() else {
        return Default::default();
    };
    let other_starts = starts
        .iter()
        .copied()
        .filter(|&start| distance_sq(start, point(main)) > 20.0f32.powi(2));
    let enemy_start = sole(other_starts);
    let natural = natural_pad(world, data, main, &halls);
    let inner_halls: Vec<_> = halls
        .iter()
        .copied()
        .filter(|hall| halls.len() <= 3 || distance_sq(point(main), point(hall)) <= 38.0f32.powi(2))
        .collect();

    let mut close_workers = 0;
    let mut total_combat_supply = 0.0;
    let mut local_combat_supply = 0.0;
    let mut fortification = false;
    let mut cannons = false;
    let mut home_contact = false;
    let mut home_combat_value = 0;
    let mut natural_contested = false;
    let mut enemy_halls = 0;
    let mut enemy_main_hall: Option<(u32, Point)> = None;
    let mut production = 0;
    let mut enemy_has_main_production = false;
    let mut early_basic_production = 0;
    let mut enemy_gas = 0;
    let mut enemy_cyber_or_addon = false;
    let mut proxy = false;
    let mut zealots = 0;
    let mut crossed_zealots = 0;
    let mut zerglings = 0;
    let mut crossed_zerglings = 0;
    let mut roaches = 0;
    let mut reapers = 0;
    let mut early_unit = false;
    let mut crossed_value = 0;
    let mut counted_tags = std::collections::HashSet::new();

    for (&tag, enemy) in &world.enemies {
        if tag != enemy.tag || !live(world, enemy) || !enemy_visible(world, enemy) {
            continue;
        }
        counted_tags.insert(tag);
        let kind = enemy.kind;
        let near = closest_sq(point(enemy), &halls);
        let inner = closest_sq(point(enemy), &inner_halls);
        let crossed = near <= 55.0f32.powi(2)
            || enemy_start.is_some_and(|start| {
                distance_sq(point(enemy), point(main)) < distance_sq(point(enemy), start)
            });

        close_workers += usize::from(matches!(kind, 45 | 84 | 104) && near <= 26.0f32.powi(2));
        fortification |=
            matches!(kind, PLANETARY_FORTRESS | BUNKER | 32 | 33) && near <= 30.0f32.powi(2);
        // Pylons and Forges count only when the structure itself is forward.
        cannons |= !enemy.flying
            && matches!(kind, PHOTON_CANNON | BUNKER | SPINE_CRAWLER | PYLON | FORGE)
            && near <= 38.0f32.powi(2);

        let hall = !enemy.flying && town_hall(kind);
        if hall {
            enemy_halls += 1;
            let pt = point(enemy);
            enemy_main_hall = Some(match (enemy_main_hall, enemy_start) {
                (Some(prev), Some(start))
                    if distance_sq(prev.1, start) <= distance_sq(pt, start) =>
                {
                    prev
                }
                (Some(prev), None) => prev,
                _ => (kind, pt),
            });
        }
        let produces = !enemy.flying && production_structure(kind);
        production += usize::from(produces);
        enemy_has_main_production |= produces || (!enemy.flying && kind == SPAWNING_POOL);
        early_basic_production += usize::from(!enemy.flying && matches!(kind, 21 | 62 | 133));
        enemy_gas += usize::from(gas_structure(kind));
        enemy_cyber_or_addon |= !enemy.flying && matches!(kind, 37 | 38 | 72);
        proxy |= !enemy.flying
            && (produces
                || matches!(
                    kind,
                    23 | BUNKER | PYLON | FORGE | PHOTON_CANNON | 72 | SPINE_CRAWLER | 99 | 1910
                ))
            && near <= 36.0f32.powi(2);

        let combat = combat_type(data, kind);
        let combat_value = combat.map_or(0, |info| combat_cost(kind, info));
        if let Some(info) = combat {
            total_combat_supply += info.food_required;
            if near <= 30.0f32.powi(2) {
                local_combat_supply += info.food_required;
            }
            if crossed {
                crossed_value += combat_value;
            }
        }

        let attack_structure = !enemy.flying
            && matches!(
                kind,
                PHOTON_CANNON | BUNKER | SPINE_CRAWLER | PLANETARY_FORTRESS | NYDUS_CANAL
            );
        if combat.is_some() || attack_structure {
            home_contact |= near <= 26.0f32.powi(2);
            if inner <= 34.0f32.powi(2) {
                home_combat_value += if attack_structure {
                    HOME_BREACH_VALUE
                } else {
                    combat_value
                };
            }
        }
        natural_contested |=
            (combat.is_some() || hall || (attack_structure && kind != NYDUS_CANAL))
                && natural.is_some_and(|pad| distance_sq(pad, point(enemy)) <= 11.5f32.powi(2));

        zealots += usize::from(kind == ZEALOT);
        crossed_zealots += usize::from(kind == ZEALOT && crossed);
        zerglings += usize::from(matches!(kind, 105 | 119));
        crossed_zerglings += usize::from(matches!(kind, 105 | 119) && crossed);
        roaches += usize::from(matches!(kind, 110 | 118));
        reapers += usize::from(kind == 49);
        early_unit |= (kind == MARAUDER && crossed) || matches!(kind, 32 | 33 | 688 | 690 | 692);
    }

    // Merge fog-retained enemy structures from `EnemyStructureHistory` so early scouted
    // 1-base production rushes (e.g. 3-Gate at 0:51 in #5259351) persist after the worker
    // scout leaves vision or dies.
    for rec in history.records() {
        if rec.visible
            || rec.flying
            || counted_tags.contains(&rec.tag)
            || world.dead_units.contains(&rec.tag)
        {
            continue;
        }
        let kind = rec.kind;
        let pt = (rec.x, rec.y);
        let near = closest_sq(pt, &halls);
        cannons |= matches!(kind, PHOTON_CANNON | BUNKER | SPINE_CRAWLER | PYLON | FORGE)
            && near <= 38.0f32.powi(2);
        let hall = town_hall(kind);
        if hall {
            enemy_halls += 1;
            enemy_main_hall = Some(match (enemy_main_hall, enemy_start) {
                (Some(prev), Some(start))
                    if distance_sq(prev.1, start) <= distance_sq(pt, start) =>
                {
                    prev
                }
                (Some(prev), None) => prev,
                _ => (kind, pt),
            });
        }
        let produces = production_structure(kind);
        production += usize::from(produces);
        enemy_has_main_production |= produces || kind == SPAWNING_POOL;
        early_basic_production += usize::from(matches!(kind, 21 | 62 | 133));
        enemy_gas += usize::from(gas_structure(kind));
        enemy_cyber_or_addon |= matches!(kind, 37 | 38 | 72);
        proxy |= (produces
            || matches!(
                kind,
                23 | BUNKER | PYLON | FORGE | PHOTON_CANNON | 72 | SPINE_CRAWLER | 99 | 1910
            ))
            && near <= 36.0f32.powi(2);
    }

    let worker_contact = world.tick < WORKER_RUSH_END
        && close_workers >= 5
        && local_combat_supply <= 4.0
        && !fortification;
    let home_breach = worker_contact || (home_contact && home_combat_value >= HOME_BREACH_VALUE);
    let cannons = world.tick <= CANNON_RUSH_END && cannons;
    let one_base = enemy_halls <= 1;
    let early_pool = world.tick <= EARLY_POOL_END
        && zerglings > 0
        && ((world.tick <= TWO_BASE_EARLY_POOL_END
            && (zerglings >= 4 || (one_base && crossed_zerglings >= 2)))
            || (one_base && crossed_zerglings >= 6)
            || zerglings >= 10
            || home_breach);
    let unit_signature = world.tick <= EARLY_RUSH_UNITS_END
        && (early_unit || crossed_zealots >= 2 || zealots >= 3 || roaches >= 4 || reapers >= 2);
    let early_attack = world.tick <= EARLY_ATTACK_END && crossed_value >= EARLY_ATTACK_VALUE;
    let geysers_checked = enemy_main_hall.is_some_and(|(_, main_pt)| {
        world
            .neutral
            .values()
            .filter(|n| {
                n.vespene_contents > 0
                    && !world.dead_units.contains(&n.tag)
                    && distance_sq(point(n), main_pt) <= 12.0_f32.powi(2)
            })
            .all(|g| world.visibility(g.x, g.y).is_none_or(|v| v >= 1))
    });
    if enemy_halls >= 2 || enemy_has_main_production || world.tick > EARLY_THREE_PRODUCERS_END {
        proxy_memory.missing_main_prod = false;
    } else if let Some((hall_kind, main_pt)) = enemy_main_hall {
        let min_tick = if matches!(hall_kind, HATCHERY | 100 | 101) {
            MISSING_MAIN_PROD_ZERG_START
        } else {
            MISSING_MAIN_PROD_START
        };
        if enemy_halls == 1
            && world.tick >= min_tick
            && main_production_zone_explored(world, map, main_pt)
        {
            proxy_memory.missing_main_prod = true;
        }
    }
    let proxy_or_missing = proxy || proxy_memory.missing_main_prod;
    let early_gasless_two_prod = enemy_halls == 1
        && world.tick >= ONE_BASE_GASLESS_PROD_START
        && world.tick <= EARLY_THREE_PRODUCERS_END
        && early_basic_production >= 2
        && enemy_gas == 0
        && !enemy_cyber_or_addon
        && geysers_checked;
    let mass_production =
        (enemy_halls == 1 && world.tick >= ONE_BASE_PRODUCTION_START && production >= 3)
            || (enemy_halls == 0
                && world.tick >= ONE_BASE_PRODUCTION_START
                && world.tick <= EARLY_THREE_PRODUCERS_END
                && production >= 3)
            || early_gasless_two_prod
            || (enemy_halls == 2
                && world.tick >= TWO_BASE_PRODUCTION_START
                && ((world.tick <= EARLY_THREE_PRODUCERS_END && production >= 3)
                    || (world.tick <= EARLY_FOUR_PRODUCERS_END && production >= 4)));

    let threats = Threats {
        workers: worker_contact && total_combat_supply <= 4.0,
        cannons,
        unsafe_natural: natural_contested || home_breach,
        rush: early_pool
            || cannons
            || home_breach
            || (one_base && (proxy_or_missing || unit_signature || early_attack))
            || mass_production,
    };
    let scouts = ScoutSignals {
        enemy_worker_rush: threats.workers,
        enemy_cannon_rush: cannons,
        enemy_early_pool: early_pool,
        enemy_proxy_or_missing_prod: proxy_or_missing,
        enemy_one_base_allin: one_base && (unit_signature || early_attack || mass_production),
        // A contested natural alone does not prove that its footprint is blocked.
        ..ScoutSignals::default()
    };
    (threats, scouts)
}

/// Fog-honest check that our scout actually entered and surveyed the enemy main plateau at
/// the current tick (returns `false` when no visibility grid is present or vision is stale).
fn main_production_zone_explored(world: &World, map: Option<&MapInfo>, main_pt: Point) -> bool {
    let Some(main_vis) = world.visibility(main_pt.0, main_pt.1) else {
        return false;
    };
    let mut total = 0u32;
    let mut explored = 0u32;
    let mut visible_now = u32::from(main_vis == 2);
    if let Some(map) = map {
        let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
        let main_elev = map.elevation(main_pt.0, main_pt.1);
        for dy in [-14, -10, -6, -2, 2, 6, 10, 14] {
            for dx in [-14, -10, -6, -2, 2, 6, 10, 14] {
                let d2 = (dx * dx + dy * dy) as f32;
                if !(25.0..=240.25).contains(&d2) {
                    continue;
                }
                let x = main_pt.0 + dx as f32;
                let y = main_pt.1 + dy as f32;
                if x < lo_x as f32
                    || x >= hi_x as f32
                    || y < lo_y as f32
                    || y >= hi_y as f32
                    || !map.pathable(x, y)
                {
                    continue;
                }
                if let Some(elev) = main_elev
                    && map.elevation(x, y) != Some(elev)
                {
                    continue;
                }
                total += 1;
                if let Some(v) = world.visibility(x, y) {
                    if v >= 1 {
                        explored += 1;
                    }
                    if v == 2 {
                        visible_now += 1;
                    }
                }
            }
        }
        total >= 6 && explored * 10 >= total * 6 && visible_now >= 1
    } else {
        for r in [7.0f32, 12.0] {
            for k in 0..8 {
                let ang = k as f32 * std::f32::consts::FRAC_PI_4;
                let x = main_pt.0 + r * ang.cos();
                let y = main_pt.1 + r * ang.sin();
                if let Some(v) = world.visibility(x, y) {
                    total += 1;
                    if v >= 1 {
                        explored += 1;
                    }
                    if v == 2 {
                        visible_now += 1;
                    }
                }
            }
        }
        total >= 12 && explored * 10 >= total * 6 && visible_now >= 1
    }
}

fn live(world: &World, unit: &Unit) -> bool {
    unit.tag != 0
        && !unit.hallucination
        && unit.cloak != 1
        && unit.health.is_finite()
        && unit.health > 0.0
        && unit.x.is_finite()
        && unit.y.is_finite()
        && !world.dead_units.contains(&unit.tag)
}

fn town_hall(kind: u32) -> bool {
    matches!(
        kind,
        18 | 59 | HATCHERY | 100 | 101 | PLANETARY_FORTRESS | 132
    )
}

fn production_structure(kind: u32) -> bool {
    // Barracks, Factory, Starport, Gateway, Warp Gate, Stargate, Robotics
    // Facility, Baneling Nest, Roach Warren, Hydralisk Den, and both Spires.
    matches!(
        kind,
        21 | 27 | 28 | 62 | 67 | 71 | 91 | 92 | 96 | 97 | 102 | 133
    )
}

fn gas_structure(kind: u32) -> bool {
    matches!(kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
}

fn combat_type(data: &UnitData, kind: u32) -> Option<&UnitType> {
    // Supply excludes most temporary summons. Workers, passive scouts
    // and transports are excluded even when they have a listed supply cost.
    if matches!(
        kind,
        45 | 54 | 81 | 82 | 84 | 104 | 106 | 116 | 128 | 129 | 136 | 268 | 893 | 1911 | 1912
    ) {
        return None;
    }
    data.units
        .get(&kind)
        .filter(|info| !info.structure && info.food_required > 0.0)
}

fn combat_cost(kind: u32, info: &UnitType) -> u32 {
    // SC2 buys Zerglings in pairs. The Rattle home-breach calculation
    // assigns the per-body price to each visible Zergling.
    if matches!(kind, 105 | 119) {
        return 25;
    }
    info.mineral_cost + info.vespene_cost
}

fn natural_pad(world: &World, data: &UnitData, main: &Unit, halls: &[&Unit]) -> Option<Point> {
    // Prefer the settled placement, then the builder's observed build order.
    // A separate canonical pad is unavailable before that order.
    let separate = |pad| distance_sq(point(main), pad) > 10.0f32.powi(2);
    let closest = |a: &Point, b: &Point| {
        distance_sq(point(main), *a)
            .total_cmp(&distance_sq(point(main), *b))
            .then_with(|| a.0.total_cmp(&b.0))
            .then_with(|| a.1.total_cmp(&b.1))
    };
    let foundation = halls
        .iter()
        .map(|hall| point(hall))
        .filter(|&pad| separate(pad))
        .min_by(closest);
    foundation.or_else(|| {
        let ability = data.units.get(&HATCHERY)?.ability;
        if ability == 0 {
            return None;
        }
        world
            .allies
            .values()
            .filter(|unit| unit.kind == 104 && live(world, unit))
            .flat_map(|unit| &unit.orders)
            .filter(|order| order.ability == ability)
            .filter_map(|order| order.point_xy())
            .filter(|&pad| pad.0.is_finite() && pad.1.is_finite() && separate(pad))
            .min_by(closest)
    })
}

fn sole<T>(mut values: impl Iterator<Item = T>) -> Option<T> {
    let first = values.next()?;
    values.next().is_none().then_some(first)
}

fn point(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn distance_sq(a: Point, b: Point) -> f32 {
    (a.0 - b.0).powi(2) + (a.1 - b.1).powi(2)
}

fn closest_sq(point_of_interest: Point, bases: &[&Unit]) -> f32 {
    bases
        .iter()
        .map(|base| distance_sq(point_of_interest, point(base)))
        .fold(f32::INFINITY, f32::min)
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Order;

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 40.0,
            progress: 1.0,
            ..Unit::default()
        }
    }

    fn frame() -> (World, UnitData) {
        let mut world = World {
            tick: 3_696,
            ..World::default()
        };
        world.allies.insert(1, unit(1, HATCHERY, 10.0, 10.0));
        let mut data = UnitData::default();
        data.units.insert(
            ZEALOT,
            UnitType {
                mineral_cost: 100,
                food_required: 2.0,
                ..UnitType::default()
            },
        );
        (world, data)
    }

    #[test]
    fn air_warning_tracks_production_in_fog_but_not_scouts_or_stale_aircraft() {
        let (mut world, mut data) = frame();
        let mut history = mothman::owm::EnemyStructureHistory::default();
        data.units.insert(
            67,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(80, UnitType::default());
        data.units.insert(106, UnitType::default());
        world.enemies.insert(2, unit(2, 67, 30., 15.));
        history.observe(&world, &data);
        world.enemies.clear();
        world.tick += 4;
        history.observe(&world, &data);
        assert!(air_warning(&world, &data, &history));
        world.dead_units.push(2);
        history.observe(&world, &data);
        assert!(!air_warning(&world, &data, &history));
        let mut scout = unit(3, 106, 15., 15.);
        scout.flying = true;
        world.enemies.insert(3, scout);
        assert!(!air_warning(&world, &data, &history));
        let mut raider = unit(4, 80, 15., 15.);
        raider.flying = true;
        world.enemies.insert(4, raider);
        assert!(air_warning(&world, &data, &history));
        world.enemies.get_mut(&4).unwrap().hallucination = true;
        assert!(!air_warning(&world, &data, &history));
        world.enemies.get_mut(&4).unwrap().hallucination = false;
        world.dead_units.push(4);
        assert!(!air_warning(&world, &data, &history));
    }

    #[test]
    fn worker_rush_requires_five_nearby_workers_and_excludes_escorted_attacks() {
        let (mut world, data) = frame();
        for tag in 2..=6 {
            world.enemies.insert(tag, unit(tag, 84, 36.0, 10.0));
        }
        assert!(observe_visible(&world, &data, &[]).workers);
        world.enemies.get_mut(&6).unwrap().x = 36.01;
        assert!(!observe_visible(&world, &data, &[]).workers);
        world.enemies.get_mut(&6).unwrap().x = 36.0;
        world.dead_units.push(6);
        assert!(!observe_visible(&world, &data, &[]).workers);
        world.dead_units.clear();
        for tag in 7..=9 {
            world.enemies.insert(tag, unit(tag, ZEALOT, 90.0, 90.0));
        }
        assert!(!observe_visible(&world, &data, &[]).workers);
        world.enemies.retain(|&tag, _| tag < 7);
        world.enemies.insert(7, unit(7, BUNKER, 39.0, 10.0));
        assert!(!observe_visible(&world, &data, &[]).workers);
        world.enemies.remove(&7);
        world.tick = WORKER_RUSH_END;
        assert!(!observe_visible(&world, &data, &[]).workers);
    }

    #[test]
    fn cannon_flag_uses_foundation_position_and_detector_horizon() {
        let (mut world, data) = frame();
        world.tick = CANNON_RUSH_END;
        world.enemies.insert(2, unit(2, 84, 12.0, 10.0));
        world.enemies.insert(3, unit(3, PYLON, 48.01, 10.0));
        assert_eq!(observe_visible(&world, &data, &[]), Threats::default());
        let pylon = world.enemies.get_mut(&3).unwrap();
        pylon.x = 48.0;
        pylon.progress = 0.2;
        assert!(observe_visible(&world, &data, &[]).cannons);
        world.tick += 1;
        assert!(!observe_visible(&world, &data, &[]).cannons);
        world.tick = CANNON_RUSH_END;
        world.enemies.get_mut(&3).unwrap().hallucination = true;
        assert!(!observe_visible(&world, &data, &[]).cannons);
    }

    #[test]
    fn a_blocked_natural_is_separate_from_a_combat_breach() {
        let (mut world, mut data) = frame();
        data.units.insert(
            HATCHERY,
            UnitType {
                ability: 1152,
                ..UnitType::default()
            },
        );
        let mut builder = unit(2, 104, 16.0, 10.0);
        builder.orders.push(Order::point(1152, 33.0, 10.0));
        world.allies.insert(builder.tag, builder);
        world.enemies.insert(3, unit(3, ZEALOT, 33.0, 10.0));
        assert_eq!(
            observe_visible(&world, &data, &[]),
            Threats {
                unsafe_natural: true,
                ..Threats::default()
            }
        );
        world.allies.remove(&2);
        assert_eq!(observe_visible(&world, &data, &[]), Threats::default());
        world.enemies.insert(4, unit(4, ZEALOT, 38.0, 10.0));
        let seen = observe_visible(&world, &data, &[]);
        assert!(seen.unsafe_natural && seen.rush);
    }

    #[test]
    fn two_crossed_zealots_trigger_rush_before_the_home_breach() {
        let (mut world, data) = frame();
        let starts = [(110.0, 10.0)];
        world.enemies.insert(2, unit(2, ZEALOT, 55.0, 10.0));
        assert_eq!(observe_visible(&world, &data, &starts), Threats::default());
        world.enemies.insert(3, unit(3, ZEALOT, 54.0, 10.0));
        assert_eq!(
            observe_visible(&world, &data, &starts),
            Threats {
                rush: true,
                ..Threats::default()
            }
        );
        world.enemies.get_mut(&3).unwrap().hallucination = true;
        assert_eq!(observe_visible(&world, &data, &starts), Threats::default());
    }

    #[test]
    fn unseen_mineral_line_attack_flags_cloaked_hit_and_ignores_visible_or_hazard_hits() {
        let mut data = UnitData::default();
        data.units.insert(
            55,
            UnitType {
                ground_range: 6.0,
                ..UnitType::default()
            },
        );
        let mut before = World {
            tick: 6600,
            ..World::default()
        };
        before.allies.insert(1, unit(1, 59, 20.0, 20.0));
        let mut probe = unit(2, 84, 24.0, 20.0);
        probe.health = 20.0;
        probe.shield = 20.0;
        before.allies.insert(2, probe);

        // 1) Cloaked Banshee damages Probe with zero visible attackers -> MUST flag!
        let mut now = before.clone();
        now.tick = 6608;
        now.allies.get_mut(&2).unwrap().shield = 8.0;
        assert_eq!(
            unseen_mineral_line_attack(&before, &now, &data),
            Some((24.0, 20.0))
        );

        // 2) Once the Banshee is visible in range -> NOT an unseen cloak hit.
        let mut now_vis = now.clone();
        now_vis.enemies.insert(9, unit(9, 55, 28.0, 20.0));
        assert_eq!(unseen_mineral_line_attack(&before, &now_vis, &data), None);

        // 3) If damage came from a visible ground hazard (e.g. Liberator Zone) -> NOT a cloak hit.
        let mut now_hz = now.clone();
        now_hz.effects.push(mothman::world::Effect {
            id: 8,
            owner: 2,
            alliance: 4,
            positions: vec![(24.0, 20.0)],
            radius: 5.0,
        });
        assert_eq!(unseen_mineral_line_attack(&before, &now_hz, &data), None);
    }

    #[test]
    fn early_three_gateways_at_51s_triggers_allin_and_persists_in_fog_via_history() {
        let mut data = UnitData::default();
        for kind in [18, 21, 59, 61, 62, 72] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 1_142, // 0:51 Faster (#5259351 scout arrival)
            ..World::default()
        };
        world.allies.insert(1, unit(1, 18, 10.0, 10.0));
        // Enemy Protoss main far away with 1 Nexus + 3 Gateways, 0 gas, 0 nat.
        world.enemies.insert(10, unit(10, 59, 120.0, 120.0));
        world.enemies.insert(11, unit(11, 62, 114.0, 120.0));
        world.enemies.insert(12, unit(12, 62, 114.0, 116.0));
        world.enemies.insert(13, unit(13, 62, 114.0, 112.0));

        let mut history = mothman::owm::EnemyStructureHistory::default();
        history.observe(&world, &data);
        let (threats, scouts) = signals_with_history(&world, &data, &[(120.0, 120.0)], &history);
        assert!(
            threats.rush && scouts.enemy_one_base_allin,
            "3 Gateways on 1 base at 0:51 must trigger immediate 1-base all-in/rush"
        );

        // Worker scout leaves vision / dies -> world.enemies is now empty, yet history retains it!
        world.enemies.clear();
        world.tick = 1_320;
        history.observe(&world, &data);
        let (fog_threats, fog_scouts) =
            signals_with_history(&world, &data, &[(120.0, 120.0)], &history);
        assert!(
            fog_threats.rush && fog_scouts.enemy_one_base_allin,
            "remembered 3 Gateways in EnemyStructureHistory must persist after scout leaves vision"
        );

        // If enemy expands to a 2nd Nexus, 1-base all-in clears cleanly.
        world.enemies.insert(14, unit(14, 59, 105.0, 100.0));
        world.tick = 1_400;
        history.observe(&world, &data);
        let (_, exp_scouts) = signals_with_history(&world, &data, &[(120.0, 120.0)], &history);
        assert!(
            !exp_scouts.enemy_one_base_allin,
            "expanding to 2 bases must clear enemy_one_base_allin"
        );
    }

    #[test]
    fn early_two_gateways_zero_gas_triggers_without_false_triggering_macro_openings() {
        let mut data = UnitData::default();
        for kind in [18, 20, 21, 59, 61, 62, 72] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        let mut history = mothman::owm::EnemyStructureHistory::default();

        // 1) Normal 1-Gate FE at 1:15 (1 Nexus, 1 Gateway, 1 Assimilator) -> ZERO false trigger!
        let mut w_1gate = World {
            tick: 1_680,
            ..World::default()
        };
        w_1gate.allies.insert(1, unit(1, 18, 10.0, 10.0));
        w_1gate.enemies.insert(10, unit(10, 59, 120.0, 120.0));
        w_1gate.enemies.insert(11, unit(11, 62, 114.0, 120.0));
        w_1gate.enemies.insert(12, unit(12, 61, 126.0, 120.0));
        history.observe(&w_1gate, &data);
        let (t1, s1) = signals_with_history(&w_1gate, &data, &[(120.0, 120.0)], &history);
        assert!(!t1.rush && !s1.enemy_one_base_allin);

        // 2) Normal 1-Rax FE at 1:15 (1 CC, 1 Barracks, 1 Refinery) -> ZERO false trigger!
        let mut w_1rax = World {
            tick: 1_680,
            ..World::default()
        };
        w_1rax.allies.insert(1, unit(1, 59, 10.0, 10.0));
        w_1rax.enemies.insert(20, unit(20, 18, 120.0, 120.0));
        w_1rax.enemies.insert(21, unit(21, 21, 114.0, 120.0));
        w_1rax.enemies.insert(22, unit(22, 20, 126.0, 120.0));
        let mut h_rax = mothman::owm::EnemyStructureHistory::default();
        h_rax.observe(&w_1rax, &data);
        let (t2, s2) = signals_with_history(&w_1rax, &data, &[(120.0, 120.0)], &h_rax);
        assert!(!t2.rush && !s2.enemy_one_base_allin);

        // 3) Normal PvP 2-Gate Cyber Expand (2 Gateways + 1 Assimilator) -> ZERO false trigger!
        let mut w_2gate_gas = w_1gate.clone();
        w_2gate_gas.enemies.insert(13, unit(13, 62, 114.0, 116.0));
        let mut h_2gg = mothman::owm::EnemyStructureHistory::default();
        h_2gg.observe(&w_2gate_gas, &data);
        let (t3, s3) = signals_with_history(&w_2gate_gas, &data, &[(120.0, 120.0)], &h_2gg);
        assert!(!t3.rush && !s3.enemy_one_base_allin);

        // 4) 2-Gate Zealot Rush at 1:10 (2 Gateways, 0 Gas, 0 Nat) -> MUST trigger!
        let mut w_2gate_rush = World {
            tick: 1_568,
            ..World::default()
        };
        w_2gate_rush.allies.insert(1, unit(1, 18, 10.0, 10.0));
        w_2gate_rush.enemies.insert(30, unit(30, 59, 120.0, 120.0));
        w_2gate_rush.enemies.insert(31, unit(31, 62, 114.0, 120.0));
        w_2gate_rush.enemies.insert(32, unit(32, 62, 114.0, 116.0));
        let mut h_rush = mothman::owm::EnemyStructureHistory::default();
        h_rush.observe(&w_2gate_rush, &data);
        let (t4, s4) = signals_with_history(&w_2gate_rush, &data, &[(120.0, 120.0)], &h_rush);
        assert!(
            t4.rush && s4.enemy_one_base_allin,
            "2 Gateways with 0 gas and 0 nat at 1:10 must trigger 1-base rush"
        );
    }

    #[test]
    fn missing_main_production_triggers_on_explored_empty_main_and_persists_in_fog() {
        let mut data = UnitData::default();
        for kind in [18, 20, 21, 59, 62, 86, 89] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        // Build a 64x64 open playable MapInfo with start locations at (12, 12) and (44, 44).
        let wrap = |tag: u8, payload: &[u8]| -> Vec<u8> {
            let mut out = vec![tag];
            let mut n = payload.len();
            loop {
                let mut byte = (n & 0x7f) as u8;
                n >>= 7;
                if n != 0 {
                    byte |= 0x80;
                }
                out.push(byte);
                if n == 0 {
                    break;
                }
            }
            out.extend_from_slice(payload);
            out
        };
        let mut img = vec![0x08, 1, 0x12, 4, 0x08, 64, 0x10, 64];
        img.extend(wrap(0x1a, &[0xff; 512]));
        let start_raw = wrap(0x12, &img);
        let game_info = wrap(0x22, &start_raw);
        let raw = wrap(0x4a, &game_info);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(12.0, 12.0), (44.0, 44.0)];

        let mut world = World {
            tick: MISSING_MAIN_PROD_START, // 1:15 Faster
            ..World::default()
        };
        world.allies.insert(1, unit(1, 18, 12.0, 12.0));
        // Enemy Terran main at (44, 44) with CC + 2 Refineries, ZERO Barracks (proxy 2-Rax!).
        world.enemies.insert(10, unit(10, 18, 44.0, 44.0));
        world.enemies.insert(11, unit(11, 20, 50.0, 44.0));
        world.enemies.insert(12, unit(12, 20, 44.0, 50.0));
        let mut history = mothman::owm::EnemyStructureHistory::default();
        history.observe(&world, &data);

        // 1) No visibility grid -> MUST NOT fire.
        let mut mem = ProxyScoutMemory::default();
        let (t0, s0) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(!t0.rush && !s0.enemy_proxy_or_missing_prod);

        // 2) Unexplored visibility grid (all 0s) -> MUST NOT fire.
        let mut vis = vec![0u8; 64 * 64];
        world.visibility_map = mothman::world::VisibilityMap::from_pixels(64, 64, vis.clone());
        let (t1, s1) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(!t1.rush && !s1.enemy_proxy_or_missing_prod);

        // 3) Scout explored the enemy main plateau (v=1) and actively sees it (v=2) BEFORE 1:15 -> NOT YET.
        for y in 28..=60 {
            for x in 28..=60 {
                vis[y * 64 + x] = if (40..=48).contains(&x) && (40..=48).contains(&y) {
                    2
                } else {
                    1
                };
            }
        }
        world.visibility_map = mothman::world::VisibilityMap::from_pixels(64, 64, vis.clone());
        world.tick = MISSING_MAIN_PROD_START - 1;
        let (t_early, s_early) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(!t_early.rush && !s_early.enemy_proxy_or_missing_prod);

        // 4) At 1:15 with explored empty enemy main + active scout vision -> MUST trigger proxy!
        world.tick = MISSING_MAIN_PROD_START;
        let (t2, s2) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(
            t2.rush && s2.enemy_proxy_or_missing_prod,
            "explored empty enemy Terran main at 1:15 must trigger enemy_proxy_or_missing_prod"
        );

        // 5) Worker scout dies/leaves (vis drops to fog=1, world.enemies empty) -> persists in fog!
        for v in &mut vis {
            if *v == 2 {
                *v = 1;
            }
        }
        world.visibility_map = mothman::world::VisibilityMap::from_pixels(64, 64, vis.clone());
        world.enemies.clear();
        world.tick = MISSING_MAIN_PROD_START + 200;
        history.observe(&world, &data);
        let (t3, s3) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(
            t3.rush && s3.enemy_proxy_or_missing_prod,
            "latched missing_main_prod must persist in fog after scout dies"
        );

        // 6) Enemy Barracks spotted (or 2nd CC spotted) -> clears cleanly!
        let mut vis_back = vis.clone();
        for y in 40..=48 {
            for x in 40..=48 {
                vis_back[y * 64 + x] = 2;
            }
        }
        world.visibility_map = mothman::world::VisibilityMap::from_pixels(64, 64, vis_back.clone());
        world.enemies.insert(13, unit(13, 21, 40.0, 44.0));
        history.observe(&world, &data);
        let (_, s4) = signals_with_map(&world, &data, &map, &history, &mut mem);
        assert!(
            !s4.enemy_proxy_or_missing_prod,
            "spotting a Barracks must clear missing_main_prod"
        );

        // 7) Zerg Hatchery with Spawning Pool at 1:30 must NOT trigger; empty 1-base Zerg at 1:20 must NOT trigger; empty 1-base Zerg at 1:30 triggers.
        let mut wz = World {
            tick: MISSING_MAIN_PROD_START + 100, // 1:20 (< 1:30 Zerg threshold)
            ..World::default()
        };
        wz.visibility_map = mothman::world::VisibilityMap::from_pixels(64, 64, vis_back);
        wz.allies.insert(1, unit(1, 18, 12.0, 12.0));
        wz.enemies.insert(20, unit(20, HATCHERY, 44.0, 44.0));
        let mut hz = mothman::owm::EnemyStructureHistory::default();
        hz.observe(&wz, &data);
        let mut mz = ProxyScoutMemory::default();
        assert!(
            !signals_with_map(&wz, &data, &map, &hz, &mut mz)
                .1
                .enemy_proxy_or_missing_prod
        );
        wz.tick = MISSING_MAIN_PROD_ZERG_START; // 1:30
        assert!(
            signals_with_map(&wz, &data, &map, &hz, &mut mz)
                .1
                .enemy_proxy_or_missing_prod
        );
        wz.enemies.insert(21, unit(21, SPAWNING_POOL, 40.0, 44.0));
        hz.observe(&wz, &data);
        assert!(
            !signals_with_map(&wz, &data, &map, &hz, &mut mz)
                .1
                .enemy_proxy_or_missing_prod
        );
    }
}
