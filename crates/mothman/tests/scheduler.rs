use mothman::actions::{Action, Target, encode_request};
use mothman::arbitration::Intent;
use mothman::scheduler::{Batch, Candidate, Caps, Origin, ScheduleError, Scheduler, Usage};
use std::collections::HashSet;
use std::num::NonZeroU32;

fn candidate(source: u32, intent: Intent, tags: &[u64], value: u64, events: u32) -> Candidate {
    Candidate {
        source,
        intent,
        ability: 16,
        target: Target::Point {
            x: value as f32,
            y: 1.0,
        },
        tags: tags.into(),
        value,
        events: NonZeroU32::new(events).unwrap(),
    }
}

fn scheduler(apm: f64, epm: f64, burst: f64) -> Scheduler {
    Scheduler::new(Caps {
        apm,
        epm,
        burst_apm: burst,
    })
    .unwrap()
}

fn indices(batch: &Batch) -> Vec<usize> {
    batch
        .origins()
        .iter()
        .flatten()
        .map(|origin| origin.candidate)
        .collect()
}

fn tags(batch: &Batch, index: usize) -> &[u64] {
    match &batch.actions()[index] {
        Action::UnitCommand { tags, .. } => tags,
        Action::CameraMove { .. } => panic!("expected a unit command"),
    }
}

#[test]
fn budget_ranks_value_per_event_and_preserves_work_when_a_group_is_unaffordable() {
    let controlled = HashSet::from([1, 2, 3, 4]);
    let orders = [
        candidate(1, Intent::Routine, &[1], 12, 3),
        candidate(1, Intent::Routine, &[2, 4], 10, 1),
        candidate(2, Intent::Routine, &[1, 3], 3, 1),
        candidate(2, Intent::Routine, &[3], 3, 1),
    ];
    let batch = scheduler(16.0, 16.0, 24.0)
        .schedule(1, &orders, &controlled, &HashSet::new(), None)
        .unwrap();
    assert_eq!(indices(&batch), [1, 2]);
    assert_eq!(
        batch.spent,
        Usage {
            events: 2,
            effective_events: 2
        }
    );
    assert_eq!(tags(&batch, 0), [2, 4]);
    assert_eq!(tags(&batch, 1), [1, 3]);
    assert_eq!(
        batch.origins()[1],
        Some(Origin {
            source: 2,
            candidate: 2
        })
    );
    assert!(encode_request(batch.actions(), Some(1)).is_ok());
}

#[test]
fn group_membership_is_filtered_before_dispatch_without_mixing_sources() {
    let controlled = HashSet::from([0, 1, 2, 3, 4]);
    let orders = [
        candidate(7, Intent::Routine, &[3, 0, 1, 2, 3, 99], 10, 1),
        candidate(8, Intent::ReadyShot, &[2, 1], 9, 1),
        candidate(7, Intent::Escape, &[4, 3], 8, 1),
    ];
    let batch = scheduler(16.0, 16.0, 48.0)
        .schedule(1, &orders, &controlled, &HashSet::from([2]), None)
        .unwrap();
    assert_eq!(indices(&batch), [0, 1, 2]);
    assert_eq!(tags(&batch, 0), [3, 1]);
    assert_eq!(tags(&batch, 1), [2]);
    assert_eq!(tags(&batch, 2), [4]);
}

#[test]
fn queues_preserve_waypoints_and_attach_only_to_the_admitted_source() {
    let orders = [
        candidate(1, Intent::Queue, &[1, 2], 1, 1),
        candidate(1, Intent::Queue, &[1], 50, 1),
        candidate(1, Intent::Routine, &[1], 20, 1),
        candidate(2, Intent::Routine, &[2], 18, 1),
        candidate(2, Intent::Queue, &[2], 27, 1),
        candidate(1, Intent::Queue, &[3], 25, 1),
    ];
    let batch = scheduler(16.0, 16.0, 120.0)
        .schedule(1, &orders, &HashSet::from([1, 2, 3]), &HashSet::new(), None)
        .unwrap();
    assert_eq!(indices(&batch), [2, 3, 4, 5, 0, 1]);
    assert_eq!(tags(&batch, 4), [1]);
    for action in &batch.actions()[2..] {
        assert!(matches!(action, Action::UnitCommand { queue: true, .. }));
    }
}

#[test]
fn later_queue_entries_cannot_skip_an_unaffordable_primary_or_waypoint() {
    let orders = [
        candidate(1, Intent::Routine, &[1], 20, 2),
        candidate(1, Intent::Queue, &[1], 100, 1),
        candidate(1, Intent::Queue, &[2], 20, 2),
        candidate(1, Intent::Queue, &[2, 3], 100, 1),
    ];
    let batch = scheduler(16.0, 16.0, 12.0)
        .schedule(1, &orders, &HashSet::from([1, 2, 3]), &HashSet::new(), None)
        .unwrap();
    assert_eq!(indices(&batch), [3]);
    assert_eq!(tags(&batch, 0), [3]);
}

