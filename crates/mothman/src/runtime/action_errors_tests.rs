use super::*;
use crate::actions::{ActionError, decode_action_errors};

fn map() -> MapInfo {
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    MapInfo::decode(&raw).unwrap()
}

fn runtime() -> Runtime {
    Runtime::new(Caps {
        apm: 100.0,
        epm: 100.0,
        burst_apm: 120.0,
    })
    .unwrap()
}

fn world(tick: u32) -> World {
    let allies = (1..=2)
        .map(|tag| {
            (
                tag,
                crate::world::Unit {
                    tag,
                    health: 20.0,
                    ..Default::default()
                },
            )
        })
        .collect();
    World {
        tick,
        allies,
        ..World::default()
    }
}

fn candidate(ability: u32, target: u64, tags: &[u64], intent: Intent) -> Candidate {
    Candidate {
        source: 1,
        intent,
        ability,
        target: Target::Unit(target),
        tags: tags.into(),
        value: 1,
        events: NonZeroU32::MIN,
    }
}

fn step(
    runtime: &mut Runtime,
    world: &World,
    external: &[Candidate],
) -> Result<Batch, RuntimeError> {
    let batch = runtime.step(FrameInput {
        world,
        data: &UnitData::default(),
        map: &map(),
        groups: &[],
        external,
        camera: None,
        request_id: world.tick,
    })?;
    if !batch.actions().is_empty() {
        let mut ack = vec![0x5a, (batch.actions().len() * 2) as u8];
        ack.extend(batch.actions().iter().flat_map(|_| [8, 1]));
        ack.extend([0x88, 6, world.tick as u8]);
        runtime.acknowledge(&ack).unwrap();
    }
    Ok(batch)
}

fn failure(tag: u64, ability: u64) -> ActionError {
    ActionError {
        unit_tag: Some(tag),
        ability: Some(ability),
        result: Some(ActionResult(6)),
    }
}

#[test]
fn decodes_observation_action_errors_with_proto2_field_presence() {
    let body = [
        0x12, 6, 8, 1, 16, 23, 24, 6, // Full cooldown error.
        0x12, 2, 16, 16, // Ability only.
        0x12, 0, // Empty error.
        0x1a, 4, 0x48, 17, 0x2a, 0, // Observation game loop and empty raw data.
    ];
    let mut response = vec![0x52, body.len() as u8];
    response.extend(body);
    let world = World::decode(&response, 1).unwrap();
    assert_eq!(world.tick, 17);
    assert_eq!(
        world.action_errors,
        decode_action_errors(&response).unwrap()
    );
    assert_eq!(
        world.action_errors,
        [
            failure(1, 23),
            ActionError {
                unit_tag: None,
                ability: Some(16),
                result: None,
            },
            ActionError {
                unit_tag: None,
                ability: None,
                result: None,
            }
        ]
    );
}

#[test]
fn a_phoenix_lift_blocks_only_the_affected_actor_until_release() {
    let mut runtime = runtime();
    let mut obs = world(4);
    obs.allies.get_mut(&1).unwrap().buffs.push(5);
    obs.allies.get_mut(&2).unwrap().buffs.push(116);
    let solo = candidate(23, 50, &[1], Intent::Routine);
    assert!(
        step(&mut runtime, &obs, std::slice::from_ref(&solo))
            .unwrap()
            .actions()
            .is_empty()
    );
    obs.tick = 8;
    let mixed = candidate(23, 50, &[1, 2], Intent::Routine);
    assert_eq!(
        step(&mut runtime, &obs, &[mixed]).unwrap().actions().len(),
        1
    );
    assert!(runtime.last_primary(1).is_none());
    assert_eq!(runtime.last_primary(2).unwrap().target, Target::Unit(50));
    step(&mut runtime, &world(12), &[solo]).unwrap();
    assert_eq!(runtime.last_primary(1).unwrap().target, Target::Unit(50));
}

