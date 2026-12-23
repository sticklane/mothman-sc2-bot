use mothman::owm::OwmContactHistory;
use mothman::world::{Unit, UnitData, UnitType, World};

fn world(tick: u32, kinds: &[u32]) -> World {
    World {
        tick,
        enemies: kinds
            .iter()
            .enumerate()
            .map(|(index, &kind)| {
                let tag = index as u64 + 1;
                (
                    tag,
                    Unit {
                        tag,
                        kind,
                        health: 40.0,
                        ..Unit::default()
                    },
                )
            })
            .collect(),
        ..World::default()
    }
}

#[test]
fn tracks_military_sightings_separately_from_valuation_and_empty_frames() {
    let mut history = OwmContactHistory::default();
    let data = UnitData {
        units: [48, 54]
            .into_iter()
            .map(|kind| {
                (
                    kind,
                    UnitType {
                        mineral_cost: 50,
                        ..UnitType::default()
                    },
                )
            })
            .collect(),
    };
    assert_eq!(history.staleness_seconds(), None);
    history.observe(&world(8, &[999_999]), &data);
    assert_eq!(history.current().unvalued_contacts, 1);
    assert_eq!(history.last_contact_tick(), None);

    history.observe(&world(16, &[54]), &data);
    assert_eq!(history.current().valued_contacts, 1);
    assert_eq!(history.last_contact_tick(), None);

    history.observe(&world(24, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(24));
    assert_eq!(history.staleness_seconds(), Some(0.0));

    history.observe(&world(248, &[]), &data);
    assert_eq!(history.current().valued_contacts, 0);
    assert_eq!(history.current().unvalued_contacts, 0);
    assert_eq!(history.staleness_seconds(), Some(10.0));

    history.observe(&world(252, &[48]), &data);
    assert_eq!(history.last_contact_tick(), Some(252));
    history.observe(&world(0, &[]), &data);
    assert_eq!(history.last_contact_tick(), None);
    assert_eq!(history.staleness_seconds(), None);
}

#[test]
fn fog_cells_and_reported_deaths_do_not_refresh_the_clock() {
    let data = UnitData {
        units: [(
            48,
            UnitType {
                mineral_cost: 50,
                ..UnitType::default()
            },
        )]
        .into(),
    };
    let mut history = OwmContactHistory::default();
    history.observe(&world(8, &[48]), &data);

    // Outer observation containing a one-cell raw MapState with value 1 (fog).
    let fog = [
        82, 19, 26, 17, 42, 15, 26, 13, 10, 11, 8, 8, 18, 4, 8, 1, 16, 1, 26, 1, 1,
    ];
    let mut frame = world(12, &[48]);
    frame.visibility_map = World::decode(&fog, 1).unwrap().visibility_map;
    assert_eq!(frame.visibility(0.0, 0.0), Some(1));
    history.observe(&frame, &data);
    assert_eq!(history.last_contact_tick(), Some(8));
    assert_eq!(history.current().valued_contacts, 0);

    let mut death = world(16, &[48]);
    death.dead_units.push(1);
    history.observe(&death, &data);
    assert_eq!(history.last_contact_tick(), Some(8));
}
