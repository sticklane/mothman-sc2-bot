use mothman::owm::EnemyWorkerHistory;
use mothman::world::{Unit, UnitData, UnitType, World};
use serde::Deserialize;
use std::path::Path;
use std::process::Command;

fn enemy(tag: u64, kind: u32, x: f32, y: f32, progress: f32) -> Unit {
    Unit {
        tag,
        kind,
        x,
        y,
        progress,
        health: 40.0,
        ..Unit::default()
    }
}

fn world(tick: u32, visible: impl IntoIterator<Item = Unit>, dead: &[u64]) -> World {
    World {
        tick,
        enemies: visible.into_iter().map(|unit| (unit.tag, unit)).collect(),
        dead_units: dead.to_vec(),
        ..World::default()
    }
}

#[test]
fn handles_reentry_decay_expiry_and_reported_death_without_counting_fog() {
    let data = UnitData::default();
    let mut history = EnemyWorkerHistory::default();
    let a = enemy(1, 84, 20.0, 20.0, 1.0);
    let b = enemy(2, 84, 20.5, 20.0, 1.0);
    let initial = history.observe(&world(0, [a.clone(), b.clone()], &[]), &data);
    assert_eq!(initial.visible_enemy_workers, 2);
    assert_eq!(initial.decayed_seen_enemy_workers, 2.0);
    let c = enemy(3, 84, 20.0, 20.0, 1.0);
    let reentry = history.observe(&world(4, [b, c], &[]), &data);
    assert_eq!(reentry.visible_enemy_workers, 2);
    assert_eq!(reentry.retained_enemy_workers, 2);
    let half = history.observe(&world(2020, [], &[]), &data);
    assert_eq!(half.confirmed_enemy_workers_killed, 0);
    assert_eq!(half.decayed_seen_enemy_workers, 1.0);
    let boundary = history.observe(&world(2468, [], &[]), &data);
    assert_eq!(boundary.retained_enemy_workers, 2);
    let expired = history.observe(&world(2469, [], &[]), &data);
    assert_eq!(expired.retained_enemy_workers, 0);
    assert_eq!(
        history
            .observe(&world(2470, [], &[1, 2, 3, 999]), &data)
            .confirmed_enemy_workers_killed,
        0
    );

    history.observe(&world(0, [a], &[]), &data);
    let dead = history.observe(&world(4, [], &[1, 1, 999]), &data);
    assert_eq!(dead.confirmed_enemy_workers_killed, 1);
    assert_eq!(dead.decayed_seen_enemy_workers, 0.0);
    assert_eq!(
        history
            .observe(&world(8, [], &[1]), &data)
            .confirmed_enemy_workers_killed,
        1
    );
}

#[test]
fn takes_only_real_enemy_tags_and_excludes_drone_foundation_morphs() {
    let mut data = UnitData::default();
    data.units.insert(
        89,
        UnitType {
            structure: true,
            ..UnitType::default()
        },
    );
    let a = enemy(1, 104, 20.0, 20.0, 1.0);
    let b = enemy(2, 116, 30.0, 30.0, 1.0);
    let mut hallucination = enemy(3, 84, 28.0, 28.0, 1.0);
    hallucination.hallucination = true;
    let mule = enemy(4, 268, 30.0, 31.0, 1.0);
    let mut snapshot = world(10, [a, b, hallucination, mule], &[]);
    snapshot.neutral.insert(5, enemy(5, 84, 33.0, 33.0, 1.0));
    snapshot.allies.insert(6, enemy(6, 45, 33.0, 33.0, 1.0));
    let mut history = EnemyWorkerHistory::default();
    assert_eq!(history.observe(&snapshot, &data).visible_enemy_workers, 2);
    let pool = enemy(10, 89, 21.0, 20.0, 0.1);
    let after = history.observe(&world(14, [pool], &[1, 2, 3, 4, 5, 6]), &data);
    assert_eq!(after.confirmed_enemy_workers_killed, 1);
    assert_eq!(after.retained_enemy_workers, 0);
}

#[derive(Deserialize)]
struct RacketFrame {
    frame: u32,
    visible: Vec<(u64, u32, f32, f32, f32)>,
    dead: Vec<u64>,
    decayed: f64,
    kills: u32,
}

#[test]
#[ignore = "requires installed Racket"]
fn worker_history_matches_live_racket_training_inputs() {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/check-owm-worker-history.rkt");
    let output = Command::new("racket").arg(script).output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let frames: Vec<RacketFrame> = serde_json::from_slice(&output.stdout).unwrap();
    let data = UnitData::default();
    let mut history = EnemyWorkerHistory::default();
    for step in frames {
        let world = world(
            step.frame,
            step.visible
                .into_iter()
                .map(|(tag, kind, x, y, p)| enemy(tag, kind, x, y, p)),
            &step.dead,
        );
        let obs = history.observe(&world, &data);
        assert_eq!(
            obs.confirmed_enemy_workers_killed, step.kills,
            "loop {}",
            step.frame
        );
        assert!(
            (obs.decayed_seen_enemy_workers - step.decayed).abs() <= 1e-12,
            "loop {}: Rust {}, Racket {}",
            step.frame,
            obs.decayed_seen_enemy_workers,
            step.decayed
        );
    }
}
