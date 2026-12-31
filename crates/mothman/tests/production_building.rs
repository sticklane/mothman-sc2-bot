use mothman::{
    actions::{Action, Target},
    economy::{
        BuildingPlacement, BuildingProgress, OpeningBuilding, ProducerTag, ProductionBuilding,
        ResourceLedger, Resources, SupplyProduction, SupplyTarget, WorkerObservation,
        WorkerProduction, WorkerRace,
    },
    world::{Order, Unit, UnitData, UnitType, World},
};

fn resources(minerals: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        gas: 0,
        supply_halves,
    }
}

fn unit(tag: u64, kind: u32, progress: f32, x: f32, y: f32) -> Unit {
    Unit {
        tag,
        kind,
        health: 100.0,
        progress,
        x,
        y,
        ..Unit::default()
    }
}

fn world(units: impl IntoIterator<Item = Unit>) -> World {
    World {
        allies: units.into_iter().map(|u| (u.tag, u)).collect(),
        ..World::default()
    }
}

fn catalog() -> UnitData {
    UnitData {
        units: [
            (19, 319, 100, 8.0, 0.0, true),
            (21, 321, 150, 0.0, 0.0, true),
            (60, 881, 100, 8.0, 0.0, true),
            (62, 883, 150, 0.0, 0.0, true),
            (86, 1152, 350, 6.0, 0.0, true),
            (89, 1155, 250, 0.0, 0.0, true),
            (104, 1342, 50, 0.0, 1.0, false),
        ]
        .into_iter()
        .map(
            |(id, ability, mineral_cost, food_provided, food_required, structure)| {
                (
                    id,
                    UnitType {
                        ability,
                        mineral_cost,
                        food_provided,
                        food_required,
                        structure,
                        ..UnitType::default()
                    },
                )
            },
        )
        .collect(),
        ..UnitData::default()
    }
}

fn site(builder: u64) -> BuildingPlacement {
    BuildingPlacement {
        builder: ProducerTag(builder),
        x: 25.5,
        y: 30.5,
    }
}

fn ledger(b: &ProductionBuilding, minerals: u32) -> ResourceLedger {
    ResourceLedger::new(resources(minerals, 4), b.open_slots(), [], [])
}

#[test]
fn recipe_thresholds_prerequisites_and_price_agree_with_each_race() {
    let data = catalog();
    for (race, building, kind, builder, prerequisite, minerals, ability) in [
        (
            WorkerRace::Terran,
            OpeningBuilding::Barracks,
            21,
            45,
            47,
            150,
            321,
        ),
        (
            WorkerRace::Protoss,
            OpeningBuilding::Gateway,
            62,
            84,
            60,
            150,
            883,
        ),
        (
            WorkerRace::Zerg,
            OpeningBuilding::Hatchery,
            86,
            104,
            86,
            300,
            1152,
        ),
    ] {
        let mut world = world([
            unit(1, builder, 1.0, 24.0, 26.0),
            unit(2, prerequisite, 0.5, 10.0, 10.0),
        ]);
        assert_eq!(OpeningBuilding::first(race), building);
        let waiting = ProductionBuilding::observe(&world, &data, building).unwrap();
        if race != WorkerRace::Zerg {
            assert!(!waiting.prerequisites_ready());
            assert!(
                waiting
                    .reserve(&mut ledger(&waiting, minerals), site(1))
                    .is_none()
            );
        }
        world.allies.get_mut(&2).unwrap().progress = 1.0;
        let ready = ProductionBuilding::observe(&world, &data, building).unwrap();
        assert_eq!(ready.trigger_supply(), 16);
        assert_eq!(ready.kind(), kind);
        assert_eq!(ready.price(), resources(minerals, 0));
        assert_eq!(ready.consumes_worker(), race == WorkerRace::Zerg);
        assert!(ready.prerequisites_ready());
        assert!(
            ready
                .reserve(&mut ledger(&ready, minerals - 1), site(1))
                .is_none()
        );
        let mut ledger = ledger(&ready, minerals);
        let reservation = ready.reserve(&mut ledger, site(1)).unwrap();
        assert_eq!(
            reservation.action(),
            Action::UnitCommand {
                ability,
                target: Target::Point { x: 25.5, y: 30.5 },
                tags: vec![1],
                queue: false,
            }
        );
        reservation.commit(true);
        assert_eq!(ledger.available(), resources(0, 4));
    }
    let pool = ProductionBuilding::observe(&World::default(), &data, OpeningBuilding::SpawningPool)
        .unwrap();
    assert_eq!(pool.trigger_supply(), 17);
    assert_eq!(pool.price(), resources(200, 0));
    assert!(!pool.prerequisites_ready());
}

