//! Canonical <= 16-node spatial MapGraph matching `pro_ops_extract.py` (#383 + #389 + W16 v3) 1:1.
//! Extracts exact `node_feats [16, 28]`, `global_feats [22]`, and `node_mask [16]` strictly
//! from fog-of-war-only SC2 observations (`World` + `EnemyStructureHistory` + `MapInfo`).

use crate::{
    economy::WorkerRace,
    owm::EnemyStructureHistory,
    transport::game::Sc2Race,
    world::{MapInfo, Unit, UnitData, World},
};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};

pub const MAX_MAP_NODES: usize = 16;
pub const OPS_NODE_FEAT_DIM: usize = 26;
pub const OPS_GLOBAL_FEAT_DIM: usize = 12;
pub const OPS_NODE_FEAT_DIM_V2: usize = 27;
pub const OPS_GLOBAL_FEAT_DIM_V2: usize = 14;
pub const OPS_NODE_FEAT_DIM_V3: usize = 28;
pub const OPS_GLOBAL_FEAT_DIM_V3: usize = 22;
pub const OPS_GLOBAL_FEAT_DIM_V6: usize = 31;
pub const OPS_GLOBAL_FEAT_DIM_V7: usize = 39;
pub const OPS_NODE_FEAT_DIM_V4: usize = 32;
pub const OPS_NODE_FEAT_DIM_V5: usize = 38;
pub const OPS_NODE_FEAT_DIM_V7: usize = 45;
pub const OPS_EDGE_FEAT_DIM_V4: usize = 6;

// Canonical `pro_ops_extract.py` node feature layout (`0..27`).
// Always index node feature arrays through these constants to make slot scrambling impossible.
pub const NF_NODE_TYPE_OWN_BASE: usize = 0;
pub const NF_NODE_TYPE_ENEMY_BASE: usize = 1;
pub const NF_NODE_TYPE_NEUTRAL_EXP: usize = 2;
pub const NF_NODE_TYPE_WATCHTOWER_CHOKE: usize = 3;
pub const NF_DIST_OWN_MAIN: usize = 4;
pub const NF_DIST_ENEMY_MAIN: usize = 5;
pub const NF_OWN_ARMY_VAL: usize = 6;
pub const NF_OWN_WORKER_CNT: usize = 7;
pub const NF_OWN_STATIC_DEF_VAL: usize = 8;
pub const NF_SEEN_ENEMY_ARMY_VAL: usize = 9;
pub const NF_SEEN_ENEMY_WORKER_CNT: usize = 10;
pub const NF_SEEN_ENEMY_STATIC_DEF_VAL: usize = 11;
pub const NF_MIN_DIST_OWN_ARMY: usize = 12;
pub const NF_MIN_DIST_SEEN_ENEMY_ARMY: usize = 13;
pub const NF_TIME_SINCE_SCOUTED: usize = 14;
pub const NF_RECENTLY_ATTACKED: usize = 15;
pub const NF_IS_FORWARD_RALLY_CAND: usize = 16;
pub const NF_REMAINING_MINERALS_FRAC: usize = 17;
pub const NF_RUNBY_EXPOSURE: usize = 18;
pub const NF_FLANK_ANGLE: usize = 19;
pub const NF_OWN_GROUND_SUSTAIN_VAL: usize = 20;
pub const NF_OWN_AA_RADAR_VAL: usize = 21;
pub const NF_SEEN_ENEMY_GROUND_SUSTAIN_VAL: usize = 22;
pub const NF_SEEN_ENEMY_AA_RADAR_VAL: usize = 23;
pub const NF_OWN_TRANSIT_HERE: usize = 24;
pub const NF_SEEN_ENEMY_TRANSIT_HERE: usize = 25;
pub const NF_REMAINING_GAS_FRAC: usize = 26;
pub const NF_NODE_LOCAL_VAL_ADV: usize = 27;
pub const NF_CREEP_OR_VISION_COVERAGE_FRAC: usize = 28;
pub const NF_OWN_PRODUCTION_NEAR_NODE_NORM: usize = 29;
pub const NF_ISOLATED_ENEMY_STRUCT_FLAG: usize = 30;
pub const NF_PREV_10S_OWN_ARMY_CENTROID_DIST_NORM: usize = 31;
pub const NF_ENEMY_CREEP_COVERAGE_FRAC: usize = 32;
pub const NF_NODE_ELEVATION_REL_NORM: usize = 33;
pub const NF_NODE_CHOKE_OPENNESS: usize = 34;
pub const NF_NODE_HAS_RAMP_ACCESS_FLAG: usize = 35;
pub const NF_SEEN_ENEMY_SIEGE_VAL_NEAR: usize = 36;
pub const NF_OWN_SIEGE_VAL_NEAR: usize = 37;
// W34/W35 v7 appended node features (`38..44`: O-A own creep/vision, O-B spread, O-C 60s losses).
pub const NF_OWN_CREEP_COVERAGE_FRAC: usize = 38;
pub const NF_OWN_VISION_ONLY_NORM: usize = 39;
pub const NF_OWN_ARMY_SPREAD_RADIUS_NORM: usize = 40;
pub const NF_SEEN_ENEMY_ARMY_SPREAD_RADIUS_NORM: usize = 41;
pub const NF_NODE_OWN_LOSS_60S: usize = 42;
pub const NF_NODE_OBS_ENEMY_LOSS_60S: usize = 43;
pub const NF_NODE_NET_TRADE_60S: usize = 44;

pub const EF_DIST_IJ_NORM: usize = 0;
pub const EF_FORWARD_DELTA_IJ: usize = 1;
pub const EF_LATERAL_DELTA_IJ: usize = 2;
pub const EF_SAME_HALF_FLAG: usize = 3;
pub const EF_NEIGHBOR_RING_FLAG: usize = 4;
pub const EF_FLANK_ARC_SCORE_IJ: usize = 5;

pub const EDGE_FEATURE_NAMES_V4: [&str; OPS_EDGE_FEAT_DIM_V4] = [
    "dist_ij_norm",
    "forward_delta_ij",
    "lateral_delta_ij",
    "same_half_flag",
    "neighbor_ring_flag",
    "flank_arc_score_ij",
];

pub const NODE_FEATURE_NAMES_V3: [&str; OPS_NODE_FEAT_DIM_V3] = [
    "node_type_own_base",
    "node_type_enemy_base",
    "node_type_neutral_exp",
    "node_type_watchtower_choke",
    "dist_to_own_main_norm",
    "dist_to_enemy_main_norm",
    "own_army_val_near",
    "own_worker_cnt_near",
    "own_static_def_val",
    "seen_enemy_army_val_near",
    "seen_enemy_worker_cnt_near",
    "seen_enemy_static_def_val",
    "min_dist_own_army_to_node",
    "min_dist_seen_enemy_army_to_node",
    "time_since_scouted_norm",
    "recently_attacked_flag",
    "is_forward_rally_cand",
    "remaining_minerals_frac",
    "runby_exposure_score",
    "flank_angle_score",
    "own_ground_sustain_val",
    "own_aa_radar_val",
    "seen_enemy_ground_sustain_val",
    "seen_enemy_aa_radar_val",
    "own_transit_here_flag",
    "seen_enemy_transit_here_flag",
    "remaining_gas_frac",
    "node_local_val_adv",
];

pub const NODE_FEATURE_NAMES_V4: [&str; OPS_NODE_FEAT_DIM_V4] = [
    "node_type_own_base",
    "node_type_enemy_base",
    "node_type_neutral_exp",
    "node_type_watchtower_choke",
    "dist_to_own_main_norm",
    "dist_to_enemy_main_norm",
    "own_army_val_near",
    "own_worker_cnt_near",
    "own_static_def_val",
    "seen_enemy_army_val_near",
    "seen_enemy_worker_cnt_near",
    "seen_enemy_static_def_val",
    "min_dist_own_army_to_node",
    "min_dist_seen_enemy_army_to_node",
    "time_since_scouted_norm",
    "recently_attacked_flag",
    "is_forward_rally_cand",
    "remaining_minerals_frac",
    "runby_exposure_score",
    "flank_angle_score",
    "own_ground_sustain_val",
    "own_aa_radar_val",
    "seen_enemy_ground_sustain_val",
    "seen_enemy_aa_radar_val",
    "own_transit_here_flag",
    "seen_enemy_transit_here_flag",
    "remaining_gas_frac",
    "node_local_val_adv",
    "creep_or_vision_coverage_frac",
    "own_production_near_node_norm",
    "isolated_enemy_struct_flag",
    "prev_10s_own_army_centroid_dist_norm",
];

pub const NODE_FEATURE_NAMES_V5: [&str; OPS_NODE_FEAT_DIM_V5] = [
    "node_type_own_base",
    "node_type_enemy_base",
    "node_type_neutral_exp",
    "node_type_watchtower_choke",
    "dist_to_own_main_norm",
    "dist_to_enemy_main_norm",
    "own_army_val_near",
    "own_worker_cnt_near",
    "own_static_def_val",
    "seen_enemy_army_val_near",
    "seen_enemy_worker_cnt_near",
    "seen_enemy_static_def_val",
    "min_dist_own_army_to_node",
    "min_dist_seen_enemy_army_to_node",
    "time_since_scouted_norm",
    "recently_attacked_flag",
    "is_forward_rally_cand",
    "remaining_minerals_frac",
    "runby_exposure_score",
    "flank_angle_score",
    "own_ground_sustain_val",
    "own_aa_radar_val",
    "seen_enemy_ground_sustain_val",
    "seen_enemy_aa_radar_val",
    "own_transit_here_flag",
    "seen_enemy_transit_here_flag",
    "remaining_gas_frac",
    "node_local_val_adv",
    "creep_or_vision_coverage_frac",
    "own_production_near_node_norm",
    "isolated_enemy_struct_flag",
    "prev_10s_own_army_centroid_dist_norm",
    "enemy_creep_coverage_frac",
    "node_elevation_rel_norm",
    "node_choke_openness",
    "node_has_ramp_access_flag",
    "seen_enemy_siege_val_near",
    "own_siege_val_near",
];

pub const NODE_FEATURE_NAMES_V7: [&str; OPS_NODE_FEAT_DIM_V7] = [
    "node_type_own_base",
    "node_type_enemy_base",
    "node_type_neutral_exp",
    "node_type_watchtower_choke",
    "dist_to_own_main_norm",
    "dist_to_enemy_main_norm",
    "own_army_val_near",
    "own_worker_cnt_near",
    "own_static_def_val",
    "seen_enemy_army_val_near",
    "seen_enemy_worker_cnt_near",
    "seen_enemy_static_def_val",
    "min_dist_own_army_to_node",
    "min_dist_seen_enemy_army_to_node",
    "time_since_scouted_norm",
    "recently_attacked_flag",
    "is_forward_rally_cand",
    "remaining_minerals_frac",
    "runby_exposure_score",
    "flank_angle_score",
    "own_ground_sustain_val",
    "own_aa_radar_val",
    "seen_enemy_ground_sustain_val",
    "seen_enemy_aa_radar_val",
    "own_transit_here_flag",
    "seen_enemy_transit_here_flag",
    "remaining_gas_frac",
    "node_local_val_adv",
    "creep_or_vision_coverage_frac",
    "own_production_near_node_norm",
    "isolated_enemy_struct_flag",
    "prev_10s_own_army_centroid_dist_norm",
    "enemy_creep_coverage_frac",
    "node_elevation_rel_norm",
    "node_choke_openness",
    "node_has_ramp_access_flag",
    "seen_enemy_siege_val_near",
    "own_siege_val_near",
    "own_creep_coverage_frac",
    "own_vision_only_norm",
    "own_army_spread_radius_norm",
    "seen_enemy_army_spread_radius_norm",
    "node_own_loss_60s",
    "node_obs_enemy_loss_60s",
    "node_net_trade_60s",
];

// Canonical `pro_ops_extract.py` global feature layout (`0..21`).
pub const GF_OWN_PROTOSS: usize = 0;
pub const GF_OWN_TERRAN: usize = 1;
pub const GF_OWN_ZERG: usize = 2;
pub const GF_ENEMY_PROTOSS: usize = 3;
pub const GF_ENEMY_TERRAN: usize = 4;
pub const GF_ENEMY_ZERG: usize = 5;
pub const GF_LOG_TICK: usize = 6;
pub const GF_OWN_ARMY_VAL_K: usize = 7;
pub const GF_SEEN_ENEMY_ARMY_VAL_K: usize = 8;
pub const GF_ARMY_VAL_ADV: usize = 9;
pub const GF_HOME_THREAT_VAL_K: usize = 10;
pub const GF_SUPPLY_USED_FRAC: usize = 11;
pub const GF_ENEMY_MAIN_FRESHNESS: usize = 12;
pub const GF_MEAN_ENEMY_EXP_FRESHNESS: usize = 13;
pub const GF_OWN_BASES_NORM: usize = 14;
pub const GF_DEPLETED_BASES_FRAC: usize = 15;
pub const GF_ENEMY_RACE_KNOWN_FLAG: usize = 16;
pub const GF_PHASE_NORM_MAIN_STALENESS: usize = 17;
pub const GF_OWN_MOBILE_HARASS_FRAC: usize = 18;
pub const GF_OWN_SIEGE_HEAVY_FRAC: usize = 19;
pub const GF_SEEN_ENEMY_MOBILE_HARASS_FRAC: usize = 20;
pub const GF_SEEN_ENEMY_SIEGE_HEAVY_FRAC: usize = 21;
// W32/W33 v6 appended canonical 9-way matchup one-hot slot indices (`22..30`).
pub const GF_MATCHUP_TVT: usize = 22;
pub const GF_MATCHUP_TVP: usize = 23;
pub const GF_MATCHUP_TVZ: usize = 24;
pub const GF_MATCHUP_PVT: usize = 25;
pub const GF_MATCHUP_PVP: usize = 26;
pub const GF_MATCHUP_PVZ: usize = 27;
pub const GF_MATCHUP_ZVT: usize = 28;
pub const GF_MATCHUP_ZVP: usize = 29;
pub const GF_MATCHUP_ZVZ: usize = 30;
// W34/W35 v7 appended global features (`31..38`: O-A own creep, O-B cohesion/span, O-C 60s trade).
pub const GF_OWN_ARMY_ON_CREEP_FRAC: usize = 31;
pub const GF_OWN_CREEP_FORWARD_REACH_NORM: usize = 32;
pub const GF_OWN_MAIN_ARMY_SPREAD_RADIUS_NORM: usize = 33;
pub const GF_OWN_ARMY_COHESION_FRAC: usize = 34;
pub const GF_OWN_ARMY_MAP_SPAN_NORM: usize = 35;
pub const GF_GLOBAL_OWN_LOSS_60S: usize = 36;
pub const GF_GLOBAL_OBS_ENEMY_LOSS_60S: usize = 37;
pub const GF_GLOBAL_NET_TRADE_60S: usize = 38;

pub const GLOBAL_FEATURE_NAMES_V3: [&str; OPS_GLOBAL_FEAT_DIM_V3] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "log_tick",
    "own_army_val_k",
    "seen_enemy_army_val_k",
    "army_val_adv",
    "home_threat_val_k",
    "supply_used_frac",
    "enemy_main_freshness",
    "mean_enemy_exp_freshness",
    "own_bases_norm",
    "depleted_bases_frac",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_mobile_harass_frac",
    "own_siege_heavy_frac",
    "seen_enemy_mobile_harass_frac",
    "seen_enemy_siege_heavy_frac",
];

pub const GLOBAL_FEATURE_NAMES_V6: [&str; OPS_GLOBAL_FEAT_DIM_V6] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "log_tick",
    "own_army_val_k",
    "seen_enemy_army_val_k",
    "army_val_adv",
    "home_threat_val_k",
    "supply_used_frac",
    "enemy_main_freshness",
    "mean_enemy_exp_freshness",
    "own_bases_norm",
    "depleted_bases_frac",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_mobile_harass_frac",
    "own_siege_heavy_frac",
    "seen_enemy_mobile_harass_frac",
    "seen_enemy_siege_heavy_frac",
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

pub const GLOBAL_FEATURE_NAMES_V7: [&str; OPS_GLOBAL_FEAT_DIM_V7] = [
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "log_tick",
    "own_army_val_k",
    "seen_enemy_army_val_k",
    "army_val_adv",
    "home_threat_val_k",
    "supply_used_frac",
    "enemy_main_freshness",
    "mean_enemy_exp_freshness",
    "own_bases_norm",
    "depleted_bases_frac",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_mobile_harass_frac",
    "own_siege_heavy_frac",
    "seen_enemy_mobile_harass_frac",
    "seen_enemy_siege_heavy_frac",
    "matchup_tvt",
    "matchup_tvp",
    "matchup_tvz",
    "matchup_pvt",
    "matchup_pvp",
    "matchup_pvz",
    "matchup_zvt",
    "matchup_zvp",
    "matchup_zvz",
    "own_army_on_creep_frac",
    "own_creep_forward_reach_norm",
    "own_main_army_spread_radius_norm",
    "own_army_cohesion_frac",
    "own_army_map_span_norm",
    "global_own_loss_60s",
    "global_obs_enemy_loss_60s",
    "global_net_trade_60s",
];

pub type MapPoint = (f32, f32);

const CLUSTER_RADIUS: f32 = 14.0;
const BASE_WORKER_RADIUS: f32 = 12.0;
const NODE_RADIUS: f32 = 14.0;
const TRANSIT_RADIUS: f32 = 16.0;
const DEATH_WINDOW_LOOPS: u32 = 672;
const DEATH_WINDOW_60S_LOOPS: u32 = 1344;
const FRESHNESS_WINDOW_LOOPS: f32 = 2688.0;
const MOBILE_MEMORY_LOOPS: u32 = 672;
const PROXY_DIST_THRESH: f32 = 45.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeKind {
    OwnMainNat,
    EnemyMainNat,
    Expansion,
    CenterOrTower,
}

