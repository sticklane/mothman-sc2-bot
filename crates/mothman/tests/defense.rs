use mothman::arbitration::Intent;
use mothman::defense::plan;
use mothman::world::{Effect, MapInfo, Order, Unit, UnitData, UnitType, World};
use serde_json::Value;
use std::{fs, path::Path};

const ADEPT: u32 = 311;
const REAPER: u32 = 49;
const BATTERY: u32 = 1910;
const ATTACK: u32 = 23;

fn map() -> MapInfo {
    // Response.game_info.start_raw.pathing_grid, a 16 by 16 one-bit image.
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    MapInfo::decode(&raw).unwrap()
}

fn defense() -> (World, UnitData) {
    let mut world = World::default();
    world.allies.insert(
        1,
        Unit {
            tag: 1,
            kind: ADEPT,
            x: 6.0,
            y: 7.0,
            radius: 0.5,
            health: 70.0,
            shield: 30.0,
            shield_max: 70.0,
            ..Unit::default()
        },
    );
    world.allies.insert(
        2,
        Unit {
            tag: 2,
            kind: BATTERY,
            x: 14.0,
            y: 7.0,
            health: 150.0,
            energy: 10.0,
            progress: 1.0,
            powered: true,
            ..Unit::default()
        },
    );
    for (tag, x, y) in [(3, 2.0, 7.0), (4, 2.0, 6.0), (5, 2.0, 8.0)] {
        world.enemies.insert(
            tag,
            Unit {
                tag,
                kind: REAPER,
                x,
                y,
                radius: 0.375,
                health: 60.0,
                ..Unit::default()
            },
        );
    }
    let mut data = UnitData::default();
    data.units.insert(
        ADEPT,
        UnitType {
            ground_range: 4.0,
            movement_speed: 3.5,
            ..UnitType::default()
        },
    );
    data.units.insert(
        REAPER,
        UnitType {
            ground_range: 5.0,
            ..UnitType::default()
        },
    );
    data.units.insert(
        BATTERY,
        UnitType {
            structure: true,
            ..UnitType::default()
        },
    );
    (world, data)
}

#[test]
fn ready_shot_uses_live_target_in_weapon_reach_and_only_supplied_tags() {
    let (mut world, data) = defense();
    let mut other = world.allies[&1].clone();
    other.tag = 6;
    world.allies.insert(6, other);
    let best = world.enemies.get_mut(&4).unwrap();
    best.health = 10.0;
    best.x = 1.5; // Beyond center-to-center range; unit radii extend reach here.
    let map = map();
    let proposals = plan(&world, &data, &map, &[1, 1, 2, 3, 88]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].tags, [1]);
    assert_eq!(proposals[0].intent, Intent::ReadyShot);
    assert_eq!(proposals[0].order.target_tag(), Some(4));
    world.enemies.get_mut(&4).unwrap().x = 1.0;
    assert_ne!(
        plan(&world, &data, &map, &[1])[0].order.target_tag(),
        Some(4)
    );
    world
        .enemies
        .values_mut()
        .for_each(|enemy| enemy.flying = true);
    assert!(plan(&world, &data, &map, &[1]).is_empty());
}

#[test]
fn keeps_matching_active_attack_and_retargets_when_it_leaves_range() {
    let (mut world, data) = defense();
    let map = map();
    world
        .allies
        .get_mut(&1)
        .unwrap()
        .orders
        .push(Order::unit(ATTACK, 3));
    assert!(plan(&world, &data, &map, &[1]).is_empty());
    world.enemies.get_mut(&3).unwrap().x = 1.0;
    assert_eq!(
        plan(&world, &data, &map, &[1])[0].order.target_tag(),
        Some(4)
    );
}

#[test]
fn starts_battery_step_on_reload_and_keeps_it_when_already_safe() {
    let (mut world, data) = defense();
    let map = map();
    world.allies.get_mut(&1).unwrap().cooldown = 20.0;
    let proposals = plan(&world, &data, &map, &[1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].intent, Intent::Escape);
    assert_eq!(proposals[0].tags, [1]);
    let (x, y) = proposals[0].order.point_xy().unwrap();
    assert!(x > 8.0 && (y - 7.0).abs() < 0.01);
    let guard = world.allies.get_mut(&1).unwrap();
    guard.x = 6.5; // The observed remainder is now strictly below one stride.
    guard.orders = vec![proposals[0].order];
    assert!(plan(&world, &data, &map, &[1]).is_empty());
}

