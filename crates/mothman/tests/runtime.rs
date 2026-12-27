use mothman::actions::{Action, ActionCodecError, Target, encode_request};
use mothman::arbitration::Intent;
use mothman::runtime::{FrameInput, Group, Runtime, RuntimeError};
use mothman::scheduler::{Candidate, Caps, ScheduleError};
use mothman::world::{MapInfo, Order, Unit, UnitData, UnitType, World};
use std::num::NonZeroU32;

fn map() -> MapInfo {
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    MapInfo::decode(&raw).unwrap()
}

fn fights(count: u32) -> (World, UnitData, Vec<Group>) {
    let mut world = World {
        tick: 1,
        ..World::default()
    };
    let mut data = UnitData::default();
    data.units.insert(
        311,
        UnitType {
            ground_range: 4.0,
            movement_speed: 3.5,
            ..UnitType::default()
        },
    );
    data.units.insert(
        49,
        UnitType {
            ground_range: 5.0,
            ..UnitType::default()
        },
    );
    data.units.insert(
        1910,
        UnitType {
            structure: true,
            ..UnitType::default()
        },
    );
    let mut groups = Vec::new();
    for id in 1..=count {
        let tag = u64::from(id);
        let y = (id * 3 - 1) as f32;
        world.allies.insert(
            tag,
            Unit {
                tag,
                kind: 311,
                x: 8.0,
                y,
                radius: 0.5,
                health: 70.0,
                shield: 30.0,
                shield_max: 70.0,
                ..Unit::default()
            },
        );
        world.enemies.insert(
            tag + 100,
            Unit {
                tag: tag + 100,
                kind: 49,
                x: 4.0,
                y,
                radius: 0.375,
                health: 60.0,
                ..Unit::default()
            },
        );
        groups.push(Group {
            id,
            value: u64::from(id),
            tags: vec![tag],
        });
    }
    (world, data, groups)
}

fn runtime(burst_events: u32) -> Runtime {
    Runtime::new(Caps {
        apm: 100.0,
        epm: 100.0,
        burst_apm: f64::from(burst_events) * 12.0,
    })
    .unwrap()
}

fn candidate(source: u32, intent: Intent, tags: &[u64]) -> Candidate {
    Candidate {
        source,
        intent,
        ability: 16,
        target: Target::Point { x: 1.0, y: 4.0 },
        tags: tags.into(),
        value: 100,
        events: NonZeroU32::MIN,
    }
}

fn reply(id: u8, results: &[u8]) -> Vec<u8> {
    // SC2 Response.action with repeated (unpacked) ActionResult, followed by Response.id.
    let mut bytes = vec![0x5a, (2 * results.len()) as u8];
    bytes.extend(results.iter().flat_map(|code| [8, *code]));
    bytes.extend([0x88, 6, id]);
    bytes
}

#[test]
fn runs_three_four_and_five_simultaneous_fights_through_the_actual_planner() {
    let map = map();
    for count in [3, 4, 5] {
        let (world, data, groups) = fights(count);
        for funded in [count, count - 1] {
            let mut runtime = runtime(funded);
            let batch = runtime
                .step(FrameInput {
                    world: &world,
                    data: &data,
                    map: &map,
                    groups: &groups,
                    external: &[],
                    camera: None,
                    request_id: 1,
                })
                .unwrap();
            assert_eq!(batch.actions().len(), funded as usize);
            for (idx, id) in (count - funded + 1..=count).rev().enumerate() {
                let tag = u64::from(id);
                assert_eq!(
                    batch.actions()[idx],
                    Action::UnitCommand {
                        ability: 23,
                        target: Target::Unit(100 + tag),
                        tags: vec![tag],
                        queue: false,
                    }
                );
                assert_eq!(batch.origins()[idx].unwrap().source, id);
                assert!(runtime.last_primary(tag).is_none());
                assert!(world.allies[&tag].orders.is_empty());
            }
            assert!(encode_request(batch.actions(), Some(1)).is_ok());
        }
    }
}

