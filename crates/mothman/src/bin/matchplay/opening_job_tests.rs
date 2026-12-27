use super::*;
use mothman::world::{Order, Unit, UnitType};

const FOUNDATION: u64 = 2;
const FIRST_WORKER: u64 = 10;
const GEYSER: u64 = 100;

#[test]
fn book_releases_once_after_fifty_or_immediately_on_pressure() {
    let book = mothman::books::catalog()
        .lookup("ZvT-16-HATCH-MACRO")
        .unwrap();
    let job = book_order::Job {
        step: &book.steps[9],
        following: &book.steps[10..],
        triggered: false,
        ready: true,
    };
    // The two upcoming Queen starts are at 31 and 34 supply.
    assert!(job.needs_room(36));
    assert!(!job.needs_room(37));
    let provider = book_order::Job {
        step: &book.steps[4],
        ..job
    };
    assert!(!provider.needs_room(22));
    for danger in [false, true] {
        let mut opening = book_order::Opening::new(Some(book));
        let mut w = World {
            food_used: 50,
            tick: 1200,
            ..Default::default()
        };
        assert!(opening.observe(&w, Some(job), false).is_some());
        w.tick += 4;
        if !danger {
            w.food_used += 1;
        }
        assert!(opening.observe(&w, Some(job), danger).is_none());
        w.tick += 4;
        w.food_used = 35;
        assert!(opening.observe(&w, Some(job), false).is_none());
        assert_eq!(
            opening.release,
            Some((1204, if danger { "pressure" } else { "past_opening" }))
        );
    }
    let pvt = mothman::books::catalog()
        .lookup("PvT-19-NEXUS-BLINK-COLOSSUS")
        .unwrap();
    let mut opening = book_order::Opening::new(Some(pvt));
    let milestone = pvt
        .steps
        .iter()
        .find(|step| step.trigger.threshold == 52.)
        .unwrap();
    let job = book_order::Job {
        step: milestone,
        following: &[],
        ..job
    };
    let mut w = World {
        food_used: 52,
        ..Default::default()
    };
    assert!(opening.observe(&w, Some(job), false).is_some());
    w.food_used += 1;
    assert!(opening.observe(&w, Some(job), false).is_none());
}

#[test]
fn every_standard_structure_has_a_placement_path() {
    use mothman::books::{StepKind, catalog, symbols};
    let mut books = 0;
    for book in catalog().macro_books() {
        books += 1;
        for step in book.steps.iter().filter(|s| s.kind == StepKind::Build) {
            if matches!(
                step.target_sym.as_str(),
                "pylon" | "supply-depot" | "assimilator" | "refinery" | "extractor"
            ) {
                continue;
            }
            let job = book_order::Job {
                step,
                following: &[],
                triggered: true,
                ready: true,
            };
            let kind = job
                .building()
                .unwrap_or_else(|| panic!("unhandled structure {}", step.target_sym));
            assert_eq!(symbols::unit(kind.kind()), Some(step.target_sym.as_str()));
            assert_eq!(
                kind.consumes_worker(),
                book.source.starts_with("builds/zerg/")
            );
        }
    }
    assert_eq!(books, 9);
}

#[test]
fn book_uses_a_ready_powered_producer_and_checks_the_live_ability() {
    let book = mothman::books::catalog()
        .lookup("PvT-19-NEXUS-BLINK-COLOSSUS")
        .unwrap();
    let mut job = book_order::Job {
        step: book.steps.iter().find(|s| s.target_sym == "adept").unwrap(),
        following: &[],
        triggered: true,
        ready: false,
    };
    let mut data = UnitData::default();
    data.units.insert(
        311,
        UnitType {
            ability: 922,
            mineral_cost: 100,
            vespene_cost: 25,
            food_required: 2.,
            ..Default::default()
        },
    );
    let mut world = World::default();
    world.allies.insert(7, unit(7, 62, 1.));
    let race = WorkerRace::Protoss;
    assert!(job.product(&world, &data, race).is_none());
    job.ready = true;
    assert_eq!(
        job.product(&world, &data, race)
            .unwrap()
            .open_slots()
            .count(),
        0
    );
    world.allies.get_mut(&7).unwrap().powered = true;
    let plan = job.product(&world, &data, race).unwrap();
    assert_eq!(plan.open_slots().next().unwrap().producer, ProducerTag(7));
    data.units.get_mut(&311).unwrap().ability += 1;
    assert!(job.product(&world, &data, race).is_none());
}

#[test]
fn a_parallel_morph_can_use_an_idle_hall_during_an_army_gas_wait() {
    let book = mothman::books::catalog()
        .lookup("TvZ-REAPER-FE-111-BIO-TANK")
        .unwrap();
    let job = |i: usize| book_order::Job {
        step: &book.steps[i],
        following: &book.steps[i + 1..],
        triggered: true,
        ready: true,
    };
    let (train, morph) = (job(3), job(4));
    let cash = Resources {
        minerals: 200,
        gas: 44,
        supply_halves: 10,
    };
    let pick = |next, funds| train.prefer_parallel(next, funds).step.target_sym.as_str();
    assert_eq!(pick(morph, cash), "orbital-command");
    assert_eq!(
        pick(
            morph,
            Resources {
                minerals: 199,
                ..cash
            }
        ),
        "reaper"
    );
    assert_eq!(pick(morph, Resources { gas: 50, ..cash }), "reaper");
    assert_eq!(
        pick(
            book_order::Job {
                ready: false,
                ..morph
            },
            cash
        ),
        "reaper"
    );
    assert_eq!(
        pick(
            book_order::Job {
                triggered: false,
                ..morph
            },
            cash
        ),
        "reaper"
    );
}

#[test]
fn worker_uses_a_paid_foundation_window_without_delaying_the_orbital() {
    let book = mothman::books::catalog()
        .lookup("TvP-REAPER-FE-3RAX-STIM")
        .unwrap();
    let job = book_order::Job {
        step: &book.steps[3],
        following: &book.steps[4..],
        triggered: false,
        ready: false,
    };
    assert_eq!(job.step.target_sym, "reaper");
    let (mut world, data) = opening();
    world.food_cap = 23;
    world.food_used = 17;
    let decide = |w: &World, cash| {
        let mut frame = observed(w, &data);
        frame.workers_wanted += 1;
        frame
            .worker_window(w, &data, bank(cash, 12), job)
            .map(|c| c.name())
    };
    // A half-built Barracks leaves two SCV cycles. At 80 percent a
    // fresh SCV would occupy the hall when it should morph.
    assert_eq!(decide(&world, 250), Some("worker"));
    assert_ne!(decide(&world, 49), Some("worker"));
    world.food_used = 18;
    assert_eq!(decide(&world, 250), Some("save"));
    world.food_used = 17;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 0.8;
    assert_eq!(decide(&world, 250), Some("save"));
    world.allies.insert(3, unit(3, 18, 1.));
    assert_eq!(decide(&world, 250), Some("save"));
    world.dead_units.push(FOUNDATION);
    assert_eq!(decide(&world, 250), None);
}

#[test]
fn two_nexuses_can_train_a_probe_while_the_robotics_facility_finishes() {
    let book = mothman::books::catalog()
        .lookup("PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON")
        .unwrap();
    let index = book
        .steps
        .iter()
        .position(|step| step.target_sym == "immortal")
        .unwrap();
    let job = book_order::Job {
        step: &book.steps[index],
        following: &book.steps[index + 1..],
        triggered: false,
        ready: false,
    };
    let mut data = UnitData::default();
    for (kind, ability, minerals, food, capacity, structure) in [
        (59, 880, 400, 0., 15., true),
        (60, 881, 100, 0., 8., true),
        (62, 883, 150, 0., 0., true),
        (71, 893, 150, 0., 0., true),
        (73, 916, 100, 2., 0., false),
        (84, 1006, 50, 1., 0., false),
    ] {
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost: minerals,
                build_loops: 800.,
                structure,
                food_required: food,
                food_provided: capacity,
                ..Default::default()
            },
        );
    }
    let mut world = World {
        food_used: 36,
        food_cap: 41,
        ..Default::default()
    };
    world.allies.insert(1, unit(1, 59, 1.));
    world.allies.insert(FOUNDATION, unit(FOUNDATION, 71, 0.5));
    world.allies.insert(3, unit(3, 59, 1.));
    world
        .allies
        .insert(FIRST_WORKER, unit(FIRST_WORKER, 84, 1.));
    let observe = |w: &World| {
        let mut frame = Frame::observe(
            w,
            &data,
            WorkerRace::Protoss,
            false,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        frame.workers_wanted = 3;
        frame
    };
    let frame = observe(&world);
    let decide = |minerals, supply| {
        frame
            .worker_window(
                &world,
                &data,
                Resources {
                    gas: 100,
                    ..bank(minerals, supply)
                },
                job,
            )
            .map(|choice| choice.name())
    };
    assert_eq!(decide(300, 10), Some("worker"));
    assert_eq!(decide(299, 10), Some("save"));
    assert_eq!(decide(300, 9), Some("save"));
    assert_eq!(
        frame.pending_training(&world, &data, job),
        Some(Resources {
            gas: 100,
            ..bank(350, 12)
        })
    );
    let mut frame = frame;
    frame.workers_wanted = 2;
    assert_eq!(
        frame.pending_training(&world, &data, job),
        Some(Resources {
            gas: 100,
            ..bank(300, 10)
        })
    );
    frame.threatened = true;
    assert_eq!(frame.pending_training(&world, &data, job), None);

    world.allies.get_mut(&3).unwrap().progress = 0.5;
    assert_eq!(observe(&world).pending_training(&world, &data, job), None);
    assert!(
        observe(&world)
            .worker_window(&world, &data, bank(300, 10), job)
            .is_none()
    );
}