#[test]
fn requires_a_clear_battery_step_away_from_contact() {
    let (mut world, data) = defense();
    world.allies.get_mut(&1).unwrap().cooldown = 20.0;
    world.enemies.get_mut(&5).unwrap().x = 9.0;
    world.enemies.get_mut(&5).unwrap().y = 7.0;
    assert!(plan(&world, &data, &map(), &[1]).is_empty());
}

#[test]
fn overlapping_hazard_gives_a_fresh_escape_priority_over_a_shot() {
    let (mut world, data) = defense();
    world.effects.push(Effect {
        id: 11,
        positions: vec![(5.75, 7.0)],
        radius: 1.25,
        ..Effect::default()
    });
    let map = map();
    let proposals = plan(&world, &data, &map, &[1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].intent, Intent::Escape);
    assert!(proposals[0].order.point_xy().unwrap().0 > 7.5);
    world.allies.get_mut(&1).unwrap().orders = vec![proposals[0].order];
    assert!(plan(&world, &data, &map, &[1]).is_empty());
}

#[test]
fn closes_a_short_gap_only_when_a_visible_raider_can_hit_a_worker() {
    let (mut world, data) = defense();
    let map = map();
    world.allies.get_mut(&1).unwrap().x = 9.0;
    assert!(plan(&world, &data, &map, &[1]).is_empty());
    world.allies.insert(
        6,
        Unit {
            tag: 6,
            kind: 84,
            x: 3.0,
            y: 7.0,
            health: 20.0,
            ..Unit::default()
        },
    );
    let proposals = plan(&world, &data, &map, &[1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].intent, Intent::Routine);
    assert_eq!(proposals[0].tags, [1]);
    let (x, y) = proposals[0].order.point_xy().unwrap();
    assert!((x - 6.8).abs() < 0.01 && (y - 7.0).abs() < 0.01);
    let guard = world.allies.get_mut(&1).unwrap();
    guard.x = 8.5;
    guard.orders = vec![proposals[0].order];
    assert!(plan(&world, &data, &map, &[1]).is_empty());
    let guard = world.allies.get_mut(&1).unwrap();
    guard.orders.clear();
    guard.cooldown = 15.0;
    assert!(plan(&world, &data, &map, &[1]).is_empty());
}

#[test]
fn does_not_replace_an_in_reach_shot_with_pursuit_of_a_worker_attacker() {
    let (mut world, data) = defense();
    world.allies.insert(
        6,
        Unit {
            tag: 6,
            kind: 84,
            x: 10.0,
            y: 7.0,
            health: 20.0,
            ..Unit::default()
        },
    );
    let enemy = world.enemies.get_mut(&5).unwrap();
    enemy.x = 12.0;
    enemy.y = 7.0;
    enemy.orders = vec![Order::unit(ATTACK, 6)];
    let proposals = plan(&world, &data, &map(), &[1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].intent, Intent::ReadyShot);
    assert_ne!(proposals[0].order.target_tag(), Some(5));
}

#[test]
#[ignore = "requires the saved dive-2005 observations"]
fn recorded_defense_generates_shots_and_movement_from_observation() {
    let root = std::env::var("MOTHMAN_DEFENSE_CAPTURE").unwrap();
    let inputs: Value =
        serde_json::from_slice(&fs::read(Path::new(&root).join("timeline.json")).unwrap()).unwrap();
    let mut frames = 0;
    let mut shots = 0;
    let mut moves = 0;
    let mut pursuits = 0;
    for game in inputs["games"].as_array().unwrap() {
        let path = Path::new(game["path"].as_str().unwrap());
        let data = UnitData::decode(&fs::read(game["data"].as_str().unwrap()).unwrap()).unwrap();
        let map = MapInfo::decode(&fs::read(path.join("info.pb")).unwrap()).unwrap();
        let side = game["side"].as_u64().unwrap() as u32;
        for tick in game["ticks"].as_array().unwrap() {
            let tick = tick.as_u64().unwrap();
            if tick < game["start"].as_u64().unwrap() {
                continue;
            }
            let world =
                World::decode(&fs::read(path.join(format!("{tick}.pb"))).unwrap(), side).unwrap();
            let tags: Vec<_> = world
                .allies
                .values()
                .filter(|unit| matches!(unit.kind, 74 | 83 | 311))
                .map(|unit| unit.tag)
                .collect();
            let proposals = plan(&world, &data, &map, &tags);
            let mut selected = std::collections::HashSet::new();
            for proposal in proposals {
                assert!(
                    proposal
                        .tags
                        .iter()
                        .all(|tag| tags.contains(tag) && selected.insert(*tag))
                );
                match proposal.intent {
                    Intent::Routine if proposal.order.ability == ATTACK => {
                        assert!(proposal.order.point_xy().is_none());
                        assert!(proposal.tags.len() >= 2);
                        assert!(
                            proposal
                                .order
                                .target_tag()
                                .is_some_and(|t| world.enemies.contains_key(&t))
                        );
                        for tag in proposal.tags {
                            let u = &world.allies[&tag];
                            assert!(u.orders.is_empty());
                            assert!(u.cooldown <= 5.5);
                        }
                    }
                    Intent::ReadyShot => {
                        assert!(
                            proposal
                                .order
                                .target_tag()
                                .is_some_and(|t| world.enemies.contains_key(&t))
                        );
                        shots += 1;
                    }
                    Intent::Escape | Intent::Routine => {
                        let (x, y) = proposal.order.point_xy().unwrap();
                        assert!(map.pathable(x, y));
                        moves += 1;
                        pursuits += usize::from(proposal.intent == Intent::Routine);
                    }
                    intent => panic!("unexpected initiative {intent:?}"),
                }
            }
            frames += 1;
        }
    }
    eprintln!(
        "{frames} frames, {shots} shot proposals, {moves} move proposals ({pursuits} pursuits)"
    );
    assert!(frames > 0 && shots > 0 && pursuits > 0);
}

