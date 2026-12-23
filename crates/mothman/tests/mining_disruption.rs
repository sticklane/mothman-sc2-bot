use mothman::{
    economy::MiningDisruption,
    world::{Order, PlayerScore, Unit, World},
};

#[test]
fn measures_score_and_distinguishes_idle_missing_and_dead_worker_loops() {
    let unit = |tag, kind, x| Unit {
        tag,
        kind,
        x,
        health: 40.0,
        progress: 1.0,
        ..Unit::default()
    };
    let mut world = World::default();
    world.allies.insert(1, unit(1, 59, 0.0));
    world.allies.insert(2, unit(2, 84, 1.0));
    world.neutral.insert(
        3,
        Unit {
            mineral_contents: 100,
            ..unit(3, 341, 5.0)
        },
    );
    world.score = Some(PlayerScore {
        player_id: Some(1),
        score_type: Some(1),
        collected_minerals: Some(20.0),
        ..PlayerScore::default()
    });
    let mut report = MiningDisruption::start(&world, 84);
    world.tick = 4;
    world.allies.get_mut(&2).unwrap().orders.push(Order {
        ability: 298,
        target: 3,
        ..Order::default()
    });
    report.observe(&world);
    world.tick = 8;
    world.allies.remove(&2);
    report.observe(&world);
    world.tick = 12;
    world.dead_units.push(2);
    report.observe(&world);
    world.tick = 16;
    world.dead_units.clear();
    world.score.as_mut().unwrap().collected_minerals = Some(25.0);
    report.observe(&world);
    let row = serde_json::to_value(&report).unwrap();
    for field in ["gathering", "idle", "missing", "confirmed_dead"] {
        assert_eq!(row["worker_loops"][field], 4);
    }
    assert_eq!(row["collected_minerals_delta"], 5.0);
    assert_eq!(row["income_source"], "player_collection_score");
    world.tick = 20;
    world.score.as_mut().unwrap().collected_minerals = Some(12.0);
    report.observe(&world);
    let row = serde_json::to_value(&report).unwrap();
    assert!(row["collected_minerals_delta"].is_null());
    assert_eq!(row["income_source"], "net_mineral_bank_change");
}
