#![recursion_limit = "256"]

use mothman::features::Race;
use mothman::owm::{
    AnalyticArmy, AnalyticEconomy, BaseWorkerScouting, BeliefInput, NegativeScouting,
    OwmPrediction, ScoutingEvidence, reconcile,
};
use serde_json::{Value, json};
use std::{
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

type EvidenceVariation = (&'static str, fn(&mut BeliefInput));

fn fixture() -> (BeliefInput, OwmPrediction) {
    (
        BeliefInput {
            frame: 10000,
            race: Race::Zerg,
            economy: AnalyticEconomy {
                bases: 3,
                gases: 4,
                workers: 52,
                mineral_rate: 1450.0,
                gas_rate: 440.0,
            },
            scouting: ScoutingEvidence {
                confirmed_bases: 2,
                confirmed_bases_alive: 2,
                confirmed_gases: 3,
                unscouted_pads: 4,
                visible_workers: 16,
                seen_workers: 20,
                friendly_macro: true,
                production_buildings: 4,
                base_workers: BaseWorkerScouting {
                    confirmed_positions: 2,
                    ..Default::default()
                },
                ..Default::default()
            },
            army: AnalyticArmy {
                known_value: 900.0,
                known_unweighted: 730.0,
                known_supply: 17.0,
                total_value: 2400.0,
                total_supply: 32.0,
                max_supply: 200.0,
                unseen_value: 1200.0,
                unseen_unweighted: 850.0,
                production_headroom: 1800.0,
                production_headroom_unweighted: 1400.0,
                supply_headroom: 6500.0,
                single_branch_rush_cap: 450.0,
                unseen_decay: 0.82,
                lost_expansion_scale: 0.9,
                wipe_unseen_scale: 0.7,
                queen_transfuse_bonus: 120.0,
            },
            analytic_upgrade_count: 2,
            home_staleness_seconds: 65.0,
            ..Default::default()
        },
        OwmPrediction {
            workers: 64.0,
            bases: 5.0,
            gases: 9.0,
            army_weighted_p50: 4300.0,
            army_weighted_p80: 5000.0,
            army_unweighted_p50: 3400.0,
            upgrades: 7.0,
            clade_shares: [0.32, 0.22, 0.16, 0.15, 0.15],
        },
    )
}

fn racket_fixture(input: BeliefInput, model: OwmPrediction) -> Value {
    let BeliefInput {
        frame,
        race,
        economy: e,
        scouting: s,
        attrition: k,
        army: a,
        analytic_upgrade_count,
        home_staleness_seconds,
    } = input;
    let b = s.base_workers;
    let negative = s.negative.map_or(json!(false), |n| json!(n.base_cap));
    let cleared_frame = s.negative.map_or(0, |n| frame - n.age);
    json!({
        "inputs": {
            "frame": frame, "erace": format!("{race:?}"),
            "est-workers": e.workers, "estimated-enemy-bases": e.bases, "estimated-enemy-gases": e.gases,
            "est-min-rate": e.mineral_rate, "est-gas-rate": e.gas_rate,
            "confirmed-bases": s.confirmed_bases, "raw-confirmed-bases-alive": s.confirmed_bases_alive,
            "confirmed-geyser-cnt": s.confirmed_gases, "eff-unscouted-pads-net": s.unscouted_pads,
            "vis-workers-now": s.visible_workers, "seen-workers-pre": s.seen_workers,
            "prod-bldg-cnt": s.production_buildings, "confirmed-position-count": b.confirmed_positions,
            "scouted-zero-w-bases": b.empty_bases, "scouted-pos-w-bases": b.busy_bases,
            "scouted-pos-w-sum": b.workers_at_busy_bases, "scouted-zero-max-age-f": b.oldest_empty_age,
            "neg-scout-base-cap": negative, "nat-pad": cleared_frame, "third-pad": cleared_frame,
            "nat-neg-scout-empty?": s.negative.is_some(), "third-neg-scout-empty?": false,
            "has-friendly-macro-obs?": s.friendly_macro, "scouted-enemy-main?": s.enemy_main_seen,
            "confirmed-early-greed?": s.early_greed, "early-worker-rush-active?": s.early_worker_rush,
            "early-t1-single-branch-rush?": s.early_single_branch_rush,
            "hyper-macro-scouted?": s.hyper_macro, "stopped-expanding?": s.stopped_expanding,
            "stopped-expanding-strong?": s.strongly_stopped_expanding, "enemy-lost-expansion?": s.lost_expansion,
            "ghost-nat-1base-latched?": s.ghost_natural, "uncompleted-outer-th-blocks-b3?": s.incomplete_expansion_blocks_third,
            "main-swept-gas-free?": s.main_swept_gas_free, "enemy-1base-double-gas?": s.one_base_double_gas,
            "recent-180s-workers-killed": k.recent_worker_kills, "eff-workers-killed": k.total_worker_kills,
            "recent-destroyed-val": k.recent_army_value_destroyed, "recent-destroyed-unweighted": k.recent_unweighted_destroyed,
            "cur-enemy-army-killed": k.enemy_army_value_killed, "enemy-tot-killed-net": k.enemy_total_value_killed,
            "army-wipe-confirmed?": k.army_wipe_confirmed, "dt-combat-stale-sec": k.combat_staleness_seconds,
            "known-army-val": a.known_value, "known-army-unweighted": a.known_unweighted,
            "known-army-sup": a.known_supply, "analytic-total-army-val": a.total_value,
            "analytic-total-army-sup": a.total_supply, "max-army-sup": a.max_supply,
            "unseen-army-val": a.unseen_value, "unseen-army-unweighted": a.unseen_unweighted,
            "unseen-prod-headroom-val": a.production_headroom, "prod-window-cap-unweighted": a.production_headroom_unweighted,
            "sup-headroom-val": a.supply_headroom, "t1-rush-unseen-cap-w": a.single_branch_rush_cap,
            "unseen-decay-mult": a.unseen_decay, "lost-exp-scale": a.lost_expansion_scale,
            "army-wipe-unseen-scale": a.wipe_unseen_scale, "queen-transfuse-ehp-bonus": a.queen_transfuse_bonus,
            "analytic-upgrade-count": analytic_upgrade_count, "dt-home-stale-sec": home_staleness_seconds,
        },
        "prediction": [model.workers, model.bases, model.gases, model.army_weighted_p50,
            model.army_weighted_p80, model.army_unweighted_p50, model.upgrades]
    })
}

#[test]
fn direct_observations_override_fogged_economy_and_disable_worker_rush_blend() {
    let (mut input, prediction) = fixture();
    input.scouting.early_worker_rush = true;
    input.scouting.negative = Some(NegativeScouting {
        base_cap: 1,
        age: 0,
    });
    input.scouting.confirmed_bases = 1;
    input.scouting.visible_workers = 10;
    input.scouting.seen_workers = 12;
    input.scouting.confirmed_gases = 1;
    let result = reconcile(&input, prediction);
    assert_eq!((result.bases, result.gases, result.workers), (1, 2, 22));
    assert_eq!(result.net_blend, 0.0);
    assert_eq!(result.learned.clade_shares, prediction.clade_shares);
    assert_eq!(
        result.learned.army_weighted_p80,
        prediction.army_weighted_p80
    );
}

#[test]
#[ignore = "requires the Racket production source and executable"]
fn production_racket_reconciliation_matches_on_causal_evidence() {
    let (base, model) = fixture();
    let mut cases = Vec::new();
    for frame in [
        0, 1567, 1568, 2000, 2687, 2688, 6720, 8063, 8064, 9407, 9408, 10000,
    ] {
        cases.push((
            format!("frame {frame}"),
            BeliefInput { frame, ..base },
            model,
        ));
    }
    for age in [0, 1120, 1500, 2016] {
        let mut input = base;
        input.scouting.negative = Some(NegativeScouting { base_cap: 1, age });
        input.scouting.confirmed_bases = 1;
        input.scouting.confirmed_gases = 1;
        cases.push((format!("negative age {age}"), input, model));
    }
    let variations: [EvidenceVariation; 17] = [
        ("no macro observation", |c| {
            c.scouting.friendly_macro = false
        }),
        ("early greed", |c| c.scouting.early_greed = true),
        ("worker rush", |c| c.scouting.early_worker_rush = true),
        ("single branch", |c| {
            c.scouting.early_single_branch_rush = true
        }),
        ("main swept", |c| {
            c.scouting.enemy_main_seen = true;
            c.scouting.confirmed_bases_alive = 0;
        }),
        ("gas-free main", |c| c.scouting.main_swept_gas_free = true),
        ("double gas", |c| c.scouting.one_base_double_gas = true),
        ("hyper macro", |c| c.scouting.hyper_macro = true),
        ("ghost natural", |c| c.scouting.ghost_natural = true),
        ("outer unfinished", |c| {
            c.scouting.incomplete_expansion_blocks_third = true
        }),
        ("confirmed army wipe", |c| {
            c.attrition.army_wipe_confirmed = true
        }),
        ("recent trade", |c| {
            c.attrition.recent_army_value_destroyed = 1900.0;
            c.attrition.recent_unweighted_destroyed = 1730.0;
        }),
        ("destroyed expansion", |c| {
            c.scouting.lost_expansion = true;
            c.attrition.enemy_total_value_killed = 1400.0;
        }),
        ("confirmed worker wipe", |c| {
            c.scouting.base_workers.empty_bases = 1;
            c.attrition.recent_worker_kills = 25;
        }),
        ("empty base rebuild", |c| {
            c.scouting.base_workers.empty_bases = 1;
            c.scouting.base_workers.oldest_empty_age = 1000;
            c.attrition.recent_worker_kills = 8;
        }),
        ("stale combat attrition", |c| {
            c.attrition.enemy_total_value_killed = 2600.0;
            c.attrition.combat_staleness_seconds = 36.0;
        }),
        ("fresh upgrades", |c| c.home_staleness_seconds = 44.0),
    ];
    for (name, apply) in variations {
        let mut input = base;
        apply(&mut input);
        cases.push((name.into(), input, model));
    }
    let encoded: Vec<_> = cases
        .iter()
        .map(|(_, input, model)| racket_fixture(*input, *model))
        .collect();
    let mut child = Command::new("racket")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/owm_belief_reference.rkt"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(&encoded).unwrap())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let expected: Vec<Vec<Value>> = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(expected.len(), cases.len());
    for ((name, input, model), racket) in cases.iter().zip(expected) {
        let r = reconcile(input, *model);
        let result = [
            json!(r.workers),
            json!(r.bases),
            json!(r.gases),
            json!(r.mineral_rate),
            json!(r.gas_rate),
            json!(r.army_value),
            json!(r.army_value_unweighted),
            json!(r.army_supply),
            json!(r.net_blend),
            json!(r.wipe_trust),
            json!(r.worker_wipe_confirmed),
            r.worker_ceiling.map_or(json!(false), |cap| json!(cap)),
            json!(r.upgrade_target),
            json!(r.learned.workers),
            json!(r.learned.bases),
            json!(r.learned.gases),
        ];
        assert_eq!(racket.len(), result.len());
        for (index, (rust, rack)) in result.iter().zip(racket).enumerate() {
            if let (Some(x), Some(y)) = (rust.as_f64(), rack.as_f64()) {
                assert!(
                    (x - y).abs() <= 1e-10 * y.abs().max(1.0),
                    "{name} output {index}: {x} != {y}"
                );
            } else {
                assert_eq!(*rust, rack, "{name} output {index}");
            }
        }
    }
    println!(
        "{} evidence cases matched {} outputs per case",
        cases.len(),
        16
    );
}