#[test]
fn build_order_is_not_start_and_drone_disappearance_needs_a_matching_foundation() {
    let data = catalog();
    let mut world = world([unit(1, 104, 1.0, 24.0, 26.0), unit(2, 86, 1.0, 9.5, 10.0)]);
    let b = ProductionBuilding::observe(&world, &data, OpeningBuilding::Hatchery).unwrap();
    let placement = site(1);
    assert_eq!(b.progress(&world, placement), BuildingProgress::Pending);
    let mut ledger = ledger(&b, 400);
    b.reserve(&mut ledger, placement).unwrap().commit(true);
    assert_eq!(b.progress(&world, placement), BuildingProgress::Pending);
    assert_eq!(ledger.available(), resources(100, 4));

    world
        .allies
        .get_mut(&1)
        .unwrap()
        .orders
        .push(Order::point(1152, 30.5, 30.5));
    assert_eq!(b.progress(&world, placement), BuildingProgress::Pending);
    world.allies.get_mut(&1).unwrap().orders[0].target =
        mothman::world::OrderTarget::from_point_raw(placement.x, placement.y);
    assert_eq!(b.progress(&world, placement), BuildingProgress::Ordered);
    assert!(
        ProductionBuilding::observe(&world, &data, OpeningBuilding::Hatchery)
            .unwrap()
            .observed_pending()
    );
    let workers = |w: &World| {
        WorkerProduction::observe(
            w,
            &data,
            WorkerRace::Zerg,
            WorkerObservation::default(),
            |_| 0,
        )
        .unwrap()
        .workers_including_orders()
    };
    assert_eq!(workers(&world), 1);

    world.allies.remove(&1);
    assert_eq!(b.progress(&world, placement), BuildingProgress::Pending);
    world
        .allies
        .insert(7, unit(7, 86, 0.1, placement.x, placement.y));
    assert_eq!(
        b.progress(&world, placement),
        BuildingProgress::Started { tag: 7 }
    );
    assert_eq!(workers(&world), 0);
    world.allies.get_mut(&7).unwrap().progress = 0.9995;
    assert_eq!(
        b.progress(&world, placement),
        BuildingProgress::Started { tag: 7 }
    );
    world.allies.get_mut(&7).unwrap().progress = 1.0;
    assert_eq!(
        b.progress(&world, placement),
        BuildingProgress::Complete { tag: 7 }
    );
    let refreshed = ProductionBuilding::observe(&world, &data, OpeningBuilding::Hatchery).unwrap();
    assert!(refreshed.reserve(&mut ledger, placement).is_none());
}

#[test]
fn rejected_builds_release_builder_and_admitted_supply_claims_exclude_builds() {
    let data = catalog();
    let world = world([
        unit(1, 45, 1.0, 24.0, 26.0),
        unit(2, 45, 1.0, 23.0, 26.0),
        Unit {
            orders: vec![Order {
                ability: 23,
                ..Order::default()
            }],
            ..unit(3, 45, 1.0, 23.0, 26.0)
        },
        unit(4, 19, 1.0, 21.0, 20.0),
        unit(5, 45, 1.0, 21.0, 22.0),
    ]);
    let b = ProductionBuilding::observe(&world, &data, OpeningBuilding::Barracks).unwrap();
    let supply = SupplyProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
    let mut ledger = ResourceLedger::new(
        resources(500, 4),
        b.open_slots().chain(supply.open_slots()),
        [],
        [],
    );
    assert!(b.reserve(&mut ledger, site(3)).is_none());
    b.reserve(&mut ledger, site(1)).unwrap().commit(false);
    assert_eq!(ledger.available(), resources(500, 4));

    supply
        .reserve(
            &mut ledger,
            SupplyTarget::Placement {
                builder: ProducerTag(1),
                x: 23.0,
                y: 25.0,
            },
        )
        .unwrap()
        .commit(true);
    assert!(b.reserve(&mut ledger, site(1)).is_none());
    b.reserve(&mut ledger, site(2)).unwrap().commit(true);
    assert_eq!(ledger.available(), resources(250, 4));
    assert!(b.reserve(&mut ledger, site(5)).is_none());
}

#[test]
#[ignore = "requires captured SC2 ResponseData at MOTHMAN_WORKER_GAME_DATA"]
fn captured_game_data_prices_incremental_zerg_costs_and_ground_builds() {
    let path = std::env::var_os("MOTHMAN_WORKER_GAME_DATA").expect("set MOTHMAN_WORKER_GAME_DATA");
    let data = UnitData::decode(&std::fs::read(path).unwrap()).unwrap();
    for (building, ability, minerals, gas) in [
        (OpeningBuilding::Barracks, 321, 150, 0),
        (OpeningBuilding::Gateway, 883, 150, 0),
        (OpeningBuilding::Hatchery, 1152, 300, 0),
        (OpeningBuilding::SpawningPool, 1155, 200, 0),
        (OpeningBuilding::CommandCenter, 318, 400, 0),
        (OpeningBuilding::Nexus, 880, 400, 0),
        (OpeningBuilding::Factory, 328, 150, 100),
        (OpeningBuilding::RoboticsFacility, 893, 150, 100),
    ] {
        let plan = ProductionBuilding::observe(&World::default(), &data, building).unwrap();
        assert_eq!(plan.ability(), ability);
        assert_eq!(
            plan.price(),
            Resources {
                gas,
                ..resources(minerals, 0)
            }
        );
    }
}

