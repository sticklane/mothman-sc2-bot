use mothman::books::catalog;
use mothman::books::transitions::{
    BookWorld, Counts, ScoutSignals, evaluate, prereqs_ready, trigger_ready,
};
use serde::Deserialize;
use std::collections::BTreeSet;
use std::path::Path;
use std::process::Command;

#[derive(Deserialize)]
#[serde(remote = "BookWorld")]
struct World {
    frame: u32,
    minerals: u32,
    gas: u32,
    supply_used: u32,
    supply_cap: u32,
    workers: u32,
    ready_bases: u32,
    total_bases: u32,
    ready_buildings: Counts,
    total_buildings: Counts,
    live_units: Counts,
    produced_units: Counts,
    researched_upgrades: BTreeSet<String>,
    pending_upgrades: BTreeSet<String>,
    natural_safe: bool,
}

#[derive(Deserialize)]
#[serde(remote = "ScoutSignals")]
struct Scouts {
    enemy_worker_rush: bool,
    enemy_early_pool: bool,
    enemy_proxy_or_missing_prod: bool,
    enemy_cannon_rush: bool,
    enemy_one_base_allin: bool,
    enemy_one_base_double_gas: bool,
    enemy_air_or_cloak_tech: bool,
    natural_blocked: bool,
}

#[derive(Deserialize)]
struct OracleScouts(#[serde(with = "Scouts")] ScoutSignals);

#[derive(Debug, Deserialize, PartialEq)]
struct Front<'a> {
    active_id: &'a str,
    branch_reason: Option<&'a str>,
    forced_posture: Option<&'a str>,
    handoff: bool,
    steps: Vec<u32>,
    gas_pull: u32,
}

#[derive(Deserialize)]
struct Case<'a> {
    id: &'a str,
    label: &'a str,
    #[serde(with = "World")]
    world: BookWorld,
    scouts: Option<OracleScouts>,
    #[serde(borrow)]
    front: Front<'a>,
    readiness: Vec<(bool, bool)>,
}

#[test]
fn catalog_has_two_production_cheese_openings_per_matchup() {
    let books = catalog().books();
    assert_eq!(books.len(), 18);
    for book in books {
        assert_eq!(
            books
                .iter()
                .filter(|other| other.matchup == book.matchup)
                .count(),
            2,
            "{:?}",
            book.matchup
        );
    }
}

#[test]
#[ignore = "requires the production Racket evaluator and its dependencies"]
fn production_racket_frontier_oracle() {
    let crate_root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let exported = Command::new("racket")
        .arg(crate_root.join("tools/export-books.rkt"))
        .output()
        .expect("export current production books");
    assert!(
        exported.status.success(),
        "{}",
        String::from_utf8_lossy(&exported.stderr)
    );
    assert!(
        exported.stdout == include_bytes!("../src/books.json"),
        "stale book catalog, regenerate with tools/export-books.rkt"
    );
    let output = Command::new("racket")
        .arg(crate_root.join("tools/book-oracle.rkt"))
        .output()
        .expect("run the production Racket fixture generator");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let vectors = String::from_utf8(output.stdout).expect("read oracle output as UTF-8");
    let catalog = catalog();
    let mut ids = BTreeSet::new();
    let mut count = 0;
    let mut differences = Vec::new();
    for line in vectors.lines() {
        let case: Case = serde_json::from_str(line).expect("deserialize oracle vector");
        let book = catalog.lookup(case.id).expect(case.id);
        let front = evaluate(
            book,
            &case.world,
            case.scouts.as_ref().map(|scouts| &scouts.0),
            |id| catalog.lookup(id),
        );
        assert!(front.unresolved_switch.is_none(), "{}", case.id);
        let actual = Front {
            active_id: &front.active_playbook.id,
            branch_reason: front.branch_reason,
            forced_posture: front.forced_posture,
            handoff: front.handoff_active,
            steps: front.frontier.iter().map(|step| step.index).collect(),
            gas_pull: front.active_gas_pull_count,
        };
        if actual != case.front {
            differences.push(format!(
                "{} {} expected {:?}, got {:?}",
                case.id, case.label, case.front, actual
            ));
        }
        assert_eq!(book.steps.len(), case.readiness.len(), "{}", case.id);
        for (step, expected) in book.steps.iter().zip(case.readiness) {
            let actual = (
                trigger_ready(step, &case.world),
                prereqs_ready(step, &case.world),
            );
            if actual != expected {
                differences.push(format!(
                    "{} {} {} step {} expected {expected:?}, got {actual:?}",
                    case.id, case.label, step.target_sym, step.index
                ));
            }
        }
        ids.insert(case.id);
        count += 1;
    }
    assert_eq!(ids.len(), 33);
    assert!(count > 2000, "only {count} oracle vectors");
    assert!(
        differences.is_empty(),
        "{} discrepancies across {count} oracle vectors\n{}",
        differences.len(),
        differences
            .iter()
            .take(30)
            .cloned()
            .collect::<Vec<_>>()
            .join("\n")
    );
}