#[test]
fn exact_rolling_windows_charge_each_command_once_and_camera_is_independent() {
    let mut scheduler = scheduler(4.7, 2.9, 24.0);
    let orders = [
        candidate(1, Intent::Routine, &[1], 1, 2),
        candidate(1, Intent::Queue, &[1], 1, 1),
    ];
    let controlled = HashSet::from([1]);
    let recovering = HashSet::new();
    let camera = (1.0, 2.0, 3.0);
    let batch = scheduler
        .schedule(0, &orders, &controlled, &recovering, Some(camera))
        .unwrap();
    assert_eq!(indices(&batch), [0]);
    assert_eq!(batch.spent.events, 2);
    assert_eq!(
        batch.origins(),
        &[
            None,
            Some(Origin {
                source: 1,
                candidate: 0
            })
        ]
    );
    assert!(matches!(batch.actions()[0], Action::CameraMove { .. }));
    for (tick, issued) in [(111, false), (112, true), (1343, false), (1344, true)] {
        let batch = scheduler
            .schedule(tick, &orders, &controlled, &recovering, Some(camera))
            .unwrap();
        assert_eq!(
            batch.actions().len(),
            if issued { 2 } else { 1 },
            "at {tick}"
        );
        assert_eq!(batch.spent.events, if issued { 2 } else { 0 });
    }
    assert!(matches!(
        scheduler.schedule(1344, &orders, &controlled, &recovering, None),
        Err(ScheduleError::NonIncreasingTick {
            previous: 1344,
            tick: 1344
        })
    ));
}

#[test]
fn minute_effective_cap_and_five_second_rate_are_independent() {
    let mut scheduler = scheduler(100.0, 1.9, 24.0);
    let orders = [candidate(1, Intent::Routine, &[1], 1, 1)];
    let controlled = HashSet::from([1]);
    let recovering = HashSet::new();
    assert_eq!(
        indices(
            &scheduler
                .schedule(1, &orders, &controlled, &recovering, None)
                .unwrap()
        ),
        [0]
    );
    assert!(
        scheduler
            .schedule(113, &orders, &controlled, &recovering, None)
            .unwrap()
            .actions()
            .is_empty()
    );
    assert_eq!(
        indices(
            &scheduler
                .schedule(1345, &orders, &controlled, &recovering, None)
                .unwrap()
        ),
        [0]
    );
}

#[test]
fn production_is_free_before_and_after_all_windows_fill() {
    let controlled = HashSet::from([1, 2, 3, 4]);
    let production = Candidate {
        ability: 524,
        target: Target::None,
        ..candidate(1, Intent::Production, &[1], 8, 1)
    };
    let mut orders = vec![
        production.clone(),
        candidate(1, Intent::Routine, &[2], 6, 1),
        candidate(2, Intent::ReadyShot, &[3], 5, 1),
        Candidate {
            tags: vec![4],
            value: 1,
            ..production
        },
    ];
    let mut engine = scheduler(1., 1., 12.);
    let a = engine
        .schedule(1, &orders, &controlled, &HashSet::new(), Some((1., 2., 0.)))
        .unwrap();
    assert_eq!(indices(&a), [0, 1, 3]);
    assert_eq!(
        a.spent,
        Usage {
            events: 1,
            effective_events: 1
        }
    );
    for tick in [5, 113, 1344] {
        let (b, trace) = engine
            .schedule_traced(tick, &orders, &controlled, &HashSet::new(), None)
            .unwrap();
        assert_eq!(indices(&b), [0, 3]);
        assert_eq!(b.spent, Usage::default());
        assert_eq!(trace[0].admitted_tags, [1]);
        assert_eq!(trace[3].admitted_tags, [4]);
    }
    orders[2].value = 7;
    let c = engine
        .schedule(1345, &orders, &controlled, &HashSet::new(), None)
        .unwrap();
    assert_eq!(indices(&c), [0, 2, 3]);
}

#[test]
fn production_still_respects_ownership_recovery_and_validity() {
    let orders = [
        candidate(2, Intent::Escape, &[1], 8, 1),
        candidate(1, Intent::Production, &[1, 2, 3, 4], 1, 1),
        candidate(1, Intent::Queue, &[3], 1, 1),
    ];
    let controlled = HashSet::from([1, 2, 3]);
    let recovering = HashSet::from([2]);
    let b = scheduler(1., 1., 12.)
        .schedule(4, &orders, &controlled, &recovering, None)
        .unwrap();
    assert_eq!(indices(&b), [0, 1]);
    assert_eq!(tags(&b, 1), [3]);
    let c = scheduler(0., 0., 0.)
        .schedule(4, &orders, &controlled, &recovering, None)
        .unwrap();
    assert_eq!(indices(&c), [1]);
    assert_eq!(tags(&c, 0), [1, 3]);
    assert_eq!(c.spent, Usage::default());
}