#[test]
fn tech_structures_require_ready_prerequisites_and_recognize_pending_construction() {
    for (building, kind, ability, worker, prerequisite) in [
        (OpeningBuilding::Factory, 27, 328, 45, 21),
        (OpeningBuilding::RoboticsFacility, 71, 893, 84, 72),
    ] {
        let mut data = catalog();
        data.units.insert(
            kind,
            UnitType {
                structure: true,
                ability,
                mineral_cost: 150,
                vespene_cost: 100,
                ..UnitType::default()
            },
        );
        let mut observation = world([
            unit(1, worker, 1., 24., 26.),
            unit(2, prerequisite, 0.5, 10., 10.),
        ]);
        let observe = |world: &World| ProductionBuilding::observe(world, &data, building).unwrap();
        assert!(!observe(&observation).prerequisites_ready());

        let required = observation.allies.get_mut(&2).unwrap();
        required.progress = 1.;
        required.flying = building == OpeningBuilding::Factory;
        assert!(!observe(&observation).prerequisites_ready());

        let required = observation.allies.get_mut(&2).unwrap();
        required.flying = false;
        required.powered = true;
        let plan = observe(&observation);
        assert!(plan.prerequisites_ready());
        assert!(!plan.observed_pending());
        let mut ledger = ResourceLedger::new(plan.price(), plan.open_slots(), [], []);
        assert!(plan.reserve(&mut ledger, site(1)).is_some());
        observation
            .allies
            .get_mut(&1)
            .unwrap()
            .orders
            .push(Order::point(ability, 25.5, 30.5));
        let plan = observe(&observation);
        assert!(plan.observed_pending());
        assert_eq!(
            plan.progress(&observation, site(1)),
            BuildingProgress::Ordered
        );

        observation.allies.get_mut(&1).unwrap().orders.clear();
        observation.allies.insert(3, unit(3, kind, 0.5, 25.5, 30.5));
        let plan = observe(&observation);
        assert!(plan.observed_pending());
        assert_eq!(
            plan.progress(&observation, site(1)),
            BuildingProgress::Started { tag: 3 },
        );

        let finished = observation.allies.get_mut(&3).unwrap();
        finished.progress = 1.;
        let plan = observe(&observation);
        assert!(plan.goal_already_complete());
        assert!(!plan.observed_pending());
        assert_eq!(
            plan.progress(&observation, site(1)),
            BuildingProgress::Complete { tag: 3 },
        );
        if building == OpeningBuilding::Factory {
            let lifted = observation.allies.get_mut(&3).unwrap();
            lifted.kind = 43;
            lifted.flying = true;
            let plan = observe(&observation);
            assert!(plan.goal_already_complete());
            assert_eq!(
                plan.progress(&observation, site(1)),
                BuildingProgress::Pending
            );
        }
    }
}

#[test]
fn repeat_structure_goal_counts_existing_buildings_and_preserves_pending_claims() {
    let data = catalog();
    let kind = OpeningBuilding::Barracks;
    let mut observation = world([
        unit(1, 45, 1.0, 24.0, 26.0),
        unit(2, 45, 1.0, 24.0, 27.0),
        unit(3, 19, 1.0, 16.0, 17.0),
        Unit {
            flying: true,
            ..unit(4, 46, 1.0, 20.0, 21.0)
        },
    ]);
    for goal in [0, 1] {
        let plan = ProductionBuilding::observe_goal(&observation, &data, kind, goal).unwrap();
        assert!(plan.reserve(&mut ledger(&plan, 300), site(1)).is_none());
    }

    let plan = ProductionBuilding::observe_goal(&observation, &data, kind, 2).unwrap();
    let mut funds = ledger(&plan, 300);
    plan.reserve(&mut funds, site(1)).unwrap().commit(false);
    assert_eq!(funds.available(), resources(300, 4));
    plan.reserve(&mut funds, site(2)).unwrap().commit(true);
    assert_eq!(funds.available(), resources(150, 4));
    assert!(plan.reserve(&mut funds, site(1)).is_none());

    observation.allies.insert(5, unit(5, 21, 0.5, 25.5, 30.5));
    let pending = ProductionBuilding::observe_goal(&observation, &data, kind, 3).unwrap();
    assert!(pending.observed_pending());
    assert!(
        pending
            .reserve(&mut ledger(&pending, 300), site(1))
            .is_none()
    );

    observation.allies.get_mut(&5).unwrap().progress = 1.0;
    let complete = ProductionBuilding::observe_goal(&observation, &data, kind, 2).unwrap();
    assert!(
        complete
            .reserve(&mut ledger(&complete, 300), site(1))
            .is_none()
    );
    let next = ProductionBuilding::observe_goal(&observation, &data, kind, 3).unwrap();
    assert!(next.reserve(&mut ledger(&next, 300), site(1)).is_some());
}