#[test]
fn relief_yields_to_shots_escapes_and_moves_toward_its_own_front() {
    let (mut world, data, mut groups) = fights(1);
    groups[0].value = 2;
    let terrain = map();
    let mut route = candidate(1, Intent::Reinforce, &[1]);
    route.ability = 23;
    route.value = 1;
    route.target = Target::Point { x: 14., y: 2. };
    let act = |world: &World, external: &[Candidate]| {
        let batch = runtime(1)
            .step(FrameInput {
                world,
                data: &data,
                map: &terrain,
                groups: &groups,
                external,
                camera: None,
                request_id: 1,
            })
            .unwrap();
        assert_eq!(batch.actions().len(), 1);
        match batch.actions()[0] {
            Action::UnitCommand { target, .. } => target,
            _ => panic!("missing defender order"),
        }
    };
    assert_eq!(act(&world, std::slice::from_ref(&route)), Target::Unit(101));
    world.enemies.clear();
    let mut step = candidate(1, Intent::Routine, &[1]);
    let test = |step: &Candidate| act(&world, &[step.clone(), route.clone()]);
    assert_eq!(test(&step), route.target);
    step.intent = Intent::Escape;
    assert_eq!(test(&step), step.target);
    step.intent = Intent::Routine;
    step.target = Target::Point { x: 9., y: 2. };
    assert_eq!(test(&step), step.target);
    assert!(Intent::Reinforce.metered());
    assert!(Intent::Reinforce.protects_recovery());
}

#[test]
fn worker_orders_cannot_take_another_sources_guard_and_recovery_filters_mixed_groups() {
    let map = map();
    let (mut world, data, groups) = fights(3);
    let guard = world.allies.get_mut(&1).unwrap();
    guard.cooldown = 20.0;
    guard.orders = vec![Order {
        ability: 16,
        target: 0,
        point: Some((10.0, guard.y)),
    }];
    world.allies.insert(
        20,
        Unit {
            tag: 20,
            kind: 84,
            health: 20.0,
            ..Unit::default()
        },
    );
    world.allies.insert(
        21,
        Unit {
            tag: 21,
            kind: 84,
            health: 20.0,
            ..Unit::default()
        },
    );
    world.allies.insert(
        22,
        Unit {
            tag: 22,
            kind: 1910,
            x: 15.0,
            y: 2.0,
            health: 150.0,
            energy: 10.0,
            progress: 1.0,
            powered: true,
            ..Unit::default()
        },
    );
    let mut runtime = runtime(10);
    let external = [
        candidate(99, Intent::Routine, &[1, 2, 20, 20, 100, 101]),
        candidate(1, Intent::Routine, &[1, 21]),
    ];
    let batch = runtime
        .step(FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: None,
            request_id: 1,
        })
        .unwrap();
    let tags: Vec<_> = batch
        .actions()
        .iter()
        .filter_map(|action| match action {
            Action::UnitCommand { tags, .. } => Some(tags.as_slice()),
            Action::CameraMove { .. } => None,
        })
        .collect();
    assert_eq!(tags, [vec![20], vec![21], vec![3], vec![2]]);
    assert_eq!(
        batch
            .origins()
            .iter()
            .flatten()
            .map(|o| o.source)
            .collect::<Vec<_>>(),
        [99, 1, 3, 2]
    );
}

#[test]
fn commits_only_accepted_primary_slots_and_does_not_replace_observation() {
    let map = map();
    let (mut world, data, groups) = fights(3);
    let mut runtime = runtime(10);
    let external = [candidate(1, Intent::Queue, &[1])];
    let batch = runtime
        .step(FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: Some((4.0, 6.0, 0.0)),
            request_id: 7,
        })
        .unwrap();
    assert_eq!(batch.actions().len(), 5);
    assert!(runtime.last_primary(1).is_none());
    assert!(matches!(
        runtime.acknowledge(&reply(8, &[1, 1, 1, 1, 1])),
        Err(RuntimeError::Acknowledgement(
            ActionCodecError::RequestId { .. }
        ))
    ));
    assert!(matches!(
        runtime.acknowledge(&reply(7, &[1, 1, 1, 1])),
        Err(RuntimeError::Acknowledgement(
            ActionCodecError::ResultCount { .. }
        ))
    ));
    assert!(runtime.last_primary(1).is_none());
    // Camera, guards 3/2/1, and a queued waypoint for guard 1 respectively.
    runtime.acknowledge(&reply(7, &[1, 1, 3, 1, 1])).unwrap();
    assert_eq!(runtime.last_primary(1).unwrap().target, Target::Unit(101));
    assert_eq!(runtime.last_primary(3).unwrap().source, 3);
    assert!(runtime.last_primary(2).is_none());
    assert!(world.allies[&1].orders.is_empty());
    assert!(matches!(
        runtime.acknowledge(&reply(7, &[1, 1, 3, 1, 1])),
        Err(RuntimeError::NoPendingRequest)
    ));

    let previous = *runtime.last_primary(1).unwrap();
    world.tick += 112;
    world.enemies.clear();
    let external = [
        candidate(1, Intent::Escape, &[1]),
        candidate(1, Intent::Queue, &[1]),
    ];
    runtime
        .step(FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: None,
            request_id: 8,
        })
        .unwrap();
    runtime.acknowledge(&reply(8, &[3, 1])).unwrap();
    assert_eq!(runtime.last_primary(1), Some(&previous));
}

