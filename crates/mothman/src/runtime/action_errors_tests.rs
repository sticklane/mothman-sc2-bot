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
        .push(crate::world::Order::unit(23, 70));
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

#[test]
fn only_an_accepted_recall_holds_passengers_and_starts_the_shared_cooldown() {
    use crate::world::{Order, UnitType};
    let mut runtime = runtime();
    let mut data = UnitData::default();
    data.units.insert(
        84,
        UnitType {
            movement_speed: 2.8125,
            ..Default::default()
        },
    );
    let map = map();
    let mut w = world(4);
    let mut probe = crate::world::Unit {
        tag: 3,
        kind: 84,
        health: 20.,
        x: 2.88,
        radius: 0.375,
        ..Default::default()
    };
    // A Probe on the rim was 2.85 tiles away on cast and 2.88 on the
    // next frame. An unrelated miner beside it still has its order.
    w.allies.insert(3, probe.clone());
    probe.tag = 4;
    probe.orders.push(Order::unit(3666, 19));
    w.allies.insert(4, probe);
    let cast = Candidate {
        target: Target::Point { x: 0., y: 0. },
        ..candidate(3757, 0, &[1], Intent::Escape)
    };
    let gather = candidate(3666, 21, &[3, 4], Intent::Routine);
    let send = |rt: &mut Runtime, w: &World, command: &Candidate, code: u8| {
        let batch = rt
            .step(FrameInput {
                world: w,
                data: &data,
                map: &map,
                groups: &[],
                external: std::slice::from_ref(command),
                camera: None,
                request_id: w.tick,
            })
            .unwrap();
        if !batch.actions().is_empty() {
            assert_eq!(batch.actions().len(), 1);
            rt.acknowledge(&[0x5a, 2, 8, code, 0x88, 6, w.tick as u8])
                .unwrap();
        }
        batch
    };
    send(&mut runtime, &w, &cast, 3);
    assert!(runtime.recall_ready(8));
    w.tick = 8;
    send(&mut runtime, &w, &cast, 1);
    assert!(!runtime.recall_ready(2919));
    assert!(runtime.recall_ready(2920));
    w.tick = 12;
    let batch = send(&mut runtime, &w, &gather, 1);
    assert!(matches!(batch.actions(),[Action::UnitCommand{tags,..}] if tags==&[4]));
    w.allies.get_mut(&3).unwrap().x = 42.;
    w.tick = 92;
    let solo = candidate(3666, 21, &[3], Intent::Escape);
    assert!(send(&mut runtime, &w, &solo, 1).actions().is_empty());
    w.tick = 116;
    assert_eq!(send(&mut runtime, &w, &solo, 1).actions().len(), 1);
}

fn flight_frame(tick: u32, flying: bool) -> World {
    use crate::world::Unit;
    let mut w = world(tick);
    w.allies.get_mut(&1).unwrap().kind = 1;
    w.allies.get_mut(&2).unwrap().kind = 2;
    w.enemies.insert(
        50,
        Unit {
            tag: 50,
            kind: if flying { 35 } else { 34 },
            flying,
            health: 135.,
            ..Default::default()
        },
    );
    w
}

fn attack_frame(rt: &mut Runtime, w: &World, commands: &[Candidate]) -> (Batch, Vec<CommandTrace>) {
    use crate::world::UnitType;
    let data = UnitData {
        units: [
            (
                1,
                UnitType {
                    ground_range: 5.,
                    ..Default::default()
                },
            ),
            (
                2,
                UnitType {
                    ground_range: 5.,
                    air_range: 5.,
                    ..Default::default()
                },
            ),
        ]
        .into(),
        ..UnitData::default()
    };
    rt.step_traced(FrameInput {
        world: w,
        data: &data,
        map: &map(),
        groups: &[],
        external: commands,
        camera: None,
        request_id: w.tick,
    })
    .unwrap()
}