#[test]
fn book_worker_has_no_credit_against_an_earlier_reservation() {
    let (mut world, data) = opening();
    world.minerals = 100;
    world.food_cap = 23;
    let frame = observed(&world, &data);
    let mut ledger = frame.ledger(&world);
    ledger.protect(Resources {
        minerals: 75,
        ..Default::default()
    });
    let workers = &frame.workers;
    let choice = book_order::Choice::Worker(workers, workers.workers_including_orders() + 1);
    assert!(choice.reserve(&mut ledger).is_none());
    assert_eq!(ledger.available().minerals, 25);
}

fn opening() -> (World, UnitData) {
    let mut data = UnitData::default();
    for (kind, ability, mineral_cost, build_loops, structure, food_required, food_provided) in [
        (18, 318, 400, 1600., true, 0., 15.),
        (19, 319, 100, 480., true, 0., 8.),
        (20, 320, 75, 448., true, 0., 0.),
        (21, 321, 150, 1024., true, 0., 0.),
        (45, 524, 50, 256., false, 1., 0.),
        (48, 560, 50, 400., false, 1., 0.),
        (49, 561, 50, 720., false, 1., 0.),
    ] {
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost,
                build_loops,
                structure,
                food_required,
                food_provided,
                ..Default::default()
            },
        );
    }
    let mut world = World::default();
    world.allies.insert(1, unit(1, 18, 1.));
    world.allies.insert(FOUNDATION, unit(FOUNDATION, 21, 0.5));
    for tag in FIRST_WORKER..FIRST_WORKER + 16 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    for tag in 40..48 {
        world.neutral.insert(
            tag,
            Unit {
                mineral_contents: 1500,
                x: 4.,
                y: (tag - 40) as f32,
                ..unit(tag, 341, 1.)
            },
        );
    }
    world.neutral.insert(
        GEYSER,
        Unit {
            vespene_contents: 2250,
            x: 5.,
            ..unit(GEYSER, 342, 1.)
        },
    );
    (world, data)
}

fn unit(tag: u64, kind: u32, progress: f32) -> Unit {
    Unit {
        tag,
        kind,
        progress,
        health: 45.,
        ..Default::default()
    }
}

fn observed(world: &World, data: &UnitData) -> Frame {
    Frame::observe(
        world,
        data,
        WorkerRace::Terran,
        true,
        true,
        0,
        &Default::default(),
    )
    .unwrap()
}

#[test]
fn workers_can_only_use_the_remainder_of_whole_army_orders() {
    for jobs in (0..=30).step_by(3) {
        let budget = 64 + jobs.min(24);
        for hidden in 0..=jobs {
            let visible = budget - hidden;
            for used in budget..=200 {
                let free = 200 - used;
                for cost in [1, 2] {
                    let target = worker_limit(jobs, hidden, visible, used, cost * 2);
                    let hires = target - visible;
                    assert_eq!((free - hires) / cost, free / cost);
                    assert_eq!((free - hires) % cost, 0);
                    // Accepting that order must not open another hire.
                    assert_eq!(
                        worker_limit(jobs, hidden, target, used + hires, cost * 2),
                        target
                    );
                }
            }
        }
    }
}

#[test]
fn extra_bases_do_not_spend_the_reinforcement_budget_on_workers() {
    let (mut world, data) = opening();
    world.minerals = 5700;
    world.food_cap = 200;
    // Five mineral lines, four productive refineries, three SCVs inside.
    for i in 0..4 {
        let x = 30. * (i + 1) as f32;
        let hall = 1000 + 10 * i;
        world.allies.insert(
            hall,
            Unit {
                x,
                ..unit(hall, 18, 1.)
            },
        );
        world.allies.insert(
            hall + 1,
            Unit {
                x: x + 5.,
                vespene_contents: 1000,
                ..unit(hall + 1, 20, 1.)
            },
        );
        for tag in hall + 2..hall + 10 {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 1500,
                    x: x + 4.,
                    y: (tag - hall - 2) as f32,
                    ..unit(tag, 341, 1.)
                },
            );
        }
    }
    for tag in FIRST_WORKER + 16..FIRST_WORKER + 73 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    let observe = |w: &World| {
        Frame::observe(
            w,
            &data,
            WorkerRace::Terran,
            true,
            true,
            3,
            &Default::default(),
        )
        .unwrap()
    };
    for used in [199, 100] {
        world.food_used = used;
        let mut frame = observe(&world);
        assert_eq!(frame.workers_wanted + 3, 92);
        frame.workers_wanted += 8; // Jobs forecast at an incoming base.
        assert_eq!(
            frame.hire_target(),
            frame.workers.workers_including_orders()
        );
        assert_eq!(
            frame.independent_demand(&world, &data, bank(5700, 200), 480., 5, true),
            0
        );
    }
    // A dead SCV opens a single slot across all five town halls.
    world.allies.remove(&FIRST_WORKER);
    let frame = observe(&world);
    let mut ledger = frame.ledger(&world);
    let plan = WorkerPlan {
        target: frame.hire_target(),
        priority: WorkerPriority::Normal,
        home_under_attack: false,
        below_army_safety_floor: false,
        keep_available: Resources::default(),
        preserve_bare_command_centers: false,
    };
    let request = frame.workers.reserve_workers(&mut ledger, plan).unwrap();
    assert_eq!(request.commands().count(), 1);
    request.commit(&[]).unwrap();
    let retry = frame.workers.reserve_workers(&mut ledger, plan).unwrap();
    let slot = retry.commands().next().unwrap().0;
    retry.commit(&[slot]).unwrap();
    assert!(frame.workers.reserve_workers(&mut ledger, plan).is_none());
    world
        .allies
        .get_mut(&slot.producer.0)
        .unwrap()
        .orders
        .push(Order {
            ability: 524,
            ..Default::default()
        });
    let pending = observe(&world);
    assert_eq!(
        pending.workers.workers_including_orders(),
        pending.hire_target()
    );
}

#[test]
fn a_pulled_line_funds_the_first_marine_and_a_replacement_before_extra_capacity() {
    let (mut world, data) = opening();
    world.food_cap = 23;
    world.food_used = 16;
    world
        .allies
        .get_mut(&FIRST_WORKER)
        .unwrap()
        .orders
        .push(Order {
            ability: 321,
            ..Default::default()
        });
    for minerals in 0..=300 {
        world.minerals = minerals;
        let mut frame = observed(&world, &data);
        let mut ledger = frame.ledger(&world);
        assert!(frame.recovery(&data, &mut ledger).is_none());
        assert_eq!(ledger.available().minerals, minerals);
        frame.worker_raid = true;
        frame.observe_pull(&world, &mut None);
        assert!(frame.recovery(&data, &mut ledger).is_none());
        let free = ledger.available().minerals;
        // The first 50 pays for a Marine. The second 50 restarts mining.
        assert_eq!(free >= 50, minerals >= 150);
        assert_eq!(free >= 150, minerals >= 250);
    }
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    for minerals in [50, 85, 100, 150] {
        world.minerals = minerals;
        let mut frame = observed(&world, &data);
        frame.worker_raid = true;
        frame.observe_pull(&world, &mut None);
        let mut ledger = frame.ledger(&world);
        assert!(frame.recovery(&data, &mut ledger).is_none());
        assert!(frame.combat.reserve_idle(&mut ledger).is_some());
    }
}

#[test]
fn the_first_marine_reserve_follows_the_live_builder() {
    let (mut world, data) = opening();
    world.minerals = 105;
    world.food_cap = 23;
    let available = |world: &World| {
        let mut frame = observed(world, &data);
        frame.worker_raid = true;
        frame.observe_pull(world, &mut None);
        let mut ledger = frame.ledger(world);
        assert!(frame.recovery(&data, &mut ledger).is_none());
        ledger.available().minerals
    };
    assert_eq!(available(&world), 55);
    world
        .allies
        .get_mut(&FIRST_WORKER)
        .unwrap()
        .orders
        .push(Order {
            ability: 1,
            target: FOUNDATION,
            ..Default::default()
        });
    assert_eq!(available(&world), 5);
    world.dead_units.push(FIRST_WORKER);
    assert_eq!(available(&world), 55);
}

#[test]
fn resuming_a_gather_order_does_not_release_the_last_workers_minerals() {
    let (mut world, data) = opening();
    world.score = Some(mothman::world::PlayerScore {
        collected_minerals: Some(470.),
        ..Default::default()
    });
    let mut last = None;
    let mut frame = observed(&world, &data);
    frame.worker_raid = true;
    frame.observe_pull(&world, &mut last);
    assert!(frame.income_stalled);
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 3;
    let mut frame = observed(&world, &data);
    frame.observe_pull(&world, &mut last);
    assert!(frame.income_stalled);
    world.score.as_mut().unwrap().collected_minerals = Some(475.);
    frame.observe_pull(&world, &mut last);
    assert!(!frame.income_stalled);
    assert_eq!(last, None);
}

#[test]
fn an_abandoned_barracks_cannot_protect_the_next_scv() {
    let (mut world, data) = opening();
    world.food_cap = 23;
    world.minerals = 100;
    world.allies.retain(|_, u| u.kind != 45);
    world.enemies.insert(83, unit(83, 104, 1.));
    let mut frame = observed(&world, &data);
    frame.worker_raid = true;
    frame.observe_pull(&world, &mut None);
    assert_eq!(frame.line_blocker, Some(83));
    let mut ledger = frame.ledger(&world);
    assert!(matches!(
        frame
            .recovery(&data, &mut ledger)
            .unwrap()
            .reserve(&mut ledger),
        Some(PurchasePlan::Workers(_))
    ));
}