#[test]
fn ownership_tick_pending_and_dead_unit_guards_leave_valid_work_retryable() {
    let map = map();
    let (mut world, data, mut groups) = fights(3);
    let mut runtime = runtime(10);
    groups[1].tags.push(1);
    let step = |runtime: &mut Runtime, world: &World, groups: &[Group], id| {
        runtime.step(FrameInput {
            world,
            data: &data,
            map: &map,
            groups,
            external: &[],
            camera: None,
            request_id: id,
        })
    };
    assert!(matches!(
        step(&mut runtime, &world, &groups, 1),
        Err(RuntimeError::OverlappingGroups { tag: 1, .. })
    ));
    groups[1].tags.pop();
    groups[1].id = 1;
    assert!(matches!(
        step(&mut runtime, &world, &groups, 1),
        Err(RuntimeError::DuplicateGroup(1))
    ));
    groups[1].id = 2;
    assert_eq!(
        step(&mut runtime, &world, &groups, 1)
            .unwrap()
            .actions()
            .len(),
        3
    );
    assert!(matches!(
        step(&mut runtime, &world, &groups, 2),
        Err(RuntimeError::AwaitingAcknowledgement(1))
    ));
    assert_eq!(runtime.abandon_pending(), Some(1));
    assert!(matches!(
        step(&mut runtime, &world, &groups, 1),
        Err(RuntimeError::NonIncreasingRequestId { .. })
    ));
    assert!(matches!(
        step(&mut runtime, &world, &groups, 2),
        Err(RuntimeError::Schedule(
            ScheduleError::NonIncreasingTick { .. }
        ))
    ));
    world.tick += 1;
    assert_eq!(
        step(&mut runtime, &world, &groups, 2)
            .unwrap()
            .actions()
            .len(),
        3
    );
    assert!(matches!(
        runtime.acknowledge(&reply(1, &[1, 1, 1])),
        Err(RuntimeError::Acknowledgement(
            ActionCodecError::RequestId { .. }
        ))
    ));
    runtime.acknowledge(&reply(2, &[1, 1, 1])).unwrap();
    assert!(runtime.last_primary(1).is_some());
    world.tick += 1;
    world.dead_units.push(1);
    assert_eq!(
        step(&mut runtime, &world, &groups, 3)
            .unwrap()
            .actions()
            .len(),
        2
    );
    assert!(runtime.last_primary(1).is_none());
}

#[test]
#[ignore = "requires MOTHMAN_TIMELINE with saved SC2 captures"]
fn runtime_consumes_real_observation_loops() {
    use std::{env, fs, path::Path};

    let timeline = env::var("MOTHMAN_TIMELINE").unwrap();
    let fixture: serde_json::Value = serde_json::from_slice(&fs::read(timeline).unwrap()).unwrap();
    let game = &fixture["games"][0];
    let root = Path::new(game["path"].as_str().unwrap());
    let data = UnitData::decode(&fs::read(root.join("data.pb")).unwrap()).unwrap();
    let map = MapInfo::decode(&fs::read(root.join("info.pb")).unwrap()).unwrap();
    let owner = game["side"].as_u64().unwrap() as u32;
    let start = game["start"].as_u64().unwrap();
    let mut runtime = runtime(75);
    let mut count = 0;
    for (index, tick) in game["ticks"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_u64())
        .filter(|&tick| (start..start + 160).contains(&tick))
        .enumerate()
    {
        let world =
            World::decode(&fs::read(root.join(format!("{tick}.pb"))).unwrap(), owner).unwrap();
        let group = Group {
            id: 1,
            value: 1,
            tags: world
                .allies
                .values()
                .filter(|u| matches!(u.kind, 74 | 83 | 311))
                .map(|u| u.tag)
                .collect(),
        };
        let id = index as u8 + 1;
        let input = || FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: std::slice::from_ref(&group),
            external: &[],
            camera: None,
            request_id: u32::from(id),
        };
        let batch = runtime.step(input()).unwrap();
        if !batch.actions().is_empty() {
            assert!(encode_request(batch.actions(), Some(u32::from(id))).is_ok());
            let ack = reply(id, &vec![1; batch.actions().len()]);
            runtime.acknowledge(&ack).unwrap();
            count += batch.actions().len();
        }
        let mut duplicate = input();
        duplicate.request_id += 100;
        assert!(matches!(
            runtime.step(duplicate),
            Err(RuntimeError::Schedule(
                ScheduleError::NonIncreasingTick { .. }
            ))
        ));
    }
    assert!(count > 0);
}

