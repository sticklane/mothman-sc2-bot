use super::*;
use mothman::world::{Order, Unit, UnitType};

const FOUNDATION: u64 = 2;
const FIRST_WORKER: u64 = 10;
const GEYSER: u64 = 100;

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

fn bank(minerals: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        supply_halves,
        ..Default::default()
    }
}

#[test]
fn opening_job_requires_a_foundation_and_a_full_worker_cycle() {
    let (mut world, data) = opening();
    let cash = bank(575, 4);
    assert_eq!(observed(&world, &data).workers_wanted, 16);
    assert_eq!(
        observed(&world, &data).gas_worker_target(&world, &data, cash),
        Some(19)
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
        Some(19)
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
    assert_eq!(decide(&world, 575, 4), Some(19));

    world.allies.get_mut(&FOUNDATION).unwrap().progress = 0.751;
    assert_eq!(decide(&world, 575, 4), None);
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
