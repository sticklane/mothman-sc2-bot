//! Live Goal Cortex feature construction from world data and planner evidence.
//!
//! This ports the intrinsic-state path in lib/neural/goal-cortex.rkt. The world
//! supplies observed funds and supply. The caller supplies economic, combat,
//! and spatial summaries using the same units as the Racket planner.

use crate::{economy::Resources, neural::GOAL_FEATURES, world::World};

#[derive(Clone, Copy, Debug)]
pub enum Race {
    Zerg,
    Terran,
    Protoss,
    Unknown,
}

#[derive(Clone, Copy, Debug)]
pub enum GoalBank {
    Observed,
    /// Spendable balance from the frame's resource ledger.
    Spendable(Resources),
}

#[derive(Clone, Copy, Debug)]
pub enum FacilityDrain {
    ResourcesPerSecond(f64),
    Normalized(f64),
    /// The neutral prior from Racket's feature constructor.
    NeutralPrior,
}

#[derive(Clone, Copy, Debug)]
pub enum PrimarySlots {
    Counts { open: f64, total: f64 },
    Normalized(f64),
}

#[derive(Clone, Copy, Debug)]
pub struct GoalEconomy {
    pub workers: f64,
    pub ready_bases: f64,
    pub ready_geysers: f64,
    pub our_bases: f64,
    pub ideal_workers: Option<f64>,
    pub minerals_per_second: Option<f64>,
    pub gas_per_second: Option<f64>,
    pub facility_drain: FacilityDrain,
    pub gas_drain_ratio: Option<f64>,
    pub primary_slots: PrimarySlots,
    pub patch_depletion_urgency: f64,
    pub missing_addon_fraction: f64,
    pub cheese_window_remaining: f64,
    pub t2_ready: f64,
    pub t3_ready: f64,
}

#[derive(Clone, Copy, Debug)]
pub enum UpgradeEvidence {
    EnemyAdvantage(f64),
    Counts { ours: f64, enemy: f64 },
    Unknown,
}