#[derive(Clone, Debug)]
pub struct MapNode {
    pub index: usize,
    pub kind: NodeKind,
    pub is_watchtower: bool,
    pub pos: (f32, f32),
    pub dist_own_main: f32,
    pub dist_enemy_main: f32,
    pub init_mineral_patches: u32,
    pub init_gas_total: u32,
    pub last_scouted_tick: Option<u32>,
    pub recent_deaths: Vec<(u32, f32)>,
    pub elev_rel_norm: f32,
    pub choke_openness: f32,
    pub has_ramp_access: bool,
}

#[derive(Clone, Copy, Debug)]
struct SeenEnemy {
    kind: u32,
    pos: (f32, f32),
    val: f32,
    last_tick: u32,
    is_worker: bool,
    is_ground_sustain: bool,
    is_aa_radar: bool,
    is_transit: bool,
}

/// Live fog-of-war spatial map graph feeding `OpsPointer` (`node_feats [16, 28]`,
/// `global_feats [22]`, `node_mask [16]`) and operational squad/rally/transport planners.
pub struct MapGraph {
    own_race: WorkerRace,
    enemy_race: Option<Sc2Race>,
    own_main: (f32, f32),
    enemy_main: (f32, f32),
    nodes: Vec<MapNode>,
    /// Unbounded progressive late-game cleanup sweep sites: ALL mineral-cluster expansions
    /// (including far corners dropped by `MAX_MAP_NODES = 16` on 16+ base maps like
    /// `MagannathaAIE_v2`, #689/#693) plus inset playable map corners (`(pos, last_scouted, is_corner)`).
    sweep_sites: Vec<((f32, f32), Option<u32>, bool)>,
    init_total_patches: u32,
    alive_total_patches: u32,
    seen_enemies: HashMap<u64, SeenEnemy>,
    seen_enemy_halls_v7: HashMap<u64, (f32, f32)>,
    counted_dead: HashSet<u64>,
    own_unit_last: HashMap<u64, (f32, f32)>,
    own_unit_v7_val: HashMap<u64, f32>,
    recent_own_deaths: Vec<(u32, (f32, f32))>,
    recent_own_deaths_60s: Vec<(u32, (f32, f32), f32)>,
    recent_obs_opp_deaths_60s: Vec<(u32, (f32, f32), f32)>,
    army_centroid_hist: VecDeque<(u32, (f32, f32))>,
}

fn dist(a: (f32, f32), b: (f32, f32)) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn point_to_segment_perp(p: (f32, f32), a: (f32, f32), b: (f32, f32)) -> f32 {
    let dx = b.0 - a.0;
    let dy = b.1 - a.1;
    let seg_len2 = dx * dx + dy * dy;
    if seg_len2 < 1e-6 {
        return 0.0;
    }
    let t = (((p.0 - a.0) * dx + (p.1 - a.1) * dy) / seg_len2).clamp(0.0, 1.0);
    let proj_x = a.0 + t * dx;
    let proj_y = a.1 + t * dy;
    (p.0 - proj_x).hypot(p.1 - proj_y)
}

/// Pure canonical node ownership one-hot `[own_base, enemy_base, neutral_exp, watchtower_choke]`.
pub(crate) fn canonical_node_type_onehot(
    is_choke: bool,
    own_base_here: bool,
    seen_enemy_base_here: bool,
) -> [f32; 4] {
    let is_own = !is_choke && own_base_here;
    let is_enemy = !is_choke && !own_base_here && seen_enemy_base_here;
    let is_neutral = !is_choke && !own_base_here && !seen_enemy_base_here;
    [
        if is_own { 1.0 } else { 0.0 },
        if is_enemy { 1.0 } else { 0.0 },
        if is_neutral { 1.0 } else { 0.0 },
        if is_choke { 1.0 } else { 0.0 },
    ]
}

/// Pure canonical runby exposure score (`NF_RUNBY_EXPOSURE`, bounded `[0.0, 2.0]`).
pub(crate) fn canonical_runby_exposure(
    onehot: [f32; 4],
    dist_enemy_main: f32,
    main_dist: f32,
    seen_enemy_workers: f32,
    seen_enemy_static_norm: f32,
    seen_enemy_army_norm: f32,
) -> f32 {
    let is_own_base = onehot[NF_NODE_TYPE_OWN_BASE] > 0.5;
    let is_seen_enemy_base = onehot[NF_NODE_TYPE_ENEMY_BASE] > 0.5;
    let is_neutral_exp = onehot[NF_NODE_TYPE_NEUTRAL_EXP] > 0.5;
    if !is_own_base
        && (is_seen_enemy_base || (is_neutral_exp && dist_enemy_main < 0.55 * main_dist))
    {
        let w = if seen_enemy_workers.is_finite() {
            seen_enemy_workers.clamp(0.0, 1000.0)
        } else {
            0.0
        };
        let sn = if seen_enemy_static_norm.is_finite() {
            seen_enemy_static_norm.clamp(0.0, 100.0)
        } else {
            0.0
        };
        let an = if seen_enemy_army_norm.is_finite() {
            seen_enemy_army_norm.clamp(0.0, 100.0)
        } else {
            0.0
        };
        let base_bonus = if is_seen_enemy_base { 0.5 } else { 0.0 };
        ((w / 16.0 + base_bonus) / (1.0 + sn + an)).clamp(0.0, 2.0)
    } else {
        0.0
    }
}

fn is_mobile_harass_unit(kind: u32) -> bool {
    matches!(
        kind,
        9 | 49 | 53 | 54 | 55 | 76 | 78 | 81 | 105 | 108 | 115 | 119 | 136 | 311 | 484 | 495 | 692
    )
}

fn is_siege_heavy_unit(kind: u32) -> bool {
    matches!(
        kind,
        4 | 32 | 33 | 52 | 75 | 83 | 114 | 493 | 494 | 502 | 503 | 689 | 691 | 694 | 734
    )
}

/// W29 OpsPointer v5 node-local siege/zone-control unit & structure kinds
/// (1:1 with `pro_ops_extract.py::SIEGE_ZONE_UNIT_TYPES`).
fn is_siege_zone_kind(kind: u32) -> bool {
    matches!(
        kind,
        4 | 32 | 33 | 114 | 130 | 493 | 494 | 502 | 503 | 689 | 694 | 734
    )
}

fn is_townhall(kind: u32) -> bool {
    matches!(kind, 18 | 59 | 86 | 100 | 101 | 130 | 132 | 134)
}

fn is_worker(kind: u32) -> bool {
    matches!(kind, 45 | 84 | 104 | 116)
}

fn is_ground_sustain_static(kind: u32) -> bool {
    matches!(kind, 24 | 66 | 98 | 130 | 1910)
}

fn is_aa_radar_static(kind: u32) -> bool {
    matches!(kind, 23 | 25 | 99)
}

fn is_static_def(kind: u32) -> bool {
    is_ground_sustain_static(kind) || is_aa_radar_static(kind)
}

fn is_transit_unit_or_struct(kind: u32) -> bool {
    matches!(kind, 54 | 81 | 95 | 136 | 142 | 491 | 893)
}

fn is_creep_source_kind(kind: u32) -> bool {
    matches!(kind, 86 | 87 | 100 | 101 | 137 | 138)
}

fn own_creep_source_radius(kind: u32) -> Option<f32> {
    match kind {
        86 | 87 | 100 | 101 | 137 | 138 => Some(10.0),
        142 => Some(6.0),
        _ => None,
    }
}

/// Value-weighted RMS distance of units from their local centroid, scaled `/ 10.0` in `[0, 1.5]`.
/// Matches `pro_ops_extract.py::_local_spread_radius_norm` 1:1.
pub fn local_spread_radius_norm(pts: &[(f32, f32, f32)]) -> f32 {
    if pts.len() < 2 {
        return 0.0;
    }
    let mut v_sum = 0.0_f64;
    let mut wx = 0.0_f64;
    let mut wy = 0.0_f64;
    for &(x, y, v) in pts {
        if x.is_finite() && y.is_finite() && v.is_finite() && v > 0.0 {
            let vf = f64::from(v);
            v_sum += vf;
            wx += f64::from(x) * vf;
            wy += f64::from(y) * vf;
        }
    }
    if v_sum <= 1e-6 {
        return 0.0;
    }
    let cx = wx / v_sum;
    let cy = wy / v_sum;
    let mut var = 0.0_f64;
    for &(x, y, v) in pts {
        if x.is_finite() && y.is_finite() && v.is_finite() && v > 0.0 {
            let dx = f64::from(x) - cx;
            let dy = f64::from(y) - cy;
            var += f64::from(v) * (dx * dx + dy * dy);
        }
    }
    var /= v_sum;
    ((var.max(0.0).sqrt() / 10.0) as f32).clamp(0.0, 1.5)
}

/// Deterministic main-army cluster `(spread_radius_norm, cohesion_frac, map_span_norm)` via a
/// 6x6 tile spatial hash and 3x3 neighborhood density peak. Matches
/// `pro_ops_extract.py::_main_army_cluster_stats` 1:1.
pub fn main_army_cluster_stats(
    combat_pts: &[(f32, f32, f32)],
    home_xy: (f32, f32),
    opp_xy: (f32, f32),
    main_dist: f32,
) -> (f32, f32, f32) {
    if combat_pts.is_empty() {
        return (0.0, 0.0, 0.0);
    }
    let mut tot_v = 0.0_f64;
    let mut cells: BTreeMap<(i32, i32), (f64, f64, f64)> = BTreeMap::new();
    for &(px, py, v) in combat_pts {
        if !px.is_finite() || !py.is_finite() || !v.is_finite() || v <= 0.0 {
            continue;
        }
        let vf = f64::from(v);
        tot_v += vf;
        let ck = ((px / 6.0).floor() as i32, (py / 6.0).floor() as i32);
        let entry = cells.entry(ck).or_insert((0.0, 0.0, 0.0));
        entry.0 += vf;
        entry.1 += f64::from(px) * vf;
        entry.2 += f64::from(py) * vf;
    }
    if tot_v <= 1e-6 || cells.is_empty() {
        return (0.0, 0.0, 0.0);
    }
    let mut best_ck = (0i32, 0i32);
    let mut best_nb = -1.0_f64;
    for &(gx, gy) in cells.keys() {
        let mut nb = 0.0_f64;
        for dx in -1..=1 {
            for dy in -1..=1 {
                if let Some(&(cv, _, _)) = cells.get(&(gx + dx, gy + dy)) {
                    nb += cv;
                }
            }
        }
        if nb > best_nb {
            best_nb = nb;
            best_ck = (gx, gy);
        }
    }
    let (bc_v, bc_wx, bc_wy) = cells[&best_ck];
    let anchor_x = (bc_wx / bc_v.max(1e-6)) as f32;
    let anchor_y = (bc_wy / bc_v.max(1e-6)) as f32;
    let mut cluster: Vec<(f32, f32, f32)> = combat_pts
        .iter()
        .copied()
        .filter(|&(px, py, v)| {
            v > 0.0
                && (px - anchor_x) * (px - anchor_x) + (py - anchor_y) * (py - anchor_y) <= 400.0
        })
        .collect();
    if cluster.is_empty() {
        cluster.extend_from_slice(combat_pts);
    }
    let mut c_val = 0.0_f64;
    let mut c_wx = 0.0_f64;
    let mut c_wy = 0.0_f64;
    for &(px, py, v) in &cluster {
        if v > 0.0 {
            let vf = f64::from(v);
            c_val += vf;
            c_wx += f64::from(px) * vf;
            c_wy += f64::from(py) * vf;
        }
    }
    let mcx = c_wx / c_val.max(1e-6);
    let mcy = c_wy / c_val.max(1e-6);
    let spread_norm = local_spread_radius_norm(&cluster);
    let cohesion = ((c_val / tot_v) as f32).clamp(0.0, 1.0);
    let (hx, hy) = (f64::from(home_xy.0), f64::from(home_xy.1));
    let (ox, oy) = (f64::from(opp_xy.0), f64::from(opp_xy.1));
    let md2 = (f64::from(main_dist) * f64::from(main_dist)).max(1e-3);
    let proj = ((mcx - hx) * (ox - hx) + (mcy - hy) * (oy - hy)) / md2;
    let map_span = (proj as f32).clamp(0.0, 1.2);
    (spread_norm, cohesion, map_span)
}

fn is_non_zerg_vision_or_spotter_kind(kind: u32) -> bool {
    matches!(
        kind,
        12..=17
            | 19
            | 25
            | 45
            | 47
            | 48
            | 49
            | 53
            | 56
            | 60
            | 73
            | 74
            | 78
            | 82
            | 84
            | 105
            | 106
            | 119
            | 129
            | 311
            | 495
            | 498
            | 500
            | 732
            | 801
            | 1911
            | 1912
    )
}

fn is_prod_struct_kind(kind: u32) -> bool {
    matches!(kind, 21 | 27 | 28 | 43 | 44 | 46 | 62 | 67 | 71 | 133)
}

/// Compute exact rotation/reflection-invariant `[16, 16, 6]` pairwise spatial edge features
/// matching `pro_ops_extract.py::compute_pairwise_edge_feats` 1:1 (W21 OpsPointer v4).
pub fn compute_pairwise_edge_feats(
    node_xy: &[(f32, f32)],
    home_xy: (f32, f32),
    opp_xy: (f32, f32),
) -> [[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES] {
    let mut edges = [[[0.0_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];
    let n_act = node_xy.len().min(MAX_MAP_NODES);
    if n_act == 0 {
        return edges;
    }
    let (hx, hy) = home_xy;
    let (ox, oy) = opp_xy;
    let ax_dx = f64::from(ox) - f64::from(hx);
    let ax_dy = f64::from(oy) - f64::from(hy);
    let ax_len = ax_dx.hypot(ax_dy).max(1e-6);
    let ux = ax_dx / ax_len;
    let uy = ax_dy / ax_len;
    let vx = -uy;
    let vy = ux;

    let mut is_own_half = [false; MAX_MAP_NODES];
    for (slot, &(nx, ny)) in is_own_half.iter_mut().zip(node_xy.iter().take(n_act)) {
        let dh = (f64::from(nx) - f64::from(hx)).hypot(f64::from(ny) - f64::from(hy));
        let do_ = (f64::from(nx) - f64::from(ox)).hypot(f64::from(ny) - f64::from(oy));
        *slot = dh <= do_;
    }

    for i in 0..n_act {
        let (xi, yi) = (f64::from(node_xy[i].0), f64::from(node_xy[i].1));
        for j in 0..n_act {
            let (xj, yj) = (f64::from(node_xy[j].0), f64::from(node_xy[j].1));
            let dx = xj - xi;
            let dy = yj - yi;
            let d = dx.hypot(dy);
            let fwd = (dx * ux + dy * uy) / 140.0;
            let lat = (dx * vx + dy * vy).abs() / 140.0;

            let mut flank_arc = 0.0_f32;
            if (18.0..=55.0).contains(&d) {
                let hj_x = f64::from(hx) - xj;
                let hj_y = f64::from(hy) - yj;
                let hj_len = hj_x.hypot(hj_y);
                if hj_len > 1e-6 {
                    let cos_th = ((-dx) * hj_x + (-dy) * hj_y) / (d * hj_len);
                    if cos_th < 0.5 {
                        flank_arc = (((0.5 - cos_th) * (2.0 / 3.0) * 1.5).min(1.0)) as f32;
                    }
                }
            }

            edges[i][j] = clamp_edge_feats_canonical(
                (d / 140.0) as f32,
                fwd as f32,
                lat as f32,
                is_own_half[i] == is_own_half[j],
                d > 0.0 && d <= 42.0,
                flank_arc,
            );
        }
    }
    edges
}

/// Clamp single pairwise edge feature tuple into canonical W21 bounds (pure helper for Kani).
pub(crate) fn clamp_edge_feats_canonical(
    dist_norm: f32,
    fwd_delta: f32,
    lat_delta: f32,
    same_half: bool,
    nbr_ring: bool,
    flank_arc: f32,
) -> [f32; OPS_EDGE_FEAT_DIM_V4] {
    [
        if dist_norm.is_finite() {
            dist_norm.clamp(0.0, 1.5)
        } else {
            0.0
        },
        if fwd_delta.is_finite() {
            fwd_delta.clamp(-1.5, 1.5)
        } else {
            0.0
        },
        if lat_delta.is_finite() {
            lat_delta.clamp(0.0, 1.5)
        } else {
            0.0
        },
        if same_half { 1.0 } else { 0.0 },
        if nbr_ring { 1.0 } else { 0.0 },
        if flank_arc.is_finite() {
            flank_arc.clamp(0.0, 1.0)
        } else {
            0.0
        },
    ]
}

fn unit_val(kind: u32, data: &UnitData) -> f32 {
    if let Some(k) = data.units.get(&kind) {
        let mut m = k.mineral_cost as f32;
        if kind == 105 {
            m *= 0.5;
        }
        (m + k.vespene_cost as f32).max(25.0)
    } else {
        match kind {
            24 | 23 | 1910 => 100.0,
            25 | 99 => 125.0,
            66 | 98 => 150.0,
            130 => 550.0,
            142 | 491 => 150.0,
            _ => 100.0,
        }
    }
}

fn is_combat_mobile(u: &Unit, data: &UnitData) -> bool {
    if is_worker(u.kind) || matches!(u.kind, 103 | 106 | 151 | 8 | 128 | 501 | 687) {
        return false;
    }
    data.units.get(&u.kind).is_some_and(|k| {
        !k.structure && (k.food_required > 0.0 || k.ground_range > 0.0 || k.air_range > 0.0)
    })
}

fn cluster_mineral_sites(world: &World) -> Vec<((f32, f32), u32)> {
    let mut patches: Vec<(f32, f32)> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0)
        .map(|u| (u.x, u.y))
        .collect();
    patches.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.total_cmp(&b.1)));
    let mut used = vec![false; patches.len()];
    let mut clusters = Vec::new();
    for i in 0..patches.len() {
        if used[i] {
            continue;
        }
        used[i] = true;
        let mut queue = vec![i];
        let mut members = Vec::new();
        while let Some(cur) = queue.pop() {
            members.push(patches[cur]);
            for j in 0..patches.len() {
                if !used[j] && dist(patches[cur], patches[j]) <= CLUSTER_RADIUS {
                    used[j] = true;
                    queue.push(j);
                }
            }
        }
        if members.len() >= 4 {
            let n = members.len() as f32;
            let (sx, sy) = members
                .iter()
                .fold((0.0_f32, 0.0_f32), |(ax, ay), &(x, y)| (ax + x, ay + y));
            clusters.push(((sx / n, sy / n), members.len() as u32));
        }
    }
    clusters
}