#[test]
fn a_covered_depleted_line_replaces_miners_until_they_can_fund_a_worker_cycle() {
    let (mut world, data) = opening();
    world.food_cap = 23;
    world.minerals = 50;
    world.allies.retain(|_, u| u.kind != 45);
    world.allies.insert(120, unit(120, 48, 1.));
    for n in 1..=6 {
        world.allies.insert(n + 10, unit(n + 10, 45, 1.));
        let mut frame = observed(&world, &data);
        let mut ledger = frame.ledger(&world);
        assert_eq!(frame.recovery(&data, &mut ledger).is_some(), n < 5);
        frame.worker_raid = true;
        assert!(frame.recovery(&data, &mut ledger).is_none());
    }
}

#[test]
fn only_finished_fighters_cover_the_worker_budget_after_a_tech_switch() {
    let (mut world, data) = opening();
    world.allies.insert(61, unit(61, 48, 1.));
    world.allies.insert(62, unit(62, 49, 0.9));
    assert!(observed(&world, &data).has_defender());
    world.allies.remove(&61);
    assert!(!observed(&world, &data).has_defender());
    world.allies.get_mut(&62).unwrap().progress = 1.;
    assert!(observed(&world, &data).has_defender());
    world.allies.remove(&62);
    assert!(!observed(&world, &data).has_defender());
}

fn bank(minerals: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        supply_halves,
        ..Default::default()
    }
}

#[test]
fn gas_staffing_requires_an_observed_foundation() {
    let (mut world, data) = opening();
    let cash = bank(575, 4);
    assert_eq!(observed(&world, &data).workers_wanted, 16);
    assert_eq!(
        observed(&world, &data).gas_worker_target(&world, &data, cash),
        Some((19, bank(525, 2)))
    );

    let mut foundation = world.allies.remove(&FOUNDATION).unwrap();
    let builder = world.allies.get_mut(&FIRST_WORKER).unwrap();
    builder.orders.push(Order {
        ability: 321,
        ..Default::default()
    });
    let frame = observed(&world, &data);
    assert!(frame.building.observed_pending());
    assert_eq!(frame.gas_worker_target(&world, &data, cash), None);

    foundation.progress = 0.75; // Exactly one 256-loop worker cycle remains.
    world.allies.insert(FOUNDATION, foundation);
    assert_eq!(
        observed(&world, &data).gas_worker_target(&world, &data, cash),
        Some((19, bank(525, 2)))
    );

    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    assert_eq!(
        observed(&world, &data).gas_worker_target(&world, &data, cash),
        None
    );
}

#[test]
fn opening_job_protects_minerals_and_supply() {
    let (mut world, data) = opening();
    let decide = |world: &World, minerals, supply| {
        observed(world, &data).gas_worker_target(world, &data, bank(minerals, supply))
    };
    assert_eq!(decide(&world, 574, 4), None);
    assert_eq!(decide(&world, 575, 3), None);
    assert_eq!(decide(&world, 575, 4), Some((19, bank(525, 2))));

    // The first defender can start while this worker is still training.
    // Its reservation and the two construction bills are still due.
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 0.751;
    assert_eq!(decide(&world, 575, 4), Some((19, bank(525, 2))));
    assert_eq!(decide(&world, 574, 4), None);
    assert_eq!(decide(&world, 575, 3), None);
}

#[test]
fn projected_income_releases_only_the_part_due_after_the_worker() {
    let (mut world, data) = opening();
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 16;
    let goal =
        |world: &World, cash| observed(world, &data).gas_worker_target(world, &data, bank(cash, 4));
    // 512 loops of projected mining cover 353 of the 525 minerals.
    assert_eq!(goal(&world, 221), None);
    assert_eq!(goal(&world, 222), Some((19, bank(172, 2))));
    // The same bank can no longer fund the worker after half the time elapses.
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 0.75;
    assert_eq!(goal(&world, 222), None);
}

#[test]
fn opening_job_skips_unsafe_or_rush_openings_and_unavailable_producers() {
    let (mut world, data) = opening();
    let cash = bank(575, 4);
    let mut frame = observed(&world, &data);
    frame.threatened = true;
    assert_eq!(frame.gas_worker_target(&world, &data, cash), None);

    frame.threatened = false;
    frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
    assert!(frame.rush.is_some());
    assert_eq!(frame.gas_worker_target(&world, &data, cash), None);

    world.allies.get_mut(&1).unwrap().orders.push(Order {
        ability: 524,
        ..Default::default()
    });
    let frame = observed(&world, &data);
    assert!(frame.workers.open_slots().next().is_none());
    assert_eq!(frame.gas_worker_target(&world, &data, cash), None);
    world.allies.get_mut(&1).unwrap().orders.clear();

    world.neutral.remove(&GEYSER);
    assert_eq!(
        observed(&world, &data).gas_worker_target(&world, &data, cash),
        None
    );
}

#[test]
fn funded_production_keeps_one_provider_ahead_without_oversupplying() {
    let (mut world, data) = opening();
    world.food_cap = 54;
    world.food_used = 48;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    let cash = bank(550, 12);
    let goal = |w: &World, b| {
        observed(w, &data).supply_goal(w, &data, b, 4, super::super::natural::Action::Wait)
    };
    assert_eq!(goal(&world, cash), 0);
    world.allies.insert(3, unit(3, 18, 1.));
    assert_eq!(goal(&world, bank(549, 12)), 0);
    assert_eq!(goal(&world, cash), 1);
    world.allies.insert(4, unit(4, 19, 0.5));
    assert_eq!(goal(&world, cash), 0);
    world.food_used = world.food_cap;
    assert_eq!(goal(&world, bank(550, 0)), 2);
    world.food_cap = 192;
    world.food_used = 192;
    assert_eq!(goal(&world, bank(550, 0)), 1);
}

#[test]
fn start_supply_before_the_last_parallel_round_including_during_a_rush() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_cap = 23;
    world.food_used = 16;
    world.allies.insert(3, unit(3, 21, 1.));
    world.allies.insert(4, unit(4, 21, 1.));
    let goal = |world: &World, data: &UnitData, action| {
        let mut frame = observed(world, data);
        frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
        frame.supply_goal(world, data, bank(235, 14), 4, action)
    };
    // Two Barracks plus a third under construction can consume seven
    // slots including a worker before the Depot arrives.
    assert_eq!(goal(&world, &data, Action::Wait), 1);
    assert_eq!(goal(&world, &data, Action::Build), 0);
    assert_eq!(goal(&world, &data, Action::Save), 0);
    // This base finishes in 600 loops, after the 480-loop Depot
    // build time but within the two projected 400-loop cycles.
    data.units.get_mut(&18).unwrap().food_provided = 15.;
    world.allies.insert(6, unit(6, 18, 0.625));
    assert_eq!(goal(&world, &data, Action::Wait), 0);
    world.allies.get_mut(&6).unwrap().progress = 0.25;
    assert_eq!(goal(&world, &data, Action::Wait), 1);
    world.allies.remove(&6);
    world.allies.remove(&FOUNDATION);
    assert_eq!(goal(&world, &data, Action::Wait), 0);
    world.allies.insert(FOUNDATION, unit(FOUNDATION, 21, 1.));
    world.allies.insert(5, unit(5, 19, 0.25));
    assert_eq!(goal(&world, &data, Action::Wait), 0);
    world.allies.remove(&5);
    data.units.get_mut(&48).unwrap().build_loops = 500.;
    assert_eq!(goal(&world, &data, Action::Wait), 0);
    // Four free supply fits a round. The normal planner may prepare
    // another round, but the rush can finish a Depot between waves.
    world.food_used = 19;
    let mut frame = observed(&world, &data);
    assert_eq!(
        frame.supply_goal(&world, &data, bank(235, 8), 4, Action::Wait),
        1
    );
    frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
    assert_eq!(
        frame.supply_goal(&world, &data, bank(235, 8), 4, Action::Wait),
        0
    );
    assert_eq!(
        frame.supply_goal(&world, &data, bank(235, 4), 4, Action::Wait),
        1
    );
}

#[test]
fn fast_parallel_queues_save_for_supply_after_the_wave() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_cap = 39;
    world.food_used = 30;
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 14;
    for tag in 2..=5 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    let goal = |frame: &Frame, world: &World, data: &UnitData, free, action| {
        frame.supply_goal(world, data, bank(50, free), 4, action)
    };
    // Four Barracks can start twice, plus one SCV. Do not wait for
    // a Depot instead of producing our first defender.
    assert_eq!(
        goal(&observed(&world, &data), &world, &data, 18, Action::Wait),
        0
    );
    world.allies.insert(6, unit(6, 48, 1.));
    let mut frame = observed(&world, &data);
    frame.workers_wanted = 17;
    assert_eq!(goal(&frame, &world, &data, 18, Action::Wait), 1);
    assert_eq!(goal(&frame, &world, &data, 20, Action::Wait), 0);
    assert_eq!(goal(&frame, &world, &data, 18, Action::Save), 0);
    frame.prefer_army = true;
    assert_eq!(goal(&frame, &world, &data, 18, Action::Wait), 0);
    frame.prefer_army = false;
    frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
    assert_eq!(goal(&frame, &world, &data, 18, Action::Wait), 0);
    frame.rush = None;
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 0;
    assert_eq!(goal(&frame, &world, &data, 18, Action::Wait), 0);
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 14;
    // A single round would also use all five free slots. Preserve
    // the worker reserve when the provider finishes by the next round.
    data.units.get_mut(&48).unwrap().build_loops = 480.;
    assert_eq!(goal(&frame, &world, &data, 10, Action::Wait), 0);
}

