use std::{collections::HashMap, path::Path, process::Command};

use mothman::{
    economy::Resources,
    features::{
        AttritionSide, BilateralAttrition, CommitSimulation, FacilityDrain, GoalBank, GoalBelief,
        GoalCombat, GoalContext, GoalEconomy, GoalHorizon, GoalOverrides, GoalSimulation,
        PrimarySlots, Race, UpgradeEvidence, goal_features,
    },
    neural::{GOAL_FEATURES, GOAL_HEADS, GoalCortex},
    world::World,
};
use serde_json::Value;

#[derive(serde::Deserialize)]
struct Fixture {
    name: String,
    inputs: HashMap<String, Value>,
    features: [f64; GOAL_FEATURES],
    activations: [f64; GOAL_HEADS],
}

fn context(input: &HashMap<String, Value>) -> (World, GoalContext) {
    let number = |key: &str| {
        input.get(key).and_then(|value| {
            value
                .as_f64()
                .or_else(|| value.as_bool().filter(|&flag| flag).map(|_| 1.0))
        })
    };
    let n = |key: &str, default: f64| number(key).unwrap_or(default);
    let boolean = |key: &str| input.get(key).and_then(Value::as_bool).unwrap_or(false);

    // The defaults in this adapter reproduce omissions in the Racket fixtures.
    // The production API takes explicit values for that evidence.
    let race = match input.get("race").and_then(Value::as_str) {
        Some("Zerg") => Race::Zerg,
        Some("Terran") | None => Race::Terran,
        Some("Protoss") => Race::Protoss,
        _ => Race::Unknown,
    };
    let attrition = [
        "own-workers-lost",
        "enemy-workers-killed",
        "own-army-lost",
        "enemy-army-killed",
        "own-resources-lost",
        "enemy-resources-lost",
        "rolling-60s-trade-ratio",
    ]
    .into_iter()
    .any(|key| number(key).is_some())
    .then(|| BilateralAttrition {
        ours: AttritionSide {
            workers: n("own-workers-lost", 0.0),
            army_value: number("own-army-lost"),
            resources: number("own-resources-lost"),
        },
        enemy: AttritionSide {
            workers: n("enemy-workers-killed", 0.0),
            army_value: number("enemy-army-killed"),
            resources: number("enemy-resources-lost"),
        },
        rolling_trade_ratio: number("rolling-60s-trade-ratio"),
    });
    let facility_drain = if let Some(value) = number("facility-drain-ratio") {
        FacilityDrain::Normalized(value)
    } else if let Some(value) = number("facility-drain-sec") {
        FacilityDrain::ResourcesPerSecond(value)
    } else {
        FacilityDrain::NeutralPrior
    };
    let primary_slots = if let Some(value) = number("open-slot-frac") {
        PrimarySlots::Normalized(value)
    } else if let (Some(open), Some(total)) = (number("open-slots"), number("total-slots")) {
        PrimarySlots::Counts { open, total }
    } else {
        PrimarySlots::Normalized(0.25)
    };
    let upgrades = if let Some(value) = number("enemy-upgrade-advantage") {
        UpgradeEvidence::EnemyAdvantage(value)
    } else if let (Some(ours), Some(enemy)) =
        (number("our-upgrade-count"), number("enemy-upgrade-count"))
    {
        UpgradeEvidence::Counts { ours, enemy }
    } else {
        UpgradeEvidence::Unknown
    };
    let commit = number("sim-commit-net-delta")
        .zip(number("sim-retreat-net-delta"))
        .map(|(commit_net_delta, retreat_net_delta)| CommitSimulation {
            commit_net_delta,
            retreat_net_delta,
            cvar_net_delta: number("sim-cvar-net-delta"),
        });

    let world = World {
        minerals: n("avail-min", 50.0) as u32,
        vespene: n("avail-gas", 0.0) as u32,
        food_used: n("supply-used", 0.0) as u32,
        ..World::default()
    };
    let ready_bases = n("ready-bases", 1.0);
    (
        world,
        GoalContext {
            race,
            economy: GoalEconomy {
                workers: n("workers", 16.0),
                ready_bases,
                ready_geysers: n("ready-geysers", 0.0),
                our_bases: n("our-bases", ready_bases),
                ideal_workers: number("ideal-workers"),
                minerals_per_second: number("min-rate-sec"),
                gas_per_second: number("gas-rate-sec"),
                facility_drain,
                gas_drain_ratio: number("gas-drain-ratio"),
                primary_slots,
                patch_depletion_urgency: n("patch-depletion-urg", 0.0),
                missing_addon_fraction: n("missing-addon-frac", 0.0),
                cheese_window_remaining: n("cheese-window-rem", 0.0),
                t2_ready: n("t2-ready", 0.0),
                t3_ready: n("t3-ready", 0.0),
            },
            belief: GoalBelief {
                enemy_estimated_bases: number("enemy-estimated-bases")
                    .or_else(|| number("enemy-bases"))
                    .unwrap_or(1.0),
                upgrades,
                enemy_air_share: n("enemy-air-share", 0.0),
                enemy_capital_air_count: number("enemy-capital-air-count"),
                requires_anti_air: boolean("requires-anti-air?"),
                enemy_splash_share: number("enemy-splash-share"),
                visible_enemy_value: n("visible-enemy-val", 0.0),
                believed_enemy_value: number("believed-enemy-val"),
                enemy_army_wiped: boolean("enemy-army-wiped?"),
                home_enemy_value: n("home-enemy-val", 0.0),
                imminent_enemy_supply: n("imminent-enemy-supply", 0.0),
                fog_staleness: n("fog-staleness", 0.20),
                fog_sigma: number("fog-sigma"),
            },
            combat: GoalCombat {
                ally_army_supply: number("ally-army-supply"),
                ally_army_value: number("ally-army-val"),
                ally_anti_air_share: n("ally-aa-share", 0.0),
                power_spike_active: n("power-spike-active", 0.0),
                attrition,
                simulation: GoalSimulation {
                    commit,
                    survival: number("sim-survive-frac"),
                    cvar_survival: number("sim-cvar-survive-frac"),
                    pre_shot_loss: number("sim-pre-shot-loss-frac"),
                },
            },
            horizon: GoalHorizon {
                own_spike_eta_seconds: number("our-spike-eta-sec"),
                enemy_threat_eta_seconds: number("enemy-threat-eta-sec"),
                fund_wait_seconds: number("fund-wait-sec"),
            },
            overrides: GoalOverrides {
                saturation: number("sat-ratio"),
                worker_cap_fraction: number("worker-cap-frac"),
                mineral_bank: number("min-bank-sec"),
                gas_bank: number("gas-bank-sec"),
                base_difference: number("base-diff-norm"),
                upgrade_difference: number("upg-diff-norm"),
                anti_air_deficit: number("aa-deficit"),
                army_cap_fraction: number("army-cap-frac"),
                visible_parity: number("visible-log-parity"),
                believed_parity: number("believed-log-parity"),
                home_threat: number("imminent-home-threat"),
                midmap_threat: number("imminent-midmap-threat"),
                commit_advantage: number("sim-commit-adv"),
                game_maturity: number("elapsed-game-phase"),
            },
        },
    )
}

