//! Clear the observed obstruction from a rejected expansion footprint.
use mothman::{
    actions::Target,
    arbitration::Intent,
    perception::{enemy_visible, ground_range},
    scheduler::Candidate,
    world::{Unit, UnitData, UnitType, World},
};
use std::num::NonZeroU32;

type Point = (f32, f32);
pub(super) const SOURCE: u32 = 32;
const STOP: u32 = 4;
const MOVE: u32 = 16;
const PATROL: u32 = 17;
const HOLD_POSITION: u32 = 18;
const ATTACK: u32 = 23;
pub(super) const HALL_HALF: f32 = 2.5;
const EXIT_MARGIN: f32 = 0.75;
const LOCAL_CLEAR: f32 = 12.;

fn point(u: &Unit) -> Point {
    (u.x, u.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn live_ground(world: &World, u: &Unit) -> bool {
    u.health > 0.
        && !u.flying
        && !u.hallucination
        && !u.lifted()
        && !world.dead_units.contains(&u.tag)
}

fn overlaps(pad: Point, u: &Unit, kind: &UnitType) -> bool {
    let x = (u.x - pad.0).abs();
    let y = (u.y - pad.1).abs();
    if kind.structure {
        // Structure collision radii extend past their actual square footprints.
        let half = (u.radius * 2.).floor() * 0.5;
        x < HALL_HALF + half && y < HALL_HALF + half
    } else {
        (x - HALL_HALF).max(0.).hypot((y - HALL_HALF).max(0.)) < u.radius.max(0.01)
    }
}

fn unused(u: &Unit, external: &[Candidate]) -> bool {
    u.orders.is_empty() && !external.iter().any(|order| order.tags.contains(&u.tag))
}

// Nudge non-fighting friendly units out of a rejected 5x5 expansion footprint
// even when they hold routine/hold/patrol orders or a MOVE targeting inside the pad,
// without interrupting outbound moves, combat attacks, builds, or active mining (#701).
fn nudgeable_ally(u: &Unit, pad: Point, external: &[Candidate]) -> bool {
    if external.iter().any(|order| order.tags.contains(&u.tag)) {
        return false;
    }
    match u.orders.as_slice() {
        [] => true,
        [order] if matches!(order.ability, STOP | PATROL | HOLD_POSITION) => true,
        [order] if order.ability == MOVE => order.point_xy().is_some_and(|(tx, ty)| {
            let margin = HALL_HALF + u.radius.max(0.01) + 0.25;
            (tx - pad.0).abs() < margin && (ty - pad.1).abs() < margin
        }),
        _ => false,
    }
}

// A successful placement query can ignore mobile allies. A landing still
// needs their collision circles to clear the footprint before touchdown.
pub(super) fn occupied(world: &World, data: &UnitData, pad: Point) -> bool {
    world.allies.values().any(|u| {
        live_ground(world, u)
            && data
                .units
                .get(&u.kind)
                .is_some_and(|k| !k.structure && overlaps(pad, u, k))
    })
}

fn options(pad: Point, unit: &Unit) -> [Point; 8] {
    let offset = HALL_HALF + unit.radius.max(0.) + EXIT_MARGIN;
    let across = (unit.x - pad.0).clamp(-HALL_HALF, HALL_HALF);
    let along = (unit.y - pad.1).clamp(-HALL_HALF, HALL_HALF);
    [
        (offset, along),
        (-offset, along),
        (across, offset),
        (across, -offset),
        (offset, offset),
        (offset, -offset),
        (-offset, offset),
        (-offset, -offset),
    ]
    .map(|(x, y)| (x + pad.0, y + pad.1))
}

fn candidate(tag: u64, ability: u32, target: Target) -> Candidate {
    Candidate {
        source: SOURCE,
        ability,
        tags: vec![tag],
        target,
        intent: Intent::Routine,
        value: 1,
        events: NonZeroU32::MIN,
    }
}

/// The caller selects a desired expansion with a concrete placement refusal.
/// Unknown obstructions are handled by the ordinary placement retry.
pub(super) fn propose<E>(
    world: &World,
    data: &UnitData,
    pad: Point,
    allow_enemy: bool,
    mut paths: impl FnMut(u64, &[Point]) -> Result<Vec<f32>, E>,
    external: &mut Vec<Candidate>,
) -> Result<(), E> {
    if !pad.0.is_finite() || !pad.1.is_finite() {
        return Ok(());
    }
    let kind = |u: &Unit| data.units.get(&u.kind);
    let free = |u: &Unit| {
        live_ground(world, u)
            && u.progress >= 1.
            && unused(u, external)
            && kind(u).is_some_and(|k| !k.structure && k.movement_speed > 0.)
    };
    let enemy_ground = |u: &Unit| live_ground(world, u) && enemy_visible(world, u);
    let dangerous = |u: &Unit, position: Point, clearance: f32| {
        enemy_ground(u)
            && kind(u).is_some_and(|k| {
                let range = ground_range(u, k);
                range > 0. && distance(point(u), position) <= range + u.radius + clearance
            })
    };
    let ally = world
        .allies
        .values()
        .filter(|u| {
            live_ground(world, u)
                && u.progress >= 1.
                && nudgeable_ally(u, pad, external)
                && kind(u).is_some_and(|k| !k.structure && k.movement_speed > 0.)
                && !world
                    .enemies
                    .values()
                    .any(|e| dangerous(e, point(u), u.radius + EXIT_MARGIN))
        })
        .filter(|u| kind(u).is_some_and(|k| overlaps(pad, u, k)))
        .min_by_key(|u| u.tag);
    if let Some(unit) = ally {
        let sites: Vec<_> = options(pad, unit)
            .into_iter()
            .filter(|&site| {
                !world
                    .enemies
                    .values()
                    .any(|u| dangerous(u, site, unit.radius + EXIT_MARGIN))
            })
            .collect();
        if !sites.is_empty()
            && let Some((&(x, y), _)) = sites
                .iter()
                .zip(paths(unit.tag, &sites)?)
                .filter(|(_, d)| d.is_finite() && *d > 0. && *d <= LOCAL_CLEAR)
                .min_by(|(_, a), (_, b)| a.total_cmp(b))
        {
            external.push(candidate(unit.tag, MOVE, Target::Point { x, y }));
        }
        return Ok(());
    }
    if !allow_enemy {
        return Ok(());
    }
    let blocker = world
        .enemies
        .values()
        .filter(|u| u.kind != 47 && u.cloak != 1 && enemy_ground(u))
        .filter(|u| kind(u).is_some_and(|k| overlaps(pad, u, k)))
        .min_by(|a, b| {
            distance(point(a), pad)
                .total_cmp(&distance(point(b), pad))
                .then_with(|| a.tag.cmp(&b.tag))
        });
    let Some(blocker) = blocker else {
        return Ok(());
    };
    let attacker = world
        .allies
        .values()
        .filter(|u| !matches!(u.kind, 45 | 84 | 104) && free(u))
        .filter(|u| {
            let Some(k) = kind(u) else { return false };
            ground_range(u, k) > 0.
                && distance(point(u), pad) <= LOCAL_CLEAR
                && mothman::defense::in_reach(u, k, blocker)
                && !world
                    .enemies
                    .values()
                    .any(|e| dangerous(e, point(u), u.radius + EXIT_MARGIN))
        })
        .min_by(|a, b| {
            distance(point(a), point(blocker))
                .total_cmp(&distance(point(b), point(blocker)))
                .then_with(|| a.tag.cmp(&b.tag))
        });
    if let Some(unit) = attacker {
        external.push(candidate(unit.tag, ATTACK, Target::Unit(blocker.tag)));
    }
    Ok(())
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
            radius: 0.5,
            health: 50.,
            progress: 1.,
            ..Unit::default()
        }
    }

    #[test]
    fn landing_checks_ground_traffic_even_with_an_active_order() {
        let mut world = World::default();
        let data = types();
        let mut marine = unit(1, 48, 2.75, 0.);
        marine.orders.push(Order {
            ability: MOVE,
            ..Default::default()
        });
        world.allies.insert(1, marine);
        assert!(occupied(&world, &data, (0., 0.)));
        assert!(!occupied(&world, &data, (0., 3.)));
        world.allies.get_mut(&1).unwrap().flying = true;
        assert!(!occupied(&world, &data, (0., 0.)));
    }

    fn types() -> UnitData {
        let mut data = UnitData::default();
        for (kind, structure, ground_range) in [
            (84, false, 0.1),
            (48, false, 5.),
            (60, true, 0.),
            (105, false, 0.1),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    structure,
                    ground_range,
                    movement_speed: if structure { 0. } else { 3. },
                    ..UnitType::default()
                },
            );
        }
        data
    }

    #[test]
    fn idle_friendly_at_footprint_edge_clears_before_any_enemy_attack() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 84, 2.75, 0.));
        world.allies.insert(2, unit(2, 48, 4., 0.));
        world.enemies.insert(3, unit(3, 60, 0., 0.));
        let mut orders = Vec::new();
        propose(
            &world,
            &types(),
            (0., 0.),
            true,
            |tag, sites| {
                assert_eq!(tag, 1);
                Ok::<_, ()>(
                    sites
                        .iter()
                        .map(|&site| distance((2.75, 0.), site))
                        .collect(),
                )
            },
            &mut orders,
        )
        .unwrap();
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, MOVE);
        assert_eq!(orders[0].tags, [1]);
        assert!(matches!(orders[0].target, Target::Point { x, y: 0. } if x > 3.));
    }

    #[test]
    fn unrouteable_or_busy_friend_does_not_receive_a_move() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 84, 2.75, 0.));
        let mut orders = Vec::new();
        propose(
            &world,
            &types(),
            (0., 0.),
            false,
            |_, sites| Ok::<_, ()>(vec![0.; sites.len()]),
            &mut orders,
        )
        .unwrap();
        assert!(orders.is_empty());
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: MOVE,
            ..Order::default()
        });
        propose(
            &world,
            &types(),
            (0., 0.),
            false,
            |_, _| -> Result<Vec<f32>, ()> { panic!("do not query for a busy ally") },
            &mut orders,
        )
        .unwrap();
        assert!(orders.is_empty());
    }

    #[test]
    fn local_combat_targets_only_an_observed_blocker_without_exposing_itself() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 48, 4., 0.));
        world.enemies.insert(2, unit(2, 60, 0., 0.));
        world.enemies.insert(3, unit(3, 60, 6., 0.));
        let query = |_, _: &[Point]| -> Result<Vec<f32>, ()> { panic!("no move query") };
        let mut orders = Vec::new();
        propose(&world, &types(), (0., 0.), false, query, &mut orders).unwrap();
        assert!(orders.is_empty());
        propose(&world, &types(), (0., 0.), true, query, &mut orders).unwrap();
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, ATTACK);
        assert_eq!(orders[0].target, Target::Unit(2));
        orders.clear();
        world.enemies.insert(4, unit(4, 105, 4., 1.));
        propose(&world, &types(), (0., 0.), true, query, &mut orders).unwrap();
        assert!(orders.is_empty());
    }

    #[test]
    fn w25_nudges_hold_patrol_and_inpad_move_allies_without_interrupting_combat_or_outbound_move() {
        let data = types();
        let path_fn = |_tag, sites: &[Point]| {
            Ok::<_, ()>(sites.iter().map(|&s| distance((0.0, 0.0), s)).collect())
        };

        // 1. Hold Position, Patrol, and MOVE targeting inside the 5x5 pad all get nudged out.
        for order in [
            Order::none(HOLD_POSITION),
            Order::point(PATROL, 1.0, 1.0),
            Order::point(MOVE, 0.5, 0.5),
        ] {
            let mut world = World::default();
            let mut marine = unit(1, 48, 0.0, 0.0);
            marine.orders.push(order);
            world.allies.insert(1, marine);
            let mut orders = Vec::new();
            propose(&world, &data, (0.0, 0.0), false, path_fn, &mut orders).unwrap();
            assert_eq!(
                orders.len(),
                1,
                "expected routine order {order:?} inside pad to be nudged out"
            );
            assert_eq!(orders[0].ability, MOVE);
        }

        // 2. MOVE already heading outside the 5x5 pad and ATTACK orders are NOT interrupted.
        for order in [
            Order::point(MOVE, 10.0, 0.0),
            Order::point(ATTACK, 10.0, 0.0),
        ] {
            let mut world = World::default();
            let mut marine = unit(1, 48, 0.0, 0.0);
            marine.orders.push(order);
            world.allies.insert(1, marine);
            let mut orders = Vec::new();
            propose(&world, &data, (0.0, 0.0), false, path_fn, &mut orders).unwrap();
            assert!(
                orders.is_empty(),
                "outbound/combat order {order:?} must not be interrupted"
            );
        }
    }
}
