//! Cap immediate volleys when the observed target and weapon data support it.
use super::{Hazard, distance_sq, overlapping, xy};
use crate::{
    engagement::damage_per_hit,
    world::{Unit, UnitData},
};

pub(super) fn limit_volley(
    data: &UnitData,
    target: &Unit,
    shooters: &mut Vec<&Unit>,
    exposure: &[Hazard],
    has_alternative: impl Fn(&Unit) -> bool,
) {
    if shooters.len() < 2 {
        return;
    }
    // Prefer actors whose current orders already point at this target.
    // For otherwise equal orders, leave a flexible shooter available
    // for a second target. A unit at the edge may have only this shot.
    shooters.sort_by_cached_key(|unit| {
        let attacking = unit.orders.first().is_some_and(|order| {
            matches!(order.ability, 23 | 3674) && order.targets_unit(target.tag)
        });
        // Against imminent splash, use a ready weapon before one still
        // reloading. Prefer a threatened shooter while it can still fire.
        let reloading = !exposure.is_empty() && unit.cooldown > 0.;
        let outside = !exposure.is_empty() && !overlapping(unit, exposure);
        (
            !attacking,
            reloading,
            outside,
            has_alternative(unit),
            unit.tag,
        )
    });

    if let Some(count) = lethal_prefix(data, target, shooters) {
        shooters.truncate(count);
    }
}

pub(super) fn lethal_prefix(data: &UnitData, target: &Unit, shooters: &[&Unit]) -> Option<usize> {
    volley(data, target, shooters)?.lethal
}

pub(super) struct Volley {
    pub lethal: Option<usize>,
    pub minimum_only: bool,
    pub remaining_fraction: f32,
}