#[test]
fn spending_features_use_the_selected_authority_and_maturity_uses_observed_supply() {
    let (mut world, input) = context(&HashMap::from([
        ("workers".to_owned(), Value::from(52)),
        ("ready-bases".to_owned(), Value::from(3)),
        ("avail-min".to_owned(), Value::from(300)),
        ("avail-gas".to_owned(), Value::from(200)),
        ("supply-used".to_owned(), Value::from(130)),
    ]));
    let observed = goal_features(&world, GoalBank::Observed, &input);
    let spendable = goal_features(
        &world,
        GoalBank::Spendable(Resources {
            minerals: 50,
            gas: 10,
            supply_halves: 4,
        }),
        &input,
    );
    assert!(observed[2] > spendable[2]);
    assert!(observed[3] > spendable[3]);
    assert_eq!(observed[24], spendable[24]);
    world.tick = 9_999;
    assert_eq!(observed, goal_features(&world, GoalBank::Observed, &input));
    world.food_used += 35;
    assert!(goal_features(&world, GoalBank::Observed, &input)[24] > observed[24]);
}

fn run_racket(script: &str, args: &[&str]) -> Vec<u8> {
    let script = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tools")
        .join(script);
    let output = Command::new("racket")
        .arg(script)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

#[test]
#[ignore = "needs Racket and the source training weights and feature fixtures"]
fn goal_cortex_features_and_activations_match_racket() {
    let cases: Vec<Fixture> =
        serde_json::from_slice(&run_racket("export-features.rkt", &[])).unwrap();
    let model = GoalCortex::from_bytes(&run_racket("export-neural.rkt", &["weights"])).unwrap();
    let count = cases.len();
    assert!(
        count >= 50,
        "expected existing unit fixtures across all three races"
    );
    let mut max_feature_error = 0.0_f64;
    let mut max_activation_error = 0.0_f64;
    for case in cases {
        let (world, input) = context(&case.inputs);
        let features = goal_features(&world, GoalBank::Observed, &input);
        let activations = model.evaluate_normalized(&features).as_array();
        for (id, (actual, expected)) in features.into_iter().zip(case.features).enumerate() {
            let error = (actual - expected).abs();
            max_feature_error = max_feature_error.max(error);
            assert!(
                error <= 1e-12,
                "{} feature {id}: {actual} vs Racket {expected}",
                case.name
            );
        }
        for (id, (actual, expected)) in activations.into_iter().zip(case.activations).enumerate() {
            let error = (actual - expected).abs();
            max_activation_error = max_activation_error.max(error);
            assert!(
                error <= 1e-12,
                "{} activation {id}: {actual} vs Racket {expected}",
                case.name
            );
        }
    }
    println!(
        "{count} fixtures, maximum feature error {max_feature_error:e}, activation error {max_activation_error:e}"
    );
}
