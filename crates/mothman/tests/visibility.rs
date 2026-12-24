use mothman::world::World;
use serde::Deserialize;
use std::{env, fs, process::Command};

fn message(tag: u8, body: &[u8]) -> Vec<u8> {
    assert!(body.len() < 128);
    let mut data = vec![(tag << 3) | 2, body.len() as u8];
    data.extend_from_slice(body);
    data
}

fn observation(visibility: Option<(u8, u8, u8, &[u8])>) -> World {
    // Visible enemy at the origin, even when a test grid marks that cell unseen.
    let mut raw = message(2, &[8, 1, 16, 4, 24, 55, 32, 33, 40, 2, 50, 0]);
    if let Some((bpp, width, height, pixels)) = visibility {
        let mut image = vec![8, bpp, 18, 4, 8, width, 16, height];
        image.extend(message(3, pixels));
        raw.extend(message(3, &message(1, &image)));
    }
    World::decode(&message(10, &message(3, &message(5, &raw))), 1).unwrap()
}

#[test]
fn visibility_uses_floored_world_cells_with_increasing_y() {
    let world = observation(Some((8, 3, 2, &[0, 1, 2, 2, 0, 1])));
    assert_eq!(world.visibility(0.0, 0.0), Some(0));
    assert!(world.enemies.contains_key(&55));
    assert_eq!(world.visibility(1.9, 0.8), Some(1));
    assert_eq!(world.visibility(2.5, 0.9), Some(2));
    assert_eq!(world.visibility(0.2, 1.9), Some(2));
    assert_eq!(world.visibility(2.5, 1.1), Some(1));
    for (x, y) in [
        (-0.01, 0.0),
        (0.0, -0.01),
        (3.0, 0.0),
        (0.0, 2.0),
        (f32::NAN, 0.0),
        (0.0, f32::INFINITY),
    ] {
        assert_eq!(world.visibility(x, y), None);
    }
}

#[test]
fn losing_sight_of_a_tile_does_not_clear_an_observed_threat_from_a_worker_route() {
    use mothman::{
        local::mining::Mining,
        perception::enemy_visible,
        world::{Unit, UnitData, UnitType},
    };
    let mut world = observation(Some((8, 1, 1, &[1])));
    world.enemies.get_mut(&55).unwrap().health = 35.;
    assert!(!enemy_visible(&world, &world.enemies[&55]));
    let mut data = UnitData::default();
    data.units.insert(
        18,
        UnitType {
            structure: true,
            ability: 318,
            ..Default::default()
        },
    );
    world.allies.insert(
        1,
        Unit {
            tag: 1,
            kind: 18,
            x: 3.,
            progress: 0.5,
            health: 500.,
            ..Default::default()
        },
    );
    world.allies.insert(
        2,
        Unit {
            tag: 2,
            kind: 45,
            x: 22.,
            progress: 1.,
            health: 45.,
            ..Default::default()
        },
    );
    let before = world.clone();
    world.tick += 4;
    let mut orders = Vec::new();
    let mining = Mining::default();
    mining.recover(&world, &before, &data, &[], &mut orders);
    assert!(orders.is_empty());
    world.enemies.clear();
    mining.recover(&world, &before, &data, &[], &mut orders);
    assert_eq!(orders[0].tags, [2]);
}

#[test]
fn missing_and_malformed_grids_preserve_the_observation() {
    for grid in [
        None,
        Some((1, 3, 2, &[0][..])),
        Some((8, 0, 0, &[][..])),
        Some((8, 3, 2, &[0, 1, 2][..])),
        Some((8, 3, 2, &[0, 1, 2, 2, 3, 1][..])),
    ] {
        let world = observation(grid);
        assert!(world.enemies.contains_key(&55));
        assert_eq!(world.visibility(0.0, 0.0), None);
    }
}

#[derive(Deserialize)]
struct Sample {
    path: String,
    width: u32,
    height: u32,
    cells: String,
    anchors: Vec<(f32, f32)>,
}

#[test]
#[ignore = "requires MOTHMAN_TIMELINE and PYTHONPATH with s2clientprotocol"]
fn visibility_matches_python_and_current_unit_locations() {
    let timeline = env::var("MOTHMAN_TIMELINE").unwrap();
    let oracle = Command::new("python3")
        .args(["-c", include_str!("visibility_oracle.py"), &timeline])
        .env("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
        .output()
        .unwrap();
    assert!(
        oracle.status.success(),
        "{}",
        String::from_utf8_lossy(&oracle.stderr)
    );
    let samples: Vec<Sample> = serde_json::from_slice(&oracle.stdout).unwrap();
    assert!(!samples.is_empty());
    let mut anchors_different_if_flipped = 0;
    for s in samples {
        let world = World::decode(&fs::read(&s.path).unwrap(), 0).unwrap();
        let expected = s.cells.as_bytes();
        assert_eq!(expected.len(), (s.width * s.height) as usize);
        for y in 0..s.height {
            for x in 0..s.width {
                let value = expected[(y * s.width + x) as usize] - b'0';
                assert_eq!(
                    world.visibility(x as f32 + 0.5, y as f32 + 0.5),
                    Some(value),
                    "{} {x},{y}",
                    s.path
                );
            }
        }
        for (x, y) in s.anchors {
            assert_eq!(world.visibility(x, y), Some(2), "{} {x},{y}", s.path);
            if world.visibility(x, s.height as f32 - 1.0 - y.floor()) != Some(2) {
                anchors_different_if_flipped += 1;
            }
        }
    }
    assert!(
        anchors_different_if_flipped > 0,
        "expected an orientation-sensitive location"
    );
}

#[test]
fn attack_requires_a_visible_tile_when_a_grid_exists() {
    use mothman::{
        actions::Target,
        arbitration::Intent,
        defense,
        runtime::{FrameInput, Runtime},
        scheduler::{Candidate, Caps, OmissionReason},
        world::{MapInfo, Unit, UnitData, UnitType},
    };
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    let map = MapInfo::decode(&raw).unwrap();
    let mut data = UnitData::default();
    data.units.insert(
        48,
        UnitType {
            ground_range: 5.,
            ..Default::default()
        },
    );
    for (cell, allowed) in [
        (None, true),
        (Some(0), false),
        (Some(1), false),
        (Some(2), true),
    ] {
        let pixels = [cell.unwrap_or(0)];
        let mut w = observation(cell.map(|_| (8, 1, 1, &pixels[..])));
        w.allies.insert(
            7,
            Unit {
                kind: 48,
                tag: 7,
                x: 1.,
                health: 45.,
                ..Default::default()
            },
        );
        w.enemies.get_mut(&55).unwrap().health = 27.;
        let planned = defense::plan(&w, &data, &map, &[7]);
        assert_eq!(!planned.is_empty(), allowed);
        let mut runtime = Runtime::new(Caps {
            apm: 100.,
            epm: 100.,
            burst_apm: 100.,
        })
        .unwrap();
        let external = [Candidate {
            source: 1,
            intent: Intent::ReadyShot,
            ability: 23,
            tags: vec![7],
            target: Target::Unit(55),
            value: 1,
            events: std::num::NonZeroU32::MIN,
        }];
        let (batch, trace) = runtime
            .step_traced(FrameInput {
                world: &w,
                data: &data,
                map: &map,
                groups: &[],
                external: &external,
                camera: None,
                request_id: 1,
            })
            .unwrap();
        assert_eq!(!batch.actions().is_empty(), allowed);
        if !allowed {
            assert_eq!(trace[0].omissions[0].reason, OmissionReason::InvalidTarget);
            assert_eq!(batch.spent.events, 0);
        }
    }
}
