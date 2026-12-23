//! Find a local mineral-walk endpoint without claiming or changing the order.

use super::{distance_sq, xy};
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
    let minerals = |patch: &Unit| {
        patch.tag != 0
            && patch.mineral_contents > 0
            && positioned(patch)
            && !world.dead_units.contains(&patch.tag)
            && world
                .visibility(patch.x, patch.y)
                .is_none_or(|state| state == 2)
    };
    let gathering = matches!(order.ability, 1 | 295 | 298 | 1183 | 3666)
        && world.neutral.get(&order.target).is_some_and(minerals);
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
    let hall = world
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
                        .filter(|p| minerals(p))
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
        })?;

    let reach = |attacker: &Unit| {
        if !alive(attacker)
            || attacker.hallucination
            || !enemy_visible(world, attacker)
            || world.dead_units.contains(&attacker.tag)
        {
            return None;
        }
        let range = data.units.get(&attacker.kind)?.ground_range;
        (range.is_finite() && range > 0.0).then(|| {
            f64::from(range)
                + f64::from(attacker.radius.max(0.0))
                + f64::from(worker.radius.max(0.0))
        })
    };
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
        minerals(patch)
            && distance_sq(xy(hall), xy(patch)) <= MINERAL_RADIUS.powi(2)
            && distance_sq(start, xy(patch)) <= LOCAL_WORKER_RADIUS.powi(2)
            && clears(start, xy(patch), xy(threat), primary)
            && others
                .iter()
                .all(|&(point, range)| clears(start, xy(patch), point, range))
    };
    if gathering && world.neutral.get(&order.target).is_some_and(safe) {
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

fn clears(start: (f64, f64), end: (f64, f64), enemy: (f64, f64), reach: f64) -> bool {
    let range_squared = reach * reach;
    if distance_sq(end, enemy) <= range_squared {
        return false;
    }
    let dx = end.0 - start.0;
    let dy = end.1 - start.1;
    let toward_enemy = (enemy.0 - start.0) * dx + (enemy.1 - start.1) * dy;
    if distance_sq(start, enemy) <= range_squared {
        return toward_enemy <= 0.0;
    }
    let length_squared = dx * dx + dy * dy;
    if length_squared == 0.0 {
        return true;
    }
    let t = (toward_enemy / length_squared).clamp(0.0, 1.0);
    distance_sq((start.0 + t * dx, start.1 + t * dy), enemy) > range_squared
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
}
