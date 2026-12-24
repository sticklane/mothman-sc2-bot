//! Give a mineral raid its own responders before selecting an army objective.
use super::*;
use mothman::{engagement::estimate, perception::worker};

// Workers on gas, reserved for construction or already queued are not
// available to the mineral defense. Returning miners will soon unload.
fn available_worker(world: &World, u: &Unit) -> bool {
    if !worker(u) || u.progress < 1. || u.lifted() || world.dead_units.contains(&u.tag) {
        return false;
    }
    let [order] = u.orders.as_slice() else {
        return false;
    };
    match order.ability {
        1 | 295 | 298 | 1183 | 3666 => world
            .neutral
            .get(&order.target)
            .is_some_and(|p| p.mineral_contents > 0),
        296 | 299 | 1184 | 3667 => u.buffs.iter().any(|b| matches!(b, 271 | 272)),
        ATTACK | 3674 => world.enemies.contains_key(&order.target),
        _ => false,
    }
}

fn holds(ours: &[&Unit], raid: &[&Unit], data: &UnitData) -> bool {
    estimate(ours, raid, data).is_some_and(|e| e.allied_endurance >= e.enemy_endurance)
}

impl Operations {
    pub(super) fn cover_raids(
        &self,
        world: &World,
        data: &UnitData,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut covered = BTreeSet::new();
        if visible.is_empty() {
            return covered;
        }
        let mut bases: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.flying
                    && !world.dead_units.contains(&u.tag)
            })
            .collect();
        bases.sort_by_key(|u| u.tag);
        for base in bases {
            let center = xy(base);
            let local = |u: &Unit| distance(center, xy(u)) <= HOME_RADIUS;
            let mut raid: Vec<_> = visible
                .iter()
                .copied()
                .filter(|u| {
                    !covered.contains(&u.tag)
                        && local(u)
                        && data
                            .units
                            .get(&u.kind)
                            .is_some_and(|k| !k.structure && k.ground_range > 0.)
                })
                .collect();
            if raid.is_empty()
                || raid.iter().any(|e| {
                    e.flying || worker(e) || data.units[&e.kind].ground_range > MELEE_RANGE
                })
            {
                continue;
            }
            raid.sort_by_key(|u| u.tag);
            let mut defenders: Vec<_> = world
                .allies
                .values()
                .filter(|u| local(u) && available_worker(world, u))
                .collect();
            defenders.sort_by_key(|u| u.tag);
            let point = xy(raid[0]);
            // A departing force can still be inside the base. Recall only
            // enough of its own march to meet a group attacking the miners.
            // A scout alone cannot turn the wave around.
            if raid.len() > 1
                && raid.iter().any(|e| {
                    defenders
                        .iter()
                        .any(|w| distance(xy(w), xy(e)) <= ASSEMBLY_RADIUS)
                })
            {
                let mut leaving = Vec::new();
                let mut here = Vec::new();
                for &unit in force
                    .iter()
                    .filter(|u| local(u) && !u.lifted() && data.units[&u.kind].ground_range > 0.)
                {
                    if self.outbound.contains_key(&unit.tag)
                        && self.retreat.owns_route(unit)
                        && !in_local_combat(unit, data, visible)
                    {
                        leaving.push(unit);
                    } else if unit.orders.is_empty()
                        || in_local_combat(unit, data, &raid)
                        || self.retreat.owns_route(unit)
                            && unit.orders[0]
                                .point
                                .is_some_and(|p| distance(p, center) <= HOME_RADIUS)
                    {
                        here.push(unit);
                    }
                }
                leaving.sort_by(|a, b| {
                    distance(xy(a), point)
                        .total_cmp(&distance(xy(b), point))
                        .then(a.tag.cmp(&b.tag))
                });
                let mut send = vec![];
                for unit in leaving {
                    if holds(&here, &raid, data) {
                        break;
                    }
                    send.push(unit.tag);
                    here.push(unit);
                }
                if !send.is_empty() {
                    force.retain(|u| !send.contains(&u.tag));
                    attack_route(external, point, send);
                    covered.extend(raid.iter().map(|e| e.tag));
                    continue;
                }
            }
            if !force
                .iter()
                .any(|u| distance(center, xy(u)) > 2. * HOME_RADIUS)
            {
                continue;
            }
            let mut assigned = Vec::new();
            let mut spare = Vec::new();
            for &u in force
                .iter()
                .filter(|u| !u.lifted() && data.units[&u.kind].ground_range > 0.)
            {
                if local(u)
                    || (self.retreat.owns_route(u)
                        && u.orders[0]
                            .point
                            .is_some_and(|p| distance(p, center) <= HOME_RADIUS))
                {
                    assigned.push(u);
                } else if ready_for_route(u, point) && !in_local_combat(u, data, visible) {
                    spare.push(u);
                }
            }
            // A point attack can pull outnumbered melee guards out of the
            // mineral line. Let the raiders close within one game second
            // of a worker before sending that group out to meet them.
            let here: Vec<_> = assigned.iter().copied().filter(|u| local(u)).collect();
            let wait = !defenders.is_empty()
                && !holds(&here, &raid, data)
                && !raid.iter().any(|u| {
                    defenders
                        .iter()
                        .any(|w| distance(xy(u), xy(w)) <= data.units[&u.kind].movement_speed)
                });
            defenders.extend(here);
            if !holds(&defenders, &raid, data) {
                // Workers may be gone by the time distant relief arrives.
                // Count responders already en route before sending more.
                spare.sort_by(|a, b| {
                    distance(xy(a), point)
                        .total_cmp(&distance(xy(b), point))
                        .then_with(|| a.tag.cmp(&b.tag))
                });
                for u in spare {
                    if holds(&assigned, &raid, data) {
                        break;
                    }
                    assigned.push(u);
                }
                if !holds(&assigned, &raid, data) {
                    continue;
                }
            }
            let tags: Vec<_> = assigned
                .iter()
                .filter(|u| !(wait && local(u) && data.units[&u.kind].ground_range <= MELEE_RANGE))
                .filter(|u| ready_for_route(u, point) && !in_local_combat(u, data, visible))
                .map(|u| u.tag)
                .collect();
            force.retain(|u| !assigned.iter().any(|a| a.tag == u.tag));
            attack_route(external, point, tags);
            covered.extend(raid.iter().map(|e| e.tag));
        }
        covered
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType, Weapon};

    fn unit(tag: u64, x: f32) -> Unit {
        Unit {
            tag,
            kind: 105,
            x,
            y: 10.,
            health: 35.,
            progress: 1.,
            ..Default::default()
        }
    }

    fn fixture() -> (World, UnitData) {
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                kind: 86,
                ..unit(1, 10.)
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.,
                weapons: vec![Weapon {
                    target_type: 1,
                    range: 0.1,
                    damage: 5.,
                    speed: 1.,
                    attacks: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        (world, data)
    }

    #[test]
    fn recall_only_own_unqueued_departures_at_each_attacked_line() {
        let (mut world, data) = fixture();
        let mut ops = Operations::default();
        let mut army = Vec::new();
        let mut enemies = Vec::new();
        for (tag, x) in [(10, 10.), (20, 90.)] {
            if tag == 20 {
                world.allies.insert(
                    tag,
                    Unit {
                        kind: 86,
                        ..unit(tag, x)
                    },
                );
            }
            world.allies.insert(
                tag + 1,
                Unit {
                    kind: 104,
                    orders: vec![Order {
                        ability: ATTACK,
                        target: tag + 2,
                        ..Default::default()
                    }],
                    ..unit(tag + 1, x)
                },
            );
            for n in 2..4 {
                let foe = unit(tag + n, x + 2.);
                world.enemies.insert(foe.tag, foe.clone());
                enemies.push(foe);
            }
            for n in 4..8 {
                let mut u = unit(tag + n, x - ((n - 3) as f32));
                u.orders = vec![
                    Order {
                        ability: ATTACK,
                        point: Some((180., 10.)),
                        ..Default::default()
                    };
                    if n == 4 { 2 } else { 1 }
                ];
                ops.outbound.insert(u.tag, (180., 10.));
                ops.retreat.record(u.tag, true);
                army.push(u);
            }
        }
        let mut force = army.iter().collect();
        let mut orders = vec![];
        let covered = ops.cover_raids(
            &world,
            &data,
            &enemies.iter().collect::<Vec<_>>(),
            &mut force,
            &mut orders,
        );
        assert_eq!(covered, BTreeSet::from([12, 13, 22, 23]));
        assert_eq!(orders.len(), 2);
        assert_eq!(orders[0].tags, [15, 16]);
        assert_eq!(orders[1].tags, [25, 26]);
        assert_eq!(
            force.iter().map(|u| u.tag).collect::<Vec<_>>(),
            [14, 17, 24, 27]
        );
    }

    #[test]
    fn outnumbered_melee_waits_until_raiders_are_close_to_miners() {
        let (mut world, mut data) = fixture();
        data.units.insert(104, data.units[&105].clone());
        world.neutral.insert(
            7,
            Unit {
                mineral_contents: 1100,
                kind: 341,
                ..unit(7, 4.)
            },
        );
        world.allies.insert(
            8,
            Unit {
                kind: 104,
                orders: vec![Order {
                    ability: 3666,
                    target: 7,
                    ..Default::default()
                }],
                ..unit(8, 4.)
            },
        );
        let guard = unit(9, 7.);
        let far = unit(10, 55.);
        for (x, n) in [(18., 0), (6., 1)] {
            let enemies = [unit(2, x), unit(3, x + 1.5)];
            let mut force = vec![&guard, &far];
            let mut orders = vec![];
            let covered = Operations::default().cover_raids(
                &world,
                &data,
                &[&enemies[0], &enemies[1]],
                &mut force,
                &mut orders,
            );
            assert_eq!(covered.len(), 2);
            assert_eq!(orders.len(), n);
            assert_eq!(force.len(), 1);
            assert_eq!(force[0].tag, far.tag);
        }
    }

    #[test]
    fn split_response_uses_nearest_idle_reinforcement_once() {
        let (world, data) = fixture();
        let mut ops = Operations::default();
        let enemy = unit(2, 12.);
        let mut near = unit(3, 48.);
        let far = unit(4, 90.);
        let mut busy = unit(5, 42.);
        busy.orders.push(Order {
            ability: ATTACK,
            target: 27,
            ..Default::default()
        });
        let mut force = vec![&far, &busy, &near];
        let mut orders = vec![];
        let covered = ops.cover_raids(&world, &data, &[&enemy], &mut force, &mut orders);
        assert_eq!(covered, BTreeSet::from([2]));
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [3]);
        assert_eq!(force.iter().map(|u| u.tag).collect::<Vec<_>>(), [4, 5]);
        ops.retreat.record(3, true);
        near.orders.push(Order {
            ability: ATTACK,
            point: Some(xy(&enemy)),
            ..Default::default()
        });
        let mut force = vec![&near, &far];
        orders.clear();
        let covered = ops.cover_raids(&world, &data, &[&enemy], &mut force, &mut orders);
        assert!(covered.contains(&2));
        assert!(orders.is_empty());
        assert_eq!(force.len(), 1);
        assert_eq!(force[0].tag, 4);
    }

    #[test]
    fn simultaneous_bases_share_neither_responders_nor_orders() {
        let (mut world, data) = fixture();
        world.allies.insert(
            6,
            Unit {
                kind: 86,
                ..unit(6, 90.)
            },
        );
        let left = unit(2, 12.);
        let right = unit(7, 92.);
        let local = unit(3, 7.);
        let reserve = unit(4, 89.);
        let distant = unit(5, 50.);
        let mut force = vec![&distant, &local, &reserve];
        let mut orders = vec![];
        let covered = Operations::default().cover_raids(
            &world,
            &data,
            &[&left, &right],
            &mut force,
            &mut orders,
        );
        assert_eq!(covered, BTreeSet::from([2, 7]));
        assert_eq!(orders.len(), 2);
        assert_eq!(orders[0].tags, [3]);
        assert_eq!(orders[1].tags, [4]);
        assert_eq!(force.len(), 1);
        assert_eq!(force[0].tag, 5);
    }

    #[test]
    fn unpriced_or_flying_raids_leave_the_existing_objective_policy_in_control() {
        let (world, mut data) = fixture();
        let mut enemy = unit(2, 12.);
        let far = unit(3, 63.);
        for flying in [true, false] {
            enemy.flying = flying;
            if !flying {
                data.units.get_mut(&105).unwrap().weapons.clear();
            }
            let mut force = vec![&far];
            let mut orders = vec![];
            assert!(
                Operations::default()
                    .cover_raids(&world, &data, &[&enemy], &mut force, &mut orders)
                    .is_empty()
            );
            assert_eq!(force.len(), 1);
            assert!(orders.is_empty());
        }
    }
}