#[test]
fn stationary_landing_keeps_the_flexible_shooter_and_preserves_the_other_order() {
    let mut rt = runtime();
    let before = flight_frame(4, true);
    step(
        &mut rt,
        &before,
        &[candidate(23, 60, &[1], Intent::Routine)],
    )
    .unwrap();
    let mut w = flight_frame(8, false);
    rt.observe_transitions(&before, &w);
    let attack = candidate(23, 50, &[1, 2], Intent::Routine);
    let (batch, traces) = attack_frame(&mut rt, &w, &[attack]);
    assert!(matches!(batch.actions(),[Action::UnitCommand{tags,..}] if tags==&[2]));
    assert_eq!(
        traces[0].omissions,
        [TagOmission {
            tag: Some(1),
            reason: OmissionReason::InvalidTarget
        }]
    );
    rt.acknowledge(&[0x5a, 2, 8, 1, 0x88, 6, 8]).unwrap();
    assert_eq!(rt.last_primary(1).unwrap().target, Target::Unit(60));
    let attack = candidate(3674, 50, &[1], Intent::Routine);
    w.tick = 32;
    assert!(
        attack_frame(&mut rt, &w, std::slice::from_ref(&attack))
            .0
            .actions()
            .is_empty()
    );
    w.tick = 36;
    assert_eq!(attack_frame(&mut rt, &w, &[attack]).0.actions().len(), 1);
}

#[test]
fn landing_can_move_within_the_footprint_while_changing_type() {
    let mut rt = runtime();
    let mut before = flight_frame(9780, true);
    before.enemies.get_mut(&50).unwrap().y = 53.279053;
    let mut now = flight_frame(9784, false);
    let target = now.enemies.get_mut(&50).unwrap();
    target.y = 53.269775;
    target.radius = 0.75;
    rt.observe_transitions(&before, &now);
    let ground = candidate(23, 50, &[1], Intent::Routine);
    for tick in [9784, 9808] {
        now.tick = tick;
        let (batch, _) = attack_frame(&mut rt, &now, std::slice::from_ref(&ground));
        assert!(batch.actions().is_empty());
    }
    now.tick = 9812;
    assert_eq!(attack_frame(&mut rt, &now, &[ground]).0.actions().len(), 1);
}

#[test]
fn touchdown_stays_anchored_during_deceleration_and_expires_on_schedule() {
    // Two observed landings. One failed on the next frame, the other
    // failed five frames later after horizontal motion had stopped.
    for (approach, drift, end) in [(0.466, 0.303, 0.424), (0.264, 0.099, 0.099)] {
        let mut rt = runtime();
        let mut before = flight_frame(4, true);
        before.enemies.get_mut(&50).unwrap().x = -approach;
        let mut now = flight_frame(8, false);
        now.enemies.get_mut(&50).unwrap().radius = 0.75;
        rt.observe_transitions(&before, &now);
        let ground = candidate(23, 50, &[1], Intent::Routine);
        for elapsed in (4..=24).step_by(4) {
            now.tick = 8 + elapsed;
            now.enemies.get_mut(&50).unwrap().x = if elapsed == 4 { drift } else { end };
            assert!(
                attack_frame(&mut rt, &now, std::slice::from_ref(&ground))
                    .0
                    .actions()
                    .is_empty()
            );
        }
        now.tick = 36;
        assert_eq!(attack_frame(&mut rt, &now, &[ground]).0.actions().len(), 1);
    }
}

#[test]
fn landing_can_start_before_the_flying_type_changes() {
    let mut rt = runtime();
    let mut before = flight_frame(4, true);
    before.enemies.get_mut(&50).unwrap().y = 0.002;
    let mut landing = flight_frame(8, true);
    landing.enemies.get_mut(&50).unwrap().flying = false;
    rt.observe_transitions(&before, &landing);
    landing.tick += 12;
    let attack = candidate(23, 50, &[1, 2], Intent::Routine);
    let (batch, _) = attack_frame(&mut rt, &landing, &[attack]);
    assert!(matches!(batch.actions(),[Action::UnitCommand{tags,..}] if tags==&[2]));
    rt.targeting.observe(&flight_frame(24, false));
    assert!(rt.targeting.is_empty());
}