fn losing_skirmishes() -> (World, UnitData, Vec<Group>) {
    let (world, mut data, groups) = fights(2);
    for &(id, damage) in &[(311, 4.), (49, 16.)] {
        let kind = data.units.get_mut(&id).unwrap();
        kind.movement_speed = 3.;
        kind.weapons.push(mothman::world::Weapon {
            target_type: 1,
            attacks: 1,
            damage,
            speed: 1.,
            range: kind.ground_range,
            ..Default::default()
        });
    }
    (world, data, groups)
}

#[test]
fn break_chase_requires_a_visible_unshared_target_and_no_queued_order() {
    let (mut world, data, mut groups) = losing_skirmishes();
    let attack = Order {
        ability: 23,
        target: 101,
        point: None,
    };
    let moved = |world: &World, groups: &[Group]| {
        let mut rt = runtime(10);
        let map = map();
        let batch = rt
            .step_with_directives(
                FrameInput {
                    world,
                    data: &data,
                    map: &map,
                    groups,
                    external: &[],
                    camera: None,
                    request_id: 1,
                },
                &[(1, mothman::defense::Directive::BreakChase)],
            )
            .unwrap();
        batch.actions().iter().any(|action| {
            if let Action::UnitCommand {
                ability: 16,
                tags,
                target: Target::Point { x, y },
                ..
            } = action
                && tags.contains(&1)
            {
                let actor = &world.allies[&1];
                // Three distance units per game second, eight loops of
                // reload and half the travel allowance left for return.
                assert!(((actor.x - x).hypot(actor.y - y) - 0.75).abs() < 0.001);
                return true;
            }
            false
        })
    };
    let actor = world.allies.get_mut(&1).unwrap();
    actor.cooldown = 8.;
    assert!(!moved(&world, &groups));
    world.allies.get_mut(&1).unwrap().orders = vec![attack.clone()];
    assert!(moved(&world, &groups));
    world.allies.get_mut(&1).unwrap().orders.push(Order {
        ability: 16,
        point: Some((3., 5.)),
        target: 0,
    });
    assert!(!moved(&world, &groups));
    world.allies.get_mut(&1).unwrap().orders[0].target = 999;
    world.allies.get_mut(&1).unwrap().orders.pop();
    assert!(!moved(&world, &groups));
    world.allies.get_mut(&1).unwrap().orders[0] = attack.clone();
    groups.truncate(1);
    groups[0].tags.push(2);
    world.allies.get_mut(&2).unwrap().orders.push(attack);
    world.allies.get_mut(&2).unwrap().cooldown = 10.;
    assert!(!moved(&world, &groups));
    world.allies.get_mut(&2).unwrap().orders.clear();
    assert!(moved(&world, &groups));
}

#[test]
fn yielding_separates_two_fronts_and_keeps_passive_buildings_out_of_the_exchange() {
    let (mut world, mut data, mut groups) = losing_skirmishes();
    groups.truncate(1);
    groups[0].tags.push(2);
    for ally in world.allies.values_mut() {
        ally.cooldown = 18.;
    }
    world.allies.get_mut(&2).unwrap().y = 14.;
    world.enemies.get_mut(&102).unwrap().y = 14.;
    data.units.insert(
        59,
        UnitType {
            structure: true,
            ..Default::default()
        },
    );
    data.units.insert(
        24,
        UnitType {
            structure: true,
            ..Default::default()
        },
    );
    world.enemies.insert(
        103,
        Unit {
            tag: 103,
            kind: 59,
            x: 8.,
            y: 5.,
            health: 1000.,
            radius: 2.,
            ..Default::default()
        },
    );
    let movers = |world: &World| {
        let mut rt = runtime(10);
        let map = map();
        let batch = rt
            .step_with_directives(
                FrameInput {
                    world,
                    data: &data,
                    map: &map,
                    groups: &groups,
                    external: &[],
                    camera: None,
                    request_id: 1,
                },
                &[(1, mothman::defense::Directive::Yield)],
            )
            .unwrap();
        let mut ids = Vec::new();
        for action in batch.actions() {
            if let Action::UnitCommand {
                ability: 16,
                tags,
                target: Target::Point { x, y },
                ..
            } = action
            {
                assert_eq!(tags.len(), 1);
                let actor = &world.allies[&tags[0]];
                assert!((actor.x - x).hypot(actor.y - y) < 3.);
                assert!((x - 8.).hypot(y - 5.) >= 2.5);
                ids.push(tags[0]);
            }
        }
        ids.sort_unstable();
        ids
    };
    assert_eq!(movers(&world), [1, 2]);
    // A possible garrison blocks the local estimate only.
    world.enemies.get_mut(&103).unwrap().kind = 24;
    assert_eq!(movers(&world), [2]);
    world.enemies.get_mut(&103).unwrap().kind = 59;
    world.enemies.get_mut(&102).unwrap().health = 1.;
    assert_eq!(movers(&world), [1]);
}

