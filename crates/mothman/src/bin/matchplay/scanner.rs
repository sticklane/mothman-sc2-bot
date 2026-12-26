//! Orbital energy pays for vision first and mining with the surplus.
//! A raw contact can justify a point scan, never a direct attack in fog.
use super::siege_mode::{SIEGED_TANK as SIEGED, can_hit, ready};
use mothman::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{Unit, UnitData, World},
};
use std::num::NonZeroU32;

pub(super) const SCAN: u32 = 399;
pub(super) const CALL_MULE: u32 = 171;
const MULE: u32 = 268;
const ORBITAL: u32 = 132;
const ENERGY: f32 = 50.;

pub(super) fn propose(
    world: &World,
    previous: Option<&World>,
    data: &UnitData,
    external: &mut Vec<Candidate>,
) {
    let Some(orbital) = world
        .allies
        .values()
        .filter(|u| {
            u.kind == ORBITAL
                && !u.flying
                && !u.lifted()
                && u.health > 0.
                && u.progress >= 1.
                && u.energy >= ENERGY
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && !external.iter().any(|c| c.tags.contains(&u.tag))
        })
        .max_by(|a, b| a.energy.total_cmp(&b.energy).then(b.tag.cmp(&a.tag)))
    else {
        return;
    };
    let (ability, target, value) = if let Some(enemy) = scan_target(world, previous, data) {
        (
            SCAN,
            Target::Point {
                x: enemy.x,
                y: enemy.y,
            },
            2,
        )
    } else if let Some(patch) = mineral_target(world, orbital) {
        (CALL_MULE, Target::Unit(patch), 1)
    } else {
        return;
    };
    external.push(Candidate {
        source: 3,
        intent: Intent::Routine,
        ability,
        tags: vec![orbital.tag],
        target,
        value,
        events: NonZeroU32::MIN,
    });
}

fn scan_target<'a>(
    world: &'a World,
    previous: Option<&'a World>,
    data: &UnitData,
) -> Option<&'a Unit> {
    let artillery = data.units.get(&SIEGED)?;
    // World only retains visible contacts. A gun that has just left
    // vision can justify a point scan while our artillery can still fire.
    // Never fire on the old tag or reuse an old position after a sighting.
    let lost = previous
        .into_iter()
        .flat_map(|last| last.enemies.values())
        .filter(|e| !world.enemies.contains_key(&e.tag));
    world
        .enemies
        .values()
        .chain(lost)
        .filter(|e| {
            e.kind == SIEGED
                && !e.flying
                && !e.lifted()
                && e.health > 0.
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && matches!(world.visibility(e.x, e.y), Some(0 | 1))
        })
        .filter_map(|enemy| {
            let guns = world
                .allies
                .values()
                .filter(|u| {
                    ready(world, u)
                        && !world.in_defender_zone(u)
                        && can_hit(u, enemy, artillery.ground_range)
                })
                .count();
            (guns > 0).then_some((guns, enemy))
        })
        .max_by(|(x, a), (y, b)| x.cmp(y).then(b.tag.cmp(&a.tag)))
        .map(|(_, target)| target)
}

