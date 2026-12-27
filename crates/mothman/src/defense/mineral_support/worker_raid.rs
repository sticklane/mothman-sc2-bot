//! Defend a mineral line against enemy workers. Attack a position so
//! nearby defenders can switch targets when a raider kites.
use super::*;
use crate::perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS, ground_reach, town_hall, worker};

impl MineralSupport {
    pub(super) fn worker_defense(
        &self,
        world: &World,
        data: &UnitData,
        miners: &[&Unit],
        claimed: &mut BTreeSet<u64>,
        hazards: &[Hazard],
        pressure: &Pressure,
    ) -> Vec<Proposal> {
        let mut out = Vec::new();
        let mut halls: Vec<_> = world
            .allies
            .values()
            .filter(|h| town_hall(h, world) && h.progress >= 1.)
            .collect();
        halls.sort_by_key(|u| u.tag);
        for hall in halls {
            let near = |u: &Unit| distance_sq(xy(hall), xy(u)) <= MINERAL_RADIUS.powi(2);
            let contacts: Vec<_> = world
                .enemies
                .values()
                .filter(|u| near(u) && ground_reach(world, data, u).is_some())
                .collect();
            // A melee escort does not make a worker pull harmless. Join
            // the defenders before they are surrounded at the line.
            if contacts.is_empty()
                || contacts
                    .iter()
                    .any(|u| u.cloak == 1 || overlapping(u, hazards))
            {
                continue;
            }
            let workers = contacts.iter().filter(|u| worker(u)).count();
            let escorted = workers < contacts.len();
            if escorted
                && (workers < 2
                    || contacts
                        .iter()
                        .any(|e| !worker(e) && !mobile_melee(e, &data.units[&e.kind]))
                    || !world.allies.values().any(|u| {
                        near(u)
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !u.lifted()
                            && !world.dead_units.contains(&u.tag)
                            && data
                                .units
                                .get(&u.kind)
                                .is_some_and(|kind| mobile_melee(u, kind))
                    }))
            {
                continue;
            }
            let foe = contacts
                .iter()
                .min_by(|a, b| by_distance(xy(hall), a, b))
                .unwrap();
            // A lone scout should not interrupt mining. Respond to damage only
            // where that worker can reach the victim in this observation.
            if contacts.len() == 1
                && !miners.iter().any(|w| {
                    near(w)
                        && pressure.affects(&[w.tag])
                        && in_reach(foe, &data.units[&foe.kind], w)
                })
            {
                continue;
            }
            let mut local: Vec<_> = miners
                .iter()
                .copied()
                .filter(|w| {
                    distance_sq(xy(hall), xy(w)) <= LOCAL_WORKER_RADIUS.powi(2)
                        && !claimed.contains(&w.tag)
                        && !self.assignments.contains_key(&w.tag)
                        && !self.escaping.contains_key(&w.tag)
                        && !overlapping(w, hazards)
                        && !w.lifted()
                })
                .collect();
            // Count existing attacks before recruiting more miners. Idle workers
            // return through the normal mining allocator once the point clears.
            let fighting = local
                .iter()
                .filter(|w| {
                    w.orders
                        .first()
                        .is_some_and(|o| matches!(o.ability, ATTACK | 3674))
                })
                .count();
            // A worker dropping off minerals can defend with the others.
            // Leave queued jobs, builders and gas deliveries alone.
            local.retain(|w| {
                w.orders.is_empty()
                    || harvesting(world, w).is_some()
                    || (w.orders.len() == 1 && crate::perception::returning_minerals(w))
            });
            local.sort_by(|a, b| by_distance(xy(foe), a, b));
            let tags: Vec<_> = local
                .into_iter()
                .take((2 * contacts.len()).saturating_sub(fighting))
                .map(|w| w.tag)
                .collect();
            if !tags.is_empty() {
                claimed.extend(&tags);
                out.push(Proposal {
                    tags,
                    order: Order {
                        ability: ATTACK,
                        target: 0,
                        point: Some((foe.x, foe.y)),
                    },
                    intent: Intent::Routine,
                });
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(world: &mut World, offset: u64) {
        let unit = |index, kind, x: f32| Unit {
            tag: offset + index,
            kind,
            x: x + offset as f32,
            progress: 1.,
            health: 40.,
            ..Default::default()
        };
        world.allies.insert(offset + 1, unit(1, 59, 0.));
        world.neutral.insert(
            offset + 2,
            Unit {
                mineral_contents: 900,
                ..unit(2, 341, 6.)
            },
        );
        for i in 10..18 {
            world.allies.insert(
                offset + i,
                Unit {
                    orders: vec![Order {
                        ability: GATHER,
                        target: offset + 2,
                        ..Default::default()
                    }],
                    ..unit(i, 84, 6.)
                },
            );
        }
        for i in 3..5 {
            world.enemies.insert(offset + i, unit(i, 45, 8.));
        }
    }

    fn respond_under_pressure(world: &World, pressure: &Pressure) -> Vec<Proposal> {
        let mut data = UnitData::default();
        for kind in [45, 84, 48] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: 0.2,
                    ..Default::default()
                },
            );
        }
        MineralSupport::line_defense().plan(world, &data, &[], pressure)
    }

    fn respond(world: &World) -> Vec<Proposal> {
        respond_under_pressure(world, &Pressure::default())
    }

