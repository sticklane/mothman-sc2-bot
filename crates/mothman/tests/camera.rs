use mothman::camera::CameraTour;
use mothman::world::{Unit, World};

fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
    Unit {
        tag,
        kind,
        x,
        y,
        health: 50.0,
        ..Unit::default()
    }
}

#[test]
fn each_hall_and_each_separate_field_cluster_gets_a_turn() {
    let mut world = World::default();
    for u in [
        unit(20, 59, 6.0, 6.0),
        unit(10, 134, 8.0, 6.0), // Nearby hall still gets its own visit.
        unit(2, 84, 7.0, 6.0),   // Worker is covered by the first hall visit.
        unit(3, 311, 35.0, 10.0),
        unit(5, 311, 39.0, 12.0),
    ] {
        world.allies.insert(u.tag, u);
    }
    world.enemies.insert(1, unit(1, 49, 37.0, 10.0));
    world.enemies.insert(7, unit(7, 49, 61.0, 20.0));
    let mut camera = CameraTour::default();
    for (tick, point) in [
        (0, (8.0, 6.0, 0.0)),
        (1, (6.0, 6.0, 0.0)),
        (2, (37.0, 10.0, 0.0)),
        (3, (61.0, 20.0, 0.0)),
        (4, (8.0, 6.0, 0.0)),
    ] {
        world.tick = tick;
        assert_eq!(camera.step(&world), Some(point));
        assert_eq!(camera.step(&world), None);
    }
}

#[test]
fn pending_anchors_follow_current_positions_and_drop_lost_contacts() {
    let mut world = World::default();
    world.allies.insert(1, unit(1, 86, 5.0, 5.0));
    world.enemies.insert(2, unit(2, 49, 40.0, 40.0));
    world.enemies.insert(3, unit(3, 49, 60.0, 60.0));
    world.neutral.insert(4, unit(4, 49, 30.0, 30.0));
    let mut camera = CameraTour::default();
    assert_eq!(camera.step(&world), Some((5.0, 5.0, 0.0)));

    world.tick = 1;
    let disappeared = world.enemies.remove(&2).unwrap();
    world.neutral.insert(2, disappeared);
    world.enemies.get_mut(&3).unwrap().x = 62.0;
    assert_eq!(camera.step(&world), Some((62.0, 60.0, 0.0)));

    world.tick = 2;
    world.allies.clear();
    world.enemies.get_mut(&3).unwrap().cloak = 1;
    assert_eq!(camera.step(&world), None);
}

#[test]
fn restarts_at_the_first_hall_when_the_match_clock_rewinds() {
    let mut world = World {
        tick: 30,
        ..World::default()
    };
    world.allies.insert(1, unit(1, 18, 5.0, 5.0));
    world.allies.insert(2, unit(2, 130, 15.0, 15.0));
    let mut camera = CameraTour::default();
    assert_eq!(camera.step(&world), Some((5.0, 5.0, 0.0)));
    world.tick = 31;
    assert_eq!(camera.step(&world), Some((15.0, 15.0, 0.0)));
    world.tick = 12;
    assert_eq!(camera.step(&world), Some((5.0, 5.0, 0.0)));
}