impl MapGraph {
    /// Construct the canonical <= 16-node spatial graph matching `pro_ops_extract.py` (#383).
    pub fn from_initial_world(
        own_race: WorkerRace,
        enemy_race: Option<Sc2Race>,
        world: &World,
        map: &MapInfo,
    ) -> Self {
        let own_main = world
            .allies
            .values()
            .find(|u| is_townhall(u.kind) && u.health > 0.0)
            .map(|u| (u.x, u.y))
            .unwrap_or((map.width as f32 * 0.25, map.height as f32 * 0.25));

        let enemy_main = map
            .start_locations
            .iter()
            .copied()
            .filter(|&p| dist(p, own_main) > 20.0)
            .min_by(|&a, &b| dist(a, own_main).total_cmp(&dist(b, own_main)))
            .unwrap_or((
                (map.width as f32 - own_main.0).max(4.0),
                (map.height as f32 - own_main.1).max(4.0),
            ));

        let mut clusters = cluster_mineral_sites(world);
        let init_total_patches: u32 = world
            .neutral
            .values()
            .filter(|u| u.mineral_contents > 0)
            .count() as u32;

        // Extract main & natural mineral cluster positions (pulling nearest cluster for each).
        let take_nearest =
            |clusters: &mut Vec<((f32, f32), u32)>, anchor: (f32, f32), max_d: f32| {
                let idx = clusters
                    .iter()
                    .enumerate()
                    .filter(|&(_, &(p, _))| dist(p, anchor) <= max_d)
                    .min_by(|(_, a), (_, b)| dist(a.0, anchor).total_cmp(&dist(b.0, anchor)))
                    .map(|(i, _)| i);
                idx.map(|i| clusters.remove(i))
            };

        let own_main_c = take_nearest(&mut clusters, own_main, 18.0).unwrap_or((own_main, 8));
        let enemy_main_c = take_nearest(&mut clusters, enemy_main, 18.0).unwrap_or((enemy_main, 8));
        let own_nat_c = take_nearest(&mut clusters, own_main, 50.0).unwrap_or((
            (
                own_main.0 + (enemy_main.0 - own_main.0) * 0.22,
                own_main.1 + (enemy_main.1 - own_main.1) * 0.22,
            ),
            8,
        ));
        let enemy_nat_c = take_nearest(&mut clusters, enemy_main, 50.0).unwrap_or((
            (
                enemy_main.0 + (own_main.0 - enemy_main.0) * 0.22,
                enemy_main.1 + (own_main.1 - enemy_main.1) * 0.22,
            ),
            8,
        ));

        let mut all_exp_pts = vec![own_main_c.0, own_nat_c.0, enemy_main_c.0, enemy_nat_c.0];
        all_exp_pts.extend(clusters.iter().map(|&(p, _)| p));
        let center = if !all_exp_pts.is_empty() {
            let n = all_exp_pts.len() as f32;
            let (sx, sy) = all_exp_pts
                .iter()
                .fold((0.0_f32, 0.0_f32), |(ax, ay), &(x, y)| (ax + x, ay + y));
            (sx / n, sy / n)
        } else {
            (map.width as f32 * 0.5, map.height as f32 * 0.5)
        };

        let mut towers: Vec<(f32, f32)> = world
            .neutral
            .values()
            .filter(|u| u.kind == 149) // XelNagaTower
            .map(|u| (u.x, u.y))
            .collect();
        towers.sort_by(|&a, &b| {
            dist(a, own_main)
                .total_cmp(&dist(b, own_main))
                .then(a.0.total_cmp(&b.0))
        });
        towers.truncate(2);

        clusters.sort_by(|&(a, _), &(b, _)| {
            let da = dist(a, own_main).min(dist(a, enemy_main));
            let db = dist(b, own_main).min(dist(b, enemy_main));
            da.total_cmp(&db).then(a.0.total_cmp(&b.0))
        });

        let median_elev = map.median_elevation();
        let mut nodes = Vec::with_capacity(MAX_MAP_NODES);
        let push_node = |nodes: &mut Vec<MapNode>,
                         kind: NodeKind,
                         is_watchtower: bool,
                         pos: (f32, f32),
                         init_patches: u32| {
            if nodes.len() < MAX_MAP_NODES {
                let index = nodes.len();
                let init_gas_total: u32 = if kind == NodeKind::CenterOrTower {
                    0
                } else {
                    world
                        .neutral
                        .values()
                        .filter(|u| u.vespene_contents > 0 && dist((u.x, u.y), pos) <= NODE_RADIUS)
                        .map(|u| u.vespene_contents as u32)
                        .sum()
                };
                nodes.push(MapNode {
                    index,
                    kind,
                    is_watchtower,
                    pos,
                    dist_own_main: dist(pos, own_main),
                    dist_enemy_main: dist(pos, enemy_main),
                    init_mineral_patches: init_patches,
                    init_gas_total,
                    last_scouted_tick: None,
                    recent_deaths: Vec::new(),
                    elev_rel_norm: map.rel_elevation_norm(pos.0, pos.1, median_elev),
                    choke_openness: map.local_openness_r5(pos.0, pos.1),
                    has_ramp_access: map.has_ramp_within(pos.0, pos.1, 8.0),
                });
            }
        };

        // Canonical #383 ordering:
        // 0: own_main, 1: own_nat, 2: enemy_main, 3: enemy_nat, 4: map_center
        push_node(
            &mut nodes,
            NodeKind::OwnMainNat,
            false,
            own_main,
            own_main_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::OwnMainNat,
            false,
            own_nat_c.0,
            own_nat_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::EnemyMainNat,
            false,
            enemy_main,
            enemy_main_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::EnemyMainNat,
            false,
            enemy_nat_c.0,
            enemy_nat_c.1,
        );
        push_node(&mut nodes, NodeKind::CenterOrTower, false, center, 0);
        // 5..5+W-1: XelNagaTowers (W <= 2)
        for t in towers {
            push_node(&mut nodes, NodeKind::CenterOrTower, true, t, 0);
        }
        // Build unbounded progressive cleanup sweep list BEFORE truncating `nodes` to
        // `MAX_MAP_NODES = 16`, so far-corner bases (e.g. `(27, 27)` on 16-base maps) are
        // never permanently dropped from late-game victory cleanup (#689/#693).
        let mut sweep_sites: Vec<((f32, f32), Option<u32>, bool)> = Vec::new();
        let push_sweep =
            |sites: &mut Vec<((f32, f32), Option<u32>, bool)>, pt: (f32, f32), is_corner: bool| {
                if sites.iter().all(|&(p, _, _)| dist(p, pt) >= 14.0) {
                    sites.push((pt, None, is_corner));
                }
            };
        push_sweep(&mut sweep_sites, enemy_main, false);
        push_sweep(&mut sweep_sites, enemy_nat_c.0, false);
        for &(p, _) in &clusters {
            push_sweep(&mut sweep_sites, p, false);
        }
        let ((px0, py0), (px1, py1)) = map.playable;
        let x_lo = (px0 as f32 + 12.0).min((px1 as f32 - 4.0).max(0.0));
        let x_hi = (px1 as f32 - 12.0).max(px0 as f32 + 4.0);
        let y_lo = (py0 as f32 + 12.0).min((py1 as f32 - 4.0).max(0.0));
        let y_hi = (py1 as f32 - 12.0).max(py0 as f32 + 4.0);
        for corner in [(x_lo, y_lo), (x_hi, y_lo), (x_lo, y_hi), (x_hi, y_hi)] {
            if dist(corner, own_main) >= 16.0
                && dist(corner, own_nat_c.0) >= 16.0
                && map.pathable(corner.0, corner.1)
            {
                push_sweep(&mut sweep_sites, corner, true);
            }
        }

        // Remaining slots up to 16: other expansion clusters
        for (p, cnt) in clusters {
            if nodes.len() >= MAX_MAP_NODES {
                break;
            }
            push_node(&mut nodes, NodeKind::Expansion, false, p, cnt);
        }

        Self {
            own_race,
            enemy_race,
            own_main,
            enemy_main,
            nodes,
            sweep_sites,
            init_total_patches: init_total_patches.max(1),
            alive_total_patches: init_total_patches,
            seen_enemies: HashMap::new(),
            seen_enemy_halls_v7: HashMap::new(),
            counted_dead: HashSet::new(),
            own_unit_last: HashMap::new(),
            own_unit_v7_val: HashMap::new(),
            recent_own_deaths: Vec::new(),
            recent_own_deaths_60s: Vec::new(),
            recent_obs_opp_deaths_60s: Vec::new(),
            army_centroid_hist: VecDeque::with_capacity(8),
        }
    }

    pub fn nodes(&self) -> &[MapNode] {
        &self.nodes
    }

    pub fn set_opponent(&mut self, race: Sc2Race) {
        if race != Sc2Race::Random {
            self.enemy_race = Some(race);
        }
    }