#[derive(Clone, Copy, Debug)]
pub struct GoalBelief {
    pub enemy_estimated_bases: f64,
    pub upgrades: UpgradeEvidence,
    pub enemy_air_share: f64,
    pub enemy_capital_air_count: Option<f64>,
    pub requires_anti_air: bool,
    pub enemy_splash_share: Option<f64>,
    pub visible_enemy_value: f64,
    pub believed_enemy_value: Option<f64>,
    pub enemy_army_wiped: bool,
    pub home_enemy_value: f64,
    pub imminent_enemy_supply: f64,
    pub fog_staleness: f64,
    pub fog_sigma: Option<f64>,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct AttritionSide {
    pub workers: f64,
    pub army_value: Option<f64>,
    pub resources: Option<f64>,
}

#[derive(Clone, Copy, Debug)]
pub struct BilateralAttrition {
    pub ours: AttritionSide,
    pub enemy: AttritionSide,
    pub rolling_trade_ratio: Option<f64>,
}

#[derive(Clone, Copy, Debug)]
pub struct CommitSimulation {
    pub commit_net_delta: f64,
    pub retreat_net_delta: f64,
    pub cvar_net_delta: Option<f64>,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct GoalSimulation {
    pub commit: Option<CommitSimulation>,
    pub survival: Option<f64>,
    pub cvar_survival: Option<f64>,
    pub pre_shot_loss: Option<f64>,
}

#[derive(Clone, Copy, Debug)]
pub struct GoalCombat {
    pub ally_army_supply: Option<f64>,
    pub ally_army_value: Option<f64>,
    pub ally_anti_air_share: f64,
    pub power_spike_active: f64,
    pub attrition: Option<BilateralAttrition>,
    pub simulation: GoalSimulation,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct GoalHorizon {
    pub own_spike_eta_seconds: Option<f64>,
    pub enemy_threat_eta_seconds: Option<f64>,
    pub fund_wait_seconds: Option<f64>,
}

/// Optional values already computed by another planner. The normal macro path
/// derives these values from the underlying evidence.
#[derive(Clone, Copy, Debug, Default)]
pub struct GoalOverrides {
    pub saturation: Option<f64>,
    pub worker_cap_fraction: Option<f64>,
    pub mineral_bank: Option<f64>,
    pub gas_bank: Option<f64>,
    pub base_difference: Option<f64>,
    pub upgrade_difference: Option<f64>,
    pub anti_air_deficit: Option<f64>,
    pub army_cap_fraction: Option<f64>,
    pub visible_parity: Option<f64>,
    pub believed_parity: Option<f64>,
    pub home_threat: Option<f64>,
    pub midmap_threat: Option<f64>,
    pub commit_advantage: Option<f64>,
    pub game_maturity: Option<f64>,
}

#[derive(Clone, Copy, Debug)]
pub struct GoalContext {
    pub race: Race,
    pub economy: GoalEconomy,
    pub belief: GoalBelief,
    pub combat: GoalCombat,
    pub horizon: GoalHorizon,
    pub overrides: GoalOverrides,
}

/// Return the normalized 28-element input to GoalCortex. Missing optional
/// estimates use the corresponding Racket policy formula. Ready structures,
/// race, tech, combat observations and enemy base belief are explicit context.
pub fn goal_features(world: &World, bank: GoalBank, input: &GoalContext) -> [f64; GOAL_FEATURES] {
    let (minerals, gas) = match bank {
        GoalBank::Observed => (f64::from(world.minerals), f64::from(world.vespene)),
        GoalBank::Spendable(resources) => (f64::from(resources.minerals), f64::from(resources.gas)),
    };
    let supply = f64::from(world.food_used);
    let GoalContext {
        race,
        economy: e,
        belief: b,
        combat: c,
        horizon: h,
        overrides: o,
    } = *input;
    let workers = nonneg(e.workers);
    let ready_bases = finite(e.ready_bases).max(1.0);
    let ready_geysers = nonneg(e.ready_geysers);
    let our_bases = finite(e.our_bases).max(1.0);
    let enemy_bases = nonneg(b.enemy_estimated_bases);
    let ideal_workers =
        choose(e.ideal_workers, || 16.0 * ready_bases + 3.0 * ready_geysers).max(1.0);
    let worker_cap = match race {
        Race::Zerg => 72.0,
        Race::Protoss => 70.0,
        Race::Terran | Race::Unknown => 66.0,
    };
    let saturation = choose(o.saturation, || workers / ideal_workers).clamp(0.0, 1.5);
    let worker_fraction = choose(o.worker_cap_fraction, || workers / worker_cap).clamp(0.0, 1.2);
    let min_rate = e.minerals_per_second.map_or_else(
        || (0.94 * workers.min(16.0 * ready_bases)).max(3.5),
        |rate| finite(rate).max(1.0),
    );
    let gas_rate = e.gas_per_second.map_or_else(
        || (0.87 * (workers - 12.0).max(0.0).min(3.0 * ready_geysers)).max(1.0),
        |rate| finite(rate).max(0.5),
    );
    let mineral_bank = unit(choose(o.mineral_bank, || {
        tanh(minerals / (20.0 * min_rate).max(15.0))
    }));
    let gas_bank = unit(choose(o.gas_bank, || {
        tanh(gas / (20.0 * gas_rate).max(10.0))
    }));
    let facility_drain = match e.facility_drain {
        FacilityDrain::Normalized(value) => unit(value),
        drain => {
            let raw = match drain {
                FacilityDrain::ResourcesPerSecond(value) => {
                    tanh(nonneg(value) / (min_rate + gas_rate).max(5.0))
                }
                _ => 0.45,
            };
            let gas_lift = e.gas_drain_ratio.map_or(0.0, |ratio| {
                0.36 * tanh((finite(ratio) - (1.06 + 0.50 * gas_bank)).max(0.0))
            });
            let wait_lift = h.fund_wait_seconds.map_or(0.0, |wait| {
                0.20 * tanh((finite(wait) - 12.0).max(0.0) / 25.0)
            });
            unit(raw + (gas_lift + wait_lift))
        }
    };
    let open_slots = unit(match e.primary_slots {
        PrimarySlots::Counts { open, total } => nonneg(open) / finite(total).max(1.0),
        PrimarySlots::Normalized(value) => value,
    });

    let (net_workers, net_resources, trade) = attrition_metrics(c.attrition);
    let base_difference = signed(choose(o.base_difference, || {
        tanh((our_bases - enemy_bases) / 2.5 + 0.28 * tanh(net_workers / 10.0))
    }));
    let t2 = unit(e.t2_ready);
    let t3 = unit(e.t3_ready);
    let upgrades = signed(choose(o.upgrade_difference, || match b.upgrades {
        UpgradeEvidence::EnemyAdvantage(enemy) => tanh((0.0 - finite(enemy)) / 2.0),
        UpgradeEvidence::Counts { ours, enemy } => tanh((finite(ours) - finite(enemy)) / 2.0),
        UpgradeEvidence::Unknown => 0.0,
    }));
    let air_deficit = signed(choose(o.anti_air_deficit, || {
        let capital = finite(b.enemy_capital_air_count.unwrap_or(0.0));
        let floor = if capital >= 1.0 {
            (0.38 + 0.08 * capital).clamp(0.38, 0.92)
        } else {
            0.0
        };
        let floor = floor.max(if b.requires_anti_air { 0.35 } else { 0.0 });
        unit(b.enemy_air_share).max(floor) - unit(c.ally_anti_air_share)
    }));

    let army_supply = choose(c.ally_army_supply, || supply - workers).max(0.0);
    let army_cap = unit(choose(o.army_cap_fraction, || {
        if supply >= 165.0 {
            (army_supply / 120.0).max((supply - 65.0) / 125.0)
        } else {
            army_supply / 120.0
        }
    }));
    let army_value = choose(c.ally_army_value, || 75.0 * army_supply).max(0.0);
    let remax = if supply >= 165.0 && (minerals > 600.0 || gas > 250.0) {
        let bank = (minerals - 600.0).max(0.0) + 1.5 * (gas - 250.0).max(0.0);
        army_value + 0.65 * bank.min(3200.0)
    } else {
        army_value
    };
    let visible = nonneg(b.visible_enemy_value);
    let believed = choose(b.believed_enemy_value, || visible).max(visible);
    let home = unit(choose(o.home_threat, || {
        tanh(nonneg(b.home_enemy_value) / (0.70 * army_value + 150.0).max(200.0))
    }));
    let extra_enemy_bases = (enemy_bases - our_bases).max(0.0);
    let contested = if army_supply >= 44.0
        && our_bases >= 3.0
        && home < 0.25
        && extra_enemy_bases > 0.0
        && remax >= 0.90 * believed
    {
        believed / (1.0 + 0.22 * extra_enemy_bases)
    } else {
        believed
    };
    let effective_army = if remax >= 0.85 * believed {
        remax
    } else {
        army_value
    };
    let effective_visible = if contested < believed {
        visible.min(contested)
    } else {
        visible
    };
    let visible_parity = signed(choose(o.visible_parity, || {
        parity(effective_army, effective_visible, 150.0)
    }));
    let believed_parity = signed(choose(o.believed_parity, || {
        parity(effective_army, contested, 200.0)
    }));
    let believed_parity = if b.enemy_army_wiped && army_value >= 600.0 {
        believed_parity.max(0.55)
    } else {
        believed_parity
    };
    let midmap = unit(choose(o.midmap_threat, || {
        let raw = tanh(nonneg(b.imminent_enemy_supply) / (army_supply + 4.0).max(8.0));
        h.enemy_threat_eta_seconds.map_or(raw, |eta| {
            raw.max(0.50 * (-(finite(eta) - 6.0).max(0.0) / 22.0).exp())
        })
    }));

    let sigma = unit(b.fog_sigma.unwrap_or(0.0));
    let cvar_weight = (0.20 + 0.45 * sigma).clamp(0.20, 0.65);
    let staging = h.own_spike_eta_seconds.map_or(0.0, |eta| {
        let eta = finite(eta);
        if eta > 1.0 && eta <= 18.0 && home < 0.20 {
            0.18 * (-eta / 15.0).exp()
        } else {
            0.0
        }
    });
    let (attrition_shift, bleed) = if c.attrition.is_some() {
        let pressure = if trade < 0.85 {
            -0.34 * unit((0.85 - trade) / 0.65)
        } else {
            0.14 * tanh((trade - 1.15) / 0.85)
        };
        let bleed = if trade < 0.75 {
            0.24 * unit((0.75 - trade) / 0.55)
        } else {
            0.0
        };
        (pressure + 0.12 * tanh(net_resources / 1400.0), bleed)
    } else {
        (0.0, 0.0)
    };
    let commit = signed(choose(o.commit_advantage, || {
        let score = if let Some(sim) = c.simulation.commit {
            let net = blend(sim.commit_net_delta, sim.cvar_net_delta, cvar_weight);
            tanh((net - finite(sim.retreat_net_delta)) / army_value.max(250.0))
        } else {
            let risk = contested * (1.0 + 0.18 * sigma);
            tanh((effective_army - risk) / (effective_army + 0.50 * risk).max(250.0))
        };
        score - staging + attrition_shift
    }));
    let survival = unit(c.simulation.survival.map_or_else(
        || (army_value + 150.0) / (army_value + believed + 150.0),
        |mean| blend(mean, c.simulation.cvar_survival, cvar_weight),
    ));
    let pre_shot = unit(
        finite(c.simulation.pre_shot_loss.unwrap_or(0.0))
            .max(bleed)
            .max(0.42 * unit(b.enemy_splash_share.unwrap_or(0.0))),
    );
    let spike = if h
        .own_spike_eta_seconds
        .is_some_and(|eta| finite(eta) <= 1.0)
    {
        1.0
    } else {
        unit(c.power_spike_active)
    };
    let phase = unit(choose(o.game_maturity, || {
        maturity(
            worker_fraction,
            army_cap,
            our_bases,
            t2,
            t3,
            e.gas_drain_ratio,
            h,
        )
    }));

    [
        saturation,
        worker_fraction,
        mineral_bank,
        gas_bank,
        facility_drain,
        open_slots,
        unit(e.patch_depletion_urgency),
        base_difference,
        unit(e.missing_addon_fraction),
        unit(e.cheese_window_remaining),
        t2,
        t3,
        upgrades,
        air_deficit,
        army_cap,
        visible_parity,
        believed_parity,
        home,
        midmap,
        commit,
        survival,
        pre_shot,
        spike,
        unit(finite(b.fog_staleness).max(0.65 * sigma)),
        phase,
        f64::from(matches!(race, Race::Zerg)),
        f64::from(matches!(race, Race::Terran)),
        f64::from(matches!(race, Race::Protoss)),
    ]
}

fn maturity(
    worker: f64,
    army: f64,
    bases: f64,
    t2: f64,
    t3: f64,
    gas_drain: Option<f64>,
    h: GoalHorizon,
) -> f64 {
    let base = unit((bases - 1.0) / 3.0);
    let core =
        0.06 + (0.30 * worker.min(1.0) + (0.30 * army + (0.16 * t2 + (0.12 * t3 + 0.08 * base))));
    let spike = h
        .own_spike_eta_seconds
        .map_or(0.0, |eta| 0.05 * (-nonneg(eta) / 24.0).exp());
    let threat = h
        .enemy_threat_eta_seconds
        .map_or(0.0, |eta| -0.04 * (-nonneg(eta) / 24.0).exp());
    let wait = h
        .fund_wait_seconds
        .map_or(0.0, |secs| -0.05 * tanh(nonneg(secs) / 30.0));
    let gas = gas_drain.map_or(0.0, |ratio| -0.03 * tanh((finite(ratio) - 1.06).max(0.0)));
    core + (spike + (threat + (wait + gas)))
}

fn attrition_metrics(attrition: Option<BilateralAttrition>) -> (f64, f64, f64) {
    let Some(a) = attrition else {
        return (0.0, 0.0, 1.0);
    };
    let ours = nonneg(a.ours.workers);
    let enemy = nonneg(a.enemy.workers);
    let our_resources = choose(a.ours.resources, || {
        nonneg(a.ours.army_value.unwrap_or(0.0)) + 50.0 * ours
    })
    .max(0.0);
    let enemy_resources = choose(a.enemy.resources, || {
        nonneg(a.enemy.army_value.unwrap_or(0.0)) + 50.0 * enemy
    })
    .max(0.0);
    let trade = a.rolling_trade_ratio.map_or_else(
        || (enemy_resources + 400.0) / (our_resources + 400.0),
        |r| finite(r).clamp(0.05, 10.0),
    );
    (enemy - ours, enemy_resources - our_resources, trade)
}

fn parity(ours: f64, enemy: f64, smoothing: f64) -> f64 {
    tanh(((ours + smoothing) / (enemy + smoothing)).ln())
}

fn blend(mean: f64, tail: Option<f64>, weight: f64) -> f64 {
    let mean = finite(mean);
    tail.map_or(mean, |tail| (1.0 - weight) * mean + weight * finite(tail))
}

fn choose(value: Option<f64>, fallback: impl FnOnce() -> f64) -> f64 {
    value.map(finite).unwrap_or_else(fallback)
}

fn unit(x: f64) -> f64 {
    finite(x).clamp(0.0, 1.0)
}
fn signed(x: f64) -> f64 {
    finite(x).clamp(-1.0, 1.0)
}
fn nonneg(x: f64) -> f64 {
    finite(x).max(0.0)
}
fn finite(x: f64) -> f64 {
    if x.is_finite() { x } else { 0.0 }
}

fn tanh(x: f64) -> f64 {
    if x >= 15.0 {
        1.0
    } else if x <= -15.0 {
        -1.0
    } else {
        let e2 = (-2.0 * x).exp();
        (1.0 - e2) / (1.0 + e2)
    }
}