#[test]
fn a_sighting_gap_movement_or_same_domain_morph_cannot_delay_fire() {
    let before = flight_frame(4, true);
    let mut now = flight_frame(8, false);
    let mut changed = now.clone();
    changed.enemies.get_mut(&50).unwrap().kind = 99;
    now.enemies.get_mut(&50).unwrap().radius = 0.75;
    let mut moved = now.clone();
    moved.enemies.get_mut(&50).unwrap().x += 1.;
    let mut rt = runtime();
    rt.observe_transitions(&before, &moved);
    rt.observe_transitions(&changed, &now);
    now.tick = 16;
    rt.observe_transitions(&before, &now);
    assert!(rt.targeting.is_empty());
    rt.observe_transitions(&flight_frame(12, true), &now);
    assert!(!rt.targeting.is_empty());
    moved.tick = 20;
    moved.enemies.get_mut(&50).unwrap().x = 0.5;
    rt.targeting.observe(&moved);
    assert!(!rt.targeting.is_empty());
    moved.tick = 24;
    moved.enemies.get_mut(&50).unwrap().x = 1.;
    rt.targeting.observe(&moved);
    assert!(rt.targeting.is_empty());
}

#[test]
fn only_matched_weapon_failures_restrict_direct_attacks_on_that_target() {
    for (code, air) in [(111, false), (112, true), (113, true), (114, false)] {
        let mut rt = runtime();
        let attack = candidate(23, 50, &[1], Intent::Routine);
        attack_frame(
            &mut rt,
            &flight_frame(4, !air),
            std::slice::from_ref(&attack),
        );
        assert!(rt.acknowledge(&[0x5a, 2, 8, code, 0x88, 6, 8]).is_err());
        assert!(rt.targeting.is_empty());
        rt.acknowledge(&[0x5a, 2, 8, code, 0x88, 6, 4]).unwrap();
        assert_eq!(rt.targeting.requires(&attack), Some(air));
        assert_eq!(
            rt.targeting
                .requires(&candidate(23, 60, &[1], Intent::Routine)),
            None
        );
        assert_eq!(
            rt.targeting
                .requires(&candidate(16, 50, &[1], Intent::Routine)),
            None
        );
        let mut later = flight_frame(8, !air);
        rt.targeting.observe(&later);
        assert_eq!(rt.targeting.requires(&attack), Some(air));
        later.tick = 28;
        rt.targeting.observe(&later);
        assert!(rt.targeting.is_empty());
    }
}

fn exposed_miner() -> World {
    let mut obs = world(4);
    let miner = obs.allies.get_mut(&1).unwrap();
    miner.kind = 104;
    miner.x = 11.;
    miner.y = 8.;
    miner.radius = 0.375;
    obs.effects.push(crate::world::Effect {
        id: 7,
        positions: vec![(5., 8.)],
        ..Default::default()
    });
    obs
}

#[test]
fn evacuation_keeps_production_and_retries_failed_moves_without_spamming() {
    let mut state = runtime();
    let mut obs = exposed_miner();
    let mut task = candidate(3666, 2, &[1], Intent::Routine);
    task.value = u64::MAX;
    let train = Candidate {
        target: Target::None,
        ..candidate(1342, 0, &[2], Intent::Routine)
    };
    step(&mut state, &obs, &[task.clone(), train]).unwrap();
    assert_eq!(state.last_primary(1).unwrap().ability, 16);
    assert_eq!(state.last_primary(2).unwrap().ability, 1342);
    obs.tick = 8;
    obs.effects.clear();
    assert!(
        step(&mut state, &obs, &[task.clone()])
            .unwrap()
            .actions()
            .is_empty()
    );
    obs.tick = 12;
    obs.action_errors.push(failure(1, 16));
    step(&mut state, &obs, &[task.clone()]).unwrap();
    assert_eq!(state.last_primary(1).unwrap().tick, 12);
    obs.tick = 24;
    obs.action_errors.clear();
    assert!(
        step(&mut state, &obs, &[task.clone()])
            .unwrap()
            .actions()
            .is_empty()
    );
    obs.tick = 28;
    step(&mut state, &obs, &[task]).unwrap();
    assert_eq!(state.last_primary(1).unwrap().ability, 3666);
}