    #[test]
    fn lone_worker_requires_observed_damage_in_melee_reach() {
        let mut world = World::default();
        line(&mut world, 0);
        world.enemies.remove(&4);
        world.allies.get_mut(&10).unwrap().x = 7.9;
        let before = world.clone();
        world.tick = 4;
        assert!(respond(&world).is_empty());
        world.allies.get_mut(&11).unwrap().health -= 5.;
        assert!(respond_under_pressure(&world, &Pressure::between(&before, &world)).is_empty());
        world.allies.get_mut(&10).unwrap().health -= 5.;
        let pressure = Pressure::between(&before, &world);
        let proposals = respond_under_pressure(&world, &pressure);
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].tags, [10, 11]);
        assert_eq!(proposals[0].order.ability, ATTACK);
        assert_eq!(proposals[0].order.point, Some((8., 0.)));
    }

    #[test]
    fn local_groups_rearm_after_mining_and_ignore_a_scout() {
        let mut w = World::default();
        line(&mut w, 0);
        line(&mut w, 100);
        let attacks = respond(&w);
        assert_eq!(attacks.len(), 2);
        assert_eq!(attacks[0].intent, Intent::Routine);
        assert_eq!(attacks[0].tags, [10, 11, 12, 13]);
        assert_eq!(attacks[1].tags, [110, 111, 112, 113]);
        assert_eq!(attacks[1].order.point, Some((108., 0.)));
        for tag in &attacks[0].tags {
            w.allies.get_mut(tag).unwrap().orders = vec![attacks[0].order.clone()];
        }
        w.dead_units.push(103);
        assert!(respond(&w).is_empty());
        line(&mut w, 0);
        assert_eq!(respond(&w), attacks[..1]);
        w.enemies.get_mut(&4).unwrap().hallucination = true;
        assert!(respond(&w).is_empty());
    }

    #[test]
    fn active_and_reserved_builders_keep_their_orders() {
        let mut w = World::default();
        line(&mut w, 0);
        w.allies.get_mut(&10).unwrap().orders[0].ability = 882;
        w.allies.get_mut(&11).unwrap().orders.push(Order::default());
        let defense = respond(&w);
        assert_eq!(defense[0].tags, [12, 13, 14, 15]);
        let orders = MineralSupport::available_orders(defense.clone(), |tag| tag == 13);
        assert_eq!(orders[0].tags, [12, 14, 15]);
        assert!(MineralSupport::available_orders(defense, |_| true).is_empty());
    }

    #[test]
    fn a_worker_pull_recruits_nearby_mineral_carriers_and_preserves_other_jobs() {
        let mut world = World::default();
        line(&mut world, 0);
        for tag in 10..13 {
            let w = world.allies.get_mut(&tag).unwrap();
            w.orders[0].ability = 299;
            w.orders[0].target = 1;
            w.buffs = vec![if tag == 11 { 273 } else { 271 }];
        }
        world
            .allies
            .get_mut(&12)
            .unwrap()
            .orders
            .push(Order::default());
        // The nearest eligible mineral carrier can join immediately.
        assert_eq!(respond(&world)[0].tags, [10, 13, 14, 15]);
    }

    #[test]
    fn escorted_pull_recruits_returning_miners_only_alongside_melee_cover() {
        let mut world = World::default();
        line(&mut world, 0);
        let mut data = UnitData::default();
        for kind in [45, 84, 105] {
            data.units.insert(
                kind,
                UnitType {
                    movement_speed: 3.,
                    ground_range: 0.2,
                    ..Default::default()
                },
            );
        }
        let escort = Unit {
            tag: 6,
            kind: 105,
            ..world.enemies[&3].clone()
        };
        world.enemies.insert(6, escort.clone());
        for tag in 10..13 {
            let w = world.allies.get_mut(&tag).unwrap();
            w.orders[0].ability = 299;
            w.orders[0].target = 1;
            w.buffs = vec![if tag == 11 { 273 } else { 271 }];
        }
        world
            .allies
            .get_mut(&12)
            .unwrap()
            .orders
            .push(Order::default());
        let orders = |w: &World, data: &UnitData| {
            let mut claimed = BTreeSet::new();
            let miners: Vec<_> = (10..18).map(|tag| &w.allies[&tag]).collect();
            MineralSupport::line_defense().worker_defense(
                w,
                data,
                &miners,
                &mut claimed,
                &[],
                &Pressure::default(),
            )
        };
        assert!(orders(&world, &data).is_empty());
        world.allies.insert(7, Unit { tag: 7, ..escort });
        let pulled = orders(&world, &data);
        assert_eq!(pulled.len(), 1);
        assert_eq!(pulled[0].tags, [10, 13, 14, 15, 16, 17]);
        world.dead_units.push(7);
        assert!(orders(&world, &data).is_empty());
        world.dead_units.clear();
        data.units.get_mut(&105).unwrap().ground_range = 5.;
        assert!(orders(&world, &data).is_empty());
    }

    #[test]
    fn one_mixed_attack_does_not_suppress_a_separate_worker_raid() {
        let mut w = World::default();
        line(&mut w, 0);
        line(&mut w, 100);
        let escort = Unit {
            kind: 48,
            tag: 5,
            ..w.enemies[&3].clone()
        };
        w.enemies.insert(5, escort);
        let plans = respond(&w);
        assert_eq!(plans.len(), 1);
        assert_eq!(plans[0].tags, [110, 111, 112, 113]);
    }
}