/// Shares armor, shield and multi-hit accounting with split fire. When the
/// weapon is ambiguous neither controller should infer a damage advantage.
pub(super) fn volley(data: &UnitData, target: &Unit, shooters: &[&Unit]) -> Option<Volley> {
    let victim = data.units.get(&target.kind)?;
    if !target.health.is_finite() || target.health <= 0.0 || !target.shield.is_finite() {
        return None;
    }
    let mut shield = target.shield.max(0.0);
    let mut health = target.health;
    let mut minimum_only = shield == 0.0 && !shooters.is_empty();
    for (index, unit) in shooters.iter().enumerate() {
        let kind = data.units.get(&unit.kind)?;
        let mut weapons = kind.weapons.iter().filter(|weapon| {
            let valid_target = match weapon.target_type {
                1 => !target.flying,
                2 => target.flying || target.kind == 4,
                3 => true,
                _ => false,
            };
            let reach = f64::from(weapon.range + unit.radius + target.radius);
            valid_target && reach >= 0.0 && distance_sq(xy(unit), xy(target)) <= reach.powi(2)
        });
        let weapon = weapons.next()?;
        if weapons.next().is_some() {
            return None;
        }
        let (shield_damage, health_damage) = damage_per_hit(weapon, victim)?;
        minimum_only &= health_damage <= 0.5;
        for _ in 0..weapon.attacks {
            if shield >= shield_damage {
                shield -= shield_damage;
            } else if shield > 0.0 {
                let armor = shield_damage - health_damage;
                health -= (shield_damage - shield - armor).max(0.5);
                shield = 0.0;
            } else {
                health -= health_damage;
            }
            if health <= 0.0 {
                return Some(Volley {
                    lethal: Some(index + 1),
                    minimum_only,
                    remaining_fraction: 0.,
                });
            }
        }
    }
    Some(Volley {
        lethal: None,
        remaining_fraction: (health + shield) / (target.health + target.shield.max(0.)),
        minimum_only,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        defense::{Directive, plan, plan_frame},
        perception::FramePerception,
        world::{MapInfo, Order, UnitType, Weapon, World},
    };

    fn fixture() -> (World, UnitData, MapInfo) {
        let mut world = World::default();
        for tag in 1..=5 {
            let enemy = tag >= 4;
            let unit = Unit {
                tag,
                kind: if enemy { 49 } else { 74 },
                x: if enemy { 6.0 } else { 4.0 },
                y: 4.0,
                health: if enemy { 9.0 } else { 80.0 },
                ..Unit::default()
            };
            if enemy {
                world.enemies.insert(tag, unit);
            } else {
                world.allies.insert(tag, unit);
            }
        }
        let mut data = UnitData::default();
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.0,
                ..UnitType::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                ground_range: 6.0,
                weapons: vec![Weapon {
                    target_type: 1,
                    damage: 10.0,
                    attacks: 1,
                    range: 6.0,
                    speed: 1.0,
                    ..Weapon::default()
                }],
                ..UnitType::default()
            },
        );
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        (world, data, MapInfo::decode(&raw).unwrap())
    }

    #[test]
    fn shared_contact_finishes_the_wounded_threat_and_releases_surplus() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            9,
            UnitType {
                movement_speed: 2.5,
                ..Default::default()
            },
        );
        let mut bane = world.enemies[&5].clone();
        bane.kind = 9;
        bane.health = 5.;
        world.enemies.insert(5, bane.clone());
        bane.tag = 6;
        bane.health = 15.;
        world.enemies.insert(6, bane);
        let result = plan(&world, &data, &map, &[1, 2, 3]);
        let shots: Vec<_> = result
            .iter()
            .map(|p| (p.order.target_tag().unwrap(), p.tags.len()))
            .collect();
        assert_eq!(shots, [(5, 1), (6, 2)]);
        // An aircraft and a hallucination cannot share a ground impact.
        world.allies.get_mut(&2).unwrap().flying = true;
        world.allies.get_mut(&3).unwrap().hallucination = true;
        assert_eq!(
            plan(&world, &data, &map, &[1])[0].order.target_tag(),
            Some(4)
        );
        // Protect an unassigned neighbor, but only during a plausible approach.
        world.allies.get_mut(&2).unwrap().flying = false;
        assert_eq!(
            plan(&world, &data, &map, &[1])[0].order.target_tag(),
            Some(5)
        );
        for tag in [5, 6] {
            world.enemies.get_mut(&tag).unwrap().x = 9.;
        }
        assert_eq!(
            plan(&world, &data, &map, &[1])[0].order.target_tag(),
            Some(4)
        );
    }

    #[test]
    fn only_marines_take_the_early_shared_baneling_shot() {
        let (mut world, mut data, map) = fixture();
        let mut rifle = data.units[&74].clone();
        rifle.ground_range = 5.;
        rifle.weapons[0].range = 5.;
        rifle.weapons[0].damage = 6.;
        data.units.insert(48, rifle);
        for tag in [1, 2] {
            world.allies.get_mut(&tag).unwrap().kind = 48;
        }
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                ..Default::default()
            },
        );
        world.enemies.get_mut(&4).unwrap().kind = 105;
        data.units.insert(
            9,
            UnitType {
                movement_speed: 2.5,
                ..Default::default()
            },
        );
        let bane = world.enemies.get_mut(&5).unwrap();
        bane.kind = 9;
        bane.x = 9.;
        let shots = |world: &World| {
            plan(world, &data, &map, &[1, 2, 3])
                .into_iter()
                .map(|p| (p.order.target_tag().unwrap(), p.tags))
                .collect::<Vec<_>>()
        };
        // Two rifles at maximum range. The Stalker still targets the Ling.
        assert_eq!(shots(&world), [(5, vec![1, 2]), (4, vec![3])]);
        world.enemies.get_mut(&5).unwrap().health = 5.;
        assert_eq!(shots(&world), [(5, vec![1]), (4, vec![2, 3])]);
        // The Stalker can still reach the Baneling. Neither Marine can.
        world.enemies.get_mut(&5).unwrap().x = 9.1;
        assert_eq!(shots(&world), [(4, vec![1, 2, 3])]);
        // An imminent shared blast takes priority over a distant wounded one.
        world.enemies.get_mut(&5).unwrap().x = 9.;
        let mut imminent = world.enemies[&5].clone();
        imminent.tag = 6;
        imminent.health = 35.;
        imminent.x = 6.;
        world.enemies.insert(6, imminent);
        assert_eq!(shots(&world), [(6, vec![1, 2, 3])]);
        world.enemies.remove(&6);
        world.allies.remove(&2);
        world.allies.remove(&3);
        assert_eq!(shots(&world), [(4, vec![1])]);
    }

    #[test]
    fn exposed_volley_only_changes_surplus_assignment_at_shared_contact() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            9,
            UnitType {
                movement_speed: 2.5,
                ..Default::default()
            },
        );
        world.enemies.get_mut(&5).unwrap().kind = 9;
        world.allies.get_mut(&1).unwrap().x = 1.;
        world.allies.get_mut(&2).unwrap().cooldown = 2.;
        let first = |policy| {
            let orders = plan_frame(
                &FramePerception::new(&world),
                &data,
                &map,
                &[3, 2, 1],
                policy,
            );
            assert_eq!(orders[0].order.target_tag(), Some(5));
            orders[0].tags.clone()
        };
        assert_eq!(first(Directive::Hold), [1]);
        assert_eq!(first(Directive::CoveredWithdrawal), [1]);
        for withdraw in [false, true] {
            assert_eq!(first(Directive::ExposedVolley { withdraw }), [3]);
        }
        // With no shared blast, keep the original behavior.
        world.enemies.get_mut(&5).unwrap().kind = 49;
        let tags = &[1, 2, 3];
        assert_eq!(
            plan_frame(
                &FramePerception::new(&world),
                &data,
                &map,
                tags,
                Directive::ExposedVolley { withdraw: true }
            ),
            plan(&world, &data, &map, tags)
        );
    }

    #[test]
    fn caps_each_target_and_leaves_surplus_shooters_in_place() {
        let (world, data, map) = fixture();
        let tags = &[1, 2, 3];
        let default = plan(&world, &data, &map, tags);
        assert_eq!(default[0].tags, [1, 2, 3]);
        let result = plan_frame(
            &FramePerception::new(&world),
            &data,
            &map,
            tags,
            Directive::SplitFire,
        );
        let assignments: Vec<_> = result
            .iter()
            .map(|p| (p.order.target_tag().unwrap(), p.tags.as_slice()))
            .collect();
        assert_eq!(assignments, [(4, [1].as_slice()), (5, [2].as_slice())]);
    }

    #[test]
    fn ranged_trial_preserves_melee_groups() {
        let (mut world, mut data, map) = fixture();
        let tags = &[1, 2, 3];
        let trial = |w: &World, d: &UnitData| {
            plan_frame(
                &FramePerception::new(w),
                d,
                &map,
                tags,
                Directive::RangedVolley,
            )
        };
        assert_eq!(trial(&world, &data).len(), 2);
        for u in world.allies.values_mut() {
            u.x = 5.5;
        }
        let shooter = data.units.get_mut(&74).unwrap();
        shooter.ground_range = 0.5;
        shooter.weapons[0].range = 0.5;
        assert_eq!(trial(&world, &data), plan(&world, &data, &map, tags));
    }

    #[test]
    fn keeps_the_only_available_shot_for_the_unit_at_the_edge() {
        let (mut world, data, map) = fixture();
        world.allies.get_mut(&2).unwrap().x = 1.;
        world.enemies.get_mut(&5).unwrap().x = 9.;
        for tag in [1, 2] {
            world
                .allies
                .get_mut(&tag)
                .unwrap()
                .orders
                .push(Order::unit(23, 4));
        }
        // Both units are already attacking 4. Only unit 1 can reach 5.
        let result = plan_frame(
            &FramePerception::new(&world),
            &data,
            &map,
            &[1, 2],
            Directive::SplitFire,
        );
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].tags, [1]);
        assert_eq!(result[0].order.target_tag(), Some(5));
    }

    #[test]
    fn omit_only_existing_same_target_attacks_in_mixed_group() {
        let (mut world, data, map) = fixture();
        for (tag, target) in [(1, 4), (2, 5)] {
            let u = world.allies.get_mut(&tag).unwrap();
            u.orders.push(Order::unit(23, target));
            u.orders.push(Order::point(16, 6., 7.));
        }
        let proposals = plan_frame(
            &FramePerception::new(&world),
            &data,
            &map,
            &[1, 2, 3],
            Directive::SkipDuplicates,
        );
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].order.target_tag(), Some(4));
        assert_eq!(proposals[0].tags, [2, 3]);
    }

    #[test]
    fn nonlethal_volley_matches_normal_selection_even_with_active_orders() {
        let (mut world, data, map) = fixture();
        for target in world.enemies.values_mut() {
            target.health = 100.;
        }
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::unit(23, 4));
        let tags = &[3, 1, 2];
        assert_eq!(
            plan_frame(
                &FramePerception::new(&world),
                &data,
                &map,
                tags,
                Directive::SplitFire
            ),
            plan(&world, &data, &map, tags)
        );
    }

    #[test]
    fn keeps_existing_attacks_and_falls_back_when_damage_is_unknown() {
        let (mut world, mut data, map) = fixture();
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::unit(23, 4));
        let tags = &[1, 2, 3];
        let frame = FramePerception::new(&world);
        let result = plan_frame(&frame, &data, &map, tags, Directive::SplitFire);
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].order.target_tag(), Some(5));
        assert_eq!(result[0].tags, [1]);

        data.units.get_mut(&74).unwrap().weapons.clear();
        let result = plan_frame(&frame, &data, &map, tags, Directive::SplitFire);
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].order.target_tag(), Some(4));
        assert_eq!(result, plan(&world, &data, &map, tags));
    }

    #[test]
    fn handles_multiple_hits_shield_overflow_armor_and_bonuses() {
        let (mut world, mut data, _) = fixture();
        let target = world.enemies.get_mut(&4).unwrap();
        target.shield = 5.0;
        target.health = 12.0;
        let victim = data.units.get_mut(&49).unwrap();
        victim.armor = 2.0;
        victim.attributes = vec![1];
        let weapon = &mut data.units.get_mut(&74).unwrap().weapons[0];
        weapon.damage = 8.0;
        weapon.attacks = 2;
        let mut shooters: Vec<_> = [1, 2, 3].iter().map(|tag| &world.allies[tag]).collect();
        limit_volley(&data, target, &mut shooters, &[], |_| false);
        assert_eq!(shooters.len(), 2);

        data.units.get_mut(&74).unwrap().weapons[0].bonuses = vec![(1, 3.0)];
        limit_volley(&data, target, &mut shooters, &[], |_| false);
        assert_eq!(shooters.len(), 1);
    }

    fn choose(world: &World, data: &UnitData) -> u64 {
        let shooters: Vec<_> = (1..=3)
            .map(|tag| {
                let u = &world.allies[&tag];
                (u, &data.units[&u.kind])
            })
            .collect();
        super::super::focus(
            data,
            world.enemies.values(),
            &shooters,
            &Default::default(),
            &Default::default(),
            |_| false,
        )
        .unwrap()
        .enemy
        .tag
    }

    #[test]
    fn focus_accounts_for_damage_instead_of_counting_shooters_alone() {
        let (mut world, mut data, _) = fixture();
        // Three can fire at the full unit, only two at the wounded one.
        world.allies.get_mut(&1).unwrap().x = 1.;
        world.enemies.get_mut(&4).unwrap().health = 100.;
        let other = world.enemies.get_mut(&5).unwrap();
        other.x = 9.;
        other.health = 60.;
        other.kind = 50;
        let mut armored = data.units[&49].clone();
        armored.attributes = vec![1];
        data.units.insert(50, armored);
        assert_eq!(choose(&world, &data), 5);
        data.units.get_mut(&50).unwrap().armor = 4.;
        assert_eq!(choose(&world, &data), 4);
        data.units.get_mut(&74).unwrap().weapons[0].bonuses = vec![(1, 4.)];
        assert_eq!(choose(&world, &data), 5);
        world.enemies.get_mut(&5).unwrap().shield = 80.;
        assert_eq!(choose(&world, &data), 4);
        world.enemies.get_mut(&5).unwrap().shield = 0.;
        data.units.get_mut(&74).unwrap().weapons.clear();
        assert_eq!(choose(&world, &data), 4);
    }

    fn armored_pair() -> (World, UnitData) {
        let (mut world, mut data, _) = fixture();
        world.enemies.get_mut(&5).unwrap().kind = 5000;
        world.enemies.get_mut(&5).unwrap().health = 900.;
        data.units.insert(
            5000,
            UnitType {
                structure: true,
                armor: 1.,
                ..Default::default()
            },
        );
        data.units.insert(
            49,
            UnitType {
                armor: 10.,
                attributes: vec![1],
                ..Default::default()
            },
        );
        (world, data)
    }

    #[test]
    fn minimum_damage_loses_priority_only_with_a_useful_alternative() {
        let (mut world, mut data) = armored_pair();
        assert_eq!(choose(&world, &data), 5);
        world.enemies.get_mut(&5).unwrap().x = 15.;
        assert_eq!(choose(&world, &data), 4);
        world.enemies.get_mut(&5).unwrap().x = 6.;
        data.units.get_mut(&49).unwrap().ground_range = 1.;
        assert_eq!(choose(&world, &data), 4);
    }

    #[test]
    fn keep_a_finishing_volley_and_respect_shields_and_mixed_weapons() {
        let (mut world, mut data) = armored_pair();
        world.enemies.get_mut(&4).unwrap().health = 3.;
        data.units.get_mut(&74).unwrap().weapons[0].attacks = 2;
        assert_eq!(choose(&world, &data), 4);
        world.enemies.get_mut(&4).unwrap().health = 4.;
        assert_eq!(choose(&world, &data), 5);
        world.enemies.get_mut(&4).unwrap().shield = 60.;
        assert_eq!(choose(&world, &data), 4);
        world.enemies.get_mut(&4).unwrap().shield = 0.;
        let mut bonus = data.units[&74].clone();
        bonus.weapons[0].bonuses = vec![(1, 1.)];
        data.units.insert(5001, bonus);
        world.allies.get_mut(&3).unwrap().kind = 5001;
        assert_eq!(choose(&world, &data), 4);
    }

    #[test]
    fn unknown_or_ambiguous_weapons_preserve_the_usual_health_order() {
        let (world, mut data) = armored_pair();
        let weapon = data.units[&74].weapons[0].clone();
        data.units.get_mut(&74).unwrap().weapons.push(weapon);
        assert_eq!(choose(&world, &data), 4);
        data.units.get_mut(&74).unwrap().weapons.clear();
        assert_eq!(choose(&world, &data), 4);
    }
}
