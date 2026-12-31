use mothman::{
    actions::{Action, Target},
    economy::{
        CombatProduction, ProducerTag, ResourceLedger, Resources, SupplyProduction, SupplyTarget,
        WorkerObservation, WorkerPlan, WorkerPriority, WorkerProduction, WorkerRace,
    },
    world::{Order, Unit, UnitData, UnitType, World},
};

fn funds(minerals: u32, supply_halves: u32) -> Resources {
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

fn catalog() -> UnitData {
    UnitData {
        units: [
            (48, 560, 50, 1.0, 0.0),
            (73, 916, 100, 2.0, 0.0),
            (105, 1343, 25, 0.5, 0.0),
            (104, 1342, 50, 1.0, 0.0),
            (106, 1344, 100, 0.0, 8.0),
        ]
        .into_iter()
        .map(
            |(id, ability, mineral_cost, food_required, food_provided)| {
                (
                    id,
                    UnitType {
                        ability,
                        mineral_cost,
                        food_required,
                        food_provided,
                        ..UnitType::default()
                    },
                )
            },
        )
        .collect(),
        ..UnitData::default()
    }
}

fn ledger(plan: &CombatProduction, bank: Resources) -> ResourceLedger {
    ResourceLedger::new(bank, plan.open_slots(), plan.occupied_producers(), [])
}

#[test]
fn combat_producers_must_be_ready_grounded_powered_and_idle() {
    let world = world([
        Unit {
            orders: vec![order(561)],
            ..unit(1, 21)
        },
        Unit {
            progress: 0.9999,
            ..unit(2, 21)
        },
        Unit {
            flying: true,
            ..unit(3, 21)
        },
        unit(4, 21),
        Unit {
            powered: true,
            orders: vec![order(917)],
            ..unit(5, 62)
        },
        unit(6, 62),
        Unit {
            powered: true,
            ..unit(7, 133)
        }, // Warp Gate needs a separate placement order.
        Unit {
            powered: true,
            ..unit(8, 62)
        },
        Unit {
            orders: vec![order(1342)],
            ..unit(9, 151)
        },
        unit(10, 151),
        Unit {
            progress: 0.9999,
            ..unit(11, 89)
        },
    ]);
    let data = catalog();
    for (race, slot, busy, price, ability) in [
        (WorkerRace::Terran, 4, 1, funds(50, 2), 560),
        (WorkerRace::Protoss, 8, 5, funds(100, 4), 916),
    ] {
        let plan = CombatProduction::observe(&world, &data, race).unwrap();
        assert!(plan.prerequisites_ready());
        assert_eq!(
            plan.open_slots().map(|s| s.producer.0).collect::<Vec<_>>(),
            [slot]
        );
        assert_eq!(
            plan.occupied_producers().collect::<Vec<_>>(),
            [ProducerTag(busy)]
        );
        let mut ledger = ledger(&plan, price);
        let ready = plan.reserve(&mut ledger).unwrap();
        assert_eq!(
            ready.action(),
            Action::UnitCommand {
                ability,
                target: Target::None,
                tags: vec![slot],
                queue: false,
            }
        );
        ready.commit(true);
        assert_eq!(ledger.available(), Resources::default());
    }
    let plan = CombatProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
    assert!(!plan.prerequisites_ready());
    assert_eq!(plan.open_slots().count(), 0);
    assert!(plan.reserve(&mut ledger(&plan, funds(200, 8))).is_none());
}

#[test]
fn one_larva_funds_one_pair_and_keeps_worker_and_supply_claims_consistent() {
    let world = world([unit(1, 89), unit(2, 151), unit(3, 151), unit(4, 151)]);
    let data = catalog();
    let plan = CombatProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
    assert_eq!(plan.units_per_command(), 2);
    assert_eq!(plan.price(), funds(50, 2));
    assert!(plan.reserve(&mut ledger(&plan, funds(49, 2))).is_none());
    assert!(plan.reserve(&mut ledger(&plan, funds(50, 1))).is_none());

    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    let supply = SupplyProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
    let mut ledger = ResourceLedger::new(
        funds(300, 6),
        plan.open_slots()
            .chain(workers.open_slots())
            .chain(supply.open_slots()),
        [],
        [],
    );
    let reserved = plan.reserve(&mut ledger).unwrap();
    assert_eq!(reserved.slot().producer, ProducerTag(2));
    reserved.commit(false);
    assert_eq!(ledger.available(), funds(300, 6));

    supply
        .reserve(&mut ledger, SupplyTarget::Larva)
        .unwrap()
        .commit(true);
    let reserved = plan.reserve(&mut ledger).unwrap();
    assert_eq!(
        reserved.action(),
        Action::UnitCommand {
            ability: 1343,
            target: Target::None,
            tags: vec![3],
            queue: false,
        }
    );
    reserved.commit(true);
    assert_eq!(ledger.available(), funds(150, 4));
    assert!(
        plan.reserve(&mut ledger).is_none(),
        "other larva cannot duplicate this admission"
    );
    let drone = workers
        .reserve_workers(
            &mut ledger,
            WorkerPlan {
                target: 2,
                priority: WorkerPriority::Normal,
                home_under_attack: false,
                below_army_safety_floor: false,
                keep_available: Resources::default(),
                preserve_bare_command_centers: false,
            },
        )
        .unwrap();
    let available: Vec<_> = drone.commands().map(|(slot, _)| slot.producer.0).collect();
    assert_eq!(available, [4]);
}

#[test]
fn queued_orders_eggs_and_completed_units_block_another_first_command() {
    let data = catalog();
    for (race, producer, target, ability, tech) in [
        (WorkerRace::Terran, 21, 48, 560, 21),
        (WorkerRace::Protoss, 62, 73, 916, 62),
        (WorkerRace::Zerg, 151, 105, 1343, 89),
    ] {
        let pending_kind = if race == WorkerRace::Zerg {
            103
        } else {
            producer
        };
        let mut world = world([
            Unit {
                powered: true,
                ..unit(1, producer)
            },
            Unit {
                orders: vec![order(16), order(ability)],
                ..unit(2, pending_kind)
            },
            Unit {
                powered: true,
                ..unit(3, tech)
            },
        ]);
        let pending = CombatProduction::observe(&world, &data, race).unwrap();
        assert!(pending.observed_pending());
        assert_eq!(pending.completed_units(), 0);
        assert!(
            pending
                .reserve(&mut ledger(&pending, funds(200, 8)))
                .is_none()
        );

        assert!(
            pending
                .reserve_next(&mut ledger(&pending, funds(200, 8)))
                .is_none()
        );

        world.allies.remove(&2);
        world.allies.insert(4, unit(4, target));
        let complete = CombatProduction::observe(&world, &data, race).unwrap();
        assert!(!complete.observed_pending());
        assert_eq!(complete.completed_units(), 1);
        assert!(
            complete
                .reserve(&mut ledger(&complete, funds(200, 8)))
                .is_none()
        );

        world.dead_units.push(4);
        let after = CombatProduction::observe(&world, &data, race).unwrap();
        assert_eq!(after.completed_units(), 0);
        assert!(after.reserve(&mut ledger(&after, funds(200, 8))).is_some());
    }
}

#[test]
fn completed_tags_are_sorted_and_exclude_dead_hallucinated_and_enemy_units() {
    let mut world = world([
        unit(9, 48),
        unit(6, 48),
        unit(3, 48),
        Unit {
            hallucination: true,
            ..unit(2, 48)
        },
        Unit {
            health: 0.,
            ..unit(1, 48)
        },
        Unit {
            progress: 0.99,
            ..unit(8, 48)
        },
        unit(7, 21),
    ]);
    world.dead_units.push(6);
    world.enemies.insert(5, unit(5, 48));
    let plan = CombatProduction::observe(&world, &catalog(), WorkerRace::Terran).unwrap();
    assert_eq!(plan.completed_tags(), [3, 9]);
    assert_eq!(plan.completed_units(), 2);
    assert!(plan.observed_pending());
}

#[test]
fn repeat_production_charges_once_and_releases_rejected_reservations() {
    let world = world([unit(1, 21), unit(2, 21), unit(3, 48)]);
    let plan = CombatProduction::observe(&world, &catalog(), WorkerRace::Terran).unwrap();
    let bank = funds(100, 4);
    let mut ledger = ledger(&plan, bank);
    assert!(plan.reserve(&mut ledger).is_none());

    let reservation = plan.reserve_next(&mut ledger).unwrap();
    assert_eq!(reservation.slot().producer, ProducerTag(1));
    reservation.commit(false);
    assert_eq!(ledger.available(), bank);

    let reservation = plan.reserve_next(&mut ledger).unwrap();
    assert_eq!(reservation.slot().producer, ProducerTag(1));
    reservation.commit(true);
    assert_eq!(ledger.available(), funds(50, 2));
    assert!(
        plan.reserve_next(&mut ledger).is_none(),
        "an affordable second producer cannot duplicate production in this ledger"
    );
}

#[test]
fn already_aggregated_pair_price_is_not_doubled() {
    let mut data = catalog();
    let zergling = data.units.get_mut(&105).unwrap();
    zergling.mineral_cost = 50;
    zergling.food_required = 1.0;
    let plan = CombatProduction::observe(&World::default(), &data, WorkerRace::Zerg).unwrap();
    assert_eq!(plan.price(), funds(50, 2));
    assert_eq!(plan.units_per_command(), 2);
}

#[test]
#[ignore = "requires a captured SC2 ResponseData at MOTHMAN_WORKER_GAME_DATA"]
fn captured_catalog_prices_actual_combat_commands() {
    let path = std::env::var_os("MOTHMAN_WORKER_GAME_DATA").expect("set MOTHMAN_WORKER_GAME_DATA");
    let data = UnitData::decode(&std::fs::read(path).unwrap()).unwrap();
    for (race, kind, ability, price, output) in [
        (WorkerRace::Terran, 48, 560, funds(50, 2), 1),
        (WorkerRace::Protoss, 73, 916, funds(100, 4), 1),
        (WorkerRace::Zerg, 105, 1343, funds(50, 2), 2),
    ] {
        let plan = CombatProduction::observe(&World::default(), &data, race).unwrap();
        assert_eq!(plan.kind(), kind);
        assert_eq!(plan.ability(), ability);
        assert_eq!(plan.price(), price);
        assert_eq!(plan.units_per_command(), output);
    }
}

#[test]
fn one_surviving_ling_leaves_only_half_a_point_for_the_next_purchase() {
    let data = catalog();
    let mut w = world([unit(1, 89), unit(2, 151), unit(3, 105)]);
    w.food_cap = 22;
    w.food_used = 21;
    w.minerals = 150;
    let observe = |w: &World| CombatProduction::observe(w, &data, WorkerRace::Zerg).unwrap();
    let army = observe(&w);
    let bank = Resources::opening_bank(&w, Some(&army));
    assert_eq!(bank.supply_halves, 1);
    assert!(army.reserve_next(&mut ledger(&army, bank)).is_none());
    w.food_used = 22;
    assert_eq!(Resources::opening_bank(&w, Some(&army)).supply_halves, 0);
    w.food_used = 21;
    w.allies.insert(4, unit(4, 105));
    let army = observe(&w);
    let bank = Resources::opening_bank(&w, Some(&army));
    assert_eq!(bank.supply_halves, 2);
    assert!(army.reserve_next(&mut ledger(&army, bank)).is_some());
    let terran = world([unit(1, 21), unit(2, 48)]);
    let marine = CombatProduction::observe(&terran, &data, WorkerRace::Terran).unwrap();
    assert_eq!(Resources::opening_bank(&w, Some(&marine)).supply_halves, 2);
}

#[test]
fn idle_training_uses_another_lane_but_respects_the_shared_ledger() {
    let world = world([
        Unit {
            orders: vec![order(560)],
            ..unit(1, 21)
        },
        unit(2, 21),
        unit(3, 21),
        unit(4, 48),
    ]);
    let plan = CombatProduction::observe(&world, &catalog(), WorkerRace::Terran).unwrap();
    assert!(plan.observed_pending());
    assert_eq!(
        plan.occupied_producers().collect::<Vec<_>>(),
        [ProducerTag(1)]
    );
    assert!(
        plan.reserve_idle(&mut ledger(&plan, funds(100, 1)))
            .is_none()
    );

    let mut ledger = ledger(&plan, funds(100, 4));
    assert!(plan.reserve(&mut ledger).is_none());
    assert!(plan.reserve_next(&mut ledger).is_none());
    let reserved = plan.reserve_idle(&mut ledger).unwrap();
    assert_eq!(reserved.slot().producer, ProducerTag(2));
    reserved.commit(false);
    assert_eq!(ledger.available(), funds(100, 4));

    let reserved = plan.reserve_idle(&mut ledger).unwrap();
    assert_eq!(reserved.slot().producer, ProducerTag(2));
    reserved.commit(true);
    assert_eq!(ledger.available(), funds(50, 2));
    assert!(plan.reserve_idle(&mut ledger).is_none());
}

#[test]
fn advanced_choices_require_an_open_lane_and_enough_gas_and_supply() {
    use mothman::economy::prefer_advanced;
    for idle in [false, true] {
        for gas in [0, 49, 50, u32::MAX] {
            for free in [0, 3, 4, u32::MAX] {
                assert_eq!(
                    prefer_advanced(idle, gas, 50, free, 4),
                    idle && gas > 49 && free > 3
                );
            }
        }
    }
}

#[test]
fn gas_units_share_the_basic_producers_and_require_live_tech() {
    for (race, kind, producer, tech, gas) in [
        (WorkerRace::Zerg, 110, 151, 97, 25),
        (WorkerRace::Terran, 49, 21, 21, 50),
        (WorkerRace::Protoss, 74, 62, 72, 50),
    ] {
        let mut data = catalog();
        data.units.insert(
            kind,
            UnitType {
                ability: 900,
                food_required: 2.0,
                mineral_cost: 75,
                vespene_cost: gas,
                ..Default::default()
            },
        );
        let mut w = world([Unit {
            powered: true,
            ..unit(1, producer)
        }]);
        let observe = |w: &World| CombatProduction::observe_advanced(w, &data, race).unwrap();
        if tech != producer {
            assert!(!observe(&w).prerequisites_ready());
            w.allies.insert(
                2,
                Unit {
                    progress: 0.8,
                    powered: true,
                    ..unit(2, tech)
                },
            );
            assert!(!observe(&w).prerequisites_ready());
            w.allies.get_mut(&2).unwrap().progress = 1.;
            if race == WorkerRace::Protoss {
                w.allies.get_mut(&2).unwrap().powered = false;
                assert!(!observe(&w).prerequisites_ready());
                w.allies.get_mut(&2).unwrap().powered = true;
            }
        }
        let a = observe(&w);
        let mut bank = Resources {
            minerals: 200,
            gas: gas - 1,
            supply_halves: 10,
        };
        assert!(a.reserve_idle(&mut ledger(&a, bank)).is_none());
        bank.gas = gas;
        let mut l = ledger(&a, bank);
        a.reserve_idle(&mut l).unwrap().commit(true);
        assert_eq!(l.available().gas, 0);
        assert!(a.reserve_idle(&mut l).is_none());
        assert_eq!(a.completed_units(), 0);
        w.allies.insert(3, unit(3, kind));
        assert_eq!(observe(&w).completed_tags(), [3]);
    }
}

#[test]
fn another_queen_trains_at_the_uncovered_town_hall() {
    let mut data = catalog();
    data.units.insert(
        126,
        UnitType {
            ability: 1632,
            mineral_cost: 175,
            food_required: 2.,
            ..Default::default()
        },
    );
    let mut w = world([unit(1, 86), unit(2, 86), unit(3, 89), unit(4, 126)]);
    w.allies.get_mut(&2).unwrap().x = 23.;
    let mut plan = CombatProduction::observe_queen(&w, &data).unwrap();
    plan.prefer_uncovered_hall(&w);
    assert_eq!(plan.open_slots().next().unwrap().producer, ProducerTag(2));
    let mut ledger = ResourceLedger::new(
        funds(175, 4),
        plan.open_slots(),
        plan.occupied_producers(),
        [],
    );
    assert!(plan.reserve_next(&mut ledger).is_some());
    w.allies.get_mut(&2).unwrap().orders.push(order(1632));
    let pending = CombatProduction::observe_queen(&w, &data).unwrap();
    assert!(pending.reserve_next(&mut ledger).is_none());
}