#[test]
fn worker_escrow_counts_only_income_before_the_paid_slot_reopens() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_used = 42;
    world.food_cap = 47;
    // A single army order costs as much as a provider and takes
    // more than one construction window. Three lines can fill the cap.
    let army = data.units.get_mut(&48).unwrap();
    army.build_loops = 608.;
    army.mineral_cost = 100;
    army.food_required = 2.;
    for tag in 2..=4 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(5, unit(5, 20, 1.));
    world.allies.insert(6, unit(6, 48, 1.));
    let hall = world.allies.get_mut(&1).unwrap();
    hall.assigned_harvesters = 14;
    hall.orders.push(Order {
        ability: 524,
        ..Default::default()
    });
    hall.order_progress = 0.5;
    let goal = |world: &World, cash, action| {
        let mut frame = observed(world, &data);
        frame.workers_wanted = 18;
        frame.supply_goal(world, &data, bank(cash, 10), 4, action)
    };
    assert_eq!(goal(&world, 100, Action::Wait), 1);
    assert_eq!(goal(&world, 99, Action::Wait), 0);
    assert_eq!(goal(&world, 100, Action::Save), 0);
    assert_eq!(goal(&world, 100, Action::Build), 0);
    // The forward army has made contact. Keep its reinforcement
    // budget even though nothing is threatening the mineral line.
    world.enemies.insert(
        7,
        Unit {
            x: 90.,
            ..unit(7, 48, 1.)
        },
    );
    assert_eq!(goal(&world, 100, Action::Wait), 0);
    assert_eq!(goal(&world, 150, Action::Wait), 1);
    world.enemies.clear();
    world.allies.get_mut(&5).unwrap().progress = 0.9;
    assert_eq!(goal(&world, 100, Action::Wait), 0);
    world.allies.get_mut(&5).unwrap().progress = 1.;
    // 64 loops of estimated income covers 38 minerals of the next 50.
    world.allies.get_mut(&1).unwrap().order_progress = 0.75;
    assert_eq!(goal(&world, 111, Action::Wait), 0);
    assert_eq!(goal(&world, 112, Action::Wait), 1);
    world.allies.get_mut(&1).unwrap().orders.clear();
    assert_eq!(goal(&world, 112, Action::Wait), 0);
    assert_eq!(goal(&world, 150, Action::Wait), 1);
}

#[test]
fn a_staffed_main_can_fund_supply_during_expansion() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_cap = 63;
    world.food_used = 59;
    data.units.get_mut(&48).unwrap().build_loops = 520.;
    data.units.get_mut(&18).unwrap().food_provided = 15.;
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 16;
    for tag in 2..=4 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(5, unit(5, 18, 0.1));
    world.allies.insert(6, unit(6, 48, 1.));
    let goal = |world: &World, missing, action| {
        let mut frame = observed(world, &data);
        frame.workers_wanted = frame.workers.workers_including_orders() + missing;
        frame.supply_goal(world, &data, bank(100, 8), 4, action)
    };
    assert_eq!(goal(&world, 0, Action::Wait), 1);
    assert_eq!(goal(&world, 0, Action::Build), 0);
    assert_eq!(goal(&world, 1, Action::Wait), 0);
    world.allies.get_mut(&5).unwrap().progress = 0.8;
    assert_eq!(goal(&world, 0, Action::Wait), 0);
}

#[test]
fn busy_halls_protect_the_next_base_within_one_worker_cycle() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 110;
    world.food_used = 100;
    for tag in 2..=5 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    for tag in [1, 6] {
        let mut hall = unit(tag, 18, 1.);
        hall.assigned_harvesters = 10;
        hall.orders.push(Order {
            ability: 524,
            ..Default::default()
        });
        world.allies.insert(tag, hall);
    }
    world.allies.insert(7, unit(7, 48, 1.));
    let goal = |world: &World, cash, action| {
        let mut f = observed(world, &data);
        f.workers_wanted = 32;
        f.supply_goal(world, &data, bank(cash, 20), 4, action)
    };
    // Twenty miners project 220 minerals. A 400 mineral base is
    // within reach at 180. Below 100 a goal asks the ledger to save.
    assert_eq!(goal(&world, 50, Action::Wait), 1);
    assert_eq!(goal(&world, 179, Action::Wait), 1);
    assert_eq!(goal(&world, 180, Action::Wait), 0);
    assert_eq!(goal(&world, 100, Action::Save), 0);
    world.allies.get_mut(&6).unwrap().orders.clear();
    assert_eq!(goal(&world, 50, Action::Wait), 0);
}

#[test]
fn independent_buffer_protects_workers_defense_and_the_expansion() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 93;
    world.food_used = 81;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    for tag in [3, 4] {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    for tag in [1, 5, 6] {
        let mut hall = unit(tag, 18, 1.);
        hall.assigned_harvesters = 13;
        world.allies.insert(tag, hall);
    }
    for tag in 110..133 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    let mut frame = observed(&world, &data);
    frame.workers_wanted = 48;
    assert_eq!(frame.workers.workers_including_orders(), 39);
    let goal =
        |f: &Frame, w: &World, cash, action| f.supply_goal(w, &data, bank(cash, 24), 4, action);
    // Three SCVs, one Marine and a Depot cost exactly 300 minerals.
    assert_eq!(goal(&frame, &world, 299, Action::Wait), 0);
    assert_eq!(goal(&frame, &world, 300, Action::Wait), 1);
    for action in [Action::Build, Action::Save, Action::DeferBasic] {
        assert_eq!(goal(&frame, &world, 300, action), 0);
    }
    frame.prefer_army = true;
    assert_eq!(goal(&frame, &world, 300, Action::Wait), 0);
    frame.prefer_army = false;
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 0;
    assert_eq!(goal(&frame, &world, 300, Action::Wait), 0);
    // Let idle halls fill their slots before spending the surplus.
    assert_eq!(goal(&frame, &world, 413, Action::Wait), 0);
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 13;
    // One queued SCV puts expansion staffing within reach.
    world.allies.get_mut(&1).unwrap().orders.push(Order {
        ability: 524,
        ..Default::default()
    });
    let mut staffed = observed(&world, &data);
    staffed.workers_wanted = 48;
    // Give idle producers their turn even at full income.
    assert_eq!(goal(&staffed, &world, 300, Action::Wait), 0);
    for (tag, ability) in [(5, 524), (6, 524), (2, 560), (3, 560), (4, 560)] {
        world.allies.get_mut(&tag).unwrap().orders.push(Order {
            ability,
            ..Default::default()
        });
    }
    let mut staffed = observed(&world, &data);
    staffed.workers_wanted = 48;
    // When every line is busy, retain the cash floor and priority of
    // an approved base even if one worker cycle covers the full base.
    assert_eq!(goal(&staffed, &world, 299, Action::Wait), 0);
    assert_eq!(goal(&staffed, &world, 300, Action::Wait), 1);
    assert_eq!(goal(&staffed, &world, 300, Action::Build), 0);
    // At 36 mineral workers this cycle earns 397, at 37 it earns 408.
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 10;
    assert_eq!(goal(&staffed, &world, 300, Action::Wait), 0);
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 11;
    assert_eq!(goal(&staffed, &world, 300, Action::Wait), 1);
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 0;
    let mut busy = observed(&world, &data);
    busy.workers_wanted = 51;
    // With only 26 miners the next cycle projects 287 minerals. Keep
    // the other 113 for the Command Center, on top of today's 300.
    assert_eq!(goal(&busy, &world, 412, Action::Wait), 0);
    assert_eq!(goal(&busy, &world, 413, Action::Wait), 1);
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 13;
    // Once construction starts there is no second expansion to fund.
    world.allies.insert(7, unit(7, 18, 0.1));
    let mut pending = observed(&world, &data);
    pending.workers_wanted = 48;
    assert_eq!(goal(&pending, &world, 300, Action::Wait), 1);
    world.allies.get_mut(&6).unwrap().assigned_harvesters = 0;
    assert_eq!(goal(&pending, &world, 413, Action::Wait), 0);
}

#[test]
fn busy_halls_count_a_second_start_only_when_it_fits_the_funded_burst() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_cap = 85;
    world.food_used = 76;
    world.allies.insert(8, unit(8, 19, 0.9));
    for tag in 110..133 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    for tag in 1..=7 {
        let hall = tag <= 3;
        let mut producer = unit(tag, if hall { 18 } else { 21 }, 1.);
        if hall {
            producer.assigned_harvesters = 13;
        }
        producer.orders.push(Order {
            ability: if hall { 524 } else { 560 },
            ..Default::default()
        });
        producer.order_progress = 0.5;
        world.allies.insert(tag, producer);
    }
    let goal = |w: &World, d: &UnitData, cash, target, action| {
        let mut f = observed(w, d);
        f.workers_wanted = target;
        f.supply_goal(w, d, bank(cash, 18), 4, action)
    };
    // The next expansion has priority until it starts.
    assert_eq!(goal(&world, &data, 500, 50, Action::Wait), 0);
    world.allies.insert(98, unit(98, 18, 0.1));
    // Nine free plus eight incoming. Four Marines, six SCVs and the
    // eight-slot buffer require one more Depot after the current one.
    assert_eq!(goal(&world, &data, 300, 50, Action::Wait), 2);
    assert_eq!(goal(&world, &data, 299, 50, Action::Wait), 0);
    assert_eq!(goal(&world, &data, 300, 50, Action::Build), 0);
    assert_eq!(goal(&world, &data, 300, 47, Action::Wait), 0);
    // The last hall has to release in 224 loops for a second SCV
    // start within the 480-loop forecast.
    world.allies.get_mut(&3).unwrap().order_progress = 0.12;
    assert_eq!(goal(&world, &data, 300, 50, Action::Wait), 0);
    world.allies.get_mut(&3).unwrap().order_progress = 0.125;
    assert_eq!(goal(&world, &data, 300, 50, Action::Wait), 2);
    world.allies.get_mut(&3).unwrap().assigned_harvesters = 10;
    assert_eq!(goal(&world, &data, 400, 50, Action::Wait), 0);
    world.allies.get_mut(&3).unwrap().assigned_harvesters = 13;
    data.units.get_mut(&48).unwrap().build_loops = 480.;
    assert_eq!(goal(&world, &data, 300, 50, Action::Wait), 0);

    // A ready Tank gets the next purchase. After training starts,
    // the forecast can cover the second SCV round again.
    data.units.get_mut(&48).unwrap().build_loops = 400.;
    add_factory_data(&mut data);
    world.allies.insert(9, unit(9, 27, 1.));
    world.allies.insert(99, unit(99, 39, 1.));
    world.allies.get_mut(&9).unwrap().add_on_tag = 99;
    let burst = |w: &World| {
        let mut frame = observed(w, &data);
        frame.workers_wanted = 50;
        frame.support = super::super::support_tech::Plan::observe(w, &data, WorkerRace::Terran);
        let funds = Resources {
            gas: 125,
            ..bank(400, 18)
        };
        frame.funded_burst(w, &data, funds, 480., frame.natural.as_ref().unwrap())
    };
    assert_eq!(burst(&world), Some(20));
    let factory = world.allies.get_mut(&9).unwrap();
    factory.orders.push(Order {
        ability: 591,
        ..Default::default()
    });
    factory.order_progress = 0.5;
    assert_eq!(burst(&world), Some(26));
}

