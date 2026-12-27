//! Bounded comparison of builder admission with the BuilderReuse Lean model.
//! An idle worker or a mining order uses a different admission path.
use mothman::{
    economy::{OpeningBuilding, ProducerTag, ProductionBuilding, SupplyProduction, WorkerRace},
    world::{Order, Unit, UnitData, UnitType, World},
};

const BUILDER: u64 = 1;
const SITE: u64 = 2;
const OTHER: u64 = 3;
const CENTER: (f32, f32) = (25.5, 30.5);
const OFFSET: (f32, f32) = (25.75, 30.5);
const DEPOT: u32 = 319;
const BARRACKS: u32 = 321;

fn catalog() -> UnitData {
    let units = [
        (18, 318, 400, 15., true),
        (19, DEPOT, 100, 8., true),
        (21, BARRACKS, 150, 0., true),
        (60, 881, 100, 8., true),
        (9000, DEPOT, 100, 0., false),
    ];
    UnitData {
        units: units
            .into_iter()
            .map(|(kind, ability, mineral_cost, food_provided, structure)| {
                (
                    kind,
                    UnitType {
                        ability,
                        mineral_cost,
                        food_provided,
                        structure,
                        ..UnitType::default()
                    },
                )
            })
            .collect(),
    }
}

#[derive(Clone, Copy, Debug)]
enum SiteEvidence {
    Completed,
    Unfinished,
    InvalidProgress,
    UnknownProgress,
    DeadTag,
    ZeroHealth,
    Hallucination,
    Flying,
    MismatchedMapKey,
    Absent,
}

impl SiteEvidence {
    fn install(self, world: &mut World, kind: u32) {
        let mut unit = Unit {
            tag: SITE,
            kind,
            progress: 1.,
            health: 100.,
            x: CENTER.0,
            y: CENTER.1,
            ..Unit::default()
        };
        let mut key = SITE;
        match self {
            Self::Completed => {}
            Self::Unfinished => unit.progress = 0.999,
            Self::InvalidProgress => unit.progress = f32::INFINITY,
            Self::UnknownProgress => unit.progress = f32::NAN,
            Self::DeadTag => world.dead_units.push(SITE),
            Self::ZeroHealth => unit.health = 0.,
            Self::Hallucination => unit.hallucination = true,
            Self::Flying => unit.flying = true,
            Self::MismatchedMapKey => key = OTHER,
            Self::Absent => return,
        }
        world.allies.insert(key, unit);
    }
}

#[test]
fn only_exact_single_completed_construction_jobs_release_both_builder_slots() {
    let data = catalog();
    // Each case records exact point, explicit-tag precedence or lack of evidence.
    let destinations = [
        (0, None, false),
        (0, Some(CENTER), true),
        (0, Some(OFFSET), false),
        (SITE, None, true),
        (SITE, Some(CENTER), true),
        (SITE, Some(OFFSET), true),
        (OTHER, None, false),
        (OTHER, Some(CENTER), false),
    ];
    let site_states = [
        SiteEvidence::Completed,
        SiteEvidence::Unfinished,
        SiteEvidence::InvalidProgress,
        SiteEvidence::UnknownProgress,
        SiteEvidence::DeadTag,
        SiteEvidence::ZeroHealth,
        SiteEvidence::Hallucination,
        SiteEvidence::Flying,
        SiteEvidence::MismatchedMapKey,
        SiteEvidence::Absent,
    ];
    // The lowered Depot intentionally has no catalog row of its own.
    let sites = [
        (19, Some(DEPOT)),
        (47, Some(DEPOT)),
        (21, Some(BARRACKS)),
        (9000, None),
        (9001, None),
    ];
    let mut checked = 0;
    for (kind, matching_ability) in sites {
        for evidence in site_states {
            for (target, point, exact) in destinations {
                for ability in [0, 16, DEPOT, BARRACKS] {
                    for order_count in 1..=3 {
                        let mut orders = vec![Order {
                            ability,
                            target,
                            point,
                        }];
                        for _ in 1..order_count {
                            orders.push(Order {
                                ability: 298,
                                target: OTHER,
                                point: None,
                            });
                        }
                        let mut world = World::default();
                        evidence.install(&mut world, kind);
                        world.allies.insert(
                            BUILDER,
                            Unit {
                                tag: BUILDER,
                                kind: 45,
                                progress: 1.,
                                health: 45.,
                                orders,
                                ..Unit::default()
                            },
                        );

                        let expected = order_count == 1
                            && exact
                            && matching_ability == Some(ability)
                            && matches!(evidence, SiteEvidence::Completed);
                        let building = ProductionBuilding::observe_goal(
                            &world,
                            &data,
                            OpeningBuilding::CommandCenter,
                            2,
                        )
                        .expect("Command Center recipe exists");
                        let supply = SupplyProduction::observe(&world, &data, WorkerRace::Terran)
                            .expect("Depot recipe exists");
                        let builder = ProducerTag(BUILDER);
                        let observed = (
                            building.producer_tags().any(|tag| tag == builder),
                            supply.producer_tags().any(|tag| tag == builder),
                        );
                        assert_eq!(
                            observed,
                            (expected, expected),
                            "site {kind} {evidence:?}, ability {ability}, target {target}, point {point:?}, count {order_count}",
                        );
                        checked += 1;
                    }
                }
            }
        }
    }
    assert_eq!(checked, 4800);
}

