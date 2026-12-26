use mothman::{
    actions::{Action, Target},
    economy::{
        Claim, ProducerTag, ProductionSlot, Purchase, ResourceLedger, Resources, SupplyProduction,
        SupplyTarget, WorkerObservation, WorkerPlan, WorkerPriority, WorkerProduction, WorkerRace,
    },
    world::{Order, Unit, UnitData, UnitType, World},
};

fn bank(minerals: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        gas: 0,
        supply_halves,
    }
}

fn unit(tag: u64, kind: u32) -> Unit {
    Unit {
        tag,
        kind,
        health: 40.0,
        progress: 1.0,
        ..Unit::default()
    }
}

fn order(ability: u32) -> Order {
    Order {
        ability,
        ..Order::default()
    }
}

fn world(units: impl IntoIterator<Item = Unit>) -> World {
    World {
        allies: units.into_iter().map(|u| (u.tag, u)).collect(),
        ..World::default()
    }
}

fn provider(ability: u32, minerals: u32) -> UnitType {
    UnitType {
        ability,
        mineral_cost: minerals,
        food_provided: 8.0,
        ..UnitType::default()
    }
}

fn placement(builder: u64) -> SupplyTarget {
    SupplyTarget::Placement {
        builder: ProducerTag(builder),
        x: 25.0,
        y: 35.0,
    }
}

fn workers(target: u32) -> WorkerPlan {
    WorkerPlan {
        target,
        priority: WorkerPriority::Normal,
        home_under_attack: false,
        below_army_safety_floor: false,
        keep_available: Resources::default(),
        preserve_bare_command_centers: false,
    }
}

#[test]
fn larva_supply_and_drone_production_use_the_same_physical_slot_and_bank() {
    let world = world([unit(1, 151), unit(2, 151), unit(3, 106)]);
    let data = UnitData {
        units: [
            (106, provider(1344, 100)),
            (
                104,
                UnitType {
                    ability: 1342,
                    mineral_cost: 50,
                    food_required: 1.0,
                    ..UnitType::default()
                },
            ),
        ]
        .into(),
    };
    let supply = SupplyProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
    let drones = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    let mut ledger = ResourceLedger::new(
        bank(200, 4),
        supply.open_slots().chain(drones.open_slots()),
        [],
        [],
    );
    let held = supply.reserve(&mut ledger, SupplyTarget::Larva).unwrap();
    assert_eq!(
        held.action(),
        Action::UnitCommand {
            ability: 1344,
            tags: vec![1],
            target: Target::None,
            queue: false
        }
    );
    held.commit(false);
    assert_eq!(ledger.available(), bank(200, 4));
    supply
        .reserve(&mut ledger, SupplyTarget::Larva)
        .unwrap()
        .commit(true);

    assert_eq!(supply.capacity(), 8);
    assert_eq!(
        ledger.available(),
        bank(100, 4),
        "pending provider grants no live supply"
    );
    assert!(
        supply.reserve(&mut ledger, SupplyTarget::Larva).is_none(),
        "only one first provider"
    );
    let worker = drones.reserve_workers(&mut ledger, workers(5)).unwrap();
    let slots: Vec<_> = worker.commands().map(|(slot, _)| slot).collect();
    assert_eq!(slots.len(), 1);
    assert_eq!(slots[0].producer.0, 2);
    worker.commit(&slots).unwrap();
    assert_eq!(ledger.available(), bank(50, 2));
}