#[test]
fn busy_lines_can_fund_a_second_provider_before_the_base_is_approved() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 46;
    world.food_used = 42;
    world.allies.insert(7, unit(7, 19, 0.8));
    for tag in 101..111 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    for tag in 1..=5 {
        let hall = tag == 1 || tag == 5;
        let mut site = unit(tag, if hall { 18 } else { 21 }, 1.);
        if hall {
            site.assigned_harvesters = 13;
        }
        site.orders.push(Order {
            ability: if hall { 524 } else { 560 },
            ..Default::default()
        });
        world.allies.insert(tag, site);
    }
    let goal = |world: &World, target, cash, action| {
        let mut f = observed(world, &data);
        f.workers_wanted = target;
        f.supply_goal(world, &data, bank(cash, 8), 4, action)
    };
    // Three busy Barracks, two busy halls and one Depot underway.
    // A cycle of mining covers 287. Keep 113, two SCVs and a Marine.
    assert_eq!(goal(&world, 34, 362, Action::Wait), 0);
    assert_eq!(goal(&world, 34, 363, Action::Wait), 2);
    assert_eq!(goal(&world, 30, 363, Action::Wait), 0);
    assert_eq!(goal(&world, 34, 400, Action::Build), 0);
    world.allies.get_mut(&2).unwrap().orders.clear();
    assert_eq!(goal(&world, 34, 363, Action::Wait), 0);
    // Even an entire base of projected income cannot make the idle
    // Barracks consume more supply before the first delivery.
    for tag in [1, 5] {
        world.allies.get_mut(&tag).unwrap().assigned_harvesters = 19;
    }
    assert_eq!(goal(&world, 34, 363, Action::Wait), 0);
}

#[test]
fn parallel_production_preserves_the_next_worker_while_support_is_building() {
    use super::super::{natural::Action, support_tech};
    let (mut world, mut data) = opening();
    // Exercise an army command that can pay for the entire provider.
    data.units.get_mut(&48).unwrap().mineral_cost = 100;
    for (kind, ability, cost, supply) in [(27, 328, 150, 0.), (39, 454, 50, 0.), (33, 591, 150, 3.)]
    {
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost: cost,
                food_required: supply,
                structure: supply == 0.,
                ..Default::default()
            },
        );
    }
    world.food_cap = 46;
    world.food_used = 40;
    for tag in [1, 5] {
        let mut hall = unit(tag, 18, 1.);
        hall.orders.push(Order {
            ability: 524,
            ..Default::default()
        });
        world.allies.insert(tag, hall);
    }
    for tag in [2, 3] {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(4, unit(4, 48, 1.));
    world.allies.insert(6, unit(6, 27, 0.5));
    let goal = |world: &World, cash, action| {
        let mut f = observed(world, &data);
        f.workers_wanted = 32;
        f.support = support_tech::Plan::observe(world, &data, f.race);
        f.supply_goal(world, &data, bank(cash, 12), 4, action)
    };
    assert_eq!(goal(&world, 149, Action::Wait), 0);
    assert_eq!(goal(&world, 150, Action::Wait), 1);
    assert_eq!(goal(&world, 150, Action::Save), 0);
    // A separate support line still needs its share of the bank.
    world.allies.get_mut(&6).unwrap().progress = 1.;
    assert_eq!(goal(&world, 100, Action::Wait), 0);
    world.allies.remove(&6);
    let goal = |world: &World, cash, action| {
        let mut f = observed(world, &data);
        f.workers_wanted = 32;
        f.supply_goal(world, &data, bank(cash, 12), 4, action)
    };
    assert_eq!(goal(&world, 99, Action::Wait), 0);
    assert_eq!(goal(&world, 100, Action::Wait), 1);
    assert_eq!(goal(&world, 100, Action::Save), 0);
    let mut frame = observed(&world, &data);
    frame.workers_wanted = frame.workers.workers_including_orders() + 2;
    assert_eq!(
        frame.supply_goal(&world, &data, bank(100, 12), 4, Action::Wait),
        0
    );
    world.allies.insert(7, unit(7, 19, 0.5));
    assert_eq!(goal(&world, 100, Action::Wait), 0);
    world.allies.remove(&7);
    world.allies.get_mut(&1).unwrap().orders.clear();
    assert_eq!(goal(&world, 150, Action::Wait), 0);
}

#[test]
fn staffing_accounts_for_worker_training_time_and_nearby_threats() {
    use super::super::natural::prepare_workers;
    let (mut world, mut data) = opening();
    let extra = |world: &World, data: &UnitData, post_wave| {
        let mut frame = observed(world, data);
        let before = frame.workers_wanted;
        prepare_workers(world, data, &mut frame, post_wave);
        frame.workers_wanted - before
    };
    world.allies.insert(3, unit(3, 18, 0.5));
    assert_eq!(extra(&world, &data, true), 0);
    assert_eq!(extra(&world, &data, false), 0);
    world.allies.insert(5, unit(5, 48, 1.));
    // Half built now, almost two thirds built when an SCV is ready.
    assert_eq!(extra(&world, &data, false), 5);
    world.allies.insert(4, unit(4, 18, 1.));
    assert_eq!(extra(&world, &data, false), 5);
    assert_eq!(extra(&world, &data, true), 0);
    data.units.get_mut(&48).unwrap().food_required = 2.;
    assert_eq!(extra(&world, &data, true), 2);
    world.enemies.insert(80, unit(80, 48, 1.));
    assert_eq!(extra(&world, &data, true), 0);
    assert_eq!(extra(&world, &data, false), 0);
    world.enemies.clear();
    world.allies.get_mut(&3).unwrap().progress = 0.125;
    assert_eq!(extra(&world, &data, true), 1);
    world.dead_units.push(3);
    assert_eq!(extra(&world, &data, false), 0);
    assert_eq!(extra(&world, &data, true), 0);
}

#[test]
fn parallel_supply_leaves_room_for_a_worker_and_the_next_expansion() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 46;
    world.food_used = 38;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    world.allies.insert(3, unit(3, 21, 1.));
    world.allies.insert(4, unit(4, 21, 1.));
    world.allies.insert(5, unit(5, 18, 1.));
    let goal = |world: &World, minerals| {
        observed(world, &data).supply_goal(world, &data, bank(minerals, 16), 4, Action::Wait)
    };
    // The third base, a Depot and an SCV together cost 550.
    assert_eq!(goal(&world, 549), 0);
    assert_eq!(goal(&world, 550), 1);
    // The foundation is already paid for and will finish too late.
    world.allies.insert(6, unit(6, 18, 0.1));
    assert_eq!(goal(&world, 149), 0);
    assert_eq!(goal(&world, 150), 1);
}

#[test]
fn overlap_counts_distinct_sites_and_protects_the_expansion() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 120;
    world.food_used = 120;
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 16;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    world.allies.insert(3, unit(3, 18, 1.));
    world.allies.insert(4, unit(4, 19, 0.25));
    world.allies.insert(5, unit(5, 19, 0.5));
    let goal = |w: &World, cash, action| {
        let frame = observed(w, &data);
        frame.supply_goal(w, &data, bank(cash, 0), 4, action)
    };
    // Two incoming Depots cover the currently available slots plus a buffer.
    assert!(goal(&world, 800, Action::Wait) <= 2);
    for tag in 50..59 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    // Two sites cover this burst. Do not pull a third miner for padding.
    assert!(goal(&world, 800, Action::Wait) <= 2);
    for tag in 59..67 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    // Cover the expansion, the provider and a unit from the current bank.
    assert!(goal(&world, 549, Action::Wait) <= 2);
    assert_eq!(goal(&world, 550, Action::Wait), 3);
    assert!(goal(&world, 415, Action::Save) <= 2);
    assert!(goal(&world, 415, Action::Build) <= 2);
    world.food_cap = 184;
    world.food_used = 184;
    assert!(goal(&world, 800, Action::Wait) <= 2);
}

#[test]
fn advanced_orders_replace_exactly_one_funded_slot_each() {
    // Same grid as Supply.lean. Compare with buying one slot at a time.
    for slots in 0..5 {
        for basic in 0..5 {
            for advanced in 0..5 {
                for gas in 0..5 {
                    for cost in 0..5 {
                        let mut left = gas;
                        let mut demand = 0;
                        for _ in 0..slots {
                            demand += if left >= cost && advanced > basic {
                                left -= cost;
                                advanced
                            } else {
                                basic
                            };
                        }
                        assert_eq!(shared_demand(slots, basic, advanced, gas, cost), demand);
                    }
                }
            }
        }
    }
}

