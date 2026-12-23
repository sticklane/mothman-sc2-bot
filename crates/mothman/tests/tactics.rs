use mothman::tactics::{already_attacking, recovering};
use mothman::world::{Effect, MapInfo, Order, Unit, UnitData, UnitType, World};

const ADEPT: u32 = 311;
const REAPER: u32 = 49;
const BATTERY: u32 = 1910;

fn map(blocked: bool) -> MapInfo {
    // Response.game_info.start_raw.pathing_grid, an 8 by 8 one-bit image.
    let mut response = vec![
        0x4a, 22, 0x22, 20, 0x12, 18, 0x08, 1, 0x12, 4, 0x08, 8, 0x10, 8, 0x1a, 8,
    ];
    let mut pixels = [0xff; 8];
    if blocked {
        pixels[2] &= !(1 << 4); // Clear tile (3, 2).
    }
    response.extend(pixels);
    MapInfo::decode(&response).unwrap()
}

fn defense() -> (World, UnitData, Unit) {
    let guard = Unit {
        tag: 1,
        kind: ADEPT,
        x: 2.25,
        y: 2.25,
        radius: 0.5,
        shield: 30.0,
        shield_max: 70.0,
        cooldown: 15.0,
        orders: vec![Order {
            ability: 16,
            point: Some((4.0, 2.25)),
            ..Order::default()
        }],
        ..Unit::default()
    };
    let battery = Unit {
        tag: 2,
        kind: BATTERY,
        x: 7.75,
        y: 2.25,
        energy: 10.0,
        progress: 1.0,
        powered: true,
        ..Unit::default()
    };
    let enemy = Unit {
        tag: 3,
        kind: REAPER,
        x: 1.0,
        y: 2.25,
        ..Unit::default()
    };
    let mut world = World::default();
    world.allies.insert(guard.tag, guard.clone());
    world.allies.insert(battery.tag, battery);
    world.enemies.insert(enemy.tag, enemy);

    let mut data = UnitData::default();
    data.units.insert(
        ADEPT,
        UnitType {
            ground_range: 4.0,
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
    (world, data, guard)
}

#[test]
fn keeps_short_move_into_active_beam_during_reload() {
    let (world, data, guard) = defense();
    assert!(recovering(&world, &data, &map(false), &guard));
}

#[test]
fn releases_when_ready_to_fire_or_fully_shielded() {
    let (world, data, mut guard) = defense();
    let map = map(false);
    guard.cooldown = 5.5;
    assert!(!recovering(&world, &data, &map, &guard));
    guard.cooldown = 15.0;
    guard.shield = guard.shield_max;
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn requires_the_active_order_to_be_a_short_point_move() {
    let (world, data, mut guard) = defense();
    let map = map(false);
    guard.orders.insert(
        0,
        Order {
            ability: 23,
            ..Order::default()
        },
    );
    assert!(!recovering(&world, &data, &map, &guard));
    guard.orders.remove(0);
    guard.orders[0].point = Some((guard.x, guard.y));
    assert!(!recovering(&world, &data, &map, &guard));
    guard.orders[0].point = Some((5.0, 2.25));
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn requires_the_battery_to_be_ready_and_in_reach() {
    let (mut world, data, guard) = defense();
    let map = map(false);
    world.allies.get_mut(&2).unwrap().energy = 0.0;
    assert!(!recovering(&world, &data, &map, &guard));
    let battery = world.allies.get_mut(&2).unwrap();
    battery.energy = 10.0;
    battery.powered = false;
    assert!(!recovering(&world, &data, &map, &guard));
    let battery = world.allies.get_mut(&2).unwrap();
    battery.powered = true;
    battery.progress = 0.8;
    assert!(!recovering(&world, &data, &map, &guard));
    let battery = world.allies.get_mut(&2).unwrap();
    battery.progress = 1.0;
    battery.y = 7.75;
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn checks_walkability_along_the_route() {
    let (world, data, guard) = defense();
    let map = map(true);
    assert!(map.pathable(4.0, 2.0));
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn releases_for_a_visible_ground_threat_ahead() {
    let (mut world, data, guard) = defense();
    let map = map(false);
    let mut enemy = world.enemies[&3].clone();
    enemy.tag = 4;
    enemy.x = 5.0;
    enemy.hallucination = true;
    world.enemies.insert(enemy.tag, enemy);
    assert!(recovering(&world, &data, &map, &guard));
    world.enemies.get_mut(&4).unwrap().hallucination = false;
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn requires_a_local_enemy_with_strictly_longer_ground_range() {
    let (mut world, mut data, guard) = defense();
    let map = map(false);
    data.units.get_mut(&REAPER).unwrap().ground_range = 4.0;
    assert!(!recovering(&world, &data, &map, &guard));
    data.units.get_mut(&REAPER).unwrap().ground_range = 5.0;
    data.units.get_mut(&REAPER).unwrap().structure = true;
    assert!(!recovering(&world, &data, &map, &guard));
    data.units.get_mut(&REAPER).unwrap().structure = false;
    world.enemies.get_mut(&3).unwrap().x = 35.0;
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn releases_for_live_hazards_near_the_guard() {
    let (mut world, data, guard) = defense();
    let map = map(false);
    world.effects.push(Effect {
        id: 8,
        alliance: 1,
        positions: vec![(4.0, 2.25)],
        ..Effect::default()
    });
    assert!(recovering(&world, &data, &map, &guard));
    world.effects[0].alliance = 4;
    assert!(!recovering(&world, &data, &map, &guard));
}

#[test]
fn recognizes_identical_active_target_for_every_surviving_attacker() {
    let (mut world, _, mut guard) = defense();
    guard.orders = vec![Order {
        ability: 23,
        target: 3,
        point: None,
    }];
    world.allies.insert(guard.tag, guard.clone());
    guard.tag = 4;
    guard.orders[0].ability = 3674;
    world.allies.insert(guard.tag, guard);
    assert!(already_attacking(&world, &[1, 4], 3));
    assert!(!already_attacking(&world, &[1, 4], 5));
    assert!(!already_attacking(&world, &[1, 4, 5], 3));
    assert!(!already_attacking(&world, &[], 3));
    assert!(!already_attacking(&world, &[1, 4], 0));
}

#[test]
fn keeps_new_attack_when_the_matching_order_is_only_queued() {
    let (mut world, _, mut guard) = defense();
    guard.orders.push(Order {
        ability: 23,
        target: 3,
        point: None,
    });
    world.allies.insert(guard.tag, guard);
    assert!(!already_attacking(&world, &[1], 3));
}