#[test]
fn a_queued_return_cannot_undo_a_safe_route() {
    let mut state = runtime();
    let mut obs = exposed_miner();
    obs.allies.get_mut(&1).unwrap().x = 14.;
    let safe = Candidate {
        target: Target::Point { x: 15., y: 8. },
        ..candidate(16, 0, &[1], Intent::Routine)
    };
    let back = Candidate {
        target: Target::Point { x: 5., y: 8. },
        ..candidate(16, 0, &[1], Intent::Queue)
    };
    let next = Candidate {
        intent: Intent::Queue,
        ..safe.clone()
    };
    let (batch, rows) = state
        .step_traced(FrameInput {
            world: &obs,
            data: &UnitData::default(),
            map: &map(),
            groups: &[],
            external: &[safe, back, next],
            camera: None,
            request_id: 4,
        })
        .unwrap();
    assert_eq!(batch.actions().len(), 1);
    for row in &rows[1..] {
        assert_eq!(row.proposed_tags, [1]);
        assert_eq!(
            row.omissions,
            [TagOmission {
                tag: Some(1),
                reason: OmissionReason::PredictedExposure
            }]
        );
    }
}

#[test]
fn the_last_event_goes_to_the_more_urgent_exit_across_worker_types() {
    let mut obs = exposed_miner();
    let mut data = UnitData::default();
    for kind in [45, 84, 104] {
        data.units.insert(
            kind,
            crate::world::UnitType {
                movement_speed: 4.,
                mineral_cost: 50,
                ..Default::default()
            },
        );
    }
    obs.effects.push(crate::world::Effect {
        id: 1,
        positions: vec![(14., 14.)],
        ..Default::default()
    });
    // Keep the two exits disjoint so one move cannot save both groups.
    obs.effects[0].radius = 2.;
    obs.effects[0].positions = vec![(2., 2.)];
    obs.allies.get_mut(&1).unwrap().x = 2.;
    obs.allies.get_mut(&1).unwrap().y = 2.;
    let mut other = obs.allies[&1].clone();
    other.tag = 2;
    other.x = 14.;
    other.y = 14.;
    for kind in [45, 84, 104] {
        if kind == 104 {
            // A miner approaching a delayed strike cannot claim immediate
            // priority just because the route starts outside the blast.
            let approaching = obs.allies.get_mut(&1).unwrap();
            approaching.x = 5.;
            approaching
                .orders
                .push(crate::world::Order::point(16, 2., 2.));
        }
        other.kind = kind;
        obs.allies.insert(2, other.clone());
        let mut state = Runtime::new(Caps {
            apm: 1.,
            epm: 1.,
            burst_apm: 12.,
        })
        .unwrap();
        let batch = state
            .step(FrameInput {
                world: &obs,
                data: &data,
                map: &map(),
                groups: &[],
                external: &[],
                camera: None,
                request_id: 4,
            })
            .unwrap();
        let [
            Action::UnitCommand {
                tags, ability: 16, ..
            },
        ] = batch.actions()
        else {
            panic!("expected one evacuation")
        };
        assert_eq!(tags, &[2]);
    }
}

#[test]
fn failed_placement_can_be_read_before_planning_without_clearing_live_orders() {
    let mut rt = runtime();
    let mut build = candidate(1152, 0, &[1], Intent::Routine);
    build.target = Target::Point { x: 20.5, y: 30.5 };
    step(&mut rt, &world(4), &[build]).unwrap();
    let mut error = failure(1, 1152);
    error.result = Some(ActionResult(44));
    let mut later = world(8);
    assert!(rt.failed_site(&world(4), &error).is_none());
    assert!(rt.failed_site(&later, &failure(2, 1152)).is_none());
    let order = rt.failed_site(&later, &error).unwrap();
    assert_eq!(order.tick, 4);
    assert_eq!(order.target, Target::Point { x: 20.5, y: 30.5 });
    assert_eq!(rt.last_primary(1), Some(&order));
    later
        .allies
        .get_mut(&1)
        .unwrap()
        .orders
        .push(crate::world::Order::point(1152, 20.5, 30.5));
    assert!(rt.failed_site(&later, &error).is_none());
    let mut sites = crate::world::PlacementFailures::default();
    assert!(sites.record_deferred(8, order.ability, (20.5, 30.5), error.result.unwrap()));
    let choices = [(20.5, 30.5), (24.5, 34.5), (25.5, 30.5), (20.5, 35.5)];
    let mut legal = [true; 4];
    sites.filter_placements(1152, &choices, &mut legal, 5.);
    assert_eq!(legal, [false, false, true, true]);
    let mut visible = [false, true, true, false];
    sites.filter_placements(1152, &choices, &mut visible, 5.);
    assert_eq!(visible, [false, true, true, false]);
}

