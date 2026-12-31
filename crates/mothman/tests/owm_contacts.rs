use mothman::features::Race;
use mothman::owm::{OwmContactHistory, OwmObservation};
use mothman::world::{Unit, UnitData, UnitType, World};

fn world(tick: u32, kinds: &[u32]) -> World {
    World {
        tick,
        enemies: kinds
            .iter()
            .enumerate()
            .map(|(index, &kind)| {
                let tag = index as u64 + 1;
                (
                    tag,
                    Unit {
                        tag,
                        kind,
                        health: 40.0,
                        ..Unit::default()
                    },
                )
            })
            .collect(),
        ..World::default()
    }
}

fn marine_data(vespene_cost: u32) -> UnitData {
    UnitData {
        units: [(
            48,
            UnitType {
                mineral_cost: 50,
                vespene_cost,
                ..UnitType::default()
            },
        )]
        .into(),
        ..UnitData::default()
    }
}

#[test]
fn air_investment_tracks_unique_airframes_in_fog_until_death_or_expiry() {
    let mut history = OwmContactHistory::default();
    let mut data = marine_data(0);
    data.units.insert(
        496,
        UnitType {
            ground_range: 10.,
            mineral_cost: 250,
            vespene_cost: 175,
            ..Default::default()
        },
    );
    let mut seen = world(4, &[496, 496, 496, 48]);
    for tag in 1..=3 {
        seen.enemies.get_mut(&tag).unwrap().flying = true;
    }
    seen.enemies.get_mut(&3).unwrap().hallucination = true;
    history.observe(&seen, &data);
    seen.tick = 8;
    history.observe(&seen, &data);
    assert_eq!(
        history.retained_air_attackers().collect::<Vec<_>>(),
        [(496, 425); 2]
    );
    let mut fog = world(12, &[]);
    fog.dead_units.push(1);
    history.observe(&fog, &data);
    assert_eq!(
        history.retained_air_attackers().collect::<Vec<_>>(),
        [(496, 425)]
    );
    fog.tick = 16;
    fog.dead_units.push(2);
    fog.dead_units.push(4);
    history.observe(&fog, &data);
    assert_eq!(history.retained_air_attackers().count(), 0);
    assert_eq!(history.retained_unweighted(), 0.);
    assert_eq!(history.recent_air_types().collect::<Vec<_>>(), [496]);
    history.observe(&world(3000, &[]), &data);
    assert_eq!(history.retained_air_attackers().count(), 0);
    assert_eq!(history.recent_air_types().count(), 0);
}

