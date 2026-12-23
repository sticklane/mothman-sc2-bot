//! Reconcile the learned opponent heads with causal analytic and scouting evidence.

use super::{OpponentEvidence, OwmPrediction, OwmStateNet};
use crate::features::Race;

#[derive(Clone, Copy, Debug, Default)]
pub struct AnalyticEconomy {
    pub bases: u32,
    pub gases: u32,
    pub workers: u32,
    pub mineral_rate: f64,
    pub gas_rate: f64,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct BaseWorkerScouting {
    pub confirmed_positions: u32,
    pub empty_bases: u32,
    pub busy_bases: u32,
    pub workers_at_busy_bases: u32,
    pub oldest_empty_age: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct NegativeScouting {
    pub base_cap: u32,
    pub age: u32,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct ScoutingEvidence {
    pub confirmed_bases: u32,
    pub confirmed_bases_alive: u32,
    pub confirmed_gases: u32,
    pub unscouted_pads: u32,
    pub visible_workers: u32,
    pub seen_workers: u32,
    pub production_buildings: u32,
    pub base_workers: BaseWorkerScouting,
    pub negative: Option<NegativeScouting>,
    pub friendly_macro: bool,
    pub enemy_main_seen: bool,
    pub early_greed: bool,
    pub early_worker_rush: bool,
    pub early_single_branch_rush: bool,
    pub hyper_macro: bool,
    pub stopped_expanding: bool,
    pub strongly_stopped_expanding: bool,
    pub lost_expansion: bool,
    pub ghost_natural: bool,
    pub incomplete_expansion_blocks_third: bool,
    pub main_swept_gas_free: bool,
    pub one_base_double_gas: bool,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct AttritionEvidence {
    pub recent_worker_kills: u32,
    pub total_worker_kills: u32,
    pub recent_army_value_destroyed: f64,
    pub recent_unweighted_destroyed: f64,
    pub enemy_army_value_killed: f64,
    pub enemy_total_value_killed: f64,
    pub army_wipe_confirmed: bool,
    pub combat_staleness_seconds: f64,
}

#[derive(Clone, Copy, Debug)]
pub struct AnalyticArmy {
    pub known_value: f64,
    pub known_unweighted: f64,
    pub known_supply: f64,
    pub total_value: f64,
    pub total_supply: f64,
    pub max_supply: f64,
    pub unseen_value: f64,
    pub unseen_unweighted: f64,
    pub production_headroom: f64,
    pub production_headroom_unweighted: f64,
    pub supply_headroom: f64,
    pub single_branch_rush_cap: f64,
    pub unseen_decay: f64,
    pub lost_expansion_scale: f64,
    pub wipe_unseen_scale: f64,
    pub queen_transfuse_bonus: f64,
}

impl Default for AnalyticArmy {
    fn default() -> Self {
        Self {
            known_value: 0.0,
            known_unweighted: 0.0,
            known_supply: 0.0,
            total_value: 0.0,
            total_supply: 0.0,
            max_supply: 200.0,
            unseen_value: 0.0,
            unseen_unweighted: 0.0,
            production_headroom: 0.0,
            production_headroom_unweighted: 0.0,
            supply_headroom: 0.0,
            single_branch_rush_cap: 0.0,
            unseen_decay: 1.0,
            lost_expansion_scale: 1.0,
            wipe_unseen_scale: 1.0,
            queen_transfuse_bonus: 0.0,
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct BeliefInput {
    pub frame: u32,
    pub race: Race,
    pub economy: AnalyticEconomy,
    pub scouting: ScoutingEvidence,
    pub attrition: AttritionEvidence,
    pub army: AnalyticArmy,
    pub analytic_upgrade_count: u32,
    pub home_staleness_seconds: f64,
}

impl Default for BeliefInput {
    fn default() -> Self {
        Self {
            frame: 0,
            race: Race::Unknown,
            economy: AnalyticEconomy::default(),
            scouting: ScoutingEvidence::default(),
            attrition: AttritionEvidence::default(),
            army: AnalyticArmy::default(),
            analytic_upgrade_count: 0,
            home_staleness_seconds: 0.0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct OpponentBelief {
    pub frame: u32,
    pub workers: u32,
    pub bases: u32,
    pub gases: u32,
    pub mineral_rate: f64,
    pub gas_rate: f64,
    pub army_value: f64,
    pub army_value_unweighted: f64,
    pub army_supply: f64,
    pub net_blend: f64,
    pub wipe_trust: f64,
    pub worker_wipe_confirmed: bool,
    pub worker_ceiling: Option<u32>,
    /// Desired upgrade count before the evidence-backed symbol resolver.
    pub upgrade_target: u32,
    /// Reconciled economy heads and unchanged learned army and composition heads.
    pub learned: OwmPrediction,
}

impl OwmStateNet {
    /// Evaluate the unchanged model and reconcile this observation. Match state,
    /// visibility, and casualty histories are owned by the evidence producer.
    pub fn update_belief(
        &self,
        normalized: &[f64],
        evidence: OpponentEvidence,
        input: &BeliefInput,
    ) -> OpponentBelief {
        reconcile(input, self.predict(normalized, evidence))
    }
}

/// Reconcile evidence from the current observation and its preceding history.
/// Implements the post-network update in step-opponent-world-model!.
pub fn reconcile(input: &BeliefInput, raw: OwmPrediction) -> OpponentBelief {
    let BeliefInput {
        frame,
        economy,
        scouting,
        attrition,
        army,
        ..
    } = *input;
    let seconds = f64::from(frame) / 22.4;
    let alpha = if scouting.friendly_macro && !scouting.early_greed && !scouting.early_worker_rush {
        ((seconds - 70.0) / 50.0).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let heavy_wipe = attrition.recent_worker_kills >= 25;
    let worker_wipe =
        heavy_wipe || (attrition.total_worker_kills >= 40 && scouting.visible_workers == 0);
    let main_empty = scouting.enemy_main_seen && scouting.confirmed_bases_alive == 0;
    let mut prediction = limit_negative_prediction(raw, economy, scouting);
    let (bases, gases) = reconcile_expansion(
        economy,
        scouting,
        prediction,
        alpha,
        worker_wipe,
        main_empty,
    );
    let negative_worker_cap = scouting.negative.map(|_| {
        scouting
            .seen_workers
            .max(16 * bases + 3 * (2 * bases).min(gases))
    });
    let wipe_worker_cap = worker_wipe_ceiling(frame, bases, scouting, attrition, worker_wipe);
    if let Some(cap) = wipe_worker_cap {
        prediction.workers = prediction.workers.min(f64::from(cap));
    } else if scouting.hyper_macro && scouting.negative.is_none() {
        prediction.workers = prediction.workers.max(f64::from(economy.workers));
        prediction.bases = prediction.bases.max(f64::from(bases));
        prediction.gases = prediction.gases.max(f64::from(gases));
    }
    let wipe_trust = attrition_trust(seconds, scouting, attrition, army, worker_wipe, main_empty);
    let workers = reconcile_workers(
        input,
        prediction.workers,
        bases,
        alpha,
        wipe_trust,
        worker_wipe,
        (negative_worker_cap, wipe_worker_cap),
    );
    let rate_scale = if economy.workers == 0 {
        1.0
    } else if workers > economy.workers {
        (f64::from(workers) / f64::from(economy.workers)).min(1.75)
    } else if workers < economy.workers
        && (scouting.negative.is_some() || wipe_worker_cap.is_some())
    {
        f64::from(workers) / f64::from(economy.workers)
    } else {
        1.0
    };
    let (army_value, army_value_unweighted, army_supply) =
        reconcile_army(input, bases, prediction, alpha, wipe_trust, worker_wipe);
    let upgrade_target = if alpha > 0.0
        && !scouting.early_worker_rush
        && !scouting.early_single_branch_rush
        && !worker_wipe
        && (input.home_staleness_seconds >= 45.0 || attrition.combat_staleness_seconds >= 35.0)
    {
        let known = f64::from(input.analytic_upgrade_count);
        mix(known, known.max(prediction.upgrades), 0.75 * alpha).round_ties_even() as u32
    } else {
        input.analytic_upgrade_count
    };

    OpponentBelief {
        frame,
        workers,
        bases,
        gases,
        mineral_rate: if rate_scale != 1.0 {
            (economy.mineral_rate * rate_scale).round_ties_even()
        } else {
            economy.mineral_rate
        },
        gas_rate: if wipe_worker_cap.is_some() && rate_scale < 1.0 {
            (economy.gas_rate * rate_scale).round_ties_even()
        } else {
            economy.gas_rate
        },
        army_value,
        army_value_unweighted,
        army_supply,
        net_blend: alpha,
        wipe_trust,
        worker_wipe_confirmed: worker_wipe,
        worker_ceiling: match (negative_worker_cap, wipe_worker_cap) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        },
        upgrade_target,
        learned: prediction,
    }
}

fn limit_negative_prediction(
    mut prediction: OwmPrediction,
    economy: AnalyticEconomy,
    scouting: ScoutingEvidence,
) -> OwmPrediction {
    let cap = if scouting.ghost_natural {
        1
    } else if let Some(negative) = scouting.negative {
        negative.base_cap
    } else if scouting.incomplete_expansion_blocks_third
        || (scouting.confirmed_bases == 1
            && scouting.stopped_expanding
            && scouting.production_buildings >= 4)
    {
        scouting.confirmed_bases.min(2)
    } else {
        return prediction;
    };
    let workers = if let Some(negative) = scouting.negative {
        scouting
            .seen_workers
            .max(16 * negative.base_cap + 3 * (2 * negative.base_cap).min(economy.gases))
    } else {
        26 * cap
    };
    let strength = scouting
        .negative
        .filter(|_| !scouting.ghost_natural)
        .map_or(1.0, |negative| {
            (1.0 - 0.35 * (f64::from(negative.age.saturating_sub(1120)) / 896.0)).clamp(0.65, 1.0)
        });
    let cap_head =
        |raw: f64, limit: u32| raw.min(strength * f64::from(limit) + (1.0 - strength) * raw);
    prediction.workers = cap_head(prediction.workers, workers);
    prediction.bases = cap_head(prediction.bases, cap);
    prediction.gases = cap_head(prediction.gases, 2 * cap);
    prediction
}

fn reconcile_expansion(
    economy: AnalyticEconomy,
    scouting: ScoutingEvidence,
    prediction: OwmPrediction,
    alpha: f64,
    worker_wipe: bool,
    main_empty: bool,
) -> (u32, u32) {
    let mut bases = scouting.negative.map_or(economy.bases, |negative| {
        scouting
            .confirmed_bases
            .max(economy.bases.min(negative.base_cap))
    });
    let blend = alpha > 0.0
        && scouting.negative.is_none()
        && !worker_wipe
        && !scouting.lost_expansion
        && !scouting.hyper_macro
        && !scouting.strongly_stopped_expanding
        && !scouting.early_single_branch_rush
        && !main_empty;
    if blend {
        let maximum = scouting.confirmed_bases + scouting.unscouted_pads;
        bases = mix(
            f64::from(bases),
            prediction
                .bases
                .clamp(f64::from(scouting.confirmed_bases), f64::from(maximum)),
            0.65 * alpha,
        )
        .round_ties_even() as u32;
        bases = scouting.confirmed_bases.max(bases.min(maximum).min(12));
    }
    let max_gases = 2 * bases;
    let mut gases = economy.gases.min(max_gases);
    if scouting.negative.is_some() {
        gases = gases.max(scouting.confirmed_gases);
    }
    if blend && !scouting.main_swept_gas_free && !scouting.one_base_double_gas {
        let gas_head = prediction
            .gases
            .max(f64::from(scouting.confirmed_gases))
            .min(f64::from(max_gases));
        gases = mix(f64::from(gases), gas_head, 0.65 * alpha).round_ties_even() as u32;
        gases = scouting.confirmed_gases.max(gases.min(max_gases));
    }
    (bases, gases)
}

fn worker_wipe_ceiling(
    frame: u32,
    bases: u32,
    scouting: ScoutingEvidence,
    attrition: AttritionEvidence,
    wipe: bool,
) -> Option<u32> {
    let observed = scouting.base_workers;
    let total = if wipe && observed.empty_bases > 0 {
        observed.confirmed_positions.max(1)
    } else {
        bases.max(1)
    };
    let unscouted = total
        .saturating_sub(observed.empty_bases)
        .saturating_sub(observed.busy_bases);
    if observed.empty_bases > 0
        && (wipe || attrition.recent_worker_kills >= 8 || unscouted + observed.busy_bases == 0)
    {
        let live = scouting.visible_workers.max(observed.workers_at_busy_bases);
        let (live, rebuild, per_unscouted) = if wipe {
            let estimate = (12.0 * (f64::from(unscouted) / f64::from(total))).round_ties_even();
            (live, 0, (estimate as u32).clamp(2, 8))
        } else {
            let age = f64::from(observed.oldest_empty_age) / 22.4;
            (
                live.max(18 * observed.busy_bases),
                observed.empty_bases * (((age - 20.0) / 15.0).clamp(0.0, 2.0).floor() as u32),
                20,
            )
        };
        Some(live + rebuild + unscouted * per_unscouted)
    } else if attrition.recent_worker_kills >= 25
        && scouting.visible_workers == 0
        && unscouted <= 2
        && frame >= 6720
    {
        Some(unscouted * (16 - (attrition.recent_worker_kills / 3).min(12)))
    } else {
        None
    }
}

fn attrition_trust(
    seconds: f64,
    scouting: ScoutingEvidence,
    attrition: AttritionEvidence,
    army: AnalyticArmy,
    worker_wipe: bool,
    main_empty: bool,
) -> f64 {
    let sweep: f64 = if worker_wipe || attrition.army_wipe_confirmed || main_empty {
        1.0
    } else if scouting.base_workers.empty_bases > 0
        && 50.0 * f64::from(attrition.total_worker_kills) + attrition.enemy_army_value_killed
            >= 900.0
    {
        0.9
    } else if scouting.lost_expansion && attrition.enemy_total_value_killed >= 1400.0 {
        0.8
    } else {
        0.0
    };
    let recent = if attrition.recent_army_value_destroyed >= 1750.0
        && attrition.recent_army_value_destroyed >= 1.25 * army.known_value.max(300.0)
    {
        ((attrition.recent_army_value_destroyed - 1500.0) / 800.0).min(1.0)
    } else {
        0.0
    };
    let stale = attrition.combat_staleness_seconds;
    let total = attrition.enemy_total_value_killed;
    let cumulative =
        if seconds >= 390.0 && total >= 2200.0 && stale <= 45.0 && army.known_value <= 0.40 * total
        {
            (((total - 1800.0) / 1200.0).min(1.0) * (1.0 - 0.50 * ((stale - 15.0).max(0.0) / 30.0)))
                .min(1.0)
        } else {
            0.0
        };
    sweep.max(recent).max(cumulative).clamp(0.0, 1.0)
}

fn reconcile_workers(
    input: &BeliefInput,
    learned: f64,
    bases: u32,
    alpha: f64,
    trust: f64,
    worker_wipe: bool,
    (negative_cap, wipe_cap): (Option<u32>, Option<u32>),
) -> u32 {
    let analytic = input.economy.workers;
    let scouting = input.scouting;
    let seen = scouting.seen_workers;
    let visible = scouting.visible_workers;
    if let Some(cap) = wipe_cap.filter(|cap| *cap < analytic) {
        let capped = analytic.min(cap).min(negative_cap.unwrap_or(u32::MAX));
        return if worker_wipe {
            visible.max(capped)
        } else {
            visible.max(seen).max(capped)
        };
    }
    if let Some(cap) = negative_cap {
        let analytic = f64::from(analytic.min(cap));
        return seen.max(cap.min(
            mix(analytic, learned.min(f64::from(cap)), 0.50 * alpha).round_ties_even() as u32,
        ));
    }
    let killed = input.attrition.recent_worker_kills;
    if alpha == 0.0
        || input.frame < 8064
        || bases < 2
        || scouting.hyper_macro
        || (killed >= 6 && trust == 0.0)
    {
        return analytic;
    }
    let race_cap = match input.race {
        Race::Zerg => 70.0,
        Race::Protoss => 68.0,
        Race::Terran | Race::Unknown => 64.0,
    };
    let blend =
        mix(f64::from(analytic), learned.min(race_cap), 0.50 * alpha).round_ties_even() as u32;
    if killed >= 6 {
        analytic.min(visible.max(seen).max(blend))
    } else {
        let floor =
            mix(f64::from(analytic), f64::from(seen.max(visible)), trust).round_ties_even() as u32;
        visible.max(floor).max(blend)
    }
}

fn reconcile_army(
    input: &BeliefInput,
    bases: u32,
    prediction: OwmPrediction,
    alpha: f64,
    trust: f64,
    worker_wipe: bool,
) -> (f64, f64, f64) {
    let BeliefInput {
        frame,
        scouting,
        attrition,
        army,
        ..
    } = *input;
    let clamp = frame < 9408
        || bases < 2
        || scouting.early_single_branch_rush
        || worker_wipe
        || attrition.army_wipe_confirmed;
    let scale = army.unseen_decay * army.lost_expansion_scale;
    let headroom = |unseen: f64, production: f64, supply: f64, rush: f64| {
        let base = if clamp {
            unseen.max(production.min(supply))
        } else {
            supply
        };
        if scouting.early_single_branch_rush {
            base.min(rush)
        } else {
            base
        }
    };
    let estimate = |known: f64, analytic: f64, learned: f64, destroyed: f64, headroom: f64| {
        let residual = (scale * (learned - known - (destroyed - 150.0).max(0.0)))
            .max(0.0)
            .min(headroom);
        let net = known + residual;
        let target = mix(analytic.max(net), net, trust);
        let blended = mix(analytic, target, alpha).round_ties_even();
        let floor = mix(analytic, known, alpha * trust).round_ties_even();
        known.max(floor).max(blended)
    };
    let weighted_headroom = scale
        * army.wipe_unseen_scale
        * headroom(
            army.unseen_value,
            army.production_headroom,
            army.supply_headroom,
            army.single_branch_rush_cap,
        );
    let weighted = (110.0 * army.max_supply).min(
        army.queen_transfuse_bonus
            + estimate(
                army.known_value,
                army.total_value,
                prediction.army_weighted_p50,
                attrition.recent_army_value_destroyed,
                weighted_headroom,
            ),
    );
    let unweighted_supply = (army.max_supply - army.known_supply).max(0.0) * 80.0;
    let unweighted_rush = (0.25 * army.known_unweighted).round_ties_even().min(325.0);
    let unweighted_headroom = scale
        * headroom(
            army.unseen_unweighted,
            army.production_headroom_unweighted,
            unweighted_supply,
            unweighted_rush,
        );
    let unweighted = weighted.min(estimate(
        army.known_unweighted,
        army.total_value
            .min(army.known_unweighted + army.unseen_unweighted),
        prediction.army_unweighted_p50,
        attrition.recent_unweighted_destroyed,
        unweighted_headroom,
    ));
    let supply_floor = mix(army.total_supply, army.known_supply, alpha * trust).round_ties_even();
    let supply = army.max_supply.min(
        army.known_supply
            .max(supply_floor)
            .max((weighted / 78.0).round_ties_even()),
    );
    (weighted, unweighted, supply)
}

fn mix(base: f64, other: f64, weight: f64) -> f64 {
    (1.0 - weight) * base + weight * other
}