    /// Canonical non-main perimeter watch points (watchtowers, flanking expansions, and
    /// map-center approach perches) ordered for early Overlord spread and Terran spotters.
    pub fn perimeter_watch_points(&self) -> Vec<(f32, f32)> {
        let mut pts: Vec<(u8, f32, usize, (f32, f32))> = self
            .nodes
            .iter()
            .filter(|n| {
                n.index != 0
                    && n.index != 1
                    && n.index != 2
                    && n.dist_own_main >= 24.0
                    && n.dist_enemy_main >= 22.0
            })
            .map(|n| {
                let tier = if n.is_watchtower {
                    0
                } else if n.kind == NodeKind::Expansion && n.dist_own_main < n.dist_enemy_main {
                    1
                } else if n.kind == NodeKind::CenterOrTower {
                    2
                } else {
                    3
                };
                (tier, n.dist_own_main, n.index, n.pos)
            })
            .collect();
        pts.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.total_cmp(&b.1))
                .then(a.2.cmp(&b.2))
        });
        pts.into_iter().map(|(_, _, _, p)| p).collect()
    }

    pub fn own_main(&self) -> (f32, f32) {
        self.own_main
    }

    pub fn enemy_main(&self) -> (f32, f32) {
        self.enemy_main
    }

    /// Global remaining mineral patches ratio (exact slot `48` for MacroMeta v3!).
    pub fn remaining_mineral_ratio(&self) -> f32 {
        (self.alive_total_patches as f32 / self.init_total_patches.max(1) as f32).clamp(0.0, 1.0)
    }

    pub fn nearest_node(&self, pt: (f32, f32)) -> Option<usize> {
        self.nodes
            .iter()
            .min_by(|a, b| dist(a.pos, pt).total_cmp(&dist(b.pos, pt)))
            .map(|n| n.index)
    }

    /// Update fog-of-war node memory from the latest frame observation.
    pub fn observe(&mut self, world: &World, data: &UnitData, structures: &EnemyStructureHistory) {
        let now = world.tick;
        self.alive_total_patches = world
            .neutral
            .values()
            .filter(|u| u.mineral_contents > 0)
            .count() as u32;

        // Track recent 30s (672L) own deaths for `NF_RECENTLY_ATTACKED` (`d <= 16.0`) and
        // 60s (1344L) value-weighted own/observed-enemy deaths for OpsPointer v7 O-C (`42..44`, `36..38`).
        for &dead in &world.dead_units {
            if !self.counted_dead.insert(dead) {
                continue;
            }
            let own_v7 = self.own_unit_v7_val.remove(&dead);
            if let Some(pos) = self.own_unit_last.remove(&dead) {
                self.recent_own_deaths.push((now, pos));
                if let Some(val) = own_v7
                    && val > 0.0
                {
                    self.recent_own_deaths_60s.push((now, pos, val));
                }
                if let Some(idx) = self.nearest_node(pos)
                    && dist(self.nodes[idx].pos, pos) <= TRANSIT_RADIUS
                {
                    self.nodes[idx].recent_deaths.push((now, 1.0));
                }
            }
            if let Some(eu) = self.seen_enemies.remove(&dead) {
                let mut dv = if is_static_def(eu.kind) { 0.0 } else { eu.val };
                if eu.is_worker {
                    // Exclude visible Zerg Drone morphs into nascent Zerg structures.
                    let is_drone_morph = eu.kind == 104
                        && world.enemies.values().any(|s| {
                            s.health > 0.0
                                && !s.hallucination
                                && !world.dead_units.contains(&s.tag)
                                && s.progress < 0.25
                                && data.units.get(&s.kind).is_some_and(|k| k.structure)
                                && crate::local::macro_meta::race_from_unit_kind(s.kind)
                                    == Some(Sc2Race::Zerg)
                                && dist((s.x, s.y), eu.pos) <= 2.5
                        });
                    dv = if is_drone_morph { 0.0 } else { 50.0 };
                } else if is_townhall(eu.kind) {
                    dv = dv.max(400.0);
                }
                if dv > 0.0 {
                    self.recent_obs_opp_deaths_60s.push((now, eu.pos, dv));
                }
                self.seen_enemy_halls_v7.remove(&dead);
            } else if let Some(hpos) = self.seen_enemy_halls_v7.remove(&dead) {
                self.recent_obs_opp_deaths_60s.push((now, hpos, 400.0));
            }
        }
        self.recent_own_deaths
            .retain(|&(t, _)| now.saturating_sub(t) <= DEATH_WINDOW_LOOPS);
        self.recent_own_deaths_60s
            .retain(|&(t, _, _)| now.saturating_sub(t) <= DEATH_WINDOW_60S_LOOPS);
        self.recent_obs_opp_deaths_60s
            .retain(|&(t, _, _)| now.saturating_sub(t) <= DEATH_WINDOW_60S_LOOPS);
        for node in &mut self.nodes {
            node.recent_deaths
                .retain(|&(t, _)| now.saturating_sub(t) <= DEATH_WINDOW_LOOPS);
            let scanned = world.effects.iter().any(|ef| {
                ef.id == 6
                    && ef.alliance == 1
                    && ef
                        .positions
                        .iter()
                        .any(|&(sx, sy)| dist((sx, sy), node.pos) <= 13.0)
            });
            if scanned || world.visibility(node.pos.0, node.pos.1) == Some(2) {
                node.last_scouted_tick = Some(now);
            }
        }
        for (pos, last_scouted, _) in &mut self.sweep_sites {
            let scanned = world.effects.iter().any(|ef| {
                ef.id == 6
                    && ef.alliance == 1
                    && ef
                        .positions
                        .iter()
                        .any(|&(sx, sy)| dist((sx, sy), *pos) <= 13.0)
            });
            let own_base_here = world.allies.values().any(|u| {
                is_townhall(u.kind)
                    && u.health > 0.0
                    && !world.dead_units.contains(&u.tag)
                    && dist((u.x, u.y), *pos) <= NODE_RADIUS
            });
            if scanned || own_base_here || world.visibility(pos.0, pos.1) == Some(2) {
                *last_scouted = Some(now);
            }
        }

        // Update own unit positions for causal death attribution (matches `pro_ops_extract.py`).
        let mut tot_cv = 0.0_f32;
        let mut sum_cx = 0.0_f32;
        let mut sum_cy = 0.0_f32;
        for (&tag, u) in &world.allies {
            if u.health > 0.0 && !u.hallucination && !world.dead_units.contains(&tag) {
                self.own_unit_last.insert(tag, (u.x, u.y));
                let v7_val = if is_worker(u.kind) {
                    50.0
                } else if is_townhall(u.kind) {
                    400.0
                } else if is_combat_mobile(u, data) && !is_static_def(u.kind) {
                    unit_val(u.kind, data)
                } else {
                    0.0
                };
                if v7_val > 0.0 {
                    self.own_unit_v7_val.insert(tag, v7_val);
                } else {
                    self.own_unit_v7_val.remove(&tag);
                }
                if is_combat_mobile(u, data) && !is_static_def(u.kind) {
                    let v = unit_val(u.kind, data);
                    tot_cv += v;
                    sum_cx += u.x * v;
                    sum_cy += u.y * v;
                }
            }
        }
        let centroid_due = self
            .army_centroid_hist
            .back()
            .is_none_or(|&(t, _)| now.saturating_sub(t) >= 56);
        if centroid_due {
            let cur_centroid = if tot_cv > 0.0 {
                (sum_cx / tot_cv.max(1.0), sum_cy / tot_cv.max(1.0))
            } else {
                self.own_main
            };
            self.army_centroid_hist.push_back((now, cur_centroid));
            while self.army_centroid_hist.len() > 8 {
                self.army_centroid_hist.pop_front();
            }
        }

        // Record visible & hidden enemies (strictly fog-of-war only).
        for (&tag, e) in world.enemies.iter().chain(world.hidden_enemies.iter()) {
            if e.health <= 0.0 || e.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if self.enemy_race.is_none() {
                self.enemy_race = data.units.get(&e.kind).and_then(|k| match k.race {
                    1 => Some(Sc2Race::Terran),
                    2 => Some(Sc2Race::Zerg),
                    3 => Some(Sc2Race::Protoss),
                    _ => None,
                });
            }
            if is_townhall(e.kind) && !self.counted_dead.contains(&tag) {
                self.seen_enemy_halls_v7.insert(tag, (e.x, e.y));
            }
            let proxy_pylon = e.kind == 60 && dist((e.x, e.y), self.enemy_main) > PROXY_DIST_THRESH;
            self.seen_enemies.insert(
                tag,
                SeenEnemy {
                    kind: e.kind,
                    pos: (e.x, e.y),
                    val: unit_val(e.kind, data),
                    last_tick: now,
                    is_worker: is_worker(e.kind),
                    is_ground_sustain: is_ground_sustain_static(e.kind),
                    is_aa_radar: is_aa_radar_static(e.kind),
                    is_transit: is_transit_unit_or_struct(e.kind) || proxy_pylon,
                },
            );
        }
        for rec in structures.records() {
            if is_townhall(rec.kind)
                && !world.dead_units.contains(&rec.tag)
                && !self.counted_dead.contains(&rec.tag)
            {
                self.seen_enemy_halls_v7.insert(rec.tag, (rec.x, rec.y));
            }
        }
        self.seen_enemies
            .retain(|_, eu| now.saturating_sub(eu.last_tick) <= MOBILE_MEMORY_LOOPS);
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v3` tensors:
    /// `node_feats [16, 28]`, `global_feats [22]`, `node_mask [16]`.
    pub fn extract_ops_features_v3(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V3],
        [f32; MAX_MAP_NODES],
    ) {
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES];
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V3];
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        let now = world.tick;
        let main_dist = dist(self.own_main, self.enemy_main).max(25.0);

        // Precompute own combat & seen enemy combat aggregates for distances and global features.
        let mut total_own_army_val = 0.0_f32;
        let mut own_mob_val = 0.0_f32;
        let mut own_siege_val = 0.0_f32;
        let mut own_combat_pts: Vec<(f32, f32)> = Vec::new();
        for u in world.allies.values() {
            if u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && is_combat_mobile(u, data)
            {
                let v = unit_val(u.kind, data);
                total_own_army_val += v;
                if is_mobile_harass_unit(u.kind) {
                    own_mob_val += v;
                }
                if is_siege_heavy_unit(u.kind) {
                    own_siege_val += v;
                }
                own_combat_pts.push((u.x, u.y));
            }
        }

        let mut total_seen_enemy_army = 0.0_f32;
        let mut enemy_mob_val = 0.0_f32;
        let mut enemy_siege_val = 0.0_f32;
        let mut home_threat_val = 0.0_f32;
        let mut seen_e_combat_pts: Vec<(f32, f32)> = Vec::new();
        for eu in self.seen_enemies.values() {
            if eu.is_worker || is_static_def(eu.kind) || is_townhall(eu.kind) {
                continue;
            }
            total_seen_enemy_army += eu.val;
            if is_mobile_harass_unit(eu.kind) {
                enemy_mob_val += eu.val;
            }
            if is_siege_heavy_unit(eu.kind) {
                enemy_siege_val += eu.val;
            }
            if dist(eu.pos, self.own_main) <= 28.0 {
                home_threat_val += eu.val;
            }
            seen_e_combat_pts.push(eu.pos);
        }

        // Global features 0..11 (exact canonical `pro_ops_extract.py` scales & caps).
        match self.own_race {
            WorkerRace::Protoss => gf[GF_OWN_PROTOSS] = 1.0,
            WorkerRace::Terran => gf[GF_OWN_TERRAN] = 1.0,
            WorkerRace::Zerg => gf[GF_OWN_ZERG] = 1.0,
        }
        match self.enemy_race {
            Some(Sc2Race::Protoss) => gf[GF_ENEMY_PROTOSS] = 1.0,
            Some(Sc2Race::Terran) => gf[GF_ENEMY_TERRAN] = 1.0,
            Some(Sc2Race::Zerg) => gf[GF_ENEMY_ZERG] = 1.0,
            _ => {}
        }
        gf[GF_LOG_TICK] = (1.0 + (now as f32) / 1344.0).ln() / 3.0;
        gf[GF_OWN_ARMY_VAL_K] = (total_own_army_val / 5000.0).min(3.0);
        gf[GF_SEEN_ENEMY_ARMY_VAL_K] = (total_seen_enemy_army / 5000.0).min(3.0);
        gf[GF_ARMY_VAL_ADV] = ((total_own_army_val + 250.0) / (total_seen_enemy_army + 250.0))
            .ln()
            .tanh();
        gf[GF_HOME_THREAT_VAL_K] = (home_threat_val / 2000.0).min(3.0);
        gf[GF_SUPPLY_USED_FRAC] = (world.food_used as f32 / 200.0).clamp(0.0, 1.0);

        let has_neutral_minerals = world.neutral.values().any(|u| u.mineral_contents > 0);
        let mut own_bases_cnt = 0usize;
        let mut active_own_bases_cnt = 0usize;
        let mut enemy_exp_fresh_sum = 0.0_f32;
        let mut enemy_exp_cnt = 0usize;

        for (i, node) in self.nodes.iter().enumerate() {
            mask[i] = 1.0;
            let p = node.pos;
            let is_choke = node.kind == NodeKind::CenterOrTower;

            let mut own_base_here = false;
            let mut own_workers = 0.0_f32;
            let mut own_army = 0.0_f32;
            let mut own_static = 0.0_f32;
            let mut own_ground_sustain = 0.0_f32;
            let mut own_aa_radar = 0.0_f32;
            let mut own_transit = 0.0_f32;

            for u in world.allies.values() {
                if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&u.tag) {
                    continue;
                }
                let d = dist((u.x, u.y), p);
                if d > TRANSIT_RADIUS {
                    continue;
                }
                if is_townhall(u.kind) && d <= BASE_WORKER_RADIUS {
                    own_base_here = true;
                }
                if is_worker(u.kind) && d <= BASE_WORKER_RADIUS {
                    own_workers += 1.0;
                }
                if is_static_def(u.kind) && d <= NODE_RADIUS {
                    let v = unit_val(u.kind, data);
                    own_static += v;
                    if is_ground_sustain_static(u.kind) {
                        own_ground_sustain += v;
                    }
                    if is_aa_radar_static(u.kind) {
                        own_aa_radar += v;
                    }
                } else if is_combat_mobile(u, data) {
                    own_army += unit_val(u.kind, data);
                }
                let forward_pylon =
                    u.kind == 60 && dist((u.x, u.y), self.own_main) > PROXY_DIST_THRESH;
                if is_transit_unit_or_struct(u.kind) || forward_pylon {
                    own_transit = 1.0;
                }
            }

            let mut seen_e_base_here = false;
            let mut enemy_workers = 0.0_f32;
            let mut enemy_army = 0.0_f32;
            let mut enemy_static = 0.0_f32;
            let mut enemy_ground_sustain = 0.0_f32;
            let mut enemy_aa_radar = 0.0_f32;
            let mut enemy_transit = 0.0_f32;

            for rec in structures.records() {
                let d = dist((rec.x, rec.y), p);
                if d > TRANSIT_RADIUS {
                    continue;
                }
                if is_townhall(rec.kind) && d <= BASE_WORKER_RADIUS {
                    seen_e_base_here = true;
                }
                if is_static_def(rec.kind) && d <= NODE_RADIUS {
                    let v = unit_val(rec.kind, data);
                    enemy_static += v;
                    if is_ground_sustain_static(rec.kind) {
                        enemy_ground_sustain += v;
                    }
                    if is_aa_radar_static(rec.kind) {
                        enemy_aa_radar += v;
                    }
                }
                let proxy_pylon =
                    rec.kind == 60 && dist((rec.x, rec.y), self.enemy_main) > PROXY_DIST_THRESH;
                if is_transit_unit_or_struct(rec.kind) || proxy_pylon {
                    enemy_transit = 1.0;
                }
            }
            for eu in self.seen_enemies.values() {
                let d = dist(eu.pos, p);
                if d > TRANSIT_RADIUS {
                    continue;
                }
                if eu.is_transit {
                    enemy_transit = 1.0;
                }
                if is_townhall(eu.kind) && d <= BASE_WORKER_RADIUS {
                    seen_e_base_here = true;
                } else if eu.is_worker && d <= BASE_WORKER_RADIUS {
                    enemy_workers += 1.0;
                } else if is_static_def(eu.kind) && d <= NODE_RADIUS {
                    // Static defenses already tracked in structures; include live unseen-in-history too.
                    if enemy_static == 0.0 {
                        enemy_static += eu.val;
                        if eu.is_ground_sustain {
                            enemy_ground_sustain += eu.val;
                        }
                        if eu.is_aa_radar {
                            enemy_aa_radar += eu.val;
                        }
                    }
                } else if !eu.is_worker && !is_static_def(eu.kind) && !is_townhall(eu.kind) {
                    enemy_army += eu.val;
                }
            }

            let onehot = canonical_node_type_onehot(is_choke, own_base_here, seen_e_base_here);
            let is_own_base = onehot[NF_NODE_TYPE_OWN_BASE] > 0.5;

            let min_d_own = own_combat_pts
                .iter()
                .map(|&pt| dist(pt, p))
                .fold(210.0_f32, f32::min);
            let min_d_opp = seen_e_combat_pts
                .iter()
                .map(|&pt| dist(pt, p))
                .fold(210.0_f32, f32::min);
            let t_scout = node.last_scouted_tick.map_or(1.0, |t| {
                ((now.saturating_sub(t) as f32) / FRESHNESS_WINDOW_LOOPS).clamp(0.0, 1.0)
            });
            let rec_atk = if self
                .recent_own_deaths
                .iter()
                .any(|&(_, dp)| dist(dp, p) <= TRANSIT_RADIUS)
            {
                1.0
            } else {
                0.0
            };
            let fwd_rally =
                (is_own_base && node.dist_own_main >= 12.0 && node.dist_enemy_main < main_dist)
                    || (is_choke && node.dist_own_main <= 0.60 * main_dist);

            let alive_here = world
                .neutral
                .values()
                .filter(|u| u.mineral_contents > 0 && dist((u.x, u.y), p) <= NODE_RADIUS)
                .count() as f32;
            let rem_min = if !is_choke && node.init_mineral_patches > 0 {
                (alive_here / node.init_mineral_patches as f32).clamp(0.0, 1.0)
            } else {
                0.0
            };

            let own_val_norm = (own_army / 2500.0).min(3.0);
            let seen_e_val_norm = (enemy_army / 2500.0).min(3.0);
            let seen_e_stat_norm = (enemy_static / 800.0).min(2.0);
            let runby_exp = canonical_runby_exposure(
                onehot,
                node.dist_enemy_main,
                main_dist,
                enemy_workers,
                seen_e_stat_norm,
                seen_e_val_norm,
            );
            let flank_angle = (point_to_segment_perp(p, self.own_main, self.enemy_main)
                / (0.45 * main_dist).max(15.0))
            .clamp(0.0, 1.0);

            let rem_gas = if is_choke {
                0.0
            } else if node.init_gas_total > 0 {
                let mut cur_gas: u32 = world
                    .neutral
                    .values()
                    .filter(|u| u.vespene_contents > 0 && dist((u.x, u.y), p) <= NODE_RADIUS)
                    .map(|u| u.vespene_contents as u32)
                    .sum();
                cur_gas = cur_gas.saturating_add(
                    world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
                                && u.health > 0.0
                                && u.vespene_contents > 0
                                && dist((u.x, u.y), p) <= NODE_RADIUS
                        })
                        .map(|u| u.vespene_contents as u32)
                        .sum::<u32>(),
                );
                if cur_gas == 0 && world.visibility(p.0, p.1) != Some(2) {
                    1.0
                } else {
                    (cur_gas as f32 / node.init_gas_total as f32).clamp(0.0, 1.0)
                }
            } else {
                1.0
            };

            let local_val_adv = ((own_army + own_static + 200.0)
                / (enemy_army + enemy_static + 200.0))
                .ln()
                .tanh();

            nf[i][NF_NODE_TYPE_OWN_BASE] = onehot[0];
            nf[i][NF_NODE_TYPE_ENEMY_BASE] = onehot[1];
            nf[i][NF_NODE_TYPE_NEUTRAL_EXP] = onehot[2];
            nf[i][NF_NODE_TYPE_WATCHTOWER_CHOKE] = onehot[3];
            nf[i][NF_DIST_OWN_MAIN] = (node.dist_own_main / 140.0).min(1.5);
            nf[i][NF_DIST_ENEMY_MAIN] = (node.dist_enemy_main / 140.0).min(1.5);
            nf[i][NF_OWN_ARMY_VAL] = own_val_norm;
            nf[i][NF_OWN_WORKER_CNT] = (own_workers / 24.0).min(1.5);
            nf[i][NF_OWN_STATIC_DEF_VAL] = (own_static / 800.0).min(2.0);
            nf[i][NF_SEEN_ENEMY_ARMY_VAL] = seen_e_val_norm;
            nf[i][NF_SEEN_ENEMY_WORKER_CNT] = (enemy_workers / 24.0).min(1.5);
            nf[i][NF_SEEN_ENEMY_STATIC_DEF_VAL] = seen_e_stat_norm;
            nf[i][NF_MIN_DIST_OWN_ARMY] = (min_d_own / 140.0).min(1.5);
            nf[i][NF_MIN_DIST_SEEN_ENEMY_ARMY] = (min_d_opp / 140.0).min(1.5);
            nf[i][NF_TIME_SINCE_SCOUTED] = t_scout;
            nf[i][NF_RECENTLY_ATTACKED] = rec_atk;
            nf[i][NF_IS_FORWARD_RALLY_CAND] = if fwd_rally { 1.0 } else { 0.0 };
            nf[i][NF_REMAINING_MINERALS_FRAC] = rem_min;
            nf[i][NF_RUNBY_EXPOSURE] = runby_exp;
            nf[i][NF_FLANK_ANGLE] = flank_angle;
            nf[i][NF_OWN_GROUND_SUSTAIN_VAL] = (own_ground_sustain / 800.0).min(2.0);
            nf[i][NF_OWN_AA_RADAR_VAL] = (own_aa_radar / 600.0).min(2.0);
            nf[i][NF_SEEN_ENEMY_GROUND_SUSTAIN_VAL] = (enemy_ground_sustain / 800.0).min(2.0);
            nf[i][NF_SEEN_ENEMY_AA_RADAR_VAL] = (enemy_aa_radar / 600.0).min(2.0);
            nf[i][NF_OWN_TRANSIT_HERE] = own_transit;
            nf[i][NF_SEEN_ENEMY_TRANSIT_HERE] = enemy_transit;
            nf[i][NF_REMAINING_GAS_FRAC] = rem_gas;
            nf[i][NF_NODE_LOCAL_VAL_ADV] = local_val_adv;

            if is_own_base {
                own_bases_cnt += 1;
                if !has_neutral_minerals || rem_min > 0.05 {
                    active_own_bases_cnt += 1;
                }
            }
            if i != 2
                && matches!(node.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                && node.dist_enemy_main < node.dist_own_main
                && node.dist_enemy_main >= 10.0
            {
                enemy_exp_fresh_sum += (1.0 - t_scout).clamp(0.0, 1.0);
                enemy_exp_cnt += 1;
            }
        }

        // Global features 12..21 (v2 freshness + v3 eco/race/staleness/comp-tempo).
        let enemy_main_fresh = self.nodes.get(2).map_or(0.0, |n| {
            (1.0 - nf[n.index][NF_TIME_SINCE_SCOUTED]).clamp(0.0, 1.0)
        });
        let enemy_nat_fresh = self.nodes.get(3).map_or(enemy_main_fresh, |n| {
            (1.0 - nf[n.index][NF_TIME_SINCE_SCOUTED]).clamp(0.0, 1.0)
        });
        gf[GF_ENEMY_MAIN_FRESHNESS] = enemy_main_fresh;
        gf[GF_MEAN_ENEMY_EXP_FRESHNESS] = if enemy_exp_cnt > 0 {
            (enemy_exp_fresh_sum / enemy_exp_cnt as f32).clamp(0.0, 1.0)
        } else {
            enemy_nat_fresh
        };
        gf[GF_OWN_BASES_NORM] = (own_bases_cnt as f32 / 5.0).min(2.0);
        gf[GF_DEPLETED_BASES_FRAC] = if own_bases_cnt > 0 {
            (own_bases_cnt.saturating_sub(active_own_bases_cnt) as f32 / own_bases_cnt as f32)
                .clamp(0.0, 1.0)
        } else {
            0.0
        };
        gf[GF_ENEMY_RACE_KNOWN_FLAG] = if self.enemy_race.is_some() { 1.0 } else { 0.0 };
        gf[GF_PHASE_NORM_MAIN_STALENESS] =
            crate::local::macro_meta::phase_norm_main_staleness(enemy_main_fresh, now);
        gf[GF_OWN_MOBILE_HARASS_FRAC] = if total_own_army_val > 1e-6 {
            (own_mob_val / total_own_army_val.max(1.0)).clamp(0.0, 1.0)
        } else {
            0.0
        };
        gf[GF_OWN_SIEGE_HEAVY_FRAC] = if total_own_army_val > 1e-6 {
            (own_siege_val / total_own_army_val.max(1.0)).clamp(0.0, 1.0)
        } else {
            0.0
        };
        gf[GF_SEEN_ENEMY_MOBILE_HARASS_FRAC] = if total_seen_enemy_army > 1e-6 {
            (enemy_mob_val / total_seen_enemy_army.max(1.0)).clamp(0.0, 1.0)
        } else {
            0.0
        };
        gf[GF_SEEN_ENEMY_SIEGE_HEAVY_FRAC] = if total_seen_enemy_army > 1e-6 {
            (enemy_siege_val / total_seen_enemy_army.max(1.0)).clamp(0.0, 1.0)
        } else {
            0.0
        };

        (nf, gf, mask)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v4` tensors (W21):
    /// `node_feats [16, 32]`, `global_feats [22]`, `node_mask [16]`, `edge_feats [16, 16, 6]`.
    #[allow(clippy::type_complexity)]
    pub fn extract_ops_features_v4(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V3],
        [f32; MAX_MAP_NODES],
        [[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) {
        let (nf3, gf, mask) = self.extract_ops_features_v3(world, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES];
        for i in 0..MAX_MAP_NODES {
            nf[i][..OPS_NODE_FEAT_DIM_V3].copy_from_slice(&nf3[i]);
        }

        let now = world.tick;
        let mut cur_tot_cv = 0.0_f32;
        let mut cur_sx = 0.0_f32;
        let mut cur_sy = 0.0_f32;
        for u in world.allies.values() {
            if u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && is_combat_mobile(u, data)
                && !is_static_def(u.kind)
            {
                let v = unit_val(u.kind, data);
                cur_tot_cv += v;
                cur_sx += u.x * v;
                cur_sy += u.y * v;
            }
        }
        let cur_centroid = if cur_tot_cv > 0.0 {
            (cur_sx / cur_tot_cv.max(1.0), cur_sy / cur_tot_cv.max(1.0))
        } else {
            self.own_main
        };
        let prev_10s = self
            .army_centroid_hist
            .iter()
            .rev()
            .find(|&&(t, _)| now.saturating_sub(t) >= 224)
            .or_else(|| self.army_centroid_hist.front())
            .map_or(cur_centroid, |&(_, pt)| pt);

        let mut struct_tags: HashSet<u64> = HashSet::new();
        for rec in structures.records() {
            struct_tags.insert(rec.tag);
        }

        for (i, node) in self.nodes.iter().enumerate() {
            let p = node.pos;
            let mut own_creep_or_vis_cnt = 0u32;
            let mut own_prod_near = 0u32;
            for u in world.allies.values() {
                if u.health <= 0.0 || world.dead_units.contains(&u.tag) {
                    continue;
                }
                if dist((u.x, u.y), p) > TRANSIT_RADIUS {
                    continue;
                }
                if self.own_race == WorkerRace::Zerg {
                    if !u.hallucination && is_creep_source_kind(u.kind) {
                        own_creep_or_vis_cnt += 1;
                    }
                } else if is_non_zerg_vision_or_spotter_kind(u.kind)
                    && (!u.hallucination || u.kind == 78)
                {
                    own_creep_or_vis_cnt += 1;
                }
                if !u.hallucination
                    && (is_prod_struct_kind(u.kind)
                        || (self.own_race == WorkerRace::Zerg && is_townhall(u.kind)))
                {
                    own_prod_near += 1;
                }
            }

            let mut seen_e_struct_cnt = 0u32;
            for rec in structures.records() {
                if dist((rec.x, rec.y), p) <= TRANSIT_RADIUS {
                    seen_e_struct_cnt += 1;
                }
            }
            for e in world.enemies.values() {
                if e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && !struct_tags.contains(&e.tag)
                    && data.units.get(&e.kind).is_some_and(|k| k.structure)
                    && dist((e.x, e.y), p) <= TRANSIT_RADIUS
                {
                    seen_e_struct_cnt += 1;
                }
            }
            let seen_e_val_near = nf[i][NF_SEEN_ENEMY_ARMY_VAL] * 2500.0;
            let seen_e_stat_val = nf[i][NF_SEEN_ENEMY_STATIC_DEF_VAL] * 800.0;

            nf[i][NF_CREEP_OR_VISION_COVERAGE_FRAC] = (own_creep_or_vis_cnt as f32 / 3.0).min(1.0);
            nf[i][NF_OWN_PRODUCTION_NEAR_NODE_NORM] = (own_prod_near as f32 / 4.0).min(1.5);
            nf[i][NF_ISOLATED_ENEMY_STRUCT_FLAG] =
                if seen_e_struct_cnt > 0 && seen_e_val_near <= 300.0 && seen_e_stat_val <= 200.0 {
                    1.0
                } else {
                    0.0
                };
            nf[i][NF_PREV_10S_OWN_ARMY_CENTROID_DIST_NORM] = (dist(p, prev_10s) / 140.0).min(1.5);
        }

        let node_xy: Vec<(f32, f32)> = self.nodes.iter().map(|n| n.pos).collect();
        let edges = compute_pairwise_edge_feats(&node_xy, self.own_main, self.enemy_main);
        (nf, gf, mask, edges)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v5` tensors
    /// (`[16, 38]`, `[22]`, `[16]`, `[16, 16, 6]`) with W29 fight-condition node features:
    ///   - 32: `enemy_creep_coverage_frac` (strictly fog-safe observed enemy creep over 21-pt r=12t stencil)
    ///   - 33: `node_elevation_rel_norm`
    ///   - 34: `node_choke_openness`
    ///   - 35: `node_has_ramp_access_flag`
    ///   - 36: `seen_enemy_siege_val_near`
    ///   - 37: `own_siege_val_near`
    #[allow(clippy::type_complexity)]
    pub fn extract_ops_features_v5(
        &self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V3],
        [f32; MAX_MAP_NODES],
        [[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) {
        let (nf4, gf, mask, edges) = self.extract_ops_features_v4(world, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES];
        for i in 0..MAX_MAP_NODES {
            nf[i][..OPS_NODE_FEAT_DIM_V4].copy_from_slice(&nf4[i]);
        }

        let enemy_is_zerg = self.enemy_race == Some(Sc2Race::Zerg);
        let is_zvz = self.own_race == WorkerRace::Zerg && enemy_is_zerg;

        // Collect seen enemy creep sources for ZvZ (since SC2 creep bitmap does not separate ZvZ owners).
        let mut zvz_enemy_creep_srcs: Vec<(f32, f32, f32, Option<u8>)> = Vec::new();
        if is_zvz {
            let mut seen_tags: HashSet<u64> = HashSet::new();
            for rec in structures.records() {
                if is_creep_source_kind(rec.kind) || rec.kind == 142 {
                    seen_tags.insert(rec.tag);
                    let r = if rec.kind == 142 { 6.0 } else { 10.0 };
                    zvz_enemy_creep_srcs.push((rec.x, rec.y, r, map.elevation(rec.x, rec.y)));
                }
            }
            for e in world.enemies.values() {
                if e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && !seen_tags.contains(&e.tag)
                    && (is_creep_source_kind(e.kind) || e.kind == 142)
                {
                    let r = if e.kind == 142 { 6.0 } else { 10.0 };
                    zvz_enemy_creep_srcs.push((e.x, e.y, r, map.elevation(e.x, e.y)));
                }
            }
        }

        let mut struct_tags: HashSet<u64> = HashSet::new();
        for rec in structures.records() {
            struct_tags.insert(rec.tag);
        }

        for (i, node) in self.nodes.iter().enumerate() {
            let p = node.pos;

            // [32] enemy_creep_coverage_frac (strictly fog-safe)
            let enemy_creep_cov = if !enemy_is_zerg {
                0.0
            } else {
                let mut covered = 0u32;
                let mut total = 0u32;
                for &(dx, dy) in &crate::world::CREEP_NODE_STENCIL_R12 {
                    let sx = p.0 + dx;
                    let sy = p.1 + dy;
                    if !map.pathable(sx, sy) {
                        continue;
                    }
                    total += 1;
                    let hit = if is_zvz {
                        let pt_e = map.elevation(sx, sy);
                        zvz_enemy_creep_srcs.iter().any(|&(cx, cy, r, src_e)| {
                            let d2 = (sx - cx) * (sx - cx) + (sy - cy) * (sy - cy);
                            d2 <= r * r
                                && match (pt_e, src_e) {
                                    (Some(pe), Some(se)) => i16::from(pe) <= i16::from(se) + 8,
                                    _ => true,
                                }
                        })
                    } else {
                        // TvZ/PvZ: SC2 creep map only reflects explored/visible tiles (>= 1).
                        world.visibility(sx, sy).unwrap_or(1) >= 1 && world.on_creep(sx, sy)
                    };
                    if hit {
                        covered += 1;
                    }
                }
                if total > 0 {
                    covered as f32 / total as f32
                } else {
                    0.0
                }
            };

            // [36] seen_enemy_siege_val_near (strictly fog-observed mobile memory + seen structures)
            let mut seen_e_siege_val = 0.0_f32;
            for se in self.seen_enemies.values() {
                if world.tick.saturating_sub(se.last_tick) <= MOBILE_MEMORY_LOOPS
                    && is_siege_zone_kind(se.kind)
                    && dist(se.pos, p) <= TRANSIT_RADIUS
                {
                    seen_e_siege_val += se.val;
                }
            }
            for rec in structures.records() {
                if is_siege_zone_kind(rec.kind) && dist((rec.x, rec.y), p) <= TRANSIT_RADIUS {
                    seen_e_siege_val += unit_val(rec.kind, data);
                }
            }
            for e in world.enemies.values() {
                if e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && !struct_tags.contains(&e.tag)
                    && !self.seen_enemies.contains_key(&e.tag)
                    && is_siege_zone_kind(e.kind)
                    && dist((e.x, e.y), p) <= TRANSIT_RADIUS
                {
                    seen_e_siege_val += unit_val(e.kind, data);
                }
            }

            // [37] own_siege_val_near
            let mut own_siege_val = 0.0_f32;
            for u in world.allies.values() {
                if u.health > 0.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && is_siege_zone_kind(u.kind)
                    && dist((u.x, u.y), p) <= TRANSIT_RADIUS
                {
                    own_siege_val += unit_val(u.kind, data);
                }
            }

            nf[i][NF_ENEMY_CREEP_COVERAGE_FRAC] = enemy_creep_cov.clamp(0.0, 1.0);
            nf[i][NF_NODE_ELEVATION_REL_NORM] = node.elev_rel_norm;
            nf[i][NF_NODE_CHOKE_OPENNESS] = node.choke_openness;
            nf[i][NF_NODE_HAS_RAMP_ACCESS_FLAG] = if node.has_ramp_access { 1.0 } else { 0.0 };
            nf[i][NF_SEEN_ENEMY_SIEGE_VAL_NEAR] = (seen_e_siege_val / 1500.0).min(2.0);
            nf[i][NF_OWN_SIEGE_VAL_NEAR] = (own_siege_val / 1500.0).min(2.0);
        }

        (nf, gf, mask, edges)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v6` tensors
    /// (`[16, 38]`, `[31]`, `[16]`, `[16, 16, 6]`), appending canonical 9-way matchup one-hot
    /// (`TvT..ZvZ`) at `global_feats[22..30]` (`0.0` across all 9 cols when `enemy_race` is
    /// unrevealed Random) (#794/#797).
    #[allow(clippy::type_complexity)]
    pub fn extract_ops_features_v6(
        &self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V6],
        [f32; MAX_MAP_NODES],
        [[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) {
        let (nf, gf3, mask, edges) = self.extract_ops_features_v5(world, map, data, structures);
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];
        gf[..OPS_GLOBAL_FEAT_DIM_V3].copy_from_slice(&gf3);
        if let Some(mu) =
            crate::local::macro_meta::canonical_matchup_index(self.own_race, self.enemy_race)
        {
            gf[GF_MATCHUP_TVT + mu] = 1.0;
        }
        (nf, gf, mask, edges)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v7` tensors
    /// (`[16, 45]`, `[39]`, `[16]`, `[16, 16, 6]`) appending O-A own creep coverage + vision split,
    /// O-B local & global army cohesion/spread/map-span, and O-C 60s fight-outcome deltas (#817/#819).
    #[allow(clippy::type_complexity)]
    pub fn extract_ops_features_v7(
        &self,
        world: &World,
        map: &MapInfo,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V7],
        [f32; MAX_MAP_NODES],
        [[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) {
        let (nf6, gf6, mask, edges) = self.extract_ops_features_v6(world, map, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES];
        for i in 0..MAX_MAP_NODES {
            nf[i][..OPS_NODE_FEAT_DIM_V5].copy_from_slice(&nf6[i]);
        }
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V7];
        gf[..OPS_GLOBAL_FEAT_DIM_V6].copy_from_slice(&gf6);

        let own_is_zerg = self.own_race == WorkerRace::Zerg;
        let opp_is_zerg = self.enemy_race == Some(Sc2Race::Zerg);
        let is_zvz = own_is_zerg && opp_is_zerg;

        // Collect own active creep sources for Zerg forward reach & ZvZ own-creep attribution.
        let mut own_creep_srcs: Vec<(f32, f32, f32, Option<u8>)> = Vec::new();
        if own_is_zerg {
            for (&tag, u) in &world.allies {
                if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&tag) {
                    continue;
                }
                if let Some(rad) = own_creep_source_radius(u.kind)
                    && (u.progress >= 1.0 || u.kind == 137)
                {
                    own_creep_srcs.push((u.x, u.y, rad, map.elevation(u.x, u.y)));
                }
            }
        }
        let on_own_creep = |px: f32, py: f32| -> bool {
            if !own_is_zerg {
                return false;
            }
            if !is_zvz {
                return world.on_creep(px, py);
            }
            let pt_e = map.elevation(px, py);
            own_creep_srcs.iter().any(|&(cx, cy, r, src_e)| {
                let d2 = (px - cx) * (px - cx) + (py - cy) * (py - cy);
                d2 <= r * r
                    && match (pt_e, src_e) {
                        (Some(pe), Some(se)) => i16::from(pe) <= i16::from(se) + 8,
                        _ => true,
                    }
            })
        };

        // Collect live own mobile combat points `(x, y, val)` once for O-A/O-B global & node features.
        let mut own_combat_pts: Vec<(f32, f32, f32)> = Vec::new();
        let mut total_own_army_val = 0.0_f32;
        for u in world.allies.values() {
            if u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && is_combat_mobile(u, data)
                && !is_static_def(u.kind)
            {
                let v = unit_val(u.kind, data);
                if v > 0.0 {
                    total_own_army_val += v;
                    own_combat_pts.push((u.x, u.y, v));
                }
            }
        }

        let mut seen_e_combat_pts: Vec<(f32, f32, f32)> = Vec::new();
        for eu in self.seen_enemies.values() {
            if eu.is_worker || is_static_def(eu.kind) || is_townhall(eu.kind) || eu.val <= 0.0 {
                continue;
            }
            seen_e_combat_pts.push((eu.pos.0, eu.pos.1, eu.val));
        }

        // Per-node v7 features (`38..44`)
        for (i, node) in self.nodes.iter().enumerate() {
            let p = node.pos;

            // [38] own_creep_coverage_frac (21-pt r=12t stencil, Zerg-only else 0.0)
            let own_creep_cov = if !own_is_zerg {
                0.0
            } else {
                let mut covered = 0u32;
                let mut total = 0u32;
                for &(dx, dy) in &crate::world::CREEP_NODE_STENCIL_R12 {
                    let sx = p.0 + dx;
                    let sy = p.1 + dy;
                    if !map.pathable(sx, sy) {
                        continue;
                    }
                    total += 1;
                    if on_own_creep(sx, sy) {
                        covered += 1;
                    }
                }
                if total > 0 {
                    covered as f32 / total as f32
                } else {
                    0.0
                }
            };

            // [39] own_vision_only_norm (all races: VISION_ONLY_UNIT_TYPES_V7 | SPOTTER_UNIT_TYPES)
            let mut own_vis_cnt = 0u32;
            for u in world.allies.values() {
                if u.health <= 0.0 || world.dead_units.contains(&u.tag) {
                    continue;
                }
                if dist((u.x, u.y), p) <= TRANSIT_RADIUS
                    && is_non_zerg_vision_or_spotter_kind(u.kind)
                    && (!u.hallucination || u.kind == 78)
                {
                    own_vis_cnt += 1;
                }
            }

            // [40..41] per-node own & seen enemy army spread radius (`d <= 16.0`)
            let own_near: Vec<(f32, f32, f32)> = own_combat_pts
                .iter()
                .copied()
                .filter(|&(ax, ay, _)| dist((ax, ay), p) <= TRANSIT_RADIUS)
                .collect();
            let opp_near: Vec<(f32, f32, f32)> = seen_e_combat_pts
                .iter()
                .copied()
                .filter(|&(ex, ey, _)| dist((ex, ey), p) <= TRANSIT_RADIUS)
                .collect();

            // [42..44] per-node 60s own/observed-enemy losses & net trade (`dist^2 <= 324.0`, r=18t)
            let n_own_l60: f32 = self
                .recent_own_deaths_60s
                .iter()
                .filter(|&&(_, dp, _)| {
                    (dp.0 - p.0) * (dp.0 - p.0) + (dp.1 - p.1) * (dp.1 - p.1) <= 324.0
                })
                .map(|&(_, _, dv)| dv)
                .sum();
            let n_opp_l60: f32 = self
                .recent_obs_opp_deaths_60s
                .iter()
                .filter(|&&(_, dp, _)| {
                    (dp.0 - p.0) * (dp.0 - p.0) + (dp.1 - p.1) * (dp.1 - p.1) <= 324.0
                })
                .map(|&(_, _, dv)| dv)
                .sum();

            nf[i][NF_OWN_CREEP_COVERAGE_FRAC] = own_creep_cov.clamp(0.0, 1.0);
            nf[i][NF_OWN_VISION_ONLY_NORM] = (own_vis_cnt as f32 / 3.0).min(1.0);
            nf[i][NF_OWN_ARMY_SPREAD_RADIUS_NORM] = local_spread_radius_norm(&own_near);
            nf[i][NF_SEEN_ENEMY_ARMY_SPREAD_RADIUS_NORM] = local_spread_radius_norm(&opp_near);
            nf[i][NF_NODE_OWN_LOSS_60S] = (n_own_l60 / 1500.0).min(2.0);
            nf[i][NF_NODE_OBS_ENEMY_LOSS_60S] = (n_opp_l60 / 1500.0).min(2.0);
            nf[i][NF_NODE_NET_TRADE_60S] = ((n_opp_l60 - n_own_l60) / 750.0).tanh();
        }

        // Global v7 features (`31..38`)
        let main_dist = dist(self.own_main, self.enemy_main);
        // [31] own_army_on_creep_frac
        let own_army_on_cr = if own_is_zerg && !own_combat_pts.is_empty() {
            let on_v: f32 = own_combat_pts
                .iter()
                .filter(|&&(px, py, _)| on_own_creep(px, py))
                .map(|&(_, _, cv)| cv)
                .sum();
            (on_v / total_own_army_val.max(1.0)).clamp(0.0, 1.0)
        } else {
            0.0
        };
        // [32] own_creep_forward_reach_norm
        let own_cr_reach = if own_is_zerg && main_dist > 1e-3 {
            let (hx, hy) = self.own_main;
            let (ox, oy) = self.enemy_main;
            let ux = (ox - hx) / main_dist;
            let uy = (oy - hy) / main_dist;
            let mut best = 0.0_f32;
            for &(sx, sy, rad, _) in &own_creep_srcs {
                let proj = (sx - hx) * ux + (sy - hy) * uy + rad;
                best = best.max(proj / main_dist);
            }
            best.clamp(0.0, 1.0)
        } else {
            0.0
        };
        // [33..35] global main-army spread radius, cohesion frac & map span
        let (main_spread_n, main_cohesion, main_span_n) = main_army_cluster_stats(
            &own_combat_pts,
            self.own_main,
            self.enemy_main,
            main_dist.max(25.0),
        );
        // [36..38] global 60s own/observed-enemy losses & net trade
        let g_own_l60: f32 = self
            .recent_own_deaths_60s
            .iter()
            .map(|&(_, _, dv)| dv)
            .sum();
        let g_opp_l60: f32 = self
            .recent_obs_opp_deaths_60s
            .iter()
            .map(|&(_, _, dv)| dv)
            .sum();

        gf[GF_OWN_ARMY_ON_CREEP_FRAC] = own_army_on_cr;
        gf[GF_OWN_CREEP_FORWARD_REACH_NORM] = own_cr_reach;
        gf[GF_OWN_MAIN_ARMY_SPREAD_RADIUS_NORM] = main_spread_n;
        gf[GF_OWN_ARMY_COHESION_FRAC] = main_cohesion;
        gf[GF_OWN_ARMY_MAP_SPAN_NORM] = main_span_n;
        gf[GF_GLOBAL_OWN_LOSS_60S] = (g_own_l60 / 2000.0).min(3.0);
        gf[GF_GLOBAL_OBS_ENEMY_LOSS_60S] = (g_opp_l60 / 2000.0).min(3.0);
        gf[GF_GLOBAL_NET_TRADE_60S] = ((g_opp_l60 - g_own_l60) / 1000.0).tanh();

        (nf, gf, mask, edges)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v1` tensors (`[16, 26]`, `[12]`).
    pub fn extract_ops_features(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM],
        [f32; MAX_MAP_NODES],
    ) {
        let (nf3, gf3, mask) = self.extract_ops_features_v3(world, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES];
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM];
        gf.copy_from_slice(&gf3[..OPS_GLOBAL_FEAT_DIM]);
        for i in 0..MAX_MAP_NODES {
            nf[i].copy_from_slice(&nf3[i][..OPS_NODE_FEAT_DIM]);
        }
        (nf, gf, mask)
    }

    /// Emit exact canonical `pro_ops_extract.py` `OpsPointer v2` tensors (`[16, 27]`, `[14]`).
    pub fn extract_ops_features_v2(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V2],
        [f32; MAX_MAP_NODES],
    ) {
        let (nf3, gf3, mask) = self.extract_ops_features_v3(world, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES];
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V2];
        gf.copy_from_slice(&gf3[..OPS_GLOBAL_FEAT_DIM_V2]);
        for i in 0..MAX_MAP_NODES {
            nf[i].copy_from_slice(&nf3[i][..OPS_NODE_FEAT_DIM_V2]);
        }
        (nf, gf, mask)
    }

    /// Return canonical `(enemy_nat_pad, enemy_side_expansion_pads)` so `MacroMetaTracker`
    /// shares identical enemy-expansion definitions with `MapGraph`.
    pub fn enemy_expansion_pads(&self) -> (Option<MapPoint>, Vec<MapPoint>) {
        let nat = self.nodes.get(3).map(|n| n.pos);
        let exps = self
            .nodes
            .iter()
            .filter(|n| {
                n.index != 2
                    && matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && n.dist_enemy_main < n.dist_own_main
                    && n.dist_enemy_main >= 10.0
            })
            .map(|n| n.pos)
            .collect();
        (nat, exps)
    }

    /// Stalest non-owned enemy-side node for fallback active recon when `ops_pointer` has no sharp pick.
    pub fn stalest_recon_node<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        now: u32,
    ) -> Option<(usize, (f32, f32))> {
        self.nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
                    && nf[n.index][NF_TIME_SINCE_SCOUTED] > 0.45
                    && n.last_scouted_tick
                        .is_none_or(|t| now.saturating_sub(t) >= 672)
            })
            .max_by(|a, b| {
                nf[a.index][NF_TIME_SINCE_SCOUTED]
                    .total_cmp(&nf[b.index][NF_TIME_SINCE_SCOUTED])
                    .then_with(|| b.dist_enemy_main.total_cmp(&a.dist_enemy_main))
                    .then(b.index.cmp(&a.index))
            })
            .map(|n| (n.index, n.pos))
    }

    /// Best exposed enemy outer expansion for a runby / drop / backstab.
    pub fn best_exposed_runby_node<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
    ) -> Option<(usize, (f32, f32))> {
        self.nodes
            .iter()
            .filter(|n| {
                n.index != 0
                    && n.index != 1
                    && nf[n.index][NF_NODE_TYPE_ENEMY_BASE] > 0.5
                    && nf[n.index][NF_SEEN_ENEMY_ARMY_VAL] < 0.24 // low enemy army (<600)
                    && nf[n.index][NF_SEEN_ENEMY_GROUND_SUSTAIN_VAL] < 0.65 // not heavily fortified
            })
            .max_by(|a, b| {
                // Prefer exposed bases with workers and furthest from enemy main.
                let sa = nf[a.index][NF_RUNBY_EXPOSURE] * 2.0
                    + nf[a.index][NF_SEEN_ENEMY_WORKER_CNT]
                    + a.dist_enemy_main / 140.0;
                let sb = nf[b.index][NF_RUNBY_EXPOSURE] * 2.0
                    + nf[b.index][NF_SEEN_ENEMY_WORKER_CNT]
                    + b.dist_enemy_main / 140.0;
                sa.total_cmp(&sb).then(b.index.cmp(&a.index))
            })
            .map(|n| (n.index, n.pos))
    }

    /// Safe rally hub: prefer our outermost owned expansion (or natural) clear of enemies.
    pub fn safe_rally_hub<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        home_threatened: bool,
    ) -> (f32, f32) {
        if home_threatened {
            return self
                .nodes
                .get(1)
                .filter(|n| nf[n.index][NF_NODE_TYPE_OWN_BASE] > 0.5)
                .map_or(self.own_main, |n| n.pos);
        }
        self.nodes
            .iter()
            .filter(|n| {
                nf[n.index][NF_NODE_TYPE_OWN_BASE] > 0.5
                    && nf[n.index][NF_SEEN_ENEMY_ARMY_VAL] < 0.12
            })
            .min_by(|a, b| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
            .map_or(self.own_main, |n| n.pos)
    }

    /// Unheld Xel'Naga watchtowers or stale mid-map expansion nodes for cheap spotters.
    pub fn unheld_spot_nodes<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
    ) -> Vec<(usize, (f32, f32))> {
        let mut out: Vec<(usize, (f32, f32))> = self
            .nodes
            .iter()
            .filter(|n| {
                n.is_watchtower
                    && nf[n.index][NF_OWN_ARMY_VAL] < 0.01 // no own army already spotting it
                    && nf[n.index][NF_SEEN_ENEMY_ARMY_VAL] < 0.18 // not held by big enemy army
            })
            .map(|n| (n.index, n.pos))
            .collect();
        if out.is_empty()
            && let Some(n) = self
                .nodes
                .iter()
                .filter(|n| {
                    n.index >= 4
                        && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
                        && nf[n.index][NF_OWN_ARMY_VAL] < 0.01
                        && nf[n.index][NF_TIME_SINCE_SCOUTED] > 0.75
                })
                .min_by(|a, b| a.dist_own_main.total_cmp(&b.dist_own_main))
        {
            out.push((n.index, n.pos));
        }
        out
    }

    /// Best victory-cleanup target when ahead: known enemy base first, else the stalest
    /// non-owned expansion/enemy-main node (unscouted `None` first, else oldest scout tick)
    /// so crushing endgame leads actively sweep and finish remaining enemy bases (#445).
    pub fn cleanup_sweep_target<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        now: u32,
    ) -> Option<(usize, (f32, f32))> {
        if let Some(n) = self
            .nodes
            .iter()
            .filter(|n| n.index != 0 && n.index != 1 && nf[n.index][NF_NODE_TYPE_ENEMY_BASE] > 0.5)
            .min_by(|a, b| {
                a.dist_own_main
                    .total_cmp(&b.dist_own_main)
                    .then(a.index.cmp(&b.index))
            })
        {
            return Some((n.index, n.pos));
        }
        let stale_pick = self
            .nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
                    && n.last_scouted_tick
                        .is_none_or(|t| now.saturating_sub(t) >= 336)
            })
            .min_by(|a, b| {
                let ta = a.last_scouted_tick.unwrap_or(0);
                let tb = b.last_scouted_tick.unwrap_or(0);
                a.last_scouted_tick
                    .is_some()
                    .cmp(&b.last_scouted_tick.is_some())
                    .then(ta.cmp(&tb))
                    .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                    .then(a.index.cmp(&b.index))
            });
        stale_pick
            .or_else(|| {
                // If every non-owned expansion was scouted recently (< 336L), still cycle to the
                // oldest non-owned node so maxed armies never stall with `None` cleanup target.
                self.nodes
                    .iter()
                    .filter(|n| {
                        matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                            && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
                    })
                    .min_by(|a, b| {
                        let ta = a.last_scouted_tick.unwrap_or(0);
                        let tb = b.last_scouted_tick.unwrap_or(0);
                        ta.cmp(&tb)
                            .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                            .then(a.index.cmp(&b.index))
                    })
            })
            .map(|n| (n.index, n.pos))
    }

    /// Ranked list of distinct cleanup targets (up to `max_targets`, separated by >= 12 tiles)
    /// for late-game scattered structure sweeps:
    /// 1) Remembered grounded enemy structures from `EnemyStructureHistory` (halls first, then
    ///    stray Gateways/Pylons/Hatcheries, excluding Creep Tumors),
    /// 2) Remaining enemy-base `MapGraph` nodes,
    /// 3) Unscouted / stalest non-owned expansion & enemy-main nodes.
    pub fn cleanup_sweep_targets<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        now: u32,
        structures: &EnemyStructureHistory,
        max_targets: usize,
    ) -> Vec<(f32, f32)> {
        if max_targets == 0 {
            return Vec::new();
        }
        let mut out: Vec<(f32, f32)> = Vec::with_capacity(max_targets);
        let push_distinct = |out: &mut Vec<(f32, f32)>, pt: (f32, f32)| -> bool {
            if out.len() >= max_targets {
                return false;
            }
            if out
                .iter()
                .any(|&(ox, oy)| (ox - pt.0).hypot(oy - pt.1) < 12.0)
            {
                return false;
            }
            out.push(pt);
            true
        };

        // Collect unscouted / stale non-owned expansion & corner sweep sites across the FULL
        // map (`self.sweep_sites`, unbounded by `MAX_MAP_NODES = 16`).
        let mut stale_sites: Vec<_> = self
            .sweep_sites
            .iter()
            .filter(|&&(pos, last_scouted, _)| {
                let is_own = self.nodes.iter().any(|n| {
                    nf[n.index][NF_NODE_TYPE_OWN_BASE] > 0.5 && dist(n.pos, pos) <= NODE_RADIUS
                });
                !is_own && last_scouted.is_none_or(|t| now.saturating_sub(t) >= 336)
            })
            .map(|&(pos, last_scouted, is_corner)| {
                (
                    is_corner,
                    last_scouted.is_some(),
                    last_scouted.unwrap_or(0),
                    dist(pos, self.enemy_main),
                    pos,
                )
            })
            .collect();
        stale_sites.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then(a.1.cmp(&b.1))
                .then(a.2.cmp(&b.2))
                .then_with(|| a.3.total_cmp(&b.3))
                .then_with(|| a.4.0.total_cmp(&b.4.0))
                .then_with(|| a.4.1.total_cmp(&b.4.1))
        });
        // Reserve 1 slot (when `max_targets >= 3`) for any never-scouted or >= 2:00-stale
        // expansion/corner so endlessly rebuilt mid-map Hatcheries can never starve corner
        // cleanup squads (`end#05` 25m Tie at 9,000 vs 400 on `MagannathaAIE_v2`, #689/#693).
        let urgent_stale = stale_sites
            .first()
            .is_some_and(|&(_, seen, ts, _, _)| !seen || now.saturating_sub(ts) >= 2688);
        let p12_cap = if max_targets >= 3 && urgent_stale {
            max_targets - 1
        } else {
            max_targets
        };

        // 1) Remembered grounded enemy structures (skip Creep Tumors 87/137/138).
        let mut remembered: Vec<(bool, f32, u64, (f32, f32))> = structures
            .records()
            .filter(|r| !r.flying && !matches!(r.kind, 87 | 137 | 138))
            .map(|r| {
                let is_non_hall = !matches!(r.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132);
                let d_own = (r.x - self.own_main.0).hypot(r.y - self.own_main.1);
                (is_non_hall, d_own, r.tag, (r.x, r.y))
            })
            .collect();
        remembered.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.total_cmp(&b.1))
                .then(a.2.cmp(&b.2))
        });
        for (_, _, _, pt) in remembered {
            if out.len() >= p12_cap {
                break;
            }
            push_distinct(&mut out, pt);
        }

        // 2) Enemy-base MapGraph nodes not already covered.
        let mut enemy_nodes: Vec<&MapNode> = self
            .nodes
            .iter()
            .filter(|n| n.index >= 2 && nf[n.index][NF_NODE_TYPE_ENEMY_BASE] > 0.5)
            .collect();
        enemy_nodes.sort_by(|a, b| {
            a.dist_own_main
                .total_cmp(&b.dist_own_main)
                .then(a.index.cmp(&b.index))
        });
        for n in enemy_nodes {
            if out.len() >= p12_cap {
                break;
            }
            push_distinct(&mut out, n.pos);
        }

        // 3) Unscouted / stalest non-owned expansion & corner sites across the ENTIRE map
        //    (including sites beyond `MAX_MAP_NODES = 16`).
        for (_, _, _, _, pt) in stale_sites {
            push_distinct(&mut out, pt);
            if out.len() >= max_targets {
                return out;
            }
        }
        // Fallback: any remaining stale `self.nodes` expansion/enemy-main not yet covered.
        let mut stale_nodes: Vec<&MapNode> = self
            .nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
                    && n.last_scouted_tick
                        .is_none_or(|t| now.saturating_sub(t) >= 336)
            })
            .collect();
        stale_nodes.sort_by(|a, b| {
            let ta = a.last_scouted_tick.unwrap_or(0);
            let tb = b.last_scouted_tick.unwrap_or(0);
            a.last_scouted_tick
                .is_some()
                .cmp(&b.last_scouted_tick.is_some())
                .then(ta.cmp(&tb))
                .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                .then(a.index.cmp(&b.index))
        });
        for n in stale_nodes {
            push_distinct(&mut out, n.pos);
            if out.len() >= max_targets {
                return out;
            }
        }

        // 4) Fallback: cycle oldest remaining non-owned expansion nodes even if recently scouted.
        let mut recent_nodes: Vec<&MapNode> = self
            .nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][NF_NODE_TYPE_OWN_BASE] < 0.5
            })
            .collect();
        recent_nodes.sort_by(|a, b| {
            let ta = a.last_scouted_tick.unwrap_or(0);
            let tb = b.last_scouted_tick.unwrap_or(0);
            ta.cmp(&tb)
                .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                .then(a.index.cmp(&b.index))
        });
        for n in recent_nodes {
            push_distinct(&mut out, n.pos);
            if out.len() >= max_targets {
                break;
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    fn open_map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let mut m = MapInfo::decode(&raw).unwrap();
        m.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        m
    }

    #[test]
    fn canonical_map_graph_orders_bases_towers_and_extracts_26_dim_features() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                mineral_cost: 50,
                food_required: 1.0,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            142,
            UnitType {
                mineral_cost: 100,
                vespene_cost: 100,
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 0,
            food_used: 100,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 20.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Add 6 mineral clusters + 1 XelNagaTower (149)
        let mut ntag = 100u64;
        for &(cx, cy) in &[
            (20.0, 20.0),
            (45.0, 25.0),
            (140.0, 140.0),
            (115.0, 135.0),
            (80.0, 30.0),
            (80.0, 130.0),
        ] {
            for k in 0..5 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: cx + k as f32 * 1.5,
                        y: cy,
                        mineral_contents: 1500,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }
        w.neutral.insert(
            999,
            Unit {
                tag: 999,
                kind: 149,
                x: 80.0,
                y: 80.0,
                ..Default::default()
            },
        );

        let mut g =
            MapGraph::from_initial_world(WorkerRace::Protoss, Some(Sc2Race::Zerg), &w, &map);
        assert_eq!(g.nodes().len(), 8);
        assert_eq!(g.nodes()[0].kind, NodeKind::OwnMainNat);
        assert_eq!(g.nodes()[2].kind, NodeKind::EnemyMainNat);
        assert_eq!(g.nodes()[4].kind, NodeKind::CenterOrTower);
        assert!(g.nodes()[5].is_watchtower);
        assert!((g.remaining_mineral_ratio() - 1.0).abs() < 1e-5);

        // Emerging enemy Nydus Worm at our natural triggers seen_enemy_transit_here_flag (slot 25).
        w.tick = 7000;
        w.enemies.insert(
            500,
            Unit {
                tag: 500,
                kind: 142,
                x: 46.0,
                y: 26.0,
                health: 200.0,
                progress: 0.5,
                ..Default::default()
            },
        );
        let structures = EnemyStructureHistory::default();
        g.observe(&w, &data, &structures);
        let (nf, gf, mask) = g.extract_ops_features(&w, &data, &structures);
        assert_eq!(mask[0], 1.0);
        assert_eq!(mask[7], 1.0);
        assert_eq!(mask[8], 0.0);
        assert_eq!(nf[1][25], 1.0, "emerging Nydus Worm must light slot 25");
        assert_eq!(gf[0], 1.0, "own Protoss flag");
        assert_eq!(gf[5], 1.0, "opp Zerg flag");

        // Cleanup sweep selects stalest unscouted enemy/expansion node when no enemy base is known,
        // and prioritizes known enemy bases first once observed (#445).
        let (idx_stale, _) = g
            .cleanup_sweep_target(&nf, 7000)
            .expect("stale expansion sweep target");
        assert!(matches!(
            g.nodes()[idx_stale].kind,
            NodeKind::EnemyMainNat | NodeKind::Expansion
        ));
        let (ex, ey) = g.nodes()[2].pos;
        w.enemies.insert(
            501,
            Unit {
                tag: 501,
                kind: 86,
                x: ex,
                y: ey,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        g.observe(&w, &data, &structures);
        let (nf2, _, _) = g.extract_ops_features(&w, &data, &structures);
        let (idx_base, pos_base) = g
            .cleanup_sweep_target(&nf2, 7000)
            .expect("known enemy base cleanup target");
        assert!(nf2[idx_base][NF_NODE_TYPE_ENEMY_BASE] > 0.5);
        assert!((pos_base.0 - ex).hypot(pos_base.1 - ey) < 1.0);

        // W11 v2 / W16 v3 features: allied Scan refreshes enemy_main_freshness (gf[12]) and
        // remaining_gas_frac (nf[i][26]) is populated in [0, 1].
        w.effects.push(crate::world::Effect {
            id: 6,
            positions: vec![(ex, ey)],
            owner: 1,
            alliance: 1,
            radius: 13.0,
        });
        g.observe(&w, &data, &structures);
        let (nf_v2, gf_v2, _) = g.extract_ops_features_v2(&w, &data, &structures);
        assert!(
            (gf_v2[GF_ENEMY_MAIN_FRESHNESS] - 1.0).abs() < 1e-5,
            "scan refreshes gf[12] enemy_main_freshness"
        );
        assert_eq!(
            nf_v2[4][NF_REMAINING_GAS_FRAC], 0.0,
            "center/watchtower has 0 remaining_gas_frac"
        );
        assert!((0.0..=1.0).contains(&nf_v2[0][NF_REMAINING_GAS_FRAC]));
    }

    #[test]
    fn canonical_v3_ops_feature_layout_matches_pro_ops_extract_slot_for_slot() {
        let map = open_map();
        let mut data = UnitData::default();
        // Own Stalker (74), Oracle (495 mobile harass), Colossus (4 siege heavy), Probe (84), Cannon (66)
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                food_required: 2.0,
                ground_range: 6.0,
                air_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            495,
            UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                food_required: 3.0,
                ground_range: 4.0,
                ..Default::default()
            },
        );
        data.units.insert(
            4,
            UnitType {
                mineral_cost: 300,
                vespene_cost: 200,
                food_required: 6.0,
                ground_range: 7.0,
                ..Default::default()
            },
        );
        data.units.insert(
            84,
            UnitType {
                mineral_cost: 50,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            66,
            UnitType {
                mineral_cost: 150,
                structure: true,
                ..Default::default()
            },
        );
        // Enemy Zergling (105 mobile harass), LurkerMP (502 siege heavy), Drone (104), Spine (98)
        data.units.insert(
            105,
            UnitType {
                mineral_cost: 50,
                food_required: 0.5,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        data.units.insert(
            502,
            UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                food_required: 3.0,
                ground_range: 8.0,
                ..Default::default()
            },
        );
        data.units.insert(
            104,
            UnitType {
                mineral_cost: 50,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            98,
            UnitType {
                mineral_cost: 100,
                structure: true,
                ..Default::default()
            },
        );

        let mut w = World {
            tick: 0,
            food_used: 80,
            ..Default::default()
        };
        // Own main Nexus at (20,20)
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 20.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Mineral clusters: own main (20,20), own nat (45,25), enemy main (140,140), enemy nat (115,135), flank (20,120)
        let mut ntag = 100u64;
        for &(cx, cy) in &[
            (20.0, 20.0),
            (45.0, 25.0),
            (140.0, 140.0),
            (115.0, 135.0),
            (20.0, 120.0),
        ] {
            for k in 0..5 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: cx + k as f32 * 1.5,
                        y: cy,
                        mineral_contents: 1500,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }
        let mut g = MapGraph::from_initial_world(WorkerRace::Protoss, None, &w, &map);

        // Before seeing any enemy, enemy_race_known_flag (gf[16]) must be 0.0 and own_nat (no Nexus yet)
        // must be classified as neutral_exp (slot 2), NOT statically own_base (slot 0)!
        let structures = EnemyStructureHistory::default();
        w.tick = 2016; // 1:30
        g.observe(&w, &data, &structures);
        let (nf0, gf0, _) = g.extract_ops_features_v3(&w, &data, &structures);
        assert_eq!(gf0[GF_ENEMY_RACE_KNOWN_FLAG], 0.0);
        assert!(
            (gf0[GF_PHASE_NORM_MAIN_STALENESS] - 0.5).abs() < 1e-5,
            "at tick 2016 with unscouted enemy main, phase_norm_main_staleness == 0.5"
        );
        assert_eq!(nf0[0][NF_NODE_TYPE_OWN_BASE], 1.0, "node 0 has own Nexus");
        assert_eq!(
            nf0[1][NF_NODE_TYPE_OWN_BASE], 0.0,
            "node 1 has no Nexus yet -> NOT own_base"
        );
        assert_eq!(
            nf0[1][NF_NODE_TYPE_NEUTRAL_EXP], 1.0,
            "unoccupied own_nat is dynamically neutral_exp"
        );
        assert_eq!(
            nf0[2][NF_NODE_TYPE_NEUTRAL_EXP], 1.0,
            "unscouted enemy_main without seen townhall is dynamically neutral_exp"
        );
        assert_eq!(
            nf0[4][NF_NODE_TYPE_WATCHTOWER_CHOKE], 1.0,
            "map center is watchtower/choke"
        );
        assert_eq!(
            nf0[2][NF_TIME_SINCE_SCOUTED], 1.0,
            "unscouted node has time_since_scouted == 1.0 (NOT inverted freshness)"
        );

        // Now populate own units at natural (Nexus + 12 Probes + 1 Cannon + Oracle + Colossus),
        // record a recent own death at natural, and observe enemy Hatchery + 8 Drones + 1 Spine +
        // 4 Zerglings + 1 Lurker at enemy main (140,140) + 1 enemy Lurker threatening own main!
        w.tick = 4032; // 3:00
        g.set_opponent(Sc2Race::Zerg);
        let nat_pos = g.nodes()[1].pos;
        let emain_pos = g.nodes()[2].pos;
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 59,
                x: nat_pos.0,
                y: nat_pos.1,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for ptag in 10..22 {
            w.allies.insert(
                ptag,
                Unit {
                    tag: ptag,
                    kind: 84,
                    x: nat_pos.0 + 1.0,
                    y: nat_pos.1,
                    health: 40.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(
            30,
            Unit {
                tag: 30,
                kind: 66, // Cannon (150)
                x: nat_pos.0 + 2.0,
                y: nat_pos.1,
                health: 300.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            31,
            Unit {
                tag: 31,
                kind: 495, // Oracle (300, mobile harass)
                x: nat_pos.0,
                y: nat_pos.1 + 1.0,
                health: 160.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            32,
            Unit {
                tag: 32,
                kind: 4, // Colossus (500, siege heavy)
                x: nat_pos.0,
                y: nat_pos.1 - 1.0,
                health: 350.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Unit 33 stands at natural on tick 4032 and dies on tick 4100.
        w.allies.insert(
            33,
            Unit {
                tag: 33,
                kind: 74,
                x: nat_pos.0 + 3.0,
                y: nat_pos.1,
                health: 160.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        g.observe(&w, &data, &structures);

        w.tick = 4100;
        w.allies.remove(&33);
        w.dead_units = vec![33];
        // Enemy base at emain_pos: Hatchery (86), 8 Drones (104), Spine (98), 4 Zerglings (105=25 each => 100), 1 Lurker (502=300)
        w.enemies.insert(
            500,
            Unit {
                tag: 500,
                kind: 86,
                x: emain_pos.0,
                y: emain_pos.1,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for dtag in 501..509 {
            w.enemies.insert(
                dtag,
                Unit {
                    tag: dtag,
                    kind: 104,
                    x: emain_pos.0 + 1.0,
                    y: emain_pos.1,
                    health: 40.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.enemies.insert(
            520,
            Unit {
                tag: 520,
                kind: 98,
                x: emain_pos.0 + 2.0,
                y: emain_pos.1,
                health: 300.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for ltag in 530..534 {
            w.enemies.insert(
                ltag,
                Unit {
                    tag: ltag,
                    kind: 105,
                    x: emain_pos.0 - 2.0,
                    y: emain_pos.1,
                    health: 35.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.enemies.insert(
            540,
            Unit {
                tag: 540,
                kind: 502,
                x: emain_pos.0,
                y: emain_pos.1 - 2.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Enemy threat at own main (20,20): 1 Lurker (300)
        w.enemies.insert(
            541,
            Unit {
                tag: 541,
                kind: 502,
                x: 24.0,
                y: 22.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Scan own nat so time_since_scouted == 0.0
        w.effects.push(crate::world::Effect {
            id: 6,
            positions: vec![nat_pos],
            owner: 1,
            alliance: 1,
            radius: 13.0,
        });
        g.observe(&w, &data, &structures);
        let (nf, gf, mask) = g.extract_ops_features_v3(&w, &data, &structures);

        // Verify EVERY canonical node slot on natural (node 1) and enemy main (node 2)
        assert_eq!(mask[1], 1.0);
        assert_eq!(nf[1][NF_NODE_TYPE_OWN_BASE], 1.0);
        assert_eq!(nf[1][NF_NODE_TYPE_ENEMY_BASE], 0.0);
        assert_eq!(nf[1][NF_NODE_TYPE_NEUTRAL_EXP], 0.0);
        assert_eq!(nf[1][NF_NODE_TYPE_WATCHTOWER_CHOKE], 0.0);
        assert!((nf[1][NF_DIST_OWN_MAIN] - g.nodes()[1].dist_own_main / 140.0).abs() < 1e-5);
        assert!((nf[1][NF_DIST_ENEMY_MAIN] - g.nodes()[1].dist_enemy_main / 140.0).abs() < 1e-5);
        assert!(
            (nf[1][NF_OWN_ARMY_VAL] - 800.0 / 2500.0).abs() < 1e-5,
            "Oracle(300)+Colossus(500)=800 -> slot 6 (/2500)"
        );
        assert!(
            (nf[1][NF_OWN_WORKER_CNT] - 12.0 / 24.0).abs() < 1e-5,
            "12 Probes -> slot 7 (/24)"
        );
        assert!(
            (nf[1][NF_OWN_STATIC_DEF_VAL] - 150.0 / 800.0).abs() < 1e-5,
            "1 Cannon(150) -> slot 8 (/800)"
        );
        assert!(
            nf[1][NF_MIN_DIST_OWN_ARMY] < 0.05,
            "own army right on nat -> slot 12 ~ 0"
        );
        assert_eq!(
            nf[1][NF_TIME_SINCE_SCOUTED], 0.0,
            "freshly scanned nat -> slot 14 == 0.0"
        );
        assert_eq!(
            nf[1][NF_RECENTLY_ATTACKED], 1.0,
            "own death at nat within 672L -> slot 15 == 1.0"
        );
        assert_eq!(
            nf[1][NF_IS_FORWARD_RALLY_CAND], 1.0,
            "owned natural closer to enemy -> slot 16 == 1.0"
        );
        assert!((nf[1][NF_REMAINING_MINERALS_FRAC] - 1.0).abs() < 1e-5);
        assert_eq!(
            nf[1][NF_RUNBY_EXPOSURE], 0.0,
            "own base never has runby exposure -> slot 18 == 0.0"
        );
        assert!(
            nf[1][NF_NODE_LOCAL_VAL_ADV] > 0.5,
            "slot 27 positive local adv"
        );

        assert_eq!(nf[2][NF_NODE_TYPE_ENEMY_BASE], 1.0);
        assert!(
            (nf[2][NF_SEEN_ENEMY_ARMY_VAL] - 400.0 / 2500.0).abs() < 1e-5,
            "4 Lings(100)+1 Lurker(300)=400 -> slot 9 (/2500)"
        );
        assert!(
            (nf[2][NF_SEEN_ENEMY_WORKER_CNT] - 8.0 / 24.0).abs() < 1e-5,
            "8 Drones -> slot 10 (/24)"
        );
        assert!(
            (nf[2][NF_SEEN_ENEMY_STATIC_DEF_VAL] - 100.0 / 800.0).abs() < 1e-5,
            "1 Spine(100) -> slot 11 (/800)"
        );
        assert!(
            nf[2][NF_RUNBY_EXPOSURE] > 0.4,
            "enemy base with workers and light defense has positive runby exposure in slot 18"
        );
        assert!(
            nf[5][NF_FLANK_ANGLE] > 0.7,
            "off-axis flank node (20,120) has high flank_angle_score in slot 19"
        );
        assert!(
            nf[2][NF_NODE_LOCAL_VAL_ADV] < -0.5,
            "slot 27 negative local adv"
        );

        // Verify global v3 slots 0..21
        assert_eq!(gf[GF_OWN_PROTOSS], 1.0);
        assert_eq!(gf[GF_ENEMY_ZERG], 1.0);
        assert!((gf[GF_OWN_ARMY_VAL_K] - 800.0 / 5000.0).abs() < 1e-5);
        assert!((gf[GF_SEEN_ENEMY_ARMY_VAL_K] - 700.0 / 5000.0).abs() < 1e-5);
        assert!(
            (gf[GF_HOME_THREAT_VAL_K] - 300.0 / 2000.0).abs() < 1e-5,
            "home_threat divided by 2000.0 (not 1000.0!)"
        );
        assert!((gf[GF_OWN_BASES_NORM] - 2.0 / 5.0).abs() < 1e-5);
        assert_eq!(gf[GF_DEPLETED_BASES_FRAC], 0.0);
        assert_eq!(gf[GF_ENEMY_RACE_KNOWN_FLAG], 1.0);
        assert!((gf[GF_PHASE_NORM_MAIN_STALENESS] - 1.0).abs() < 1e-5);
        assert!((gf[GF_OWN_MOBILE_HARASS_FRAC] - 300.0 / 800.0).abs() < 1e-5);
        assert!((gf[GF_OWN_SIEGE_HEAVY_FRAC] - 500.0 / 800.0).abs() < 1e-5);
        assert!((gf[GF_SEEN_ENEMY_MOBILE_HARASS_FRAC] - 100.0 / 700.0).abs() < 1e-5);
        assert!((gf[GF_SEEN_ENEMY_SIEGE_HEAVY_FRAC] - 600.0 / 700.0).abs() < 1e-5);
    }

    #[test]
    fn cleanup_sweep_targets_prioritizes_scattered_remembered_structures_and_expansions() {
        let map = open_map();
        let mut data = UnitData::default();
        for kind in [59, 60, 62, 87] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 20_000,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 20.0,
                y: 20.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Scattered Gateway + far Pylon + ignored Creep Tumor (87).
        w.enemies.insert(
            10,
            Unit {
                tag: 10,
                kind: 62,
                x: 142.0,
                y: 141.0,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.enemies.insert(
            11,
            Unit {
                tag: 11,
                kind: 60,
                x: 145.0,
                y: 80.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.enemies.insert(
            12,
            Unit {
                tag: 12,
                kind: 87,
                x: 80.0,
                y: 80.0,
                health: 50.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut history = EnemyStructureHistory::default();
        history.observe(&w, &data);
        let mut mg = MapGraph::from_initial_world(
            crate::economy::WorkerRace::Terran,
            Some(crate::transport::game::Sc2Race::Protoss),
            &w,
            &map,
        );
        mg.observe(&w, &data, &history);
        let (nf, _, _) = mg.extract_ops_features_v3(&w, &data, &history);
        let targets = mg.cleanup_sweep_targets(&nf, w.tick, &history, 4);
        assert!(targets.len() >= 2);
        assert_eq!(targets[0], (145.0, 80.0));
        assert_eq!(targets[1], (142.0, 141.0));
        assert!(
            !targets
                .iter()
                .any(|&(x, y)| (x - 80.0).hypot(y - 80.0) < 1.0),
            "Creep Tumor must not become a cleanup target"
        );
    }

    #[test]
    fn w21_ops_v4_node_and_rotation_reflection_invariant_edge_features() {
        // 1. Verify exact rotation & reflection invariance of compute_pairwise_edge_feats.
        let home = (20.0_f32, 30.0);
        let opp = (140.0_f32, 110.0);
        let nodes = vec![
            home,
            (40.0, 45.0),
            opp,
            (120.0, 95.0),
            (95.0, 40.0), // wide off-axis flank staging node
        ];
        let base = compute_pairwise_edge_feats(&nodes, home, opp);
        // Rotate every point by 90 degrees CCW: (x, y) -> (-y, x) + shift.
        let rot = |(x, y): (f32, f32)| (200.0 - y, x + 15.0);
        let nodes_rot: Vec<(f32, f32)> = nodes.iter().copied().map(rot).collect();
        let e_rot = compute_pairwise_edge_feats(&nodes_rot, rot(home), rot(opp));
        // Mirror across X axis: (x, y) -> (x, 200 - y).
        let mir = |(x, y): (f32, f32)| (x, 200.0 - y);
        let nodes_mir: Vec<(f32, f32)> = nodes.iter().copied().map(mir).collect();
        let e_mir = compute_pairwise_edge_feats(&nodes_mir, mir(home), mir(opp));
        for i in 0..nodes.len() {
            for j in 0..nodes.len() {
                for c in 0..OPS_EDGE_FEAT_DIM_V4 {
                    assert!(
                        (base[i][j][c] - e_rot[i][j][c]).abs() < 1e-4,
                        "rotation drift at ({i},{j},{c}): {} vs {}",
                        base[i][j][c],
                        e_rot[i][j][c]
                    );
                    assert!(
                        (base[i][j][c] - e_mir[i][j][c]).abs() < 1e-4,
                        "reflection drift at ({i},{j},{c}): {} vs {}",
                        base[i][j][c],
                        e_mir[i][j][c]
                    );
                }
            }
        }
        // Check diagonal & off-axis flank arc score.
        assert_eq!(base[0][0][EF_DIST_IJ_NORM], 0.0);
        assert_eq!(base[0][0][EF_NEIGHBOR_RING_FLAG], 0.0);
        assert_eq!(base[0][1][EF_SAME_HALF_FLAG], 1.0);
        assert_eq!(base[0][2][EF_SAME_HALF_FLAG], 0.0);
        assert_eq!(base[0][1][EF_NEIGHBOR_RING_FLAG], 1.0);

        // 2. Verify extract_ops_features_v4 populates slots 28..31 cleanly.
        let mut w = World {
            tick: 4000,
            ..Default::default()
        };
        let mut data = UnitData::default();
        for (k, structure) in [(59, true), (60, true), (62, true), (74, false)] {
            data.units.insert(
                k,
                crate::world::UnitType {
                    mineral_cost: 125,
                    vespene_cost: 50,
                    structure,
                    ground_range: if structure { 0.0 } else { 6.0 },
                    ..Default::default()
                },
            );
        }
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 20.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 60,
                x: 23.0,
                y: 20.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 62,
                x: 24.0,
                y: 21.0,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.enemies.insert(
            10,
            Unit {
                tag: 10,
                kind: 62,
                x: 140.0,
                y: 140.0,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut map = open_map();
        map.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        let mut history = EnemyStructureHistory::default();
        history.observe(&w, &data);
        let mut mg =
            MapGraph::from_initial_world(WorkerRace::Protoss, Some(Sc2Race::Protoss), &w, &map);
        mg.observe(&w, &data, &history);
        let (nf, _, mask, edges) = mg.extract_ops_features_v4(&w, &data, &history);
        assert!(mask[0] > 0.5);
        assert!((nf[0][NF_CREEP_OR_VISION_COVERAGE_FRAC] - 1.0 / 3.0).abs() < 1e-5);
        assert!((nf[0][NF_OWN_PRODUCTION_NEAR_NODE_NORM] - 0.25).abs() < 1e-5);
        assert_eq!(nf[2][NF_ISOLATED_ENEMY_STRUCT_FLAG], 1.0);
        assert!(nf[0][NF_PREV_10S_OWN_ARMY_CENTROID_DIST_NORM].is_finite());
        assert!(edges[0][2][EF_DIST_IJ_NORM] > 0.5);
    }

    #[test]
    fn w24_cleanup_sweep_covers_far_corner_expansions_beyond_16_map_nodes() {
        // Reproduce `end#05` (`MagannathaAIE_v2`): 16+ mineral-cluster bases (plus center +
        // 2 watchtowers) overflow `MAX_MAP_NODES = 16`, dropping the far bottom-left corner base
        // `(27, 27)`. Meanwhile 4 remembered mid-map Hatcheries must NOT starve that unvisited
        // corner base out of `cleanup_sweep_targets(..., 4)` (#689/#693).
        let mut map = open_map();
        map.start_locations = vec![(27.0, 138.0), (141.0, 38.0)];
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 22_000,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 27.0,
                y: 138.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut ntag = 100u64;
        for &(tx, ty) in &[(60.0_f32, 85.0_f32), (108.0, 85.0)] {
            w.neutral.insert(
                ntag,
                Unit {
                    tag: ntag,
                    kind: 149,
                    x: tx,
                    y: ty,
                    health: 1000.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
            ntag += 1;
        }
        let base_sites = [
            (27.0_f32, 138.0_f32),
            (55.0, 132.0),
            (141.0, 38.0),
            (113.0, 44.0),
            (32.0, 108.0),
            (60.0, 110.0),
            (84.0, 136.0),
            (112.0, 136.0),
            (136.0, 112.0),
            (138.0, 85.0),
            (110.0, 68.0),
            (84.0, 40.0),
            (56.0, 42.0),
            (54.0, 74.0),
            (112.0, 102.0),
            (27.0, 27.0), // 16th base: farthest corner -> overflows MAX_MAP_NODES = 16!
        ];
        for &(bx, by) in &base_sites {
            for k in 0..5 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: bx + (k as f32 - 2.0) * 1.1,
                        y: by,
                        mineral_contents: 1500,
                        health: 1000.0,
                        progress: 1.0,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }
        let mut mg = MapGraph::from_initial_world(
            crate::economy::WorkerRace::Zerg,
            Some(crate::transport::game::Sc2Race::Zerg),
            &w,
            &map,
        );
        assert_eq!(mg.nodes().len(), MAX_MAP_NODES);
        assert!(
            !mg.nodes()
                .iter()
                .any(|n| (n.pos.0 - 27.0).hypot(n.pos.1 - 27.0) < 8.0)
        );

        let mut history = EnemyStructureHistory::default();
        for (i, &(hx, hy)) in [
            (88.0_f32, 80.0_f32),
            (83.0, 62.0),
            (117.0, 28.0),
            (86.0, 27.0),
        ]
        .iter()
        .enumerate()
        {
            w.enemies.insert(
                500 + i as u64,
                Unit {
                    tag: 500 + i as u64,
                    kind: 86,
                    x: hx,
                    y: hy,
                    health: 1500.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        history.observe(&w, &data);
        w.enemies.clear();
        for (pos, scouted, _) in &mut mg.sweep_sites {
            if (pos.0 - 27.0).hypot(pos.1 - 27.0) >= 8.0 {
                *scouted = Some(w.tick);
            }
        }
        let (nf, _, _) = mg.extract_ops_features_v3(&w, &data, &history);
        let targets = mg.cleanup_sweep_targets(&nf, w.tick, &history, 4);
        assert_eq!(targets.len(), 4);
        assert!(
            targets
                .iter()
                .any(|&(x, y)| (x - 27.0).hypot(y - 27.0) < 5.0),
            "unvisited corner expansion (27, 27) must NOT be starved by 4 rebuilt mid-map Hatcheries: {targets:?}"
        );
    }

    #[test]
    fn map_graph_v5_fight_condition_node_features() {
        let (w_sz, h_sz) = (128u32, 128u32);
        let mut pathable = vec![1u8; (w_sz * h_sz) as usize];
        let mut terrain = vec![143u8; (w_sz * h_sz) as usize];
        // High-ground own main plateau at y < 40 (elev=159, +16 above median 143 -> +0.50).
        for y in 0..40 {
            for x in 0..w_sz {
                terrain[(y * w_sz + x) as usize] = 159;
            }
        }
        // Cliff band y=40..46 blocked except 3-tile ramp at x=24..27 sloping 157..145.
        for y in 40..46 {
            for x in 0..w_sz {
                pathable[(y * w_sz + x) as usize] = 0;
            }
            for x in 24..27 {
                pathable[(y * w_sz + x) as usize] = 1;
                terrain[(y * w_sz + x) as usize] = 159 - ((y - 39) as u8) * 2;
            }
        }
        let map = MapInfo::from_test_grids(
            w_sz,
            h_sz,
            pathable,
            Some(terrain),
            vec![(24.0, 24.0), (104.0, 104.0)],
        );

        let mut w = World {
            tick: 7_000,
            ..Default::default()
        };
        // Creep map covers enemy main around (104, 104).
        let mut creep_px = vec![0u8; (w_sz * h_sz) as usize];
        for y in 90..118 {
            for x in 90..118 {
                creep_px[(y * w_sz + x) as usize] = 1;
            }
        }
        w.creep_map = crate::world::CreepMap::from_pixels(w_sz as usize, h_sz as usize, creep_px);

        let mut data = UnitData::default();
        for (uid, mc, vc, structure) in [
            (18u32, 400u32, 0u32, true), // CommandCenter
            (32, 150, 125, false),       // SiegeTankSieged (val=275)
            (86, 300, 0, true),          // Hatchery
            (503, 150, 150, false),      // LurkerMPBurrowed (val=300)
        ] {
            data.units.insert(
                uid,
                crate::world::UnitType {
                    mineral_cost: mc,
                    vespene_cost: vc,
                    structure,
                    food_required: if structure { 0.0 } else { 3.0 },
                    ground_range: if structure { 0.0 } else { 10.0 },
                    ..Default::default()
                },
            );
        }

        // Own CC at (24, 24) + 2 own Sieged Tanks nearby; mineral clusters at (24, 24) & (104, 104).
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 24.0,
                y: 24.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for (ti, tx) in [(2u64, 26.0_f32), (3u64, 28.0_f32)] {
            w.allies.insert(
                ti,
                Unit {
                    tag: ti,
                    kind: 32,
                    x: tx,
                    y: 24.0,
                    health: 175.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        // Natural cluster at (25, 49) (> 14t from main (24, 24) so distinct cluster, and <= 8t below ramp y=40..46).
        let mut ntag = 100u64;
        for &(bx, by) in &[(24.0_f32, 24.0_f32), (25.0, 49.0), (104.0, 104.0)] {
            for k in 0..4 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: bx + (k as f32) * 1.1,
                        y: by,
                        mineral_contents: 1500,
                        health: 1000.0,
                        progress: 1.0,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }
        // Visible enemy Hatchery + 2 burrowed Lurkers at enemy main (104, 104).
        w.enemies.insert(
            200,
            Unit {
                tag: 200,
                kind: 86,
                x: 104.0,
                y: 104.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for (ei, ex) in [(201u64, 102.0_f32), (202u64, 106.0_f32)] {
            w.enemies.insert(
                ei,
                Unit {
                    tag: ei,
                    kind: 503,
                    x: ex,
                    y: 104.0,
                    health: 200.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }

        let mut mg = MapGraph::from_initial_world(
            crate::economy::WorkerRace::Terran,
            Some(crate::transport::game::Sc2Race::Zerg),
            &w,
            &map,
        );
        let mut history = EnemyStructureHistory::default();
        history.observe(&w, &data);
        mg.observe(&w, &data, &history);

        let (nf5, _, mask, _) = mg.extract_ops_features_v5(&w, &map, &data, &history);
        assert_eq!(mask[0], 1.0);
        // Node 0 = own_main (24, 24): high ground (+0.50), off creep (0.0), 2 own Siege Tanks (550/1500).
        assert!((nf5[0][NF_NODE_ELEVATION_REL_NORM] - 0.50).abs() < 1e-4);
        assert_eq!(nf5[0][NF_ENEMY_CREEP_COVERAGE_FRAC], 0.0);
        assert!((nf5[0][NF_OWN_SIEGE_VAL_NEAR] - (550.0 / 1500.0)).abs() < 1e-4);
        assert_eq!(nf5[0][NF_SEEN_ENEMY_SIEGE_VAL_NEAR], 0.0);

        // Node 1 = own_nat near ramp (25, 36): has ramp within 8t and openness < 1.0.
        assert_eq!(nf5[1][NF_NODE_HAS_RAMP_ACCESS_FLAG], 1.0);
        assert!(nf5[1][NF_NODE_CHOKE_OPENNESS] < 0.95);

        // Node 2 = enemy_main (104, 104): low ground (0.0), full enemy creep (1.0), 2 enemy Lurkers (600/1500).
        assert!((nf5[2][NF_NODE_ELEVATION_REL_NORM] - 0.0).abs() < 1e-4);
        assert!((nf5[2][NF_ENEMY_CREEP_COVERAGE_FRAC] - 1.0).abs() < 1e-4);
        assert!((nf5[2][NF_SEEN_ENEMY_SIEGE_VAL_NEAR] - (600.0 / 1500.0)).abs() < 1e-4);
        assert_eq!(nf5[2][NF_OWN_SIEGE_VAL_NEAR], 0.0);

        // OpsPointer v6 global_feats[22..30]: TvZ -> GF_MATCHUP_TVZ == 1.0; unrevealed Random -> all 0.0.
        let (_, gf6_tvz, _, _) = mg.extract_ops_features_v6(&w, &map, &data, &history);
        assert_eq!(gf6_tvz[GF_MATCHUP_TVZ], 1.0);
        assert_eq!(
            gf6_tvz[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6]
                .iter()
                .sum::<f32>(),
            1.0
        );
        let mg_rand =
            MapGraph::from_initial_world(crate::economy::WorkerRace::Terran, None, &w, &map);
        let (_, gf6_rand, _, _) = mg_rand.extract_ops_features_v6(&w, &map, &data, &history);
        assert_eq!(
            gf6_rand[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6]
                .iter()
                .sum::<f32>(),
            0.0
        );
    }

    #[test]
    fn map_graph_v7_extracts_own_creep_spread_cluster_and_60s_trade() {
        let (w_sz, h_sz) = (128u32, 128u32);
        let map = MapInfo::from_test_grids(
            w_sz,
            h_sz,
            vec![1u8; (w_sz * h_sz) as usize],
            Some(vec![100u8; (w_sz * h_sz) as usize]),
            vec![(24.0, 24.0), (104.0, 104.0)],
        );
        let mut creep_px = vec![0u8; (w_sz * h_sz) as usize];
        for y in 10..42 {
            for x in 10..42 {
                creep_px[(y * w_sz + x) as usize] = 1;
            }
        }
        let mut w = World {
            tick: 7_000,
            creep_map: crate::world::CreepMap::from_pixels(w_sz as usize, h_sz as usize, creep_px),
            ..Default::default()
        };
        let mut data = UnitData::default();
        for (uid, mc, vc, structure) in [
            (86u32, 300u32, 0u32, true), // Hatchery
            (18, 400, 0, true),          // CommandCenter
            (106, 100, 0, false),        // Overlord (vision only)
            (110, 75, 25, false),        // Roach (val=100)
            (48, 50, 0, false),          // Marine (val=50)
        ] {
            data.units.insert(
                uid,
                crate::world::UnitType {
                    mineral_cost: mc,
                    vespene_cost: vc,
                    structure,
                    food_required: if structure || uid == 106 { 0.0 } else { 2.0 },
                    ground_range: if structure || uid == 106 { 0.0 } else { 4.0 },
                    ..Default::default()
                },
            );
        }
        // Own Hatchery at (24,24), 2 Overlords near (24,24), 2 Roaches on creep at (20,24) & (28,24),
        // plus 1 Roach off creep at (90,90) and 2 enemy Marines at (100,104) & (108,104).
        let add_u = |m: &mut HashMap<u64, Unit>, tag: u64, kind: u32, x: f32, y: f32| {
            m.insert(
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
        add_u(&mut w.allies, 1, 86, 24.0, 24.0);
        add_u(&mut w.allies, 2, 106, 26.0, 24.0);
        add_u(&mut w.allies, 3, 106, 22.0, 24.0);
        add_u(&mut w.allies, 10, 110, 20.0, 24.0);
        add_u(&mut w.allies, 11, 110, 28.0, 24.0);
        add_u(&mut w.allies, 12, 110, 90.0, 90.0);
        add_u(&mut w.enemies, 20, 18, 104.0, 104.0);
        add_u(&mut w.enemies, 21, 48, 100.0, 104.0);
        add_u(&mut w.enemies, 22, 48, 108.0, 104.0);
        let mut ntag = 100u64;
        for &(bx, by) in &[(24.0_f32, 24.0_f32), (104.0, 104.0)] {
            for k in 0..4 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: bx + (k as f32) * 1.1,
                        y: by,
                        mineral_contents: 1500,
                        health: 1000.0,
                        progress: 1.0,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }

        let mut mg = MapGraph::from_initial_world(
            crate::economy::WorkerRace::Zerg,
            Some(crate::transport::game::Sc2Race::Terran),
            &w,
            &map,
        );
        let mut history = EnemyStructureHistory::default();
        history.observe(&w, &data);
        mg.observe(&w, &data, &history);

        // Next step: 1 own Roach dies near own_main (val=100), 2 enemy Marines die near enemy_main (val=100).
        w.tick = 7_112;
        w.dead_units = vec![10, 21, 22];
        w.allies.remove(&10);
        w.enemies.remove(&21);
        w.enemies.remove(&22);
        mg.observe(&w, &data, &history);

        let (nf7, gf7, _, _) = mg.extract_ops_features_v7(&w, &map, &data, &history);
        // O-A: Node 0 (own_main) has full own creep coverage (1.0) and 2 Overlords (2/3 vision).
        assert!((nf7[0][NF_OWN_CREEP_COVERAGE_FRAC] - 1.0).abs() < 1e-4);
        assert!((nf7[0][NF_OWN_VISION_ONLY_NORM] - (2.0 / 3.0)).abs() < 1e-4);
        assert_eq!(nf7[2][NF_OWN_CREEP_COVERAGE_FRAC], 0.0);
        // Global O-A: 1 of 2 remaining Roaches (100 of 200 val) is on own creep -> 0.5.
        assert!((gf7[GF_OWN_ARMY_ON_CREEP_FRAC] - 0.5).abs() < 1e-4);
        assert!(gf7[GF_OWN_CREEP_FORWARD_REACH_NORM] > 0.05);

        // O-B: local spread helper exact RMS test (two equal-value units 8t apart -> radius 4.0 -> 0.4).
        let sp = local_spread_radius_norm(&[(20.0, 24.0, 100.0), (28.0, 24.0, 100.0)]);
        assert!((sp - 0.4).abs() < 1e-5);
        // Cluster stats: cohesion in (0, 1], span in [0, 1.2].
        assert!((0.4..=1.0).contains(&gf7[GF_OWN_ARMY_COHESION_FRAC]));
        assert!((0.0..=1.2).contains(&gf7[GF_OWN_ARMY_MAP_SPAN_NORM]));

        // O-C: Node 0 lost 100 own (0 opp); Node 2 killed 100 opp (0 own); global net trade = 0.0.
        assert!((nf7[0][NF_NODE_OWN_LOSS_60S] - (100.0 / 1500.0)).abs() < 1e-5);
        assert!(nf7[0][NF_NODE_NET_TRADE_60S] < 0.0);
        assert!((nf7[2][NF_NODE_OBS_ENEMY_LOSS_60S] - (100.0 / 1500.0)).abs() < 1e-5);
        assert!(nf7[2][NF_NODE_NET_TRADE_60S] > 0.0);
        assert!((gf7[GF_GLOBAL_OWN_LOSS_60S] - (100.0 / 2000.0)).abs() < 1e-5);
        assert!((gf7[GF_GLOBAL_OBS_ENEMY_LOSS_60S] - (100.0 / 2000.0)).abs() < 1e-5);
        assert!(gf7[GF_GLOBAL_NET_TRADE_60S].abs() < 1e-5);
    }
}
