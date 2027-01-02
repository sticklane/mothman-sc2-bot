//! 5-second looped ROA-Star + IQL hierarchical macro meta-controller (`pro-macro-meta-v1`).
//!
//! Runs every 112 game loops (5s) strictly on player-visible observations (zero fog-of-war
//! leakage) and stays a strict no-op before tick 6720 (5:00) so all 24/24 certified openings
//! are preserved verbatim. Outputs bounded strategic flags; `ResourceLedger` retains 100%
//! physical affordability and single-owner arbitration authority.

use crate::{
    economy::WorkerRace,
    owm::EnemyStructureHistory,
    transport::game::Sc2Race,
    world::{MapInfo, Unit, UnitData, World},
};
use serde::Deserialize;
use std::collections::{HashMap, HashSet, VecDeque};
use std::env;
use std::fs;
use std::path::Path;
use std::sync::Arc;

pub const MACRO_META_SCHEMA: u32 = 1;
pub const MACRO_META_SCHEMA_V3: u32 = 3;
pub const MACRO_META_SCHEMA_V4: u32 = 4;
pub const MACRO_META_SCHEMA_V5: u32 = 5;
pub const MACRO_META_SCHEMA_V6: u32 = 6;
pub const MACRO_META_SCHEMA_V7: u32 = 7;
pub const MACRO_META_SCHEMA_V8: u32 = 8;
pub const MACRO_META_SCHEMA_V9: u32 = 9;
pub const MACRO_META_SCHEMA_V10: u32 = 10;
pub const MACRO_META_NAME: &str = "pro-macro-meta-v1";
pub const MACRO_META_NAME_V3: &str = "pro-macro-meta-v3";
pub const MACRO_META_NAME_V4: &str = "pro-macro-meta-v4";
pub const MACRO_META_NAME_V5: &str = "pro-macro-meta-v5";
pub const MACRO_META_NAME_V6: &str = "pro-macro-meta-v6";
pub const MACRO_META_NAME_V7: &str = "pro-macro-meta-v7";
pub const MACRO_META_NAME_V8: &str = "pro-macro-meta-v8";
pub const MACRO_META_NAME_V9: &str = "pro-macro-meta-v9";
pub const MACRO_META_NAME_V10: &str = "pro-macro-meta-v10";
pub const MACRO_META_FEAT_DIM: usize = 48;
pub const MACRO_META_V3_FEAT_DIM: usize = 60;
pub const MACRO_META_V4_FEAT_DIM: usize = 74;
pub const MACRO_META_V5_FEAT_DIM: usize = 90;
pub const MACRO_META_V6_FEAT_DIM: usize = 98;
pub const MACRO_META_V7_FEAT_DIM: usize = 109;
pub const MACRO_META_V8_FEAT_DIM: usize = 114;
pub const MACRO_META_V9_FEAT_DIM: usize = 123;
pub const MACRO_META_V10_FEAT_DIM: usize = 132;
pub const NUM_PHASE_BUCKETS: usize = 4;
pub const NUM_MATCHUPS: usize = 9;
pub const MATCHUP_NAMES: [&str; NUM_MATCHUPS] = [
    "TvT", "TvP", "TvZ", "PvT", "PvP", "PvZ", "ZvT", "ZvP", "ZvZ",
];
pub const MACRO_META_STEP_LOOPS: u32 = 112;
pub const MACRO_META_HYSTERESIS_LOOPS: u32 = 224;
pub const MACRO_META_MIN_TICK: u32 = 6720; // 5:00 - strict zero-drift opening guard.
pub const MACRO_META_EARLY_MIN_TICK: u32 = 1344; // 1:00 - in-distribution v4/v5 early recon/eco floor.
pub const NUM_POSTURES: usize = 5;
pub const NUM_THREATS: usize = 2;
pub const NUM_INTENTS: usize = 7;
pub const NUM_RESEARCH: usize = 7;
pub const NUM_RESEARCH_V5: usize = 8;
pub const NUM_COMP: usize = 8;
pub const NUM_COMP_V4: usize = 17;
pub const NUM_COMP_V5: usize = 25;
pub const NUM_ENDGAME: usize = 5;
pub const NUM_INTEL: usize = 8;
pub const NUM_INTEL_V5: usize = 9;
pub const NUM_ECO_TARGETS: usize = 4;
pub const NUM_ECO_TARGETS_V7: usize = 7;
pub const NUM_ECO_TARGETS_V10: usize = 9;

// Research priority indices (#383/#388 + W16 v5 8-way)
pub const RES_CORE_UNIT: usize = 0;
pub const RES_ATK_ARM_1: usize = 1;
pub const RES_ATK_ARM_2_3: usize = 2;
pub const RES_SPLASH_TECH: usize = 3;
pub const RES_AIR_AA_TECH: usize = 4;
pub const RES_DETECT_TECH: usize = 5;
pub const RES_HIVE_T3_TECH: usize = 6;
pub const RES_OVERLORD_SPEED: usize = 7;

/// Calibrated 60s marginal base-rate priors for `MacroMeta` `research_probs[0..8]`,
/// used by `ready_facility_upgrade_prob` to normalize lift on ALREADY-COMPLETED idle
/// upgrade facilities without forcing upgrades when the model is quiet.
pub const RESEARCH_HEAD_BASE_RATES: [f32; NUM_RESEARCH_V5] = [
    0.20, // RES_CORE_UNIT
    0.06, // RES_ATK_ARM_1
    0.12, // RES_ATK_ARM_2_3
    0.03, // RES_SPLASH_TECH
    0.08, // RES_AIR_AA_TECH
    0.20, // RES_DETECT_TECH
    0.06, // RES_HIVE_T3_TECH
    0.02, // RES_OVERLORD_SPEED
];

// Comp counter indices (#383/#388 + W11 v4 17-way + W16 v5 25-way)
pub const COMP_GHOST_EMP: usize = 0;
pub const COMP_VIKING_AA: usize = 1;
pub const COMP_WIDOW_MINE: usize = 2;
pub const COMP_HT_STORM_ARCHON: usize = 3;
pub const COMP_WARP_PRISM: usize = 4;
pub const COMP_BANELING: usize = 5;
pub const COMP_CORRUPTOR_AA: usize = 6;
pub const COMP_VIPER_ULTRA: usize = 7;
pub const COMP_LIBERATOR: usize = 8;
pub const COMP_BATTLECRUISER: usize = 9;
pub const COMP_RAVEN: usize = 10;
pub const COMP_DISRUPTOR: usize = 11;
pub const COMP_TEMPEST_CARRIER: usize = 12;
pub const COMP_ORACLE: usize = 13;
pub const COMP_LURKER: usize = 14;
pub const COMP_BROODLORD: usize = 15;
pub const COMP_INFESTOR: usize = 16;
pub const COMP_HELLION: usize = 17;
pub const COMP_CYCLONE: usize = 18;
pub const COMP_MARAUDER: usize = 19;
pub const COMP_ADEPT: usize = 20;
pub const COMP_STALKER: usize = 21;
pub const COMP_COLOSSUS: usize = 22;
pub const COMP_PHOENIX: usize = 23;
pub const COMP_HYDRALISK: usize = 24;

// Endgame intent indices (#383/#388)
pub const EG_TRIM_WORKERS: usize = 0;
pub const EG_REMAX_INFRA: usize = 1;
pub const EG_STATIC_ANCHOR: usize = 2;
pub const EG_TECH_SWITCH: usize = 3;
pub const EG_STARVE_MAP_SPLIT: usize = 4;

// Periodic pro intel-gathering indices (W11 v4 8-way + W16 v5 9-way)
pub const INTEL_ORBITAL_INFO_SCAN: usize = 0;
pub const INTEL_CHANGELING_DROP: usize = 1;
pub const INTEL_HALLUCINATE_SCOUT: usize = 2;
pub const INTEL_OBSERVER_OR_OVERSEER_RECON: usize = 3;
pub const INTEL_SENSOR_TOWER_OR_RAVEN_VISION: usize = 4;
pub const INTEL_ADEPT_SHADE_OR_ORACLE_RECON: usize = 5;
pub const INTEL_SPOTTER_UNIT_PATROL: usize = 6;
pub const INTEL_VISION_PERIMETER_SPREAD: usize = 7;
pub const INTEL_TERRAN_SPOTTER_DEPOT: usize = 8;

// W16 v5 appended feature slot indices (`74..89`) matching `pro_macro_extract.py` 1:1.
pub const MM_OWN_BIO_RAX_FRAC: usize = 74;
pub const MM_OWN_MECH_FAC_FRAC: usize = 75;
pub const MM_OWN_STARPORT_FRAC: usize = 76;
pub const MM_OWN_STARGATE_COMMIT: usize = 77;
pub const MM_OWN_ROBO_COMMIT: usize = 78;
pub const MM_OWN_TWILIGHT_COMMIT: usize = 79;
pub const MM_OWN_ROACH_COMMIT: usize = 80;
pub const MM_OWN_LING_BANE_COMMIT: usize = 81;
pub const MM_OWN_HYDRA_LURKER_COMMIT: usize = 82;
pub const MM_OWN_SPIRE_COMMIT: usize = 83;
pub const MM_SEEN_OPP_AIR_OR_SG_COMMIT: usize = 84;
pub const MM_SEEN_OPP_MECH_OR_ROBO_COMMIT: usize = 85;
pub const MM_SEEN_OPP_TWILIGHT_OR_BANE_COMMIT: usize = 86;
pub const MM_SEEN_OPP_SIEGE_LURKER_SH_COMMIT: usize = 87;
pub const MM_ENEMY_RACE_KNOWN_FLAG: usize = 88;
pub const MM_PHASE_NORM_MAIN_STALENESS: usize = 89;

// W21 v6 appended feature slot indices (`90..97`) matching `pro_macro_extract.py` 1:1.
pub const MM_OWN_REM_GAS_PATCHES_NORM: usize = 90;
pub const MM_ACTIVE_PROD_BUILDINGS_NORM: usize = 91;
pub const MM_OWN_COMPLETED_TECH_TIER_NORM: usize = 92;
pub const MM_ENEMY_AIR_TO_GROUND_SUPPLY_RATIO: usize = 93;
pub const MM_OWN_WORKER_TO_ACTIVE_BASE_RATIO: usize = 94;
pub const MM_MINED_OUT_BASES_COUNT_NORM: usize = 95;
pub const MM_RECENT_ARMY_TRADE_30S: usize = 96;
pub const MM_GAS_BANK_TO_MIN_RATIO: usize = 97;

// W27 v7 appended feature slot indices (`98..108`) matching `pro_macro_extract.py` 1:1 (#716).
pub const MM_OWN_ZERG_QUEENS_NORM: usize = 98;
pub const MM_OWN_TOTAL_HALLS_NORM: usize = 99;
pub const MM_OBS_ENEMY_WORKERS_KILLED_60S: usize = 100;
pub const MM_OBS_ENEMY_BASES_KILLED_60S: usize = 101;
pub const MM_OBS_ENEMY_ARMY_VAL_KILLED_60S: usize = 102;
pub const MM_PREV_POSTURE_0: usize = 103;
pub const MM_PREV_POSTURE_1: usize = 104;
pub const MM_PREV_POSTURE_2: usize = 105;
pub const MM_PREV_POSTURE_3: usize = 106;
pub const MM_PREV_POSTURE_4: usize = 107;
pub const MM_TIME_IN_POSTURE_NORM: usize = 108;

// W29 v8 appended fight-condition feature slot indices (`109..113`) matching `pro_macro_extract.py` 1:1 (#738).
pub const MM_FRONT_ON_OWN_CREEP_FLAG: usize = 109;
pub const MM_FRONT_ON_ENEMY_CREEP_FLAG: usize = 110;
pub const MM_OWN_CREEP_FORWARD_REACH_NORM: usize = 111;
pub const MM_SEEN_ENEMY_CREEP_REACH_NORM: usize = 112;
pub const MM_FRONT_HIGH_GROUND_ADV: usize = 113;

// W32/W33 v9 appended canonical 9-way matchup one-hot slot indices (`114..122`) matching
// `pro_macro_extract.py` 1:1 (#787/#794/#797).
pub const MM_MATCHUP_TVT: usize = 114;
pub const MM_MATCHUP_TVP: usize = 115;
pub const MM_MATCHUP_TVZ: usize = 116;
pub const MM_MATCHUP_PVT: usize = 117;
pub const MM_MATCHUP_PVP: usize = 118;
pub const MM_MATCHUP_PVZ: usize = 119;
pub const MM_MATCHUP_ZVT: usize = 120;
pub const MM_MATCHUP_ZVP: usize = 121;
pub const MM_MATCHUP_ZVZ: usize = 122;

// W34/W35 v10 appended feature slot indices (`123..131`, kept M5 = M-A + M-C, dropping M-B)
// matching `w34_v10_v7_ablation.py::MACRO_ARM_SPECS["M5_kept_MA_MC"]` 1:1 (#817/#819).
pub const MM_OWN_ARMY_VAL_LOST_60S: usize = 123;
pub const MM_OWN_WORKERS_LOST_60S: usize = 124;
pub const MM_NET_ARMY_TRADE_60S: usize = 125;
pub const MM_DELTA_OWN_ARMY_VAL_60S: usize = 126;
pub const MM_ATTACK_OUTCOME_PROXY_60S: usize = 127;
pub const MM_OWN_RAX_REACTOR_FRAC: usize = 128;
pub const MM_OWN_RAX_TECHLAB_FRAC: usize = 129;
pub const MM_OWN_RAX_REACTOR_SHARE: usize = 130;
pub const MM_OWN_FAC_SP_REACTOR_SHARE: usize = 131;

/// Canonical 9-way matchup index (`0..8`: TvT, TvP, TvZ, PvT, PvP, PvZ, ZvT, ZvP, ZvZ),
/// or `None` when the opponent is unrevealed Random.
#[inline]
pub const fn canonical_matchup_index(
    own_race: WorkerRace,
    enemy_race: Option<Sc2Race>,
) -> Option<usize> {
    let own_tpz = match own_race {
        WorkerRace::Terran => 0,
        WorkerRace::Protoss => 1,
        WorkerRace::Zerg => 2,
    };
    let enemy_tpz = match enemy_race {
        Some(Sc2Race::Terran) => 0,
        Some(Sc2Race::Protoss) => 1,
        Some(Sc2Race::Zerg) => 2,
        Some(Sc2Race::Random) | None => return None,
    };
    Some(own_tpz * 3 + enemy_tpz)
}

/// Decode canonical 9-way matchup index (`0..8`) from a 9-element one-hot slice
/// (`argmax > 0.5`), returning `None` when all zeros (unrevealed Random opponent).
#[inline]
pub fn matchup_index_from_onehot(slice: &[f32]) -> Option<usize> {
    if slice.len() < NUM_MATCHUPS {
        return None;
    }
    let mut best_idx = 0usize;
    let mut best_val = f32::NEG_INFINITY;
    for (i, &v) in slice.iter().take(NUM_MATCHUPS).enumerate() {
        if v.is_finite() && v > best_val {
            best_val = v;
            best_idx = i;
        }
    }
    (best_val > 0.5).then_some(best_idx)
}

const FRONT_ENEMY_WINDOW_RADIUS: f32 = 28.0;
const CREEP_REACH_CORRIDOR_STEPS: usize = 16;
const CREEP_REACH_LATERAL_OFFSETS: [f32; 3] = [-12.0, 0.0, 12.0];
const CREEP_CLIFF_MAX_CLIMB_U8: u8 = 8;

pub const MACRO_FEATURE_NAMES_V5: [&str; MACRO_META_V5_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
];

pub const MACRO_FEATURE_NAMES_V6: [&str; MACRO_META_V6_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
];

pub const MACRO_FEATURE_NAMES_V7: [&str; MACRO_META_V7_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
    "own_zerg_queens_norm",
    "own_total_halls_norm",
    "obs_enemy_workers_killed_60s",
    "obs_enemy_bases_killed_60s",
    "obs_enemy_army_val_killed_60s",
    "prev_posture_one_base",
    "prev_posture_two_base_timing",
    "prev_posture_macro_3base",
    "prev_posture_tech_harass",
    "prev_posture_defensive",
    "time_in_posture_norm",
];

pub const MACRO_FEATURE_NAMES_V8: [&str; MACRO_META_V8_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
    "own_zerg_queens_norm",
    "own_total_halls_norm",
    "obs_enemy_workers_killed_60s",
    "obs_enemy_bases_killed_60s",
    "obs_enemy_army_val_killed_60s",
    "prev_posture_one_base",
    "prev_posture_two_base_timing",
    "prev_posture_macro_3base",
    "prev_posture_tech_harass",
    "prev_posture_defensive",
    "time_in_posture_norm",
    "front_on_own_creep_flag",
    "front_on_enemy_creep_flag",
    "own_creep_forward_reach_norm",
    "seen_enemy_creep_reach_norm",
    "front_high_ground_adv",
];

pub const MACRO_FEATURE_NAMES_V9: [&str; MACRO_META_V9_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
    "own_zerg_queens_norm",
    "own_total_halls_norm",
    "obs_enemy_workers_killed_60s",
    "obs_enemy_bases_killed_60s",
    "obs_enemy_army_val_killed_60s",
    "prev_posture_one_base",
    "prev_posture_two_base_timing",
    "prev_posture_macro_3base",
    "prev_posture_tech_harass",
    "prev_posture_defensive",
    "time_in_posture_norm",
    "front_on_own_creep_flag",
    "front_on_enemy_creep_flag",
    "own_creep_forward_reach_norm",
    "seen_enemy_creep_reach_norm",
    "front_high_ground_adv",
    "matchup_tvt",
    "matchup_tvp",
    "matchup_tvz",
    "matchup_pvt",
    "matchup_pvp",
    "matchup_pvz",
    "matchup_zvt",
    "matchup_zvp",
    "matchup_zvz",
];

pub const MACRO_FEATURE_NAMES_V10: [&str; MACRO_META_V10_FEAT_DIM] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    "log_tick",
    "bases_ready",
    "bases_pending",
    "workers",
    "minerals_k",
    "gas_k",
    "supply_used_frac",
    "supply_free_frac",
    "income_rate_m",
    "income_rate_g",
    "prod_sites_total",
    "tech_tier",
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    "seen_enemy_bases",
    "seen_enemy_army_val_k",
    "seen_enemy_workers",
    "seen_air_val_k",
    "seen_cloak_burrow_flag",
    "seen_static_def_val_k",
    "enemy_closest_dist_to_home",
    "time_since_last_scout_norm",
    "seen_nat_by_3m_flag",
    "seen_third_by_6m_flag",
    "seen_tech_tier_1",
    "seen_tech_tier_2",
    "seen_tech_tier_3",
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
    "own_bio_rax_frac",
    "own_mech_fac_frac",
    "own_starport_frac",
    "own_stargate_commit",
    "own_robo_commit",
    "own_twilight_commit",
    "own_roach_commit",
    "own_ling_bane_commit",
    "own_hydra_lurker_commit",
    "own_spire_commit",
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
    "own_zerg_queens_norm",
    "own_total_halls_norm",
    "obs_enemy_workers_killed_60s",
    "obs_enemy_bases_killed_60s",
    "obs_enemy_army_val_killed_60s",
    "prev_posture_one_base",
    "prev_posture_two_base_timing",
    "prev_posture_macro_3base",
    "prev_posture_tech_harass",
    "prev_posture_defensive",
    "time_in_posture_norm",
    "front_on_own_creep_flag",
    "front_on_enemy_creep_flag",
    "own_creep_forward_reach_norm",
    "seen_enemy_creep_reach_norm",
    "front_high_ground_adv",
    "matchup_tvt",
    "matchup_tvp",
    "matchup_tvz",
    "matchup_pvt",
    "matchup_pvp",
    "matchup_pvz",
    "matchup_zvt",
    "matchup_zvp",
    "matchup_zvz",
    "own_army_val_lost_60s",
    "own_workers_lost_60s",
    "net_army_trade_60s",
    "delta_own_army_val_60s",
    "attack_outcome_proxy_60s",
    "own_rax_reactor_frac",
    "own_rax_techlab_frac",
    "own_rax_reactor_share",
    "own_fac_sp_reactor_share",
];

pub const ECO_TARGET_NAMES_V10: [&str; NUM_ECO_TARGETS_V10] = [
    "target_active_mining_bases_norm",
    "target_workers_norm",
    "target_active_gas_geysers_norm",
    "target_orbitals_plus_pf_norm",
    "target_prod_sites_norm",
    "target_zerg_hatcheries_norm",
    "target_zerg_queens_norm",
    "target_terran_rax_reactor_share",
    "target_terran_fac_sp_reactor_share",
];

/// Map a game tick into the 4 canonical W21 phase calibration buckets
/// (`0-5m`, `5-10m`, `10-15m`, `15m+`).
#[inline]
pub const fn phase_bucket_from_tick(tick: i64) -> usize {
    if tick < 6720 {
        0
    } else if tick < 13440 {
        1
    } else if tick < 20160 {
        2
    } else {
        3
    }
}

/// Map `log_tick` (`log1p(tick / 1344.0) / 3.0`) to phase bucket `0..3`,
/// matching `train_pro_macro_meta.py` and `train_pro_ops_pointer.py` 1:1.
pub fn phase_bucket_from_log_tick(log_tick: f32) -> usize {
    if !log_tick.is_finite() || log_tick <= 0.0 {
        return 0;
    }
    if log_tick >= 2.0 {
        return NUM_PHASE_BUCKETS - 1;
    }
    let tick_est = (1344.0_f64 * (3.0_f64 * f64::from(log_tick)).exp_m1()).round() as i64;
    phase_bucket_from_tick(tick_est)
}