fn larva_line() -> (World, UnitData) {
    let mut data = UnitData::default();
    for (kind, ability, mineral_cost, food_required) in [
        (86, 1152, 350, 0.),
        (88, 1154, 75, 0.),
        (89, 1155, 250, 0.),
        (97, 1165, 200, 0.),
        (104, 1342, 50, 1.),
        (105, 1343, 25, 0.5),
        (106, 1344, 100, 0.),
        (110, 1351, 75, 2.),
        (126, 1632, 150, 2.),
    ] {
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost,
                food_required,
                food_provided: if kind == 106 { 8. } else { 0. },
                vespene_cost: if kind == 110 { 25 } else { 0 },
                build_loops: 400.,
                structure: kind < 100,
                ..Default::default()
            },
        );
    }
    let mut world = World {
        food_cap: 120,
        food_used: 120,
        ..Default::default()
    };
    for (i, kind) in [86, 86, 89, 97, 151, 151, 151, 151, 151, 151]
        .into_iter()
        .enumerate()
    {
        let tag = 1 + i as u64;
        world.allies.insert(tag, unit(tag, kind, 1.));
    }
    (world, data)
}

#[test]
fn a_wiped_line_can_finish_its_pool_clear_the_attack_and_then_hire() {
    let (mut world, data) = larva_line();
    world.allies.remove(&2);
    world.allies.remove(&4);
    world.food_used = 10;
    world.food_cap = 22;
    world.minerals = 115;
    world.neutral.insert(
        100,
        Unit {
            mineral_contents: 1500,
            x: 4.,
            ..unit(100, 341, 1.)
        },
    );
    world.allies.get_mut(&3).unwrap().progress = 0.9;
    world.enemies.insert(83, unit(83, 45, 1.));
    world.score = Some(mothman::world::PlayerScore {
        collected_minerals: Some(420.),
        ..Default::default()
    });
    let mut last = None;
    let mut step = |w: &World| {
        let mut f = Frame::observe(
            w,
            &data,
            WorkerRace::Zerg,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        f.worker_raid = true;
        f.observe_pull(w, &mut last);
        let mut ledger = f.ledger(w);
        match f.recovery(&data, &mut ledger).unwrap() {
            book_order::Choice::Save => "wait",
            order => match order.reserve(&mut ledger).unwrap() {
                PurchasePlan::Workers(_) => "worker",
                PurchasePlan::Army(_) => "defense",
                _ => panic!("unrelated spending after a wipe"),
            },
        }
    };
    assert_eq!(step(&world), "wait");
    world.allies.get_mut(&3).unwrap().progress = 1.;
    assert_eq!(step(&world), "defense");
    world.minerals -= 50;
    world.allies.insert(90, unit(90, 105, 1.));
    assert_eq!(step(&world), "wait");
    world.enemies.clear();
    assert_eq!(step(&world), "worker");
}

#[test]
fn a_drone_must_leave_a_larva_and_the_roach_budget_until_the_screen_returns() {
    let (mut world, data) = larva_line();
    let permits = |w: &World, minerals, supply| {
        let frame = Frame::observe(
            w,
            &data,
            WorkerRace::Zerg,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        let available = Resources {
            gas: 25,
            ..bank(minerals, supply)
        };
        let army = frame.next_defender(available);
        assert_eq!(army.kind(), 110);
        assert!(frame.has_defender());
        frame.worker_leaves_reinforcement(army, available)
    };
    world.allies.insert(11, unit(11, 110, 1.));
    for tag in 20..20 + u64::from(IDEAL_MINERAL_LINE) {
        world.allies.insert(tag, unit(tag, 104, 1.));
    }
    // Recover initial mining even with only enough for a worker.
    assert!(permits(&world, 50, 6));
    world.allies.insert(40, unit(40, 104, 1.));
    assert!(!permits(&world, 124, 6));
    assert!(!permits(&world, 125, 5));
    assert!(permits(&world, 125, 6));
    world.allies.retain(|&tag, u| u.kind != 151 || tag == 5);
    assert!(!permits(&world, 125, 6));
    world.allies.insert(41, unit(41, 105, 1.));
    assert!(permits(&world, 50, 6));
}

#[test]
fn shared_larva_and_townhall_jobs_keep_their_producer() {
    let book = mothman::books::catalog()
        .lookup("ZvT-16-HATCH-MACRO")
        .unwrap();
    let (mut world, data) = larva_line();
    world.food_used = 20;
    world.allies.insert(11, unit(11, 89, 0.5));
    world.allies.remove(&3);
    let mut frame = Frame::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        false,
        true,
        0,
        &Default::default(),
    )
    .unwrap();
    frame.workers_wanted = 2;
    for (index, target) in [(5, "queen"), (6, "zergling")] {
        let job = book_order::Job {
            step: &book.steps[index],
            following: &book.steps[index + 1..],
            triggered: false,
            ready: false,
        };
        assert_eq!(job.step.target_sym, target);
        assert_eq!(frame.pending_training(&world, &data, job), None);
        assert!(
            frame
                .worker_window(&world, &data, bank(500, 20), job)
                .is_none()
        );
    }
}

#[test]
fn shared_larva_forecast_spends_gas_once_and_keeps_the_worker_goal() {
    use super::super::natural::Action;
    let (mut world, data) = larva_line();
    for tag in [11, 12] {
        let mut egg = unit(tag, 103, 1.);
        egg.orders.push(Order {
            ability: 1344,
            ..Default::default()
        });
        world.allies.insert(tag, egg);
    }
    let mut frame = Frame::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        true,
        true,
        0,
        &Default::default(),
    )
    .unwrap();
    let mut goal = |gas, workers| {
        frame.workers_wanted = workers;
        frame.supply_goal(
            &world,
            &data,
            Resources {
                gas,
                ..bank(800, 0)
            },
            6,
            Action::Wait,
        )
    };
    // Of six Larva, reserve one for supply. Three Roaches plus two pairs
    // of Lings consume eight supply. Four Roaches and a pair require nine.
    assert!(goal(99, 0) <= 2);
    assert_eq!(goal(100, 0), 3);
    assert!(goal(125, 2) <= 2);

    // The next Hatchery has already been paid for. Both existing
    // Hatcheries can replenish a Larva within one Overlord build.
    world.allies.remove(&11);
    world.allies.remove(&12);
    world.allies.insert(13, unit(13, 86, 0.1));
    world.food_used = 114;
    let mut frame = Frame::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        true,
        true,
        0,
        &Default::default(),
    )
    .unwrap();
    let mut next = |gas, workers| {
        frame.workers_wanted = workers;
        frame.supply_goal(
            &world,
            &data,
            Resources {
                gas,
                ..bank(200, 12)
            },
            6,
            Action::Wait,
        )
    };
    assert_eq!(next(49, 0), 0);
    assert_eq!(next(50, 0), 1);
    assert_eq!(next(50, 2), 0);
}

#[test]
fn forecast_keeps_a_larva_for_supply_and_respects_active_commitments() {
    use super::super::natural::Action;
    let (mut world, data) = larva_line();
    let main = world.allies.get_mut(&1).unwrap();
    main.assigned_harvesters = 14;
    main.buffs.push(11);
    main.buff_remaining = Some(400);
    world.food_used = 110;
    let mut frame = Frame::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        true,
        true,
        0,
        &Default::default(),
    )
    .unwrap();
    frame.workers_wanted = 3;
    // Six Larva, one for the Overlord, up to four from two bases
    // and three from the Inject. Three Drones, two Roaches, seven pairs.
    assert_eq!(frame.larva_demand(&world, 2, 400., 50), 28);
    assert_eq!(frame.larva_demand(&world, 2, 399., 50), 22);
    assert_eq!(frame.larva_demand(&world, 2, 400., 49), 26);
    let cash = Resources {
        gas: 50,
        ..bank(100, 20)
    };
    let goal = |frame: &Frame, action| frame.supply_goal(&world, &data, cash, 6, action);
    assert_eq!(goal(&frame, Action::Wait), 1);
    for action in [Action::Build, Action::Save] {
        assert_eq!(goal(&frame, action), 0);
    }
    frame.prefer_army = true;
    assert_eq!(goal(&frame, Action::Wait), 0);
    frame.prefer_army = false;
    frame.threatened = true;
    assert_eq!(goal(&frame, Action::Wait), 0);
    frame.threatened = false;
    world.food_cap = 200;
    assert_eq!(frame.supply_goal(&world, &data, cash, 6, Action::Wait), 0);
}