#[test]
fn skirmish_only_moves_the_permitted_reloader_and_returns_control() {
    let (mut world, data, groups) = losing_skirmishes();
    let map = map();
    let run = |rt: &mut Runtime, world: &World, permitted: &[u32]| {
        rt.step_traced_with_directives(
            FrameInput {
                world,
                data: &data,
                map: &map,
                groups: &groups,
                external: &[],
                camera: None,
                request_id: world.tick,
            },
            &permitted
                .iter()
                .map(|&id| (id, mothman::defense::Directive::Yield))
                .collect::<Vec<_>>(),
        )
        .unwrap()
        .0
    };
    for ally in world.allies.values_mut() {
        ally.cooldown = 18.;
    }
    assert!(run(&mut runtime(10), &world, &[]).actions().is_empty());
    let mut rt = runtime(10);
    let first = run(&mut rt, &world, &[1]);
    let [
        Action::UnitCommand {
            ability: 16,
            tags,
            target: Target::Point { x, y },
            ..
        },
    ] = first.actions()
    else {
        panic!("{:?}", first.actions())
    };
    assert_eq!(tags, &[1]);
    assert!(*x > 8.);
    rt.acknowledge(&reply(1, &[1])).unwrap();
    let moving = Order {
        ability: 16,
        point: Some((*x, *y)),
        target: 0,
    };
    for order in [
        moving.clone(),
        Order {
            ability: 1000,
            ..Default::default()
        },
    ] {
        world.tick += 4;
        world.allies.get_mut(&1).unwrap().orders = vec![order];
        assert!(run(&mut rt, &world, &[1]).actions().is_empty());
    }
    world.tick += 4;
    let actor = world.allies.get_mut(&1).unwrap();
    actor.orders = vec![moving];
    actor.cooldown = 0.;
    let ready = run(&mut rt, &world, &[1]);
    assert!(matches!(ready.actions(),[Action::UnitCommand{ability:23,tags,..}] if tags==&[1]));
}

#[test]
fn pressure_requires_damage_or_a_visible_death_on_the_same_front() {
    use mothman::engagement::Pressure;
    let (before, _, _) = fights(3);
    let mut now = before.clone();
    now.tick += 4;
    now.allies.get_mut(&1).unwrap().shield -= 1.;
    now.allies.remove(&2);
    now.allies.remove(&3);
    now.dead_units.push(3);
    let changed = Pressure::between(&before, &now);
    assert!(changed.affects(&[1]));
    assert!(!changed.affects(&[2]));
    assert!(changed.affects(&[3]));
    assert!(!Pressure::between(&now, &before).affects(&[1, 2, 3]));
    assert!(!Pressure::between(&now, &now).affects(&[1, 2, 3]));
}

#[test]
fn support_only_moves_idle_allies_outside_the_exchange() {
    let (mut world, data, mut groups) = fights(1);
    let map = map();
    let mut support = world.allies[&1].clone();
    support.tag = 2;
    support.x = 13.;
    world.allies.insert(2, support);
    groups[0].tags.push(2);
    let run = |world: &World| {
        let mut rt = runtime(10);
        rt.step_traced_with_directives(
            FrameInput {
                world,
                data: &data,
                map: &map,
                groups: &groups,
                external: &[],
                camera: None,
                request_id: 1,
            },
            &[(1, mothman::defense::Directive::Reinforce)],
        )
        .unwrap()
        .0
    };
    let batch = run(&world);
    assert!(
        batch
            .actions()
            .iter()
            .any(|a| matches!(a,Action::UnitCommand{ability:23,tags,..} if tags==&[1]))
    );
    assert!(batch.actions().iter().any(|a|matches!(a,Action::UnitCommand{ability:16,tags,target:Target::Point{x,..},..} if tags==&[2] && *x>8. && *x<13.)));
    world.allies.get_mut(&2).unwrap().orders.push(Order {
        ability: 16,
        point: Some((12., 2.)),
        ..Default::default()
    });
    assert_eq!(run(&world).actions().len(), 1);
}