#[test]
fn ground_supply_needs_a_live_known_builder_and_a_finite_validated_point() {
    for (race, kind, builder_kind, ability, gather) in [
        (WorkerRace::Terran, 19, 45, 319, 295),
        (WorkerRace::Protoss, 60, 84, 881, 298),
    ] {
        let mut world = world([
            Unit {
                orders: vec![order(gather)],
                ..unit(1, builder_kind)
            },
            Unit {
                orders: vec![order(23)],
                ..unit(2, builder_kind)
            },
            unit(3, 151),
            unit(4, builder_kind),
        ]);
        world.dead_units = vec![4];
        let data = UnitData {
            units: [(kind, provider(ability, 125))].into(),
        };
        let supply = SupplyProduction::observe(&world, &data, race).unwrap();
        assert_eq!(supply.kind(), kind);
        assert_eq!(supply.ability(), ability);
        assert_eq!(supply.producer_tags().collect::<Vec<_>>(), [ProducerTag(1)]);
        let mut ledger = ResourceLedger::new(bank(125, 0), supply.open_slots(), [], []);
        assert!(supply.reserve(&mut ledger, SupplyTarget::Larva).is_none());
        assert!(supply.reserve(&mut ledger, placement(2)).is_none());
        assert!(supply.reserve(&mut ledger, placement(3)).is_none());
        assert!(
            supply
                .reserve(
                    &mut ledger,
                    SupplyTarget::Placement {
                        builder: ProducerTag(1),
                        x: f32::NAN,
                        y: 20.0
                    }
                )
                .is_none()
        );
        let ready = supply.reserve(&mut ledger, placement(1)).unwrap();
        assert_eq!(
            ready.action(),
            Action::UnitCommand {
                ability,
                tags: vec![1],
                target: Target::Point { x: 25.0, y: 35.0 },
                queue: false
            }
        );
        let slot = [ready.slot()];
        ready.commit(true);
        assert_eq!(ledger.available(), bank(0, 0));
        assert!(
            ledger
                .preview(Purchase {
                    price: Resources::default(),
                    count: 1,
                    candidates: &slot,
                    claim: Claim::Producer,
                    upgrade: None,
                })
                .is_empty()
        );
    }
}

#[test]
fn observed_egg_foundation_or_builder_order_prevents_duplicate_supply() {
    for (race, kind, ability, producer_kind, pending, target) in [
        (
            WorkerRace::Zerg,
            106,
            1344,
            151,
            Unit {
                orders: vec![order(1344)],
                ..unit(1, 103)
            },
            SupplyTarget::Larva,
        ),
        (
            WorkerRace::Protoss,
            60,
            881,
            84,
            Unit {
                progress: 0.2,
                ..unit(1, 60)
            },
            placement(2),
        ),
        (
            WorkerRace::Terran,
            19,
            319,
            45,
            Unit {
                orders: vec![order(319)],
                ..unit(1, 45)
            },
            placement(2),
        ),
    ] {
        let world = world([pending, unit(2, producer_kind)]);
        let data = UnitData {
            units: [(kind, provider(ability, 100))].into(),
        };
        let supply = SupplyProduction::observe(&world, &data, race).unwrap();
        assert!(supply.observed_pending());
        let mut ledger = ResourceLedger::new(bank(200, 2), supply.open_slots(), [], []);
        assert!(supply.reserve(&mut ledger, target).is_none());
        assert_eq!(ledger.available(), bank(200, 2));
    }
}

#[test]
fn stale_slot_and_unaffordable_price_cannot_fund_a_provider() {
    let world = world([unit(1, 151)]);
    let data = UnitData {
        units: [(106, provider(1344, 100))].into(),
    };
    let supply = SupplyProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
    let mut ledger = ResourceLedger::new(
        bank(100, 2),
        [ProductionSlot {
            producer: ProducerTag(20),
            index: 0,
        }],
        [],
        [],
    );
    assert!(supply.reserve(&mut ledger, SupplyTarget::Larva).is_none());
    let mut ledger = ResourceLedger::new(bank(99, 2), supply.open_slots(), [], []);
    assert!(supply.reserve(&mut ledger, SupplyTarget::Larva).is_none());
}

