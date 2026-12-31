use mothman::{
    actions::{Action, Target},
    economy::{
        Claim, ProducerTag, ProductionSlot, Purchase, ResourceLedger, Resources, WorkerObservation,
        WorkerPlan, WorkerPriority, WorkerProduction, WorkerRace,
    },
    world::{Order, Unit, UnitData, UnitType, World},
};

fn funds(minerals: u32, gas: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        gas,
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

fn data(worker: u32, ability: u32, minerals: u32, gas: u32, supply: f32) -> UnitData {
    UnitData {
        units: [(
            worker,
            UnitType {
                mineral_cost: minerals,
                vespene_cost: gas,
                food_required: supply,
                ability,
                ..UnitType::default()
            },
        )]
        .into(),
        ..UnitData::default()
    }
}

fn plan(target: u32) -> WorkerPlan {
    WorkerPlan {
        target,
        priority: WorkerPriority::Normal,
        home_under_attack: false,
        below_army_safety_floor: false,
        keep_available: Resources::default(),
        preserve_bare_command_centers: false,
    }
}

fn ledger(workers: &WorkerProduction, bank: Resources) -> ResourceLedger {
    ResourceLedger::new(bank, workers.open_slots(), workers.occupied_producers(), [])
}

#[test]
fn each_race_issues_patch_priced_commands_only_from_compatible_physical_producers() {
    let world = world([
        unit(1, 18),
        unit(2, 130),
        unit(3, 132),
        unit(4, 59),
        unit(5, 151),
        Unit {
            flying: true,
            ..unit(6, 132)
        },
        Unit {
            progress: 0.80,
            ..unit(7, 59)
        },
        Unit {
            orders: vec![order(1450)],
            ..unit(8, 18)
        },
        Unit {
            orders: vec![order(1343)],
            ..unit(9, 151)
        },
        unit(10, 86), // Hatchery, never a physical Drone producer.
        // A visible Nexus one frame before completion rejected Train Probe.
        Unit {
            progress: 0.999375,
            ..unit(12, 59)
        },
        Unit {
            progress: 0.999375,
            ..unit(13, 18)
        },
        Unit {
            hallucination: true,
            ..unit(11, 59)
        },
    ]);
    for (race, kind, ability, expected) in [
        (WorkerRace::Terran, 45, 524, &[3, 2, 1][..]),
        (WorkerRace::Protoss, 84, 1006, &[4][..]),
        (WorkerRace::Zerg, 104, 1342, &[5][..]),
    ] {
        let data = data(kind, ability, 61, 8, 1.5);
        let workers =
            WorkerProduction::observe(&world, &data, race, WorkerObservation::default(), |u| {
                40 - u.tag as u32
            })
            .unwrap();
        assert_eq!(
            workers
                .open_slots()
                .map(|s| s.producer.0)
                .collect::<Vec<_>>(),
            expected
        );
        let mut ledger = ledger(&workers, funds(122, 16, 3));
        let reservation = workers.reserve_workers(&mut ledger, plan(10)).unwrap();
        let commands: Vec<_> = reservation.commands().collect();
        assert_eq!(
            commands.len(),
            1,
            "3 half-supply units fund only one command"
        );
        assert_eq!(
            commands[0].1,
            Action::UnitCommand {
                ability,
                target: Target::None,
                tags: vec![expected[0]],
                queue: false
            }
        );
        reservation.commit(&[commands[0].0]).unwrap();
        assert_eq!(ledger.available(), funds(61, 8, 0));
    }
}

#[test]
fn populations_include_existing_workers_pending_workers_and_visible_orders_once() {
    let world = world([
        unit(1, 104),
        unit(2, 104),
        unit(3, 104),
        Unit {
            orders: vec![order(1342)],
            ..unit(10, 103)
        },
        Unit {
            orders: vec![order(1343)],
            ..unit(11, 103)
        },
        unit(12, 151),
        unit(13, 151),
    ]);
    let data = data(104, 1342, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation {
            harvesters: 2,
            workers_including_orders: 4,
            unobserved: &[
                ProducerTag(10),
                ProducerTag(12),
                ProducerTag(12),
                ProducerTag(0),
            ],
        },
        |_| 0,
    )
    .unwrap();
    assert_eq!(workers.workers_including_orders(), 5);
    assert_eq!(
        workers
            .open_slots()
            .map(|s| s.producer.0)
            .collect::<Vec<_>>(),
        [13]
    );
    let mut ledger = ledger(&workers, funds(150, 0, 8));
    assert!(workers.reserve_workers(&mut ledger, plan(5)).is_none());

    let terran_world = World {
        allies: [
            unit(1, 45),
            Unit {
                orders: vec![order(524), order(524)],
                ..unit(20, 132)
            },
        ]
        .into_iter()
        .map(|u| (u.tag, u))
        .collect(),
        ..World::default()
    };
    let data = self::data(45, 524, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &terran_world,
        &data,
        WorkerRace::Terran,
        WorkerObservation {
            harvesters: 1,
            workers_including_orders: 3,
            unobserved: &[ProducerTag(20)],
        },
        |_| 0,
    )
    .unwrap();
    assert_eq!(workers.workers_including_orders(), 3);
    assert_eq!(
        workers.occupied_producers().collect::<Vec<_>>(),
        [ProducerTag(20)]
    );
    assert_eq!(workers.open_slots().count(), 0);
}

#[test]
fn shared_ledger_rechecks_deficit_and_only_commits_admitted_workers() {
    let world = world((1..=4).map(|id| unit(id, 151)));
    let data = data(104, 1342, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    let mut ledger = ledger(&workers, funds(150, 0, 8));
    let first_slot = ProductionSlot {
        producer: ProducerTag(1),
        index: 0,
    };
    let larva = [first_slot];
    ledger
        .reserve(Purchase {
            price: funds(50, 0, 2),
            count: 1,
            candidates: &larva,
            claim: Claim::Producer,
            upgrade: None,
        })
        .unwrap()
        .commit(&larva)
        .unwrap();
    let batch = workers.reserve_workers(&mut ledger, plan(2)).unwrap();
    let issued: Vec<_> = batch.commands().map(|(slot, _)| slot).collect();
    assert_eq!(
        issued.iter().map(|s| s.producer.0).collect::<Vec<_>>(),
        [2, 3]
    );
    batch.commit(&issued[..1]).unwrap();

    let second_pass = workers.reserve_workers(&mut ledger, plan(2)).unwrap();
    assert_eq!(
        second_pass
            .commands()
            .map(|(s, _)| s.producer.0)
            .collect::<Vec<_>>(),
        [3]
    );
    second_pass.commit(&[]).unwrap();
    assert_eq!(ledger.available(), funds(50, 0, 4));
    let retry = workers.reserve_workers(&mut ledger, plan(2)).unwrap();
    let slot = retry.commands().next().unwrap().0;
    retry.commit(&[slot]).unwrap();
    assert!(workers.reserve_workers(&mut ledger, plan(2)).is_none());
    assert_eq!(ledger.available(), funds(0, 0, 2));
}

#[test]
fn larva_split_uses_the_affordable_count_and_preserves_prioritized_production() {
    let world = world((1..=8).map(|id| unit(id, 151)));
    let data = data(104, 1342, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    let mut ledger = ledger(&workers, funds(250, 0, 16));
    let first_pass = WorkerPlan {
        priority: WorkerPriority::AffordableLarvaShare {
            quota: 4,
            worker_fraction: 0.60,
        },
        keep_available: funds(50, 0, 0),
        ..plan(10)
    };
    let reserved = workers.reserve_workers(&mut ledger, first_pass).unwrap();
    let slots: Vec<_> = reserved.commands().map(|(slot, _)| slot).collect();
    assert_eq!(slots.len(), 2); // Floor(4 affordable after protection * 0.6).
    reserved.commit(&slots).unwrap();
    assert_eq!(ledger.available(), funds(150, 0, 12));
    assert_eq!(
        workers
            .reserve_workers(&mut ledger, plan(10))
            .unwrap()
            .commands()
            .count(),
        3
    );
}

#[test]
fn terran_morph_protection_keeps_the_bare_hall_and_minerals_free() {
    let world = world([unit(1, 18), unit(2, 132), unit(3, 130)]);
    let data = data(45, 524, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Terran,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    let mut ledger = ledger(&workers, funds(200, 0, 4));
    let protected = WorkerPlan {
        preserve_bare_command_centers: true,
        keep_available: funds(150, 0, 0),
        ..plan(10)
    };
    let reserved = workers.reserve_workers(&mut ledger, protected).unwrap();
    let slots: Vec<_> = reserved.commands().map(|(slot, _)| slot).collect();
    assert_eq!(slots.len(), 1);
    assert_eq!(slots[0].producer.0, 2);
    reserved.commit(&slots).unwrap();
    assert!(workers.reserve_workers(&mut ledger, protected).is_none());
    let town_halls = [ProductionSlot {
        producer: ProducerTag(1),
        index: 0,
    }];
    let morph = Purchase {
        price: funds(150, 0, 0),
        count: 1,
        candidates: &town_halls,
        claim: Claim::Producer,
        upgrade: None,
    };
    assert_eq!(ledger.preview(morph), town_halls);
}

#[test]
fn acute_town_hall_pause_and_unknown_data_fail_closed() {
    let world = world([unit(1, 59)]);
    let pressure = WorkerPlan {
        home_under_attack: true,
        below_army_safety_floor: true,
        ..plan(16)
    };
    let spec = data(84, 1006, 50, 0, 1.0);
    let workers = WorkerProduction::observe(
        &world,
        &spec,
        WorkerRace::Protoss,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    assert!(
        workers
            .reserve_workers(&mut ledger(&workers, funds(99, 0, 4)), pressure)
            .is_none()
    );
    assert!(
        workers
            .reserve_workers(&mut ledger(&workers, funds(100, 0, 4)), pressure)
            .is_some()
    );
    for invalid in [
        data(84, 0, 50, 0, 1.0),
        data(84, 1006, 50, 0, f32::NAN),
        UnitData::default(),
    ] {
        assert!(
            WorkerProduction::observe(
                &world,
                &invalid,
                WorkerRace::Protoss,
                WorkerObservation::default(),
                |_| 0
            )
            .is_none()
        );
    }
}

#[test]
#[ignore = "requires a captured SC2 ResponseData at MOTHMAN_WORKER_GAME_DATA"]
fn captured_game_data_prices_all_three_live_worker_commands() {
    let path = std::env::var_os("MOTHMAN_WORKER_GAME_DATA").expect("set MOTHMAN_WORKER_GAME_DATA");
    let data = UnitData::decode(&std::fs::read(path).unwrap()).unwrap();
    for (race, producer, expected_ability) in [
        (WorkerRace::Zerg, 151, 1342),
        (WorkerRace::Terran, 18, 524),
        (WorkerRace::Protoss, 59, 1006),
    ] {
        let world = world([unit(1, producer)]);
        let workers =
            WorkerProduction::observe(&world, &data, race, WorkerObservation::default(), |_| 0)
                .unwrap();
        let mut ledger = ledger(&workers, funds(50, 0, 2));
        let reserved = workers.reserve_workers(&mut ledger, plan(1)).unwrap();
        let (slot, action) = reserved.commands().next().unwrap();
        assert_eq!(
            action,
            Action::UnitCommand {
                ability: expected_ability,
                target: Target::None,
                tags: vec![1],
                queue: false
            }
        );
        reserved.commit(&[slot]).unwrap();
        assert_eq!(ledger.available(), Resources::default());
    }
}

#[test]
fn contamination_preserves_queues_and_releases_a_producer_on_removal() {
    let data = data(45, 524, 50, 0, 1.);
    let mut w = world([unit(1, 18), unit(2, 132), unit(3, 18)]);
    w.allies.get_mut(&1).unwrap().buffs.push(36);
    w.allies.get_mut(&3).unwrap().buffs.push(36);
    w.allies.get_mut(&3).unwrap().orders.push(order(524));
    let observe = |w: &World| {
        WorkerProduction::observe(
            w,
            &data,
            WorkerRace::Terran,
            WorkerObservation::default(),
            |_| 0,
        )
        .unwrap()
    };
    let production = observe(&w);
    assert_eq!(production.workers_including_orders(), 1);
    assert_eq!(
        production
            .open_slots()
            .map(|s| s.producer.0)
            .collect::<Vec<_>>(),
        [2]
    );
    assert_eq!(production.occupied_producers().count(), 2);
    w.allies.get_mut(&1).unwrap().buffs.clear();
    assert_eq!(observe(&w).open_slots().count(), 2);
}