#[test]
fn a_delayed_group_failure_invalidates_only_the_matching_tag() {
    let mut runtime = runtime();
    let command = candidate(23, 50, &[1, 2], Intent::Routine);
    step(&mut runtime, &world(4), &[command]).unwrap();
    step(&mut runtime, &world(8), &[]).unwrap();
    let mut later = world(12);
    later.action_errors = vec![failure(1, 23)];
    step(&mut runtime, &later, &[]).unwrap();
    assert!(runtime.last_primary(1).is_none());
    assert_eq!(runtime.last_primary(2).unwrap().target, Target::Unit(50));
}

#[test]
fn stale_and_ambiguous_failures_cannot_clear_newer_commands() {
    let mut runtime = runtime();
    step(
        &mut runtime,
        &world(4),
        &[
            candidate(23, 50, &[1], Intent::Routine),
            candidate(23, 50, &[2], Intent::Routine),
        ],
    )
    .unwrap();
    step(
        &mut runtime,
        &world(8),
        &[
            candidate(16, 70, &[1], Intent::Routine),
            candidate(23, 60, &[2], Intent::Routine),
        ],
    )
    .unwrap();
    let mut later = world(12);
    later.action_errors = vec![failure(1, 23), failure(2, 23)];
    step(&mut runtime, &later, &[]).unwrap();
    assert_eq!(runtime.last_primary(1).unwrap().target, Target::Unit(70));
    assert_eq!(runtime.last_primary(2).unwrap().target, Target::Unit(60));
}

#[test]
fn queued_attempts_observed_orders_and_incomplete_errors_preserve_history() {
    let mut runtime = runtime();
    step(
        &mut runtime,
        &world(4),
        &[
            candidate(23, 50, &[1], Intent::Routine),
            candidate(23, 60, &[1], Intent::Queue),
            candidate(23, 70, &[2], Intent::Routine),
        ],
    )
    .unwrap();
    let mut stale = world(4);
    stale.action_errors = vec![failure(2, 23)];
    assert!(step(&mut runtime, &stale, &[]).is_err());
    assert!(runtime.last_primary(2).is_some());

    let mut later = world(8);
    later.action_errors = vec![
        failure(1, 23),
        failure(2, 23),
        ActionError {
            unit_tag: Some(2),
            ability: None,
            result: Some(ActionResult(9)),
        },
    ];
    later
        .allies
        .get_mut(&2)
        .unwrap()
        .orders
        .push(crate::world::Order {
            ability: 23,
            target: 70,
            point: None,
        });
    step(&mut runtime, &later, &[]).unwrap();
    assert!(runtime.last_primary(1).is_some());
    assert!(runtime.last_primary(2).is_some());

    let mut later = world(12);
    later.action_errors = vec![
        ActionError {
            result: None,
            ..failure(2, 23)
        },
        ActionError {
            result: Some(ActionResult::SUCCESS),
            ..failure(2, 23)
        },
    ];
    step(&mut runtime, &later, &[]).unwrap();
    assert!(runtime.last_primary(2).is_some());
}

#[test]
fn only_accepted_appends_protect_a_follow_up_until_the_next_primary() {
    let mut rt = runtime();
    let commands = [
        candidate(23, 50, &[1, 2], Intent::Routine),
        candidate(16, 60, &[1], Intent::Queue),
    ];
    let w = world(4);
    let batch = rt
        .step(FrameInput {
            world: &w,
            data: &UnitData::default(),
            map: &map(),
            groups: &[],
            external: &commands,
            camera: None,
            request_id: 4,
        })
        .unwrap();
    assert_eq!(batch.actions().len(), 2);
    assert!(rt.queued.is_empty());
    rt.acknowledge(&[0x5a, 4, 8, 1, 8, 9, 0x88, 6, 4]).unwrap();
    assert!(rt.queued.is_empty());
    step(&mut rt, &world(24), &commands).unwrap();
    assert_eq!(rt.queued, HashSet::from([1]));
    assert_eq!(rt.last_primary(1).unwrap().ability, 23);
    step(&mut rt, &world(44), &commands[..1]).unwrap();
    assert!(rt.queued.is_empty());
}