#[test]
fn concurrent_supply_waits_for_distinct_foundations_and_uses_one_receipt() {
    let data = UnitData {
        units: [(60, provider(881, 100))].into(),
    };
    let foundation = Unit {
        progress: 0.5,
        ..unit(1, 60)
    };
    let mut observed = world([foundation, unit(2, 84), unit(3, 84)]);
    let supply = SupplyProduction::observe(&observed, &data, WorkerRace::Protoss).unwrap();
    let mut ledger = ResourceLedger::new(bank(200, 0), supply.open_slots(), [], []);
    assert!(!supply.can_start(1));
    assert!(supply.can_start(2));
    supply
        .reserve_to(&mut ledger, placement(2), 2)
        .unwrap()
        .commit(false);
    supply
        .reserve_to(&mut ledger, placement(2), 2)
        .unwrap()
        .commit(true);
    assert!(supply.reserve_to(&mut ledger, placement(3), 2).is_none());
    assert_eq!(ledger.available(), bank(100, 0));

    observed.allies.get_mut(&2).unwrap().orders.push(order(881));
    let walking = SupplyProduction::observe(&observed, &data, WorkerRace::Protoss).unwrap();
    assert!(!walking.can_start(2));
    observed.allies.get_mut(&2).unwrap().orders.clear();
    observed.allies.insert(
        4,
        Unit {
            progress: 0.2,
            ..unit(4, 60)
        },
    );
    let full = SupplyProduction::observe(&observed, &data, WorkerRace::Protoss).unwrap();
    assert!(!full.can_start(2));
    assert_eq!(full.started_count(), 2);
    observed.dead_units.push(1);
    let remaining = SupplyProduction::observe(&observed, &data, WorkerRace::Protoss).unwrap();
    assert_eq!(remaining.started_count(), 1);
}

#[test]
fn count_only_eggs_morphing_into_supply() {
    let data = UnitData {
        units: [(106, provider(1344, 100))].into(),
    };
    let mut seen = world([
        Unit {
            orders: vec![order(1344)],
            ..unit(1, 103)
        },
        Unit {
            orders: vec![order(1342)],
            ..unit(2, 103)
        },
        unit(3, 151),
    ]);
    let supply = SupplyProduction::observe(&seen, &data, WorkerRace::Zerg).unwrap();
    assert!(!supply.can_start(1));
    assert!(supply.can_start(2));
    assert_eq!(supply.started_count(), 1);
    seen.allies.get_mut(&2).unwrap().orders = vec![order(1344)];
    let full = SupplyProduction::observe(&seen, &data, WorkerRace::Zerg).unwrap();
    assert!(!full.can_start(2));
    assert_eq!(full.started_count(), 2);
    let mut ledger = ResourceLedger::new(bank(200, 0), full.open_slots(), [], []);
    full.reserve_to(&mut ledger, SupplyTarget::Larva, 3)
        .unwrap()
        .commit(true);
    assert_eq!(ledger.available(), bank(100, 0));
    assert!(
        full.reserve_to(&mut ledger, SupplyTarget::Larva, 3)
            .is_none()
    );
}

#[test]
fn builder_and_foundation_are_one_commitment_only_at_the_same_site() {
    let data = UnitData {
        units: [(19, provider(319, 100))].into(),
    };
    let foundation = Unit {
        x: 148.,
        y: 129.,
        progress: 0.25,
        ..unit(1, 19)
    };
    let building = Order {
        point: Some((148., 129.)),
        ..order(319)
    };
    let walking = Order {
        point: Some((148., 131.)),
        ..order(319)
    };
    let observe = |orders, site: Unit| {
        let scv = Unit {
            orders,
            ..unit(2, 45)
        };
        let w = world([scv, unit(3, 45), site]);
        SupplyProduction::observe(&w, &data, WorkerRace::Terran).unwrap()
    };
    for active in [
        building.clone(),
        Order {
            target: 1,
            ..order(319)
        },
    ] {
        let supply = observe(vec![active], foundation.clone());
        assert!(supply.observed_pending());
        assert!(!supply.can_start(1));
        assert!(supply.can_start(2));
        assert_eq!(supply.producer_tags().collect::<Vec<_>>(), [ProducerTag(3)]);
    }
    for orders in [
        vec![walking.clone()],
        vec![building.clone(), walking],
        vec![order(319)],
        vec![Order {
            target: 4,
            ..order(319)
        }],
    ] {
        assert!(!observe(orders, foundation.clone()).can_start(2));
    }
    for invalid in [
        Unit {
            health: 0.,
            ..foundation.clone()
        },
        Unit {
            progress: 1.,
            ..foundation.clone()
        },
        Unit {
            kind: 21,
            ..foundation
        },
    ] {
        assert!(!observe(vec![building.clone()], invalid).can_start(2));
    }
}
