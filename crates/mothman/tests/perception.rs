use mothman::perception::{FramePerception, Units};
use mothman::world::{Unit, World};

fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
    Unit {
        tag,
        kind,
        x,
        y,
        health: 40.0,
        ..Unit::default()
    }
}

fn tags(units: Vec<&Unit>) -> Vec<u64> {
    units.into_iter().map(|unit| unit.tag).collect()
}

#[test]
fn circle_is_inclusive_at_exact_radius_and_crosses_cell_edges() {
    let mut world = World::default();
    for u in [
        unit(1, 49, -4.0, -4.0),
        unit(2, 49, -1.0, 0.0), // Exactly five tiles away across several cells.
        unit(3, 49, -0.99, 0.0),
        unit(4, 49, -0.01, -0.01), // Inside the rectangle but outside the circle.
        unit(5, 49, -4.01, -4.01),
        unit(6, 49, f32::NAN, -4.0),
    ] {
        world.enemies.insert(u.tag, u);
    }
    let frame = FramePerception::new(&world);
    assert_eq!(
        tags(frame.query_radius(Units::Enemies, -4.0, -4.0, 5.0)),
        [1, 2, 5]
    );
    assert_eq!(
        tags(frame.query_radius(Units::Enemies, -4.0, -4.0, 0.0)),
        [1]
    );
    assert!(
        frame
            .query_radius(Units::Enemies, -4.0, -4.0, -1.0)
            .is_empty()
    );
    assert!(
        frame
            .query_radius(Units::Enemies, -4.0, -4.0, f32::INFINITY)
            .is_empty()
    );
    assert!(frame.nearest(Units::Enemies, f32::NAN, -4.0, 1.0).is_none());
}

#[test]
fn worker_query_returns_only_live_friendly_workers() {
    let mut world = World::default();
    for u in [
        unit(1, 45, 0.0, 0.0),
        unit(2, 84, 0.0, 0.0),
        unit(3, 104, 0.0, 0.0),
        unit(4, 268, 0.0, 0.0),
        unit(5, 311, 0.0, 0.0),
        Unit {
            health: 0.0,
            ..unit(6, 84, 0.0, 0.0)
        },
        Unit {
            hallucination: true,
            ..unit(7, 84, 0.0, 0.0)
        },
    ] {
        world.allies.insert(u.tag, u);
    }
    world.enemies.insert(8, unit(8, 45, 0.0, 0.0));
    world.neutral.insert(9, unit(9, 45, 0.0, 0.0));
    let frame = FramePerception::new(&world);
    assert_eq!(
        tags(frame.query_radius(Units::Workers, 0.0, 0.0, 1.0)),
        [1, 2, 3, 4]
    );
    assert_eq!(
        tags(frame.query_radius(Units::Allies, 0.0, 0.0, 1.0)),
        [1, 2, 3, 4, 5, 6, 7]
    );
    assert_eq!(tags(frame.query_radius(Units::Enemies, 0.0, 0.0, 1.0)), [8]);
    assert!(std::ptr::eq(
        frame.nearest(Units::Workers, 0.0, 0.0, 1.0).unwrap(),
        &world.allies[&1]
    ));
}

#[test]
fn nearest_breaks_distance_ties_by_tag_and_applies_filter() {
    let mut world = World::default();
    for u in [
        unit(39, 49, 4.0, 4.0),
        unit(20, 49, 0.0, 4.0),
        unit(10, 48, 4.0, 0.0),
        unit(1, 49, 10.0, 10.0),
    ] {
        world.enemies.insert(u.tag, u);
    }
    let frame = FramePerception::new(&world);
    assert_eq!(
        frame.nearest(Units::Enemies, 2.0, 4.0, 2.0).unwrap().tag,
        20
    );
    assert_eq!(
        frame
            .nearest_with(Units::Enemies, 2.0, 4.0, 2.0, |unit| unit.tag != 20)
            .unwrap()
            .tag,
        39
    );
    assert!(frame.nearest(Units::Enemies, 2.0, 4.0, 1.99).is_none());
    assert!(
        frame
            .nearest_with(Units::Enemies, 2.0, 4.0, 2.0, |unit| unit.kind == 48)
            .is_none()
    );
}