#[test]
fn expansion_goal_counts_grounded_town_halls_and_their_upgrades() {
    let mut data = catalog();
    data.units
        .extend([(18, 318), (59, 880)].map(|(kind, ability)| {
            (
                kind,
                UnitType {
                    structure: true,
                    ability,
                    mineral_cost: 400,
                    ..UnitType::default()
                },
            )
        }));
    for (race, main_kind, natural_kind, worker, price) in [
        (WorkerRace::Terran, 132, 130, 45, 400),
        (WorkerRace::Protoss, 59, 59, 84, 400),
        (WorkerRace::Zerg, 100, 101, 104, 300),
    ] {
        let expansion = OpeningBuilding::expansion(race);
        assert!(expansion.is_expansion());
        let mut world = world([
            unit(1, main_kind, 1., 10., 10.),
            unit(2, worker, 1., 12., 10.),
            Unit {
                hallucination: true,
                ..unit(3, natural_kind, 1., 25.5, 30.5)
            },
            unit(4, natural_kind, 1., 25.5, 30.5),
            Unit {
                flying: true,
                ..unit(5, natural_kind, 1., 40., 40.)
            },
        ]);
        world.dead_units.push(4);
        let plan = ProductionBuilding::observe_goal(&world, &data, expansion, 2).unwrap();
        assert!(plan.is_expansion());
        assert_eq!(plan.price(), resources(price, 0));
        assert_eq!(plan.progress(&world, site(2)), BuildingProgress::Pending);
        let mut bank = ledger(&plan, price);
        let build = plan.reserve(&mut bank, site(2)).unwrap();
        assert_eq!(build.slot().producer, ProducerTag(2));
        build.commit(true);
        assert_eq!(bank.available(), resources(0, 4));

        world
            .allies
            .insert(6, unit(6, natural_kind, 0.25, 25.5, 30.5));
        let pending = ProductionBuilding::observe_goal(&world, &data, expansion, 2).unwrap();
        assert!(pending.observed_pending());
        assert_eq!(
            pending.progress(&world, site(2)),
            BuildingProgress::Started { tag: 6 }
        );
        assert!(
            pending
                .reserve(&mut ledger(&pending, price), site(2))
                .is_none()
        );

        world.allies.get_mut(&6).unwrap().progress = 1.;
        let complete = ProductionBuilding::observe_goal(&world, &data, expansion, 2).unwrap();
        assert_eq!(
            complete.progress(&world, site(2)),
            BuildingProgress::Complete { tag: 6 }
        );
        assert!(
            complete
                .reserve(&mut ledger(&complete, price), site(2))
                .is_none()
        );
    }
}

#[test]
fn batch_counts_foundations_and_waits_for_workers_in_transit() {
    let data = catalog();
    for (kind, worker, tech, ability) in [
        (OpeningBuilding::Barracks, 45, 19, 321),
        (OpeningBuilding::Gateway, 84, 60, 883),
    ] {
        let mut w = world([
            unit(1, worker, 1., 24., 26.),
            unit(2, worker, 1., 24., 27.),
            unit(3, tech, 1., 16., 17.),
        ]);
        let plan =
            |world: &World| ProductionBuilding::observe_batch(world, &data, kind, 2).unwrap();
        let busy = Order::point(ability, 35.5, 30.5);
        w.allies.get_mut(&2).unwrap().orders.push(busy);
        assert!(!plan(&w).needs_site());
        w.allies.insert(4, unit(4, kind.kind(), 0.5, 35.5, 30.5));
        let first = plan(&w);
        assert!(first.observed_pending() && first.needs_site());
        let mut funds = ledger(&first, 300);
        first.reserve(&mut funds, site(1)).unwrap().commit(true);
        assert_eq!(funds.available(), resources(150, 4));
        assert!(first.reserve(&mut funds, site(1)).is_none());
        w.allies.get_mut(&2).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(36.5, 35.5);
        assert!(!plan(&w).needs_site());
        w.allies.get_mut(&2).unwrap().orders.clear();
        w.allies.insert(5, unit(5, kind.kind(), 0.1, 36.5, 35.5));
        assert!(!plan(&w).needs_site());
        w.dead_units.push(4);
        assert!(plan(&w).needs_site());
    }
}
