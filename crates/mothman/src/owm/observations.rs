//! Causal input construction for the live Racket opponent-state network.
//! Tracking, race detection, and scouting policy supply these observations.

use super::{OWM_FEATURES, OpponentEvidence, finite, sigmoid, tanh};
use crate::features::Race;

const LOOPS_PER_SECOND: f64 = 22.4;
const ARMY_SCALE: f64 = 4000.0;

#[derive(Debug, Clone, Copy)]
pub struct OwmObservation {
    pub game_loop: u32,
    pub our_race: Race,
    pub enemy_race: Race,
    pub our_workers: f64,
    pub our_bases: f64,
    pub our_weighted_army: f64,
    pub own_resources_lost: f64,
    pub confirmed_enemy_resources_killed: f64,
    pub confirmed_enemy_workers_killed: f64,
    pub seen_zerg_foundations: f64,
    pub confirmed_enemy_bases: f64,
    pub recent_empty_pads: f64,
    pub stale_unscouted_pads: f64,
    pub confirmed_enemy_gases: f64,
    pub confirmed_or_depleted_gas: f64,
    pub decayed_seen_enemy_workers: f64,
    pub seen_primary_production: f64,
    pub seen_tech_production: f64,
    pub seen_tech_tier: f64,
    pub seen_enemy_upgrades: f64,
    pub visible_weighted_army: f64,
    pub visible_unweighted_army: f64,
    pub retained_weighted_army: f64,
    pub home_staleness_seconds: f64,
    pub contact_staleness_seconds: f64,
    pub natural_delay_seconds: f64,
    pub third_delay_seconds: f64,
    pub early_aggression: f64,
    pub scouted_enemy_main: bool,
}

impl OwmObservation {
    /// Feature order and bounds match `make-owm-obs-features` on the live path.
    pub fn features(&self) -> [f64; OWM_FEATURES] {
        let [our_zerg, our_terran, our_protoss] = race_features(self.our_race);
        let [enemy_zerg, enemy_terran, enemy_protoss] = race_features(self.enemy_race);
        let normalize = |value, scale: f64, cap| (nonnegative(value) / scale).min(cap);
        let squash = |value, scale: f64| tanh(nonnegative(value) / scale);
        [
            our_zerg,
            our_terran,
            our_protoss,
            enemy_zerg,
            enemy_terran,
            enemy_protoss,
            normalize(self.elapsed_seconds(), 900.0, 1.5),
            normalize(self.our_workers, 80.0, 1.25),
            normalize(self.our_bases, 6.0, 1.5),
            squash(self.our_weighted_army, ARMY_SCALE),
            squash(self.own_resources_lost, 3500.0),
            squash(self.confirmed_enemy_resources_killed, 3500.0),
            normalize(self.confirmed_enemy_workers_killed, 30.0, 1.5),
            normalize(self.zerg_foundations(), 20.0, 1.5),
            normalize(self.confirmed_enemy_bases, 6.0, 1.5),
            normalize(self.recent_empty_pads, 4.0, 1.0),
            normalize(self.stale_unscouted_pads, 6.0, 1.5),
            normalize(self.confirmed_enemy_gases, 8.0, 1.5),
            squash(self.confirmed_or_depleted_gas, 2500.0),
            normalize(self.decayed_seen_enemy_workers, 70.0, 1.25),
            normalize(self.seen_primary_production, 8.0, 1.5),
            normalize(self.seen_tech_production, 6.0, 1.5),
            finite(self.seen_tech_tier).clamp(0.0, 1.0),
            normalize(self.seen_enemy_upgrades, 6.0, 1.5),
            squash(self.visible_weighted_army, ARMY_SCALE),
            squash(self.retained_weighted_army, ARMY_SCALE),
            normalize(self.home_staleness_seconds, 120.0, 1.5),
            normalize(self.contact_staleness_seconds, 90.0, 1.5),
            squash(self.natural_delay_seconds, 25.0),
            squash(self.third_delay_seconds, 40.0),
            tanh(self.causal_unaccounted_resources() / ARMY_SCALE),
            finite(self.early_aggression).clamp(0.0, 1.0),
        ]
    }

    /// Supply raw observed values to the physical decoder without inverting normalization.
    pub fn direct_evidence(&self) -> OpponentEvidence {
        OpponentEvidence {
            visible_army_weighted: Some(self.visible_weighted_army),
            visible_army_unweighted: Some(self.visible_unweighted_army),
            confirmed_bases: Some(self.confirmed_enemy_bases),
            confirmed_gases: Some(self.confirmed_enemy_gases),
            seen_production: Some(self.seen_primary_production + self.seen_tech_production),
            scouted_enemy_main: self.scouted_enemy_main,
            seen_upgrades: Some(self.seen_enemy_upgrades),
        }
    }

    fn elapsed_seconds(&self) -> f64 {
        f64::from(self.game_loop) / LOOPS_PER_SECOND
    }