#[test]
fn four_simultaneous_contacts_match_independent_naive_scans() {
    let mut world = World::default();
    let sites = [(-41.0, -3.0), (8.0, 12.0), (59.0, 54.0), (110.0, 90.0)];
    for (i, &(x, y)) in sites.iter().enumerate() {
        let base = i as u64 * 100;
        for (offset, dx, dy) in [(3, 0.0, 1.0), (1, 1.0, 0.0), (4, 3.0, 0.0), (2, -2.0, 0.0)] {
            let tag = base + offset;
            world.enemies.insert(tag, unit(tag, 49, x + dx, y + dy));
            world
                .allies
                .insert(tag + 10, unit(tag + 10, 84, x - dx, y + dy));
            world
                .allies
                .insert(tag + 20, unit(tag + 20, 311, x + dx, y - dy));
        }
    }
    let frame = FramePerception::new(&world);
    for (i, &(x, y)) in sites.iter().enumerate() {
        for units in [Units::Enemies, Units::Allies, Units::Workers] {
            let expected_min = i as u64 * 100;
            let source = if units == Units::Enemies {
                &world.enemies
            } else {
                &world.allies
            };
            for radius in [0.5, 1.0, 2.0, 5.0, f32::MAX] {
                let mut expected: Vec<_> = source
                    .values()
                    .filter_map(|unit| {
                        if units == Units::Workers && unit.kind != 84 {
                            return None;
                        }
                        let dx = f64::from(unit.x) - f64::from(x);
                        let dy = f64::from(unit.y) - f64::from(y);
                        let distance = (dx * dx + dy * dy).sqrt();
                        (distance <= f64::from(radius)).then_some((unit.tag, distance))
                    })
                    .collect();
                expected.sort_unstable_by_key(|&(tag, _)| tag);
                let actual = tags(frame.query_radius(units, x, y, radius));
                assert_eq!(
                    actual,
                    expected.iter().map(|&(tag, _)| tag).collect::<Vec<_>>()
                );
                if radius != f32::MAX {
                    assert!(
                        actual
                            .iter()
                            .all(|tag| (expected_min..expected_min + 100).contains(tag))
                    );
                }
                let nearest = expected
                    .into_iter()
                    .min_by(|a, b| a.1.total_cmp(&b.1).then(a.0.cmp(&b.0)));
                assert_eq!(
                    frame.nearest(units, x, y, radius).map(|unit| unit.tag),
                    nearest.map(|(tag, _)| tag)
                );
            }
        }
    }
}

#[test]
fn field_army_uses_observed_weapons_and_leaves_specialists_to_their_controllers() {
    use mothman::{
        perception::field_army,
        world::{UnitData, UnitType},
    };
    let mut world = World::default();
    let mut data = UnitData::default();
    for (tag, kind) in [
        (1, 45),
        (2, 126),
        (3, 35),
        (4, 692),
        (5, 48),
        (6, 48),
        (7, 48),
        (8, 48),
        (9, 48),
        (10, 32),
        (11, 23),
        (12, 498),
        (13, 50),
    ] {
        world.allies.insert(
            tag,
            Unit {
                progress: 1.,
                ..unit(tag, kind, 2., 4.)
            },
        );
        data.units.insert(
            kind,
            UnitType {
                ground_range: if matches!(kind, 35 | 498) { 0. } else { 5. },
                air_range: if kind == 35 { 9. } else { 0. },
                movement_speed: if kind == 32 { 0. } else { 3. },
                food_required: if kind == 50 { 0. } else { 1. },
                structure: kind == 23,
                ..Default::default()
            },
        );
    }
    world.allies.get_mut(&6).unwrap().progress = 0.9;
    world.allies.get_mut(&7).unwrap().health = 0.;
    world.allies.get_mut(&8).unwrap().hallucination = true;
    world.dead_units.push(9);
    assert_eq!(field_army(&world, &data), vec![3, 4, 5]);
}