#[test]
fn a_pending_natural_alone_does_not_reorder_the_first_defenders() {
    use super::super::natural::Action;
    let (mut world, data) = larva_line();
    world.food_used = 110;
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 14;
    let forecast = |world: &World| {
        let frame = Frame::observe(
            world,
            &data,
            WorkerRace::Zerg,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        frame.supply_goal(world, &data, bank(100, 20), 6, Action::Wait)
    };
    world.allies.get_mut(&2).unwrap().progress = 0.1;
    world.allies.get_mut(&4).unwrap().progress = 0.5;
    assert_eq!(forecast(&world), 0);
    world.allies.get_mut(&4).unwrap().progress = 1.;
    assert_eq!(forecast(&world), 1);
    world.allies.remove(&2);
    assert_eq!(forecast(&world), 0);
}

#[test]
fn staffed_halls_hold_the_next_base_against_continuous_training() {
    use super::super::natural::{Action, Planner};
    use mothman::local::goals::Census;
    let (mut world, data) = opening();
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 16;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    world.allies.insert(3, unit(3, 18, 1.));
    let mut frame = observed(&world, &data);
    frame.workers_wanted = 32;
    let mut planner = Planner::default();
    let mut decide = |workers, minerals, home_enemy_value, sites| {
        frame.sites = sites;
        let census = Census {
            workers,
            bases: 2,
            friendly_supply: 10.,
            friendly_value: 400.,
            home_enemy_value,
            ..Default::default()
        };
        planner
            .observe(&world, census, &frame, bank(minerals, 12), 0, None)
            .unwrap()
    };
    assert_eq!(decide(31, 350, 0., 1), Action::Wait);
    assert_eq!(decide(32, 350, 0., 1), Action::Save);
    assert_eq!(decide(32, 350, 50., 1), Action::Wait);
    assert_eq!(decide(32, 400, 0., 1), Action::Build);
    // With spare production, hold the last building's cost for a safe third.
    assert_eq!(decide(31, 249, 0., 3), Action::Wait);
    assert_eq!(decide(31, 250, 0., 3), Action::Save);
    assert_eq!(decide(31, 350, 1., 3), Action::Wait);
    assert_eq!(decide(31, 400, 0., 3), Action::Build);
}

#[test]
fn reserve_a_defender_when_its_producer_reopens_within_one_worker_cycle() {
    let (mut world, data) = opening();
    let barracks = world.allies.get_mut(&FOUNDATION).unwrap();
    barracks.progress = 1.;
    barracks.orders.push(Order {
        ability: 560,
        ..Default::default()
    });
    for (progress, due) in [(0.35, false), (0.4, true)] {
        world.allies.get_mut(&FOUNDATION).unwrap().order_progress = progress;
        let frame = observed(&world, &data);
        assert_eq!(frame.defender_due(&world, &data, &frame.combat), due);
    }
}

#[test]
fn a_staffed_line_can_save_for_a_hatchery_until_threatened() {
    use super::super::natural::{Action, Planner};
    use mothman::local::goals::Census;
    let (mut world, data) = larva_line();
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 14;
    world.allies.insert(20, unit(20, 104, 1.));
    let mut frame = Frame::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        true,
        true,
        0,
        &Default::default(),
    )
    .unwrap();
    frame.workers_wanted = 34;
    let mut census = Census {
        workers: 34,
        bases: 2,
        friendly_value: 350.,
        friendly_supply: 10.,
        ..Default::default()
    };
    let mut planner = Planner::default();
    let mut decide = |frame: &Frame, census: Census, minerals| {
        planner
            .observe(&world, census, frame, bank(minerals, 40), 0, None)
            .unwrap()
    };
    assert_eq!(decide(&frame, census, 250), Action::Save);
    assert_eq!(decide(&frame, census, 300), Action::Build);
    frame.threatened = true;
    assert_eq!(decide(&frame, census, 250), Action::Wait);
    frame.threatened = false;
    census.workers = 33;
    assert_eq!(decide(&frame, census, 250), Action::Wait);
    census.workers = 34;
    census.friendly_value = 200.;
    assert_eq!(decide(&frame, census, 250), Action::Wait);
}

fn add_factory_data(data: &mut UnitData) {
    for (kind, ability, mineral_cost, vespene_cost, food_required) in [
        (27, 328, 150, 100, 0.),
        (39, 454, 50, 25, 0.),
        (33, 591, 150, 125, 3.),
    ] {
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost,
                vespene_cost,
                food_required,
                build_loops: 720.,
                structure: kind != 33,
                ..Default::default()
            },
        );
    }
}

#[test]
fn independent_queues_only_add_reachable_starts() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    world.food_cap = 46;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    world.allies.insert(3, unit(3, 21, 1.));
    add_factory_data(&mut data);
    let goal = |w: &World, workers, gas| {
        let mut frame = observed(w, &data);
        frame.workers_wanted = workers;
        frame.support = super::super::support_tech::Plan::observe(w, &data, WorkerRace::Terran);
        assert!(frame.support.is_some());
        frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
        let bank = Resources {
            gas,
            ..bank(235, (w.food_cap - w.food_used) * 2)
        };
        frame.supply_goal(w, &data, bank, 8, Action::Wait)
    };
    // Four Marines plus two SCVs can start if both SCVs are wanted.
    world.food_used = 40;
    assert_eq!(goal(&world, 17, 0), 0);
    assert_eq!(goal(&world, 18, 0), 1);
    // Add one Tank only if the Lab is attached, gas is available
    // and the Factory will be free within the Depot build time.
    world.food_used = 38;
    world.allies.insert(4, unit(4, 27, 1.));
    world.allies.insert(5, unit(5, 39, 1.));
    assert_eq!(goal(&world, 16, 125), 0);
    world.allies.get_mut(&4).unwrap().add_on_tag = 5;
    assert_eq!(goal(&world, 16, 124), 0);
    assert_eq!(goal(&world, 16, 125), 1);
    world.allies.get_mut(&4).unwrap().orders.push(Order {
        ability: 591,
        ..Default::default()
    });
    assert_eq!(goal(&world, 16, 125), 0);
    world.allies.get_mut(&4).unwrap().order_progress = 0.5;
    assert_eq!(goal(&world, 16, 125), 1);
}

#[test]
fn extra_producers_can_outgrow_one_base_without_spending_a_save() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 46;
    world.food_used = 40;
    world.allies.get_mut(&FOUNDATION).unwrap().progress = 1.;
    world.allies.insert(3, unit(3, 21, 1.));
    let cash = bank(150, 12);
    let waiting = observed(&world, &data);
    assert_eq!(waiting.supply_goal(&world, &data, cash, 4, Action::Wait), 0);
    world.allies.insert(4, unit(4, 20, 1.));
    let mut frame = observed(&world, &data);
    assert_eq!(frame.supply_goal(&world, &data, cash, 4, Action::Wait), 1);
    for reserved in [Action::Save, Action::Build, Action::DeferBasic] {
        assert_eq!(frame.supply_goal(&world, &data, cash, 4, reserved), 0);
    }
    frame.threatened = true;
    assert_eq!(frame.supply_goal(&world, &data, cash, 4, Action::Wait), 0);
    frame.threatened = false;
    frame.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
    assert_eq!(frame.supply_goal(&world, &data, cash, 4, Action::Wait), 0);
}

#[test]
fn first_provider_matches_each_macro_book_before_forecasting() {
    let (mut world, mut data) = opening();
    let catalog: serde_json::Value =
        serde_json::from_str(include_str!("../../books.json")).unwrap();
    let mut checked = std::collections::HashSet::new();
    for book in catalog["followups"].as_array().unwrap() {
        let (race, kind, ability, symbol, cap) =
            match book["source"].as_str().unwrap().split('/').nth(1) {
                Some("zerg") => (WorkerRace::Zerg, 106, 1344, "overlord", 14),
                Some("terran") => (WorkerRace::Terran, 19, 319, "supply-depot", 15),
                Some("protoss") => (WorkerRace::Protoss, 60, 881, "pylon", 15),
                _ => continue,
            };
        let step = &book["steps"][0];
        assert_eq!(step["target_sym"], symbol);
        assert_eq!(step["trigger"]["kind"], "supply");
        let at = step["trigger"]["threshold"].as_f64().unwrap() as u32;
        let mut frame = observed(&world, &data);
        data.units.insert(
            kind,
            UnitType {
                ability,
                mineral_cost: 100,
                food_provided: 8.,
                ..Default::default()
            },
        );
        frame.supply = SupplyProduction::observe(&world, &data, race).unwrap();
        frame.race = race;
        world.food_cap = cap;
        let mut script = SupplyOpening::default();
        script.observe(&world, &data, &mut frame);
        world.food_used = at - 1;
        assert_eq!(frame.opening_supply(&world), Some(false));
        world.food_used = at;
        assert_eq!(frame.opening_supply(&world), Some(true));
        world.food_cap += frame.supply.capacity();
        script.observe(&world, &data, &mut frame);
        assert_eq!(frame.opening_supply(&world), None);
        world.food_cap = cap;
        script.observe(&world, &data, &mut frame);
        assert_eq!(frame.opening_supply(&world), None);
        checked.insert(book["matchup"].as_str().unwrap());
    }
    assert_eq!(checked.len(), 9);
}

#[test]
fn cancellation_keeps_the_book_but_losing_a_completed_depot_does_not_restart_it() {
    let (mut world, data) = opening();
    let mut script = SupplyOpening::default();
    world.food_cap = 15;
    world.food_used = 14;
    world.allies.insert(7, unit(7, 19, 0.5));
    let observe = |script: &mut SupplyOpening, w: &World| {
        let mut frame = observed(w, &data);
        script.observe(w, &data, &mut frame);
        frame
    };
    assert!(!observe(&mut script, &world).supply.can_start(1));
    world.allies.remove(&7);
    world.tick = 4;
    let retry = observe(&mut script, &world);
    assert_eq!(retry.opening_supply(&world), Some(true));
    assert!(retry.supply.can_start(1));
    assert_eq!(script.forecast_from, None);

    world.tick = 600;
    world.food_cap = 23;
    assert_eq!(observe(&mut script, &world).opening_supply(&world), None);
    world.tick = 800;
    world.food_cap = 15;
    world.food_used = 13;
    let recovering = observe(&mut script, &world);
    assert_eq!(recovering.opening_supply(&world), None);
    assert_eq!(
        recovering.supply_goal(
            &world,
            &data,
            bank(100, 4),
            4,
            super::super::natural::Action::Wait
        ),
        1
    );
    world.tick = 1400;
    world.food_cap = 23;
    observe(&mut script, &world);
    assert_eq!(script.forecast_from, Some(600));
}

