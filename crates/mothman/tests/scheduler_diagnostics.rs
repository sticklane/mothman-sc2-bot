use std::{collections::HashSet, num::NonZeroU32};

use mothman::{
    actions::Target,
    arbitration::Intent,
    runtime::{FrameInput, Group, Runtime},
    scheduler::{Candidate, Caps, OmissionReason as Reason, Scheduler, TagOmission},
    world::{MapInfo, Unit, UnitData, World},
};

fn caps(apm: f64, epm: f64, burst_events: f64) -> Caps {
    Caps {
        apm,
        epm,
        burst_apm: burst_events * 12.0,
    }
}

fn candidate(source: u32, intent: Intent, tags: &[u64], value: u64, events: u32) -> Candidate {
    Candidate {
        source,
        intent,
        ability: 16,
        target: Target::Point { x: 2.0, y: 3.0 },
        tags: tags.into(),
        value,
        events: NonZeroU32::new(events).unwrap(),
    }
}

fn omitted(tag: u64, reason: Reason) -> TagOmission {
    TagOmission {
        tag: Some(tag),
        reason,
    }
}

#[test]
fn traces_mixed_selection_recovery_and_primary_claims_without_changing_dispatch() {
    let proposals = [
        candidate(2, Intent::Escape, &[1], 12, 1),
        candidate(1, Intent::Routine, &[1, 2, 3, 4, 0, 3], 8, 1),
    ];
    let controlled = HashSet::from([1, 2, 3]);
    let recovering = HashSet::from([2]);
    let limits = caps(12.0, 12.0, 12.0);
    let plain = Scheduler::new(limits)
        .unwrap()
        .schedule(10, &proposals, &controlled, &recovering, None)
        .unwrap();
    let (traced, reports) = Scheduler::new(limits)
        .unwrap()
        .schedule_traced(10, &proposals, &controlled, &recovering, None)
        .unwrap();
    assert_eq!(plain.actions(), traced.actions());
    assert_eq!(plain.origins(), traced.origins());
    assert_eq!(plain.spent, traced.spent);
    assert_eq!(reports[1].source, 1);
    assert_eq!(reports[1].ability, 16);
    assert_eq!(reports[1].proposed_tags, [1, 2, 3, 4, 0, 3]);
    assert_eq!(reports[1].eligible_tags, [1, 2, 3]);
    assert_eq!(reports[1].admitted_tags, [3]);
    assert_eq!(
        reports[1].omissions,
        [
            omitted(4, Reason::UncontrolledTag),
            omitted(0, Reason::InvalidTag),
            omitted(3, Reason::DuplicateTag),
            omitted(1, Reason::PrimaryClaimed { owner: 2 }),
            omitted(2, Reason::ContinueRecovery),
        ]
    );
}

#[test]
fn diagnoses_each_budget_window_after_prior_frame_spend() {
    let controlled = HashSet::from([1, 2]);
    let recovering = HashSet::new();
    let first = [candidate(1, Intent::ReadyShot, &[1], 10, 1)];
    let second = [candidate(2, Intent::Escape, &[2], 10, 1)];
    for (limits, expected) in [
        (
            caps(1.0, 10.0, 10.0),
            Reason::Budget {
                apm: true,
                epm: false,
                burst: false,
            },
        ),
        (
            caps(10.0, 1.0, 10.0),
            Reason::Budget {
                apm: false,
                epm: true,
                burst: false,
            },
        ),
        (
            caps(10.0, 10.0, 1.0),
            Reason::Budget {
                apm: false,
                epm: false,
                burst: true,
            },
        ),
        (
            caps(1.0, 1.0, 1.0),
            Reason::Budget {
                apm: true,
                epm: true,
                burst: true,
            },
        ),
    ] {
        let mut scheduler = Scheduler::new(limits).unwrap();
        scheduler
            .schedule(10, &first, &controlled, &recovering, None)
            .unwrap();
        let (batch, trace) = scheduler
            .schedule_traced(11, &second, &controlled, &recovering, None)
            .unwrap();
        assert!(batch.actions().is_empty());
        assert_eq!(trace[0].eligible_tags, [2]);
        assert_eq!(trace[0].omissions, [omitted(2, expected)]);
        let (batch, trace) = scheduler
            .schedule_traced(1354, &second, &controlled, &recovering, None)
            .unwrap();
        assert_eq!(batch.actions().len(), 1);
        assert_eq!(trace[0].admitted_tags, [2]);
    }
}

