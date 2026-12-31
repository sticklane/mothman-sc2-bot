use mothman::features::Race;
use mothman::owm::{
    EnemyStructureHistory, EnemyWorkerHistory, OwmObservation, OwmScouting, OwmVisibleArmy,
};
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

fn world(tick: u32, units: impl IntoIterator<Item = Unit>, dead_units: Vec<u64>) -> World {
    World {
        tick,
        enemies: units.into_iter().map(|unit| (unit.tag, unit)).collect(),
        dead_units,
        ..World::default()
    }
}

fn data() -> UnitData {
    UnitData {
        units: [18, 20, 21, 27, 59, 61, 70, 86, 89, 133]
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

#[test]
fn live_histories_count_each_site_and_production_mode_once() {
    let mut workers = EnemyWorkerHistory::default();
    let mut structures = EnemyStructureHistory::default();
    let data = data();
    let pads = [(0.0, 0.0), (25.0, 0.0), (50.0, 0.0)];
    let scout = world(
        64,
        [
            unit(1, 59, 0.0, 0.0),
            unit(2, 59, 6.0, 0.0),   // Same resource pad.
            unit(3, 59, 35.0, 30.0), // Off pad.
            unit(4, 36, 25.0, 0.0),  // Flying mode supplied by kind.
            unit(5, 61, 5.0, 6.0),
            unit(6, 20, 6.0, 7.0), // Duplicate gas position across modes.
            unit(7, 21, 2.0, 10.0),
            unit(8, 27, 6.0, 10.0),
            unit(9, 84, 0.0, 1.0),
            unit(10, 84, 1.0, 0.0),
        ],
        vec![],
    );
    structures.observe(&scout, &data);
    let first = OwmScouting::from_histories(workers.observe(&scout, &data), &structures, &pads);
    assert_eq!(first.confirmed_enemy_bases, Some(1));
    assert_eq!(first.confirmed_enemy_gases, 1);
    assert_eq!(first.seen_primary_production, 1);
    assert_eq!(first.seen_tech_production, 1);
    assert_eq!(first.seen_tech_tier, 0.5);
    assert_eq!(first.decayed_seen_enemy_workers, 2.0);

    // Barracks takes a new tag after lift, one worker dies, and the other
    // survives in fog. The only Factory is confirmed destroyed.
    let later = world(2080, [unit(11, 46, 2.0, 10.0)], vec![8, 10]);
    structures.observe(&later, &data);
    let second = OwmScouting::from_histories(workers.observe(&later, &data), &structures, &pads);
    assert_eq!(second.seen_primary_production, 1);
    assert_eq!(second.seen_tech_production, 0);
    assert_eq!(second.seen_tech_tier, 0.0);
    assert_eq!(second.confirmed_enemy_workers_killed, 1);
    assert_eq!(second.decayed_seen_enemy_workers, 0.5);
    assert_eq!(second.direct_evidence().seen_production, Some(1.0));
    assert_eq!(second.direct_evidence().confirmed_bases, Some(1.0));
    assert_eq!(second.direct_evidence().confirmed_gases, Some(1.0));
}

#[test]
fn unscouted_input_does_not_assert_coverage_depletion_or_attrition() {
    let mut workers = EnemyWorkerHistory::default();
    let mut structures = EnemyStructureHistory::default();
    let data = data();
    let empty = world(4, [], vec![]);
    structures.observe(&empty, &data);
    let scouting = OwmScouting::from_histories(workers.observe(&empty, &data), &structures, &[]);
    let direct = scouting.direct_evidence();
    assert_eq!(direct.confirmed_bases, None);
    assert_eq!(direct.confirmed_gases, None);
    assert_eq!(direct.seen_production, None);
    assert_eq!(direct.visible_army_weighted, None);
    assert!(!direct.scouted_enemy_main);

    let seen = world(
        8,
        [
            unit(1, 59, 0.0, 0.0),
            unit(2, 133, 2.0, 8.0),
            unit(3, 70, 6.0, 8.0),
        ],
        vec![],
    );
    structures.observe(&seen, &data);
    let scouting = OwmScouting::from_histories(workers.observe(&seen, &data), &structures, &[]);
    let mut observation = OwmObservation {
        game_loop: seen.tick,
        our_race: Race::Terran,
        enemy_race: Race::Protoss,
        our_workers: 12.0,
        our_bases: 1.0,
        our_weighted_army: 0.0,
        own_resources_lost: 0.0,
        confirmed_enemy_resources_killed: 75.0,
        confirmed_enemy_workers_killed: 0.0,
        seen_zerg_foundations: 0.0,
        confirmed_enemy_bases: 1.0,
        recent_empty_pads: 1.0,
        stale_unscouted_pads: 3.0,
        confirmed_enemy_gases: 0.0,
        confirmed_or_depleted_gas: 125.0,
        decayed_seen_enemy_workers: 0.0,
        seen_primary_production: 0.0,
        seen_tech_production: 0.0,
        seen_tech_tier: 0.0,
        seen_enemy_upgrades: 1.0,
        visible_weighted_army: 0.0,
        visible_unweighted_army: 0.0,
        retained_weighted_army: 0.0,
        home_staleness_seconds: 0.0,
        contact_staleness_seconds: 0.0,
        natural_delay_seconds: 0.0,
        third_delay_seconds: 0.0,
        early_aggression: 0.0,
        scouted_enemy_main: false,
    };
    scouting.apply_to(&mut observation);
    scouting.apply_to(&mut observation);
    assert_eq!(
        observation.features()[20..24],
        [1.0 / 8.0, 0.0, 1.0, 1.0 / 6.0]
    );
    assert_eq!(observation.confirmed_enemy_bases, 1.0);
    assert_eq!(observation.recent_empty_pads, 1.0);
    assert_eq!(observation.confirmed_or_depleted_gas, 125.0);
    assert_eq!(observation.confirmed_enemy_resources_killed, 75.0);
    let army = OwmVisibleArmy {
        weighted: 250.0,
        unweighted: 200.0,
        valued_contacts: 1,
        unvalued_contacts: 0,
    };
    army.apply_to(&mut observation);
    assert_eq!(observation.visible_weighted_army, 250.0);
    assert_eq!(observation.visible_unweighted_army, 200.0);
    assert_eq!(observation.retained_weighted_army, 250.0);
    observation.retained_weighted_army = 400.0;
    army.apply_to(&mut observation);
    assert_eq!(observation.retained_weighted_army, 400.0);
}

#[test]
fn race_identification_requires_unambiguous_live_economic_evidence() {
    let mut data = data();
    data.units.get_mut(&59).unwrap().race = 3;
    for (kind, race) in [(45, 1), (104, 2), (84, 3), (48, 1)] {
        data.units.insert(
            kind,
            UnitType {
                race,
                ..UnitType::default()
            },
        );
    }
    let seen = |tag, kind| Unit {
        health: 10.,
        ..unit(tag, kind, 7., 10.)
    };
    for (kind, expected) in [
        (45, "Terran"),
        (104, "Zerg"),
        (84, "Protoss"),
        (59, "Protoss"),
    ] {
        let w = world(40, [seen(1, kind)], vec![]);
        assert_eq!(
            format!("{:?}", OwmScouting::observed_race(&w, &data).unwrap()),
            expected
        );
    }
    let mut probe = seen(1, 84);
    probe.hallucination = true;
    for w in [
        World::default(),
        world(40, [probe, seen(2, 48)], vec![]),
        world(40, [seen(1, 45)], vec![1]),
        world(40, [seen(1, 45), seen(2, 59)], vec![]),
    ] {
        assert!(OwmScouting::observed_race(&w, &data).is_none());
    }
}
