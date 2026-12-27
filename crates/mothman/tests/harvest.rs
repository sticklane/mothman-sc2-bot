use std::collections::HashSet;

use mothman::{
    actions::{Action, Target},
    economy::{WorkerRace, idle_mining_orders},
    world::{Order, Unit, World},
};

fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
    Unit {
        tag,
        kind,
        x,
        y,
        health: 45.0,
        progress: 1.0,
        ..Unit::default()
    }
}

fn patch(tag: u64, x: f32, y: f32) -> Unit {
    Unit {
        mineral_contents: 600,
        ..unit(tag, 341, x, y)
    }
}

fn order(ability: u32, target: u64) -> Order {
    Order {
        ability,
        target,
        point: None,
    }
}

fn world(allies: impl IntoIterator<Item = Unit>, neutral: impl IntoIterator<Item = Unit>) -> World {
    World {
        allies: allies.into_iter().map(|u| (u.tag, u)).collect(),
        neutral: neutral.into_iter().map(|u| (u.tag, u)).collect(),
        ..World::default()
    }
}

fn gather(tag: u64, mineral: u64) -> Action {
    Action::UnitCommand {
        ability: 3666,
        target: Target::Unit(mineral),
        tags: vec![tag],
        queue: false,
    }
}

#[test]
fn remote_wall_builder_yields_the_lowered_door_without_stealing_other_jobs() {
    let scv = |tag, x| Unit {
        radius: 0.375,
        ..unit(tag, 45, x, 0.)
    };
    let mut w = world(
        [
            unit(1, 18, 0., 0.),
            unit(2, 47, 16., 0.),
            scv(3, 17.05),
            scv(4, 17.375),
            Unit {
                orders: vec![order(16, 0)],
                ..scv(5, 16.)
            },
            scv(6, 16.),
        ],
        [patch(8, -5., 0.)],
    );
    let jobs = |w: &World| idle_mining_orders(w, WorkerRace::Terran, &HashSet::from([6]));
    assert!(jobs(&w).is_empty());
    w.wall = Some(mothman::world::Wall {
        supply: vec![(16., 0.)],
        production: vec![],
        gap: None,
        passage: vec![(19.5, 0.5), (12.5, 0.5)],
    });
    assert_eq!(jobs(&w), [gather(3, 8)]);
    w.allies.get_mut(&2).unwrap().kind = 19;
    assert!(jobs(&w).is_empty());
    w.allies.get_mut(&2).unwrap().kind = 47;
    let mut full = w.clone();
    for tag in 9..12 {
        full.allies.insert(
            tag,
            Unit {
                orders: vec![order(3666, 8)],
                ..scv(tag, 2.)
            },
        );
    }
    assert!(jobs(&full).is_empty());
    w.allies.insert(1, unit(1, 18, 80., 80.));
    w.neutral.insert(8, patch(8, 75., 80.));
    assert!(jobs(&w).is_empty());
}

#[test]
fn completed_builders_and_new_workers_return_to_owned_lines_across_races() {
    for (race, worker, hall) in [
        (WorkerRace::Terran, 45, 132),
        (WorkerRace::Protoss, 84, 59),
        (WorkerRace::Zerg, 104, 100),
    ] {
        let world = world(
            [
                unit(1, hall, 40.0, 40.0),
                unit(10, worker, 36.0, 39.0),
                unit(11, worker, 41.0, 38.0),
                Unit {
                    orders: vec![order(3666, 20)],
                    ..unit(12, worker, 37.0, 39.0)
                },
                Unit {
                    orders: vec![order(319, 0)],
                    ..unit(13, worker, 38.0, 39.0)
                },
                unit(14, worker, 37.0, 39.0),
                unit(15, worker, 80.0, 82.0),
            ],
            [
                patch(20, 34.0, 40.0),
                patch(21, 34.0, 42.0),
                patch(22, 82.0, 82.0),
            ],
        );
        assert_eq!(
            idle_mining_orders(&world, race, &HashSet::from([14])),
            [gather(10, 21), gather(11, 20)]
        );
    }
}

#[test]
fn visible_and_proposed_jobs_share_mineral_slots_without_counting_one_worker_twice() {
    let world = world(
        [
            unit(1, 18, 40.0, 40.0),
            Unit {
                orders: vec![order(296, 1), order(295, 20), order(295, 20)],
                ..unit(2, 45, 36.0, 40.0)
            },
            Unit {
                orders: vec![order(1, 20)],
                ..unit(3, 45, 37.0, 40.0)
            },
            unit(4, 45, 37.0, 40.0),
            unit(5, 45, 37.0, 40.0),
            unit(6, 45, 37.0, 40.0),
            unit(7, 45, 37.0, 40.0),
            unit(8, 45, 37.0, 40.0),
        ],
        [patch(20, 34.0, 40.0), patch(21, 33.0, 40.0)],
    );
    assert_eq!(
        idle_mining_orders(&world, WorkerRace::Terran, &HashSet::new()),
        [gather(4, 21), gather(5, 21), gather(6, 20), gather(7, 21)]
    );
}

#[test]
fn ignores_invalid_workers_and_minerals_and_uses_only_the_workers_local_base() {
    let mut world = world(
        [
            unit(1, 59, 40.0, 40.0),
            unit(2, 59, 70.0, 70.0),
            Unit {
                progress: 0.7,
                ..unit(3, 59, 100.0, 100.0)
            },
            Unit {
                flying: true,
                ..unit(4, 59, 130.0, 130.0)
            },
            unit(10, 84, 39.0, 39.0),
            unit(11, 84, 70.0, 68.0),
            unit(12, 84, 100.0, 100.0),
            unit(13, 84, 130.0, 130.0),
            Unit {
                hallucination: true,
                ..unit(14, 84, 40.0, 40.0)
            },
            Unit {
                orders: vec![order(299, 1)],
                ..unit(15, 84, 40.0, 40.0)
            },
            Unit {
                health: 0.0,
                ..unit(16, 84, 40.0, 40.0)
            },
            unit(17, 84, 40.0, 40.0),
            Unit {
                progress: 0.8,
                ..unit(18, 84, 40.0, 40.0)
            },
            unit(19, 45, 40.0, 40.0),
        ],
        [
            patch(20, 35.0, 40.0),
            patch(21, 65.0, 70.0),
            patch(22, 95.0, 100.0),
            patch(23, 125.0, 130.0),
            Unit {
                mineral_contents: 0,
                ..patch(24, 41.0, 40.0)
            },
            patch(25, 40.0, 41.0),
        ],
    );
    world.dead_units = vec![17, 25];
    assert_eq!(
        idle_mining_orders(&world, WorkerRace::Protoss, &HashSet::new()),
        [gather(10, 20), gather(11, 21)]
    );
    world.allies.remove(&1);
    assert_eq!(
        idle_mining_orders(&world, WorkerRace::Protoss, &HashSet::new()),
        [gather(11, 21)]
    );
}