#[test]
fn targeted_construction_ignores_a_completed_decoy_at_the_order_point() {
    let data = catalog();
    let mut world = World::default();
    SiteEvidence::Completed.install(&mut world, 47);
    world.allies.insert(
        OTHER,
        Unit {
            tag: OTHER,
            kind: 19,
            progress: 0.5,
            health: 100.,
            x: OFFSET.0,
            y: OFFSET.1,
            ..Unit::default()
        },
    );
    world.allies.insert(
        BUILDER,
        Unit {
            tag: BUILDER,
            kind: 45,
            progress: 1.,
            health: 45.,
            orders: vec![Order {
                ability: DEPOT,
                target: OTHER,
                point: Some(CENTER),
            }],
            ..Unit::default()
        },
    );

    let building =
        ProductionBuilding::observe(&world, &data, OpeningBuilding::CommandCenter).unwrap();
    let supply = SupplyProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
    assert_eq!(building.producer_tags().count(), 0);
    assert_eq!(supply.producer_tags().count(), 0);
    assert!(!supply.can_start(1));
}

#[test]
fn finished_depot_releases_the_job_but_a_wounded_builder_can_still_retreat() {
    let mut world = World::default();
    let mut data = catalog();
    SiteEvidence::Completed.install(&mut world, 47);
    world.allies.insert(
        BUILDER,
        Unit {
            tag: BUILDER,
            kind: 45,
            progress: 1.,
            health: 20.,
            health_max: 45.,
            orders: vec![Order {
                ability: DEPOT,
                target: 0,
                point: Some(CENTER),
            }],
            ..Default::default()
        },
    );
    data.units.insert(
        74,
        UnitType {
            ground_range: 6.,
            ..Default::default()
        },
    );
    world.enemies.insert(
        OTHER,
        Unit {
            tag: OTHER,
            kind: 74,
            progress: 1.,
            health: 80.,
            x: 4.,
            ..Default::default()
        },
    );
    for safe in [false, true] {
        let supply = SupplyProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
        let barracks =
            ProductionBuilding::observe(&world, &data, OpeningBuilding::Barracks).unwrap();
        assert!(supply.can_start(1));
        assert_eq!(supply.producer_tags().next().is_some(), safe);
        assert_eq!(barracks.producer_tags().next().is_some(), safe);
        world.enemies.clear();
    }
}

#[test]
fn batch_excludes_a_finished_order_but_keeps_unmatched_walks_reserved() {
    let mut world = World::default();
    let data = catalog();
    SiteEvidence::Completed.install(&mut world, 21);
    world.allies.insert(
        OTHER,
        Unit {
            tag: OTHER,
            kind: 21,
            x: 40.,
            progress: 0.2,
            health: 100.,
            ..Default::default()
        },
    );
    world.allies.insert(
        BUILDER,
        Unit {
            tag: BUILDER,
            kind: 45,
            progress: 1.,
            health: 45.,
            orders: vec![Order {
                ability: BARRACKS,
                target: SITE,
                point: None,
            }],
            ..Default::default()
        },
    );
    for allowed in [true, false] {
        let batch =
            ProductionBuilding::observe_batch(&world, &data, OpeningBuilding::Barracks, 3).unwrap();
        assert_eq!(batch.needs_site(), allowed);
        world.allies.get_mut(&BUILDER).unwrap().orders[0].target = 99;
    }
}
