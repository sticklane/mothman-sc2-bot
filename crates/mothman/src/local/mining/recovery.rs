//! Resume paid construction and send an SCV to a burning Terran structure.
use super::{Candidate, Intent, Mining, NonZeroU32, ProductionSlot, Target, World, expansion};
use crate::world::{Unit, UnitData};

const RECOVERY: u32 = u32::MAX - 2;
const SMART: u32 = 1;
const REPAIR: u32 = 316;

fn job(world: &World, before: &World, data: &UnitData, site: &Unit) -> Option<u32> {
    let kind = data.units.get(&site.kind)?;
    if !kind.structure
        || site.tag == 0
        || site.flying
        || site.hallucination
        || !site.health.is_finite()
        || site.health <= 0.
        || world.dead_units.contains(&site.tag)
    {
        return None;
    }
    if site.progress >= 1. {
        return (site.health * 3. < site.health_max
            && world.minerals > 0
            && (kind.vespene_cost == 0 || world.vespene > 0))
            .then_some(REPAIR);
    }
    // Only foundations placed by an SCV. Add-ons and orbital morphs
    // progress on their own and cannot take a replacement builder.
    let prior = before.allies.get(&site.tag)?;
    (matches!(kind.ability, 318..=333)
        && before.tick < world.tick
        && prior.kind == site.kind
        && site.progress > 0.
        && site.progress == prior.progress)
        .then_some(SMART)
}

fn free(world: &World, worker: &Unit) -> bool {
    if worker.kind != 45
        || !expansion::ready(worker, worker.tag)
        || expansion::carrying(worker)
        || world.dead_units.contains(&worker.tag)
    {
        return false;
    }
    match worker.orders.as_slice() {
        [] => true,
        [order] => {
            expansion::is_gather(order.ability)
                && world
                    .neutral
                    .get(&order.target)
                    .is_some_and(|m| m.mineral_contents > 0)
        }
        _ => false,
    }
}

