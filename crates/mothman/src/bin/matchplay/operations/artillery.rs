//! Split a column only when terrain funnels it into a deployed Tank.
use super::super::siege_mode::SIEGED_TANK;
use super::*;
use mothman::{defense::ESCAPE_STRIDE, engagement::exposed_approach};

/// A side route should not lead back through the same obstruction.
fn detour(map: &MapInfo, from: Point, gun: Point, width: f32) -> Option<(Point, Point)> {
    let clear = |p: Point| map.walkable((from.0.into(), from.1.into()), (p.0.into(), p.1.into()));
    if clear(gun) {
        return None;
    }
    let length = distance(from, gun);
    let axis = ((gun.1 - from.1) / length, (from.0 - gun.0) / length);
    [-1., 1.].into_iter().find_map(|sign| {
        let side = (sign * axis.0, sign * axis.1);
        let dest = (gun.0 + side.0 * width, gun.1 + side.1 * width);
        clear(dest).then_some((side, dest))
    })
}

impl Operations {
    pub(super) fn spread_approach(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let Some(gun_kind) = data.units.get(&SIEGED_TANK) else {
            return;
        };
        let range = gun_kind.ground_range;
        // SC2 can report fire through fog. Use only the current observation
        // for routing. Never acquire the reported unit as an attack target.
        let mut guns: Vec<_> = world
            .enemies
            .values()
            .filter(|e| {
                e.kind == SIEGED_TANK
                    && !e.hallucination
                    && e.health > 0.
                    && e.progress >= 1.
                    && !world.dead_units.contains(&e.tag)
            })
            .collect();
        guns.sort_unstable_by_key(|gun| gun.tag);
        for &gun in &guns {
            // Don't redirect into overlapping fields of fire.
            if guns
                .iter()
                .any(|other| other.tag != gun.tag && distance(xy(gun), xy(other)) <= 2. * range)
            {
                continue;
            }
            let gap = |u: &Unit| distance(xy(u), xy(gun)) - gun.radius - u.radius - range;
            let incoming = |u: &Unit| {
                let kind = &data.units[&u.kind];
                !u.flying
                    && !u.lifted()
                    && kind.movement_speed > 0.
                    && kind.ground_range > MELEE_RANGE
                    && kind.ground_range < range
                    && self.retreat.owns_route(u)
                    && gap(u) > 0.
                    && u.orders[0]
                        .point_xy()
                        .is_some_and(|end| flank::clearance(xy(u), end, xy(gun)) < range)
                    && !in_local_combat(u, data, visible)
            };
            let Some(front) = force
                .iter()
                .copied()
                .find(|u| incoming(u) && gap(u) <= ESCAPE_STRIDE)
            else {
                continue;
            };
            let width = range - data.units[&front.kind].ground_range;
            let Some((axis, dest)) = detour(map, xy(front), xy(gun), width) else {
                continue;
            };
            let mut pack: Vec<_> = force
                .iter()
                .copied()
                .filter(|u| distance(xy(front), xy(u)) <= ASSEMBLY_RADIUS && incoming(u))
                .collect();
            // Only split units following the same march. If one wing
            // already took the detour, let both routes finish.
            let Some(goal) = front.orders.first().and_then(|o| o.point_xy()) else {
                continue;
            };
            // Keep passing traffic on its own route. The original attack
            // must already bring the lead unit within firing range.
            if flank::clearance(xy(front), goal, xy(gun))
                > data.units[&front.kind].ground_range + front.radius + gun.radius
                || pack.len() < 2
                || distance(dest, goal) <= ARRIVAL_RADIUS
                || pack.iter().any(|u| {
                    u.orders
                        .first()
                        .and_then(|o| o.point_xy())
                        .is_none_or(|pt| distance(pt, goal) > ARRIVAL_RADIUS)
                })
                || exposed_approach(&pack, gun, data) != Some(true)
            {
                continue;
            }
            let side = |u: &Unit| (u.x - front.x) * axis.0 + (u.y - front.y) * axis.1;
            pack.sort_by(|a, b| side(b).total_cmp(&side(a)));
            // A path from the leading unit can still force the rest of
            // the wing through the original bottleneck.
            let wing = &pack[..pack.len() / 2];
            if !wing
                .iter()
                .all(|u| map.walkable((u.x.into(), u.y.into()), (dest.0.into(), dest.1.into())))
            {
                continue;
            }
            let tags: Vec<_> = wing.iter().map(|u| u.tag).collect();
            force.retain(|u| !tags.contains(&u.tag));
            attack_route(external, dest, tags);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType, Weapon};

    fn terrain(blocked: bool) -> MapInfo {
        // Packed 32 by 16 pathing grid. Obstacles at (12,8) and (8,10).
        let mut raw = vec![
            0x4a, 78, 0x22, 76, 0x12, 74, 8, 1, 0x12, 4, 8, 32, 0x10, 16, 0x1a, 64,
        ];
        let mut cells = [0xff; 64];
        if blocked {
            cells[8 * 4 + 1] &= !8;
            cells[10 * 4 + 1] &= !128;
        }
        raw.extend(cells);
        MapInfo::decode(&raw).unwrap()
    }

    fn weapon(range: f32, damage: f32) -> UnitType {
        UnitType {
            ground_range: range,
            movement_speed: 3.,
            weapons: vec![Weapon {
                target_type: 1,
                damage,
                speed: 1.,
                attacks: 1,
                range,
                ..Weapon::default()
            }],
            ..UnitType::default()
        }
    }

    #[test]
    fn flank_only_the_owned_column_once_and_keep_other_orders() {
        let mut ops = Operations::default();
        let data = UnitData {
            units: [(48, weapon(4., 10.)), (SIEGED_TANK, weapon(10., 30.))].into(),
            ..UnitData::default()
        };
        let mut world = World::default();
        let gun = Unit {
            kind: SIEGED_TANK,
            tag: 20,
            x: 18.,
            y: 8.,
            radius: 0.5,
            health: 175.,
            progress: 1.,
            ..Unit::default()
        };
        world.enemies.insert(gun.tag, gun.clone());
        let mut squad: Vec<_> = (1..=6)
            .map(|tag| {
                ops.retreat.record(tag, tag != 6);
                Unit {
                    tag,
                    kind: 48,
                    x: 6.,
                    y: 8.,
                    radius: 0.5,
                    health: 50.,
                    progress: 1.,
                    orders: vec![Order::point(ATTACK, 27., 8.)],
                    ..Unit::default()
                }
            })
            .collect();
        squad[4].orders.push(Order::default());
        let plan = |squad: &[Unit], world: &World, blocked| {
            let mut force = squad.iter().collect();
            let mut candidates = Vec::new();
            ops.spread_approach(
                world,
                &data,
                &terrain(blocked),
                &[],
                &mut force,
                &mut candidates,
            );
            candidates
        };
        assert!(plan(&squad, &world, false).is_empty());
        assert!(plan(&squad[..2], &world, true).is_empty());
        // When everyone survives the approach, concentrate the return fire.
        let mut durable = squad.clone();
        for unit in &mut durable {
            unit.shield = 50.;
        }
        assert!(plan(&durable, &world, true).is_empty());
        world.enemies.insert(
            21,
            Unit {
                tag: 21,
                x: 19.,
                ..gun
            },
        );
        assert!(plan(&squad, &world, true).is_empty());
        world.enemies.remove(&21);
        // Only the second member would hit the obstacle at (8,10).
        squad[1].y = 9.5;
        assert!(plan(&squad, &world, true).is_empty());
        squad[1].y = 8.;
        let orders = plan(&squad, &world, true);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [1, 2]);
        assert_eq!(orders[0].ability, ATTACK);
        let Target::Point { x, y } = orders[0].target else {
            panic!("expected waypoint")
        };
        for tag in &orders[0].tags {
            squad[*tag as usize - 1].orders[0].target =
                mothman::world::OrderTarget::from_point_raw(x, y);
        }
        assert!(plan(&squad, &world, true).is_empty());
    }
}