#[test]
fn a_refused_geyser_keeps_its_dispatch_center_but_not_an_ambiguous_one() {
    let mut rt = runtime();
    let mut order = world(4);
    let geyser = crate::world::Unit {
        tag: 9,
        kind: 342,
        x: 8.5,
        y: 9.5,
        vespene_contents: 2250,
        ..Default::default()
    };
    order.neutral.insert(9, geyser.clone());
    assert_eq!(order.placement_point(Target::Unit(1)), None);
    assert_eq!(order.placement_point(Target::Unit(9)), Some((8.5, 9.5)));
    step(&mut rt, &order, &[candidate(320, 9, &[1], Intent::Routine)]).unwrap();
    let mut error = failure(1, 320);
    error.result = Some(ActionResult(44));
    let mut failed = world(8);
    assert_eq!(
        rt.failed_site(&failed, &error).unwrap().target,
        Target::Point { x: 8.5, y: 9.5 }
    );
    assert_eq!(rt.last_primary(1).unwrap().target, Target::Unit(9));
    failed.action_errors.push(error.clone());
    step(&mut rt, &failed, &[]).unwrap();
    order.tick = 12;
    order.neutral.insert(
        10,
        crate::world::Unit {
            tag: 10,
            x: 18.5,
            ..geyser
        },
    );
    step(
        &mut rt,
        &order,
        &[candidate(320, 10, &[1], Intent::Routine)],
    )
    .unwrap();
    assert_eq!(rt.last_primary(1).unwrap().target, Target::Unit(10));
    assert!(rt.failed_site(&world(16), &error).is_none());
}

#[test]
fn repeated_attempts_can_identify_a_site_without_revoking_a_new_command() {
    for (x, same_site) in [(20.5, true), (21.5, false)] {
        let mut rt = runtime();
        let build = |x| Candidate {
            target: Target::Point { x, y: 30.5 },
            ..candidate(1152, 0, &[1], Intent::Routine)
        };
        let mut error = failure(1, 1152);
        error.result = Some(ActionResult(44));
        step(&mut rt, &world(4), &[build(20.5)]).unwrap();
        let mut failed = world(8);
        failed.action_errors.push(error.clone());
        step(&mut rt, &failed, &[]).unwrap();
        assert!(rt.last_primary(1).is_none());
        step(&mut rt, &world(12), &[build(x)]).unwrap();
        let mut later = world(16);
        assert_eq!(rt.failed_site(&later, &error).is_some(), same_site);
        later.action_errors.push(error);
        step(&mut rt, &later, &[]).unwrap();
        assert_eq!(rt.last_primary(1).unwrap().tick, 12);
    }
}

#[test]
fn w25_failed_pad1_never_poisons_pad2_after_observed_order_or_window_expiry() {
    let build = |x, y| Candidate {
        target: Target::Point { x, y },
        ..candidate(1152, 0, &[1], Intent::Routine)
    };
    let mut error = failure(1, 1152);
    error.result = Some(ActionResult(44));

    // 1. Worker fails Pad #1 at t=4, dispatches Pad #2 at t=12, SC2 shows Pad #2 active on
    //    `unit.orders` at t=16, then fails Pad #2 with 1152/44 at t=20 -> must report Pad #2!
    let mut rt = runtime();
    step(&mut rt, &world(4), &[build(20.5, 30.5)]).unwrap();
    let mut w8 = world(8);
    w8.action_errors.push(error.clone());
    step(&mut rt, &w8, &[]).unwrap();
    step(&mut rt, &world(12), &[build(142.5, 85.5)]).unwrap();
    let mut walking = world(16);
    walking
        .allies
        .get_mut(&1)
        .unwrap()
        .orders
        .push(crate::world::Order::point(1152, 142.5, 85.5));
    step(&mut rt, &walking, &[]).unwrap();
    let failed_pad2 = rt
        .failed_site(&world(20), &error)
        .expect("observed Pad #2 build order must clear stale Pad #1 ambiguity");
    assert_eq!(failed_pad2.target, Target::Point { x: 142.5, y: 85.5 });

    // 2. Worker fails Pad #1 at t=4, later attempts Pad #2 at t=100 (>= 64L window) and fails
    //    immediately at t=104 without an intermediate walk observation -> must report Pad #2!
    let mut rt2 = runtime();
    step(&mut rt2, &world(4), &[build(20.5, 30.5)]).unwrap();
    let mut w8b = world(8);
    w8b.action_errors.push(error.clone());
    step(&mut rt2, &w8b, &[]).unwrap();
    step(&mut rt2, &world(100), &[build(142.5, 85.5)]).unwrap();
    let failed_late = rt2
        .failed_site(&world(104), &error)
        .expect("attempt after 64L ambiguity window must not be poisoned by old Pad #1");
    assert_eq!(failed_late.target, Target::Point { x: 142.5, y: 85.5 });
}

