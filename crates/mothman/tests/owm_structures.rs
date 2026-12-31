use mothman::owm::EnemyStructureHistory;
use mothman::world::{Unit, UnitData, UnitType, World};

fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
    Unit {
        tag,
        kind,
        x,
        y,
        progress: 1.0,
        ..Unit::default()
    }
}

fn data() -> UnitData {
    UnitData {
        units: [18, 19, 21, 31, 59, 60, 86, 100]
            .into_iter()
            .map(|kind| {
                (
                    kind,
                    UnitType {
                        structure: true,
                        ..UnitType::default()
                    },
                )
            })
            .collect(),
        ..UnitData::default()
    }
}

fn message(tag: u8, bytes: &[u8]) -> Vec<u8> {
    let mut result = vec![(tag << 3) | 2, bytes.len().try_into().unwrap()];
    result.extend(bytes);
    result
}

fn frame(tick: u32, visibility: Option<u8>, enemies: impl IntoIterator<Item = Unit>) -> World {
    let mut world = World::default();
    if let Some(pixel) = visibility {
        let mut image = vec![8, 8, 18, 4, 8, 8, 16, 8];
        image.extend(message(3, &[pixel; 64]));
        let raw = message(3, &message(1, &image));
        let bytes = message(10, &message(3, &message(5, &raw)));
        world = World::decode(&bytes, 1).unwrap();
    }
    world.tick = tick;
    world.enemies = enemies.into_iter().map(|unit| (unit.tag, unit)).collect();
    world
}

#[test]
fn retains_fog_and_only_accepts_current_structure_contacts() {
    let mut history = EnemyStructureHistory::default();
    let data = data();
    let pylon = unit(9, 60, 3.0, 3.0);
    let hallucination = Unit {
        hallucination: true,
        ..unit(10, 60, 5.0, 5.0)
    };
    let visible = frame(
        16,
        Some(2),
        [
            pylon.clone(),
            hallucination,
            unit(11, 84, 1.0, 2.0),
            unit(12, 31, 1.0, 1.0),
        ],
    );
    let evidence = history.observe(&visible, &data);
    assert_eq!((evidence.visible, evidence.retained), (1, 1));

    let mut fog = frame(20, Some(1), [pylon, unit(15, 59, 4.0, 4.0)]);
    fog.allies.insert(55, unit(55, 84, 3.0, 4.0));
    let evidence = history.observe(&fog, &data);
    assert_eq!((evidence.visible, evidence.retained), (0, 1));
    let remembered = history.records().next().unwrap();
    assert_eq!((remembered.tag, remembered.last_seen_tick), (9, 16));
    assert!(!remembered.visible);
}

#[test]
fn keeps_morph_history_and_does_not_merge_adjacent_live_structures() {
    let mut history = EnemyStructureHistory::default();
    let data = data();
    history.observe(
        &frame(
            12,
            None,
            [
                unit(1, 86, 2.0, 2.0),
                unit(2, 60, 5.0, 4.0),
                unit(3, 60, 7.0, 4.0),
            ],
        ),
        &data,
    );
    let lair = Unit {
        progress: 0.375,
        ..unit(4, 100, 2.0, 2.0)
    };
    let evidence = history.observe(
        &frame(
            16,
            Some(2),
            [lair, unit(5, 60, 5.0, 4.0), unit(3, 60, 7.0, 4.0)],
        ),
        &data,
    );
    assert_eq!((evidence.visible, evidence.retained), (3, 3));
    let records: Vec<_> = history.records().collect();
    assert_eq!(records.iter().map(|r| r.tag).collect::<Vec<_>>(), [3, 4, 5]);
    assert_eq!((records[1].kind, records[1].progress), (100, 0.375));
    assert!(records.iter().all(|r| r.first_seen_tick == 12));
}

#[test]
fn death_events_remove_known_tags_once_and_reset_on_reversed_tick() {
    let mut history = EnemyStructureHistory::default();
    let data = data();
    let pylon = unit(9, 60, 3.0, 3.0);
    history.observe(&frame(16, None, [pylon.clone()]), &data);
    let mut dead = frame(20, None, [pylon.clone()]);
    dead.dead_units = vec![9, 9, 10];
    for _ in 0..2 {
        let evidence = history.observe(&dead, &data);
        assert_eq!((evidence.reported_dead, evidence.retained), (1, 0));
    }
    let evidence = history.observe(&frame(4, None, [pylon]), &data);
    assert_eq!((evidence.reported_dead, evidence.retained), (0, 1));
}

#[test]
fn sight_clears_static_sites_and_allows_lifted_buildings_to_reappear() {
    let mut history = EnemyStructureHistory::default();
    let data = data();
    history.observe(
        &frame(
            4,
            Some(2),
            [
                unit(1, 60, 3.0, 3.0),
                unit(2, 21, 4.0, 3.0),
                unit(3, 137, 2.0, 2.0),
            ],
        ),
        &data,
    );
    let mut missing_map = frame(8, None, []);
    missing_map.allies.insert(55, unit(55, 84, 3.0, 4.0));
    assert_eq!(history.observe(&missing_map, &data).retained, 3);

    let mut cleared = frame(12, Some(2), []);
    cleared.allies.insert(55, unit(55, 84, 3.0, 4.0));
    let evidence = history.observe(&cleared, &data);
    assert_eq!(
        (
            evidence.retained,
            evidence.sight_cleared_static,
            evidence.reported_dead
        ),
        (1, 1, 0)
    );

    let flying = Unit {
        flying: true,
        ..unit(2, 46, 6.0, 5.0)
    };
    let evidence = history.observe(&frame(16, Some(2), [flying]), &data);
    assert_eq!((evidence.visible, evidence.retained), (1, 2));
    let mut cleared = frame(20, Some(2), []);
    cleared.allies.insert(55, unit(55, 84, 6.0, 5.0));
    assert_eq!(history.observe(&cleared, &data).retained, 2);
}

#[test]
fn nearby_tumors_are_distinct_and_a_distant_scout_does_not_clear() {
    let mut history = EnemyStructureHistory::default();
    let data = data();
    history.observe(
        &frame(
            4,
            Some(2),
            [
                unit(1, 87, 2.25, 2.5),
                unit(2, 87, 3.25, 2.5),
                unit(3, 60, 1.0, 1.0),
            ],
        ),
        &data,
    );
    let mut next = frame(8, Some(2), [unit(4, 137, 2.5, 2.5)]);
    next.allies.insert(55, unit(55, 84, 6.0, 1.0));
    let evidence = history.observe(&next, &data);
    assert_eq!(
        (
            evidence.visible,
            evidence.retained,
            evidence.sight_cleared_static
        ),
        (1, 3, 0)
    );
    assert_eq!(
        history.records().map(|r| r.tag).collect::<Vec<_>>(),
        [2, 3, 4]
    );
    assert!(history.records().all(|r| r.first_seen_tick == 4));
}
