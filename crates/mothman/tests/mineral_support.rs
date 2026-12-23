use mothman::arbitration::Intent;
use mothman::defense::MineralSupport;
use mothman::engagement::Pressure;
use mothman::world::{Order, Unit, UnitData, UnitType, Weapon, World};

const SCV: u32 = 45;
const MARINE: u32 = 48;
const REAPER: u32 = 49;
const RAIDER: u64 = 10;
const PATCH: u64 = 11;
const ATTACK: u32 = 23;
const GATHER: u32 = 3666;

fn order(ability: u32, target: u64) -> Order {
    Order {
        ability,
        target,
        point: None,
    }
}

fn fixture() -> (World, UnitData) {
    let mut world = World::default();
    for (tag, x) in [(1, 10.8), (2, 11.3), (3, 12.5)] {
        world.allies.insert(
            tag,
            Unit {
                tag,
                kind: SCV,
                x,
                y: 10.,
                radius: 0.375,
                health: 45.,
                progress: 1.,
                orders: vec![order(GATHER, PATCH)],
                ..Unit::default()
            },
        );
    }
    world.enemies.insert(
        RAIDER,
        Unit {
            tag: RAIDER,
            kind: REAPER,
            x: 10.,
            y: 10.,
            radius: 0.375,
            health: 9.,
            progress: 1.,
            ..Unit::default()
        },
    );
    world.neutral.insert(
        PATCH,
        Unit {
            tag: PATCH,
            x: 12.,
            y: 11.,
            mineral_contents: 100,
            ..Unit::default()
        },
    );
    let mut data = UnitData::default();
    for (kind, range, damage) in [(SCV, 0.1, 5.), (MARINE, 5., 50.), (REAPER, 5., 30.)] {
        data.units.insert(
            kind,
            UnitType {
                ground_range: range,
                movement_speed: 3.15,
                weapons: vec![Weapon {
                    target_type: 1,
                    damage,
                    attacks: 1,
                    range,
                    speed: 1.,
                    ..Weapon::default()
                }],
                ..UnitType::default()
            },
        );
    }
    (world, data)
}

#[test]
fn recruits_the_minimum_sufficient_group_including_short_approach() {
    let (mut world, data) = fixture();
    let mut support = MineralSupport::default();
    let pressure = Pressure::default();
    let proposals = support.plan(&world, &data, &[], &pressure);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].tags, [1, 2]);
    assert_eq!(proposals[0].intent, Intent::Routine);
    assert_eq!(proposals[0].order, order(ATTACK, RAIDER));

    world.allies.get_mut(&2).unwrap().x = 10.8;
    assert_eq!(
        support.plan(&world, &data, &[], &pressure)[0].intent,
        Intent::ReadyShot
    );
    world.allies.get_mut(&2).unwrap().x = 12.5;
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());

    world.allies.insert(
        4,
        Unit {
            tag: 4,
            kind: MARINE,
            x: 12.,
            y: 10.,
            health: 45.,
            progress: 1.,
            ..Unit::default()
        },
    );
    world.allies.get_mut(&2).unwrap().x = 11.3;
    assert!(support.plan(&world, &data, &[4], &pressure).is_empty());
}

#[test]
fn preserves_a_queued_miner_and_prioritizes_mineral_escape() {
    let (mut world, data) = fixture();
    let mut support = MineralSupport::default();
    let miner = world.allies.get_mut(&2).unwrap();
    miner.orders.push(order(16, 0));
    assert!(
        support
            .plan(&world, &data, &[], &Pressure::default())
            .is_empty()
    );
    world.allies.get_mut(&2).unwrap().orders.pop();

    world.allies.insert(
        4,
        Unit {
            tag: 4,
            kind: 18,
            x: 16.,
            y: 10.,
            health: 1000.,
            progress: 1.,
            ..Unit::default()
        },
    );
    let safe_patch = PATCH + 1;
    world.neutral.insert(
        safe_patch,
        Unit {
            tag: safe_patch,
            x: 17.,
            y: 10.,
            ..world.neutral[&PATCH].clone()
        },
    );
    let mut before = world.clone();
    world.tick += 4;
    world.allies.get_mut(&2).unwrap().health -= 1.;
    let pressure = Pressure::between(&before, &world);
    let proposals = support.plan(&world, &data, &[], &pressure);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].tags, [2]);
    assert_eq!(proposals[0].intent, Intent::Escape);
    assert_eq!(proposals[0].order, order(GATHER, safe_patch));

    support.accepted(&world, GATHER, 2, safe_patch);
    before = world.clone();
    world.tick += 4;
    world.allies.get_mut(&2).unwrap().orders = vec![order(GATHER, safe_patch)];
    world.allies.get_mut(&2).unwrap().health -= 1.;
    let pressure = Pressure::between(&before, &world);
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
}

#[test]
fn recalls_only_acknowledged_attackers_when_the_target_leaves_reach() {
    let (mut world, data) = fixture();
    let mut support = MineralSupport::default();
    let pressure = Pressure::default();
    assert_eq!(support.plan(&world, &data, &[], &pressure)[0].tags, [1, 2]);
    support.accepted(&world, ATTACK, 1, RAIDER);
    for tag in [1, 2] {
        world.allies.get_mut(&tag).unwrap().orders = vec![order(ATTACK, RAIDER)];
    }
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
    world.enemies.get_mut(&RAIDER).unwrap().x = 8.;
    let proposals = support.plan(&world, &data, &[], &pressure);
    assert_eq!(proposals.len(), 1);
    assert_eq!(proposals[0].tags, [1]);
    assert_eq!(proposals[0].intent, Intent::Routine);
    assert_eq!(proposals[0].order, order(GATHER, PATCH));
    support.accepted(&world, GATHER, 1, PATCH);
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
}

#[test]
fn forgets_owned_assignment_when_the_current_order_changes() {
    let (mut world, data) = fixture();
    let mut support = MineralSupport::default();
    let pressure = Pressure::default();
    for changed_orders in [
        vec![order(ATTACK, RAIDER), order(16, 0)],
        vec![order(ATTACK, RAIDER + 1)],
        vec![order(16, 0)],
    ] {
        world.allies.get_mut(&1).unwrap().orders = vec![order(GATHER, PATCH)];
        support.accepted(&world, ATTACK, 1, RAIDER);
        world.enemies.get_mut(&RAIDER).unwrap().x = 8.;
        world.allies.get_mut(&1).unwrap().orders = changed_orders;
        assert!(support.plan(&world, &data, &[], &pressure).is_empty());
        world.allies.get_mut(&1).unwrap().orders = vec![order(ATTACK, RAIDER)];
        assert!(support.plan(&world, &data, &[], &pressure).is_empty());
    }
}
