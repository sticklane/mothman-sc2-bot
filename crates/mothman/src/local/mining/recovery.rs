//! Resume paid construction and repair damaged walls or burning structures.
use super::{Candidate, Intent, Mining, NonZeroU32, ProductionSlot, Target, World, expansion};
use crate::world::{Unit, UnitData};

const RECOVERY: u32 = u32::MAX - 2;
const SMART: u32 = 1;
const REPAIR: u32 = 316;

fn wall_hit(world: &World, before: &World, site: &Unit) -> bool {
    before.tick < world.tick
        && before
            .allies
            .get(&site.tag)
            .is_some_and(|u| u.health > site.health)
        && world.wall.as_ref().is_some_and(|wall| {
            wall.supply.contains(&(site.x, site.y)) || wall.production.contains(&(site.x, site.y))
        })
}

// Repair from the home side. A melee attacker on the far face of a
// building can damage it without reaching the SCV on the near face.
fn sheltered(world: &World, data: &UnitData, worker: &Unit, site: &Unit) -> bool {
    use crate::perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS, clears, ground_range};
    let Some(&(x, y)) = world.wall.as_ref().and_then(|wall| wall.passage.last()) else {
        return false;
    };
    let (dx, dy) = (worker.x - site.x, worker.y - site.y);
    if (x - site.x) * dx + (y - site.y) * dy <= 0.
        || f64::from((x - worker.x).hypot(y - worker.y)) > LOCAL_WORKER_RADIUS
    {
        return false;
    }
    let scale = ((site.radius + worker.radius) / dx.hypot(dy)).min(1.);
    let start = (f64::from(worker.x), f64::from(worker.y));
    let end = (
        f64::from(site.x + dx * scale),
        f64::from(site.y + dy * scale),
    );
    world.enemies.values().all(|enemy| {
        if enemy.health <= 0. || enemy.hallucination || world.dead_units.contains(&enemy.tag) {
            return true;
        }
        let reach = data
            .units
            .get(&enemy.kind)
            .map_or(LOCAL_WORKER_RADIUS, |kind| {
                let range = ground_range(enemy, kind);
                let reach = f64::from(range + enemy.radius + worker.radius);
                // An attacker can advance while the SCV walks. Keep the
                // ordinary transfer clearance if it can fire across the site.
                if range >= 2. * site.radius {
                    reach.max(MINERAL_RADIUS)
                } else {
                    reach
                }
            });
        clears(start, end, (f64::from(enemy.x), f64::from(enemy.y)), reach)
    })
}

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
        return ((site.health * 3. < site.health_max || wall_hit(world, before, site))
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
                        && (expansion::safe_route(world, u, site)
                            || (ability == REPAIR
                                && wall_hit(world, before, site)
                                && sheltered(world, data, u, site)))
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
    fn repair_an_attacked_wall_from_inside_before_it_burns() {
        let (mut w, mut before, mut data) = fixture();
        let site = Unit {
            health: 96.,
            radius: 1.,
            ..unit(1, 19, 10.)
        };
        w.minerals = 100;
        w.allies.insert(1, site.clone());
        before.allies.insert(1, unit(1, 19, 10.));
        w.wall = Some(crate::world::Wall {
            supply: vec![(10., 2.)],
            production: vec![],
            passage: vec![(14., 2.), (6., 2.)],
            gap: None,
        });
        data.units.insert(
            19,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                ..Default::default()
            },
        );
        w.enemies.insert(
            3,
            Unit {
                radius: 0.375,
                ..unit(3, 105, 11.4)
            },
        );
        w.allies.insert(4, unit(4, 45, 13.));
        w.allies.insert(5, unit(5, 45, -22.));
        let recover = |w: &World, data: &UnitData| {
            let mut orders = vec![];
            Mining::default().recover(w, &before, data, &[], &mut orders);
            orders
        };
        let orders = recover(&w, &data);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, REPAIR);
        assert_eq!(orders[0].tags, [2]);
        assert_eq!(orders[0].target, Target::Unit(1));
        assert!(!sheltered(&w, &data, &w.allies[&4], &site));
        assert!(!sheltered(&w, &data, &w.allies[&5], &site));
        assert_eq!(job(&w, &w, &data, &site), None);
        w.minerals = 0;
        assert!(recover(&w, &data).is_empty());
        w.minerals = 100;
        data.units.get_mut(&105).unwrap().ground_range = 5.;
        assert!(recover(&w, &data).is_empty());
        // The current firing circle misses the worker's approach. A
        // ranged attacker can step up and shoot across the building.
        w.enemies.get_mut(&3).unwrap().x = 15.;
        assert!(recover(&w, &data).is_empty());
        data.units.get_mut(&105).unwrap().ground_range = 0.1;
        assert_eq!(recover(&w, &data).len(), 1);
        w.enemies.get_mut(&3).unwrap().x = 5.;
        assert!(recover(&w, &data).is_empty());
        w.wall = None;
        assert_eq!(job(&w, &before, &data, &site), None);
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
