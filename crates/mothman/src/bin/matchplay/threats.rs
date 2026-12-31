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
const ONE_BASE_PRODUCTION_START: u32 = 2_240;
const TWO_BASE_PRODUCTION_START: u32 = 2_576;
const EARLY_THREE_PRODUCERS_END: u32 = 3_920;
const EARLY_FOUR_PRODUCERS_END: u32 = 5_152;
const HOME_BREACH_VALUE: u32 = 175;
const EARLY_ATTACK_VALUE: u32 = 200;

const HATCHERY: u32 = 86;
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

/// Visible parts of frame-perception.rkt and bo-executor.rkt. The raw frame
/// does not establish that an unseen main or expansion is empty.
pub fn observe(world: &World, data: &UnitData, map: &MapInfo) -> Threats {
    observe_visible(world, data, &map.start_locations)
}

fn observe_visible(world: &World, data: &UnitData, starts: &[Point]) -> Threats {
    signals(world, data, starts).0
}

pub fn signals(world: &World, data: &UnitData, starts: &[Point]) -> (Threats, ScoutSignals) {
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
    let mut production = 0;
    let mut proxy = false;
    let mut zealots = 0;
    let mut crossed_zealots = 0;
    let mut zerglings = 0;
    let mut crossed_zerglings = 0;
    let mut roaches = 0;
    let mut reapers = 0;
    let mut early_unit = false;
    let mut crossed_value = 0;

    for (&tag, enemy) in &world.enemies {
        if tag != enemy.tag || !live(world, enemy) || !enemy_visible(world, enemy) {
            continue;
        }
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
        enemy_halls += usize::from(hall);
        let produces = !enemy.flying && production_structure(kind);
        production += usize::from(produces);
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
    let mass_production =
        (enemy_halls == 1 && world.tick >= ONE_BASE_PRODUCTION_START && production >= 3)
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
            || (one_base && (proxy || unit_signature || early_attack))
            || mass_production,
    };
    let scouts = ScoutSignals {
        enemy_worker_rush: threats.workers,
        enemy_cannon_rush: cannons,
        enemy_early_pool: early_pool,
        enemy_proxy_or_missing_prod: proxy,
        enemy_one_base_allin: one_base && (unit_signature || early_attack || mass_production),
        // A contested natural alone does not prove that its footprint is blocked.
        ..ScoutSignals::default()
    };
    (threats, scouts)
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
}
