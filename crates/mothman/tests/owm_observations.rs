use mothman::features::Race;
use mothman::owm::{OwmObservation, OwmPrediction, OwmStateNet};
use serde_json::Value;
use std::path::Path;
use std::process::Command;

fn racket(script: &str, args: &[&str]) -> Vec<u8> {
    let script = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tools")
        .join(script);
    let output = Command::new("racket")
        .arg(script)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

fn observation(input: &Value) -> OwmObservation {
    let f = |key: &str| {
        input[key]
            .as_f64()
            .unwrap_or_else(|| panic!("missing {key}"))
    };
    let race = |key: &str| match input[key].as_str().unwrap() {
        "Zerg" => Race::Zerg,
        "Terran" => Race::Terran,
        "Protoss" => Race::Protoss,
        "Unknown" => Race::Unknown,
        other => panic!("invalid race: {other}"),
    };
    OwmObservation {
        game_loop: f("frame") as u32,
        our_race: race("our-race"),
        enemy_race: race("enemy-race"),
        our_workers: f("our-workers"),
        our_bases: f("our-bases"),
        our_weighted_army: f("our-army-val-weighted"),
        own_resources_lost: f("own-total-resources-lost"),
        confirmed_enemy_resources_killed: f("confirmed-enemy-resources-killed"),
        confirmed_enemy_workers_killed: f("confirmed-enemy-workers-killed"),
        seen_zerg_foundations: f("seen-zerg-foundation-bldgs"),
        confirmed_enemy_bases: f("confirmed-enemy-bases"),
        recent_empty_pads: f("recent-confirmed-empty-pads"),
        stale_unscouted_pads: f("stale-unscouted-pads"),
        confirmed_enemy_gases: f("confirmed-enemy-gases"),
        confirmed_or_depleted_gas: f("confirmed-or-depleted-gas"),
        decayed_seen_enemy_workers: f("decayed-seen-enemy-workers"),
        seen_primary_production: f("seen-primary-prod"),
        seen_tech_production: f("seen-tech-prod"),
        seen_tech_tier: f("seen-tech-tier"),
        seen_enemy_upgrades: f("seen-enemy-upgrades"),
        visible_weighted_army: f("visible-enemy-army-val-weighted"),
        visible_unweighted_army: f("visible-unweighted"),
        retained_weighted_army: f("fog-retained-army-val-weighted"),
        home_staleness_seconds: f("dt-since-enemy-main-or-nat-seen"),
        contact_staleness_seconds: f("dt-since-enemy-combat-seen"),
        natural_delay_seconds: f("nat-delay-sec"),
        third_delay_seconds: f("third-delay-sec"),
        early_aggression: f("early-aggro-signal"),
        scouted_enemy_main: input["scouted-main"].as_bool().unwrap(),
    }
}

fn prediction_array(p: OwmPrediction) -> [f64; 12] {
    let [bio, mech, siege, harass, capital] = p.clade_shares;
    [
        p.workers,
        p.bases,
        p.gases,
        p.army_weighted_p50,
        p.army_weighted_p80,
        p.army_unweighted_p50,
        p.upgrades,
        bio,
        mech,
        siege,
        harass,
        capital,
    ]
}

fn assert_parity(name: &str, category: &str, actual: &[f64], expected: &Value) {
    let expected = expected.as_array().unwrap();
    assert_eq!(actual.len(), expected.len());
    for (index, (&obs, value)) in actual.iter().zip(expected).enumerate() {
        let want = value.as_f64().unwrap();
        let tolerance = 1e-12 * want.abs().max(1.0);
        assert!(
            (obs - want).abs() <= tolerance,
            "{name} {category}[{index}]: Rust {obs}, Racket {want}"
        );
    }
}

#[test]
#[ignore = "requires installed Racket"]
fn typed_live_input_and_prediction_match_racket() {
    let cases: Value = serde_json::from_slice(&racket("check-owm-observations.rkt", &[])).unwrap();
    let net = OwmStateNet::from_bytes(&racket("export-owm.rkt", &["weights"])).unwrap();
    let mut nonzero_physics = 0;
    for case in cases.as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let obs = observation(&case["input"]);
        let features = obs.features();
        nonzero_physics += usize::from(features[30] > 0.0);
        assert_parity(name, "feature", &features, &case["features"]);
        assert_parity(
            name,
            "prediction",
            &prediction_array(net.predict_observation(&obs)),
            &case["prediction"],
        );
    }
    assert!(nonzero_physics > 0);
}

#[test]
fn visible_floor_stays_separate_from_retained_army_and_unknown_race_is_the_live_prior() {
    let obs = OwmObservation {
        game_loop: 4032,
        our_race: Race::Protoss,
        enemy_race: Race::Unknown,
        our_workers: 110.0,
        our_bases: 2.0,
        our_weighted_army: 400.0,
        own_resources_lost: 0.0,
        confirmed_enemy_resources_killed: 40.0,
        confirmed_enemy_workers_killed: 0.0,
        seen_zerg_foundations: 5.0,
        confirmed_enemy_bases: 1.0,
        recent_empty_pads: 0.0,
        stale_unscouted_pads: 2.0,
        confirmed_enemy_gases: 0.0,
        confirmed_or_depleted_gas: 0.0,
        decayed_seen_enemy_workers: 5.5,
        seen_primary_production: 2.0,
        seen_tech_production: 3.0,
        seen_tech_tier: 0.5,
        seen_enemy_upgrades: 1.0,
        visible_weighted_army: 0.0,
        visible_unweighted_army: 0.0,
        retained_weighted_army: 600.0,
        home_staleness_seconds: 20.0,
        contact_staleness_seconds: 40.0,
        natural_delay_seconds: 3.0,
        third_delay_seconds: 0.0,
        early_aggression: 0.2,
        scouted_enemy_main: true,
    };
    let x = obs.features();
    assert_eq!(x[0..6], [0.0, 0.0, 1.0, 0.0, 1.0, 0.0]);
    assert_eq!(x[6], 0.2);
    assert_eq!(x[7], 1.25);
    assert_eq!(x[13], 0.0);
    assert_eq!(x[24], 0.0);
    assert!(x[25] > 0.0);
    let direct = obs.direct_evidence();
    assert_eq!(direct.visible_army_weighted, Some(0.0));
    assert_eq!(direct.seen_production, Some(5.0));
    assert!(direct.scouted_enemy_main);
}
