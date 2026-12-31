use mothman::actions::{Action, Target};
use mothman::economy::{
    DroneAllocation, LarvaGoals, ResourceLedger, Resources, WorkerObservation, WorkerPlan,
    WorkerPriority, WorkerProduction, WorkerRace,
};
use mothman::world::{Unit, UnitData, UnitType, World};
use serde::Deserialize;
use std::{collections::HashSet, path::Path, process::Command};

#[derive(Deserialize)]
struct Row {
    name: String,
    inputs: Inputs,
    expected: Expected,
}

#[derive(Deserialize)]
struct Inputs {
    worker_goal: f64,
    army_goal: f64,
    flow_workers: Option<f64>,
    flow_army: Option<f64>,
    workers: u32,
    early_survival_deficit: bool,
    ally_value: f64,
    survival_value_floor: f64,
    ally_supply: f64,
    safe_supply: f64,
    open_larvae: u32,
    larva_quota: Option<u32>,
    worker_deficit: u32,
    minerals: u32,
    free_supply: u32,
    affordable: u32,
}

#[derive(Deserialize)]
struct Expected {
    raw_fraction: f64,
    effective_fraction: f64,
    batch: u32,
    drones: u32,
}

fn unit(tag: u64, kind: u32) -> (u64, Unit) {
    (
        tag,
        Unit {
            tag,
            kind,
            health: 40.0,
            progress: 1.0,
            ..Unit::default()
        },
    )
}

#[test]
#[ignore = "requires installed Racket"]
fn larva_worker_reservations_match_racket_production() {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/export-larva.rkt");
    let output = Command::new("racket").arg(script).output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let rows: Vec<Row> = serde_json::from_slice(&output.stdout).unwrap();
    let mut names = HashSet::new();
    assert!(!rows.is_empty());
    for row in rows {
        assert!(names.insert(row.name.clone()), "duplicate {}", row.name);
        compare(row);
    }
    for required in [
        "trained-goal-and-flow",
        "affordability-rounds-down",
        "positive-rounded-cap",
        "no-minerals",
        "no-supply",
        "no-larvae",
    ] {
        assert!(names.contains(required), "oracle missing {required}");
    }
}

fn compare(row: Row) {
    let Row {
        name,
        inputs: i,
        expected,
    } = row;
    let raw = LarvaGoals {
        worker: i.worker_goal,
        army: i.army_goal,
        flow: match (i.flow_workers, i.flow_army) {
            (Some(worker), Some(army)) => Some((worker, army)),
            (None, None) => None,
            _ => panic!("{name}: incomplete flow input"),
        },
    }
    .worker_fraction()
    .unwrap();
    assert!(
        (raw - expected.raw_fraction).abs() <= 1e-12,
        "{name}: raw {raw}"
    );
    let allocation = DroneAllocation {
        workers: i.workers,
        early_survival_deficit: i.early_survival_deficit,
        ally_value: i.ally_value,
        survival_value_floor: i.survival_value_floor,
        ally_supply: i.ally_supply,
        safe_supply: i.safe_supply,
    };
    let share = allocation.survival_share(raw).unwrap();
    assert!(
        (share - expected.effective_fraction).abs() <= 1e-12,
        "{name}: share {share}"
    );
    let priority = allocation.priority(share, i.larva_quota);
    let world = World {
        allies: (1..=u64::from(i.workers))
            .map(|tag| unit(tag, 104))
            .chain((1..=u64::from(i.open_larvae)).map(|tag| unit(u64::from(i.workers) + tag, 151)))
            .collect(),
        ..World::default()
    };
    let data = UnitData {
        units: [(
            104,
            UnitType {
                ability: 1342,
                mineral_cost: 50,
                food_required: 1.0,
                ..UnitType::default()
            },
        )]
        .into(),
        ..UnitData::default()
    };
    let workers = WorkerProduction::observe(
        &world,
        &data,
        WorkerRace::Zerg,
        WorkerObservation::default(),
        |_| 0,
    )
    .unwrap();
    assert_eq!(workers.workers_including_orders(), i.workers, "{name}");
    let bank = Resources {
        minerals: i.minerals,
        gas: 0,
        supply_halves: 2 * i.free_supply,
    };
    let mut ledger =
        ResourceLedger::new(bank, workers.open_slots(), workers.occupied_producers(), []);
    let plan = WorkerPlan {
        target: i.workers + i.open_larvae,
        priority: WorkerPriority::Normal,
        home_under_attack: false,
        below_army_safety_floor: false,
        keep_available: Resources::default(),
        preserve_bare_command_centers: false,
    };
    let affordable = workers
        .reserve_workers(&mut ledger, plan)
        .map_or(0, |reservation| reservation.commands().count() as u32);
    assert_eq!(
        affordable, i.affordable,
        "{name}: unrestricted affordability"
    );
    assert_eq!(
        ledger.available(),
        bank,
        "{name}: released affordability probe"
    );
    let actual = workers.reserve_workers(
        &mut ledger,
        WorkerPlan {
            target: i.workers + i.worker_deficit,
            priority,
            ..plan
        },
    );
    let count = if let Some(reservation) = actual {
        let slots: Vec<_> = reservation
            .commands()
            .map(|(slot, action)| {
                assert!(
                    slot.producer.0 > u64::from(i.workers),
                    "{name}: non-Larva producer"
                );
                assert_eq!(
                    action,
                    Action::UnitCommand {
                        ability: 1342,
                        target: Target::None,
                        tags: vec![slot.producer.0],
                        queue: false,
                    },
                    "{name}: worker command"
                );
                slot
            })
            .collect();
        let count = slots.len() as u32;
        assert_eq!(
            slots.iter().collect::<HashSet<_>>().len(),
            slots.len(),
            "{name}"
        );
        reservation.commit(&slots).unwrap();
        count
    } else {
        0
    };
    assert_eq!(count, expected.drones, "{name}: committed drones");
    assert_eq!(
        count,
        expected.batch.min(affordable),
        "{name}: batch after affordability"
    );
    assert_eq!(
        ledger.available(),
        Resources {
            minerals: bank.minerals - 50 * count,
            gas: 0,
            supply_halves: bank.supply_halves - 2 * count
        },
        "{name}: charged resources",
    );
}