#[test]
fn tracks_military_sightings_separately_from_valuation_and_empty_frames() {
    let mut history = OwmContactHistory::default();
    let data = UnitData {
        units: [48, 54]
            .into_iter()
            .map(|kind| {
                (
                    kind,
                    UnitType {
                        mineral_cost: 50,
                        ..UnitType::default()
                    },
                )
            })
            .collect(),
        ..UnitData::default()
    };
    assert_eq!(history.staleness_seconds(), None);
    history.observe(&world(8, &[999_999]), &data);
    assert_eq!(history.current().unvalued_contacts, 1);
    assert_eq!(history.last_contact_tick(), None);

    history.observe(&world(16, &[54]), &data);
    assert_eq!(history.current().valued_contacts, 1);
    assert_eq!(history.last_contact_tick(), None);

    history.observe(&world(24, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(24));
    assert_eq!(history.staleness_seconds(), Some(0.0));

    history.observe(&world(248, &[]), &data);
    assert_eq!(history.current().valued_contacts, 0);
    assert_eq!(history.current().unvalued_contacts, 0);
    assert_eq!(history.staleness_seconds(), Some(10.0));

    history.observe(&world(252, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(252));
    history.observe(&world(0, &[]), &data);
    assert_eq!(history.last_contact_tick(), None);
    assert_eq!(history.staleness_seconds(), None);
}

#[test]
fn fog_cells_and_reported_deaths_do_not_refresh_the_clock() {
    let data = marine_data(0);
    let mut history = OwmContactHistory::default();
    history.observe(&world(8, &[48]), &data);

    // Outer observation containing a one-cell raw MapState with value 1 (fog).
    let fog = [
        82, 19, 26, 17, 42, 15, 26, 13, 10, 11, 8, 8, 18, 4, 8, 1, 16, 1, 26, 1, 1,
    ];
    let mut frame = world(12, &[48]);
    frame.visibility_map = World::decode(&fog, 1).unwrap().visibility_map;
    assert_eq!(frame.visibility(0.0, 0.0), Some(1));
    history.observe(&frame, &data);
    assert_eq!(history.last_contact_tick(), Some(8));
    assert_eq!(history.current().valued_contacts, 0);
    assert_eq!(history.retained_weighted(), 50.0);

    let mut death = world(16, &[48]);
    death.dead_units.push(1);
    history.observe(&death, &data);
    assert_eq!(history.retained_unweighted(), 0.0);
    assert_eq!(history.last_contact_tick(), Some(8));
    assert_eq!(history.retained_weighted(), 0.0);

    history.observe(&world(20, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(8));
    assert_eq!(history.current().valued_contacts, 0);
    assert_eq!(history.retained_weighted(), 0.0);

    history.observe(&world(0, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(0));
    assert_eq!(history.retained_weighted(), 50.0);
}

#[test]
fn reentry_refreshes_a_single_contact_through_the_retention_boundary() {
    let data = marine_data(0);
    let mut history = OwmContactHistory::default();
    history.observe(&world(8, &[48]), &data);
    history.observe(&world(120, &[]), &data);
    assert_eq!(history.retained_weighted(), 50.0);
    assert_eq!(history.staleness_seconds(), Some(5.0));
    assert_eq!(history.retained_unweighted(), 50.0);
    assert_eq!(history.unseen_count(), 1);

    history.observe(&world(232, &[48]), &data);
    history.observe(&world(232, &[48]), &data);
    assert_eq!(history.retained_weighted(), 50.0);
    assert_eq!(history.last_contact_tick(), Some(232));
    assert_eq!(history.unseen_count(), 0);
    assert_eq!(history.staleness_seconds(), Some(0.0));

    history.observe(&world(232 + 2464, &[]), &data);
    assert_eq!(history.current().valued_contacts, 0);
    assert_eq!(history.retained_weighted(), 50.0);
    assert_eq!(history.staleness_seconds(), Some(110.0));

    history.observe(&world(232 + 2465, &[]), &data);
    assert_eq!(history.retained_weighted(), 0.0);
    assert_eq!(history.last_contact_tick(), Some(232));
}

#[test]
fn observation_distinguishes_visible_prices_from_rounded_retained_value() {
    // Synthetic odd gas cost puts aggregate valuations on both sides of a tie.
    let data = marine_data(3);
    let mut history = OwmContactHistory::default();
    history.observe(&world(8, &[48]), &data);
    assert_eq!(history.retained_weighted(), 54.0);

    history.observe(&world(12, &[48, 48]), &data);
    assert_eq!(history.retained_weighted(), 109.0);
    assert_eq!(history.retained_unweighted(), 106.0);
    history.observe(&world(16, &[48, 48, 48]), &data);
    assert_eq!(history.retained_weighted(), 164.0);
    history.observe(&world(20, &[48]), &data);

    let mut observation = OwmObservation {
        game_loop: 20,
        our_race: Race::Terran,
        enemy_race: Race::Terran,
        our_workers: 0.0,
        our_bases: 0.0,
        our_weighted_army: 0.0,
        own_resources_lost: 0.0,
        confirmed_enemy_resources_killed: 0.0,
        confirmed_enemy_workers_killed: 0.0,
        seen_zerg_foundations: 0.0,
        confirmed_enemy_bases: 0.0,
        recent_empty_pads: 0.0,
        stale_unscouted_pads: 0.0,
        confirmed_enemy_gases: 0.0,
        confirmed_or_depleted_gas: 0.0,
        decayed_seen_enemy_workers: 0.0,
        seen_primary_production: 0.0,
        seen_tech_production: 0.0,
        seen_tech_tier: 0.0,
        seen_enemy_upgrades: 0.0,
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
    history.apply_to(&mut observation);
    assert_eq!(observation.visible_weighted_army, 54.5);
    assert_eq!(observation.visible_unweighted_army, 53.0);
    assert_eq!(observation.retained_weighted_army, 164.0);

    history.observe(&world(0, &[]), &data);
    assert_eq!(history.retained_weighted(), 0.0);
}

#[test]
#[ignore = "requires installed Racket"]
fn combat_memory_matches_live_racket_predictor_inputs() {
    #[derive(serde::Deserialize)]
    struct Frame {
        tick: u32,
        units: Vec<(u64, u32)>,
        dead: Vec<u64>,
        retained: f64,
    }
    let output = std::process::Command::new("racket")
        .arg(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tools/check-owm-contact-history.rkt"
        ))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let frames: Vec<Frame> = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(frames.len(), 7);
    let mut data = marine_data(0);
    data.units.insert(
        51,
        UnitType {
            mineral_cost: 100,
            vespene_cost: 25,
            ..UnitType::default()
        },
    );
    let mut history = OwmContactHistory::default();
    for frame in frames {
        let mut obs = world(frame.tick, &[]);
        obs.dead_units = frame.dead;
        for (tag, kind) in frame.units {
            obs.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 40.,
                    ..Unit::default()
                },
            );
        }
        history.observe(&obs, &data);
        assert_eq!(
            history.retained_weighted(),
            frame.retained,
            "tick {}",
            frame.tick
        );
    }
}

#[test]
fn modes_keep_one_investment_and_transports_remain_visible() {
    let mut data = UnitData::default();
    for (kind, minerals, gas) in [
        (33, 150, 125),
        (32, 150, 125),
        (105, 25, 0),
        (119, 25, 0),
        (54, 100, 100),
    ] {
        data.units.insert(
            kind,
            UnitType {
                mineral_cost: minerals,
                vespene_cost: gas,
                ..UnitType::default()
            },
        );
    }
    let mut history = OwmContactHistory::default();
    history.observe(&world(4, &[33, 105, 105, 54]), &data);
    // A Medivac is visible investment. The capture does not supply its cargo.
    assert_eq!(history.current().weighted, 637.5);
    assert_eq!(history.retained_weighted(), 388.);
    history.observe(&world(8, &[32, 119, 105]), &data);
    assert_eq!(history.retained_weighted(), 388.);
    assert_eq!(history.unseen_count(), 0);
    history.observe(&world(12, &[]), &data);
    assert_eq!(history.unseen_count(), 3);
    assert_eq!(history.retained_weighted(), 388.);
}

#[test]
fn retained_prices_come_from_the_observed_patch() {
    for (minerals, gas, value) in [(125, 50, 200.), (150, 100, 300.)] {
        let mut history = OwmContactHistory::default();
        let mut data = UnitData::default();
        data.units.insert(
            692,
            UnitType {
                mineral_cost: minerals,
                vespene_cost: gas,
                ..UnitType::default()
            },
        );
        history.observe(&world(4, &[692]), &data);
        assert_eq!(history.current().weighted, value);
        history.observe(&world(8, &[]), &data);
        assert_eq!(history.retained_weighted(), value);
    }
}
