use mothman::owm::{OpponentEvidence, OwmVisibleArmy};
use mothman::world::{Unit, UnitData, UnitType, World};

fn unit(tag: u64, kind: u32) -> Unit {
    Unit {
        tag,
        kind,
        health: 40.0,
        ..Unit::default()
    }
}

fn data(entries: &[(u32, u32, u32, bool)]) -> UnitData {
    UnitData {
        units: entries
            .iter()
            .map(|&(id, mineral_cost, vespene_cost, structure)| {
                (
                    id,
                    UnitType {
                        mineral_cost,
                        vespene_cost,
                        structure,
                        ..UnitType::default()
                    },
                )
            })
            .collect(),
        ..UnitData::default()
    }
}

fn message(tag: u8, bytes: &[u8]) -> Vec<u8> {
    let mut result = vec![(tag << 3) | 2, bytes.len().try_into().unwrap()];
    result.extend(bytes);
    result
}

#[test]
fn counts_only_current_enemy_combat_and_support_contacts() {
    let mut image = vec![8, 8, 18, 4, 8, 2, 16, 1];
    image.extend(message(3, &[2, 1]));
    let raw = message(3, &message(1, &image));
    let mut world = World::decode(&message(10, &message(3, &message(5, &raw))), 1).unwrap();
    world.enemies.extend(
        [
            unit(1, 48),
            unit(2, 54), // Paid Medivac support counts despite lacking a weapon.
            unit(3, 45),
            unit(4, 21),
            unit(5, 31),
            unit(6, 82),
            Unit {
                x: 1.0,
                ..unit(7, 48)
            }, // Fog cell.
            Unit {
                hallucination: true,
                ..unit(8, 48)
            },
            Unit {
                cloak: 1,
                ..unit(9, 48)
            },
            unit(10, 48), // Explicit death in the same observation.
            unit(11, 999_999),
        ]
        .into_iter()
        .map(|unit| (unit.tag, unit)),
    );
    world.dead_units.push(10);
    world.allies.insert(14, unit(14, 48));
    let data = data(&[
        (48, 50, 0, false),
        (54, 100, 100, false),
        (45, 50, 0, false),
        (21, 150, 0, true),
        (31, 100, 0, true),
        (82, 25, 75, false),
    ]);
    let army = OwmVisibleArmy::from_world(&world, &data);
    assert_eq!((army.valued_contacts, army.unvalued_contacts), (2, 1));
    assert_eq!((army.weighted, army.unweighted), (300.0, 250.0));

    let mut direct = OpponentEvidence {
        confirmed_bases: Some(2.0),
        ..OpponentEvidence::default()
    };
    army.apply_to_direct(&mut direct);
    assert_eq!(direct.visible_army_weighted, Some(300.0));
    assert_eq!(direct.visible_army_unweighted, Some(250.0));
    assert_eq!(direct.confirmed_bases, Some(2.0));
    OwmVisibleArmy::default().apply_to_direct(&mut direct);
    assert_eq!(direct.visible_army_weighted, None);
}

#[test]
fn values_individual_zerglings_paid_morphs_and_minimum_archon_investment() {
    let mut world = World::default();
    world.enemies.extend(
        [
            unit(1, 105),
            unit(2, 105),
            unit(3, 687),
            unit(4, 501),
            unit(5, 141),
        ]
        .into_iter()
        .map(|unit| (unit.tag, unit)),
    );
    let data = data(&[
        (105, 25, 0, false),
        (687, 0, 0, false),
        (688, 100, 100, false),
        (502, 150, 150, false),
        (141, 175, 275, false),
        (75, 50, 150, false),
        (76, 125, 125, false),
    ]);
    let army = OwmVisibleArmy::from_world(&world, &data);
    assert_eq!(army.valued_contacts, 5);
    assert_eq!(army.unvalued_contacts, 0);
    assert_eq!(army.unweighted, 50.0 + 200.0 + 300.0 + 400.0);
    assert_eq!(army.weighted, 50.0 + 250.0 + 375.0 + 550.0);
}