#[test]
fn near_ready_attack_survives_a_competing_worker_intercept_until_target_disappears() {
    let (mut world, data) = defense();
    world.allies.insert(
        6,
        Unit {
            tag: 6,
            kind: 84,
            x: 2.,
            y: 7.,
            health: 20.,
            ..Unit::default()
        },
    );
    let guard = world.allies.get_mut(&1).unwrap();
    guard.x = 9.;
    guard.cooldown = 2.89;
    guard.orders = vec![Order::unit(ATTACK, 4)];
    let enemy = world.enemies.get_mut(&4).unwrap();
    enemy.x = 14.03;
    enemy.y = 7.;
    assert!(plan(&world, &data, &map(), &[1]).is_empty());
    world.enemies.remove(&4);
    let proposals = plan(&world, &data, &map(), &[1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].intent, Intent::Routine);
}

#[test]
fn idle_guards_agree_on_first_contact_without_stealing_an_active_move() {
    let (mut world, data) = defense();
    world.allies.get_mut(&1).unwrap().x = 7.5;
    world.allies.insert(
        10,
        Unit {
            tag: 10,
            x: 8.5,
            ..world.allies[&1].clone()
        },
    );
    let proposals = plan(&world, &data, &map(), &[10, 1]);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].order.target_tag(), Some(3));
    assert_eq!(proposals[0].intent, Intent::Routine);
    assert_eq!(proposals[0].tags, [1, 10]);
    let guard = world.allies.get_mut(&1).unwrap();
    guard.orders.push(Order::point(16, 9., 7.));
    assert!(plan(&world, &data, &map(), &[1, 10]).is_empty());
}

#[test]
fn idle_guards_can_route_around_a_structure_to_an_exposed_worker() {
    let (mut world, mut data) = defense();
    world.allies.insert(
        6,
        Unit {
            tag: 6,
            kind: 84,
            x: 3.,
            y: 7.,
            health: 20.,
            ..Default::default()
        },
    );
    world.allies.get_mut(&2).unwrap().x = 7.;
    let map = map();
    for (id, range) in [(48, 5.), (73, 0.1), (105, 0.1)] {
        data.units.insert(
            id,
            UnitType {
                ground_range: range,
                movement_speed: 3.,
                ..Default::default()
            },
        );
        let guard = world.allies.get_mut(&1).unwrap();
        guard.kind = id;
        guard.x = 10.;
        guard.orders.clear();
        let orders = plan(&world, &data, &map, &[1]);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].intent, Intent::Routine);
        assert_eq!(orders[0].order, Order::point(ATTACK, 2., 7.));
        world.allies.get_mut(&1).unwrap().orders = vec![orders[0].order];
        assert!(plan(&world, &data, &map, &[1]).is_empty());
        world.allies.get_mut(&1).unwrap().orders = vec![Order::point(16, 11., 7.); 2];
        assert!(plan(&world, &data, &map, &[1]).is_empty());
    }
    let guard = world.allies.get_mut(&1).unwrap();
    guard.orders.clear();
    guard.kind = 84;
    data.units.insert(
        84,
        UnitType {
            ground_range: 0.1,
            movement_speed: 3.,
            ..Default::default()
        },
    );
    assert!(plan(&world, &data, &map, &[1]).is_empty());
    world.allies.get_mut(&1).unwrap().kind = 48;
    world.effects.push(Effect {
        id: 11,
        positions: vec![(6., 7.)],
        radius: 1.25,
        ..Default::default()
    });
    assert!(plan(&world, &data, &map, &[1]).is_empty());
}
