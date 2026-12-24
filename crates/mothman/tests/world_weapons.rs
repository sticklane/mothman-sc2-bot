use std::{collections::HashMap, path::PathBuf, process::Command};

use mothman::world::UnitData;

type WeaponRow = (i32, f32, Vec<(i32, f32)>, u32, f32, f32);
type UnitRow = (f32, Vec<i32>, f32, f32, f32, Vec<WeaponRow>);

const PYTHON_ORACLE: &str = r#"
import json
import sys
from pathlib import Path
from s2clientprotocol.sc2api_pb2 import Response

response = Response.FromString(Path(sys.argv[1]).read_bytes())
assert response.HasField("data")
table = {}
for unit in response.data.units:
    ground = max([0.0] + [w.range for w in unit.weapons
                          if w.HasField("type") and w.type in (w.Ground, w.Any)])
    air = max([0.0] + [w.range for w in unit.weapons
                       if w.HasField("type") and w.type in (w.Air, w.Any)])
    weapons = [
        (w.type if w.HasField("type") else 0, w.damage,
         [(b.attribute if b.HasField("attribute") else 0, b.bonus) for b in w.damage_bonus],
         w.attacks, w.range, w.speed)
        for w in unit.weapons
    ]
    table[unit.unit_id] = (unit.armor, list(unit.attributes), ground, air, unit.build_time, weapons)
print(json.dumps(table))
"#;

#[test]
#[ignore = "requires captured MOTHMAN_WEAPON_DATA and PYTHONPATH with s2clientprotocol"]
fn captured_weapon_stats_match_the_python_sc2_descriptors() {
    let path =
        PathBuf::from(std::env::var_os("MOTHMAN_WEAPON_DATA").expect("set MOTHMAN_WEAPON_DATA"));
    let reference = Command::new("python3")
        .args(["-B", "-c", PYTHON_ORACLE])
        .arg(&path)
        .env("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
        .output()
        .expect("Python oracle");
    assert!(
        reference.status.success(),
        "{}",
        String::from_utf8_lossy(&reference.stderr)
    );
    let expected: HashMap<u32, UnitRow> = serde_json::from_slice(&reference.stdout).unwrap();
    let decoded = UnitData::decode(&std::fs::read(path).unwrap()).unwrap();
    assert_eq!(decoded.units.len(), expected.len());
    let mut weapon_count = 0;
    let mut bonus_count = 0;
    for (id, row) in expected {
        let unit = &decoded.units[&id];
        let weapons: Vec<_> = unit
            .weapons
            .iter()
            .map(|w| {
                bonus_count += w.bonuses.len();
                (
                    w.target_type,
                    w.damage,
                    w.bonuses.clone(),
                    w.attacks,
                    w.range,
                    w.speed,
                )
            })
            .collect();
        weapon_count += weapons.len();
        assert_eq!(
            (
                unit.armor,
                unit.attributes.clone(),
                unit.ground_range,
                unit.air_range,
                unit.build_loops,
                weapons
            ),
            row,
            "SC2 unit type {id}",
        );
    }
    assert!(weapon_count > 0);
    assert!(bonus_count > 0);
    println!(
        "{} unit types, {weapon_count} weapons, {bonus_count} bonuses",
        decoded.units.len()
    );
}