/// Phase-normalized enemy-main staleness shared by `MacroMeta v5` (slot 89) and `OpsPointer v3`
/// (`GF_PHASE_NORM_MAIN_STALENESS`): `(1.0 - enemy_main_freshness) * min(1.0, tick / 4032.0)`.
pub fn phase_norm_main_staleness(enemy_main_freshness: f32, tick: u32) -> f32 {
    let fresh = if enemy_main_freshness.is_finite() {
        enemy_main_freshness.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let phase = ((tick.min(4032) as f32) / 4032.0).clamp(0.0, 1.0);
    ((1.0 - fresh) * phase).clamp(0.0, 1.0)
}

// Endgame continuous eco-target regression indices (W11 v4 4-way + W27 v7 7-way + W35 v10 9-way, clamped [0, 2])
pub const ECO_ACTIVE_BASES: usize = 0;
pub const ECO_WORKERS: usize = 1;
pub const ECO_ACTIVE_GAS: usize = 2;
pub const ECO_OC_PF: usize = 3;
pub const ECO_PROD_SITES: usize = 4;
pub const ECO_ZERG_HATCHERIES: usize = 5;
pub const ECO_ZERG_QUEENS: usize = 6;
pub const ECO_TERRAN_RAX_REACTOR_SHARE: usize = 7;
pub const ECO_TERRAN_FAC_SP_REACTOR_SHARE: usize = 8;

// Intent indices matching pro_macro_extract.py / macro_meta_v1.json `intent_names`.
pub const INTENT_EXPAND: usize = 0;
pub const INTENT_ARMY_DEF: usize = 1;
pub const INTENT_TECH_UPG: usize = 2;
pub const INTENT_DETECT: usize = 3;
pub const INTENT_ANTI_AIR: usize = 4;
pub const INTENT_TIMING_PUSH: usize = 5;
pub const INTENT_RUSH_TRANSITION: usize = 6;

const LN_EPS: f32 = 1e-5;
const CLOAK_BURROW_ALERT_THRESH: f32 = 0.55;
const AIR_TECH_ALERT_THRESH: f32 = 0.65;
const HORIZON_30S_LOOPS: u32 = 672;
const HORIZON_60S_LOOPS: u32 = 1344;
const POSTURE_LAG_LOOPS: u32 = 336; // 15.0s autoregressive self-posture lag (W27 v7)
const POSTURE_DWELL_SCALE_LOOPS: f32 = 4032.0; // 180.0s dwell scale (W27 v7)
const MOBILE_MEMORY_LOOPS: u32 = 672;
const NAT_ABSENT_MIN_TICK: u32 = 3696; // 2:45
const NAT_PRESENT_MAX_TICK: u32 = 5376; // 4:00
const NAT_OUTSIDE_MAIN_DIST: f32 = 10.0;
const NAT_SCOUT_FALLBACK_RADIUS: f32 = 34.0;
const FOG_SIGHT_RADIUS: f32 = 11.5;

#[derive(Clone, Debug, Deserialize)]
struct LinearLayer {
    w: Vec<Vec<f32>>,
    b: Vec<f32>,
}

impl LinearLayer {
    fn apply(&self, x: &[f32]) -> Vec<f32> {
        self.w
            .iter()
            .zip(&self.b)
            .map(|(row, &bias)| row.iter().zip(x).fold(bias, |acc, (&w, &v)| acc + w * v))
            .collect()
    }
}

#[derive(Clone, Debug, Deserialize)]
struct LayerNormParams {
    w: Vec<f32>,
    b: Vec<f32>,
}

impl LayerNormParams {
    fn apply_in_place(&self, x: &mut [f32], eps: f32) {
        let n = x.len() as f32;
        if n <= 0.0 {
            return;
        }
        let mean = x.iter().copied().sum::<f32>() / n;
        let var = x
            .iter()
            .map(|&v| {
                let d = v - mean;
                d * d
            })
            .sum::<f32>()
            / n;
        let inv_std = 1.0 / (var + eps).sqrt();
        for ((v, &g), &b) in x.iter_mut().zip(&self.w).zip(&self.b) {
            *v = (*v - mean) * inv_std * g + b;
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct MacroMetaDims {
    pub d: usize,
    pub loop_mid_dim: usize,
    pub max_loops: usize,
    pub pol_h: usize,
    #[serde(default)]
    pub strat_h: Option<usize>,
    pub crit_h: usize,
    #[serde(default)]
    pub num_research: Option<usize>,
    #[serde(default)]
    pub num_comp: Option<usize>,
    #[serde(default)]
    pub num_intel: Option<usize>,
    #[serde(default)]
    pub num_eco_targets: Option<usize>,
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct AdaptiveExitConfig {
    pub kl_thresh: f32,
    pub min_loops: usize,
    #[serde(default)]
    pub fixedpt_eps: f32,
}

#[derive(Clone, Debug, Deserialize)]
pub struct NormParams {
    pub mean: Vec<f32>,
    pub inv_std: Vec<f32>,
}

#[derive(Clone, Debug, Deserialize)]
struct MacroMetaWeights {
    pre_fc: LinearLayer,
    pre_ln: LayerNormParams,
    core_ln: LayerNormParams,
    core_fc1: LinearLayer,
    core_fc2: LinearLayer,
    #[serde(default)]
    step_emb: Option<Vec<Vec<f32>>>,
    posture_head: LinearLayer,
    threat_head: LinearLayer,
    policy_fc: LinearLayer,
    policy_ln: LayerNormParams,
    intent_head: LinearLayer,
    #[serde(default)]
    strat_fc: Option<LinearLayer>,
    #[serde(default)]
    strat_ln: Option<LayerNormParams>,
    #[serde(default)]
    research_head: Option<LinearLayer>,
    #[serde(default)]
    comp_head: Option<LinearLayer>,
    #[serde(default)]
    endgame_head: Option<LinearLayer>,
    #[serde(default)]
    intel_head: Option<LinearLayer>,
    #[serde(default)]
    eco_head: Option<LinearLayer>,
    critic_fc: LinearLayer,
    critic_ln: LayerNormParams,
    q_head: LinearLayer,
    v_head: LinearLayer,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct MacroMetaCalibration {
    pub posture_temp: f32,
    pub threat_temps: [f32; NUM_THREATS],
    pub intent_temp: f32,
    #[serde(default)]
    pub research_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub comp_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub endgame_temps: Option<[f32; NUM_ENDGAME]>,
    #[serde(default)]
    pub intel_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub phase_posture_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub phase_intent_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub phase_threat_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_research_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_research_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_comp_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_comp_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_endgame_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_endgame_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_intel_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_intel_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub comp_base_rates: Option<Vec<f32>>,
    #[serde(default)]
    pub comp_calibrated_thresholds: Option<Vec<f32>>,
    #[serde(default)]
    pub threat_base_rates: Option<Vec<f32>>,
    #[serde(default)]
    pub matchup_posture_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub matchup_intent_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub matchup_threat_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_research_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_research_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_comp_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_comp_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_endgame_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_endgame_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_intel_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_intel_biases: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_comp_base_rates: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_comp_calibrated_thresholds: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_threat_base_rates: Option<Vec<Vec<f32>>>,
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct MacroMetaQRerank {
    pub beta: f32,
    pub min_pro_prob: f32,
    pub q_clip: f32,
}

#[derive(Clone, Debug, Deserialize)]
pub struct MacroMetaBundle {
    pub schema: u32,
    pub name: String,
    pub step_loops: u32,
    pub feature_dim: usize,
    #[serde(default)]
    pub feature_names: Vec<String>,
    #[serde(default)]
    pub posture_names: Vec<String>,
    #[serde(default)]
    pub threat_names: Vec<String>,
    #[serde(default)]
    pub intent_names: Vec<String>,
    #[serde(default)]
    pub intel_names: Vec<String>,
    #[serde(default)]
    pub eco_target_names: Vec<String>,
    #[serde(default)]
    pub matchup_names: Vec<String>,
    pub dims: MacroMetaDims,
    pub adaptive_exit: AdaptiveExitConfig,
    pub norm: NormParams,
    weights: MacroMetaWeights,
    pub calibration: MacroMetaCalibration,
    pub q_rerank: MacroMetaQRerank,
}

#[derive(Clone, Debug)]
pub struct MacroMetaOutput {
    pub loops_used: usize,
    pub posture_logits: [f32; NUM_POSTURES],
    pub threat_logits: [f32; NUM_THREATS],
    pub intent_logits: [f32; NUM_INTENTS],
    pub posture_probs: [f32; NUM_POSTURES],
    pub threat_probs: [f32; NUM_THREATS],
    pub intent_probs: [f32; NUM_INTENTS],
    pub q_values: [f32; NUM_INTENTS],
    pub v_value: f32,
    pub reranked_intent_probs: [f32; NUM_INTENTS],
    pub research_logits: Option<Vec<f32>>,
    pub research_probs: Option<Vec<f32>>,
    pub comp_logits: Option<Vec<f32>>,
    pub comp_probs: Option<Vec<f32>>,
    pub endgame_logits: Option<[f32; NUM_ENDGAME]>,
    pub endgame_probs: Option<[f32; NUM_ENDGAME]>,
    pub intel_logits: Option<Vec<f32>>,
    pub intel_probs: Option<Vec<f32>>,
    pub eco_targets: Option<Vec<f32>>,
}

impl MacroMetaBundle {
    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let bundle: Self =
            serde_json::from_str(raw).map_err(|e| format!("invalid macro_meta JSON: {e}"))?;
        bundle.validate()?;
        Ok(bundle)
    }

    pub fn from_file(path: &Path) -> Result<(Self, String), String> {
        let bytes = fs::read(path)
            .map_err(|e| format!("failed to read macro_meta {}: {e}", path.display()))?;
        let text = String::from_utf8(bytes.clone())
            .map_err(|e| format!("macro_meta {} not UTF-8: {e}", path.display()))?;
        let bundle = Self::from_json_str(&text)?;
        Ok((bundle, sha256_hex(&bytes)))
    }

    pub fn validate(&self) -> Result<(), String> {
        let valid_header = (self.schema == MACRO_META_SCHEMA && self.name == MACRO_META_NAME)
            || (self.schema == MACRO_META_SCHEMA_V3 && self.name == MACRO_META_NAME_V3)
            || (self.schema == MACRO_META_SCHEMA_V4 && self.name == MACRO_META_NAME_V4)
            || (self.schema == MACRO_META_SCHEMA_V5 && self.name == MACRO_META_NAME_V5)
            || (self.schema == MACRO_META_SCHEMA_V6 && self.name == MACRO_META_NAME_V6)
            || (self.schema == MACRO_META_SCHEMA_V7 && self.name == MACRO_META_NAME_V7)
            || (self.schema == MACRO_META_SCHEMA_V8 && self.name == MACRO_META_NAME_V8)
            || (self.schema == MACRO_META_SCHEMA_V9 && self.name == MACRO_META_NAME_V9)
            || (self.schema == MACRO_META_SCHEMA_V10 && self.name == MACRO_META_NAME_V10);
        if !valid_header {
            return Err(format!(
                "unsupported macro_meta schema={} name={}",
                self.schema, self.name
            ));
        }
        let fdim = self.feature_dim;
        if fdim == 0 || fdim > MACRO_META_V10_FEAT_DIM {
            return Err(format!("unsupported macro_meta feature_dim={fdim}"));
        }
        if self.schema == MACRO_META_SCHEMA_V6 && fdim != MACRO_META_V6_FEAT_DIM {
            return Err(format!(
                "macro_meta v6 requires feature_dim={MACRO_META_V6_FEAT_DIM}, got {fdim}"
            ));
        }
        if self.schema == MACRO_META_SCHEMA_V7 && fdim != MACRO_META_V7_FEAT_DIM {
            return Err(format!(
                "macro_meta v7 requires feature_dim={MACRO_META_V7_FEAT_DIM}, got {fdim}"
            ));
        }
        if self.schema == MACRO_META_SCHEMA_V8 && fdim != MACRO_META_V8_FEAT_DIM {
            return Err(format!(
                "macro_meta v8 requires feature_dim={MACRO_META_V8_FEAT_DIM}, got {fdim}"
            ));
        }
        if self.schema == MACRO_META_SCHEMA_V9 && fdim != MACRO_META_V9_FEAT_DIM {
            return Err(format!(
                "macro_meta v9 requires feature_dim={MACRO_META_V9_FEAT_DIM}, got {fdim}"
            ));
        }
        if self.schema == MACRO_META_SCHEMA_V10 && fdim != MACRO_META_V10_FEAT_DIM {
            return Err(format!(
                "macro_meta v10 requires feature_dim={MACRO_META_V10_FEAT_DIM}, got {fdim}"
            ));
        }
        if self.norm.mean.len() != fdim || self.norm.inv_std.len() != fdim {
            return Err("macro_meta norm length mismatch".into());
        }
        let d = self.dims.d;
        let m = self.dims.loop_mid_dim;
        let ph = self.dims.pol_h;
        let ch = self.dims.crit_h;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        if d == 0 || m == 0 || ph == 0 || ch == 0 || self.dims.max_loops == 0 {
            return Err("macro_meta dims must be positive".into());
        }
        let w = &self.weights;
        let ok_lin = |l: &LinearLayer, out: usize, inp: usize| {
            l.w.len() == out && l.b.len() == out && l.w.iter().all(|r| r.len() == inp)
        };
        let ok_ln = |l: &LayerNormParams, dim: usize| l.w.len() == dim && l.b.len() == dim;
        if !ok_lin(&w.pre_fc, d, fdim)
            || !ok_ln(&w.pre_ln, d)
            || !ok_ln(&w.core_ln, d)
            || !ok_lin(&w.core_fc1, m, d)
            || !ok_lin(&w.core_fc2, d, m)
            || !ok_lin(&w.posture_head, NUM_POSTURES, d)
            || !ok_lin(&w.threat_head, NUM_THREATS, d)
            || !ok_lin(&w.policy_fc, ph, z_dim)
            || !ok_ln(&w.policy_ln, ph)
            || !ok_lin(&w.intent_head, NUM_INTENTS, ph)
            || !ok_lin(&w.critic_fc, ch, z_dim)
            || !ok_ln(&w.critic_ln, ch)
            || !ok_lin(&w.q_head, NUM_INTENTS, ch)
            || !ok_lin(&w.v_head, 1, ch)
        {
            return Err("macro_meta weight matrix shape mismatch".into());
        }
        if let Some(se) = &w.step_emb
            && (se.len() < self.dims.max_loops || se.iter().any(|r| r.len() != d))
        {
            return Err("macro_meta step_emb shape mismatch".into());
        }
        if matches!(
            self.schema,
            MACRO_META_SCHEMA_V3
                | MACRO_META_SCHEMA_V4
                | MACRO_META_SCHEMA_V5
                | MACRO_META_SCHEMA_V6
                | MACRO_META_SCHEMA_V7
                | MACRO_META_SCHEMA_V8
                | MACRO_META_SCHEMA_V9
                | MACRO_META_SCHEMA_V10
        ) {
            let sh = self
                .dims
                .strat_h
                .ok_or_else(|| "macro_meta v3..v7 missing dims.strat_h".to_owned())?;
            let num_research =
                self.dims
                    .num_research
                    .unwrap_or(if self.schema >= MACRO_META_SCHEMA_V5 {
                        NUM_RESEARCH_V5
                    } else {
                        NUM_RESEARCH
                    });
            let num_comp = self
                .dims
                .num_comp
                .unwrap_or(if self.schema >= MACRO_META_SCHEMA_V5 {
                    NUM_COMP_V5
                } else if self.schema == MACRO_META_SCHEMA_V4 {
                    NUM_COMP_V4
                } else {
                    NUM_COMP
                });
            let (Some(sfc), Some(sln), Some(rh), Some(chd), Some(eh)) = (
                &w.strat_fc,
                &w.strat_ln,
                &w.research_head,
                &w.comp_head,
                &w.endgame_head,
            ) else {
                return Err(
                    "macro_meta v3/v4/v5/v6 missing strat_fc/strat_ln/research/comp/endgame weights"
                        .into(),
                );
            };
            if sh == 0
                || num_research == 0
                || num_research > NUM_RESEARCH_V5
                || num_comp == 0
                || num_comp > NUM_COMP_V5
                || !ok_lin(sfc, sh, z_dim)
                || !ok_ln(sln, sh)
                || !ok_lin(rh, num_research, sh)
                || !ok_lin(chd, num_comp, sh)
                || !ok_lin(eh, NUM_ENDGAME, sh)
            {
                return Err("macro_meta v3/v4/v5/v6 strategic head shape mismatch".into());
            }
            if let Some(rt) = &self.calibration.research_temps
                && rt.len() != num_research
            {
                return Err("macro_meta research_temps length mismatch".into());
            }
            if let Some(ct) = &self.calibration.comp_temps
                && ct.len() != num_comp
            {
                return Err("macro_meta comp_temps length mismatch".into());
            }
            if matches!(
                self.schema,
                MACRO_META_SCHEMA_V4
                    | MACRO_META_SCHEMA_V5
                    | MACRO_META_SCHEMA_V6
                    | MACRO_META_SCHEMA_V7
                    | MACRO_META_SCHEMA_V8
                    | MACRO_META_SCHEMA_V9
                    | MACRO_META_SCHEMA_V10
            ) {
                let num_intel =
                    self.dims
                        .num_intel
                        .unwrap_or(if self.schema >= MACRO_META_SCHEMA_V5 {
                            NUM_INTEL_V5
                        } else {
                            NUM_INTEL
                        });
                let expected_num_eco = if self.schema >= MACRO_META_SCHEMA_V10 {
                    NUM_ECO_TARGETS_V10
                } else if self.schema >= MACRO_META_SCHEMA_V7 {
                    NUM_ECO_TARGETS_V7
                } else {
                    NUM_ECO_TARGETS
                };
                let num_eco = self.dims.num_eco_targets.unwrap_or(expected_num_eco);
                let (Some(ih), Some(ech)) = (&w.intel_head, &w.eco_head) else {
                    return Err("macro_meta v4..v7 missing intel_head/eco_head weights".into());
                };
                if num_intel == 0
                    || num_intel > NUM_INTEL_V5
                    || num_eco != expected_num_eco
                    || !ok_lin(ih, num_intel, sh)
                    || !ok_lin(ech, expected_num_eco, sh)
                {
                    return Err("macro_meta v4..v7 intel/eco head shape mismatch".into());
                }
                if let Some(it) = &self.calibration.intel_temps
                    && it.len() != num_intel
                {
                    return Err("macro_meta v4..v7 intel_temps length mismatch".into());
                }
                if self.schema >= MACRO_META_SCHEMA_V6 {
                    let cal = &self.calibration;
                    let ok_pos_1d = |opt: &Option<Vec<f32>>, n: usize| {
                        opt.as_ref().is_some_and(|v| {
                            v.len() == n && v.iter().all(|&t| t.is_finite() && t > 0.0)
                        })
                    };
                    let ok_pos_2d = |opt: &Option<Vec<Vec<f32>>>, cols: usize| {
                        opt.as_ref().is_some_and(|m| {
                            m.len() == NUM_PHASE_BUCKETS
                                && m.iter().all(|r| {
                                    r.len() == cols && r.iter().all(|&t| t.is_finite() && t > 0.0)
                                })
                        })
                    };
                    let ok_fin_2d = |opt: &Option<Vec<Vec<f32>>>, cols: usize| {
                        opt.as_ref().is_some_and(|m| {
                            m.len() == NUM_PHASE_BUCKETS
                                && m.iter()
                                    .all(|r| r.len() == cols && r.iter().all(|&b| b.is_finite()))
                        })
                    };
                    let ok_unit_1d = |opt: &Option<Vec<f32>>, n: usize| {
                        opt.as_ref().is_some_and(|v| {
                            v.len() == n
                                && v.iter().all(|&x| x.is_finite() && (0.0..=1.0).contains(&x))
                        })
                    };
                    if !ok_pos_1d(&cal.phase_posture_temps, NUM_PHASE_BUCKETS)
                        || !ok_pos_1d(&cal.phase_intent_temps, NUM_PHASE_BUCKETS)
                        || !ok_pos_2d(&cal.phase_threat_temps, NUM_THREATS)
                        || !ok_pos_2d(&cal.phase_research_temps, num_research)
                        || !ok_fin_2d(&cal.phase_research_biases, num_research)
                        || !ok_pos_2d(&cal.phase_comp_temps, num_comp)
                        || !ok_fin_2d(&cal.phase_comp_biases, num_comp)
                        || !ok_pos_2d(&cal.phase_endgame_temps, NUM_ENDGAME)
                        || !ok_fin_2d(&cal.phase_endgame_biases, NUM_ENDGAME)
                        || !ok_pos_2d(&cal.phase_intel_temps, num_intel)
                        || !ok_fin_2d(&cal.phase_intel_biases, num_intel)
                        || !ok_unit_1d(&cal.comp_base_rates, num_comp)
                        || !ok_unit_1d(&cal.comp_calibrated_thresholds, num_comp)
                        || !ok_unit_1d(&cal.threat_base_rates, NUM_THREATS)
                    {
                        return Err(
                            "macro_meta v6 phase calibration or base-rate metadata invalid".into(),
                        );
                    }
                }
                if self.schema >= MACRO_META_SCHEMA_V9 {
                    let cal = &self.calibration;
                    let ok_mu_pos_1d = |opt: &Option<Vec<f32>>| {
                        opt.as_ref().is_some_and(|v| {
                            v.len() == NUM_MATCHUPS && v.iter().all(|&t| t.is_finite() && t > 0.0)
                        })
                    };
                    let ok_mu_pos_2d = |opt: &Option<Vec<Vec<f32>>>, cols: usize| {
                        opt.as_ref().is_some_and(|m| {
                            m.len() == NUM_MATCHUPS
                                && m.iter().all(|r| {
                                    r.len() == cols && r.iter().all(|&t| t.is_finite() && t > 0.0)
                                })
                        })
                    };
                    let ok_mu_fin_2d = |opt: &Option<Vec<Vec<f32>>>, cols: usize| {
                        opt.as_ref().is_some_and(|m| {
                            m.len() == NUM_MATCHUPS
                                && m.iter()
                                    .all(|r| r.len() == cols && r.iter().all(|&b| b.is_finite()))
                        })
                    };
                    let ok_mu_unit_2d = |opt: &Option<Vec<Vec<f32>>>, cols: usize| {
                        opt.as_ref().is_some_and(|m| {
                            m.len() == NUM_MATCHUPS
                                && m.iter().all(|r| {
                                    r.len() == cols
                                        && r.iter()
                                            .all(|&x| x.is_finite() && (0.0..=1.0).contains(&x))
                                })
                        })
                    };
                    if !ok_mu_pos_1d(&cal.matchup_posture_temps)
                        || !ok_mu_pos_1d(&cal.matchup_intent_temps)
                        || !ok_mu_pos_2d(&cal.matchup_threat_temps, NUM_THREATS)
                        || !ok_mu_pos_2d(&cal.matchup_research_temps, num_research)
                        || !ok_mu_fin_2d(&cal.matchup_research_biases, num_research)
                        || !ok_mu_pos_2d(&cal.matchup_comp_temps, num_comp)
                        || !ok_mu_fin_2d(&cal.matchup_comp_biases, num_comp)
                        || !ok_mu_pos_2d(&cal.matchup_endgame_temps, NUM_ENDGAME)
                        || !ok_mu_fin_2d(&cal.matchup_endgame_biases, NUM_ENDGAME)
                        || !ok_mu_pos_2d(&cal.matchup_intel_temps, num_intel)
                        || !ok_mu_fin_2d(&cal.matchup_intel_biases, num_intel)
                        || !ok_mu_unit_2d(&cal.matchup_comp_base_rates, num_comp)
                        || !ok_mu_unit_2d(&cal.matchup_comp_calibrated_thresholds, num_comp)
                        || !ok_mu_unit_2d(&cal.matchup_threat_base_rates, NUM_THREATS)
                    {
                        return Err(
                            "macro_meta v9 matchup calibration or base-rate metadata invalid"
                                .into(),
                        );
                    }
                }
            }
        }
        Ok(())
    }

    /// Exact pure-Rust forward pass matching Contract B (`v1`, 48-dim).
    pub fn forward(&self, x: &[f32; MACRO_META_FEAT_DIM], adaptive: bool) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass matching W21 (`v6`, 98-dim; backward-compatible with `v1..v5`).
    pub fn forward_v6(&self, x: &[f32; MACRO_META_V6_FEAT_DIM], adaptive: bool) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass matching W27 (`v7`, 109-dim, 7 eco targets; backward-compatible with `v1..v6`).
    pub fn forward_v7(&self, x: &[f32; MACRO_META_V7_FEAT_DIM], adaptive: bool) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass matching W29 (`v8`, 114-dim, 7 eco targets; backward-compatible with `v1..v7`).
    pub fn forward_v8(&self, x: &[f32; MACRO_META_V8_FEAT_DIM], adaptive: bool) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass matching W32/W33 (`v9`, 123-dim with canonical 9-way matchup
    /// one-hot & factorized phase -> matchup calibration; backward-compatible with `v1..v8`).
    pub fn forward_v9(&self, x: &[f32; MACRO_META_V9_FEAT_DIM], adaptive: bool) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass matching W34/W35 (`v10`, 132-dim M-A + M-C, 9 eco targets
    /// including Terran Reactor share targets; backward-compatible with `v1..v9`).
    pub fn forward_v10(
        &self,
        x: &[f32; MACRO_META_V10_FEAT_DIM],
        adaptive: bool,
    ) -> MacroMetaOutput {
        self.forward_slice(x, adaptive)
    }

    /// Exact pure-Rust forward pass supporting both Contract B (`D=48`) and Contract C (`D=56|60`).
    pub fn forward_slice(&self, x: &[f32], adaptive: bool) -> MacroMetaOutput {
        let w = &self.weights;
        let fdim = self.feature_dim;
        let mut x_norm = vec![0.0_f32; fdim];
        for (j, slot) in x_norm.iter_mut().enumerate().take(fdim) {
            let raw = x.get(j).copied().unwrap_or(0.0);
            let v = if raw.is_finite() { raw } else { 0.0 };
            *slot = (v - self.norm.mean[j]) * self.norm.inv_std[j];
        }

        let mut x_inj = w.pre_fc.apply(&x_norm);
        w.pre_ln.apply_in_place(&mut x_inj, LN_EPS);
        for v in &mut x_inj {
            *v = v.max(0.0);
        }
        let mut h = x_inj.clone();
        let mut h_prev = vec![0.0_f32; self.dims.d];
        let mut u = vec![0.0_f32; self.dims.d];
        let mut z = vec![0.0_f32; self.dims.d + NUM_POSTURES + NUM_THREATS];

        let mut post_logits = [0.0_f32; NUM_POSTURES];
        let mut thr_logits = [0.0_f32; NUM_THREATS];
        let mut int_logits = [0.0_f32; NUM_INTENTS];
        let mut prev_int_raw = [0.0_f32; NUM_INTENTS];
        let mut loops_used = self.dims.max_loops;

        for step in 1..=self.dims.max_loops {
            h_prev.copy_from_slice(&h);
            let step_emb_row = w.step_emb.as_ref().map(|emb| &emb[step - 1]);
            for (c, ((dst, &hv), &xv)) in u.iter_mut().zip(&h).zip(&x_inj).enumerate() {
                *dst = hv + xv + step_emb_row.map_or(0.0, |r| r[c]);
            }
            w.core_ln.apply_in_place(&mut u, LN_EPS);
            let mut mid = w.core_fc1.apply(&u);
            for v in &mut mid {
                *v = v.max(0.0);
            }
            let delta = w.core_fc2.apply(&mid);
            for (hv, &dv) in h.iter_mut().zip(&delta) {
                *hv += dv;
            }

            let pl = w.posture_head.apply(&h);
            post_logits.copy_from_slice(&pl);
            let post_raw = softmax_5(&post_logits);

            let tl = w.threat_head.apply(&h);
            thr_logits.copy_from_slice(&tl);
            let thr_raw = [sigmoid(thr_logits[0]), sigmoid(thr_logits[1])];

            let d = self.dims.d;
            z[..d].copy_from_slice(&h);
            z[d..d + NUM_POSTURES].copy_from_slice(&post_raw);
            z[d + NUM_POSTURES..].copy_from_slice(&thr_raw);

            let mut hp = w.policy_fc.apply(&z);
            w.policy_ln.apply_in_place(&mut hp, LN_EPS);
            for v in &mut hp {
                *v = v.max(0.0);
            }
            let il = w.intent_head.apply(&hp);
            int_logits.copy_from_slice(&il);
            let int_raw = softmax_7(&int_logits);

            if adaptive && step >= self.adaptive_exit.min_loops {
                if self.adaptive_exit.fixedpt_eps > 0.0 {
                    let diff_norm = h
                        .iter()
                        .zip(&h_prev)
                        .map(|(&a, &b)| {
                            let df = a - b;
                            df * df
                        })
                        .sum::<f32>()
                        .sqrt();
                    let h_norm = h.iter().map(|&a| a * a).sum::<f32>().sqrt();
                    if diff_norm / (h_norm + 1e-6) < self.adaptive_exit.fixedpt_eps {
                        loops_used = step;
                        break;
                    }
                } else if self.adaptive_exit.kl_thresh > 0.0 {
                    let mut kl = 0.0_f32;
                    for i in 0..NUM_INTENTS {
                        let p = int_raw[i].max(1e-7);
                        let q = prev_int_raw[i].max(1e-7);
                        kl += p * (p.ln() - q.ln());
                    }
                    if kl < self.adaptive_exit.kl_thresh {
                        loops_used = step;
                        break;
                    }
                }
            }
            prev_int_raw = int_raw;
        }

        // Phase bucket from feature col 7 (`log_tick`) for optional W21 v6 phase calibration,
        // and canonical 9-way matchup index (`0..8`) from cols `114..122` for W33 v9 residual
        // matchup calibration (`None` on unrevealed Random opponent or `schema <= 8`).
        let pb = phase_bucket_from_log_tick(x.get(7).copied().unwrap_or(0.0));
        let mu = if self.schema >= MACRO_META_SCHEMA_V9 && x.len() >= MACRO_META_V9_FEAT_DIM {
            matchup_index_from_onehot(&x[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM])
        } else {
            None
        };

        // Optional v3/v4/v5/v6 strategic coda runs ONCE on final belief state z.
        let (
            research_logits,
            research_probs,
            comp_logits,
            comp_probs,
            endgame_logits,
            endgame_probs,
            intel_logits,
            intel_probs,
            eco_targets,
        ) = if let (Some(sfc), Some(sln), Some(rh), Some(chd), Some(eh)) = (
            &w.strat_fc,
            &w.strat_ln,
            &w.research_head,
            &w.comp_head,
            &w.endgame_head,
        ) {
            let mut hs = sfc.apply(&z);
            sln.apply_in_place(&mut hs, LN_EPS);
            for v in &mut hs {
                *v = v.max(0.0);
            }
            let rl_v = rh.apply(&hs);
            let cl_v = chd.apply(&hs);
            let el_v = eh.apply(&hs);
            let mut rp = Vec::with_capacity(rl_v.len());
            for (i, &logit) in rl_v.iter().enumerate() {
                let (t, bias) = if let Some(pt) = &self.calibration.phase_research_temps {
                    let temp = pt
                        .get(pb)
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(1.0)
                        .max(1e-4);
                    let b = self
                        .calibration
                        .phase_research_biases
                        .as_ref()
                        .and_then(|m| m.get(pb))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    (temp, b)
                } else {
                    let temp = self
                        .calibration
                        .research_temps
                        .as_ref()
                        .and_then(|v| v.get(i).copied())
                        .unwrap_or(1.0)
                        .max(1e-4);
                    (temp, 0.0)
                };
                let mut z_val = logit / t + bias;
                if let Some(m) = mu
                    && let Some(mt) = self
                        .calibration
                        .matchup_research_temps
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                {
                    let mb = self
                        .calibration
                        .matchup_research_biases
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    z_val = z_val / mt.max(1e-4) + mb;
                }
                rp.push(sigmoid(z_val));
            }
            let n_comp = cl_v.len();
            let mut cp = Vec::with_capacity(n_comp);
            for (i, &logit) in cl_v.iter().enumerate() {
                let (t, bias) = if let Some(pt) = &self.calibration.phase_comp_temps {
                    let temp = pt
                        .get(pb)
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(1.0)
                        .max(1e-4);
                    let b = self
                        .calibration
                        .phase_comp_biases
                        .as_ref()
                        .and_then(|m| m.get(pb))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    (temp, b)
                } else {
                    let temp = self
                        .calibration
                        .comp_temps
                        .as_ref()
                        .and_then(|v| v.get(i).copied())
                        .unwrap_or(1.0)
                        .max(1e-4);
                    (temp, 0.0)
                };
                let mut z_val = logit / t + bias;
                if let Some(m) = mu
                    && let Some(mt) = self
                        .calibration
                        .matchup_comp_temps
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                {
                    let mb = self
                        .calibration
                        .matchup_comp_biases
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    z_val = z_val / mt.max(1e-4) + mb;
                }
                cp.push(sigmoid(z_val));
            }
            let mut el = [0.0_f32; NUM_ENDGAME];
            let mut ep = [0.0_f32; NUM_ENDGAME];
            let e_temps = self.calibration.endgame_temps.unwrap_or([1.0; NUM_ENDGAME]);
            for i in 0..NUM_ENDGAME {
                el[i] = el_v[i];
                let (t, bias) = if let Some(pt) = &self.calibration.phase_endgame_temps {
                    let temp = pt
                        .get(pb)
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(1.0)
                        .max(1e-4);
                    let b = self
                        .calibration
                        .phase_endgame_biases
                        .as_ref()
                        .and_then(|m| m.get(pb))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    (temp, b)
                } else {
                    (e_temps[i].max(1e-4), 0.0)
                };
                let mut z_val = el[i] / t + bias;
                if let Some(m) = mu
                    && let Some(mt) = self
                        .calibration
                        .matchup_endgame_temps
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                {
                    let mb = self
                        .calibration
                        .matchup_endgame_biases
                        .as_ref()
                        .and_then(|mat| mat.get(m))
                        .and_then(|r| r.get(i).copied())
                        .unwrap_or(0.0);
                    z_val = z_val / mt.max(1e-4) + mb;
                }
                ep[i] = sigmoid(z_val);
            }
            let (il_opt, ip_opt, eco_opt) =
                if let (Some(ih), Some(ech)) = (&w.intel_head, &w.eco_head) {
                    let il_v = ih.apply(&hs);
                    let eco_v = ech.apply(&hs);
                    let mut ip = Vec::with_capacity(il_v.len());
                    for (i, &logit) in il_v.iter().enumerate() {
                        let (t, bias) = if let Some(pt) = &self.calibration.phase_intel_temps {
                            let temp = pt
                                .get(pb)
                                .and_then(|r| r.get(i).copied())
                                .unwrap_or(1.0)
                                .max(1e-4);
                            let b = self
                                .calibration
                                .phase_intel_biases
                                .as_ref()
                                .and_then(|m| m.get(pb))
                                .and_then(|r| r.get(i).copied())
                                .unwrap_or(0.0);
                            (temp, b)
                        } else {
                            let temp = self
                                .calibration
                                .intel_temps
                                .as_ref()
                                .and_then(|v| v.get(i).copied())
                                .unwrap_or(1.0)
                                .max(1e-4);
                            (temp, 0.0)
                        };
                        let mut z_val = logit / t + bias;
                        if let Some(m) = mu
                            && let Some(mt) = self
                                .calibration
                                .matchup_intel_temps
                                .as_ref()
                                .and_then(|mat| mat.get(m))
                                .and_then(|r| r.get(i).copied())
                        {
                            let mb = self
                                .calibration
                                .matchup_intel_biases
                                .as_ref()
                                .and_then(|mat| mat.get(m))
                                .and_then(|r| r.get(i).copied())
                                .unwrap_or(0.0);
                            z_val = z_val / mt.max(1e-4) + mb;
                        }
                        ip.push(sigmoid(z_val));
                    }
                    let eco: Vec<f32> = eco_v.into_iter().map(|v| v.clamp(0.0, 2.0)).collect();
                    (Some(il_v), Some(ip), Some(eco))
                } else {
                    (None, None, None)
                };
            (
                Some(rl_v),
                Some(rp),
                Some(cl_v),
                Some(cp),
                Some(el),
                Some(ep),
                il_opt,
                ip_opt,
                eco_opt,
            )
        } else {
            (None, None, None, None, None, None, None, None, None)
        };

        // Critic runs once on final belief state z.
        let mut hc = w.critic_fc.apply(&z);
        w.critic_ln.apply_in_place(&mut hc, LN_EPS);
        for v in &mut hc {
            *v = v.max(0.0);
        }
        let q_vec = w.q_head.apply(&hc);
        let mut q_values = [0.0_f32; NUM_INTENTS];
        q_values.copy_from_slice(&q_vec);
        let v_value = w.v_head.apply(&hc)[0];

        // Calibration and Q-reranking once after loop exit.
        let mut post_temp = self
            .calibration
            .phase_posture_temps
            .as_ref()
            .and_then(|v| v.get(pb).copied())
            .unwrap_or(self.calibration.posture_temp);
        if let Some(m) = mu
            && let Some(mt) = self
                .calibration
                .matchup_posture_temps
                .as_ref()
                .and_then(|v| v.get(m).copied())
        {
            post_temp *= mt;
        }
        post_temp = post_temp.max(1e-4);
        let mut post_scaled = [0.0_f32; NUM_POSTURES];
        for i in 0..NUM_POSTURES {
            post_scaled[i] = post_logits[i] / post_temp;
        }
        let posture_probs = softmax_5(&post_scaled);

        let mut thr_t0 = self
            .calibration
            .phase_threat_temps
            .as_ref()
            .and_then(|m| m.get(pb))
            .and_then(|r| r.first().copied())
            .unwrap_or(self.calibration.threat_temps[0]);
        let mut thr_t1 = self
            .calibration
            .phase_threat_temps
            .as_ref()
            .and_then(|m| m.get(pb))
            .and_then(|r| r.get(1).copied())
            .unwrap_or(self.calibration.threat_temps[1]);
        if let Some(m) = mu
            && let Some(row) = self
                .calibration
                .matchup_threat_temps
                .as_ref()
                .and_then(|mat| mat.get(m))
        {
            if let Some(&mt0) = row.first() {
                thr_t0 *= mt0;
            }
            if let Some(&mt1) = row.get(1) {
                thr_t1 *= mt1;
            }
        }
        thr_t0 = thr_t0.max(1e-4);
        thr_t1 = thr_t1.max(1e-4);
        let threat_probs = [
            sigmoid(thr_logits[0] / thr_t0),
            sigmoid(thr_logits[1] / thr_t1),
        ];

        let mut int_temp = self
            .calibration
            .phase_intent_temps
            .as_ref()
            .and_then(|v| v.get(pb).copied())
            .unwrap_or(self.calibration.intent_temp);
        if let Some(m) = mu
            && let Some(mt) = self
                .calibration
                .matchup_intent_temps
                .as_ref()
                .and_then(|v| v.get(m).copied())
        {
            int_temp *= mt;
        }
        int_temp = int_temp.max(1e-4);
        let mut int_logits_cal = [0.0_f32; NUM_INTENTS];
        for i in 0..NUM_INTENTS {
            int_logits_cal[i] = int_logits[i] / int_temp;
        }
        let intent_probs = softmax_7(&int_logits_cal);

        let mut adj = int_logits_cal;
        if self.q_rerank.beta > 0.0 {
            let clip = self.q_rerank.q_clip.max(0.0);
            for i in 0..NUM_INTENTS {
                if intent_probs[i] >= self.q_rerank.min_pro_prob {
                    let adv = (q_values[i] - v_value).clamp(-clip, clip);
                    adj[i] += self.q_rerank.beta * adv;
                }
            }
        }
        let reranked_intent_probs = softmax_7(&adj);

        MacroMetaOutput {
            loops_used,
            posture_logits: post_logits,
            threat_logits: thr_logits,
            intent_logits: int_logits,
            posture_probs,
            threat_probs,
            intent_probs,
            q_values,
            v_value,
            reranked_intent_probs,
            research_logits,
            research_probs,
            comp_logits,
            comp_probs,
            endgame_logits,
            endgame_probs,
            intel_logits,
            intel_probs,
            eco_targets,
        }
    }
}

/// Bounded strategic advice emitted into `macro_plan::Frame` every 5 seconds.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct MacroMetaAdvice {
    pub active: bool,
    pub active_intent: usize,
    pub loops_used: usize,
    pub cloak_or_burrow_prob: f32,
    pub air_tech_prob: f32,
    pub need_mobile_detector: bool,
    pub need_aa: bool,
    pub prefer_army: bool,
    pub tech_priority: bool,
    pub allow_rush_transition: bool,
    pub intent_probs: [f32; NUM_INTENTS],
    pub posture_probs: [f32; NUM_POSTURES],
    pub research_probs: [f32; NUM_RESEARCH_V5],
    pub comp_probs: [f32; NUM_COMP_V5],
    pub endgame_probs: [f32; NUM_ENDGAME],
    pub intel_probs: [f32; NUM_INTEL_V5],
    pub eco_targets: [f32; NUM_ECO_TARGETS_V10],
    pub has_eco_targets: bool,
    pub has_prod_targets: bool,
    pub has_addon_targets: bool,
    pub want_trim_workers: bool,
    pub want_remax_infra: bool,
    pub want_static_anchor: bool,
    pub want_tech_switch: bool,
    pub want_starve_map_split: bool,
}

/// Clamp a `MacroMeta v10` Terran addon share target (`ECO_TERRAN_RAX_REACTOR_SHARE`
/// or `ECO_TERRAN_FAC_SP_REACTOR_SHARE`) strictly into finite `[0.0, 1.0]`, mapping
/// non-finite (`NaN`/`inf`) inputs cleanly to `0.0` (fail-closed).
#[inline]
pub fn clamp_terran_addon_share(raw: f32) -> f32 {
    if raw.is_finite() {
        raw.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

impl MacroMetaAdvice {
    /// Learned `MacroMeta v10` Barracks Reactor share target, clamped strictly to finite `[0.0, 1.0]`.
    #[inline]
    pub fn terran_rax_reactor_share(&self) -> Option<f32> {
        (self.active && self.has_addon_targets)
            .then(|| clamp_terran_addon_share(self.eco_targets[ECO_TERRAN_RAX_REACTOR_SHARE]))
    }

    /// Learned `MacroMeta v10` Factory/Starport Reactor share target, clamped strictly to finite `[0.0, 1.0]`.
    #[inline]
    pub fn terran_fac_sp_reactor_share(&self) -> Option<f32> {
        (self.active && self.has_addon_targets)
            .then(|| clamp_terran_addon_share(self.eco_targets[ECO_TERRAN_FAC_SP_REACTOR_SHARE]))
    }
}

/// Race-agnostic economic guard deciding whether an unfunded `Step::Study` upgrade may lock
/// gas-only anti-snipe escrow away from core army production. Already-funded upgrades still
/// spend available bank normally; this guard only prevents stacked gas escrow from starving
/// ranged gas-core armies (e.g., Protoss Stalkers collapsing into mineral-only Zealots) on
/// 2-base or thin midgame economies while preserving 3+ base double-upgrade macro.
pub fn allows_ready_study_gas_escrow(
    active_research: u32,
    ready_bases: u32,
    gas_income: f64,
    living_combat_supply_halves: u32,
    gas_combat_supply_halves: u32,
    combat_is_melee_zero_gas: bool,
    adv_is_ranged_gas_ready: bool,
) -> bool {
    if !gas_income.is_finite() || gas_income <= 0.0 {
        return false;
    }
    // 1 saturated geyser ~= 2.7 gas/s; allow 2 concurrent escrows on mature 3+ base
    // economies (>= 8.0 gas/s ~= 3+ saturated geysers, matching 3-base Zerg's 3-4 geysers
    // while keeping <= 2 base economies strictly capped at 1 in flight).
    let max_concurrent = if ready_bases >= 3 && gas_income >= 8.0 {
        2
    } else {
        1
    };
    if active_research >= max_concurrent {
        return false;
    }
    // Require a minimum standing combat army before locking gas away from unit production
    // (16 combat supply on <= 2 bases, 20 combat supply on >= 3 bases).
    let min_combat_halves = if ready_bases >= 3 { 40 } else { 32 };
    if living_combat_supply_halves < min_combat_halves {
        return false;
    }
    // When mineral-only melee `combat` (e.g. Zealot) has flooded past a thin ranged gas-core
    // line (`advanced`, e.g. Stalker, with prerequisites ready), hold off upgrade gas escrow
    // until the ranged gas backbone recovers to >= 14 supply (e.g. 7 Stalkers).
    if combat_is_melee_zero_gas
        && adv_is_ranged_gas_ready
        && gas_combat_supply_halves < 28
        && living_combat_supply_halves > gas_combat_supply_halves.saturating_mul(2)
    {
        return false;
    }
    true
}

/// Investment weight of a weapon-scaling Protoss combat air unit for CyberCore Air Weapons/Armor
/// eligibility. Strictly excludes Oracles (`495`, whose Pulsar Beam is a spell with 0 air-weapon
/// scaling), Observers (`82`), and Warp Prisms (`81 | 136`).
#[inline]
pub const fn protoss_air_weapon_unit_value(kind: u32) -> Option<u32> {
    match kind {
        78 => Some(250),  // Phoenix
        80 => Some(400),  // VoidRay
        79 => Some(600),  // Carrier
        496 => Some(425), // Tempest
        10 => Some(800),  // Mothership
        _ => None,
    }
}

/// Gate Protoss CyberCore Air Weapons/Armor strictly on air/fleet `MacroMeta` heads
/// (never ground `RES_ATK_ARM_1` / `RES_ATK_ARM_2_3` or generic `INTENT_TECH_UPG`).
#[inline]
pub fn protoss_air_upgrade_raw_prob(
    res_air_aa_tech: f32,
    comp_phoenix: f32,
    comp_tempest_carrier: f32,
) -> f32 {
    res_air_aa_tech
        .max(comp_phoenix * 0.50)
        .max(comp_tempest_carrier * 0.65)
}

/// Gate `GraviticDrive` (Warp Prism speed) strictly behind `ExtendedThermalLance` whenever a
/// Colossus exists, is pending, or Robotics Bay has an active Colossus plan, and require
/// mid-late game commitment (`ExtendedThermalLance` complete, `>= 3` completed bases, or
/// `>= 2` Archons/Immortals in active Prism-drop posture).
#[allow(clippy::too_many_arguments)]
#[inline]
pub const fn protoss_gravitic_drive_eligible(
    has_robo_bay: bool,
    warp_prism_total: u32,
    has_etl_complete: bool,
    has_colossus_or_pending: bool,
    colossus_plan_active: bool,
    completed_bases: u32,
    archon_or_immortal_total: u32,
) -> bool {
    if !has_robo_bay || warp_prism_total == 0 {
        return false;
    }
    if !has_etl_complete && (has_colossus_or_pending || colossus_plan_active) {
        return false;
    }
    has_etl_complete || completed_bases >= 3 || archon_or_immortal_total >= 2
}

/// Map a calibrated `MacroMeta v6` rare-tech probability `raw_p` using its learned
/// `base_rate` and `cal_thresh` into the `[0, 1]` soft-utility probability scale (#693):
/// - Below `cal_thresh`: stays strictly at `raw_p` (no false-positive spam when model is quiet).
/// - At/above `cal_thresh`: smoothly maps `[cal_thresh, 1.0]` onto `[0.55, 0.95]` weighted by
///   calibrated lift `raw_p / base_rate` so rare late-game techs (BroodLord, Disruptor,
///   Colossus, Liberator, HighTemplar, Corruptor) can compete cleanly against core army utility.
pub fn calibrated_comp_signal(raw_p: f32, base_rate: f32, cal_thresh: f32) -> f32 {
    if !raw_p.is_finite() || raw_p <= 0.0 {
        return 0.0;
    }
    let p = raw_p.clamp(0.0, 1.0);
    let tau = if cal_thresh.is_finite() {
        cal_thresh.clamp(0.05, 0.95)
    } else {
        0.35
    };
    let br = if base_rate.is_finite() {
        base_rate.clamp(0.01, 0.95)
    } else {
        0.15
    };
    if p < tau {
        return p;
    }
    let above = ((p - tau) / (1.0 - tau).max(0.05)).clamp(0.0, 1.0);
    let lift = (p / br).clamp(1.0, 12.0);
    let lift_bonus = ((lift.ln() / 12.0_f32.ln()) * 0.12).clamp(0.0, 0.12);
    (0.55 + 0.30 * above + lift_bonus).max(p).clamp(0.0, 0.95)
}

/// Model-dominance gate for learned composition/tech requests:
/// - When `survival_override` (`AA`/`cloak`/`worker_raid`) is active, guarantees at least
///   `survival_floor` while still respecting a higher calibrated model probability.
/// - When `meta_active && !survival_override`, strictly suppresses requests below the
///   calibrated activation threshold (`p < tau -> 0.0`) so static floors never force on
///   low-probability tech/units.
/// - When `!meta_active && !survival_override`, returns `inactive_fallback`.
pub fn macro_meta_tech_gate(
    meta_active: bool,
    raw_p: f32,
    base_rate: f32,
    cal_thresh: f32,
    survival_override: bool,
    survival_floor: f32,
    inactive_fallback: f32,
) -> f32 {
    let p = if raw_p.is_finite() {
        raw_p.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let tau = if cal_thresh.is_finite() {
        cal_thresh.clamp(0.05, 0.95)
    } else {
        0.35
    };
    let s_floor = if survival_floor.is_finite() {
        survival_floor.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let fallback = if inactive_fallback.is_finite() {
        inactive_fallback.clamp(0.0, 1.0)
    } else {
        0.0
    };
    if survival_override {
        return calibrated_comp_signal(p, base_rate, tau).max(s_floor);
    }
    if !meta_active {
        return fallback;
    }
    if p < tau {
        return 0.0;
    }
    calibrated_comp_signal(p, base_rate, tau)
}

/// Calibrated model-driven probability for researching an upgrade (`Step::Study`) on an
/// ALREADY-COMPLETED idle upgrade facility (Evolution Chamber, Spire, Lurker Den, Forge,
/// Twilight Council, Templar Archive, Robotics Bay, Engineering Bay, Armory, Tech Lab, etc.).
///
/// `MacroMeta`'s `research_probs` are calibrated 60-second marginal probabilities whose natural
/// base rates are small (`0.02..0.20`), whereas `core_army_prob` sits in `[0.45, 0.75]`.
/// Strictly preserves model dominance: when `meta_active` and `raw_p` is below the calibrated
/// activation floor `(base_rate * 0.35).clamp(0.015, 0.12)`, returns `0.0` (never forces
/// unwanted upgrades). When `raw_p` clears the activation floor on a completed idle facility,
/// maps positive calibrated lift `raw_p / base_rate` smoothly above `core_army_prob` so the
/// idle upgrade facility is not permanently starved by open core army slots.
/// Must ONLY be applied to `Step::Study`, never to `Step::Build` structure construction.
pub fn ready_facility_upgrade_prob(
    meta_active: bool,
    raw_p: f32,
    base_rate: f32,
    core_army_prob: f32,
    inactive_fallback: f32,
) -> f32 {
    let fallback = if inactive_fallback.is_finite() {
        inactive_fallback.clamp(0.0, 1.0)
    } else {
        0.0
    };
    if !meta_active {
        return fallback;
    }
    let p = if raw_p.is_finite() {
        raw_p.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let br = if base_rate.is_finite() {
        base_rate.clamp(0.01, 0.95)
    } else {
        0.10
    };
    let core = if core_army_prob.is_finite() {
        core_army_prob.clamp(0.0, 1.0)
    } else {
        0.45
    };
    let min_thresh = (br * 0.35).clamp(0.015, 0.12);
    if p < min_thresh {
        return 0.0;
    }
    let lift = (p / br).clamp(0.35, 10.0);
    let lift_norm = ((lift / 0.35).ln() / (10.0_f32 / 0.35).ln()).clamp(0.0, 1.0);
    let base_lift = (core * 1.22).max(0.62);
    (base_lift + 0.26 * lift_norm).max(p).clamp(0.0, 0.96)
}

/// Monotonic `prefer_army` combination across `MacroMeta` and legacy observer snapshots:
/// once set by `MacroMeta` (or prior state), a calm legacy observer snapshot can never clear it.
#[inline]
pub const fn combine_prefer_army(
    current: bool,
    meta_prefer_army: bool,
    observer_prefer_army: bool,
) -> bool {
    current || meta_prefer_army || observer_prefer_army
}

/// General economic-physics soft-utility scorer for post-5:00 macro/tech/unit allocation (#424).
/// Maps a calibrated learned probability `model_prob` into a comparable spend utility using ONLY
/// universal economic physics (zero hardcoded priority ladders or magic supply cutoffs):
/// - diminishing marginal returns: `1 / (1 + existing_count / count_scale)`
/// - smooth affordability: `0.25 + 0.75 * min(bank_m/cost_m, bank_g/cost_g)`
/// - gas/mineral bank balance alignment: `[0.75, 1.20]`
pub fn soft_spend_utility(
    model_prob: f32,
    existing_count: f32,
    count_scale: f32,
    bank_minerals: u32,
    bank_gas: u32,
    cost_minerals: u32,
    cost_gas: u32,
) -> f32 {
    let base = if model_prob.is_finite() {
        model_prob.clamp(0.0, 1.0)
    } else {
        return 0.0;
    };
    if base <= 0.0 {
        return 0.0;
    }
    let existing = if existing_count.is_finite() {
        existing_count.clamp(0.0, 1e6)
    } else {
        0.0
    };
    let scale = if count_scale.is_finite() {
        count_scale.clamp(0.5, 1e6)
    } else {
        1.0
    };
    let dim = (1.0 / (1.0 + existing / scale)).clamp(0.0, 1.0);
    let m_ratio = if cost_minerals == 0 {
        1.0
    } else {
        (bank_minerals as f32 / cost_minerals as f32).clamp(0.0, 1.0)
    };
    let g_ratio = if cost_gas == 0 {
        1.0
    } else {
        (bank_gas as f32 / cost_gas as f32).clamp(0.0, 1.0)
    };
    let afford = 0.25 + 0.75 * m_ratio.min(g_ratio);
    let bank_tot = (bank_minerals.saturating_add(bank_gas)).max(1) as f32;
    let bank_gas_share = bank_gas as f32 / bank_tot;
    let cost_tot = (cost_minerals.saturating_add(cost_gas)).max(1) as f32;
    let cost_gas_share = cost_gas as f32 / cost_tot;
    let balance = (1.15 - 0.55 * (bank_gas_share - cost_gas_share).abs()).clamp(0.75, 1.20);
    base * dim * afford * balance
}

#[derive(Default)]
pub struct MacroMetaController {
    model: Option<Arc<MacroMetaBundle>>,
    weights_sha256: Option<String>,
    last_eval_tick: Option<u32>,
    last_switch_tick: Option<u32>,
    active_matchup: Option<usize>,
    posture_history: VecDeque<(u32, usize, u32)>,
    current: MacroMetaAdvice,
}

impl MacroMetaController {
    /// Load macro meta weights from `MOTHMAN_MACRO_META_WEIGHTS` env var, else embedded weights.
    /// Returns cleanly with no model when neither is configured.
    pub fn load_default() -> Result<Self, String> {
        if let Ok(path_str) = env::var("MOTHMAN_MACRO_META_WEIGHTS")
            && !path_str.trim().is_empty()
        {
            let (bundle, sha) = MacroMetaBundle::from_file(Path::new(path_str.trim()))?;
            return Ok(Self {
                model: Some(Arc::new(bundle)),
                weights_sha256: Some(sha),
                ..Self::default()
            });
        }
        let embedded: &str = include_str!(concat!(env!("OUT_DIR"), "/embedded_macro_meta_v1.json"));
        if embedded.trim().is_empty() {
            return Ok(Self::default());
        }
        let bundle = MacroMetaBundle::from_json_str(embedded)?;
        let sha = sha256_hex(embedded.as_bytes());
        Ok(Self {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some(sha),
            ..Self::default()
        })
    }

    pub fn from_bundle(bundle: Arc<MacroMetaBundle>, sha256: String) -> Self {
        Self {
            model: Some(bundle),
            weights_sha256: Some(sha256),
            ..Self::default()
        }
    }

    pub fn has_model(&self) -> bool {
        self.model.is_some()
    }

    pub fn schema(&self) -> Option<u32> {
        self.model.as_ref().map(|m| m.schema)
    }

    pub fn active_matchup(&self) -> Option<usize> {
        self.active_matchup
    }

    pub fn comp_calibrated_thresholds(&self) -> Option<&[f32]> {
        let m = self.model.as_ref()?;
        if m.schema >= MACRO_META_SCHEMA_V9
            && let Some(mu) = self.active_matchup
            && let Some(row) = m
                .calibration
                .matchup_comp_calibrated_thresholds
                .as_ref()
                .and_then(|mat| mat.get(mu))
        {
            return Some(row.as_slice());
        }
        m.calibration.comp_calibrated_thresholds.as_deref()
    }

    pub fn comp_base_rates(&self) -> Option<&[f32]> {
        let m = self.model.as_ref()?;
        if m.schema >= MACRO_META_SCHEMA_V9
            && let Some(mu) = self.active_matchup
            && let Some(row) = m
                .calibration
                .matchup_comp_base_rates
                .as_ref()
                .and_then(|mat| mat.get(mu))
        {
            return Some(row.as_slice());
        }
        m.calibration.comp_base_rates.as_deref()
    }

    pub fn threat_base_rates(&self) -> Option<&[f32]> {
        let m = self.model.as_ref()?;
        if m.schema >= MACRO_META_SCHEMA_V9
            && let Some(mu) = self.active_matchup
            && let Some(row) = m
                .calibration
                .matchup_threat_base_rates
                .as_ref()
                .and_then(|mat| mat.get(mu))
        {
            return Some(row.as_slice());
        }
        m.calibration.threat_base_rates.as_deref()
    }

    /// Calibrated rare late-game tech probability for `comp_idx`, strictly gated on `schema >= 6`.
    /// Returns `raw_p` bit-identically for `schema <= 5` or when no model is loaded (#693).
    pub fn calibrated_comp_prob(&self, comp_idx: usize, raw_p: f32) -> f32 {
        if !self.schema().is_some_and(|s| s >= MACRO_META_SCHEMA_V6) {
            return raw_p;
        }
        let Some(br) = self
            .comp_base_rates()
            .and_then(|v| v.get(comp_idx))
            .copied()
        else {
            return raw_p;
        };
        let Some(tau) = self
            .comp_calibrated_thresholds()
            .and_then(|v| v.get(comp_idx))
            .copied()
        else {
            return raw_p;
        };
        calibrated_comp_signal(raw_p, br, tau)
    }

    /// Calibrated activation threshold for `comp_idx`, strictly gated on `schema >= 6`.
    /// Returns `v5_fallback` unchanged for `schema <= 5` or when no model is loaded (#693).
    pub fn comp_threshold_or(&self, comp_idx: usize, v5_fallback: f32) -> f32 {
        if !self.schema().is_some_and(|s| s >= MACRO_META_SCHEMA_V6) {
            return v5_fallback;
        }
        self.comp_calibrated_thresholds()
            .and_then(|v| v.get(comp_idx))
            .copied()
            .unwrap_or(v5_fallback)
    }

    /// Evaluate `macro_meta_tech_gate` using this controller's active per-matchup/global
    /// base rate and calibrated threshold for `comp_idx`.
    #[allow(clippy::too_many_arguments)]
    pub fn gated_comp_prob(
        &self,
        comp_idx: usize,
        meta_active: bool,
        raw_p: f32,
        v5_fallback_thresh: f32,
        survival_override: bool,
        survival_floor: f32,
        inactive_fallback: f32,
    ) -> f32 {
        let tau = self.comp_threshold_or(comp_idx, v5_fallback_thresh);
        let br = self
            .comp_base_rates()
            .and_then(|v| v.get(comp_idx))
            .copied()
            .unwrap_or(0.15);
        macro_meta_tech_gate(
            meta_active,
            raw_p,
            br,
            tau,
            survival_override,
            survival_floor,
            inactive_fallback,
        )
    }

    /// Return `(prev_posture_one_hot, time_in_posture_norm)` for `MacroMeta v7` slots `103..108`:
    /// uses the model's OWN calibrated `argmax(posture_probs)` from the latest prior eval at
    /// `eval_tick <= now - 336` (15.0s lag) and contiguous branch dwell `/ 4032.0` (`[0; 5], 0.0`
    /// on cold start) (#716).
    pub fn lagged_posture_state(&self, now: u32) -> ([f32; NUM_POSTURES], f32) {
        let Some(&(_ev_tick, p, start_tick)) = self
            .posture_history
            .iter()
            .rev()
            .find(|&&(ev_tick, _, _)| ev_tick.saturating_add(POSTURE_LAG_LOOPS) <= now)
        else {
            return ([0.0; NUM_POSTURES], 0.0);
        };
        let mut one_hot = [0.0_f32; NUM_POSTURES];
        if p < NUM_POSTURES {
            one_hot[p] = 1.0;
        }
        let dwell =
            (now.saturating_sub(start_tick) as f32 / POSTURE_DWELL_SCALE_LOOPS).clamp(0.0, 1.0);
        (one_hot, dwell)
    }

    pub fn weights_sha256(&self) -> Option<&str> {
        self.weights_sha256.as_deref()
    }

    pub fn current(&self) -> MacroMetaAdvice {
        self.current
    }

    /// Evaluate the 5-second meta-controller with 10s hysteresis and instant threat overrides.
    /// Strict no-op before `MACRO_META_MIN_TICK` (5:00) to guarantee 24/24 certified openings.
    pub fn observe(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    pub fn observe_v3(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V3_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    pub fn observe_v4(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V4_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v4` from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward once the
    /// opponent's race is resolved (strictly matching `macro_meta_v4.npz` training coverage).
    pub fn observe_v4_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V4_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    pub fn observe_v5(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V5_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v5` (`90d` pure-pro) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v5_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V5_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    /// Evaluate `MacroMeta v6` (`98d` phase-calibrated; backward-compatible with `v1..v5`).
    pub fn observe_v6(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V6_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v6` (`98d`) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v6_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V6_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    /// Evaluate `MacroMeta v7` (`109d`, `eco[7]`; backward-compatible with `v1..v6`).
    pub fn observe_v7(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V7_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v7` (`109d`, `eco[7]`) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v7_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V7_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    /// Evaluate `MacroMeta v8` (`114d`, `eco[7]`; backward-compatible with `v1..v7`).
    pub fn observe_v8(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V8_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v8` (`114d`, `eco[7]`) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v8_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V8_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    /// Evaluate `MacroMeta v9` (`123d`, 9-way matchup calibration; backward-compatible with `v1..v8`).
    pub fn observe_v9(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V9_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v9` (`123d`) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v9_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V9_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    /// Evaluate `MacroMeta v10` (`132d`, `eco[9]`; backward-compatible with `v1..v9`).
    pub fn observe_v10(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V10_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice(tick, home_threat, features)
    }

    /// Evaluate `MacroMeta v10` (`132d`, `eco[9]`) from `1:00` (`MACRO_META_EARLY_MIN_TICK`) onward.
    pub fn observe_v10_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32; MACRO_META_V10_FEAT_DIM],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_EARLY_MIN_TICK, home_threat, features)
    }

    pub fn observe_slice(
        &mut self,
        tick: u32,
        home_threat: bool,
        features: &[f32],
    ) -> MacroMetaAdvice {
        self.observe_slice_from(tick, MACRO_META_MIN_TICK, home_threat, features)
    }

    fn observe_slice_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        features: &[f32],
    ) -> MacroMetaAdvice {
        let Some(model) = &self.model else {
            return MacroMetaAdvice::default();
        };
        if tick < min_tick {
            return MacroMetaAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_slice(features, true);
        let model_schema = model.schema;
        self.active_matchup =
            if model_schema >= MACRO_META_SCHEMA_V9 && features.len() >= MACRO_META_V9_FEAT_DIM {
                matchup_index_from_onehot(&features[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM])
            } else {
                None
            };
        self.last_eval_tick = Some(tick);

        let top_posture = out
            .posture_probs
            .iter()
            .enumerate()
            .max_by(|(ia, a), (ib, b)| a.total_cmp(b).then(ib.cmp(ia)))
            .map_or(0, |(idx, _)| idx);
        if self
            .posture_history
            .back()
            .is_none_or(|&(prev_tick, _, _)| tick > prev_tick)
        {
            let branch_start = match self.posture_history.back() {
                Some(&(_, prev_p, prev_start)) if prev_p == top_posture => prev_start,
                _ => tick,
            };
            self.posture_history
                .push_back((tick, top_posture, branch_start));
            while self.posture_history.len() > 2
                && self.posture_history[1].0.saturating_add(POSTURE_LAG_LOOPS) <= tick
            {
                self.posture_history.pop_front();
            }
        }

        let top_intent = out
            .reranked_intent_probs
            .iter()
            .enumerate()
            .max_by(|(ia, a), (ib, b)| a.total_cmp(b).then(ib.cmp(ia)))
            .map_or(INTENT_ARMY_DEF, |(idx, _)| idx);

        let cloak_prob = out.threat_probs[0];
        let air_prob = out.threat_probs[1];
        let urgent = home_threat || cloak_prob >= CLOAK_BURROW_ALERT_THRESH;
        let hysteresis_elapsed = self
            .last_switch_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= MACRO_META_HYSTERESIS_LOOPS);

        let next_intent = if !self.current.active || urgent || hysteresis_elapsed {
            if top_intent != self.current.active_intent || !self.current.active {
                self.last_switch_tick = Some(tick);
            }
            top_intent
        } else {
            self.current.active_intent
        };

        let mut research_probs = [0.0_f32; NUM_RESEARCH_V5];
        if let Some(rp) = &out.research_probs {
            for (dst, &src) in research_probs.iter_mut().zip(rp.iter()) {
                *dst = src;
            }
        }
        let mut comp_probs = [0.0_f32; NUM_COMP_V5];
        if let Some(cp) = &out.comp_probs {
            for (dst, &src) in comp_probs.iter_mut().zip(cp.iter()) {
                *dst = src;
            }
        }
        let endgame_probs = out.endgame_probs.unwrap_or([0.0; NUM_ENDGAME]);
        let mut intel_probs = [0.0_f32; NUM_INTEL_V5];
        if let Some(ip) = &out.intel_probs {
            for (dst, &src) in intel_probs.iter_mut().zip(ip.iter()) {
                *dst = src;
            }
        }
        let mut eco_targets = [0.0_f32; NUM_ECO_TARGETS_V10];
        let (has_eco_targets, has_prod_targets, has_addon_targets) = match &out.eco_targets {
            Some(eco) => {
                for (dst, &src) in eco_targets.iter_mut().zip(eco.iter()) {
                    *dst = src;
                }
                (
                    true,
                    model_schema >= MACRO_META_SCHEMA_V7 && eco.len() >= NUM_ECO_TARGETS_V7,
                    model_schema >= MACRO_META_SCHEMA_V10 && eco.len() >= NUM_ECO_TARGETS_V10,
                )
            }
            None => (false, false, false),
        };

        self.current = MacroMetaAdvice {
            active: true,
            active_intent: next_intent,
            loops_used: out.loops_used,
            cloak_or_burrow_prob: cloak_prob,
            air_tech_prob: air_prob,
            need_mobile_detector: cloak_prob >= CLOAK_BURROW_ALERT_THRESH
                || next_intent == INTENT_DETECT
                || research_probs[RES_DETECT_TECH] >= 0.60,
            need_aa: air_prob >= AIR_TECH_ALERT_THRESH
                || next_intent == INTENT_ANTI_AIR
                || research_probs[RES_AIR_AA_TECH] >= 0.60,
            prefer_army: next_intent == INTENT_ARMY_DEF || next_intent == INTENT_TIMING_PUSH,
            tech_priority: next_intent == INTENT_TECH_UPG
                || research_probs[RES_ATK_ARM_1] >= 0.55
                || research_probs[RES_ATK_ARM_2_3] >= 0.55,
            allow_rush_transition: next_intent == INTENT_RUSH_TRANSITION,
            intent_probs: out.reranked_intent_probs,
            posture_probs: out.posture_probs,
            research_probs,
            comp_probs,
            endgame_probs,
            intel_probs,
            eco_targets,
            has_eco_targets,
            has_prod_targets,
            has_addon_targets,
            want_trim_workers: endgame_probs[EG_TRIM_WORKERS] >= 0.45,
            want_remax_infra: endgame_probs[EG_REMAX_INFRA] >= 0.40,
            want_static_anchor: endgame_probs[EG_STATIC_ANCHOR] >= 0.45,
            want_tech_switch: endgame_probs[EG_TECH_SWITCH] >= 0.50,
            want_starve_map_split: endgame_probs[EG_STARVE_MAP_SPLIT] >= 0.50,
        };
        self.current
    }
}

#[derive(Clone, Copy, Debug)]
struct Snapshot30s {
    tick: u32,
    own_army_val: f32,
    own_total_bases: f32,
    seen_enemy_army_val: f32,
    own_workers_lost: u32,
    own_army_lost_val: f32,
    opp_army_lost_val: f32,
    opp_workers_killed: u32,
    opp_bases_killed: u32,
    opp_combat_killed_val: f32,
    fwd_own_loss_val: f32,
    fwd_obs_kill_val: f32,
}

#[derive(Clone, Copy, Debug)]
struct SeenEnemyUnit {
    kind: u32,
    x: f32,
    y: f32,
    value: f32,
    last_tick: u32,
    is_worker: bool,
    is_air: bool,
    is_static_def: bool,
}

/// Stateful fog-of-war-only extractor producing the exact 48/60/74-dim `pro_macro_extract.py`
/// feature vectors (`v1`, `v3`, `v4`) from live SC2 observations (`World` + `EnemyStructureHistory`).
pub struct MacroMetaTracker {
    own_race: WorkerRace,
    enemy_race: Option<Sc2Race>,
    is_rush_profile: bool,
    own_home: Option<(f32, f32)>,
    enemy_main: Option<(f32, f32)>,
    enemy_nat_pad: Option<(f32, f32)>,
    enemy_exp_pads: Vec<(f32, f32)>,
    last_seen_opp_main: Option<u32>,
    last_seen_opp_nat: Option<u32>,
    last_seen_opp_exps: Vec<Option<u32>>,
    last_saw_any_enemy_tick: u32,
    seen_cloak_burrow: bool,
    seen_enemy_transit_tech: bool,
    seen_nat_present: bool,
    seen_nat_absent: bool,
    seen_third_by_6m: bool,
    seen_enemy_tier: u8,
    seen_enemy_mobile: HashMap<u64, SeenEnemyUnit>,
    seen_enemy_halls: HashMap<u64, (f32, f32)>,
    seen_enemy_dead: HashSet<u64>,
    own_worker_tags: HashSet<u64>,
    own_army_vals: HashMap<u64, f32>,
    own_army_pos: HashMap<u64, (f32, f32)>,
    own_workers_lost_cum: u32,
    own_army_lost_cum: f32,
    opp_army_lost_cum: f32,
    opp_workers_killed_cum: u32,
    opp_bases_killed_cum: u32,
    opp_combat_killed_cum: f32,
    fwd_own_loss_cum: f32,
    fwd_obs_kill_cum: f32,
    last_army_trade_diff_30s: f32,
    last_obs_workers_killed_60s: u32,
    last_obs_bases_killed_60s: u32,
    last_obs_army_val_killed_60s: f32,
    last_own_army_lost_60s: f32,
    last_own_workers_lost_60s: u32,
    last_delta_own_army_val_60s: f32,
    last_fwd_own_loss_60s: f32,
    last_fwd_obs_kill_60s: f32,
    history: VecDeque<Snapshot30s>,
}

impl MacroMetaTracker {
    pub fn new(
        own_race: WorkerRace,
        enemy_race: Option<Sc2Race>,
        is_rush_profile: bool,
        own_home: Option<(f32, f32)>,
        map: &MapInfo,
    ) -> Self {
        let enemy_main = own_home.and_then(|(hx, hy)| {
            let others: Vec<(f32, f32)> = map
                .start_locations
                .iter()
                .copied()
                .filter(|&(sx, sy)| (sx - hx).hypot(sy - hy) > 20.0)
                .collect();
            (others.len() == 1).then(|| others[0])
        });
        Self {
            own_race,
            enemy_race,
            is_rush_profile,
            own_home,
            enemy_main,
            enemy_nat_pad: None,
            enemy_exp_pads: Vec::new(),
            last_seen_opp_main: None,
            last_seen_opp_nat: None,
            last_seen_opp_exps: Vec::new(),
            last_saw_any_enemy_tick: 0,
            seen_cloak_burrow: false,
            seen_enemy_transit_tech: false,
            seen_nat_present: false,
            seen_nat_absent: false,
            seen_third_by_6m: false,
            seen_enemy_tier: 1,
            seen_enemy_mobile: HashMap::new(),
            seen_enemy_halls: HashMap::new(),
            seen_enemy_dead: HashSet::new(),
            own_worker_tags: HashSet::new(),
            own_army_vals: HashMap::new(),
            own_army_pos: HashMap::new(),
            own_workers_lost_cum: 0,
            own_army_lost_cum: 0.0,
            opp_army_lost_cum: 0.0,
            opp_workers_killed_cum: 0,
            opp_bases_killed_cum: 0,
            opp_combat_killed_cum: 0.0,
            fwd_own_loss_cum: 0.0,
            fwd_obs_kill_cum: 0.0,
            last_army_trade_diff_30s: 0.0,
            last_obs_workers_killed_60s: 0,
            last_obs_bases_killed_60s: 0,
            last_obs_army_val_killed_60s: 0.0,
            last_own_army_lost_60s: 0.0,
            last_own_workers_lost_60s: 0,
            last_delta_own_army_val_60s: 0.0,
            last_fwd_own_loss_60s: 0.0,
            last_fwd_obs_kill_60s: 0.0,
            history: VecDeque::with_capacity(20),
        }
    }

    pub fn set_enemy_nat_pad(&mut self, pad: (f32, f32)) {
        self.enemy_nat_pad = Some(pad);
    }

    /// Update the resolved opponent race once scouting observes an enemy unit/building.
    pub fn set_opponent(&mut self, race: Sc2Race) {
        if race != Sc2Race::Random {
            self.enemy_race = Some(race);
        }
    }

    /// Supply canonical enemy natural & enemy-side expansion pads (e.g. from `MapGraph`)
    /// so `enemy_nat_freshness` and `mean_enemy_exp_freshness` match `pro_macro_extract.py` 1:1.
    pub fn set_enemy_expansion_pads(
        &mut self,
        opp_nat: Option<(f32, f32)>,
        opp_exps: Vec<(f32, f32)>,
    ) {
        if opp_nat.is_some() {
            self.enemy_nat_pad = opp_nat;
        }
        self.last_seen_opp_exps = vec![None; opp_exps.len()];
        self.enemy_exp_pads = opp_exps;
    }

    fn is_forward_point(&self, x: f32, y: f32) -> bool {
        let (Some((hx, hy)), Some((ox, oy))) = (self.own_home, self.enemy_main) else {
            return false;
        };
        let main_dist = (ox - hx).hypot(oy - hy).max(25.0);
        (x - hx).hypot(y - hy) > 0.45 * main_dist
    }

    /// Update fog-of-war memory from the latest player observation. Call every game frame.
    pub fn observe(&mut self, world: &World, data: &UnitData, structures: &EnemyStructureHistory) {
        if self.own_home.is_none()
            && let Some(h) = world
                .allies
                .values()
                .find(|u| is_townhall_kind(u.kind) && u.health > 0.0)
        {
            self.own_home = Some((h.x, h.y));
        }

        // Track dead own workers/army and dead seen enemy units for 30s/60s causal loss deltas.
        for &dead in &world.dead_units {
            if self.own_worker_tags.remove(&dead) {
                self.own_workers_lost_cum = self.own_workers_lost_cum.saturating_add(1);
            }
            let own_pos = self.own_army_pos.remove(&dead);
            if let Some(val) = self.own_army_vals.remove(&dead) {
                self.own_army_lost_cum += val;
                if val > 0.0
                    && let Some((dx, dy)) = own_pos
                    && self.is_forward_point(dx, dy)
                {
                    self.fwd_own_loss_cum += val;
                }
            }
            if let Some(eu) = self.seen_enemy_mobile.remove(&dead) {
                if self.seen_enemy_dead.insert(dead) {
                    let is_fwd = self.is_forward_point(eu.x, eu.y);
                    if eu.is_worker {
                        // Exclude visible Zerg Drone morphs into a nascent Zerg structure (#716).
                        let is_drone_morph = eu.kind == 104
                            && world.enemies.values().any(|s| {
                                s.health > 0.0
                                    && !s.hallucination
                                    && !world.dead_units.contains(&s.tag)
                                    && s.progress < 0.25
                                    && is_zerg_structure_kind(s.kind, data)
                                    && (s.x - eu.x).hypot(s.y - eu.y) <= 2.5
                            });
                        if !is_drone_morph {
                            self.opp_workers_killed_cum =
                                self.opp_workers_killed_cum.saturating_add(1);
                            if is_fwd {
                                self.fwd_obs_kill_cum += 50.0;
                            }
                        }
                    } else {
                        self.opp_army_lost_cum += eu.value;
                        if !eu.is_static_def {
                            self.opp_combat_killed_cum += eu.value;
                            if is_fwd && eu.value > 0.0 {
                                self.fwd_obs_kill_cum += eu.value;
                            }
                        }
                    }
                }
            } else if let Some((hx, hy)) = self.seen_enemy_halls.remove(&dead)
                && self.seen_enemy_dead.insert(dead)
            {
                self.opp_bases_killed_cum = self.opp_bases_killed_cum.saturating_add(1);
                if self.is_forward_point(hx, hy) {
                    self.fwd_obs_kill_cum += 400.0;
                }
            }
        }

        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if is_worker_kind(u.kind) {
                self.own_worker_tags.insert(tag);
            } else if is_combat_unit(u, data) {
                self.own_army_vals.insert(tag, unit_cost_val(u.kind, data));
                self.own_army_pos.insert(tag, (u.x, u.y));
            }
        }

        // Update seen enemy contacts (visible + undetected hidden shimmers).
        let mut saw_any = false;
        for (&tag, e) in world.enemies.iter().chain(world.hidden_enemies.iter()) {
            if e.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            saw_any = true;
            if self.enemy_race.is_none() {
                self.enemy_race = infer_race_from_kind(e.kind);
            }
            if world.hidden_enemies.contains_key(&tag)
                || matches!(e.cloak, 1 | 2)
                || e.is_burrowed
                || is_cloak_burrow_threat_kind(e.kind)
            {
                self.seen_cloak_burrow = true;
            }
            if is_transit_tech_kind(e.kind)
                || (e.kind == 60
                    && (self
                        .enemy_main
                        .is_some_and(|(mx, my)| (e.x - mx).hypot(e.y - my) > 45.0)
                        || self
                            .own_home
                            .is_some_and(|(hx, hy)| (e.x - hx).hypot(e.y - hy) < 55.0)))
            {
                self.seen_enemy_transit_tech = true;
            }
            let tier = tech_tier_of_kind(e.kind);
            if tier > self.seen_enemy_tier {
                self.seen_enemy_tier = tier;
            }
            let is_struct = data.units.get(&e.kind).is_some_and(|k| k.structure);
            let is_w = is_worker_kind(e.kind);
            let is_sd = is_static_def_kind(e.kind);
            let val = unit_cost_val(e.kind, data);
            if is_townhall_kind(e.kind) && !self.seen_enemy_dead.contains(&tag) {
                self.seen_enemy_halls.insert(tag, (e.x, e.y));
            }
            if !is_struct || is_sd {
                self.seen_enemy_mobile.insert(
                    tag,
                    SeenEnemyUnit {
                        kind: e.kind,
                        x: e.x,
                        y: e.y,
                        value: val,
                        last_tick: world.tick,
                        is_worker: is_w,
                        is_air: is_air_combat_tech_kind(e.kind) || e.flying,
                        is_static_def: is_sd,
                    },
                );
            }
        }
        if saw_any {
            self.last_saw_any_enemy_tick = world.tick;
        }
        for rec in structures.records() {
            let tier = tech_tier_of_kind(rec.kind);
            if tier > self.seen_enemy_tier {
                self.seen_enemy_tier = tier;
            }
            if is_cloak_burrow_threat_kind(rec.kind) {
                self.seen_cloak_burrow = true;
            }
            if is_transit_tech_kind(rec.kind)
                || (rec.kind == 60
                    && (self
                        .enemy_main
                        .is_some_and(|(mx, my)| (rec.x - mx).hypot(rec.y - my) > 45.0)
                        || self
                            .own_home
                            .is_some_and(|(hx, hy)| (rec.x - hx).hypot(rec.y - hy) < 55.0)))
            {
                self.seen_enemy_transit_tech = true;
            }
            if self.enemy_race.is_none() {
                self.enemy_race = infer_race_from_kind(rec.kind);
            }
            if is_townhall_kind(rec.kind)
                && !world.dead_units.contains(&rec.tag)
                && !self.seen_enemy_dead.contains(&rec.tag)
            {
                self.seen_enemy_halls.insert(rec.tag, (rec.x, rec.y));
            }
        }

        // Expire stale mobile sightings past MOBILE_MEMORY_LOOPS (672L).
        let now = world.tick;
        self.seen_enemy_mobile
            .retain(|_, eu| now.saturating_sub(eu.last_tick) <= MOBILE_MEMORY_LOOPS);

        // Update tri-state seen_nat_by_3m_flag and seen_third_by_6m_flag using exact #368 rules.
        let mut seen_halls: Vec<(f32, f32)> = structures
            .records()
            .filter(|r| is_townhall_kind(r.kind))
            .map(|r| (r.x, r.y))
            .collect();
        for e in world.enemies.values() {
            if is_townhall_kind(e.kind)
                && e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && !seen_halls
                    .iter()
                    .any(|&(hx, hy)| (hx - e.x).hypot(hy - e.y) <= 2.5)
            {
                seen_halls.push((e.x, e.y));
            }
        }
        let outside_main = self.enemy_main.map_or(0usize, |(mx, my)| {
            seen_halls
                .iter()
                .filter(|&&(hx, hy)| (hx - mx).hypot(hy - my) >= NAT_OUTSIDE_MAIN_DIST)
                .count()
        });
        if now <= NAT_PRESENT_MAX_TICK && (outside_main >= 1 || seen_halls.len() >= 2) {
            self.seen_nat_present = true;
        }
        if !self.seen_nat_present && now >= NAT_ABSENT_MIN_TICK {
            let scouted_nat = if let Some((nx, ny)) = self.enemy_nat_pad {
                world.allies.values().any(|a| {
                    a.health > 0.0
                        && !world.dead_units.contains(&a.tag)
                        && (a.x - nx).hypot(a.y - ny) <= FOG_SIGHT_RADIUS
                })
            } else if let Some((mx, my)) = self.enemy_main {
                world.allies.values().any(|a| {
                    a.health > 0.0
                        && !world.dead_units.contains(&a.tag)
                        && (a.x - mx).hypot(a.y - my) <= NAT_SCOUT_FALLBACK_RADIUS
                })
            } else {
                false
            };
            if scouted_nat && outside_main == 0 && seen_halls.len() < 2 {
                self.seen_nat_absent = true;
            }
        }
        if now <= 8064 && (seen_halls.len() >= 3 || outside_main >= 2) {
            self.seen_third_by_6m = true;
        }

        // Refresh fog-of-war intel freshness timestamps from live vision (including Changeling,
        // HallucinatedPhoenix, AdeptPhaseShift, Observer, Overseer, multiprong) or allied Scan.
        let is_seen_now = |pt: (f32, f32)| -> bool {
            if world.visibility(pt.0, pt.1) == Some(2) {
                return true;
            }
            if world.effects.iter().any(|ef| {
                ef.id == 6
                    && ef.alliance == 1
                    && ef
                        .positions
                        .iter()
                        .any(|&(sx, sy)| (sx - pt.0).hypot(sy - pt.1) <= 13.0)
            }) {
                return true;
            }
            world.allies.values().any(|a| {
                a.health > 0.0
                    && !world.dead_units.contains(&a.tag)
                    && (a.x - pt.0).hypot(a.y - pt.1) <= FOG_SIGHT_RADIUS
            })
        };
        if let Some(m) = self.enemy_main
            && is_seen_now(m)
        {
            self.last_seen_opp_main = Some(now);
        }
        if let Some(n) = self.enemy_nat_pad
            && is_seen_now(n)
        {
            self.last_seen_opp_nat = Some(now);
        }
        for (pad, slot) in self
            .enemy_exp_pads
            .iter()
            .zip(self.last_seen_opp_exps.iter_mut())
        {
            if is_seen_now(*pad) {
                *slot = Some(now);
            }
        }
    }

    /// Compute the exact 48-dim `pro_macro_extract.py` feature vector (`0..47`) and record a
    /// 5-second history snapshot for subsequent 30s rolling deltas.
    pub fn extract_features(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> [f32; MACRO_META_FEAT_DIM] {
        let mut x = [0.0_f32; MACRO_META_FEAT_DIM];
        let now = world.tick;

        // 0..2: own_protoss, own_terran, own_zerg
        match self.own_race {
            WorkerRace::Protoss => x[0] = 1.0,
            WorkerRace::Terran => x[1] = 1.0,
            WorkerRace::Zerg => x[2] = 1.0,
        }
        // 3..5: enemy_protoss, enemy_terran, enemy_zerg (0,0,0 if unknown)
        match self.enemy_race {
            Some(Sc2Race::Protoss) => x[3] = 1.0,
            Some(Sc2Race::Terran) => x[4] = 1.0,
            Some(Sc2Race::Zerg) => x[5] = 1.0,
            _ => {}
        }
        // 6: is_rush_profile
        x[6] = if self.is_rush_profile { 1.0 } else { 0.0 };

        // 7: log_tick
        x[7] = (1.0 + (now as f32) / 1344.0).ln() / 3.0;

        let mut bases_ready = 0u32;
        let mut bases_pending = 0u32;
        let mut workers = 0u32;
        let mut mineral_workers = 0u32;
        let mut gas_workers = 0u32;
        let mut prod_sites = 0u32;
        let mut own_tech_tier = 1u8;
        let mut own_army_val = 0.0_f32;
        let mut own_aa_val = 0.0_f32;
        let mut detectors = 0u32;

        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if is_townhall_kind(u.kind) {
                if u.progress >= 1.0 {
                    bases_ready += 1;
                    mineral_workers =
                        mineral_workers.saturating_add(u.assigned_harvesters.max(0) as u32);
                } else {
                    bases_pending += 1;
                }
            }
            if is_gas_struct_kind(u.kind) && u.progress >= 0.999 {
                gas_workers = gas_workers.saturating_add(u.assigned_harvesters.max(0) as u32);
            }
            if is_worker_kind(u.kind) && u.progress >= 1.0 {
                workers += 1;
            }
            if is_prod_struct_kind(u.kind) && u.progress >= 1.0 {
                prod_sites += 1;
            }
            let tier = tech_tier_of_kind(u.kind);
            if tier > own_tech_tier {
                own_tech_tier = tier;
            }
            if is_detector_kind(u.kind) && u.progress >= 1.0 {
                detectors += 1;
            }
            if is_combat_unit(u, data) && u.progress >= 1.0 {
                let v = unit_cost_val(u.kind, data);
                own_army_val += v;
                if data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| !k.structure && k.air_range > 0.0)
                {
                    own_aa_val += v;
                }
            }
        }

        // 8..18: clock & economy
        x[8] = (bases_ready as f32 / 5.0).min(2.0);
        x[9] = (bases_pending as f32 / 3.0).min(2.0);
        x[10] = (workers as f32 / 80.0).min(1.5);
        x[11] = (world.minerals as f32 / 1000.0).min(5.0);
        x[12] = (world.vespene as f32 / 1000.0).min(5.0);
        x[13] = (world.food_used as f32 / 200.0).min(1.0);
        let supply_free = world.food_cap.saturating_sub(world.food_used) as f32;
        x[14] = (supply_free / 200.0).min(1.0);
        x[15] = ((mineral_workers as f32 * 42.0) / 2500.0).min(2.0);
        x[16] = ((gas_workers as f32 * 38.0) / 1000.0).min(2.0);
        x[17] = (prod_sites as f32 / 12.0).min(2.0);
        x[18] = own_tech_tier as f32 / 3.0;

        // Seen opponent aggregates from live memory + structure history.
        let mut seen_enemy_bases = 0u32;
        let mut seen_air_tech_bldgs = 0u32;
        let mut seen_static_def_val = 0.0_f32;
        for rec in structures.records() {
            if is_townhall_kind(rec.kind) {
                seen_enemy_bases += 1;
            }
            if is_air_tech_building_kind(rec.kind) {
                seen_air_tech_bldgs += 1;
            }
            if is_static_def_kind(rec.kind) {
                seen_static_def_val += unit_cost_val(rec.kind, data);
            }
        }
        let mut seen_enemy_army_val = 0.0_f32;
        let mut seen_enemy_workers = 0u32;
        let mut seen_air_unit_val = 0.0_f32;
        let mut home_threat_val = 0.0_f32;
        let mut min_enemy_dist = 120.0_f32;

        for eu in self.seen_enemy_mobile.values() {
            if eu.is_worker {
                seen_enemy_workers += 1;
                continue;
            }
            if eu.is_static_def {
                continue;
            }
            seen_enemy_army_val += eu.value;
            if eu.is_air {
                seen_air_unit_val += eu.value;
            }
            if let Some((hx, hy)) = self.own_home {
                let d = (eu.x - hx).hypot(eu.y - hy);
                if d < min_enemy_dist {
                    min_enemy_dist = d;
                }
                if d <= 28.0 {
                    home_threat_val += eu.value;
                }
            }
        }

        // Lookup snapshot ~30s (672L) ago for rolling deltas.
        let prev_30s = self
            .history
            .iter()
            .rev()
            .find(|s| now.saturating_sub(s.tick) >= HORIZON_30S_LOOPS)
            .or_else(|| self.history.front())
            .copied();

        let recent_worker_losses = prev_30s.map_or(self.own_workers_lost_cum, |s| {
            self.own_workers_lost_cum.saturating_sub(s.own_workers_lost)
        });
        let own_army_lost_30s = prev_30s.map_or(self.own_army_lost_cum, |s| {
            (self.own_army_lost_cum - s.own_army_lost_val).max(0.0)
        });
        let opp_army_lost_30s = prev_30s.map_or(self.opp_army_lost_cum, |s| {
            (self.opp_army_lost_cum - s.opp_army_lost_val).max(0.0)
        });
        self.last_army_trade_diff_30s = opp_army_lost_30s - own_army_lost_30s;

        // Lookup snapshot ~60s (1344L) ago for W27 v7 fog-observed kill momentum features (#716).
        let prev_60s = self
            .history
            .iter()
            .rev()
            .find(|s| now.saturating_sub(s.tick) >= HORIZON_60S_LOOPS)
            .or_else(|| self.history.front())
            .copied();
        self.last_obs_workers_killed_60s = prev_60s.map_or(self.opp_workers_killed_cum, |s| {
            self.opp_workers_killed_cum
                .saturating_sub(s.opp_workers_killed)
        });
        self.last_obs_bases_killed_60s = prev_60s.map_or(self.opp_bases_killed_cum, |s| {
            self.opp_bases_killed_cum.saturating_sub(s.opp_bases_killed)
        });
        self.last_obs_army_val_killed_60s = prev_60s.map_or(self.opp_combat_killed_cum, |s| {
            (self.opp_combat_killed_cum - s.opp_combat_killed_val).max(0.0)
        });
        self.last_own_army_lost_60s = prev_60s.map_or(self.own_army_lost_cum, |s| {
            (self.own_army_lost_cum - s.own_army_lost_val).max(0.0)
        });
        self.last_own_workers_lost_60s = prev_60s.map_or(self.own_workers_lost_cum, |s| {
            self.own_workers_lost_cum.saturating_sub(s.own_workers_lost)
        });
        self.last_delta_own_army_val_60s =
            own_army_val - prev_60s.map_or(own_army_val, |s| s.own_army_val);
        self.last_fwd_own_loss_60s = prev_60s.map_or(self.fwd_own_loss_cum, |s| {
            (self.fwd_own_loss_cum - s.fwd_own_loss_val).max(0.0)
        });
        self.last_fwd_obs_kill_60s = prev_60s.map_or(self.fwd_obs_kill_cum, |s| {
            (self.fwd_obs_kill_cum - s.fwd_obs_kill_val).max(0.0)
        });

        // 19..26: own military & flow
        x[19] = (own_army_val / 5000.0).min(3.0);
        x[20] = (own_aa_val / own_army_val.max(1.0)).clamp(0.0, 1.0);
        x[21] = (detectors as f32 / 4.0).min(1.0);
        x[22] = (world.upgrades.len() as f32 / 10.0).min(1.0);
        x[23] = (((own_army_val + 250.0) / (seen_enemy_army_val + 250.0)).ln()).tanh();
        x[24] = (home_threat_val / 2000.0).min(3.0);
        x[25] = (recent_worker_losses as f32 / 10.0).min(2.0);
        x[26] = ((opp_army_lost_30s - own_army_lost_30s) / 2000.0).clamp(-1.5, 1.5);

        // 27..39: partial-obs opponent & scouting
        x[27] = (seen_enemy_bases as f32 / 5.0).min(2.0);
        x[28] = (seen_enemy_army_val / 5000.0).min(3.0);
        x[29] = (seen_enemy_workers as f32 / 80.0).min(1.5);
        x[30] = ((seen_air_unit_val + 150.0 * seen_air_tech_bldgs as f32) / 2000.0).min(2.0);
        x[31] = if self.seen_cloak_burrow { 1.0 } else { 0.0 };
        x[32] = (seen_static_def_val / 1500.0).min(2.0);
        x[33] = (min_enemy_dist / 120.0).min(1.0);
        x[34] = (now.saturating_sub(self.last_saw_any_enemy_tick) as f32 / 2688.0).min(1.0);
        x[35] = if self.seen_nat_present {
            1.0
        } else if self.seen_nat_absent {
            -1.0
        } else {
            0.0
        };
        x[36] = if self.seen_third_by_6m { 1.0 } else { 0.0 };
        x[37] = 1.0;
        x[38] = if self.seen_enemy_tier >= 2 { 1.0 } else { 0.0 };
        x[39] = if self.seen_enemy_tier >= 3 { 1.0 } else { 0.0 };

        // 40..47: rolling 30s deltas & alerts
        let own_total_bases = (bases_ready + bases_pending) as f32;
        let own_army_30s_ago = prev_30s.map_or(own_army_val, |s| s.own_army_val);
        let own_bases_30s_ago = prev_30s.map_or(own_total_bases, |s| s.own_total_bases);
        let seen_enemy_30s_ago = prev_30s.map_or(seen_enemy_army_val, |s| s.seen_enemy_army_val);

        x[40] = ((own_army_val - own_army_30s_ago) / 2000.0).clamp(-1.5, 1.5);
        x[41] = ((own_total_bases - own_bases_30s_ago) / 2.0).clamp(-1.0, 1.0);
        x[42] = ((seen_enemy_army_val - seen_enemy_30s_ago) / 2000.0).clamp(-1.5, 1.5);
        x[43] = if self.is_rush_profile && now >= 8064 {
            1.0
        } else {
            0.0
        };
        x[44] = if world.minerals >= 800 && world.food_used < 190 {
            1.0
        } else {
            0.0
        };
        x[45] = if supply_free <= 0.0 && world.food_used < 196 {
            1.0
        } else {
            0.0
        };
        x[46] = if world.food_used >= 190 {
            0.0
        } else {
            (1.0 - (own_army_val - own_army_30s_ago) / (prod_sites as f32 * 120.0).max(300.0))
                .clamp(0.0, 1.0)
        };
        x[47] = if home_threat_val > 0.0 || recent_worker_losses > 0 {
            1.0
        } else {
            0.0
        };

        // Push snapshot if >= step_loops since last stored snapshot (keep >=60s rolling buffer).
        let push_due = self
            .history
            .back()
            .is_none_or(|last| now.saturating_sub(last.tick) >= MACRO_META_STEP_LOOPS);
        if push_due {
            self.history.push_back(Snapshot30s {
                tick: now,
                own_army_val,
                own_total_bases,
                seen_enemy_army_val,
                own_workers_lost: self.own_workers_lost_cum,
                own_army_lost_val: self.own_army_lost_cum,
                opp_army_lost_val: self.opp_army_lost_cum,
                opp_workers_killed: self.opp_workers_killed_cum,
                opp_bases_killed: self.opp_bases_killed_cum,
                opp_combat_killed_val: self.opp_combat_killed_cum,
                fwd_own_loss_val: self.fwd_own_loss_cum,
                fwd_obs_kill_val: self.fwd_obs_kill_cum,
            });
            while self.history.len() > 20 {
                self.history.pop_front();
            }
        }
        x
    }

    /// Compute the exact 60-dim `macro_meta_v3` feature vector (`0..59`, #383 + #389).
    pub fn extract_features_v3(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
    ) -> [f32; MACRO_META_V3_FEAT_DIM] {
        let base48 = self.extract_features(world, data, structures);
        let mut x = [0.0_f32; MACRO_META_V3_FEAT_DIM];
        x[..MACRO_META_FEAT_DIM].copy_from_slice(&base48);

        let mut own_workers = 0u32;
        let mut own_prod_sites = 0u32;
        let mut own_army_val = 0.0_f32;
        let mut own_army_supply = 0.0_f32;
        let mut own_static_all = 0u32;
        let mut own_ground_sustain = 0u32;
        let mut own_aa_radar = 0u32;

        for (&tag, u) in &world.allies {
            if u.health <= 0.0
                || u.hallucination
                || world.dead_units.contains(&tag)
                || u.progress < 1.0
            {
                continue;
            }
            if is_worker_kind(u.kind) {
                own_workers += 1;
            }
            if is_prod_struct_kind(u.kind) {
                own_prod_sites += 1;
            }
            if is_static_def_kind(u.kind) {
                own_static_all += 1;
            }
            if is_ground_sustain_static_kind(u.kind) {
                own_ground_sustain += 1;
            }
            if is_aa_radar_static_kind(u.kind) {
                own_aa_radar += 1;
            }
            if is_combat_unit(u, data) {
                own_army_val += unit_cost_val(u.kind, data);
                own_army_supply += data
                    .units
                    .get(&u.kind)
                    .map_or(1.0, |k| k.food_required.max(0.5));
            }
        }
        let seen_enemy_static_cnt = structures
            .records()
            .filter(|r| is_static_def_kind(r.kind))
            .count() as f32;

        let supply_used = world.food_used as f32;
        // 48..55: 8 endgame features (#383)
        x[48] = map_remaining_res_ratio.clamp(0.0, 1.0);
        x[49] = (own_workers as f32 / supply_used.max(1.0)).clamp(0.0, 1.0);
        x[50] = ((own_army_val / own_army_supply.max(1.0)) / 100.0).min(2.0);
        x[51] = ((1.0 + world.minerals as f32 / 500.0).ln() / 3.0).min(1.5);
        x[52] = ((1.0 + world.vespene as f32 / 500.0).ln() / 3.0).min(1.5);
        x[53] = (own_static_all as f32 / 12.0).min(2.0);
        x[54] =
            (own_prod_sites as f32 / ((200.0 - supply_used.min(195.0)) / 4.0).max(4.0)).min(2.0);
        x[55] = if world.food_used >= 185 {
            1.0
        } else if world.tick >= 20160 {
            0.5
        } else {
            0.0
        };
        // 56..59: 4 tactical structure/transit features (#389)
        x[56] = (own_ground_sustain as f32 / 8.0).min(2.0);
        x[57] = (own_aa_radar as f32 / 8.0).min(2.0);
        x[58] = (seen_enemy_static_cnt / 8.0).min(2.0);
        x[59] = if self.seen_enemy_transit_tech {
            1.0
        } else {
            0.0
        };
        x
    }

    /// Compute the exact 74-dim `macro_meta_v4` feature vector (`0..73`, W11-v3.1).
    pub fn extract_features_v4(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
    ) -> [f32; MACRO_META_V4_FEAT_DIM] {
        let base60 = self.extract_features_v3(world, data, structures, map_remaining_res_ratio);
        let mut x = [0.0_f32; MACRO_META_V4_FEAT_DIM];
        x[..MACRO_META_V3_FEAT_DIM].copy_from_slice(&base60);

        let now = world.tick;
        let decay = |last: Option<u32>| -> f32 {
            last.map_or(0.0, |t| {
                (1.0 - (now.saturating_sub(t) as f32) / 2688.0).clamp(0.0, 1.0)
            })
        };
        let enemy_main_fresh = decay(self.last_seen_opp_main);
        let enemy_nat_fresh = decay(self.last_seen_opp_nat);
        let mean_enemy_exp_fresh = if self.last_seen_opp_exps.is_empty() {
            enemy_nat_fresh
        } else {
            let sum: f32 = self.last_seen_opp_exps.iter().map(|&t| decay(t)).sum();
            (sum / self.last_seen_opp_exps.len() as f32).clamp(0.0, 1.0)
        };

        // 60..63: Fog-of-war intel freshness & map vision
        x[60] = enemy_main_fresh;
        x[61] = enemy_nat_fresh;
        x[62] = mean_enemy_exp_fresh;

        let own_halls: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| {
                is_townhall_kind(u.kind)
                    && u.health > 0.0
                    && u.progress >= 1.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .map(|u| (u.x, u.y))
            .collect();
        let main_dist = match (self.own_home, self.enemy_main) {
            (Some(a), Some(b)) => (a.0 - b.0).hypot(a.1 - b.1).max(1.0),
            _ => 120.0,
        };
        let mut vis_score = 0.0_f32;
        let mut active_gas_geysers = 0u32;
        let mut reports_gas = false;
        let mut oc_pf_cnt = 0u32;
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || world.dead_units.contains(&tag) {
                continue;
            }
            if is_gas_struct_kind(u.kind) && u.progress >= 0.999 && u.vespene_contents > 0 {
                reports_gas = true;
            }
        }
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || world.dead_units.contains(&tag) {
                continue;
            }
            let min_hall_d = own_halls
                .iter()
                .map(|&(hx, hy)| (u.x - hx).hypot(u.y - hy))
                .fold(f32::INFINITY, f32::min);
            if matches!(
                u.kind,
                12..=17 | 25 | 49 | 56 | 82 | 129 | 495 | 801 | 1911 | 1912
            ) || (u.kind == 78 && u.hallucination)
            {
                vis_score += 1.0;
            } else if u.kind == 106 && min_hall_d > 22.0 {
                vis_score += 0.75;
            } else if matches!(u.kind, 19 | 47 | 60) && u.progress >= 1.0 && min_hall_d > 18.0 {
                vis_score += 1.0;
            } else if !u.hallucination
                && matches!(
                    u.kind,
                    48 | 49 | 53 | 73 | 78 | 84 | 105 | 119 | 311 | 498 | 500
                )
                && self
                    .enemy_main
                    .is_some_and(|(mx, my)| (u.x - mx).hypot(u.y - my) < 0.70 * main_dist)
            {
                vis_score += 0.5;
            }

            if u.hallucination || u.progress < 1.0 {
                continue;
            }
            if is_gas_struct_kind(u.kind)
                && (u.vespene_contents > 0 || (!reports_gas && u.ideal_harvesters > 0))
            {
                active_gas_geysers = active_gas_geysers.saturating_add(1);
            }
            if matches!(u.kind, 130 | 132 | 134) {
                oc_pf_cnt = oc_pf_cnt.saturating_add(1);
            }
        }
        x[63] = (vis_score / 8.0).min(1.0);

        // 64..67: Endgame eco state (active mining bases, depleted fraction, active gas, OC/PF)
        let bases_ready = own_halls.len() as u32;
        let has_neutral_minerals = world.neutral.values().any(|u| u.mineral_contents > 0);
        let active_mining_bases = if has_neutral_minerals {
            own_halls
                .iter()
                .filter(|&&(hx, hy)| {
                    world.neutral.values().any(|p| {
                        p.mineral_contents > 0
                            && !world.dead_units.contains(&p.tag)
                            && (p.x - hx).hypot(p.y - hy) <= 12.0
                    })
                })
                .count() as u32
        } else {
            bases_ready
        };
        x[64] = (active_mining_bases as f32 / 8.0).min(2.0);
        x[65] = if bases_ready > 0 {
            (bases_ready.saturating_sub(active_mining_bases) as f32 / bases_ready as f32)
                .clamp(0.0, 1.0)
        } else {
            0.0
        };
        x[66] = (active_gas_geysers as f32 / 12.0).min(2.0);
        x[67] = (oc_pf_cnt as f32 / 8.0).min(2.0);

        // 68..73: Seen-enemy composition mix fractions (6 buckets)
        let mut total_e = 0.0_f32;
        let mut buckets = [0.0_f32; 6];
        for eu in self.seen_enemy_mobile.values() {
            if eu.is_worker || eu.is_static_def {
                continue;
            }
            total_e += eu.value;
            if let Some(b) = enemy_comp_bucket(eu.kind) {
                buckets[b] += eu.value;
            }
        }
        if total_e > 0.0 {
            for (k, &cv) in buckets.iter().enumerate() {
                x[68 + k] = (cv / total_e).clamp(0.0, 1.0);
            }
        }
        x
    }

    /// Compute the exact 90-dim `macro_meta_v5` feature vector (`0..89`, W16-v3.6),
    /// matching `pro_macro_extract.py` bit-for-bit on slots `74..89`.
    pub fn extract_features_v5(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
    ) -> [f32; MACRO_META_V5_FEAT_DIM] {
        let base74 = self.extract_features_v4(world, data, structures, map_remaining_res_ratio);
        let mut x = [0.0_f32; MACRO_META_V5_FEAT_DIM];
        x[..MACRO_META_V4_FEAT_DIM].copy_from_slice(&base74);

        // 74..83: Continuous own-strategy commitment features (matching `pro_macro_extract.py`).
        let mut own_cnt: HashMap<u32, u32> = HashMap::new();
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            *own_cnt.entry(u.kind).or_insert(0) += 1;
        }
        let oc = |k: u32| -> f32 { own_cnt.get(&k).copied().unwrap_or(0) as f32 };

        match self.own_race {
            WorkerRace::Terran => {
                let t_rax = oc(21) + oc(46);
                let t_fac = oc(27) + oc(43);
                let t_sp = oc(28) + oc(44);
                let t_prod_tot = (t_rax + t_fac + t_sp).max(1.0);
                x[MM_OWN_BIO_RAX_FRAC] = t_rax / t_prod_tot;
                x[MM_OWN_MECH_FAC_FRAC] = t_fac / t_prod_tot;
                x[MM_OWN_STARPORT_FRAC] = t_sp / t_prod_tot;
            }
            WorkerRace::Protoss => {
                let p_sg_u = oc(495) + oc(78) + oc(80) + oc(79) + oc(496);
                let p_rb_u = oc(83) + oc(4) + oc(694);
                x[MM_OWN_STARGATE_COMMIT] = ((oc(67) + oc(64) + 0.25 * p_sg_u) / 2.0).min(1.0);
                x[MM_OWN_ROBO_COMMIT] = ((oc(71) + oc(70) + 0.25 * p_rb_u) / 2.0).min(1.0);
                x[MM_OWN_TWILIGHT_COMMIT] = ((oc(65) + oc(68) + oc(69)) / 2.0).min(1.0);
            }
            WorkerRace::Zerg => {
                let z_rr = oc(110) + oc(118) + oc(688) + oc(690);
                let z_lb = 0.20 * (oc(9) + oc(115)) + 0.05 * (oc(105) + oc(119));
                let z_hl = oc(107) + oc(117) + oc(502) + oc(503);
                let z_sp = oc(108) + oc(112) + oc(114);
                x[MM_OWN_ROACH_COMMIT] = ((oc(97) + 0.15 * z_rr) / 2.0).min(1.0);
                x[MM_OWN_LING_BANE_COMMIT] = ((oc(96) + z_lb) / 2.0).min(1.0);
                x[MM_OWN_HYDRA_LURKER_COMMIT] = ((oc(91) + oc(504) + 0.20 * z_hl) / 2.0).min(1.0);
                x[MM_OWN_SPIRE_COMMIT] = ((oc(92) + oc(102) + 0.20 * z_sp) / 2.0).min(1.0);
            }
        }

        // 84..87: Observed opponent tech-path commitment flags (strict partial-obs).
        let mut seen_s_cnt: HashMap<u32, u32> = HashMap::new();
        let mut counted_struct_tags: HashSet<u64> = HashSet::new();
        for rec in structures.records() {
            counted_struct_tags.insert(rec.tag);
            *seen_s_cnt.entry(rec.kind).or_insert(0) += 1;
        }
        for (&tag, e) in &world.enemies {
            if e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&tag)
                && !counted_struct_tags.contains(&tag)
                && data.units.get(&e.kind).is_some_and(|k| k.structure)
            {
                *seen_s_cnt.entry(e.kind).or_insert(0) += 1;
            }
        }
        let mut seen_m_cnt: HashMap<u32, u32> = HashMap::new();
        let mut seen_e_air_val = 0.0_f32;
        let mut seen_e_mech_robo_val = 0.0_f32;
        for eu in self.seen_enemy_mobile.values() {
            if eu.is_worker || eu.is_static_def {
                continue;
            }
            *seen_m_cnt.entry(eu.kind).or_insert(0) += 1;
            if eu.is_air {
                seen_e_air_val += eu.value;
            }
            if enemy_comp_bucket(eu.kind) == Some(2) {
                seen_e_mech_robo_val += eu.value;
            }
        }
        let sc = |k: u32| -> u32 { seen_s_cnt.get(&k).copied().unwrap_or(0) };
        let mc = |k: u32| -> u32 { seen_m_cnt.get(&k).copied().unwrap_or(0) };

        let seen_opp_air_sg = sc(67) > 0
            || sc(64) > 0
            || sc(28) + sc(44) >= 2
            || sc(30) > 0
            || sc(92) > 0
            || sc(102) > 0
            || seen_e_air_val >= 300.0;
        let seen_opp_mech_robo = sc(27) + sc(43) >= 2
            || sc(70) > 0
            || sc(97) > 0
            || seen_e_mech_robo_val >= 400.0
            || mc(110) + mc(118) + mc(688) + mc(690) >= 4;
        let seen_opp_twilight_bane = sc(65) > 0
            || sc(69) > 0
            || sc(68) > 0
            || sc(96) > 0
            || sc(26) > 0
            || mc(311) >= 4
            || mc(9) + mc(115) >= 3
            || mc(76) > 0
            || mc(75) > 0
            || mc(50) > 0;
        let seen_opp_siege_lurker_sh = sc(504) > 0
            || sc(94) > 0
            || mc(33) + mc(32) >= 2
            || mc(502) + mc(503) > 0
            || mc(494) + mc(493) > 0
            || mc(689) + mc(734) > 0
            || mc(4) > 0
            || mc(694) > 0;

        x[MM_SEEN_OPP_AIR_OR_SG_COMMIT] = if seen_opp_air_sg { 1.0 } else { 0.0 };
        x[MM_SEEN_OPP_MECH_OR_ROBO_COMMIT] = if seen_opp_mech_robo { 1.0 } else { 0.0 };
        x[MM_SEEN_OPP_TWILIGHT_OR_BANE_COMMIT] = if seen_opp_twilight_bane { 1.0 } else { 0.0 };
        x[MM_SEEN_OPP_SIEGE_LURKER_SH_COMMIT] = if seen_opp_siege_lurker_sh { 1.0 } else { 0.0 };

        // 88..89: Random-race awareness & phase-normalized main staleness.
        x[MM_ENEMY_RACE_KNOWN_FLAG] = if self.enemy_race.is_some() { 1.0 } else { 0.0 };
        x[MM_PHASE_NORM_MAIN_STALENESS] = phase_norm_main_staleness(x[60], world.tick);
        x
    }

    /// Compute the exact 98-dim `macro_meta_v6` feature vector (`0..97`, W21),
    /// matching `pro_macro_extract.py` slot-for-slot on `90..97`.
    pub fn extract_features_v6(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
    ) -> [f32; MACRO_META_V6_FEAT_DIM] {
        let base90 = self.extract_features_v5(world, data, structures, map_remaining_res_ratio);
        let mut x = [0.0_f32; MACRO_META_V6_FEAT_DIM];
        x[..MACRO_META_V5_FEAT_DIM].copy_from_slice(&base90);

        let mut own_halls: Vec<(f32, f32)> = Vec::new();
        let mut own_workers = 0u32;
        let mut own_prod_sites = 0u32;
        let mut own_tech_tier = 1u8;
        let mut reports_gas = false;
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if is_gas_struct_kind(u.kind) && u.progress >= 0.999 && u.vespene_contents > 0 {
                reports_gas = true;
            }
            let tier = tech_tier_of_kind(u.kind);
            if tier > own_tech_tier {
                own_tech_tier = tier;
            }
            if u.progress < 1.0 {
                continue;
            }
            if is_townhall_kind(u.kind) {
                own_halls.push((u.x, u.y));
            }
            if is_worker_kind(u.kind) {
                own_workers += 1;
            }
            if is_prod_struct_kind(u.kind) {
                own_prod_sites += 1;
            }
        }
        let mut act_gas_now = 0u32;
        for (&tag, u) in &world.allies {
            if u.health <= 0.0
                || u.hallucination
                || u.progress < 1.0
                || world.dead_units.contains(&tag)
            {
                continue;
            }
            if is_gas_struct_kind(u.kind)
                && (u.vespene_contents > 0 || (!reports_gas && u.ideal_harvesters > 0))
            {
                act_gas_now += 1;
            }
        }
        let own_bases_ready = own_halls.len() as u32;
        let has_neutral_minerals = world.neutral.values().any(|u| u.mineral_contents > 0);
        let act_bases_now = if has_neutral_minerals {
            own_halls
                .iter()
                .filter(|&&(hx, hy)| {
                    world.neutral.values().any(|p| {
                        p.mineral_contents > 0
                            && !world.dead_units.contains(&p.tag)
                            && (p.x - hx).hypot(p.y - hy) <= 12.0
                    })
                })
                .count() as u32
        } else {
            own_bases_ready
        };

        let mut seen_e_army_val = 0.0_f32;
        let mut seen_e_air_val = 0.0_f32;
        for eu in self.seen_enemy_mobile.values() {
            if eu.is_worker || eu.is_static_def {
                continue;
            }
            seen_e_army_val += eu.value;
            if eu.is_air {
                seen_e_air_val += eu.value;
            }
        }
        let upgs_done = world.upgrades.len() as u32;
        let mins = world.minerals as f32;
        let gas = world.vespene as f32;

        x[MM_OWN_REM_GAS_PATCHES_NORM] =
            (act_gas_now as f32 / (2.0 * act_bases_now.max(1) as f32).max(2.0)).min(1.5);
        x[MM_ACTIVE_PROD_BUILDINGS_NORM] = (own_prod_sites as f32 / 12.0).min(2.0);
        x[MM_OWN_COMPLETED_TECH_TIER_NORM] =
            ((0.25 * own_tech_tier as f32 + 0.05 * upgs_done.min(10) as f32) / 1.25).min(1.0);
        x[MM_ENEMY_AIR_TO_GROUND_SUPPLY_RATIO] = if seen_e_army_val > 1e-6 {
            (seen_e_air_val / seen_e_army_val.max(1.0)).min(1.0)
        } else {
            0.0
        };
        x[MM_OWN_WORKER_TO_ACTIVE_BASE_RATIO] =
            (own_workers as f32 / (16.0 * act_bases_now.max(1) as f32).max(16.0)).min(2.0);
        x[MM_MINED_OUT_BASES_COUNT_NORM] =
            (own_bases_ready.saturating_sub(act_bases_now) as f32 / 4.0).min(1.5);
        x[MM_RECENT_ARMY_TRADE_30S] = (self.last_army_trade_diff_30s / 1000.0).tanh();
        x[MM_GAS_BANK_TO_MIN_RATIO] = gas / (mins + gas).max(200.0);
        x
    }

    /// Compute the exact 109-dim `macro_meta_v7` feature vector (`0..108`, W27),
    /// matching `pro_macro_extract.py` slot-for-slot on `98..108` (#716).
    pub fn extract_features_v7(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
        lagged_posture: ([f32; NUM_POSTURES], f32),
    ) -> [f32; MACRO_META_V7_FEAT_DIM] {
        let base98 = self.extract_features_v6(world, data, structures, map_remaining_res_ratio);
        let mut x = [0.0_f32; MACRO_META_V7_FEAT_DIM];
        x[..MACRO_META_V6_FEAT_DIM].copy_from_slice(&base98);

        let mut own_queens_ready = 0u32;
        let mut own_total_halls = 0u32;
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if is_townhall_kind(u.kind) {
                own_total_halls = own_total_halls.saturating_add(1);
            }
            if self.own_race == WorkerRace::Zerg && matches!(u.kind, 126 | 125) && u.progress >= 1.0
            {
                own_queens_ready = own_queens_ready.saturating_add(1);
            }
        }
        x[MM_OWN_ZERG_QUEENS_NORM] = (own_queens_ready as f32 / 12.0).min(2.0);
        x[MM_OWN_TOTAL_HALLS_NORM] = (own_total_halls as f32 / 8.0).min(2.0);
        x[MM_OBS_ENEMY_WORKERS_KILLED_60S] =
            (self.last_obs_workers_killed_60s as f32 / 8.0).min(2.0);
        x[MM_OBS_ENEMY_BASES_KILLED_60S] = (self.last_obs_bases_killed_60s as f32 / 2.0).min(2.0);
        x[MM_OBS_ENEMY_ARMY_VAL_KILLED_60S] = (self.last_obs_army_val_killed_60s / 2000.0).min(3.0);
        let (prev_posture, time_in_posture) = lagged_posture;
        x[MM_PREV_POSTURE_0..=MM_PREV_POSTURE_4].copy_from_slice(&prev_posture);
        x[MM_TIME_IN_POSTURE_NORM] = if time_in_posture.is_finite() {
            time_in_posture.clamp(0.0, 1.0)
        } else {
            0.0
        };
        x
    }

    /// Compute the exact 114-dim `macro_meta_v8` feature vector (`0..113`, W29),
    /// matching `pro_macro_extract.py` 1:1 on fight-condition slots `109..113` (#738).
    pub fn extract_features_v8(
        &mut self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
        lagged_posture: ([f32; NUM_POSTURES], f32),
    ) -> [f32; MACRO_META_V8_FEAT_DIM] {
        let base109 = self.extract_features_v7(
            world,
            data,
            structures,
            map_remaining_res_ratio,
            lagged_posture,
        );
        let mut x = [0.0_f32; MACRO_META_V8_FEAT_DIM];
        x[..MACRO_META_V7_FEAT_DIM].copy_from_slice(&base109);

        let home_xy = self.own_home.unwrap_or((0.0, 0.0));
        let opp_xy = self.enemy_main;

        // Canonical own_front: value-weighted centroid of own live mobile combat units (fallback: own_home).
        let mut own_w_sum = 0.0_f32;
        let mut own_wx = 0.0_f32;
        let mut own_wy = 0.0_f32;
        for (&tag, u) in &world.allies {
            if u.health <= 0.0
                || u.hallucination
                || world.dead_units.contains(&tag)
                || is_static_def_kind(u.kind)
                || !is_combat_unit(u, data)
            {
                continue;
            }
            let val = unit_cost_val(u.kind, data);
            if val > 0.0 {
                own_w_sum += val;
                own_wx += val * u.x;
                own_wy += val * u.y;
            }
        }
        let (own_fx, own_fy) = if own_w_sum > 0.0 {
            (own_wx / own_w_sum, own_wy / own_w_sum)
        } else {
            home_xy
        };

        // Canonical enemy_front: value-weighted centroid of seen enemy mobile combat units
        // within 28.0t of own_front (fallback: nearest seen enemy mobile combat unit).
        let mut ef_w_sum = 0.0_f32;
        let mut ef_wx = 0.0_f32;
        let mut ef_wy = 0.0_f32;
        let mut nearest_e_d2 = f32::INFINITY;
        let mut nearest_e_xy: Option<(f32, f32)> = None;
        let win_r2 = FRONT_ENEMY_WINDOW_RADIUS * FRONT_ENEMY_WINDOW_RADIUS;
        for (&tag, eu) in &self.seen_enemy_mobile {
            if world.dead_units.contains(&tag)
                || self.seen_enemy_dead.contains(&tag)
                || eu.is_worker
                || eu.is_static_def
                || eu.value <= 0.0
            {
                continue;
            }
            let dx = eu.x - own_fx;
            let dy = eu.y - own_fy;
            let d2 = dx * dx + dy * dy;
            if d2 < nearest_e_d2 {
                nearest_e_d2 = d2;
                nearest_e_xy = Some((eu.x, eu.y));
            }
            if d2 <= win_r2 {
                ef_w_sum += eu.value;
                ef_wx += eu.value * eu.x;
                ef_wy += eu.value * eu.y;
            }
        }
        let enemy_front = if ef_w_sum > 0.0 {
            Some((ef_wx / ef_w_sum, ef_wy / ef_w_sum))
        } else {
            nearest_e_xy
        };

        let own_is_zerg = self.own_race == WorkerRace::Zerg;
        let opp_is_zerg = self.enemy_race == Some(Sc2Race::Zerg);

        let pt_covered_by_source = |px: f32, py: f32, sx: f32, sy: f32, radius: f32| -> bool {
            let dx = px - sx;
            let dy = py - sy;
            if dx * dx + dy * dy > radius * radius {
                return false;
            }
            match (map.elevation(px, py), map.elevation(sx, sy)) {
                (Some(pt_e), Some(src_e)) => pt_e <= src_e.saturating_add(CREEP_CLIFF_MAX_CLIMB_U8),
                _ => true,
            }
        };

        // Collect own active creep sources (completed Hatch/Lair/Hive/Tumor/Nydus or starting Hatch).
        let mut own_creep_sources: Vec<(f32, f32, f32)> = Vec::new();
        if own_is_zerg {
            for (&tag, u) in &world.allies {
                if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                    continue;
                }
                if let Some(rad) = creep_source_radius(u.kind) {
                    let active = u.progress >= 1.0 || matches!(u.kind, 137);
                    if active {
                        own_creep_sources.push((u.x, u.y, rad));
                    }
                }
            }
        }

        // Collect strictly fog-seen enemy creep sources (visible enemies + remembered structures).
        let mut seen_enemy_creep_sources: Vec<(f32, f32, f32)> = Vec::new();
        if opp_is_zerg {
            let mut seen_tags: HashSet<u64> = HashSet::new();
            for (&tag, e) in &world.enemies {
                if e.health <= 0.0
                    || e.hallucination
                    || world.dead_units.contains(&tag)
                    || self.seen_enemy_dead.contains(&tag)
                {
                    continue;
                }
                if let Some(rad) = creep_source_radius(e.kind)
                    && (e.progress >= 1.0 || matches!(e.kind, 137))
                    && seen_tags.insert(tag)
                {
                    seen_enemy_creep_sources.push((e.x, e.y, rad));
                }
            }
            for rec in structures.records() {
                if world.dead_units.contains(&rec.tag) || self.seen_enemy_dead.contains(&rec.tag) {
                    continue;
                }
                if let Some(rad) = creep_source_radius(rec.kind)
                    && seen_tags.insert(rec.tag)
                {
                    seen_enemy_creep_sources.push((rec.x, rec.y, rad));
                }
            }
        }

        // 109: front_on_own_creep_flag
        let front_on_own_creep = if !own_is_zerg {
            0.0
        } else if !opp_is_zerg {
            if world.on_creep(own_fx, own_fy) {
                1.0
            } else {
                0.0
            }
        } else if own_creep_sources
            .iter()
            .any(|&(sx, sy, r)| pt_covered_by_source(own_fx, own_fy, sx, sy, r))
        {
            1.0
        } else {
            0.0
        };

        // 110: front_on_enemy_creep_flag
        let front_on_enemy_creep = if !opp_is_zerg {
            0.0
        } else if !own_is_zerg {
            if world.on_creep(own_fx, own_fy) {
                1.0
            } else {
                0.0
            }
        } else if seen_enemy_creep_sources
            .iter()
            .any(|&(sx, sy, r)| pt_covered_by_source(own_fx, own_fy, sx, sy, r))
        {
            1.0
        } else {
            0.0
        };

        // 111: own_creep_forward_reach_norm & 112: seen_enemy_creep_reach_norm
        let (own_creep_reach, seen_enemy_creep_reach) = if let Some((ox, oy)) = opp_xy {
            let (hx, hy) = home_xy;
            let vx = ox - hx;
            let vy = oy - hy;
            let main_dist = vx.hypot(vy);
            if main_dist > 1e-3 {
                let ux = vx / main_dist;
                let uy = vy / main_dist;
                let own_r = if own_is_zerg {
                    let mut best = 0.0_f32;
                    for &(sx, sy, rad) in &own_creep_sources {
                        let proj = (sx - hx) * ux + (sy - hy) * uy + rad;
                        best = best.max(proj / main_dist);
                    }
                    best.clamp(0.0, 1.0)
                } else {
                    0.0
                };
                let opp_r = if opp_is_zerg {
                    let e_ux = -ux;
                    let e_uy = -uy;
                    let mut best = 0.0_f32;
                    for &(sx, sy, rad) in &seen_enemy_creep_sources {
                        let proj = (sx - ox) * e_ux + (sy - oy) * e_uy + rad;
                        best = best.max(proj / main_dist);
                    }
                    if !own_is_zerg {
                        let perp_x = -e_uy;
                        let perp_y = e_ux;
                        for s_idx in 1..=CREEP_REACH_CORRIDOR_STEPS {
                            let frac = s_idx as f32 / CREEP_REACH_CORRIDOR_STEPS as f32;
                            if frac <= best {
                                continue;
                            }
                            let bx = ox + (hx - ox) * frac;
                            let by = oy + (hy - oy) * frac;
                            for lat in CREEP_REACH_LATERAL_OFFSETS {
                                let px = bx + perp_x * lat;
                                let py = by + perp_y * lat;
                                if world.visibility(px, py).is_some_and(|v| v >= 1)
                                    && world.on_creep(px, py)
                                {
                                    best = best.max(frac);
                                    break;
                                }
                            }
                        }
                    }
                    if front_on_enemy_creep > 0.5 {
                        let f_proj = ((own_fx - ox) * e_ux + (own_fy - oy) * e_uy) / main_dist;
                        best = best.max(f_proj.clamp(0.0, 1.0));
                    }
                    best.clamp(0.0, 1.0)
                } else {
                    0.0
                };
                (own_r, opp_r)
            } else {
                (0.0, 0.0)
            }
        } else {
            (0.0, 0.0)
        };

        // 113: front_high_ground_adv
        let front_hg_adv = if let Some((ex, ey)) = enemy_front {
            match (map.elevation(own_fx, own_fy), map.elevation(ex, ey)) {
                (Some(ea), Some(eb)) => ((ea as f32 - eb as f32) / 32.0).clamp(-1.0, 1.0),
                _ => 0.0,
            }
        } else {
            0.0
        };

        x[MM_FRONT_ON_OWN_CREEP_FLAG] = front_on_own_creep;
        x[MM_FRONT_ON_ENEMY_CREEP_FLAG] = front_on_enemy_creep;
        x[MM_OWN_CREEP_FORWARD_REACH_NORM] = own_creep_reach;
        x[MM_SEEN_ENEMY_CREEP_REACH_NORM] = seen_enemy_creep_reach;
        x[MM_FRONT_HIGH_GROUND_ADV] = front_hg_adv;
        x
    }

    /// Compute the exact 123-dim `macro_meta_v9` feature vector (`0..122`, W32/W33),
    /// appending canonical 9-way matchup one-hot (`TvT..ZvZ`) at cols `114..122`
    /// (`0.0` across all 9 cols when `enemy_race` is unrevealed Random) (#794/#797).
    pub fn extract_features_v9(
        &mut self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
        lagged_posture: ([f32; NUM_POSTURES], f32),
    ) -> [f32; MACRO_META_V9_FEAT_DIM] {
        let base114 = self.extract_features_v8(
            world,
            map,
            data,
            structures,
            map_remaining_res_ratio,
            lagged_posture,
        );
        let mut x = [0.0_f32; MACRO_META_V9_FEAT_DIM];
        x[..MACRO_META_V8_FEAT_DIM].copy_from_slice(&base114);
        if let Some(mu) = canonical_matchup_index(self.own_race, self.enemy_race) {
            x[MM_MATCHUP_TVT + mu] = 1.0;
        }
        x
    }

    /// Compute the exact 132-dim `macro_meta_v10` feature vector (`0..131`, W34/W35 kept
    /// M5 = M-A + M-C, dropping M-B), matching `pro_macro_extract.py` + `w34_v10_v7_ablation.py`
    /// slot-for-slot on cols `123..131` (#817/#819).
    pub fn extract_features_v10(
        &mut self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        map_remaining_res_ratio: f32,
        lagged_posture: ([f32; NUM_POSTURES], f32),
    ) -> [f32; MACRO_META_V10_FEAT_DIM] {
        let base123 = self.extract_features_v9(
            world,
            map,
            data,
            structures,
            map_remaining_res_ratio,
            lagged_posture,
        );
        let mut x = [0.0_f32; MACRO_META_V10_FEAT_DIM];
        x[..MACRO_META_V9_FEAT_DIM].copy_from_slice(&base123);

        // Group M-A: 60s momentum & fight-outcome deltas (123..127)
        x[MM_OWN_ARMY_VAL_LOST_60S] = (self.last_own_army_lost_60s / 2000.0).min(3.0);
        x[MM_OWN_WORKERS_LOST_60S] = (self.last_own_workers_lost_60s as f32 / 10.0).min(2.0);
        x[MM_NET_ARMY_TRADE_60S] =
            ((self.last_obs_army_val_killed_60s - self.last_own_army_lost_60s) / 1000.0).tanh();
        x[MM_DELTA_OWN_ARMY_VAL_60S] = (self.last_delta_own_army_val_60s / 2000.0).clamp(-1.5, 1.5);
        x[MM_ATTACK_OUTCOME_PROXY_60S] =
            if (self.last_fwd_obs_kill_60s + self.last_fwd_own_loss_60s) >= 150.0 {
                ((self.last_fwd_obs_kill_60s - self.last_fwd_own_loss_60s) / 800.0).tanh()
            } else {
                0.0
            };

        // Group M-C: Terran Reactor-vs-TechLab addon state (128..131, Terran-only else 0.0)
        if self.own_race == WorkerRace::Terran {
            let mut t_rax = 0u32;
            let mut rax_r = 0u32;
            let mut rax_tl = 0u32;
            let mut fac_r = 0u32;
            let mut fac_tl = 0u32;
            let mut sp_r = 0u32;
            let mut sp_tl = 0u32;
            for (&tag, u) in &world.allies {
                if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                    continue;
                }
                match u.kind {
                    21 | 46 => t_rax += 1,
                    38 => rax_r += 1,
                    37 => rax_tl += 1,
                    40 => fac_r += 1,
                    39 => fac_tl += 1,
                    42 => sp_r += 1,
                    41 => sp_tl += 1,
                    _ => {}
                }
            }
            if t_rax > 0 {
                x[MM_OWN_RAX_REACTOR_FRAC] = (rax_r as f32 / t_rax as f32).min(1.5);
                x[MM_OWN_RAX_TECHLAB_FRAC] = (rax_tl as f32 / t_rax as f32).min(1.5);
            }
            let rax_addons = rax_r + rax_tl;
            if rax_addons > 0 {
                x[MM_OWN_RAX_REACTOR_SHARE] = rax_r as f32 / rax_addons as f32;
            }
            let fsp_addons = fac_r + fac_tl + sp_r + sp_tl;
            if fsp_addons > 0 {
                x[MM_OWN_FAC_SP_REACTOR_SHARE] = (fac_r + sp_r) as f32 / fsp_addons as f32;
            }
        }
        x
    }
}

fn creep_source_radius(kind: u32) -> Option<f32> {
    match kind {
        86 | 87 | 100 | 101 | 137 | 138 => Some(10.0),
        142 => Some(6.0),
        _ => None,
    }
}

fn enemy_comp_bucket(kind: u32) -> Option<usize> {
    match kind {
        // 0: melee_swarm
        9 | 73 | 76 | 105 | 109 | 115 | 119 | 131 | 484 => Some(0),
        // 1: ranged_bio_gate
        48 | 49 | 51 | 74 | 77 | 107 | 110 | 117 | 118 | 125 | 126 | 311 | 688 | 690 => Some(1),
        // 2: mech_robo_armored
        34 | 52 | 53 | 83 | 141 | 493 | 494 | 498 | 500 | 691 | 692 => Some(2),
        // 3: siege_splash_caster
        4 | 32 | 33 | 50 | 56 | 75 | 111 | 127 | 499 | 502 | 503 | 694 => Some(3),
        // 4: light_harass_air
        35 | 54 | 55 | 78 | 81 | 108 | 112 | 136 | 495 | 689 | 734 | 893 => Some(4),
        // 5: capital_air
        10 | 57 | 79 | 80 | 114 | 496 => Some(5),
        _ => None,
    }
}

fn is_townhall_kind(kind: u32) -> bool {
    matches!(kind, 18 | 59 | 86 | 100 | 101 | 130 | 132 | 134)
}

fn is_zerg_structure_kind(kind: u32, data: &UnitData) -> bool {
    data.units.get(&kind).is_some_and(|k| k.structure)
        && (infer_race_from_kind(kind) == Some(Sc2Race::Zerg) || matches!(kind, 137..=140 | 1995))
}

fn is_worker_kind(kind: u32) -> bool {
    matches!(kind, 45 | 84 | 104 | 116)
}

fn is_gas_struct_kind(kind: u32) -> bool {
    matches!(kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
}

fn is_prod_struct_kind(kind: u32) -> bool {
    matches!(kind, 21 | 27 | 28 | 62 | 67 | 71 | 86 | 100 | 101 | 133)
}

fn is_static_def_kind(kind: u32) -> bool {
    matches!(kind, 23 | 24 | 25 | 66 | 98 | 99 | 130 | 1910)
}

fn is_ground_sustain_static_kind(kind: u32) -> bool {
    matches!(kind, 24 | 66 | 98 | 130 | 1910)
}

fn is_aa_radar_static_kind(kind: u32) -> bool {
    matches!(kind, 23 | 25 | 99)
}

fn is_transit_tech_kind(kind: u32) -> bool {
    matches!(kind, 54 | 81 | 95 | 136 | 142 | 491 | 893)
}

fn is_detector_kind(kind: u32) -> bool {
    matches!(kind, 23 | 66 | 82 | 99 | 129 | 132 | 56 | 1911 | 1912)
}

fn is_cloak_burrow_threat_kind(kind: u32) -> bool {
    matches!(
        kind,
        26 | 50 | 55 | 69 | 76 | 115 | 118 | 119 | 127 | 498 | 500 | 502 | 503 | 504 | 690
    )
}

fn is_air_tech_building_kind(kind: u32) -> bool {
    matches!(kind, 28 | 64 | 67 | 92 | 102)
}

fn is_air_combat_tech_kind(kind: u32) -> bool {
    matches!(
        kind,
        28 | 35
            | 55
            | 57
            | 64
            | 67
            | 78
            | 79
            | 80
            | 92
            | 102
            | 108
            | 112
            | 114
            | 495
            | 496
            | 499
            | 689
            | 734
    )
}

fn tech_tier_of_kind(kind: u32) -> u8 {
    if matches!(
        kind,
        26 | 29 | 30 | 64 | 68 | 69 | 70 | 93 | 94 | 101 | 102 | 504
    ) {
        3
    } else if matches!(
        kind,
        22 | 27 | 28 | 63 | 65 | 67 | 71 | 72 | 90 | 91 | 92 | 96 | 97 | 100
    ) {
        2
    } else {
        1
    }
}

fn is_combat_unit(u: &Unit, data: &UnitData) -> bool {
    if is_worker_kind(u.kind) || is_static_def_kind(u.kind) || matches!(u.kind, 106 | 151 | 268) {
        return false;
    }
    data.units.get(&u.kind).is_some_and(|k| {
        !k.structure
            && (k.ground_range > 0.0
                || k.air_range > 0.0
                || matches!(u.kind, 54 | 56 | 75 | 81 | 82 | 111 | 129 | 694 | 499))
    })
}

fn unit_cost_val(kind: u32, data: &UnitData) -> f32 {
    data.units
        .get(&kind)
        .map_or(100.0, |k| (k.mineral_cost + k.vespene_cost) as f32)
}

pub fn race_from_unit_kind(kind: u32) -> Option<Sc2Race> {
    infer_race_from_kind(kind)
}

fn infer_race_from_kind(kind: u32) -> Option<Sc2Race> {
    match kind {
        4 | 59..=85 | 133 | 141 | 311 | 495 | 496 | 694 | 1910 => Some(Sc2Race::Protoss),
        18..=58 | 130 | 132 | 498 | 500 | 689 | 692 | 734 => Some(Sc2Race::Terran),
        86..=129 | 151 | 499 | 502..=504 | 688 => Some(Sc2Race::Zerg),
        _ => None,
    }
}

fn sigmoid(x: f32) -> f32 {
    if x >= 0.0 {
        1.0 / (1.0 + (-x).exp())
    } else {
        let e = x.exp();
        e / (1.0 + e)
    }
}

fn softmax_5(logits: &[f32; NUM_POSTURES]) -> [f32; NUM_POSTURES] {
    let max_l = logits.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    let mut out = [0.0_f32; NUM_POSTURES];
    let mut sum = 0.0_f32;
    for i in 0..NUM_POSTURES {
        let e = (logits[i] - max_l).exp();
        out[i] = e;
        sum += e;
    }
    let inv = if sum > 0.0 { 1.0 / sum } else { 1.0 };
    for v in &mut out {
        *v *= inv;
    }
    out
}

fn softmax_7(logits: &[f32; NUM_INTENTS]) -> [f32; NUM_INTENTS] {
    let max_l = logits.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    let mut out = [0.0_f32; NUM_INTENTS];
    let mut sum = 0.0_f32;
    for i in 0..NUM_INTENTS {
        let e = (logits[i] - max_l).exp();
        out[i] = e;
        sum += e;
    }
    let inv = if sum > 0.0 { 1.0 / sum } else { 1.0 };
    for v in &mut out {
        *v *= inv;
    }
    out
}

pub(crate) fn sha256_hex_pub(data: &[u8]) -> String {
    sha256_hex(data)
}

// Compact pure-Rust SHA-256 (FIPS 180-4) for model receipts with zero extra crate deps.
fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity((data.len() + 9 + 63) & !63);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (dst, add) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *dst = dst.wrapping_add(add);
        }
    }
    let mut hex = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{word:08x}");
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn synthetic_bundle() -> MacroMetaBundle {
        let lin = |out: usize, inp: usize, val: f32, bias: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: vec![bias; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut threat_head = lin(NUM_THREATS, 4, 0.0, -2.0);
        threat_head.b[0] = 1.5; // triggers cloak_or_burrow_prob > 0.55
        MacroMetaBundle {
            schema: MACRO_META_SCHEMA,
            name: MACRO_META_NAME.to_owned(),
            step_loops: MACRO_META_STEP_LOOPS,
            feature_dim: MACRO_META_FEAT_DIM,
            feature_names: (0..MACRO_META_FEAT_DIM).map(|i| format!("f{i}")).collect(),
            posture_names: vec![
                "p0".into(),
                "p1".into(),
                "p2".into(),
                "p3".into(),
                "p4".into(),
            ],
            threat_names: vec!["cloak_or_burrow".into(), "air_tech".into()],
            intent_names: (0..NUM_INTENTS).map(|i| format!("i{i}")).collect(),
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d: 4,
                loop_mid_dim: 3,
                max_loops: 4,
                pol_h: 3,
                strat_h: None,
                crit_h: 3,
                num_research: None,
                num_comp: None,
                num_intel: None,
                num_eco_targets: None,
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.01,
                min_loops: 2,
                fixedpt_eps: 0.0,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(4, MACRO_META_FEAT_DIM, 0.05, 0.1),
                pre_ln: ln(4),
                core_ln: ln(4),
                core_fc1: lin(3, 4, 0.05, 0.0),
                core_fc2: lin(4, 3, 0.05, 0.0),
                step_emb: None,
                posture_head: lin(NUM_POSTURES, 4, 0.1, 0.0),
                threat_head,
                policy_fc: lin(3, 4 + NUM_POSTURES + NUM_THREATS, 0.05, 0.1),
                policy_ln: ln(3),
                intent_head: lin(NUM_INTENTS, 3, 0.1, 0.0),
                strat_fc: None,
                strat_ln: None,
                research_head: None,
                comp_head: None,
                endgame_head: None,
                intel_head: None,
                eco_head: None,
                critic_fc: lin(3, 4 + NUM_POSTURES + NUM_THREATS, 0.05, 0.1),
                critic_ln: ln(3),
                q_head: lin(NUM_INTENTS, 3, 0.1, 0.0),
                v_head: lin(1, 3, 0.1, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                ..Default::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        }
    }

    #[test]
    fn macro_meta_opening_guard_and_adaptive_exit_work() {
        let bundle = synthetic_bundle();
        bundle.validate().expect("synthetic bundle valid");
        let x = [0.25_f32; MACRO_META_FEAT_DIM];
        let fixed = bundle.forward(&x, false);
        let adapt = bundle.forward(&x, true);
        assert_eq!(fixed.loops_used, 4);
        assert!(adapt.loops_used >= 2 && adapt.loops_used <= 4);
        assert!((adapt.reranked_intent_probs.iter().sum::<f32>() - 1.0).abs() < 1e-5);

        let mut ctrl = MacroMetaController::from_bundle(Arc::new(bundle), "deadbeef".into());
        // Strictly no-op before tick 6720 (5:00) so 24/24 opening pairs are untouched.
        assert!(!ctrl.observe(0, true, &x).active);
        assert!(!ctrl.observe(MACRO_META_MIN_TICK - 4, true, &x).active);
        // Active at tick >= 6720 and fires cloak_or_burrow detector alert.
        let adv = ctrl.observe(MACRO_META_MIN_TICK, false, &x);
        assert!(adv.active);
        assert!(adv.need_mobile_detector);
        assert!(adv.cloak_or_burrow_prob > CLOAK_BURROW_ALERT_THRESH);
    }

    #[test]
    fn macro_meta_tracker_extracts_tristate_natural_and_cloak_flags() {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff_u8; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        let mut data = UnitData::default();
        data.units.insert(
            48,
            crate::world::UnitType {
                mineral_cost: 50,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            76,
            crate::world::UnitType {
                mineral_cost: 125,
                vespene_cost: 125,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        let structures = EnemyStructureHistory::default();
        let mut tracker = MacroMetaTracker::new(
            WorkerRace::Terran,
            Some(Sc2Race::Protoss),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        tracker.set_enemy_nat_pad((120.0, 140.0));

        // Unscouted at 2:30 -> slot 35 == 0.0
        let mut w = World {
            tick: 3360,
            minerals: 900,
            food_used: 40,
            food_cap: 46,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 48,
                x: 25.0,
                y: 25.0,
                health: 45.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        tracker.observe(&w, &data, &structures);
        let f0 = tracker.extract_features(&w, &data, &structures);
        assert_eq!(f0[1], 1.0); // own_terran
        assert_eq!(f0[3], 1.0); // enemy_protoss
        assert_eq!(f0[35], 0.0); // unscouted nat
        assert_eq!(f0[44], 1.0); // floating_minerals_flag

        // Scout arrives at enemy nat pad at 2:50 (tick 3808) with no expansion -> slot 35 == -1.0
        w.tick = 3808;
        w.allies.get_mut(&1).unwrap().x = 122.0;
        w.allies.get_mut(&1).unwrap().y = 140.0;
        tracker.observe(&w, &data, &structures);
        let f1 = tracker.extract_features(&w, &data, &structures);
        assert_eq!(f1[35], -1.0);

        // Enemy expands at 3:30 (tick 4704) + hidden DT appears -> slot 35 == +1.0, slot 31 == 1.0
        w.tick = 4704;
        w.enemies.insert(
            99,
            Unit {
                tag: 99,
                kind: 59,
                x: 120.0,
                y: 140.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.hidden_enemies.insert(
            100,
            Unit {
                tag: 100,
                kind: 76,
                x: 28.0,
                y: 25.0,
                cloak: 1,
                ..Default::default()
            },
        );
        tracker.observe(&w, &data, &structures);
        let f2 = tracker.extract_features(&w, &data, &structures);
        assert_eq!(f2[35], 1.0);
        assert_eq!(f2[31], 1.0);
    }

    #[test]
    #[ignore = "requires MOTHMAN_MACRO_META_GOLDEN_DIR pointing to macro_meta_v1..v7.json + golden_vectors.json"]
    fn macro_meta_v1_golden_vectors_match_python_when_exported() {
        #[derive(Deserialize)]
        struct ExpectedFixed {
            posture_logits: Vec<f32>,
            threat_logits: Vec<f32>,
            intent_logits: Vec<f32>,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            #[serde(default)]
            research_logits: Option<Vec<f32>>,
            #[serde(default)]
            research_probs: Option<Vec<f32>>,
            #[serde(default)]
            comp_logits: Option<Vec<f32>>,
            #[serde(default)]
            comp_probs: Option<Vec<f32>>,
            #[serde(default)]
            endgame_logits: Option<Vec<f32>>,
            #[serde(default)]
            endgame_probs: Option<Vec<f32>>,
            #[serde(default)]
            intel_logits: Option<Vec<f32>>,
            #[serde(default)]
            intel_probs: Option<Vec<f32>>,
            #[serde(default)]
            eco_targets: Option<Vec<f32>>,
        }
        #[derive(Deserialize)]
        struct ExpectedAdaptive {
            loops_used: usize,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            #[serde(default)]
            research_probs: Option<Vec<f32>>,
            #[serde(default)]
            comp_probs: Option<Vec<f32>>,
            #[serde(default)]
            endgame_probs: Option<Vec<f32>>,
            #[serde(default)]
            intel_probs: Option<Vec<f32>>,
            #[serde(default)]
            eco_targets: Option<Vec<f32>>,
        }
        #[derive(Deserialize)]
        struct GoldenCase {
            #[serde(default)]
            name: String,
            x: Vec<f32>,
            expected_fixed_max: ExpectedFixed,
            expected_adaptive: ExpectedAdaptive,
        }
        #[derive(Deserialize)]
        struct GoldenFile {
            schema: u32,
            name: String,
            model_sha256: String,
            cases: Vec<GoldenCase>,
        }

        let dir = PathBuf::from(
            env::var_os("MOTHMAN_MACRO_META_GOLDEN_DIR")
                .expect("MOTHMAN_MACRO_META_GOLDEN_DIR must be set"),
        );
        let model_path = if dir.join("macro_meta_v9.json").exists() {
            dir.join("macro_meta_v9.json")
        } else if dir.join("macro_meta_v8.json").exists() {
            dir.join("macro_meta_v8.json")
        } else if dir.join("macro_meta_v7.json").exists() {
            dir.join("macro_meta_v7.json")
        } else if dir.join("macro_meta_v6.json").exists() {
            dir.join("macro_meta_v6.json")
        } else if dir.join("macro_meta_v5.json").exists() {
            dir.join("macro_meta_v5.json")
        } else if dir.join("macro_meta_v4.json").exists() {
            dir.join("macro_meta_v4.json")
        } else if dir.join("macro_meta_v3.json").exists() {
            dir.join("macro_meta_v3.json")
        } else {
            dir.join("macro_meta_v1.json")
        };
        let (bundle, sha) = MacroMetaBundle::from_file(&model_path).expect("load macro_meta json");
        if bundle.schema == MACRO_META_SCHEMA_V9 {
            let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V9
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.feature_names, expected_names,
                "Rust MACRO_FEATURE_NAMES_V9 must match macro_meta_v9.json slot-for-slot"
            );
            let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
            assert_eq!(
                bundle.matchup_names, expected_mu,
                "Rust MATCHUP_NAMES must match macro_meta_v9.json slot-for-slot"
            );
        } else if bundle.schema == MACRO_META_SCHEMA_V8 {
            let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V8
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.feature_names, expected_names,
                "Rust MACRO_FEATURE_NAMES_V8 must match macro_meta_v8.json slot-for-slot"
            );
        } else if bundle.schema == MACRO_META_SCHEMA_V7 {
            let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V7
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.feature_names, expected_names,
                "Rust MACRO_FEATURE_NAMES_V7 must match macro_meta_v7.json slot-for-slot"
            );
        } else if bundle.schema == MACRO_META_SCHEMA_V6 {
            let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.feature_names, expected_names,
                "Rust MACRO_FEATURE_NAMES_V6 must match macro_meta_v6.json slot-for-slot"
            );
        } else if bundle.schema == MACRO_META_SCHEMA_V5 {
            let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.feature_names, expected_names,
                "Rust MACRO_FEATURE_NAMES_V5 must match macro_meta_v5.json slot-for-slot"
            );
        }
        let golden: GoldenFile = serde_json::from_str(
            &fs::read_to_string(dir.join("golden_vectors.json")).expect("read golden_vectors.json"),
        )
        .expect("parse golden_vectors.json");
        assert_eq!(golden.schema, bundle.schema);
        assert_eq!(golden.name, bundle.name);
        assert_eq!(golden.model_sha256, sha);
        assert!(golden.cases.len() >= 10);

        let mut max_diff = 0.0_f32;
        let mut check = |label: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label} len mismatch");
            let d = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            max_diff = max_diff.max(d);
            assert!(d < 1e-4, "{label} max_diff {d} >= 1e-4");
        };

        for (idx, case) in golden.cases.iter().enumerate() {
            let label = if case.name.is_empty() {
                format!("case_{idx}")
            } else {
                case.name.clone()
            };
            assert_eq!(case.x.len(), bundle.feature_dim, "{label} feature len");

            let fixed = bundle.forward_slice(&case.x, false);
            assert_eq!(fixed.loops_used, bundle.dims.max_loops);
            check(
                &format!("{label}:fixed.posture_logits"),
                &fixed.posture_logits,
                &case.expected_fixed_max.posture_logits,
            );
            check(
                &format!("{label}:fixed.threat_logits"),
                &fixed.threat_logits,
                &case.expected_fixed_max.threat_logits,
            );
            check(
                &format!("{label}:fixed.intent_logits"),
                &fixed.intent_logits,
                &case.expected_fixed_max.intent_logits,
            );
            check(
                &format!("{label}:fixed.posture_probs"),
                &fixed.posture_probs,
                &case.expected_fixed_max.posture_probs,
            );
            check(
                &format!("{label}:fixed.threat_probs"),
                &fixed.threat_probs,
                &case.expected_fixed_max.threat_probs,
            );
            check(
                &format!("{label}:fixed.intent_probs"),
                &fixed.intent_probs,
                &case.expected_fixed_max.intent_probs,
            );
            check(
                &format!("{label}:fixed.q_values"),
                &fixed.q_values,
                &case.expected_fixed_max.q_values,
            );
            check(
                &format!("{label}:fixed.v_value"),
                &[fixed.v_value],
                &[case.expected_fixed_max.v_value],
            );
            check(
                &format!("{label}:fixed.reranked_intent_probs"),
                &fixed.reranked_intent_probs,
                &case.expected_fixed_max.reranked_intent_probs,
            );
            if let Some(exp) = &case.expected_fixed_max.research_logits {
                check(
                    &format!("{label}:fixed.research_logits"),
                    fixed.research_logits.as_ref().expect("research_logits"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.research_probs {
                check(
                    &format!("{label}:fixed.research_probs"),
                    fixed.research_probs.as_ref().expect("research_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.comp_logits {
                check(
                    &format!("{label}:fixed.comp_logits"),
                    fixed.comp_logits.as_ref().expect("comp_logits"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.comp_probs {
                check(
                    &format!("{label}:fixed.comp_probs"),
                    fixed.comp_probs.as_ref().expect("comp_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.endgame_logits {
                check(
                    &format!("{label}:fixed.endgame_logits"),
                    fixed.endgame_logits.as_ref().expect("endgame_logits"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.endgame_probs {
                check(
                    &format!("{label}:fixed.endgame_probs"),
                    fixed.endgame_probs.as_ref().expect("endgame_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.intel_logits {
                check(
                    &format!("{label}:fixed.intel_logits"),
                    fixed.intel_logits.as_ref().expect("intel_logits"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.intel_probs {
                check(
                    &format!("{label}:fixed.intel_probs"),
                    fixed.intel_probs.as_ref().expect("intel_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_fixed_max.eco_targets {
                check(
                    &format!("{label}:fixed.eco_targets"),
                    fixed.eco_targets.as_ref().expect("eco_targets"),
                    exp,
                );
            }

            let adapt = bundle.forward_slice(&case.x, true);
            assert_eq!(
                adapt.loops_used, case.expected_adaptive.loops_used,
                "{label}:adaptive.loops_used mismatch"
            );
            check(
                &format!("{label}:adapt.posture_probs"),
                &adapt.posture_probs,
                &case.expected_adaptive.posture_probs,
            );
            check(
                &format!("{label}:adapt.threat_probs"),
                &adapt.threat_probs,
                &case.expected_adaptive.threat_probs,
            );
            check(
                &format!("{label}:adapt.intent_probs"),
                &adapt.intent_probs,
                &case.expected_adaptive.intent_probs,
            );
            check(
                &format!("{label}:adapt.q_values"),
                &adapt.q_values,
                &case.expected_adaptive.q_values,
            );
            check(
                &format!("{label}:adapt.v_value"),
                &[adapt.v_value],
                &[case.expected_adaptive.v_value],
            );
            check(
                &format!("{label}:adapt.reranked_intent_probs"),
                &adapt.reranked_intent_probs,
                &case.expected_adaptive.reranked_intent_probs,
            );
            if let Some(exp) = &case.expected_adaptive.research_probs {
                check(
                    &format!("{label}:adapt.research_probs"),
                    adapt.research_probs.as_ref().expect("research_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_adaptive.comp_probs {
                check(
                    &format!("{label}:adapt.comp_probs"),
                    adapt.comp_probs.as_ref().expect("comp_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_adaptive.endgame_probs {
                check(
                    &format!("{label}:adapt.endgame_probs"),
                    adapt.endgame_probs.as_ref().expect("endgame_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_adaptive.intel_probs {
                check(
                    &format!("{label}:adapt.intel_probs"),
                    adapt.intel_probs.as_ref().expect("intel_probs"),
                    exp,
                );
            }
            if let Some(exp) = &case.expected_adaptive.eco_targets {
                check(
                    &format!("{label}:adapt.eco_targets"),
                    adapt.eco_targets.as_ref().expect("eco_targets"),
                    exp,
                );
            }
        }
        println!(
            "macro_meta_v{} golden parity: {} cases (fixed + adaptive loops_used), max_abs_diff = {:.3e}",
            bundle.schema,
            golden.cases.len(),
            max_diff
        );
    }

    #[test]
    fn w10_soft_spend_utility_physics_diminishing_and_balance() {
        assert_eq!(soft_spend_utility(0.0, 0.0, 2.0, 500, 500, 100, 100), 0.0);
        // Higher learned probability beats lower learned probability at identical count & cost.
        let u_high = soft_spend_utility(0.75, 0.0, 3.0, 400, 200, 100, 50);
        let u_low = soft_spend_utility(0.20, 0.0, 3.0, 400, 200, 100, 50);
        assert!(u_high > u_low * 3.0);
        // Diminishing marginal returns reduce utility cleanly as existing count grows.
        let u_first = soft_spend_utility(0.60, 0.0, 2.0, 400, 200, 100, 100);
        let u_fourth = soft_spend_utility(0.60, 4.0, 2.0, 400, 200, 100, 100);
        assert!(u_first > u_fourth * 2.5);
        // Gas-heavy bank boosts gas-heavy tech relative to mineral-only spend.
        let u_gas_tech = soft_spend_utility(0.50, 0.0, 2.0, 200, 600, 50, 150);
        let u_min_only = soft_spend_utility(0.50, 0.0, 2.0, 200, 600, 150, 0);
        assert!(u_gas_tech > u_min_only);
    }

    #[test]
    fn w11_macro_meta_v4_extracts_intel_freshness_eco_and_enemy_comp_mix() {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff_u8; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        let mut data = UnitData::default();
        data.units.insert(
            79,
            crate::world::UnitType {
                mineral_cost: 350,
                vespene_cost: 250,
                food_required: 6.0,
                ..Default::default()
            },
        );
        let structures = EnemyStructureHistory::default();
        let mut tracker = MacroMetaTracker::new(
            WorkerRace::Terran,
            Some(Sc2Race::Protoss),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        tracker
            .set_enemy_expansion_pads(Some((120.0, 140.0)), vec![(120.0, 140.0), (100.0, 130.0)]);

        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        // 2 ready Orbitals: one with active minerals, one mined out (50% depleted)
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 132,
                x: 20.0,
                y: 20.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 132,
                x: 45.0,
                y: 25.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.neutral.insert(
            10,
            Unit {
                tag: 10,
                kind: 341,
                x: 47.0,
                y: 25.0,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        // Active gas geyser + Sensor Tower (25)
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 20,
                x: 46.0,
                y: 27.0,
                health: 500.0,
                progress: 1.0,
                vespene_contents: 1800,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 25,
                x: 50.0,
                y: 30.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Allied Scanner Sweep (id=6, alliance=1) on enemy main refreshes enemy_main_freshness!
        w.effects.push(crate::world::Effect {
            id: 6,
            positions: vec![(140.0, 140.0)],
            owner: 1,
            alliance: 1,
            radius: 13.0,
        });
        // Observed enemy Carrier (79) lights capital_air bucket (slot 73)
        w.enemies.insert(
            99,
            Unit {
                tag: 99,
                kind: 79,
                x: 135.0,
                y: 135.0,
                health: 300.0,
                progress: 1.0,
                flying: true,
                ..Default::default()
            },
        );
        tracker.observe(&w, &data, &structures);
        let f4 = tracker.extract_features_v4(&w, &data, &structures, 0.8);
        assert!(
            (f4[60] - 1.0).abs() < 1e-5,
            "scan refreshes enemy_main_freshness"
        );
        assert_eq!(f4[61], 0.0, "unscouted enemy nat stays stale");
        assert!(f4[63] > 0.0, "Sensor Tower contributes to map vision");
        assert!((f4[64] - 1.0 / 8.0).abs() < 1e-5, "1 active mining base");
        assert!((f4[65] - 0.5).abs() < 1e-5, "1 of 2 bases depleted");
        assert!((f4[66] - 1.0 / 12.0).abs() < 1e-5, "1 active gas geyser");
        assert!((f4[67] - 2.0 / 8.0).abs() < 1e-5, "2 Orbitals");
        assert!((f4[73] - 1.0).abs() < 1e-5, "100% seen capital_air");
    }

    #[test]
    fn w16_macro_meta_v5_extracts_strategy_commitment_opp_tech_race_known_and_staleness() {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff_u8; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        let mut data = UnitData::default();
        data.units.insert(
            67,
            crate::world::UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            70,
            crate::world::UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            502,
            crate::world::UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                ground_range: 8.0,
                ..Default::default()
            },
        );
        data.units.insert(
            76,
            crate::world::UnitType {
                mineral_cost: 125,
                vespene_cost: 125,
                ground_range: 0.1,
                ..Default::default()
            },
        );

        let structures = EnemyStructureHistory::default();

        // 1. Terran mech-heavy vs unknown Random opponent at 1:30 (tick 2016)
        let mut t_tracker =
            MacroMetaTracker::new(WorkerRace::Terran, None, false, Some((20.0, 20.0)), &map);
        let mut wt = World {
            tick: 2016,
            ..Default::default()
        };
        wt.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 21, // 1 Barracks
                x: 22.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 27, // 2 Factories (1 grounded + 1 flying)
                x: 24.0,
                y: 20.0,
                health: 1250.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 43, // FactoryFlying
                x: 25.0,
                y: 20.0,
                health: 1250.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 28, // 1 Starport
                x: 26.0,
                y: 20.0,
                health: 1300.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        t_tracker.observe(&wt, &data, &structures);
        let ft = t_tracker.extract_features_v5(&wt, &data, &structures, 1.0);
        assert!((ft[MM_OWN_BIO_RAX_FRAC] - 0.25).abs() < 1e-5);
        assert!((ft[MM_OWN_MECH_FAC_FRAC] - 0.50).abs() < 1e-5);
        assert!((ft[MM_OWN_STARPORT_FRAC] - 0.25).abs() < 1e-5);
        assert_eq!(ft[MM_OWN_STARGATE_COMMIT], 0.0);
        assert_eq!(ft[MM_ENEMY_RACE_KNOWN_FLAG], 0.0);
        assert!((ft[MM_PHASE_NORM_MAIN_STALENESS] - 0.5).abs() < 1e-5);

        // Observe enemy Stargate (67), RoboticsBay (70), DarkTemplar (76), and Lurker (502) at 3:00 (4032)
        wt.tick = 4032;
        wt.enemies.insert(
            90,
            Unit {
                tag: 90,
                kind: 67,
                x: 135.0,
                y: 135.0,
                health: 600.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.enemies.insert(
            91,
            Unit {
                tag: 91,
                kind: 70,
                x: 136.0,
                y: 135.0,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.enemies.insert(
            92,
            Unit {
                tag: 92,
                kind: 76,
                x: 50.0,
                y: 50.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wt.enemies.insert(
            93,
            Unit {
                tag: 93,
                kind: 502,
                x: 52.0,
                y: 50.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        t_tracker.observe(&wt, &data, &structures);
        let ft2 = t_tracker.extract_features_v5(&wt, &data, &structures, 1.0);
        assert_eq!(ft2[MM_SEEN_OPP_AIR_OR_SG_COMMIT], 1.0);
        assert_eq!(ft2[MM_SEEN_OPP_MECH_OR_ROBO_COMMIT], 1.0);
        assert_eq!(ft2[MM_SEEN_OPP_TWILIGHT_OR_BANE_COMMIT], 1.0);
        assert_eq!(ft2[MM_SEEN_OPP_SIEGE_LURKER_SH_COMMIT], 1.0);
        assert_eq!(ft2[MM_ENEMY_RACE_KNOWN_FLAG], 1.0);
        assert!((ft2[MM_PHASE_NORM_MAIN_STALENESS] - 1.0).abs() < 1e-5);

        // 2. Protoss Stargate + Robo + Twilight commitment slots (77..79)
        let mut p_tracker = MacroMetaTracker::new(
            WorkerRace::Protoss,
            Some(Sc2Race::Terran),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        let mut wp = World {
            tick: 4032,
            ..Default::default()
        };
        wp.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 67, // Stargate
                health: 600.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wp.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 495, // Oracle
                health: 160.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wp.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 65, // Twilight
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        p_tracker.observe(&wp, &data, &structures);
        let fp = p_tracker.extract_features_v5(&wp, &data, &structures, 1.0);
        assert!((fp[MM_OWN_STARGATE_COMMIT] - 1.25 / 2.0).abs() < 1e-5);
        assert_eq!(fp[MM_OWN_ROBO_COMMIT], 0.0);
        assert!((fp[MM_OWN_TWILIGHT_COMMIT] - 0.5).abs() < 1e-5);

        // 3. Zerg Roach + Ling/Bane + Hydra/Lurker + Spire commitment slots (80..83)
        let mut z_tracker = MacroMetaTracker::new(
            WorkerRace::Zerg,
            Some(Sc2Race::Protoss),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        let mut wz = World {
            tick: 4032,
            ..Default::default()
        };
        wz.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 91, // HydraDen
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 504, // LurkerDen
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 96, // BanelingNest
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        z_tracker.observe(&wz, &data, &structures);
        let fz = z_tracker.extract_features_v5(&wz, &data, &structures, 1.0);
        assert_eq!(fz[MM_OWN_ROACH_COMMIT], 0.0);
        assert!((fz[MM_OWN_LING_BANE_COMMIT] - 0.5).abs() < 1e-5);
        assert!((fz[MM_OWN_HYDRA_LURKER_COMMIT] - 1.0).abs() < 1e-5);
        assert_eq!(fz[MM_OWN_SPIRE_COMMIT], 0.0);
    }

    #[test]
    fn w16_macro_meta_v5_bundle_validates_90d_and_expanded_heads() {
        let lin = |out: usize, inp: usize, val: f32, bias: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: vec![bias; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let d = 6;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let sh = 5;
        let bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V5,
            name: MACRO_META_NAME_V5.to_owned(),
            step_loops: MACRO_META_STEP_LOOPS,
            feature_dim: MACRO_META_V5_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 4,
                max_loops: 4,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.01,
                min_loops: 2,
                fixedpt_eps: 0.16,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V5_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V5_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V5_FEAT_DIM, 0.02, 0.05),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(4, d, 0.02, 0.0),
                core_fc2: lin(d, 4, 0.02, 0.0),
                step_emb: Some(vec![vec![0.01; d]; 4]),
                posture_head: lin(NUM_POSTURES, d, 0.05, 0.0),
                threat_head: lin(NUM_THREATS, d, 0.05, -0.5),
                policy_fc: lin(4, z_dim, 0.05, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.05, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.05, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.05, 0.2)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.05, 0.1)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.05, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.05, 0.3)),
                eco_head: Some(lin(NUM_ECO_TARGETS, sh, 0.05, 0.5)),
                critic_fc: lin(4, z_dim, 0.05, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.05, 0.0),
                v_head: lin(1, 4, 0.05, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                ..Default::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        bundle.validate().expect("v5 bundle valid");
        let x = [0.2_f32; MACRO_META_V5_FEAT_DIM];
        let out = bundle.forward_slice(&x, true);
        assert_eq!(out.research_probs.as_ref().unwrap().len(), NUM_RESEARCH_V5);
        assert_eq!(out.comp_probs.as_ref().unwrap().len(), NUM_COMP_V5);
        assert_eq!(out.intel_probs.as_ref().unwrap().len(), NUM_INTEL_V5);

        let mut ctrl = MacroMetaController::from_bundle(Arc::new(bundle), "v5sha".into());
        assert!(!ctrl.observe_v5_early(1340, false, &x).active);
        let adv = ctrl.observe_v5_early(1344, false, &x);
        assert!(adv.active);
        assert!(adv.research_probs[RES_OVERLORD_SPEED] > 0.5);
        assert!(adv.comp_probs[COMP_HYDRALISK] > 0.5);
        assert!(adv.intel_probs[INTEL_TERRAN_SPOTTER_DEPOT] > 0.5);
    }

    #[test]
    fn w21_macro_meta_v6_extracts_late_eco_tech_and_trade_and_phase_calibrates() {
        // 1. Verify phase_bucket_from_log_tick matches Python boundaries 0/6720/13440/20160.
        let lt = |t: u32| (1.0_f32 + (t as f32) / 1344.0).ln() / 3.0;
        assert_eq!(phase_bucket_from_log_tick(lt(0)), 0);
        assert_eq!(phase_bucket_from_log_tick(lt(6716)), 0);
        assert_eq!(phase_bucket_from_log_tick(lt(6720)), 1);
        assert_eq!(phase_bucket_from_log_tick(lt(13436)), 1);
        assert_eq!(phase_bucket_from_log_tick(lt(13440)), 2);
        assert_eq!(phase_bucket_from_log_tick(lt(20156)), 2);
        assert_eq!(phase_bucket_from_log_tick(lt(20160)), 3);
        assert_eq!(phase_bucket_from_log_tick(f32::NAN), 0);
        assert_eq!(phase_bucket_from_log_tick(f32::INFINITY), 0);

        // 2. Verify extract_features_v6 slots 90..97.
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff_u8; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(10.0, 10.0), (140.0, 140.0)];
        let mut data = UnitData::default();
        for (k, m, g, structure) in [
            (59, 400, 0, true),
            (61, 75, 0, true),
            (62, 150, 0, true),
            (70, 150, 150, true),
            (84, 50, 0, false),
            (108, 100, 100, false),
            (110, 75, 25, false),
        ] {
            data.units.insert(
                k,
                crate::world::UnitType {
                    mineral_cost: m,
                    vespene_cost: g,
                    structure,
                    ground_range: if structure { 0.0 } else { 4.0 },
                    air_range: if k == 108 { 3.0 } else { 0.0 },
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 14000,
            minerals: 200,
            vespene: 600,
            upgrades: [1, 2, 3, 4].into_iter().collect(),
            ..Default::default()
        };
        // 2 completed Nexuses: main (10,10) mined out, nat (40,40) has live mineral patch.
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 10.0,
                y: 10.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 59,
                x: 40.0,
                y: 40.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.neutral.insert(
            100,
            Unit {
                tag: 100,
                kind: 341,
                x: 44.0,
                y: 40.0,
                mineral_contents: 900,
                health: 100.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // 2 active Assimilators, 6 Gateways, 1 Robotics Bay (tier 3), 24 Probes.
        for i in 0..2u64 {
            w.allies.insert(
                10 + i,
                Unit {
                    tag: 10 + i,
                    kind: 61,
                    x: 40.0,
                    y: 45.0,
                    vespene_contents: 1500,
                    health: 300.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        for i in 0..6u64 {
            w.allies.insert(
                20 + i,
                Unit {
                    tag: 20 + i,
                    kind: 62,
                    x: 15.0,
                    y: 15.0,
                    health: 500.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(
            30,
            Unit {
                tag: 30,
                kind: 70,
                x: 15.0,
                y: 18.0,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for i in 0..24u64 {
            w.allies.insert(
                40 + i,
                Unit {
                    tag: 40 + i,
                    kind: 84,
                    x: 40.0,
                    y: 41.0,
                    health: 20.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        // Enemy: 1 Mutalisk (200v, air) + 2 Roaches (200v, ground) -> air ratio = 0.5.
        w.enemies.insert(
            200,
            Unit {
                tag: 200,
                kind: 108,
                x: 80.0,
                y: 80.0,
                flying: true,
                health: 120.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for i in 0..2u64 {
            w.enemies.insert(
                201 + i,
                Unit {
                    tag: 201 + i,
                    kind: 110,
                    x: 80.0,
                    y: 80.0,
                    health: 145.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        let mut tracker = MacroMetaTracker::new(
            WorkerRace::Protoss,
            Some(Sc2Race::Zerg),
            false,
            Some((10.0, 10.0)),
            &map,
        );
        let structures = EnemyStructureHistory::default();
        tracker.observe(&w, &data, &structures);
        let x6 = tracker.extract_features_v6(&w, &data, &structures, 0.5);
        assert!((x6[MM_OWN_REM_GAS_PATCHES_NORM] - 1.0).abs() < 1e-5);
        assert!((x6[MM_ACTIVE_PROD_BUILDINGS_NORM] - 0.5).abs() < 1e-5);
        assert!((x6[MM_OWN_COMPLETED_TECH_TIER_NORM] - (0.75 + 0.20) / 1.25).abs() < 1e-5);
        assert!((x6[MM_ENEMY_AIR_TO_GROUND_SUPPLY_RATIO] - 0.5).abs() < 1e-5);
        assert!((x6[MM_OWN_WORKER_TO_ACTIVE_BASE_RATIO] - 1.5).abs() < 1e-5);
        assert!((x6[MM_MINED_OUT_BASES_COUNT_NORM] - 0.25).abs() < 1e-5);
        assert!((x6[MM_RECENT_ARMY_TRADE_30S] - 0.0).abs() < 1e-5);
        assert!((x6[MM_GAS_BANK_TO_MIN_RATIO] - 0.75).abs() < 1e-5);

        // 3. Verify schema=6 bundle validation, phase-stratified temp+bias calibration, and observe_v6.
        let d = 8;
        let sh = 6;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let lin = |out: usize, inp: usize, val: f32, b: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: vec![b; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut phase_comp_biases = vec![vec![0.0_f32; NUM_COMP_V5]; NUM_PHASE_BUCKETS];
        phase_comp_biases[0][COMP_COLOSSUS] = -3.0;
        phase_comp_biases[2][COMP_COLOSSUS] = 3.0;
        let bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V6,
            name: MACRO_META_NAME_V6.into(),
            step_loops: MACRO_META_STEP_LOOPS,
            feature_dim: MACRO_META_V6_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 12,
                max_loops: 3,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 2,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V6_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V6_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V6_FEAT_DIM, 0.02, 0.0),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(12, d, 0.02, 0.0),
                core_fc2: lin(d, 12, 0.02, 0.0),
                step_emb: Some(vec![vec![0.01; d]; 3]),
                posture_head: lin(NUM_POSTURES, d, 0.05, 0.0),
                threat_head: lin(NUM_THREATS, d, 0.05, 0.0),
                policy_fc: lin(4, z_dim, 0.05, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.05, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.05, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.05, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.05, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.05, 0.0)),
                eco_head: Some(lin(NUM_ECO_TARGETS, sh, 0.05, 0.5)),
                critic_fc: lin(4, z_dim, 0.05, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.05, 0.0),
                v_head: lin(1, 4, 0.05, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(phase_comp_biases),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(vec![0.1; NUM_COMP_V5]),
                comp_calibrated_thresholds: Some(vec![0.35; NUM_COMP_V5]),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                ..MacroMetaCalibration::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        bundle.validate().expect("v6 bundle valid");
        let mut x_early = [0.0_f32; MACRO_META_V6_FEAT_DIM];
        x_early[7] = lt(2000); // bucket 0 -> Colossus bias -3.0
        let mut x_late = [0.0_f32; MACRO_META_V6_FEAT_DIM];
        x_late[7] = lt(15000); // bucket 2 -> Colossus bias +3.0
        let out_early = bundle.forward_v6(&x_early, false);
        let out_late = bundle.forward_v6(&x_late, false);
        assert!(out_early.comp_probs.as_ref().unwrap()[COMP_COLOSSUS] < 0.1);
        assert!(out_late.comp_probs.as_ref().unwrap()[COMP_COLOSSUS] > 0.9);

        let mut ctrl = MacroMetaController::from_bundle(Arc::new(bundle), "v6sha".into());
        assert_eq!(ctrl.schema(), Some(MACRO_META_SCHEMA_V6));
        assert_eq!(
            ctrl.comp_calibrated_thresholds().unwrap().len(),
            NUM_COMP_V5
        );
        assert!(!ctrl.observe_v6_early(1340, false, &x_early).active);
        let adv = ctrl.observe_v6_early(15000, false, &x_late);
        assert!(adv.active);
        assert!(adv.comp_probs[COMP_COLOSSUS] > 0.9);
    }

    #[test]
    fn macro_meta_load_default_validates_embedded_weights_when_configured() {
        let ctrl = MacroMetaController::load_default().expect("load_default must validate");
        if let Some(sha) = ctrl.weights_sha256() {
            assert_eq!(sha.len(), 64);
            assert!(ctrl.has_model());
        }
    }

    #[test]
    fn w24_calibrated_comp_lift_strictly_gated_on_v6_with_zero_v5_drift() {
        // 1. Pure calibrated_comp_signal behavior on actual trained W22 v6 priors/thresholds:
        //    below threshold -> stays raw (zero false triggers); at/above threshold -> lifted
        //    into [0.55, 0.95] monotonically with rare-tech lift bonus.
        let bl_low = calibrated_comp_signal(0.10, 0.0454, 0.2268);
        assert!((bl_low - 0.10).abs() < 1e-6);
        let bl_mid = calibrated_comp_signal(0.28, 0.0454, 0.2268);
        let bl_hi = calibrated_comp_signal(0.60, 0.0454, 0.2268);
        assert!(
            bl_mid > 0.62 && bl_hi > bl_mid && bl_hi <= 0.95,
            "BroodLord v6 lift must map [0.28, 0.60] monotonically above 0.62: mid={bl_mid} hi={bl_hi}"
        );
        let dis_mid = calibrated_comp_signal(0.30, 0.0591, 0.2390);
        assert!(
            dis_mid > 0.62,
            "Disruptor 5x lift must clear 0.62: {dis_mid}"
        );
        let cor_low = calibrated_comp_signal(0.25, 0.0875, 0.4051);
        let cor_hi = calibrated_comp_signal(0.45, 0.0875, 0.4051);
        assert!((cor_low - 0.25).abs() < 1e-6 && cor_hi > 0.62);
        assert_eq!(calibrated_comp_signal(f32::NAN, 0.05, 0.25), 0.0);

        // 2. Controller with NO model (or schema <= 5) is bit-exact pass-through (zero v5 drift!).
        let empty = MacroMetaController::default();
        assert_eq!(empty.calibrated_comp_prob(COMP_BROODLORD, 0.30), 0.30);
        assert_eq!(empty.comp_threshold_or(COMP_BROODLORD, 0.28), 0.28);

        let v5_ctrl = MacroMetaController::load_default().expect("load_default");
        if v5_ctrl.schema() == Some(MACRO_META_SCHEMA_V5) {
            for idx in [
                COMP_COLOSSUS,
                COMP_LIBERATOR,
                COMP_DISRUPTOR,
                COMP_BROODLORD,
                COMP_HT_STORM_ARCHON,
                COMP_CORRUPTOR_AA,
            ] {
                assert_eq!(
                    v5_ctrl.calibrated_comp_prob(idx, 0.33),
                    0.33,
                    "schema=5 must have bit-exact zero drift on comp_idx={idx}"
                );
                assert_eq!(v5_ctrl.comp_threshold_or(idx, 0.28), 0.28);
            }
        }

        // 3. Controller with schema == 6 activates calibrated lift & thresholds cleanly.
        let d = 8;
        let sh = 6;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let lin = |out: usize, inp: usize| LinearLayer {
            w: vec![vec![0.0; inp]; out],
            b: vec![0.0; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut br = vec![0.15; NUM_COMP_V5];
        let mut tau = vec![0.35; NUM_COMP_V5];
        br[COMP_BROODLORD] = 0.0454;
        tau[COMP_BROODLORD] = 0.2268;
        br[COMP_DISRUPTOR] = 0.0591;
        tau[COMP_DISRUPTOR] = 0.2390;
        let v6_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V6,
            name: MACRO_META_NAME_V6.into(),
            step_loops: MACRO_META_STEP_LOOPS,
            feature_dim: MACRO_META_V6_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 12,
                max_loops: 3,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 2,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V6_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V6_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V6_FEAT_DIM),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(12, d),
                core_fc2: lin(d, 12),
                step_emb: Some(vec![vec![0.0; d]; 3]),
                posture_head: lin(NUM_POSTURES, d),
                threat_head: lin(NUM_THREATS, d),
                policy_fc: lin(4, z_dim),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4),
                strat_fc: Some(lin(sh, z_dim)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh)),
                comp_head: Some(lin(NUM_COMP_V5, sh)),
                endgame_head: Some(lin(NUM_ENDGAME, sh)),
                intel_head: Some(lin(NUM_INTEL_V5, sh)),
                eco_head: Some(lin(NUM_ECO_TARGETS, sh)),
                critic_fc: lin(4, z_dim),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4),
                v_head: lin(1, 4),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(br),
                comp_calibrated_thresholds: Some(tau),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                ..MacroMetaCalibration::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v6_bundle.validate().expect("v6 test bundle valid");
        let v6_ctrl = MacroMetaController::from_bundle(Arc::new(v6_bundle), "v6test".into());
        assert!((v6_ctrl.comp_threshold_or(COMP_BROODLORD, 0.28) - 0.2268).abs() < 1e-6);
        assert!(v6_ctrl.calibrated_comp_prob(COMP_BROODLORD, 0.25) > 0.62);
        assert!(v6_ctrl.calibrated_comp_prob(COMP_DISRUPTOR, 0.28) > 0.62);
        assert!((v6_ctrl.calibrated_comp_prob(COMP_DISRUPTOR, 0.15) - 0.15).abs() < 1e-6);
    }

    #[test]
    fn w27_macro_meta_v7_validates_109d_eco7_lagged_posture_fog_kills_and_zero_v6_drift() {
        // 1. Validate 109d + eco[7] online feature extraction (Queens, total halls, fog-observed
        //    worker kills with Zerg Drone-morph exclusion, enemy base kills, combat kills,
        //    and lagged posture + dwell).
        let mut data = UnitData::default();
        for (kind, m, g, structure, ground_range) in [
            (86, 300, 0, true, 0.0),  // Hatchery
            (88, 25, 0, true, 0.0),   // Extractor (Zerg structure)
            (89, 200, 0, true, 0.0),  // SpawningPool (Zerg structure)
            (104, 50, 0, false, 0.5), // Drone
            (105, 25, 0, false, 0.5), // Zergling
            (126, 150, 0, false, 5.0),
            (125, 150, 0, false, 5.0),
            (99, 75, 0, true, 0.0), // SporeCrawler (static def)
            (45, 50, 0, false, 0.5),
            (59, 400, 0, true, 0.0),
        ] {
            data.units.insert(
                kind,
                crate::world::UnitType {
                    mineral_cost: m,
                    vespene_cost: g,
                    structure,
                    ground_range,
                    ..Default::default()
                },
            );
        }
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff_u8; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(10.0, 10.0), (140.0, 140.0)];
        let structures = EnemyStructureHistory::default();
        let mut tracker = MacroMetaTracker::new(
            WorkerRace::Zerg,
            Some(Sc2Race::Zerg),
            false,
            Some((10.0, 10.0)),
            &map,
        );

        // Frame 1 (t=1000): observe enemy Drone #201 (will morph), enemy Drone #202 (will die),
        // enemy Zergling #203 (will die), enemy Spore #204 (static def, will die), enemy Hatch #205 (will die).
        let mut w = World {
            tick: 1000,
            ..Default::default()
        };
        // Own units: 2 ready Hatcheries + 1 pending Hatchery = 3 total halls; 5 ready Queens (4 normal + 1 burrowed) + 1 incomplete Queen.
        for (tag, kind, progress) in [
            (1, 86, 1.0),
            (2, 86, 1.0),
            (3, 86, 0.4),
            (10, 126, 1.0),
            (11, 126, 1.0),
            (12, 126, 1.0),
            (13, 126, 1.0),
            (14, 125, 1.0),
            (15, 126, 0.5),
        ] {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x: 10.0,
                    y: 10.0,
                    health: 150.0,
                    progress,
                    ..Default::default()
                },
            );
        }
        for (tag, kind, x, y) in [
            (201, 104, 50.0, 50.0), // morphing Drone
            (202, 104, 60.0, 50.0), // killed Drone
            (203, 105, 62.0, 50.0), // killed Zergling (val=25)
            (204, 99, 64.0, 50.0),  // killed Spore (static def -> excluded from combat kills)
            (205, 86, 70.0, 50.0),  // killed enemy Hatchery
        ] {
            w.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    health: 50.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        tracker.observe(&w, &data, &structures);
        let _baseline = tracker.extract_features_v7(&w, &data, &structures, 1.0, ([0.0; 5], 0.0));

        // Frame 2 (t=1224): Drone #201 morphs into nascent Pool #301 at (50.5, 50.0) progress 0.05;
        // Drone #202, Zergling #203, Spore #204, Hatch #205 die.
        let mut w2 = w.clone();
        w2.tick = 1224;
        w2.enemies.clear();
        w2.enemies.insert(
            301,
            Unit {
                tag: 301,
                kind: 89,
                x: 50.5,
                y: 50.0,
                health: 100.0,
                progress: 0.05,
                ..Default::default()
            },
        );
        w2.dead_units = vec![201, 202, 203, 204, 205];
        tracker.observe(&w2, &data, &structures);
        let lagged = ([0.0, 0.0, 1.0, 0.0, 0.0], 0.25);
        let feats = tracker.extract_features_v7(&w2, &data, &structures, 1.0, lagged);
        assert!((feats[MM_OWN_ZERG_QUEENS_NORM] - 5.0 / 12.0).abs() < 1e-6);
        assert!((feats[MM_OWN_TOTAL_HALLS_NORM] - 3.0 / 8.0).abs() < 1e-6);
        assert!(
            (feats[MM_OBS_ENEMY_WORKERS_KILLED_60S] - 1.0 / 8.0).abs() < 1e-6,
            "Drone morph #201 must be excluded while killed Drone #202 counts as 1"
        );
        assert!(
            (feats[MM_OBS_ENEMY_BASES_KILLED_60S] - 1.0 / 2.0).abs() < 1e-6,
            "Killed observed enemy Hatchery #205 must count as 1"
        );
        assert!(
            (feats[MM_OBS_ENEMY_ARMY_VAL_KILLED_60S] - 25.0 / 2000.0).abs() < 1e-6,
            "Only combat unit #203 (25m) counts in col 102; static def Spore #204 excluded"
        );
        assert_eq!(feats[MM_PREV_POSTURE_2], 1.0);
        assert_eq!(feats[MM_PREV_POSTURE_0], 0.0);
        assert!((feats[MM_TIME_IN_POSTURE_NORM] - 0.25).abs() < 1e-6);

        // 2. Build valid schema=7 bundle (`109d`, `eco[7]`) and verify lagged posture state,
        //    calibrated rare-tech lift on v7, eco_targets[7], and zero drift on schema=6.
        let lin = |out: usize, inp: usize, bias: f32| LinearLayer {
            w: vec![vec![0.0_f32; inp]; out],
            b: vec![bias; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let d = 8;
        let sh = 6;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let mut posture_head = lin(NUM_POSTURES, d, 0.0);
        // Make posture 2 win when x[10] (workers) < 0.5, and posture 4 win when x[10] >= 0.5 via pre_fc.
        let mut pre_fc = lin(d, MACRO_META_V7_FEAT_DIM, 0.0);
        pre_fc.w[0][10] = 5.0;
        posture_head.w[4][0] = 4.0;
        posture_head.b[2] = 1.5;

        let mut eco_head = lin(NUM_ECO_TARGETS_V7, sh, 0.0);
        eco_head.b = vec![0.50, 0.68, 0.50, 0.375, 0.75, 0.625, 0.75];

        let mut br = vec![0.20; NUM_COMP_V5];
        let mut tau = vec![0.35; NUM_COMP_V5];
        br[COMP_BROODLORD] = 0.04;
        tau[COMP_BROODLORD] = 0.2268;

        let v7_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V7,
            name: MACRO_META_NAME_V7.to_owned(),
            step_loops: 112,
            feature_dim: MACRO_META_V7_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V7
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 8,
                max_loops: 2,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS_V7),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 1,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V7_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V7_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc,
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(8, d, 0.0),
                core_fc2: lin(d, 8, 0.0),
                step_emb: None,
                posture_head,
                threat_head: lin(NUM_THREATS, d, -2.0),
                policy_fc: lin(4, z_dim, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.0)),
                eco_head: Some(eco_head),
                critic_fc: lin(4, z_dim, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.0),
                v_head: lin(1, 4, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(br.clone()),
                comp_calibrated_thresholds: Some(tau.clone()),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                ..MacroMetaCalibration::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v7_bundle.validate().expect("v7 bundle must validate");
        let mut ctrl = MacroMetaController::from_bundle(Arc::new(v7_bundle), "v7test".into());
        assert_eq!(ctrl.schema(), Some(MACRO_META_SCHEMA_V7));
        assert!((ctrl.comp_threshold_or(COMP_BROODLORD, 0.28) - 0.2268).abs() < 1e-6);
        assert!(ctrl.calibrated_comp_prob(COMP_BROODLORD, 0.25) > 0.62);

        // Cold start: lagged posture must be all zeros before eval_tick <= now - 336.
        assert_eq!(ctrl.lagged_posture_state(1344), ([0.0; NUM_POSTURES], 0.0));
        let x_p2 = [0.0_f32; MACRO_META_V7_FEAT_DIM];
        let adv1 = ctrl.observe_v7_early(1344, false, &x_p2);
        assert!(adv1.active && adv1.has_eco_targets && adv1.has_prod_targets);
        assert!((adv1.eco_targets[ECO_PROD_SITES] - 0.75).abs() < 1e-6);
        assert!((adv1.eco_targets[ECO_ZERG_HATCHERIES] - 0.625).abs() < 1e-6);
        assert!((adv1.eco_targets[ECO_ZERG_QUEENS] - 0.75).abs() < 1e-6);

        // Still < 336L after first eval -> cold-start zeros.
        assert_eq!(ctrl.lagged_posture_state(1568), ([0.0; NUM_POSTURES], 0.0));
        ctrl.observe_v7_early(1456, false, &x_p2);
        ctrl.observe_v7_early(1568, false, &x_p2);

        // At 1680 (= 1344 + 336), lagged posture exposes posture 2 with dwell (1680 - 1344)/4032.
        let (oh, dwell) = ctrl.lagged_posture_state(1680);
        assert_eq!(oh, [0.0, 0.0, 1.0, 0.0, 0.0]);
        assert!((dwell - 336.0 / 4032.0).abs() < 1e-6);

        // Switch to posture 4 at t=1680: at t=1792 (lagged to 1456) we still see posture 2;
        // at t=2016 (lagged to 1680) we switch to posture 4 with reset branch_start=1680.
        let mut x_p4 = [0.0_f32; MACRO_META_V7_FEAT_DIM];
        x_p4[10] = 1.0;
        ctrl.observe_v7_early(1680, false, &x_p4);
        let (oh_still_p2, dwell_p2) = ctrl.lagged_posture_state(1792);
        assert_eq!(oh_still_p2, [0.0, 0.0, 1.0, 0.0, 0.0]);
        assert!((dwell_p2 - (1792.0 - 1344.0) / 4032.0).abs() < 1e-6);
        let (oh_p4, dwell_p4) = ctrl.lagged_posture_state(2016);
        assert_eq!(oh_p4, [0.0, 0.0, 0.0, 0.0, 1.0]);
        assert!((dwell_p4 - 336.0 / 4032.0).abs() < 1e-6);

        // 3. Zero drift on v6: has_prod_targets == false and eco_targets[4..7] == 0.0.
        let v6_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V6,
            name: MACRO_META_NAME_V6.to_owned(),
            step_loops: 112,
            feature_dim: MACRO_META_V6_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 8,
                max_loops: 2,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 1,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V6_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V6_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V6_FEAT_DIM, 0.0),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(8, d, 0.0),
                core_fc2: lin(d, 8, 0.0),
                step_emb: None,
                posture_head: lin(NUM_POSTURES, d, 0.0),
                threat_head: lin(NUM_THREATS, d, -2.0),
                policy_fc: lin(4, z_dim, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.0)),
                eco_head: Some(lin(NUM_ECO_TARGETS, sh, 0.5)),
                critic_fc: lin(4, z_dim, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.0),
                v_head: lin(1, 4, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(br),
                comp_calibrated_thresholds: Some(tau),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                ..MacroMetaCalibration::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v6_bundle.validate().expect("v6 bundle must validate");
        let mut v6_ctrl = MacroMetaController::from_bundle(Arc::new(v6_bundle), "v6zero".into());
        let v6_adv = v6_ctrl.observe_v6_early(6720, false, &[0.0_f32; MACRO_META_V6_FEAT_DIM]);
        assert!(v6_adv.has_eco_targets);
        assert!(!v6_adv.has_prod_targets);
        assert_eq!(v6_adv.eco_targets[4..7], [0.0, 0.0, 0.0]);
    }

    #[test]
    fn w29_macro_meta_v8_extracts_fight_conditions_114d_and_validates_bundle() {
        assert_eq!(MACRO_FEATURE_NAMES_V8.len(), MACRO_META_V8_FEAT_DIM);
        assert_eq!(
            &MACRO_FEATURE_NAMES_V8[109..114],
            &[
                "front_on_own_creep_flag",
                "front_on_enemy_creep_flag",
                "own_creep_forward_reach_norm",
                "seen_enemy_creep_reach_norm",
                "front_high_ground_adv",
            ]
        );

        // Synthetic 100x100 terrain: x < 45 high ground (143), x >= 45 low ground (127).
        let w_grid = 100usize;
        let h_grid = 100usize;
        let mut elev = vec![127u8; w_grid * h_grid];
        for y in 0..h_grid {
            for x in 0..45 {
                elev[y * w_grid + x] = 143;
            }
        }
        let pathable = vec![1u8; w_grid * h_grid];
        let map = MapInfo::from_test_grids(
            w_grid as u32,
            h_grid as u32,
            pathable,
            Some(elev),
            vec![(20.0, 50.0), (80.0, 50.0)],
        );

        let mut data = UnitData::default();
        for (kind, m, g, st) in [
            (86, 300, 0, true),   // Hatchery
            (137, 0, 0, true),    // CreepTumorBurrowed
            (110, 75, 25, false), // Roach
            (48, 50, 0, false),   // Marine
            (18, 400, 0, true),   // CommandCenter
        ] {
            data.units.insert(
                kind,
                crate::world::UnitType {
                    mineral_cost: m,
                    vespene_cost: g,
                    structure: st,
                    food_required: if st { 0.0 } else { 2.0 },
                    ground_range: if st { 0.0 } else { 4.0 },
                    ..Default::default()
                },
            );
        }

        // 1. ZvT: own Roach front at (40,50) on own creep + high ground vs enemy Marine at (50,50) low ground.
        let mut creep_z = vec![0u8; w_grid * h_grid];
        creep_z[50 * w_grid + 40] = 1;
        let mut wz = World {
            tick: 8000,
            creep_map: crate::world::CreepMap::from_pixels(w_grid, h_grid, creep_z),
            ..Default::default()
        };
        wz.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 20.0,
                y: 50.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 137,
                x: 40.0,
                y: 50.0,
                health: 50.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 110,
                x: 40.0,
                y: 50.0,
                health: 145.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.enemies.insert(
            11,
            Unit {
                tag: 11,
                kind: 48,
                x: 50.0,
                y: 50.0,
                health: 45.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = EnemyStructureHistory::default();
        let mut tz = MacroMetaTracker::new(
            WorkerRace::Zerg,
            Some(Sc2Race::Terran),
            false,
            Some((20.0, 50.0)),
            &map,
        );
        tz.observe(&wz, &data, &structures);
        let fz = tz.extract_features_v8(&wz, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert_eq!(fz[MM_FRONT_ON_OWN_CREEP_FLAG], 1.0);
        assert_eq!(fz[MM_FRONT_ON_ENEMY_CREEP_FLAG], 0.0);
        assert!(
            (fz[MM_OWN_CREEP_FORWARD_REACH_NORM] - 0.5).abs() < 1e-3,
            "tumor at 40+10=50 over 60t span -> reach=0.5, got {}",
            fz[MM_OWN_CREEP_FORWARD_REACH_NORM]
        );
        assert_eq!(fz[MM_SEEN_ENEMY_CREEP_REACH_NORM], 0.0);
        assert!((fz[MM_FRONT_HIGH_GROUND_ADV] - 0.5).abs() < 1e-4);

        // 2. TvZ: strictly fog-gated seen_enemy_creep_reach_norm stays 0 when unexplored, lifts when explored.
        let mut creep_t = vec![0u8; w_grid * h_grid];
        // Enemy creep at midpoint (50, 50) (frac = 0.5 from enemy_main=80 toward own_main=20).
        creep_t[50 * w_grid + 50] = 1;
        let mut vis_t = vec![0u8; w_grid * h_grid];
        let mut wt = World {
            tick: 8000,
            creep_map: crate::world::CreepMap::from_pixels(w_grid, h_grid, creep_t),
            visibility_map: crate::world::VisibilityMap::from_pixels(w_grid, h_grid, vis_t.clone()),
            ..Default::default()
        };
        wt.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 20.0,
                y: 50.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut tt = MacroMetaTracker::new(
            WorkerRace::Terran,
            Some(Sc2Race::Zerg),
            false,
            Some((20.0, 50.0)),
            &map,
        );
        tt.observe(&wt, &data, &structures);
        let ft_fog = tt.extract_features_v8(&wt, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert_eq!(
            ft_fog[MM_SEEN_ENEMY_CREEP_REACH_NORM], 0.0,
            "unexplored enemy creep must stay 0.0"
        );
        // Mark tile (50,50) explored (visibility=1) -> corridor probe detects enemy creep at frac=0.5!
        vis_t[50 * w_grid + 50] = 1;
        wt.visibility_map = crate::world::VisibilityMap::from_pixels(w_grid, h_grid, vis_t);
        let ft_vis = tt.extract_features_v8(&wt, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert!(
            (ft_vis[MM_SEEN_ENEMY_CREEP_REACH_NORM] - 0.5).abs() < 1e-4,
            "explored enemy creep at midpoint must report 0.5, got {}",
            ft_vis[MM_SEEN_ENEMY_CREEP_REACH_NORM]
        );

        // 3. Schema=8 bundle validation + forward_v8 + observe_v8_early
        let d = 8usize;
        let sh = 6usize;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let lin = |out: usize, inp: usize, bias: f32| LinearLayer {
            w: vec![vec![0.0; inp]; out],
            b: vec![bias; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let v8_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V8,
            name: MACRO_META_NAME_V8.to_owned(),
            step_loops: 112,
            feature_dim: MACRO_META_V8_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V8
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: vec![],
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 8,
                max_loops: 2,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS_V7),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 1,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V8_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V8_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V8_FEAT_DIM, 0.0),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(8, d, 0.0),
                core_fc2: lin(d, 8, 0.0),
                step_emb: None,
                posture_head: lin(NUM_POSTURES, d, 0.0),
                threat_head: lin(NUM_THREATS, d, -2.0),
                policy_fc: lin(4, z_dim, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.0)),
                eco_head: Some(lin(NUM_ECO_TARGETS_V7, sh, 0.5)),
                critic_fc: lin(4, z_dim, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.0),
                v_head: lin(1, 4, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(vec![0.1; NUM_COMP_V5]),
                comp_calibrated_thresholds: Some(vec![0.35; NUM_COMP_V5]),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                ..MacroMetaCalibration::default()
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v8_bundle.validate().expect("v8 bundle must validate");
        let out8 = v8_bundle.forward_v8(&fz, true);
        assert_eq!(
            out8.eco_targets.as_ref().map(Vec::len),
            Some(NUM_ECO_TARGETS_V7)
        );
        let mut ctrl8 = MacroMetaController::from_bundle(Arc::new(v8_bundle), "v8test".into());
        assert_eq!(ctrl8.schema(), Some(MACRO_META_SCHEMA_V8));
        let adv8 = ctrl8.observe_v8_early(6720, false, &fz);
        assert!(adv8.has_eco_targets);
        assert!(adv8.has_prod_targets);
        assert!((adv8.eco_targets[ECO_PROD_SITES] - 0.5).abs() < 1e-4);
    }

    #[test]
    fn macro_meta_v9_schema_matchup_calibration_and_random_fallback() {
        let d = 8usize;
        let sh = 6usize;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let lin = |out: usize, inp: usize, bval: f32| LinearLayer {
            w: vec![vec![0.0; inp]; out],
            b: vec![bval; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut mu_comp_biases = vec![vec![0.0; NUM_COMP_V5]; NUM_MATCHUPS];
        mu_comp_biases[5][COMP_HT_STORM_ARCHON] = 1.25; // PvZ
        mu_comp_biases[3][COMP_HT_STORM_ARCHON] = -0.85; // PvT
        let mut mu_comp_br = vec![vec![0.10; NUM_COMP_V5]; NUM_MATCHUPS];
        mu_comp_br[5][COMP_HT_STORM_ARCHON] = 0.341;
        mu_comp_br[3][COMP_HT_STORM_ARCHON] = 0.133;
        let mut mu_comp_thr = vec![vec![0.35; NUM_COMP_V5]; NUM_MATCHUPS];
        mu_comp_thr[5][COMP_HT_STORM_ARCHON] = 0.38;
        mu_comp_thr[3][COMP_HT_STORM_ARCHON] = 0.26;
        let v9_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V9,
            name: MACRO_META_NAME_V9.to_owned(),
            step_loops: 112,
            feature_dim: MACRO_META_V9_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V9
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: vec![],
            matchup_names: MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect(),
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 8,
                max_loops: 2,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS_V7),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 1,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V9_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V9_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V9_FEAT_DIM, 0.0),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(8, d, 0.0),
                core_fc2: lin(d, 8, 0.0),
                step_emb: None,
                posture_head: lin(NUM_POSTURES, d, 0.0),
                threat_head: lin(NUM_THREATS, d, -2.0),
                policy_fc: lin(4, z_dim, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.0)),
                eco_head: Some(lin(NUM_ECO_TARGETS_V7, sh, 0.5)),
                critic_fc: lin(4, z_dim, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.0),
                v_head: lin(1, 4, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(vec![0.20; NUM_COMP_V5]),
                comp_calibrated_thresholds: Some(vec![0.33; NUM_COMP_V5]),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                matchup_posture_temps: Some(vec![1.0; NUM_MATCHUPS]),
                matchup_intent_temps: Some(vec![1.0; NUM_MATCHUPS]),
                matchup_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_MATCHUPS]),
                matchup_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_MATCHUPS]),
                matchup_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_MATCHUPS]),
                matchup_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_MATCHUPS]),
                matchup_comp_biases: Some(mu_comp_biases),
                matchup_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_MATCHUPS]),
                matchup_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_MATCHUPS]),
                matchup_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_MATCHUPS]),
                matchup_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_MATCHUPS]),
                matchup_comp_base_rates: Some(mu_comp_br),
                matchup_comp_calibrated_thresholds: Some(mu_comp_thr),
                matchup_threat_base_rates: Some(vec![vec![0.15; NUM_THREATS]; NUM_MATCHUPS]),
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v9_bundle.validate().expect("v9 bundle must validate");

        // Verify all-zero matchup cols (unrevealed Random) fall back cleanly to phase calibration (0.5).
        let x_rand = [0.0_f32; MACRO_META_V9_FEAT_DIM];
        let out_rand = v9_bundle.forward_v9(&x_rand, true);
        let p_rand = out_rand.comp_probs.as_ref().unwrap()[COMP_HT_STORM_ARCHON];
        assert!((p_rand - 0.5).abs() < 1e-5);

        // Verify PvZ (idx 5) vs PvT (idx 3) apply their distinct matchup residual biases.
        let mut x_pvz = [0.0_f32; MACRO_META_V9_FEAT_DIM];
        x_pvz[MM_MATCHUP_PVZ] = 1.0;
        let p_pvz = v9_bundle.forward_v9(&x_pvz, true).comp_probs.unwrap()[COMP_HT_STORM_ARCHON];
        assert!((p_pvz - sigmoid(1.25)).abs() < 1e-5);

        let mut x_pvt = [0.0_f32; MACRO_META_V9_FEAT_DIM];
        x_pvt[MM_MATCHUP_PVT] = 1.0;
        let p_pvt = v9_bundle.forward_v9(&x_pvt, true).comp_probs.unwrap()[COMP_HT_STORM_ARCHON];
        assert!((p_pvt - sigmoid(-0.85)).abs() < 1e-5);

        // Verify MacroMetaController resolves active_matchup and per-matchup comp_threshold_or / calibrated_comp_prob.
        let mut ctrl = MacroMetaController::from_bundle(Arc::new(v9_bundle), "v9test".into());
        ctrl.observe_v9_early(6720, false, &x_pvz);
        assert_eq!(ctrl.active_matchup(), Some(5));
        assert!((ctrl.comp_threshold_or(COMP_HT_STORM_ARCHON, 0.5) - 0.38).abs() < 1e-5);
        assert!((ctrl.calibrated_comp_prob(COMP_HT_STORM_ARCHON, 0.30) - 0.30).abs() < 1e-5);

        ctrl.observe_v9_early(6832, false, &x_pvt);
        assert_eq!(ctrl.active_matchup(), Some(3));
        assert!((ctrl.comp_threshold_or(COMP_HT_STORM_ARCHON, 0.5) - 0.26).abs() < 1e-5);
        assert!(ctrl.calibrated_comp_prob(COMP_HT_STORM_ARCHON, 0.30) >= 0.55);

        // Random unrevealed falls back cleanly to global comp_calibrated_thresholds (0.33).
        ctrl.observe_v9_early(6944, false, &x_rand);
        assert_eq!(ctrl.active_matchup(), None);
        assert!((ctrl.comp_threshold_or(COMP_HT_STORM_ARCHON, 0.5) - 0.33).abs() < 1e-5);

        // Verify MacroMetaTracker::extract_features_v9 canonical 9-way one-hot and Random all-zero.
        let w = World::default();
        let map = MapInfo::from_test_grids(32, 32, vec![1; 1024], None, vec![(28.0, 28.0)]);
        let data = UnitData::default();
        let structures = EnemyStructureHistory::default();
        let mut tr_pvz =
            MacroMetaTracker::new(WorkerRace::Protoss, Some(Sc2Race::Zerg), false, None, &map);
        let f_pvz = tr_pvz.extract_features_v9(&w, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert_eq!(f_pvz[MM_MATCHUP_PVZ], 1.0);
        assert_eq!(
            f_pvz[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM]
                .iter()
                .sum::<f32>(),
            1.0
        );
        let mut tr_rand = MacroMetaTracker::new(WorkerRace::Terran, None, false, None, &map);
        let f_rand =
            tr_rand.extract_features_v9(&w, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert_eq!(
            f_rand[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM]
                .iter()
                .sum::<f32>(),
            0.0
        );
    }

    #[test]
    fn macro_meta_v9_golden_parity() {
        #[derive(Deserialize)]
        struct ExpectedFixed {
            posture_logits: Vec<f32>,
            threat_logits: Vec<f32>,
            intent_logits: Vec<f32>,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            research_logits: Vec<f32>,
            research_probs: Vec<f32>,
            comp_logits: Vec<f32>,
            comp_probs: Vec<f32>,
            endgame_logits: Vec<f32>,
            endgame_probs: Vec<f32>,
            intel_logits: Vec<f32>,
            intel_probs: Vec<f32>,
            eco_targets: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct ExpectedAdaptive {
            loops_used: usize,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            research_probs: Vec<f32>,
            comp_probs: Vec<f32>,
            endgame_probs: Vec<f32>,
            intel_probs: Vec<f32>,
            eco_targets: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct GoldenCase {
            #[serde(default)]
            source: String,
            x: Vec<f32>,
            expected_fixed_max: ExpectedFixed,
            expected_adaptive: ExpectedAdaptive,
        }
        #[derive(Deserialize)]
        struct GoldenFile {
            schema: u32,
            name: String,
            model_sha256: String,
            cases: Vec<GoldenCase>,
        }

        let dir = env::var_os("MOTHMAN_MACRO_META_V9_GOLDEN_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/w29-fight-conditions/models/macro-meta-v9",
                )
            });
        let model_path = dir.join("macro_meta_v9.json");
        let golden_path = dir.join("golden_vectors.json");
        if !model_path.exists() || !golden_path.exists() {
            return;
        }
        let (bundle, sha) =
            MacroMetaBundle::from_file(&model_path).expect("load macro_meta_v9.json");
        assert_eq!(bundle.schema, MACRO_META_SCHEMA_V9);
        assert_eq!(bundle.feature_dim, MACRO_META_V9_FEAT_DIM);
        let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V9
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        assert_eq!(bundle.feature_names, expected_names);
        let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
        assert_eq!(bundle.matchup_names, expected_mu);

        let golden: GoldenFile = serde_json::from_str(
            &fs::read_to_string(&golden_path).expect("read v9 golden_vectors.json"),
        )
        .expect("parse v9 golden_vectors.json");
        assert_eq!(golden.schema, MACRO_META_SCHEMA_V9);
        assert_eq!(golden.name, MACRO_META_NAME_V9);
        assert_eq!(golden.model_sha256, sha);
        assert_eq!(golden.cases.len(), 32);

        let mut max_diff = 0.0_f32;
        let mut unrevealed_count = 0usize;
        let mut check = |label: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label} len mismatch");
            let d = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            max_diff = max_diff.max(d);
            assert!(d < 1e-4, "{label} max_diff {d} >= 1e-4");
        };

        for (idx, case) in golden.cases.iter().enumerate() {
            assert_eq!(case.x.len(), MACRO_META_V9_FEAT_DIM);
            if matchup_index_from_onehot(&case.x[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM]).is_none()
            {
                unrevealed_count += 1;
            }
            let mut x_arr = [0.0_f32; MACRO_META_V9_FEAT_DIM];
            x_arr.copy_from_slice(&case.x);
            let tag = format!("v9_case_{idx}({})", case.source);

            let fixed = bundle.forward_v9(&x_arr, false);
            check(
                &format!("{tag}:f.pl"),
                &fixed.posture_logits,
                &case.expected_fixed_max.posture_logits,
            );
            check(
                &format!("{tag}:f.tl"),
                &fixed.threat_logits,
                &case.expected_fixed_max.threat_logits,
            );
            check(
                &format!("{tag}:f.il"),
                &fixed.intent_logits,
                &case.expected_fixed_max.intent_logits,
            );
            check(
                &format!("{tag}:f.pp"),
                &fixed.posture_probs,
                &case.expected_fixed_max.posture_probs,
            );
            check(
                &format!("{tag}:f.tp"),
                &fixed.threat_probs,
                &case.expected_fixed_max.threat_probs,
            );
            check(
                &format!("{tag}:f.ip"),
                &fixed.intent_probs,
                &case.expected_fixed_max.intent_probs,
            );
            check(
                &format!("{tag}:f.qv"),
                &fixed.q_values,
                &case.expected_fixed_max.q_values,
            );
            check(
                &format!("{tag}:f.vv"),
                &[fixed.v_value],
                &[case.expected_fixed_max.v_value],
            );
            check(
                &format!("{tag}:f.rr"),
                &fixed.reranked_intent_probs,
                &case.expected_fixed_max.reranked_intent_probs,
            );
            check(
                &format!("{tag}:f.rl"),
                fixed.research_logits.as_ref().unwrap(),
                &case.expected_fixed_max.research_logits,
            );
            check(
                &format!("{tag}:f.rp"),
                fixed.research_probs.as_ref().unwrap(),
                &case.expected_fixed_max.research_probs,
            );
            check(
                &format!("{tag}:f.cl"),
                fixed.comp_logits.as_ref().unwrap(),
                &case.expected_fixed_max.comp_logits,
            );
            check(
                &format!("{tag}:f.cp"),
                fixed.comp_probs.as_ref().unwrap(),
                &case.expected_fixed_max.comp_probs,
            );
            check(
                &format!("{tag}:f.el"),
                fixed.endgame_logits.as_ref().unwrap(),
                &case.expected_fixed_max.endgame_logits,
            );
            check(
                &format!("{tag}:f.ep"),
                fixed.endgame_probs.as_ref().unwrap(),
                &case.expected_fixed_max.endgame_probs,
            );
            check(
                &format!("{tag}:f.inl"),
                fixed.intel_logits.as_ref().unwrap(),
                &case.expected_fixed_max.intel_logits,
            );
            check(
                &format!("{tag}:f.inp"),
                fixed.intel_probs.as_ref().unwrap(),
                &case.expected_fixed_max.intel_probs,
            );
            check(
                &format!("{tag}:f.eco"),
                fixed.eco_targets.as_ref().unwrap(),
                &case.expected_fixed_max.eco_targets,
            );

            let adapt = bundle.forward_v9(&x_arr, true);
            assert_eq!(
                adapt.loops_used, case.expected_adaptive.loops_used,
                "{tag}:loops_used"
            );
            check(
                &format!("{tag}:a.pp"),
                &adapt.posture_probs,
                &case.expected_adaptive.posture_probs,
            );
            check(
                &format!("{tag}:a.tp"),
                &adapt.threat_probs,
                &case.expected_adaptive.threat_probs,
            );
            check(
                &format!("{tag}:a.ip"),
                &adapt.intent_probs,
                &case.expected_adaptive.intent_probs,
            );
            check(
                &format!("{tag}:a.qv"),
                &adapt.q_values,
                &case.expected_adaptive.q_values,
            );
            check(
                &format!("{tag}:a.vv"),
                &[adapt.v_value],
                &[case.expected_adaptive.v_value],
            );
            check(
                &format!("{tag}:a.rr"),
                &adapt.reranked_intent_probs,
                &case.expected_adaptive.reranked_intent_probs,
            );
            check(
                &format!("{tag}:a.rp"),
                adapt.research_probs.as_ref().unwrap(),
                &case.expected_adaptive.research_probs,
            );
            check(
                &format!("{tag}:a.cp"),
                adapt.comp_probs.as_ref().unwrap(),
                &case.expected_adaptive.comp_probs,
            );
            check(
                &format!("{tag}:a.ep"),
                adapt.endgame_probs.as_ref().unwrap(),
                &case.expected_adaptive.endgame_probs,
            );
            check(
                &format!("{tag}:a.inp"),
                adapt.intel_probs.as_ref().unwrap(),
                &case.expected_adaptive.intel_probs,
            );
            check(
                &format!("{tag}:a.eco"),
                adapt.eco_targets.as_ref().unwrap(),
                &case.expected_adaptive.eco_targets,
            );
        }
        assert!(
            unrevealed_count >= 2,
            "expected >=2 random_unrevealed cases, got {unrevealed_count}"
        );
        println!(
            "macro_meta_v9 golden parity: {} cases (incl. {} random_unrevealed), max_abs_diff = {:.3e}",
            golden.cases.len(),
            unrevealed_count,
            max_diff
        );
    }

    #[test]
    fn w34_model_dominance_tech_gate_and_prefer_army_monotonicity() {
        // Active MacroMeta without survival override strictly suppresses p < tau (no static floor).
        assert_eq!(
            macro_meta_tech_gate(true, 0.12, 0.10, 0.30, false, 0.90, 0.65),
            0.0
        );
        // Active MacroMeta above tau lifts cleanly via calibrated_comp_signal.
        let above = macro_meta_tech_gate(true, 0.35, 0.10, 0.30, false, 0.90, 0.0);
        assert!((0.55..=0.95).contains(&above));
        // Survival override (AA / cloak / worker_raid) always enforces at least survival_floor.
        let surv = macro_meta_tech_gate(true, 0.05, 0.10, 0.30, true, 0.88, 0.0);
        assert!(surv >= 0.88);
        // Inactive MacroMeta without survival override falls back to inactive_fallback.
        assert!(
            (macro_meta_tech_gate(false, 0.05, 0.10, 0.30, false, 0.88, 0.42) - 0.42).abs() < 1e-6
        );

        // `combine_prefer_army` is strictly monotonic: a calm legacy observer snapshot cannot clear it.
        let after_meta = combine_prefer_army(false, true, false);
        assert!(after_meta);
        assert!(combine_prefer_army(after_meta, false, false));
        assert!(!combine_prefer_army(false, false, false));
    }

    #[test]
    fn macro_meta_v10_schema_extraction_addon_targets_and_compat() {
        let d = 8usize;
        let sh = 6usize;
        let z_dim = d + NUM_POSTURES + NUM_THREATS;
        let lin = |out: usize, inp: usize, bias: f32| LinearLayer {
            w: vec![vec![0.0; inp]; out],
            b: vec![bias; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut eco_b = vec![0.5; NUM_ECO_TARGETS_V10];
        eco_b[ECO_TERRAN_RAX_REACTOR_SHARE] = 0.72;
        eco_b[ECO_TERRAN_FAC_SP_REACTOR_SHARE] = 0.44;
        let v10_bundle = MacroMetaBundle {
            schema: MACRO_META_SCHEMA_V10,
            name: MACRO_META_NAME_V10.to_owned(),
            step_loops: 112,
            feature_dim: MACRO_META_V10_FEAT_DIM,
            feature_names: MACRO_FEATURE_NAMES_V10
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            posture_names: vec![],
            threat_names: vec![],
            intent_names: vec![],
            intel_names: vec![],
            eco_target_names: ECO_TARGET_NAMES_V10.iter().map(|&s| s.to_owned()).collect(),
            matchup_names: MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect(),
            dims: MacroMetaDims {
                d,
                loop_mid_dim: 8,
                max_loops: 2,
                pol_h: 4,
                strat_h: Some(sh),
                crit_h: 4,
                num_research: Some(NUM_RESEARCH_V5),
                num_comp: Some(NUM_COMP_V5),
                num_intel: Some(NUM_INTEL_V5),
                num_eco_targets: Some(NUM_ECO_TARGETS_V10),
            },
            adaptive_exit: AdaptiveExitConfig {
                kl_thresh: 0.0,
                min_loops: 1,
                fixedpt_eps: 0.01,
            },
            norm: NormParams {
                mean: vec![0.0; MACRO_META_V10_FEAT_DIM],
                inv_std: vec![1.0; MACRO_META_V10_FEAT_DIM],
            },
            weights: MacroMetaWeights {
                pre_fc: lin(d, MACRO_META_V10_FEAT_DIM, 0.0),
                pre_ln: ln(d),
                core_ln: ln(d),
                core_fc1: lin(8, d, 0.0),
                core_fc2: lin(d, 8, 0.0),
                step_emb: None,
                posture_head: lin(NUM_POSTURES, d, 0.0),
                threat_head: lin(NUM_THREATS, d, -2.0),
                policy_fc: lin(4, z_dim, 0.0),
                policy_ln: ln(4),
                intent_head: lin(NUM_INTENTS, 4, 0.0),
                strat_fc: Some(lin(sh, z_dim, 0.0)),
                strat_ln: Some(ln(sh)),
                research_head: Some(lin(NUM_RESEARCH_V5, sh, 0.0)),
                comp_head: Some(lin(NUM_COMP_V5, sh, 0.0)),
                endgame_head: Some(lin(NUM_ENDGAME, sh, 0.0)),
                intel_head: Some(lin(NUM_INTEL_V5, sh, 0.0)),
                eco_head: Some(LinearLayer {
                    w: vec![vec![0.0; sh]; NUM_ECO_TARGETS_V10],
                    b: eco_b,
                }),
                critic_fc: lin(4, z_dim, 0.0),
                critic_ln: ln(4),
                q_head: lin(NUM_INTENTS, 4, 0.0),
                v_head: lin(1, 4, 0.0),
            },
            calibration: MacroMetaCalibration {
                posture_temp: 1.0,
                threat_temps: [1.0, 1.0],
                intent_temp: 1.0,
                research_temps: Some(vec![1.0; NUM_RESEARCH_V5]),
                comp_temps: Some(vec![1.0; NUM_COMP_V5]),
                endgame_temps: Some([1.0; NUM_ENDGAME]),
                intel_temps: Some(vec![1.0; NUM_INTEL_V5]),
                phase_posture_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_intent_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                phase_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_PHASE_BUCKETS]),
                phase_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_PHASE_BUCKETS]),
                phase_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_PHASE_BUCKETS]),
                phase_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                phase_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_PHASE_BUCKETS]),
                comp_base_rates: Some(vec![0.20; NUM_COMP_V5]),
                comp_calibrated_thresholds: Some(vec![0.33; NUM_COMP_V5]),
                threat_base_rates: Some(vec![0.15; NUM_THREATS]),
                matchup_posture_temps: Some(vec![1.0; NUM_MATCHUPS]),
                matchup_intent_temps: Some(vec![1.0; NUM_MATCHUPS]),
                matchup_threat_temps: Some(vec![vec![1.0; NUM_THREATS]; NUM_MATCHUPS]),
                matchup_research_temps: Some(vec![vec![1.0; NUM_RESEARCH_V5]; NUM_MATCHUPS]),
                matchup_research_biases: Some(vec![vec![0.0; NUM_RESEARCH_V5]; NUM_MATCHUPS]),
                matchup_comp_temps: Some(vec![vec![1.0; NUM_COMP_V5]; NUM_MATCHUPS]),
                matchup_comp_biases: Some(vec![vec![0.0; NUM_COMP_V5]; NUM_MATCHUPS]),
                matchup_endgame_temps: Some(vec![vec![1.0; NUM_ENDGAME]; NUM_MATCHUPS]),
                matchup_endgame_biases: Some(vec![vec![0.0; NUM_ENDGAME]; NUM_MATCHUPS]),
                matchup_intel_temps: Some(vec![vec![1.0; NUM_INTEL_V5]; NUM_MATCHUPS]),
                matchup_intel_biases: Some(vec![vec![0.0; NUM_INTEL_V5]; NUM_MATCHUPS]),
                matchup_comp_base_rates: Some(vec![vec![0.20; NUM_COMP_V5]; NUM_MATCHUPS]),
                matchup_comp_calibrated_thresholds: Some(vec![
                    vec![0.33; NUM_COMP_V5];
                    NUM_MATCHUPS
                ]),
                matchup_threat_base_rates: Some(vec![vec![0.15; NUM_THREATS]; NUM_MATCHUPS]),
            },
            q_rerank: MacroMetaQRerank {
                beta: 0.5,
                min_pro_prob: 0.03,
                q_clip: 1.0,
            },
        };
        v10_bundle.validate().expect("v10 bundle must validate");

        // 1. Live feature extraction for M-A (60s losses, forward attack proxy, delta army) & M-C (Terran addons).
        let map = MapInfo::from_test_grids(
            128,
            128,
            vec![1; 128 * 128],
            None,
            vec![(20.0, 20.0), (100.0, 100.0)],
        );
        let mut data = UnitData::default();
        for (uid, mc, vc, structure) in [
            (18u32, 400u32, 0u32, true), // CommandCenter
            (21, 150, 0, true),          // Barracks
            (37, 50, 25, true),          // BarracksTechLab
            (38, 50, 50, true),          // BarracksReactor
            (39, 50, 25, true),          // FactoryTechLab
            (40, 50, 50, true),          // FactoryReactor
            (42, 50, 50, true),          // StarportReactor
            (45, 50, 0, false),          // SCV
            (48, 50, 0, false),          // Marine
            (110, 75, 25, false),        // Roach (val=100)
        ] {
            data.units.insert(
                uid,
                crate::world::UnitType {
                    mineral_cost: mc,
                    vespene_cost: vc,
                    structure,
                    ground_range: if structure || uid == 45 { 0.0 } else { 5.0 },
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 6720,
            ..Default::default()
        };
        let add_u = |map_u: &mut HashMap<u64, Unit>, tag: u64, kind: u32, x: f32, y: f32| {
            map_u.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    health: 100.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        };
        // Home CC at (20,20), 4 Barracks (3 Reactors, 1 TechLab), 1 Fac TechLab, 1 Fac Reactor, 1 SP Reactor.
        add_u(&mut w.allies, 1, 18, 20.0, 20.0);
        for t in 10..14 {
            add_u(&mut w.allies, t, 21, 24.0, 24.0);
        }
        for t in 20..23 {
            add_u(&mut w.allies, t, 38, 26.5, 23.5);
        }
        add_u(&mut w.allies, 23, 37, 26.5, 23.5);
        add_u(&mut w.allies, 24, 39, 26.5, 23.5);
        add_u(&mut w.allies, 25, 40, 26.5, 23.5);
        add_u(&mut w.allies, 26, 42, 26.5, 23.5);
        // 2 SCVs + 4 Marines forward at (90,90); 4 enemy Roaches forward at (92,92).
        add_u(&mut w.allies, 30, 45, 20.0, 21.0);
        add_u(&mut w.allies, 31, 45, 20.0, 22.0);
        for t in 40..44 {
            add_u(&mut w.allies, t, 48, 90.0, 90.0);
        }
        for t in 100..104 {
            add_u(&mut w.enemies, t, 110, 92.0, 92.0);
        }

        let mut structures = EnemyStructureHistory::default();
        let mut tracker = MacroMetaTracker::new(
            WorkerRace::Terran,
            Some(Sc2Race::Zerg),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        structures.observe(&w, &data);
        tracker.observe(&w, &data, &structures);
        let _ = tracker.extract_features_v10(&w, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));

        // 10s later: 1 SCV + 2 forward Marines die (val=100), 4 forward enemy Roaches die (val=400).
        w.tick = 6944;
        w.dead_units = vec![30, 40, 41, 100, 101, 102, 103];
        for dead in &w.dead_units {
            w.allies.remove(dead);
            w.enemies.remove(dead);
        }
        tracker.observe(&w, &data, &structures);
        let f10 = tracker.extract_features_v10(&w, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));

        assert!((f10[MM_OWN_ARMY_VAL_LOST_60S] - (100.0 / 2000.0)).abs() < 1e-5);
        assert!((f10[MM_OWN_WORKERS_LOST_60S] - (1.0 / 10.0)).abs() < 1e-5);
        assert!((f10[MM_NET_ARMY_TRADE_60S] - ((400.0 - 100.0) / 1000.0_f32).tanh()).abs() < 1e-5);
        assert!((f10[MM_DELTA_OWN_ARMY_VAL_60S] - (-100.0 / 2000.0)).abs() < 1e-5);
        assert!(
            (f10[MM_ATTACK_OUTCOME_PROXY_60S] - ((400.0 - 100.0) / 800.0_f32).tanh()).abs() < 1e-5
        );
        // Group M-C: 3/4 rax reactor, 1/4 rax techlab, 3/4 rax reactor share, 2/3 fac+sp reactor share.
        assert!((f10[MM_OWN_RAX_REACTOR_FRAC] - 0.75).abs() < 1e-5);
        assert!((f10[MM_OWN_RAX_TECHLAB_FRAC] - 0.25).abs() < 1e-5);
        assert!((f10[MM_OWN_RAX_REACTOR_SHARE] - 0.75).abs() < 1e-5);
        assert!((f10[MM_OWN_FAC_SP_REACTOR_SHARE] - (2.0 / 3.0)).abs() < 1e-5);

        // Non-Terran zeroes M-C cleanly.
        let mut z_tracker = MacroMetaTracker::new(
            WorkerRace::Zerg,
            Some(Sc2Race::Terran),
            false,
            Some((20.0, 20.0)),
            &map,
        );
        let zf10 =
            z_tracker.extract_features_v10(&w, &map, &data, &structures, 1.0, ([0.0; 5], 0.0));
        assert_eq!(
            zf10[MM_OWN_RAX_REACTOR_FRAC..MACRO_META_V10_FEAT_DIM],
            [0.0; 4]
        );

        // 2. Controller forward_v10 & observe_v10_early expose has_addon_targets & eco_targets[7..9].
        let mut ctrl = MacroMetaController::from_bundle(Arc::new(v10_bundle), "v10test".into());
        assert_eq!(ctrl.schema(), Some(MACRO_META_SCHEMA_V10));
        let adv = ctrl.observe_v10_early(6944, false, &f10);
        assert!(adv.active && adv.has_eco_targets && adv.has_prod_targets && adv.has_addon_targets);
        assert_eq!(ctrl.active_matchup(), Some(2)); // TvZ
        assert!((adv.eco_targets[ECO_TERRAN_RAX_REACTOR_SHARE] - 0.72).abs() < 1e-5);
        assert!((adv.eco_targets[ECO_TERRAN_FAC_SP_REACTOR_SHARE] - 0.44).abs() < 1e-5);
    }

    #[test]
    #[ignore = "B7 golden parity: set MOTHMAN_MACRO_META_V10_GOLDEN_DIR once v10 bundle is exported"]
    fn macro_meta_v10_golden_parity() {
        #[derive(Deserialize)]
        struct ExpectedFixed {
            posture_logits: Vec<f32>,
            threat_logits: Vec<f32>,
            intent_logits: Vec<f32>,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            research_logits: Vec<f32>,
            research_probs: Vec<f32>,
            comp_logits: Vec<f32>,
            comp_probs: Vec<f32>,
            endgame_logits: Vec<f32>,
            endgame_probs: Vec<f32>,
            intel_logits: Vec<f32>,
            intel_probs: Vec<f32>,
            eco_targets: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct ExpectedAdaptive {
            loops_used: usize,
            posture_probs: Vec<f32>,
            threat_probs: Vec<f32>,
            intent_probs: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
            reranked_intent_probs: Vec<f32>,
            research_probs: Vec<f32>,
            comp_probs: Vec<f32>,
            endgame_probs: Vec<f32>,
            intel_probs: Vec<f32>,
            eco_targets: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct GoldenCase {
            #[serde(default)]
            source: String,
            x: Vec<f32>,
            expected_fixed_max: ExpectedFixed,
            expected_adaptive: ExpectedAdaptive,
        }
        #[derive(Deserialize)]
        struct GoldenFile {
            schema: u32,
            name: String,
            model_sha256: String,
            cases: Vec<GoldenCase>,
        }

        let dir = env::var_os("MOTHMAN_MACRO_META_V10_GOLDEN_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/w35-v10-v7/models/macro-meta-v10",
                )
            });
        let model_path = dir.join("macro_meta_v10.json");
        let golden_path = dir.join("golden_vectors.json");
        if !model_path.exists() || !golden_path.exists() {
            return;
        }
        let (bundle, sha) =
            MacroMetaBundle::from_file(&model_path).expect("load macro_meta_v10.json");
        assert_eq!(bundle.schema, MACRO_META_SCHEMA_V10);
        assert_eq!(bundle.feature_dim, MACRO_META_V10_FEAT_DIM);
        let expected_names: Vec<String> = MACRO_FEATURE_NAMES_V10
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        assert_eq!(bundle.feature_names, expected_names);
        let expected_eco: Vec<String> =
            ECO_TARGET_NAMES_V10.iter().map(|&s| s.to_owned()).collect();
        assert_eq!(bundle.eco_target_names, expected_eco);
        let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
        assert_eq!(bundle.matchup_names, expected_mu);

        let golden: GoldenFile = serde_json::from_str(
            &fs::read_to_string(&golden_path).expect("read v10 golden_vectors.json"),
        )
        .expect("parse v10 golden_vectors.json");
        assert_eq!(golden.schema, MACRO_META_SCHEMA_V10);
        assert_eq!(golden.name, MACRO_META_NAME_V10);
        assert_eq!(golden.model_sha256, sha);
        assert!(golden.cases.len() >= 16);

        let mut max_diff = 0.0_f32;
        let mut unrevealed_count = 0usize;
        let mut check = |label: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label} len mismatch");
            let d = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            max_diff = max_diff.max(d);
            assert!(d < 1e-4, "{label} max_diff {d} >= 1e-4");
        };

        for (idx, case) in golden.cases.iter().enumerate() {
            assert_eq!(case.x.len(), MACRO_META_V10_FEAT_DIM);
            if matchup_index_from_onehot(&case.x[MM_MATCHUP_TVT..MACRO_META_V9_FEAT_DIM]).is_none()
            {
                unrevealed_count += 1;
            }
            let mut x_arr = [0.0_f32; MACRO_META_V10_FEAT_DIM];
            x_arr.copy_from_slice(&case.x);
            let tag = format!("v10_case_{idx}({})", case.source);

            let fixed = bundle.forward_v10(&x_arr, false);
            check(
                &format!("{tag}:f.pl"),
                &fixed.posture_logits,
                &case.expected_fixed_max.posture_logits,
            );
            check(
                &format!("{tag}:f.tl"),
                &fixed.threat_logits,
                &case.expected_fixed_max.threat_logits,
            );
            check(
                &format!("{tag}:f.il"),
                &fixed.intent_logits,
                &case.expected_fixed_max.intent_logits,
            );
            check(
                &format!("{tag}:f.pp"),
                &fixed.posture_probs,
                &case.expected_fixed_max.posture_probs,
            );
            check(
                &format!("{tag}:f.tp"),
                &fixed.threat_probs,
                &case.expected_fixed_max.threat_probs,
            );
            check(
                &format!("{tag}:f.ip"),
                &fixed.intent_probs,
                &case.expected_fixed_max.intent_probs,
            );
            check(
                &format!("{tag}:f.qv"),
                &fixed.q_values,
                &case.expected_fixed_max.q_values,
            );
            check(
                &format!("{tag}:f.vv"),
                &[fixed.v_value],
                &[case.expected_fixed_max.v_value],
            );
            check(
                &format!("{tag}:f.rr"),
                &fixed.reranked_intent_probs,
                &case.expected_fixed_max.reranked_intent_probs,
            );
            check(
                &format!("{tag}:f.rl"),
                fixed.research_logits.as_ref().unwrap(),
                &case.expected_fixed_max.research_logits,
            );
            check(
                &format!("{tag}:f.rp"),
                fixed.research_probs.as_ref().unwrap(),
                &case.expected_fixed_max.research_probs,
            );
            check(
                &format!("{tag}:f.cl"),
                fixed.comp_logits.as_ref().unwrap(),
                &case.expected_fixed_max.comp_logits,
            );
            check(
                &format!("{tag}:f.cp"),
                fixed.comp_probs.as_ref().unwrap(),
                &case.expected_fixed_max.comp_probs,
            );
            check(
                &format!("{tag}:f.el"),
                fixed.endgame_logits.as_ref().unwrap(),
                &case.expected_fixed_max.endgame_logits,
            );
            check(
                &format!("{tag}:f.ep"),
                fixed.endgame_probs.as_ref().unwrap(),
                &case.expected_fixed_max.endgame_probs,
            );
            check(
                &format!("{tag}:f.inl"),
                fixed.intel_logits.as_ref().unwrap(),
                &case.expected_fixed_max.intel_logits,
            );
            check(
                &format!("{tag}:f.inp"),
                fixed.intel_probs.as_ref().unwrap(),
                &case.expected_fixed_max.intel_probs,
            );
            check(
                &format!("{tag}:f.eco"),
                fixed.eco_targets.as_ref().unwrap(),
                &case.expected_fixed_max.eco_targets,
            );

            let adapt = bundle.forward_v10(&x_arr, true);
            assert_eq!(
                adapt.loops_used, case.expected_adaptive.loops_used,
                "{tag}:loops_used"
            );
            check(
                &format!("{tag}:a.pp"),
                &adapt.posture_probs,
                &case.expected_adaptive.posture_probs,
            );
            check(
                &format!("{tag}:a.tp"),
                &adapt.threat_probs,
                &case.expected_adaptive.threat_probs,
            );
            check(
                &format!("{tag}:a.ip"),
                &adapt.intent_probs,
                &case.expected_adaptive.intent_probs,
            );
            check(
                &format!("{tag}:a.qv"),
                &adapt.q_values,
                &case.expected_adaptive.q_values,
            );
            check(
                &format!("{tag}:a.vv"),
                &[adapt.v_value],
                &[case.expected_adaptive.v_value],
            );
            check(
                &format!("{tag}:a.rr"),
                &adapt.reranked_intent_probs,
                &case.expected_adaptive.reranked_intent_probs,
            );
            check(
                &format!("{tag}:a.rp"),
                adapt.research_probs.as_ref().unwrap(),
                &case.expected_adaptive.research_probs,
            );
            check(
                &format!("{tag}:a.cp"),
                adapt.comp_probs.as_ref().unwrap(),
                &case.expected_adaptive.comp_probs,
            );
            check(
                &format!("{tag}:a.ep"),
                adapt.endgame_probs.as_ref().unwrap(),
                &case.expected_adaptive.endgame_probs,
            );
            check(
                &format!("{tag}:a.inp"),
                adapt.intel_probs.as_ref().unwrap(),
                &case.expected_adaptive.intel_probs,
            );
            check(
                &format!("{tag}:a.eco"),
                adapt.eco_targets.as_ref().unwrap(),
                &case.expected_adaptive.eco_targets,
            );
        }
        println!(
            "macro_meta_v10 golden parity: {} cases (incl. {} random_unrevealed), max_abs_diff = {:.3e}",
            golden.cases.len(),
            unrevealed_count,
            max_diff
        );
    }

    #[test]
    fn w35_ready_facility_upgrade_prob_lifts_active_model_and_preserves_dominance() {
        // Inactive MacroMeta preserves exact fallback (zero drift).
        assert!(
            (ready_facility_upgrade_prob(
                false,
                0.0,
                RESEARCH_HEAD_BASE_RATES[RES_ATK_ARM_1],
                0.50,
                0.62
            ) - 0.62)
                .abs()
                < 1e-6
        );

        // Active MacroMeta below calibrated activation floor strictly returns 0.0 (model dominance).
        assert_eq!(
            ready_facility_upgrade_prob(
                true,
                0.0,
                RESEARCH_HEAD_BASE_RATES[RES_ATK_ARM_1],
                0.50,
                0.62
            ),
            0.0
        );
        assert_eq!(
            ready_facility_upgrade_prob(
                true,
                0.01,
                RESEARCH_HEAD_BASE_RATES[RES_SPLASH_TECH],
                0.50,
                0.62
            ),
            0.0
        );
        assert_eq!(
            ready_facility_upgrade_prob(true, f32::NAN, 0.06, 0.50, 0.62),
            0.0
        );

        // Realistic MacroMeta v9 marginal probs on ready facilities (Evo/Spire/Lurker/Forge/Storm)
        // cleanly outscore core_open_floor while remaining strictly monotonic in raw_p.
        let evo_lo = ready_facility_upgrade_prob(
            true,
            0.06,
            RESEARCH_HEAD_BASE_RATES[RES_ATK_ARM_1],
            0.50,
            0.62,
        );
        let evo_hi = ready_facility_upgrade_prob(
            true,
            0.24,
            RESEARCH_HEAD_BASE_RATES[RES_ATK_ARM_1],
            0.50,
            0.62,
        );
        assert!(evo_lo > 0.68 && evo_lo < evo_hi && evo_hi <= 0.96);

        let lurker_p = ready_facility_upgrade_prob(
            true,
            0.05,
            RESEARCH_HEAD_BASE_RATES[RES_SPLASH_TECH],
            0.55,
            0.62,
        );
        let core_floor = soft_spend_utility(0.55, 0.0, 1.0, 300, 150, 75, 25);
        let lurker_u = soft_spend_utility(lurker_p, 0.0, 1.0, 300, 150, 150, 150);
        assert!(
            lurker_u > core_floor,
            "funded ready-facility Lurker upgrade ({lurker_u:.3}) must clear core_open_floor ({core_floor:.3})"
        );
    }
}
