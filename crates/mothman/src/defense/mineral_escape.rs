//! Find a mineral-walk endpoint without claiming or changing the order.

use super::{MapInfo, Point, distance_sq, xy};
use crate::perception::{clears, ground_range, visible_beams};
use crate::world::{Unit, UnitData, World};

use crate::perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS, enemy_visible};

pub fn escape_patch(world: &World, data: &UnitData, worker: &Unit, threat: &Unit) -> Option<u64> {
    choose_patch(world, data, worker, threat, None)
}

/// A defender still belongs to its original mineral line while attacking.
pub(super) fn choose_patch(
    world: &World,
    data: &UnitData,
    worker: &Unit,
    threat: &Unit,
    assigned_patch: Option<u64>,
) -> Option<u64> {
    let hall = mining_base(world, worker, assigned_patch)?;
    let start = xy(worker);
    let order = &worker.orders[0];
    let reach = |a: &Unit| reach(world, data, worker, a);
    let primary = reach(threat)?;
    if distance_sq(start, xy(threat)) > primary.powi(2) {
        return None;
    }
    let others: Vec<_> = world
        .enemies
        .values()
        .filter(|u| u.tag != threat.tag)
        .filter_map(|u| reach(u).map(|r| (xy(u), r)))
        .collect();

    let safe = |patch: &Unit| {
        minerals(world, patch)
            && distance_sq(xy(hall), xy(patch)) <= MINERAL_RADIUS.powi(2)
            && distance_sq(start, xy(patch)) <= LOCAL_WORKER_RADIUS.powi(2)
            && clears(start, xy(patch), xy(threat), primary)
            && others
                .iter()
                .all(|&(point, range)| clears(start, xy(patch), point, range))
    };
    if world.neutral.get(&order.target).is_some_and(safe) {
        return None;
    }
    world
        .neutral
        .values()
        .filter(|patch| safe(patch))
        .min_by(|a, b| {
            distance_sq(start, xy(a))
                .total_cmp(&distance_sq(start, xy(b)))
                .then_with(|| a.tag.cmp(&b.tag))
        })
        .map(|patch| patch.tag)
}

fn minerals(world: &World, patch: &Unit) -> bool {
    patch.tag != 0
        && patch.mineral_contents > 0
        && positioned(patch)
        && !world.dead_units.contains(&patch.tag)
        && world
            .visibility(patch.x, patch.y)
            .is_none_or(|state| state == 2)
}

fn mining_base<'a>(
    world: &'a World,
    worker: &Unit,
    assigned_patch: Option<u64>,
) -> Option<&'a Unit> {
    let town_halls: &[u32] = match worker.kind {
        45 => &[18, 130, 132],
        84 => &[59],
        104 => &[86, 100, 101],
        _ => return None,
    };
    if !alive(worker) || worker.flying || world.dead_units.contains(&worker.tag) {
        return None;
    }
    let [order] = worker.orders.as_slice() else {
        return None;
    };
    let available = |p: &Unit| minerals(world, p);
    let gathering = matches!(order.ability, 1 | 295 | 298 | 1183 | 3666)
        && world.neutral.get(&order.target).is_some_and(available);
    let returning = matches!(order.ability, 296 | 299 | 1184 | 3667)
        && worker.buffs.iter().any(|buff| matches!(buff, 271 | 272));
    let anchor = if gathering {
        Some(order.target)
    } else {
        assigned_patch.filter(|_| matches!(order.ability, super::ATTACK | 3674))
    };
    if !returning && anchor.is_none() {
        return None;
    }

    let start = xy(worker);
    world
        .allies
        .values()
        .filter(|u| {
            town_halls.contains(&u.kind)
                && alive(u)
                && !u.flying
                && u.progress >= 0.999
                && !world.dead_units.contains(&u.tag)
                && distance_sq(start, xy(u)) <= LOCAL_WORKER_RADIUS.powi(2)
                && if let Some(tag) = anchor {
                    world
                        .neutral
                        .get(&tag)
                        .filter(|p| available(p))
                        .is_some_and(|patch| {
                            distance_sq(xy(u), xy(patch)) <= MINERAL_RADIUS.powi(2)
                        })
                } else {
                    order.target == 0 || order.target == u.tag
                }
        })
        .min_by(|a, b| {
            distance_sq(start, xy(a))
                .total_cmp(&distance_sq(start, xy(b)))
                .then_with(|| a.tag.cmp(&b.tag))
        })
}

fn reach(world: &World, data: &UnitData, worker: &Unit, attacker: &Unit) -> Option<f64> {
    if !alive(attacker)
        || attacker.hallucination
        || !enemy_visible(world, attacker)
        || world.dead_units.contains(&attacker.tag)
    {
        return None;
    }
    let range = ground_range(attacker, data.units.get(&attacker.kind)?);
    (range.is_finite() && range > 0.0).then(|| {
        f64::from(range) + f64::from(attacker.radius.max(0.0)) + f64::from(worker.radius.max(0.0))
    })
}

