use mothman::world::{MapInfo, Unit, UnitData, World};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::{env, fs, path::Path, process::Command};

fn units(units: &std::collections::HashMap<u64, Unit>) -> Value {
    json!(
        units
            .iter()
            .map(|(tag, u)| {
                let orders: Vec<_> = u
                    .orders
                    .iter()
                    .map(|o| json!([o.ability, o.target_tag().unwrap_or(0), o.point_xy()]))
                    .collect();
                (
                    tag.to_string(),
                    json!([
                        u.tag,
                        u.kind,
                        u.x,
                        u.y,
                        u.radius,
                        u.health,
                        u.health_max,
                        u.shield,
                        u.shield_max,
                        u.energy,
                        u.progress,
                        u.cooldown,
                        u.powered,
                        u.flying,
                        u.hallucination,
                        u.cloak,
                        u.buffs,
                        u.mineral_contents,
                        u.vespene_contents,
                        orders
                    ]),
                )
            })
            .collect::<BTreeMap<_, _>>()
    )
}

#[test]
#[ignore = "requires MOTHMAN_TIMELINE and PYTHONPATH with s2clientprotocol"]
fn saved_sc2_responses_match_python() {
    let timeline =
        env::var("MOTHMAN_TIMELINE").expect("set MOTHMAN_TIMELINE to a capture timeline");
    let oracle = Command::new("python3")
        .args(["-c", include_str!("world_oracle.py"), &timeline])
        .env("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
        .output()
        .unwrap();
    assert!(
        oracle.status.success(),
        "{}",
        String::from_utf8_lossy(&oracle.stderr)
    );
    let expected: Value = serde_json::from_slice(&oracle.stdout).unwrap();
    assert!(!expected["captures"].as_array().unwrap().is_empty());
    for capture in expected["captures"].as_array().unwrap() {
        let path = Path::new(capture["path"].as_str().unwrap());
        let read = |file: &str| fs::read(path.join(file)).unwrap();
        for frame in capture["frames"].as_array().unwrap() {
            let tick = frame["tick"].as_u64().unwrap();
            let owner = capture["owner"].as_u64().unwrap() as u32;
            let world = World::decode(&read(&format!("{tick}.pb")), owner).unwrap();
            let effects: Vec<_> = world
                .effects
                .iter()
                .map(|e| json!([e.id, e.positions, e.owner, e.alliance, e.radius]))
                .collect();
            assert_eq!(json!(world.tick), frame["tick"]);
            assert_eq!(
                json!([
                    world.minerals,
                    world.vespene,
                    world.food_cap,
                    world.food_used
                ]),
                frame["resources"]
            );
            assert_eq!(
                units(&world.allies),
                frame["allies"],
                "allies at {path:?}/{tick}"
            );
            assert_eq!(
                units(&world.enemies),
                frame["enemies"],
                "enemies at {path:?}/{tick}"
            );
            assert_eq!(
                units(&world.neutral),
                frame["neutral"],
                "neutrals at {path:?}/{tick}"
            );
            assert_eq!(json!(effects), frame["effects"]);
            assert_eq!(json!(world.dead_units), frame["dead"]);
        }
    }
    let path = Path::new(expected["captures"][0]["path"].as_str().unwrap());
    let data = UnitData::decode(&fs::read(path.join("data.pb")).unwrap()).unwrap();
    let table: BTreeMap<_, _> = data
        .units
        .iter()
        .map(|(id, u)| {
            (
                id.to_string(),
                json!([
                    u.mineral_cost,
                    u.vespene_cost,
                    u.ground_range,
                    u.air_range,
                    u.food_required,
                    u.food_provided,
                    u.ability,
                    u.movement_speed,
                    u.structure
                ]),
            )
        })
        .collect();
    assert_eq!(json!(table), expected["units"]);
    let map = MapInfo::decode(&fs::read(path.join("info.pb")).unwrap()).unwrap();
    assert_eq!(json!([map.width, map.height]), expected["size"]);
    for (y, row) in expected["pathing"].as_array().unwrap().iter().enumerate() {
        for (x, cell) in row.as_str().unwrap().bytes().enumerate() {
            assert_eq!(
                map.pathable(x as f32 + 0.5, y as f32 + 0.5),
                cell == b'1',
                "{x}, {y}"
            );
        }
    }
}