impl Mining {
    pub fn recover(
        &self,
        world: &World,
        before: &World,
        data: &UnitData,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
    ) {
        let mut sites: Vec<_> = world
            .allies
            .values()
            .filter_map(|u| job(world, before, data, u).map(|ability| (u, ability)))
            .collect();
        if sites.is_empty() {
            return;
        }
        sites.sort_by_key(|(site, ability)| (*ability != REPAIR, site.tag));
        let mut excluded = self.transfer_exclusions(world, reserved, orders);
        for (site, ability) in sites {
            // Repair draws from the bank over time. Observe the post-purchase
            // balance before starting it. Resuming a paid foundation is free.
            if ability == REPAIR && orders.iter().any(|o| o.intent == Intent::Production) {
                continue;
            }
            if world.allies.values().any(|u| {
                u.kind == 45
                    && u.health > 0.
                    && !world.dead_units.contains(&u.tag)
                    && u.orders
                        .iter()
                        .any(|o| o.target == site.tag && !matches!(o.ability, 296 | 3667))
            }) {
                continue;
            }
            let distance = |u: &Unit| (u.x - site.x).hypot(u.y - site.y);
            let Some(scv) = world
                .allies
                .values()
                .filter(|u| {
                    !excluded.contains(&u.tag)
                        && free(world, u)
                        && expansion::safe_route(world, u, site)
                })
                .min_by(|a, b| distance(a).total_cmp(&distance(b)).then(a.tag.cmp(&b.tag)))
            else {
                continue;
            };
            orders.push(Candidate {
                source: RECOVERY,
                intent: Intent::Routine,
                ability,
                tags: vec![scv.tag],
                target: Target::Unit(site.tag),
                value: 1,
                events: NonZeroU32::MIN,
            });
            excluded.insert(scv.tag);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        economy::ProducerTag,
        world::{Order, UnitType},
    };

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y: 2.,
            health: 100.,
            health_max: 100.,
            progress: 1.,
            ..Unit::default()
        }
    }
    fn fixture() -> (World, World, UnitData) {
        let mut w = World {
            tick: 40,
            ..World::default()
        };
        w.allies.insert(
            1,
            Unit {
                progress: 0.6,
                ..unit(1, 18, 20.)
            },
        );
        w.allies.insert(2, unit(2, 45, 2.));
        let mut data = UnitData::default();
        data.units.insert(
            18,
            UnitType {
                structure: true,
                ability: 318,
                ..UnitType::default()
            },
        );
        let mut prior = w.clone();
        prior.tick = 36;
        (w, prior, data)
    }

    #[test]
    fn only_a_stalled_worker_built_foundation_can_be_resumed() {
        let (w, mut prior, mut data) = fixture();
        let site = &w.allies[&1];
        assert_eq!(job(&w, &prior, &data, site), Some(SMART));
        assert_eq!(job(&w, &w, &data, site), None);
        prior.allies.get_mut(&1).unwrap().progress = 0.5;
        assert_eq!(job(&w, &prior, &data, site), None);
        prior.allies.get_mut(&1).unwrap().progress = 0.6;
        data.units.get_mut(&18).unwrap().ability = 1516;
        assert_eq!(job(&w, &prior, &data, site), None);
        prior.allies.clear();
        assert_eq!(job(&w, &prior, &data, site), None);
    }

    #[test]
    fn repair_precedes_replacement_but_leaves_paid_and_busy_workers_alone() {
        let (mut world, prior, data) = fixture();
        world.minerals = 5;
        world.allies.insert(
            3,
            Unit {
                health: 20.,
                ..unit(3, 18, 4.)
            },
        );
        for tag in 4..=8 {
            world.allies.insert(tag, unit(tag, 45, 3.));
        }
        let order = Order {
            ability: 295,
            target: 9,
            ..Default::default()
        };
        world.neutral.insert(
            9,
            Unit {
                mineral_contents: 50,
                ..unit(9, 341, 2.)
            },
        );
        world.allies.get_mut(&4).unwrap().orders = vec![order.clone(), order.clone()];
        world.allies.get_mut(&5).unwrap().buffs.push(271);
        world.allies.get_mut(&6).unwrap().orders.push(order);
        let slots = [ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        }];
        let mut mining = Mining::default();
        mining.accepted.push((36, 8, 9));
        let mut orders = vec![];
        mining.recover(&world, &prior, &data, &slots, &mut orders);
        assert_eq!(orders.len(), 2);
        assert_eq!(orders[0].ability, REPAIR);
        assert_eq!(orders[0].tags, [6]);
        assert_eq!(orders[0].target, Target::Unit(3));
        assert_eq!(orders[1].ability, SMART);
        assert_eq!(orders[1].tags, [2]);
        assert_eq!(orders[1].target, Target::Unit(1));
        let mut spending = vec![Candidate {
            source: 1,
            intent: Intent::Production,
            ability: 524,
            tags: vec![3],
            target: Target::None,
            value: 1,
            events: NonZeroU32::MIN,
        }];
        mining.recover(&world, &prior, &data, &slots, &mut spending);
        assert_eq!(spending.len(), 2);
        assert_eq!(spending[1].ability, SMART);
        world.minerals = 0;
        orders.clear();
        mining.recover(&world, &prior, &data, &slots, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SMART);
    }

    #[test]
    fn contact_on_the_route_and_an_inbound_builder_each_prevent_dispatch() {
        let (mut w, prior, data) = fixture();
        let mut orders = vec![];
        w.enemies.insert(10, unit(10, 105, 12.));
        let mining = Mining::default();
        mining.recover(&w, &prior, &data, &[], &mut orders);
        assert!(orders.is_empty());
        w.dead_units.push(10);
        w.allies.insert(
            3,
            Unit {
                orders: vec![Order {
                    ability: SMART,
                    target: 1,
                    point: None,
                }],
                ..unit(3, 45, 5.)
            },
        );
        mining.recover(&w, &prior, &data, &[], &mut orders);
        assert!(orders.is_empty());
        w.dead_units.push(3);
        mining.recover(&w, &prior, &data, &[], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2]);
    }
}