// An early move can buy time for nearby anti-air. Do not count a
// reinforcement on its way from another base or assume a fair duel.
fn has_cover(world: &World, data: &UnitData, base: &Unit, worker: &Unit) -> bool {
    let local = |u: &Unit| distance_sq(xy(base), xy(u)) <= LOCAL_WORKER_RADIUS.powi(2);
    let guards: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            local(u)
                && distance_sq(xy(worker), xy(u)) <= LOCAL_WORKER_RADIUS.powi(2)
                && alive(u)
                && u.progress >= 1.
                && !u.lifted()
                && !world.dead_units.contains(&u.tag)
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| k.air_range > 0. && !k.structure)
        })
        .collect();
    let raid: Vec<_> = visible_beams(world).filter(|u| local(u)).collect();
    crate::engagement::can_intercept(&guards, &guards, &raid, data)
}

/// Steer away from a sustained beam. Gather orders can leave a loaded
/// worker returning cargo underneath the attacker. A Move interrupts it.
pub(super) fn evade_beam(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    w: &Unit,
    pressure: &crate::engagement::Pressure,
) -> Option<Point> {
    let start = xy(w);
    let (enemy, range) = visible_beams(world)
        .filter_map(|u| reach(world, data, w, u).map(|r| (u, r)))
        .filter(|(u, r)| {
            let gap = distance_sq(start, xy(u)).sqrt() - r;
            if gap <= 0. {
                return true;
            }
            // Look ahead at most two normal game seconds. Only the front
            // worker can react early, even when several lie on this line.
            gap <= 2. * f64::from(data.units[&u.kind].movement_speed)
                && pressure.beam_approaching(u, w)
                && world
                    .allies
                    .values()
                    .filter(|a| {
                        crate::perception::worker(a)
                            && alive(a)
                            && !a.lifted()
                            && !world.dead_units.contains(&a.tag)
                    })
                    .min_by(|a, b| super::by_distance(xy(u), a, b))
                    .is_some_and(|a| a.tag == w.tag)
        })
        .min_by(|(a, _), (b, _)| super::by_distance(start, a, b))?;
    let base = if w.orders.is_empty() {
        world
            .allies
            .values()
            .filter(|b| {
                matches!(b.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && alive(b)
                    && !b.flying
                    && b.progress >= 0.999
                    && !world.dead_units.contains(&b.tag)
                    && distance_sq(start, xy(b)) <= LOCAL_WORKER_RADIUS.powi(2)
            })
            .min_by(|a, b| super::by_distance(start, a, b))?
    } else {
        mining_base(world, w, None)?
    };
    let center = xy(enemy);
    let heading = (start.1 - center.1).atan2(start.0 - center.0);
    // Before contact, open a full weapon radius but leave space for
    // formation offsets inside the mining controller's recovery area.
    // In reach, keep the emergency exit and its wider choice of routes.
    let separation = distance_sq(start, center).sqrt();
    let early = separation > range;
    let (radius, limit) = if early {
        if distance_sq(center, xy(base)) > LOCAL_WORKER_RADIUS.powi(2)
            || !has_cover(world, data, base, w)
        {
            return None;
        }
        (separation + range, MINERAL_RADIUS)
    } else {
        (
            range + f64::from(data.units.get(&w.kind)?.movement_speed),
            LOCAL_WORKER_RADIUS,
        )
    };
    [0., 1., -1., 2., -2., 3., -3., 4., -4.]
        .into_iter()
        .find_map(|step| {
            let angle = heading + step * super::FRAC_PI_8;
            let point = (
                center.0 + radius * angle.cos(),
                center.1 + radius * angle.sin(),
            );
            (distance_sq(xy(base), point) <= limit.powi(2)
                && map.pathable(point.0 as f32, point.1 as f32)
                && (!early || super::clear_footprint(world, data, point))
                && world.enemies.values().all(|u| {
                    reach(world, data, w, u).is_none_or(|r| clears(start, point, xy(u), r))
                }))
            .then_some(point)
        })
}

/// Miners exposed to concentrated ranged fire can mineral-walk to the
/// next base. Leave builders, gas workers and existing transfers alone.
pub(super) fn refuge(world: &World, data: &UnitData, worker: &Unit, hit: bool) -> Option<u64> {
    let start = xy(worker);
    // A distant fight must not trigger a base search for every worker.
    if !world.enemies.values().any(|u| {
        data.units.get(&u.kind).is_some_and(|k| {
            ground_range(u, k) > 2.
                && super::in_reach(u, k, worker)
                && alive(u)
                && enemy_visible(world, u)
                && !world.dead_units.contains(&u.tag)
        })
    }) {
        return None;
    }
    if !hit
        && !super::visible_volley(world, data, worker)
            .is_some_and(|damage| damage >= f64::from(worker.health + worker.shield))
    {
        return None;
    }
    let hall = mining_base(world, worker, None)?;
    let threats: Vec<_> = world
        .enemies
        .values()
        .filter_map(|u| reach(world, data, worker, u).map(|r| (xy(u), r)))
        .collect();
    let safe = |point| {
        threats
            .iter()
            .all(|&(enemy, r)| clears(start, point, enemy, r))
    };
    world
        .allies
        .values()
        .filter(|u| {
            u.tag != hall.tag
                && matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                && alive(u)
                && u.progress >= 0.999
                && !u.flying
                && !world.dead_units.contains(&u.tag)
                && safe(xy(u))
        })
        .flat_map(|u| {
            world.neutral.values().filter(move |p| {
                minerals(world, p) && distance_sq(xy(u), xy(p)) <= MINERAL_RADIUS.powi(2)
            })
        })
        .filter(|p| safe(xy(p)))
        .min_by(|a, b| {
            distance_sq(start, xy(a))
                .total_cmp(&distance_sq(start, xy(b)))
                .then(a.tag.cmp(&b.tag))
        })
        .map(|p| p.tag)
}

fn alive(unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health > 0.0
        && unit.health.is_finite()
        && !unit.hallucination
        && positioned(unit)
}

fn positioned(unit: &Unit) -> bool {
    unit.x.is_finite() && unit.y.is_finite()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Order, UnitType};

    #[test]
    fn retreat_segment_does_not_enter_threat_or_move_toward_engaged_attacker() {
        assert!(clears((0.0, 0.0), (0.0, 6.0), (0.0, -2.0), 5.0));
        assert!(!clears((0.0, 0.0), (0.0, -9.0), (0.0, -2.0), 5.0));
        assert!(!clears((0.0, 0.0), (0.0, 9.0), (0.0, 5.0), 2.0));
    }

    #[test]
    fn chooses_local_patch_for_miner_and_mineral_return_only() {
        let u = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.0,
            progress: 1.0,
            ..Unit::default()
        };
        let mut world = World::default();
        world.allies.insert(1, u(1, 59, 1.0));
        for (tag, x) in [(4, -3.0), (5, 5.0), (6, 20.0)] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 500,
                    ..u(tag, 341, x)
                },
            );
        }
        let data = UnitData {
            units: [(
                49,
                UnitType {
                    ground_range: 4.0,
                    ..UnitType::default()
                },
            )]
            .into(),
        };
        let threat = u(7, 49, -2.0);
        let mut worker = u(2, 84, 0.0);
        worker.orders.push(Order {
            ability: 298,
            target: 4,
            ..Order::default()
        });
        assert_eq!(escape_patch(&world, &data, &worker, &threat), Some(5));
        worker.orders[0].target = 5;
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
        worker.orders[0] = Order {
            ability: 299,
            target: 1,
            ..Order::default()
        };
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
        worker.buffs.push(271);
        assert_eq!(escape_patch(&world, &data, &worker, &threat), Some(5));
        world.enemies.insert(8, u(8, 49, 5.0));
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
    }

    #[test]
    fn only_move_exposed_miner_to_clear_completed_base() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 45.,
            progress: 1.,
            ..Unit::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.,
                weapons: vec![crate::world::Weapon {
                    damage: 4.,
                    attacks: 2,
                    target_type: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for (worker, base) in [(45, 18), (104, 86), (84, 59)] {
            data.units.insert(worker, UnitType::default());
            world.allies.insert(1, unit(1, base, 1.));
            world.allies.insert(2, unit(2, base, 27.));
            for (tag, x) in [(3, 4.), (4, 24.)] {
                world.neutral.insert(
                    tag,
                    Unit {
                        mineral_contents: 1500,
                        ..unit(tag, 341, x)
                    },
                );
            }
            let mut miner = unit(5, worker, 2.);
            miner.orders.push(Order {
                ability: 3666,
                target: 3,
                ..Default::default()
            });
            world.enemies.clear();
            world.enemies.insert(6, unit(6, 49, -2.));
            assert_eq!(refuge(&world, &data, &miner, false), None);
            assert_eq!(refuge(&world, &data, &miner, true), Some(4));
            for tag in 7..12 {
                world.enemies.insert(tag, unit(tag, 49, -2.));
            }
            assert_eq!(refuge(&world, &data, &miner, false), Some(4));
            world.allies.get_mut(&2).unwrap().progress = 0.6;
            assert_eq!(refuge(&world, &data, &miner, true), None);
            world.allies.get_mut(&2).unwrap().progress = 1.;
            world.enemies.insert(12, unit(12, 49, 14.));
            assert_eq!(refuge(&world, &data, &miner, true), None);
            world.enemies.remove(&12);
            miner.orders[0].target = 4;
            assert_eq!(refuge(&world, &data, &miner, true), None);
            miner.orders[0].target = 3;
            miner.orders.push(Order::default());
            assert_eq!(refuge(&world, &data, &miner, true), None);
            miner.orders = vec![Order {
                ability: 299,
                target: 1,
                ..Default::default()
            }];
            miner.buffs.push(271);
            assert_eq!(refuge(&world, &data, &miner, true), Some(4));
        }
    }
}
