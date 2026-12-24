//! Defend a mineral line against a group of enemy workers. Attack a
//! position so the group can hit a different raider when the first kites.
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
            // Leave mixed forces to the normal combat and escape estimates.
            if contacts.len() < 2
                || contacts
                    .iter()
                    .any(|u| !worker(u) || u.cloak == 1 || overlapping(u, hazards))
            {
                continue;
            }
            let foe = contacts
                .iter()
                .min_by(|a, b| by_distance(xy(hall), a, b))
                .unwrap();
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
            local.retain(|w| w.orders.is_empty() || harvesting(world, w).is_some());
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

    fn respond(world: &World) -> Vec<Proposal> {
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
        MineralSupport::line_defense().plan(world, &data, &[], &Pressure::default())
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