fn mineral_target(world: &World, orbital: &Unit) -> Option<u64> {
    // Preserve a scan when enemy artillery is in view.
    if orbital.energy < 2. * ENERGY && world.enemies.values().any(|e| matches!(e.kind, 32 | 33)) {
        return None;
    }
    let line = mothman::perception::MINERAL_RADIUS;
    world
        .neutral
        .values()
        .filter(|p| {
            p.tag != 0
                && p.mineral_contents > 0
                && !world.dead_units.contains(&p.tag)
                && f64::from((p.x - orbital.x).hypot(p.y - orbital.y)) <= line
                && world.visibility(p.x, p.y) == Some(2)
                && !world
                    .enemies
                    .values()
                    .any(|e| f64::from((e.x - p.x).hypot(e.y - p.y)) <= line)
                && !world
                    .allies
                    .values()
                    .any(|u| u.kind == MULE && u.orders.iter().any(|o| o.target == p.tag))
        })
        .max_by_key(|p| (p.mineral_contents, std::cmp::Reverse(p.tag)))
        .map(|p| p.tag)
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn line() -> World {
        // Visible row with the artillery contact and one unseen patch in fog.
        let mut image = vec![8, 8, 18, 4, 8, 32, 16, 1, 26, 32];
        image.extend([2; 32]);
        image[10 + 6] = 1;
        image[10 + 25] = 1;
        for field in [1, 3, 5, 3, 10] {
            image.splice(0..0, [field << 3 | 2, image.len() as u8]);
        }
        let mut world = World::decode(&image, 1).unwrap();
        world.allies.insert(
            1,
            Unit {
                energy: ENERGY,
                ..unit(1, ORBITAL, 0.)
            },
        );
        for (tag, x, minerals) in [
            (2, 2., 0),
            (3, 3., 800),
            (4, 4., 1500),
            (5, 5., 1500),
            (6, 6., 1700),
            (7, 15., 2000),
        ] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: minerals,
                    ..unit(tag, 341, x)
                },
            );
        }
        world
    }

    #[test]
    fn use_one_visible_unclaimed_patch_with_costed_orders() {
        let mut world = line();
        let mut external = Vec::new();
        let data = UnitData::default();
        propose(&world, None, &data, &mut external);
        propose(&world, None, &data, &mut external);
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, CALL_MULE);
        assert!(external[0].intent.metered());
        assert_eq!(external[0].tags, [1]);
        assert_eq!(external[0].target, Target::Unit(4));
        world.allies.insert(
            10,
            Unit {
                orders: vec![Order {
                    target: 4,
                    ..Default::default()
                }],
                ..unit(10, MULE, 2.)
            },
        );
        assert_eq!(mineral_target(&world, &world.allies[&1]), Some(5));
        world.enemies.insert(11, unit(11, 48, 4.));
        assert_eq!(mineral_target(&world, &world.allies[&1]), None);
        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().energy = ENERGY - 1.;
        external.clear();
        propose(&world, None, &data, &mut external);
        assert!(external.is_empty());
    }

    #[test]
    fn scan_only_at_a_lost_contact_that_our_guns_can_engage() {
        let mut world = line();
        let mut data = UnitData::default();
        data.units.insert(
            SIEGED,
            UnitType {
                ground_range: 13.,
                ..UnitType::default()
            },
        );
        let mut last = World::default();
        last.enemies.insert(12, unit(12, SIEGED, 25.));
        world.allies.insert(13, unit(13, SIEGED, 16.));
        let mut orders = vec![];
        propose(&world, Some(&last), &data, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25., y: 0. });
        world.dead_units.push(12);
        assert!(scan_target(&world, Some(&last), &data).is_none());
        world.dead_units.clear();
        world.enemies.insert(12, unit(12, SIEGED, 24.));
        assert!(scan_target(&world, Some(&last), &data).is_none());
        world.enemies.clear();
        world.allies.remove(&13);
        assert!(scan_target(&world, Some(&last), &data).is_none());
    }

    #[test]
    fn keep_one_scan_for_artillery_and_spend_it_before_calling_a_mule() {
        let mut world = line();
        let mut data = UnitData::default();
        data.units.insert(
            SIEGED,
            UnitType {
                ground_range: 13.,
                ..Default::default()
            },
        );
        world.enemies.insert(12, unit(12, SIEGED, 25.));
        let mut orders = Vec::new();
        propose(&world, None, &data, &mut orders);
        assert!(orders.is_empty());
        world.allies.get_mut(&1).unwrap().energy = 2. * ENERGY;
        propose(&world, None, &data, &mut orders);
        assert_eq!(orders[0].ability, CALL_MULE);
        orders.clear();
        world.allies.insert(13, unit(13, SIEGED, 16.));
        propose(&world, None, &data, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25., y: 0. });
    }
}