#[test]
fn distinguishes_queue_ownership_and_lost_predecessors() {
    let proposals = [
        candidate(9, Intent::ReadyShot, &[1], 15, 1),
        candidate(8, Intent::Routine, &[2], 12, 1),
        candidate(1, Intent::Queue, &[1, 2, 3], 90, 1),
        candidate(1, Intent::Queue, &[4], 80, 4),
        candidate(1, Intent::Queue, &[4], 70, 1),
        candidate(2, Intent::Queue, &[3], 10, 1),
    ];
    let (_, trace) = Scheduler::new(caps(10.0, 10.0, 3.0))
        .unwrap()
        .schedule_traced(
            10,
            &proposals,
            &HashSet::from([1, 2, 3, 4]),
            &HashSet::from([2]),
            None,
        )
        .unwrap();
    assert_eq!(trace[2].admitted_tags, [3]);
    assert_eq!(
        trace[2].omissions,
        [
            omitted(1, Reason::QueuePrimaryOwned { owner: 9 }),
            omitted(2, Reason::QueuePrimaryNotAdmitted),
        ]
    );
    assert_eq!(
        trace[3].omissions,
        [omitted(
            4,
            Reason::Budget {
                apm: false,
                epm: false,
                burst: true
            }
        )]
    );
    assert_eq!(
        trace[4].omissions,
        [omitted(4, Reason::QueuePredecessorUnfunded)]
    );
    assert_eq!(
        trace[5].omissions,
        [omitted(3, Reason::QueueChainOwned { owner: 1 })]
    );
}

#[test]
fn runtime_reports_an_external_proposal_even_when_every_tag_is_filtered() {
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    let map = MapInfo::decode(&raw).unwrap();
    let world = World {
        tick: 1,
        allies: [1, 2]
            .into_iter()
            .map(|tag| {
                (
                    tag,
                    Unit {
                        tag,
                        health: 40.0,
                        ..Unit::default()
                    },
                )
            })
            .collect(),
        ..World::default()
    };
    let data = UnitData::default();
    let groups = [Group {
        id: 7,
        value: 1,
        tags: vec![1],
    }];
    let external = [
        candidate(8, Intent::ReadyShot, &[1, 2, 99], 10, 1),
        candidate(9, Intent::Escape, &[1, 0], 20, 1),
    ];
    let input = || FrameInput {
        world: &world,
        data: &data,
        map: &map,
        groups: &groups,
        external: &external,
        camera: None,
        request_id: 1,
    };
    let limits = caps(10.0, 10.0, 10.0);
    let plain = Runtime::new(limits).unwrap().step(input()).unwrap();
    let (batch, trace) = Runtime::new(limits).unwrap().step_traced(input()).unwrap();
    assert_eq!(plain.actions(), batch.actions());
    assert_eq!(plain.origins(), batch.origins());
    assert_eq!(trace.len(), 2, "group 7 made no defense proposal");
    assert_eq!(trace[0].candidate, Some(0));
    assert_eq!(trace[0].proposed_tags, [1, 2, 99]);
    assert_eq!(trace[0].eligible_tags, [2]);
    assert_eq!(trace[0].admitted_tags, [2]);
    assert_eq!(
        trace[0].omissions,
        [
            omitted(1, Reason::AssignedToGroup { owner: 7 }),
            omitted(99, Reason::UncontrolledTag),
        ]
    );
    assert_eq!(trace[1].candidate, None);
    assert!(trace[1].admitted_tags.is_empty());
    assert_eq!(
        trace[1].omissions,
        [
            omitted(1, Reason::AssignedToGroup { owner: 7 }),
            omitted(0, Reason::InvalidTag),
        ]
    );
}
