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
fn only_the_exposed_miner_moves_early_on_a_covered_approach() {
    use mothman::perception::{ORACLE, ORACLE_WEAPON};
    use mothman::world::MapInfo;
    let (mut world, mut data) = fixture();
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    let map = MapInfo::decode(&raw).unwrap();
    world.tick = 8;
    world.allies.insert(
        5,
        Unit {
            tag: 5,
            kind: 18,
            x: 10.,
            y: 6.,
            health: 1000.,
            progress: 1.,
            ..Unit::default()
        },
    );
    for tag in [6, 7] {
        world.allies.insert(
            tag,
            Unit {
                tag,
                kind: MARINE,
                x: 10.,
                y: 9.,
                health: 45.,
                progress: 1.,
                ..Unit::default()
            },
        );
    }
    let gun = data.units.get_mut(&MARINE).unwrap();
    gun.air_range = 5.;
    gun.weapons[0].target_type = 3;
    data.units.insert(
        ORACLE,
        UnitType {
            movement_speed: 4.,
            ..UnitType::default()
        },
    );
    let enemy = world.enemies.get_mut(&RAIDER).unwrap();
    enemy.kind = ORACLE;
    enemy.flying = true;
    enemy.buffs.push(ORACLE_WEAPON);
    enemy.x = 4.;
    enemy.health = 160.;
    let plan = |w: &World, tick, x, y| {
        let mut before = World {
            tick,
            ..World::default()
        };
        before.enemies.insert(
            RAIDER,
            Unit {
                x,
                y,
                ..w.enemies[&RAIDER].clone()
            },
        );
        MineralSupport::line_defense().plan_with_map(
            w,
            &data,
            &[],
            &Pressure::between(&before, w),
            Some(&map),
        )
    };
    let early = plan(&world, 4, 3., 10.);
    assert_eq!(early.len(), 1);
    assert_eq!(early[0].tags, [1]);
    assert_eq!(early[0].intent, Intent::Escape);
    assert!(early[0].order.point.unwrap().0 > 10.8);
    for (tick, x, y) in [(4, 4., 10.), (4, 5., 10.), (4, 3., 11.), (0, 3., 10.)] {
        assert!(plan(&world, tick, x, y).is_empty());
    }
    world
        .allies
        .get_mut(&1)
        .unwrap()
        .orders
        .push(order(GATHER, PATCH));
    assert!(plan(&world, 4, 3., 10.).is_empty());
    world.allies.get_mut(&1).unwrap().orders.pop();
    // Inside the hall's radius but on the far side of the worker.
    let guard = world.allies.get_mut(&7).unwrap();
    (guard.x, guard.y) = (0.1, 0.1);
    assert!(plan(&world, 4, 3., 10.).is_empty());
    world.allies.get_mut(&7).unwrap().x = 45.;
    assert!(plan(&world, 4, 3., 10.).is_empty());
    world.enemies.get_mut(&RAIDER).unwrap().x = 7.;
    assert!(!plan(&world, 4, 7., 10.).is_empty());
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

#[test]
fn shield_buffer_requires_room_for_all_visible_hits_and_no_direct_target() {
    let (mut world, mut data) = fixture();
    world.allies.retain(|tag, _| *tag == 2);
    world.allies.insert(
        4,
        Unit {
            tag: 4,
            kind: 59,
            x: 16.,
            y: 10.,
            health: 1000.,
            progress: 1.,
            ..Unit::default()
        },
    );
    let worker = world.allies.get_mut(&2).unwrap();
    worker.kind = 84;
    worker.cooldown = 5.; // Only mineral escapes can be proposed.
    worker.health = 20.;
    worker.health_max = 20.;
    worker.shield = 12.;
    worker.shield_max = 20.;
    data.units.insert(84, data.units[&SCV].clone());
    let gun = &mut data.units.get_mut(&REAPER).unwrap().weapons[0];
    gun.attacks = 2;
    gun.damage = 4.;
    world.neutral.insert(
        PATCH + 1,
        Unit {
            tag: PATCH + 1,
            x: 17.,
            y: 10.,
            ..world.neutral[&PATCH].clone()
        },
    );
    world.tick = 4;
    let escapes = |w: &World, d: &UnitData| {
        let mut before = w.clone();
        before.tick = 0;
        before.allies.get_mut(&2).unwrap().shield = 20.;
        let pressure = Pressure::between(&before, w);
        MineralSupport::default()
            .plan(w, d, &[], &pressure)
            .iter()
            .any(|p| p.intent == Intent::Escape && p.tags == [2])
    };
    let buffered_escape = |w: &World, moved: bool| {
        let mut before = w.clone();
        before.tick = 0;
        let worker = before.allies.get_mut(&2).unwrap();
        worker.shield = 20.;
        if moved {
            worker.x -= 0.15;
        }
        let pressure = Pressure::between(&before, w);
        MineralSupport::default()
            .with_movement_buffer()
            .plan(w, &data, &[], &pressure)
            .iter()
            .any(|p| p.intent == Intent::Escape && p.tags == [2])
    };
    assert!(!escapes(&world, &data));
    world.allies.get_mut(&2).unwrap().shield = 8.;
    assert!(buffered_escape(&world, false));
    assert!(!buffered_escape(&world, true));
    world.allies.get_mut(&2).unwrap().shield = 0.;
    world.allies.get_mut(&2).unwrap().health = 8.;
    assert!(buffered_escape(&world, true));
    world.allies.get_mut(&2).unwrap().health = 20.;
    world.allies.get_mut(&2).unwrap().shield = 8.;
    assert!(escapes(&world, &data));
    world.allies.get_mut(&2).unwrap().shield = 12.;
    world.enemies.insert(
        50,
        Unit {
            tag: 50,
            ..world.enemies[&RAIDER].clone()
        },
    );
    assert!(escapes(&world, &data));
    world.enemies.remove(&50);
    world
        .enemies
        .get_mut(&RAIDER)
        .unwrap()
        .orders
        .push(order(ATTACK, 2));
    assert!(escapes(&world, &data));
    assert!(buffered_escape(&world, true));
    world.enemies.get_mut(&RAIDER).unwrap().orders.clear();
    world.allies.get_mut(&2).unwrap().health = 19.;
    assert!(escapes(&world, &data));
    world.allies.get_mut(&2).unwrap().health = 20.;
    data.units.get_mut(&REAPER).unwrap().weapons.clear();
    assert!(escapes(&world, &data));
}

fn screened() -> (World, UnitData) {
    let (mut world, data) = fixture();
    world.enemies.get_mut(&RAIDER).unwrap().health = 180.;
    world.allies.insert(
        4,
        Unit {
            tag: 4,
            kind: MARINE,
            x: 13.,
            y: 10.,
            health: 20.,
            progress: 1.,
            orders: vec![order(ATTACK, RAIDER)],
            ..Unit::default()
        },
    );
    (world, data)
}

#[test]
fn contact_attack_needs_live_cover_and_a_safe_immediate_swing() {
    let (mut w, data) = screened();
    let mut control = MineralSupport::default();
    let mut trial = MineralSupport::with_contact_assist(true);
    let p = Pressure::default();
    assert!(control.plan(&w, &data, &[4], &p).is_empty());
    assert!(trial.plan(&w, &data, &[], &p).is_empty());
    let shot = trial.plan(&w, &data, &[4], &p);
    assert_eq!(shot.len(), 1);
    assert_eq!(shot[0].tags, [1]);
    assert_eq!(shot[0].intent, Intent::ReadyShot);
    assert_eq!(shot[0].order, order(ATTACK, RAIDER));
    w.allies.get_mut(&4).unwrap().x = 17.;
    assert!(trial.plan(&w, &data, &[4], &p).is_empty());
    w.allies.get_mut(&4).unwrap().x = 13.;
    w.allies.get_mut(&1).unwrap().health = 30.;
    assert!(trial.plan(&w, &data, &[4], &p).is_empty());
    w.allies.get_mut(&1).unwrap().health = 40.;
    let mut before = w.clone();
    before.allies.get_mut(&1).unwrap().health += 1.;
    w.tick = 4;
    assert!(
        trial
            .plan(&w, &data, &[4], &Pressure::between(&before, &w))
            .is_empty()
    );
    w.allies.get_mut(&1).unwrap().orders.push(order(16, 0));
    assert!(trial.plan(&w, &data, &[4], &p).is_empty());
}

#[test]
fn brief_contact_releases_after_first_hit_lost_cover_or_target_movement() {
    for reason in 0..4 {
        let (mut w, data) = screened();
        let mut trial = MineralSupport::with_contact_assist(true);
        let p = Pressure::default();
        let shot = trial.plan(&w, &data, &[4], &p);
        trial.accepted(&w, ATTACK, 1, RAIDER);
        w.allies.get_mut(&1).unwrap().orders = vec![shot[0].order.clone()];
        assert!(trial.plan(&w, &data, &[4], &p).is_empty());
        match reason {
            0 => w.allies.get_mut(&1).unwrap().cooldown = 8.,
            1 => w.allies.get_mut(&4).unwrap().orders.clear(),
            2 => w.enemies.get_mut(&RAIDER).unwrap().x -= 0.3,
            _ => w.allies.get_mut(&1).unwrap().orders = vec![order(16, 0)],
        }
        let next = trial.plan(&w, &data, &[4], &p);
        if reason == 3 {
            assert!(next.is_empty());
        } else {
            assert_eq!(next.len(), 1);
            assert_eq!(next[0].tags, [1]);
            assert_eq!(next[0].order, order(GATHER, PATCH));
        }
    }
}

#[test]
fn a_short_assist_gives_the_miner_time_to_return_to_work() {
    let (mut w, data) = screened();
    let mut support = MineralSupport::with_contact_assist(true);
    let p = Pressure::default();
    let order1 = support.plan(&w, &data, &[4], &p).remove(0).order;
    support.accepted(&w, ATTACK, 1, RAIDER);
    w.allies.get_mut(&1).unwrap().orders = vec![order1];
    w.allies.get_mut(&1).unwrap().cooldown = 5.;
    let gather = support.plan(&w, &data, &[4], &p).remove(0).order;
    support.accepted(&w, GATHER, 1, PATCH);
    let miner = w.allies.get_mut(&1).unwrap();
    miner.cooldown = 0.;
    miner.orders = vec![gather];
    assert!(support.plan(&w, &data, &[4], &p).is_empty());
    w.allies.get_mut(&1).unwrap().orders = vec![order(3667, 99)];
    assert!(support.plan(&w, &data, &[4], &p).is_empty());
    w.allies.get_mut(&1).unwrap().orders = vec![order(GATHER, PATCH)];
    assert_eq!(support.plan(&w, &data, &[4], &p)[0].tags, [1]);
}

#[test]
fn line_defense_mobilizes_nearby_miners_only_against_melee_at_the_line() {
    let (mut world, mut data) = fixture();
    let mut support = MineralSupport::line_defense();
    let pressure = Pressure::default();
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
    let raider = data.units.get_mut(&REAPER).unwrap();
    raider.ground_range = 0.1;
    raider.weapons[0].range = 0.1;
    world.allies.get_mut(&2).unwrap().x = 13.;
    let orders = support.plan(&world, &data, &[], &pressure);
    assert_eq!(orders.len(), 1);
    assert_eq!(orders[0].order, order(ATTACK, RAIDER));
    assert!(orders[0].tags.len() >= 2);
    // A standing queue or a builder is never part of the worker pull.
    world.allies.get_mut(&2).unwrap().orders.push(order(16, 0));
    world.allies.get_mut(&3).unwrap().orders = vec![order(319, 0)];
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
    world.allies.get_mut(&2).unwrap().orders.pop();
    world.neutral.get_mut(&PATCH).unwrap().x = 40.;
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
}

#[test]
fn line_defenders_switch_together_then_resume_their_original_patches() {
    let (mut world, mut data) = fixture();
    let mut support = MineralSupport::line_defense();
    let raider = data.units.get_mut(&REAPER).unwrap();
    raider.ground_range = 0.1;
    raider.weapons[0].range = 0.1;
    let mut other = world.neutral[&PATCH].clone();
    other.tag = PATCH + 1;
    world.neutral.insert(other.tag, other);
    world.allies.get_mut(&2).unwrap().orders = vec![order(GATHER, PATCH + 1)];
    for tag in [1, 2, 3] {
        support.accepted(&world, ATTACK, tag, RAIDER);
        world.allies.get_mut(&tag).unwrap().orders = vec![order(ATTACK, RAIDER)];
    }
    // SC2 has cleared one order and another controller has taken the third.
    world.allies.get_mut(&1).unwrap().orders.clear();
    world.allies.get_mut(&3).unwrap().orders = vec![order(16, 0)];
    let next = 20;
    let mut enemy = world.enemies.remove(&RAIDER).unwrap();
    enemy.tag = next;
    world.enemies.insert(next, enemy);
    let pressure = Pressure::default();
    // Competing local targets require a new assignment from the group planner.
    let mut second = world.enemies[&next].clone();
    second.tag = next + 1;
    world.enemies.insert(second.tag, second);
    let contested = support.plan(&world, &data, &[], &pressure);
    assert_eq!(contested.len(), 2);
    assert!(
        contested
            .iter()
            .all(|p| p.order == order(GATHER, PATCH) || p.order == order(GATHER, PATCH + 1))
    );
    world.enemies.get_mut(&(next + 1)).unwrap().x = 90.;
    let mut switched = support.plan(&world, &data, &[], &pressure);
    assert_eq!(switched.len(), 1);
    assert_eq!(switched[0].tags, [1, 2]);
    assert_eq!(switched[0].order, order(ATTACK, next));
    // A missed proposal must not change the accepted target.
    switched = support.plan(&world, &data, &[], &pressure);
    assert_eq!(switched[0].tags, [1, 2]);
    for tag in [1, 2] {
        support.accepted(&world, ATTACK, tag, next);
        world.allies.get_mut(&tag).unwrap().orders = vec![order(ATTACK, next)];
    }
    assert!(support.plan(&world, &data, &[], &pressure).is_empty());
    world.enemies.clear();
    let returns = support.plan(&world, &data, &[], &pressure);
    assert_eq!(returns.len(), 2);
    assert_eq!(returns[0].order, order(GATHER, PATCH));
    assert_eq!(returns[1].order, order(GATHER, PATCH + 1));
}

#[test]
fn line_defense_releases_only_its_own_orders_after_contact() {
    let (mut world, mut data) = fixture();
    let mut support = MineralSupport::line_defense();
    let raider = data.units.get_mut(&REAPER).unwrap();
    raider.ground_range = 0.1;
    raider.weapons[0].range = 0.1;
    let orders = support.plan(&world, &data, &[], &Pressure::default());
    for &tag in &orders[0].tags {
        support.accepted(&world, ATTACK, tag, RAIDER);
        world.allies.get_mut(&tag).unwrap().orders = vec![order(ATTACK, RAIDER)];
    }
    world.allies.get_mut(&1).unwrap().orders = vec![order(16, 0)];
    world.enemies.clear();
    let release = support.plan(&world, &data, &[], &Pressure::default());
    assert_eq!(release.len(), 1);
    assert_eq!(release[0].tags, [2]);
    assert_eq!(release[0].order, order(GATHER, PATCH));
}

#[test]
fn a_hit_during_reload_allows_only_our_active_defender_to_mineral_walk() {
    let (mut world, mut data) = fixture();
    world.allies.insert(
        20,
        Unit {
            tag: 20,
            kind: 18,
            x: 14.,
            y: 10.,
            health: 1500.,
            progress: 1.,
            ..Unit::default()
        },
    );
    let melee = data.units.get_mut(&REAPER).unwrap();
    melee.ground_range = 0.1;
    melee.weapons[0].range = 0.1;
    let mut support = MineralSupport::line_defense();
    let group = support.plan(&world, &data, &[], &Pressure::default());
    assert_eq!(group[0].tags, [1, 2]);
    for tag in [1, 2] {
        support.accepted(&world, ATTACK, tag, RAIDER);
        world.allies.get_mut(&tag).unwrap().orders = vec![order(ATTACK, RAIDER)];
    }
    let previous = world.clone();
    world.tick += 4;
    world.allies.get_mut(&1).unwrap().health -= 5.;
    let pressure = Pressure::between(&previous, &world);
    let for_defender = |plans: &[mothman::defense::Proposal]| {
        plans
            .iter()
            .find(|p| p.tags.contains(&1))
            .map(|p| (p.intent, p.order.clone()))
    };
    // No interruption before firing, or without evidence of damage.
    assert_eq!(
        for_defender(&support.plan(&world, &data, &[], &pressure)),
        None
    );
    world.allies.get_mut(&1).unwrap().cooldown = 18.;
    assert_eq!(
        for_defender(&support.plan(&world, &data, &[], &Pressure::default())),
        None
    );
    let mut unsafe_line = world.clone();
    unsafe_line.enemies.insert(
        99,
        Unit {
            tag: 99,
            x: 12.,
            y: 11.,
            ..world.enemies[&RAIDER].clone()
        },
    );
    assert_eq!(
        for_defender(&support.plan(&unsafe_line, &data, &[], &pressure)),
        None
    );
    // A proposed but unacknowledged escape must leave the assignment intact.
    for _ in 0..2 {
        let plans = support.plan(&world, &data, &[], &pressure);
        assert_eq!(
            for_defender(&plans),
            Some((Intent::Escape, order(GATHER, PATCH)))
        );
        assert!(!plans.iter().any(|p| p.tags.contains(&2)));
    }
    // Another controller's queued work takes priority.
    world.allies.get_mut(&1).unwrap().orders.push(order(16, 0));
    assert_eq!(
        for_defender(&support.plan(&world, &data, &[], &pressure)),
        None
    );
    world.allies.get_mut(&1).unwrap().orders.pop();
    assert_eq!(
        for_defender(&support.plan(&world, &data, &[], &pressure)),
        None
    );
}

#[test]
fn approach_can_finish_a_reload_without_issuing_a_premature_melee_attack() {
    let (mut world, mut data) = fixture();
    let mut support = MineralSupport::line_defense();
    let enemy = data.units.get_mut(&REAPER).unwrap();
    enemy.ground_range = 0.1;
    enemy.weapons[0].range = 0.1;
    world.allies.remove(&3);
    // At 3.15 tiles per normal second this worker walks the 2.05 tile
    // gap in just over 10 loops. A longer reload should keep it mining.
    world.allies.get_mut(&2).unwrap().x = 12.9;
    for cooldown in [11., 10.] {
        world.allies.get_mut(&2).unwrap().cooldown = cooldown;
        let plans = support.plan(&world, &data, &[], &Pressure::default());
        if cooldown > 10. {
            assert!(plans.is_empty());
        } else {
            assert_eq!(plans.len(), 1);
            assert_eq!(plans[0].tags, [1, 2]);
            assert_eq!(plans[0].intent, Intent::Routine);
        }
    }
    world.allies.get_mut(&2).unwrap().x = 10.8;
    assert!(
        support
            .plan(&world, &data, &[], &Pressure::default())
            .is_empty()
    );
}

#[test]
fn blocked_defenders_strike_a_reachable_raider_and_keep_their_patch() {
    let (mut world, mut data) = fixture();
    let foe = data.units.get_mut(&REAPER).unwrap();
    foe.ground_range = 0.1;
    foe.weapons[0].range = 0.1;
    // Relative positions in the Acropolis roadlings-nw capture at loop
    // 532, translated to this fixture. A second adjacent raider and a
    // distant wounded one exercise target choice separately.
    world.allies.retain(|&tag, _| tag == 1);
    let w = &world.allies[&1];
    let current = world.enemies.get_mut(&RAIDER).unwrap();
    current.x = w.x + 1.5769;
    current.y = w.y - 0.2297;
    for (tag, dx, dy, health) in [
        (21, -0.65, 0.45, 9.),
        (22, 0.5466, -0.4185, 6.),
        (23, 0., 1.2, 1.),
    ] {
        let mut enemy = world.enemies[&RAIDER].clone();
        enemy.tag = tag;
        enemy.x = w.x + dx;
        enemy.y = w.y + dy;
        enemy.health = health;
        world.enemies.insert(tag, enemy);
    }
    let mut support = MineralSupport::line_defense();
    support.accepted(&world, ATTACK, 1, RAIDER);
    world.allies.get_mut(&1).unwrap().orders = vec![order(ATTACK, RAIDER)];
    let plan = |s: &mut MineralSupport, w: &World| s.plan(w, &data, &[], &Pressure::default());

    // Preserve a wounded target against healthier alternatives. The
    // equally weak target must still be within reach to qualify.
    world.enemies.get_mut(&RAIDER).unwrap().health = 5.;
    assert!(plan(&mut support, &world).is_empty());
    world.enemies.get_mut(&RAIDER).unwrap().health = 6.;
    // Retry an unacknowledged proposal. Prefer the weaker adjacent enemy,
    // leaving the still weaker but distant one alone.
    for _ in 0..2 {
        let actions = plan(&mut support, &world);
        assert_eq!(actions.len(), 1);
        assert_eq!(actions[0].tags, [1]);
        assert_eq!(actions[0].order, order(ATTACK, 22));
    }
    world.allies.get_mut(&1).unwrap().cooldown = 0.5;
    assert!(plan(&mut support, &world).is_empty());
    world.allies.get_mut(&1).unwrap().cooldown = 0.;
    support.accepted(&world, ATTACK, 1, 22);
    world.allies.get_mut(&1).unwrap().orders = vec![order(ATTACK, 22)];
    world.enemies.get_mut(&21).unwrap().health = 2.;
    assert!(plan(&mut support, &world).is_empty());
    world.enemies.clear();
    assert_eq!(plan(&mut support, &world)[0].order, order(GATHER, PATCH));
}

#[test]
fn a_second_order_ends_ownership_even_when_a_redirect_is_available() {
    let (mut world, mut data) = fixture();
    let foe = data.units.get_mut(&REAPER).unwrap();
    foe.ground_range = 0.1;
    foe.weapons[0].range = 0.1;
    world.allies.retain(|&tag, _| tag == 1);
    let mut other = world.enemies[&RAIDER].clone();
    other.tag = 21;
    world.enemies.insert(21, other);
    world.enemies.get_mut(&RAIDER).unwrap().x = 8.;
    let mut support = MineralSupport::line_defense();
    support.accepted(&world, ATTACK, 1, RAIDER);
    world.allies.get_mut(&1).unwrap().orders = vec![order(ATTACK, RAIDER), order(GATHER, PATCH)];
    for _ in 0..2 {
        assert!(
            support
                .plan(&world, &data, &[], &Pressure::default())
                .is_empty()
        );
        world.allies.get_mut(&1).unwrap().orders.truncate(1);
    }
}

// Ultralove PvZ, loop 25200. Use the observed weapon data, positions
// and remaining life. Give all seven available miners one local patch.
#[test]
fn count_covering_fire_even_when_the_support_is_not_a_worker_target() {
    let mut world = World::default();
    let mut data = UnitData::default();
    for (kind, range, damage, speed, armor, movement_speed) in [
        (84, 0.2, 5., 1.5, 0., 2.8125),
        (107, 5., 12., 0.82495, 0., 2.25),
        (109, 1., 35., 0.86011, 2., 2.953125),
    ] {
        data.units.insert(
            kind,
            UnitType {
                ground_range: range,
                movement_speed,
                armor,
                weapons: vec![Weapon {
                    target_type: 1,
                    damage,
                    attacks: 1,
                    range,
                    speed,
                    ..Weapon::default()
                }],
                ..UnitType::default()
            },
        );
    }
    world.neutral.insert(
        PATCH,
        Unit {
            tag: PATCH,
            x: 146.,
            y: 83.,
            mineral_contents: 500,
            ..Unit::default()
        },
    );
    for (tag, x, y) in [
        (1, 145.07, 82.63),
        (2, 145.23, 80.72),
        (3, 146.31, 83.64),
        (4, 145.92, 80.51),
        (5, 147.65, 82.66),
        (6, 148.51, 77.93),
        (7, 150.50, 79.04),
    ] {
        world.allies.insert(
            tag,
            Unit {
                tag,
                x,
                y,
                kind: 84,
                radius: 0.375,
                health: 20.,
                shield: 20.,
                progress: 1.,
                orders: vec![order(GATHER, PATCH)],
                ..Unit::default()
            },
        );
    }
    let attacker = |tag, kind, x, y, health| Unit {
        tag,
        kind,
        x,
        y,
        health,
        radius: if kind == 109 { 1. } else { 0.625 },
        progress: 1.,
        ..Unit::default()
    };
    world
        .enemies
        .insert(RAIDER, attacker(RAIDER, 109, 142.73, 82.68, 92.73));
    let pull = |world: &World| {
        MineralSupport::line_defense()
            .plan(world, &data, &[], &Pressure::default())
            .into_iter()
            .filter(|p| p.order.ability == ATTACK)
            .flat_map(|p| p.tags)
            .count()
    };
    // At full health, beating the attacker on aggregate endurance
    // requires more Probes than can fit around it. Give those same
    // workers a wider target and check that they can still be called.
    let mut crowded = world.clone();
    crowded.enemies.get_mut(&RAIDER).unwrap().health = 500.;
    for tag in 20..36 {
        let mut miner = crowded.allies[&1].clone();
        miner.tag = tag;
        miner.x += 1. + (tag % 4) as f32;
        miner.y += 1. + (tag / 4 - 5) as f32;
        crowded.allies.insert(tag, miner);
    }
    assert_eq!(pull(&crowded), 0);
    crowded.enemies.get_mut(&RAIDER).unwrap().radius = 2.5;
    assert!(pull(&crowded) > 7);

    assert_eq!(pull(&world), 7);
    world
        .enemies
        .insert(12, attacker(12, 107, 139.38, 85.71, 89.08));
    assert_eq!(pull(&world), 0);
    world.dead_units.push(12);
    assert_eq!(pull(&world), 7);
    world.dead_units.clear();
    world.enemies.get_mut(&12).unwrap().x = 95.;
    assert_eq!(pull(&world), 7);
    world.enemies.get_mut(&12).unwrap().x = 139.38;
    for (tag, x, y, hp) in [
        (13, 141.29, 83.98, 121.63),
        (14, 139.08, 84.21, 286.06),
        (15, 140., 87.15, 124.36),
    ] {
        world.enemies.insert(tag, attacker(tag, 109, x, y, hp));
    }
    assert_eq!(pull(&world), 0);
}

#[test]
fn recall_needs_an_overrun_line_and_a_safe_receiver_with_work() {
    use mothman::defense::recall_miners;
    let (mut world, mut data) = fixture();
    let probe = data.units.remove(&SCV).unwrap();
    data.units.insert(84, probe);
    for u in world.allies.values_mut() {
        u.kind = 84;
    }
    world.allies.insert(
        4,
        Unit {
            tag: 4,
            ..world.allies[&1].clone()
        },
    );
    for (tag, x) in [(5, 10.), (6, 40.), (7, 70.)] {
        world.allies.insert(
            tag,
            Unit {
                tag,
                kind: 59,
                x,
                y: 10.,
                progress: 1.,
                health: 500.,
                energy: 50.,
                radius: 2.5,
                ..Default::default()
            },
        );
    }
    data.units.insert(
        109,
        UnitType {
            movement_speed: 3.,
            ground_range: 1.,
            weapons: vec![Weapon {
                target_type: 1,
                damage: 35.,
                attacks: 1,
                range: 1.,
                speed: 1.,
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    world.enemies.insert(
        RAIDER,
        Unit {
            tag: RAIDER,
            kind: 109,
            health: 500.,
            radius: 1.,
            x: 5.,
            y: 10.,
            progress: 1.,
            ..Default::default()
        },
    );
    let plan = |w: &World| recall_miners(w, &data, || vec![(5, 16), (6, 4), (7, 9)]);
    assert_eq!(plan(&world), None);
    world.enemies.insert(
        12,
        Unit {
            tag: 12,
            y: 11.,
            ..world.enemies[&RAIDER].clone()
        },
    );
    let rescue = plan(&world).unwrap();
    assert_eq!(rescue.order.ability, 3757);
    assert!(rescue.order.point.is_some());
    assert_eq!(rescue.tags, [7]);
    assert_eq!(recall_miners(&world, &data, || vec![(6, 0), (7, 3)]), None);
    world.allies.get_mut(&7).unwrap().energy = 49.;
    assert_eq!(plan(&world).unwrap().tags, [6]);
    world.enemies.insert(
        13,
        Unit {
            tag: 13,
            x: 43.,
            ..world.enemies[&RAIDER].clone()
        },
    );
    assert_eq!(plan(&world), None);
    world.dead_units.push(13);
    world.allies.get_mut(&4).unwrap().orders.push(order(16, 0));
    assert_eq!(plan(&world), None);
}