#[test]
fn the_walk_can_start_one_worker_early_without_advancing_the_purchase() {
    let (mut world, mut data) = opening();
    world.food_cap = 15;
    world.food_used = 13;
    world.minerals = 60;
    world.allies.remove(&FOUNDATION);
    data.units.get_mut(&45).unwrap().movement_speed = 3.;
    let hall = world.allies.get_mut(&1).unwrap();
    hall.orders.push(Order {
        ability: 524,
        ..Default::default()
    });
    hall.order_progress = 0.65;
    hall.assigned_harvesters = 12;
    world.wall = Some(mothman::world::Wall {
        supply: vec![(36., 0.)],
        production: vec![],
        gap: None,
        passage: vec![],
    });
    let eligible = |w: &World, walking| observed(w, &data).prepare_first_supply(w, &data, walking);
    assert_eq!(observed(&world, &data).opening_supply(&world), Some(false));
    assert!(eligible(&world, false));
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 5;
    assert!(!eligible(&world, false));
    assert!(eligible(&world, true));
    world.enemies.insert(8, unit(8, 48, 1.));
    assert!(!eligible(&world, true));
    world.enemies.clear();
    world.allies.get_mut(&1).unwrap().assigned_harvesters = 12;
    world.wall.as_mut().unwrap().supply[0] = (6., 0.);
    assert!(!eligible(&world, false));
}

#[test]
fn builder_approach_requires_an_active_worker_and_a_safe_standard_opening() {
    let (mut world, data) = opening();
    world.food_cap = 15;
    world.food_used = 14;
    world.allies.remove(&FOUNDATION);
    let eligible = |w: &World| observed(w, &data).prepare_first_supply(w, &data, false);
    assert!(!eligible(&world));
    world.allies.get_mut(&1).unwrap().orders.push(Order {
        ability: 524,
        ..Default::default()
    });
    assert!(eligible(&world));
    world.food_used = 13;
    assert!(!eligible(&world));
    let mut rush = observed(&world, &data);
    rush.rush = super::super::rush::State::new(WorkerRace::Terran).observe(0);
    assert_eq!(rush.opening_supply(&world), Some(true));
    assert!(!rush.prepare_first_supply(&world, &data, false));
    world.food_used = 14;
    world.allies.insert(7, unit(7, 19, 0.25));
    assert!(!eligible(&world));
    world.allies.remove(&7);
    world.enemies.insert(8, unit(8, 48, 1.));
    assert!(!eligible(&world));
    world.enemies.clear();
    world.allies.get_mut(&1).unwrap().orders[0].ability = 1516;
    assert!(!eligible(&world));
}

#[test]
fn overlapping_supply_protects_workers_and_support() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    add_factory_data(&mut data);
    world.food_cap = 54;
    world.food_used = 54;
    for tag in 2..=4 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(5, unit(5, 18, 1.));
    world.allies.insert(6, unit(6, 19, 0.5));
    world.allies.insert(7, unit(7, 27, 0.9));
    let goal = |w: &World, missing, cash, action| {
        let mut f = observed(w, &data);
        f.workers_wanted = f.workers.workers_including_orders() + missing;
        f.support = super::super::support_tech::Plan::observe(w, &data, f.race);
        assert!(f.support.is_some());
        f.supply_goal(w, &data, bank(cash, 0), 8, action)
    };
    // Even with no open support slot, the first Tank is still owed.
    assert_eq!(goal(&world, 3, 150, Action::Wait), 1);
    world.allies.insert(8, unit(8, 39, 1.));
    let factory = world.allies.get_mut(&7).unwrap();
    factory.progress = 1.;
    factory.add_on_tag = 8;
    factory.orders.push(Order {
        ability: 591,
        ..Default::default()
    });
    assert_eq!(goal(&world, 3, 150, Action::Wait), 2);
    assert_eq!(goal(&world, 3, 149, Action::Wait), 1);
    assert_eq!(goal(&world, 2, 150, Action::Wait), 1);
    assert_eq!(goal(&world, 3, 150, Action::Save), 1);
    world.allies.get_mut(&7).unwrap().orders.clear();
    world.allies.insert(9, unit(9, 33, 1.));
    assert_eq!(goal(&world, 3, 150, Action::Wait), 1);
}

#[test]
fn final_supply_uses_production_capacity_and_keeps_the_worker_bill() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_cap = 196;
    for tag in 2..=4 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(5, unit(5, 18, 1.));
    let goal = |used, missing, cash, action| {
        let mut w = world.clone();
        w.food_used = used;
        let mut f = observed(&w, &data);
        f.workers_wanted = f.workers.workers_including_orders() + missing;
        f.supply_goal(&w, &data, bank(cash, (196 - used) * 2), 4, action)
    };
    // Six Marine slots and two worker lines forecast eight supply.
    assert_eq!(goal(191, 0, 100, Action::Wait), 0);
    assert_eq!(goal(192, 0, 100, Action::Wait), 1);
    assert_eq!(goal(192, 1, 149, Action::Wait), 0);
    assert_eq!(goal(192, 1, 150, Action::Wait), 1);
    assert_eq!(goal(192, 0, 150, Action::Build), 0);
}

#[test]
fn buy_room_for_the_busy_lines_before_adding_another_one() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    let basic = data.units.get_mut(&48).unwrap();
    basic.food_required = 2.;
    basic.mineral_cost = 100;
    basic.build_loops = 608.;
    world.food_cap = 117;
    world.food_used = 100;
    for tag in 110..133 {
        world.allies.insert(tag, unit(tag, 45, 1.));
    }
    for tag in [1, 5, 6] {
        let mut hall = unit(tag, 18, 1.);
        hall.assigned_harvesters = 13;
        hall.orders.push(Order {
            ability: 524,
            ..Default::default()
        });
        world.allies.insert(tag, hall);
    }
    for tag in [2, 3, 4, 7] {
        let mut site = unit(tag, 21, 1.);
        site.orders.push(Order {
            ability: 560,
            ..Default::default()
        });
        world.allies.insert(tag, site);
    }
    let goal = |w: &World, cash, action| {
        let mut frame = observed(w, &data);
        frame.workers_wanted = 50;
        frame.supply_goal(
            w,
            &data,
            bank(cash, 2 * (w.food_cap - w.food_used)),
            4,
            action,
        )
    };
    // Four busy two-supply lines and three halls. Pay for supply,
    // leaving the next worker and one defender their full price.
    assert_eq!(goal(&world, 250, Action::Wait), 1);
    assert_eq!(goal(&world, 249, Action::Wait), 0);
    assert_eq!(goal(&world, 250, Action::Save), 0);
    world.food_cap += 8;
    assert_eq!(goal(&world, 250, Action::Wait), 0);
    world.food_cap -= 8;
    world.allies.get_mut(&7).unwrap().orders.clear();
    assert_eq!(goal(&world, 250, Action::Wait), 0);
}

#[test]
fn supply_growth_uses_the_current_provider_cycle_and_expires_stalls() {
    let (mut world, mut data) = opening();
    let mut script = SupplyOpening::default();
    let mut frame = observed(&world, &data);
    data.units
        .entry(frame.supply.kind())
        .or_default()
        .build_loops = 400.;
    for (tick, used, expected) in [
        (0, 30, 0),
        (80, 33, 3),
        (400, 40, 10),
        (480, 41, 8),
        (488, 31, 0),
        (888, 31, 0),
    ] {
        world.tick = tick;
        world.food_used = used;
        script.observe(&world, &data, &mut frame);
        assert_eq!(frame.recent_growth, expected);
    }
    assert_eq!(script.history.len(), 2);
}

#[test]
fn growth_allows_only_funded_parallel_orders_after_workers_and_supply() {
    use super::super::natural::Action;
    let (mut world, data) = opening();
    world.food_used = 90;
    world.food_cap = 102;
    for tag in 2..=4 {
        world.allies.insert(tag, unit(tag, 21, 1.));
    }
    world.allies.insert(5, unit(5, 18, 1.));
    let mut frame = observed(&world, &data);
    frame.workers_wanted = frame.workers.workers_including_orders() + 2;
    frame.recent_growth = 8;
    let goal = |cash, room, action| frame.supply_goal(&world, &data, bank(cash, room), 4, action);
    // Eight supply of growth, two hires and three possible Marine starts.
    // With only two starts funded, the twelve remaining supply suffice.
    assert_eq!(goal(349, 24, Action::Wait), 0);
    assert_eq!(goal(350, 24, Action::Wait), 1);
    assert_eq!(goal(500, 26, Action::Wait), 0);
    assert_eq!(goal(350, 24, Action::Save), 0);
}

#[test]
fn implicit_supply_counts_an_independent_book_order_once() {
    use super::super::natural::Action;
    let (mut world, mut data) = opening();
    add_factory_data(&mut data);
    data.units.insert(
        53,
        UnitType {
            ability: 595,
            mineral_cost: 100,
            food_required: 2.,
            ..Default::default()
        },
    );
    world.food_cap = 46;
    world.food_used = 34;
    world.allies.insert(2, unit(2, 21, 1.));
    world.allies.insert(3, unit(3, 27, 1.));
    world.allies.insert(5, unit(5, 18, 1.));
    let book = mothman::books::catalog()
        .lookup("TvZ-REAPER-FE-111-BIO-TANK")
        .unwrap();
    let job = |name: &str| {
        let i = book
            .steps
            .iter()
            .position(|s| s.target_sym == name)
            .unwrap();
        book_order::Job {
            step: &book.steps[i],
            following: &book.steps[i + 1..],
            triggered: true,
            ready: true,
        }
    };
    let mut frame = observed(&world, &data);
    frame.recent_growth = 8;
    frame.workers_wanted = frame.workers.workers_including_orders() + 2;
    let goal = |f: &Frame, room| f.supply_goal(&world, &data, bank(200, room), 4, Action::Wait);
    assert!(job("reaper").schedules(frame.supply.ability()));
    let order = job("hellion");
    assert!(!order.schedules(frame.supply.ability()));
    frame.book_order = Some(order);
    assert_eq!(goal(&frame, 24), 0);
    frame.book_product = order.product(&world, &data, frame.race);
    assert_eq!(goal(&frame, 24), 1);
    assert_eq!(goal(&frame, 26), 0);
    // A Marine on the same Barracks cannot consume an extra slot.
    frame.book_product = Some(frame.combat.clone());
    assert_eq!(goal(&frame, 24), 0);
}
