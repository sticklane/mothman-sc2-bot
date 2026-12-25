use mothman::world::World;
use serde_json::{Value, json};
use std::{env, fs, process::Command};

#[test]
fn score_preserves_perspective_and_missing_values() {
    // Python s2clientprotocol serialized this ResponseObservation with a
    // player-two score, explicit zeroes, missing fields and an empty category.
    let payload = [
        82, 113, 26, 111, 10, 2, 8, 2, 34, 101, 48, 1, 56, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 1, 66, 86, 45, 0, 0, 251, 66, 53, 0, 0, 0, 0, 114, 25, 13, 0, 0, 64, 65, 21, 0, 128,
        200, 66, 29, 0, 0, 200, 65, 37, 0, 0, 136, 65, 45, 0, 0, 0, 0, 122, 5, 21, 0, 0, 0, 66,
        130, 1, 5, 29, 0, 0, 72, 66, 138, 1, 0, 194, 1, 15, 13, 0, 0, 3, 66, 21, 0, 0, 128, 64, 29,
        0, 0, 0, 0, 202, 1, 10, 13, 0, 0, 64, 65, 29, 0, 0, 32, 64, 42, 0, 72, 123,
    ];
    let world = World::decode(&payload, 1).unwrap();
    assert_eq!(world.tick, 123);
    assert_eq!(
        json!(world.score),
        json!({
            "player_id": 2,
            "score_type": 1,
            "total": -1,
            "killed_value_units": 125.5,
            "killed_value_structures": 0.0,
            "collected_minerals": null, "collected_vespene": null,
            "killed_minerals": {"none": 12.0, "army": 100.25, "economy": 25.0, "technology": 17.0, "upgrade": 0.0},
            "killed_vespene": {"none": null, "army": 32.0, "economy": null, "technology": null, "upgrade": null},
            "lost_minerals": {"none": null, "army": null, "economy": 50.0, "technology": null, "upgrade": null},
            "lost_vespene": {"none": null, "army": null, "economy": null, "technology": null, "upgrade": null},
            "friendly_fire_minerals": null,
            "friendly_fire_vespene": null,
            "total_damage_dealt": {"life": 32.75, "shields": 4.0, "energy": 0.0},
            "total_healed": null,
            "total_damage_taken": {"life": 12.0, "shields": null, "energy": 2.5}
        })
    );
}

#[test]
fn healing_distinguishes_reported_zero_from_missing() {
    // Python s2clientprotocol Response with only life and shield healing.
    let payload = [
        82, 27, 26, 25, 10, 2, 8, 1, 34, 15, 66, 13, 210, 1, 10, 13, 0, 0, 42, 66, 21, 0, 0, 0, 0,
        42, 0, 72, 1,
    ];
    let score = World::decode(&payload, 1).unwrap().score.unwrap();
    let healed = score.total_healed.unwrap();
    assert_eq!(healed.life, Some(42.5));
    assert_eq!(healed.shields, Some(0.0));
    assert_eq!(healed.energy, None);
}

#[test]
fn score_remains_absent_in_a_raw_observation_without_score() {
    let raw_only = [0x52, 6, 0x1a, 4, 0x2a, 0, 0x48, 1];
    assert!(World::decode(&raw_only, 1).unwrap().score.is_none());
}

#[test]
#[ignore = "requires MOTHMAN_TIMELINE and PYTHONPATH with s2clientprotocol"]
fn captured_scores_match_python() {
    let timeline = env::var("MOTHMAN_TIMELINE").unwrap();
    let oracle = Command::new("python3")
        .args(["-c", include_str!("score_oracle.py"), &timeline])
        .env("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
        .output()
        .unwrap();
    assert!(
        oracle.status.success(),
        "{}",
        String::from_utf8_lossy(&oracle.stderr)
    );
    let expected: Value = serde_json::from_slice(&oracle.stdout).unwrap();
    let records = expected.as_array().unwrap();
    assert!(!records.is_empty());
    let mut nonzero = 0;
    for record in records {
        let path = record["path"].as_str().unwrap();
        let world = World::decode(&fs::read(path).unwrap(), 0).unwrap();
        assert_eq!(json!(world.score), record["score"], "{path}");
        if world
            .score
            .as_ref()
            .and_then(|score| score.killed_value_units)
            .unwrap_or(0.0)
            > 0.0
        {
            nonzero += 1;
        }
    }
    assert!(nonzero > 0);
}