    fn zerg_foundations(&self) -> f64 {
        if matches!(self.enemy_race, Race::Zerg) {
            nonnegative(self.seen_zerg_foundations)
        } else {
            0.0
        }
    }

    /// Weighted causal income minus inferred non-army spending and retained army.
    pub fn causal_unaccounted_resources(&self) -> f64 {
        let t = self.elapsed_seconds();
        let confirmed_bases = nonnegative(self.confirmed_enemy_bases);
        let confirmed_gases = nonnegative(self.confirmed_enemy_gases);
        let empty_pads = nonnegative(self.recent_empty_pads);
        let unscouted_pads = nonnegative(self.stale_unscouted_pads);
        let worker_kills = nonnegative(self.confirmed_enemy_workers_killed);
        let foundations = self.zerg_foundations();
        let aggression = finite(self.early_aggression).clamp(0.0, 1.0);
        let (natural_time, third_time, worker_cap, hall_cost) = match self.enemy_race {
            Race::Zerg => (52.0, 165.0, 72.0, 325.0),
            Race::Protoss => (92.0, 255.0, 68.0, 400.0),
            Race::Terran | Race::Unknown => (102.0, 275.0, 64.0, 400.0),
        };

        let expansion_scale = (1.0 - 0.55 * aggression) * (1.0 - 0.18 * empty_pads.min(3.0));
        let natural_delay = nonnegative(self.natural_delay_seconds);
        let third_delay = nonnegative(self.third_delay_seconds);
        let available_bases = unscouted_pads + confirmed_bases;
        let natural =
            expansion_scale * sigmoid((t - (natural_time + (natural_delay + 55.0))) / 28.0);
        let third = if available_bases >= 1.5 {
            expansion_scale * sigmoid((t - (third_time + (third_delay + 60.0))) / 36.0)
        } else {
            0.0
        };
        let fourth = if available_bases >= 2.5 {
            expansion_scale * sigmoid((t - (third_time + (third_delay + 185.0))) / 45.0)
        } else {
            0.0
        };
        let bases = confirmed_bases.max(1.0 + (natural + (third + fourth)));

        let growth = 0.135 * ((t - 8.0).max(0.0) * bases.min(3.0));
        let workers =
            (12.0 + growth - (0.60 * worker_kills + 0.45 * foundations)).clamp(6.0, worker_cap);
        let gases = confirmed_gases.max((1.45 * (bases - 0.45).max(0.0)).clamp(0.0, 6.0));
        let gas_workers = (workers - 13.0).max(0.0).min(3.0 * gases);
        let mineral_workers = (workers - gas_workers).max(4.0).min(16.0 * bases);
        // An unknown enemy uses the live Terran prior, including MULE income.
        let mules = if matches!(self.enemy_race, Race::Terran | Race::Unknown) {
            1.45 * ((t - 115.0).max(0.0) * bases.min(2.5))
        } else {
            0.0
        };
        let minerals = mules + 0.64 * ((t - 6.0).max(0.0) * (0.50 * (12.0 + mineral_workers)));
        let gas = nonnegative(self.confirmed_or_depleted_gas).max(
            2.15 * ((t - 78.0).max(0.0) * gases.min(2.0))
                + 2.05 * ((t - 205.0).max(0.0) * (gases - 2.0).max(0.0)),
        );
        let income = minerals + 1.5 * gas;

        let halls = hall_cost * (bases - 1.0).max(0.0);
        let worker_spend = 50.0 * ((workers + foundations) - 12.0).max(0.0);
        let supply = (2.35 * (t - 62.0).max(0.0)).min(1850.0);
        let tech = nonnegative(self.seen_tech_production)
            .max((0.010 * (t - 135.0).max(0.0)).clamp(0.0, 3.5));
        let upgrades = nonnegative(self.seen_enemy_upgrades)
            .max((0.0085 * (t - 215.0).max(0.0)).clamp(0.0, 5.0));
        let infrastructure = 160.0 * nonnegative(self.seen_primary_production).max(1.25 * bases)
            + (280.0 * tech + 312.5 * upgrades);
        let working_float = ((t / 240.0).clamp(0.15, 1.0) * (160.0 + 160.0 * bases)).min(1150.0);
        let sunk = halls
            + (worker_spend
                + (supply
                    + (infrastructure
                        + (nonnegative(self.confirmed_enemy_resources_killed) + working_float))));
        (income - (sunk + nonnegative(self.retained_weighted_army))).max(0.0)
    }
}

fn race_features(race: Race) -> [f64; 3] {
    match race {
        Race::Zerg => [1.0, 0.0, 0.0],
        Race::Terran | Race::Unknown => [0.0, 1.0, 0.0],
        Race::Protoss => [0.0, 0.0, 1.0],
    }
}

fn nonnegative(value: f64) -> f64 {
    finite(value).max(0.0)
}