#[test]
fn coordinated_blink_checks_the_landing_and_remembers_only_accepted_casts() {
    use crate::world::{Unit, UnitType, Weapon};
    // A 16 by 4 byte visibility image from player one.
    let mut image = vec![8, 8, 18, 4, 8, 16, 16, 4, 26, 64];
    image.extend([2; 64]);
    for field in [1, 3, 5, 3, 10] {
        image.splice(0..0, [field << 3 | 2, image.len() as u8]);
    }
    let mut w = world(4);
    w.visibility_map = World::decode(&image, 1).unwrap().visibility_map;
    let mut data = UnitData::default();
    data.units.insert(
        74,
        UnitType {
            ground_range: 6.,
            movement_speed: 4.,
            weapons: vec![Weapon {
                range: 6.,
                damage: 15.,
                target_type: 1,
                attacks: 1,
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    data.units.insert(
        32,
        UnitType {
            ground_range: 13.,
            ..Default::default()
        },
    );
    for u in w.allies.values_mut() {
        u.kind = 74;
        u.x = 2.;
        u.y = u.tag as f32;
        u.radius = 0.5;
    }
    w.enemies.insert(
        3,
        Unit {
            tag: 3,
            kind: 32,
            x: 13.,
            y: 2.,
            health: 30.,
            radius: 0.5,
            ..Default::default()
        },
    );
    let mut rt = runtime();
    let run = |rt: &mut Runtime, w: &World, mode: defense::Directive, result: u8| {
        let batch = rt
            .step_with_directives(
                FrameInput {
                    world: w,
                    data: &data,
                    map: &map(),
                    groups: &[Group {
                        id: 1,
                        value: 1,
                        tags: vec![1, 2],
                    }],
                    external: &[],
                    camera: None,
                    request_id: w.tick,
                },
                &[(1, mode)],
            )
            .unwrap();
        let mut blink = Vec::new();
        if !batch.actions().is_empty() {
            for action in batch.actions() {
                if let Action::UnitCommand {
                    ability: 3687,
                    tags,
                    ..
                } = action
                {
                    blink.extend_from_slice(tags);
                }
            }
            let mut ack = vec![0x5a, (batch.actions().len() * 2) as u8];
            ack.extend(batch.actions().iter().flat_map(|_| [8, result]));
            ack.extend([0x88, 6, w.tick as u8]);
            rt.acknowledge(&ack).unwrap();
        }
        blink
    };
    let trial = defense::Directive::BlinkAssault;
    assert!(run(&mut rt, &w, trial, 1).is_empty());
    w.upgrades.push(87);
    w.tick = 8;
    assert!(run(&mut rt, &w, defense::Directive::Hold, 1).is_empty());
    w.tick = 12;
    w.enemies.get_mut(&3).unwrap().health = 31.;
    assert!(run(&mut rt, &w, trial, 1).is_empty());
    w.enemies.get_mut(&3).unwrap().health = 30.;
    w.tick = 16;
    assert_eq!(run(&mut rt, &w, trial, 3), [1, 2]);
    w.tick = 20;
    assert_eq!(run(&mut rt, &w, trial, 1), [1, 2]);
    w.tick = 24;
    assert!(run(&mut rt, &w, trial, 1).is_empty());
}
