//! Expressive pro-combat-v2 imitation policy runtime, front-scoped clustering,
//! angular pathability fan, masked ability casting, and deterministic squad batching.
use super::{
    ATTACK, Hazard, MOVE, Point, clear_footprint, direction, distance_sq, in_reach, opens_hazards,
    overlapping, splash, step, targetable, weapon_range, xy,
};
use crate::actions::Target;
use crate::arbitration::Intent;
use crate::perception::{FramePerception, Units, beam_active, enemy_visible, town_hall, worker};
use crate::tactics::already_attacking;
use crate::world::{MapInfo, Order, Unit, UnitData, World};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::env;
use std::f64::consts::FRAC_PI_8;
use std::fs::{File, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

pub const SCHEMA_VERSION: u32 = 2;
pub const SCHEMA_NAME: &str = "pro-combat-v2";
pub const SCHEMA_VERSION_V3: u32 = 3;
pub const SCHEMA_NAME_V3: &str = "pro-combat-v3";
pub const SCHEMA_VERSION_V4: u32 = 4;
pub const SCHEMA_NAME_V4: &str = "pro-combat-v4";
pub const SCHEMA_VERSION_V5: u32 = 5;
pub const SCHEMA_NAME_V5: &str = "pro-combat-v5";
pub const ENGAGEMENT_RADIUS: f32 = 16.0;
pub const WORKER_THREAT_RADIUS: f32 = 10.0;
pub const ALLY_LINK_RADIUS: f32 = 6.0;
pub const FRONT_GROUP_BASE: u32 = 100;
const GATHER_ABILITY: u32 = 3666;

pub const K_ENEMIES: usize = 8;
pub const K_ALLIES: usize = 8;
pub const K_NEAREST_CORE_V4: usize = 4;
pub const K_HIGH_THREAT_MAX_V4: usize = 4;
pub const HAZARD_SEARCH_MARGIN_V4: f32 = 8.0;
pub const NUM_ACTIONS: usize = 14;
pub const NUM_ABILITIES: usize = 28;
pub const MIN_ABILITIES: usize = 28;
pub const MAX_ABILITIES: usize = 64;
pub const NUM_WORKER_ACTIONS: usize = 5;
pub const WORKER_V2_FEAT_DIM: usize = 30;
pub const NUM_WORKER_V2_ACTIONS: usize = 7;
pub const WORKER_V2_H1_DIM: usize = 96;
pub const WORKER_V2_H2_DIM: usize = 64;
pub const PREV_HISTORY_LEN: usize = 3;
pub const ACTOR_FEAT_DIM: usize = 42;
pub const ACTOR_HAZARD_DIM_V4: usize = 8;
pub const ACTOR_FEAT_DIM_V4: usize = ACTOR_FEAT_DIM + ACTOR_HAZARD_DIM_V4;
pub const ACTOR_FIGHT_COND_DIM_V5: usize = 11;
pub const ACTOR_FEAT_DIM_V5: usize = ACTOR_FEAT_DIM_V4 + ACTOR_FIGHT_COND_DIM_V5;
pub const ENEMY_FEAT_DIM: usize = 16;
pub const ENEMY_FEAT_DIM_V3: usize = 18;
pub const ENEMY_FIGHT_COND_DIM_V5: usize = 2;
pub const ENEMY_FEAT_DIM_V5: usize = ENEMY_FEAT_DIM_V3 + ENEMY_FIGHT_COND_DIM_V5;
pub const ALLY_FEAT_DIM: usize = 9;
pub const WORKER_FEAT_DIM: usize = 18;
pub const UNIT_EMB_DIM: usize = 16;
pub const PREV_EMB_DIM: usize = 8;
pub const ENEMY_HIDDEN_DIM: usize = 48;
pub const MAT_HEADS: usize = 4;
pub const MAT_HEAD_DIM: usize = ENEMY_HIDDEN_DIM / MAT_HEADS;
pub const ALLY_HIDDEN_DIM: usize = 32;
pub const BACKBONE_DIM: usize = 192;
pub const HEAD_HIDDEN_DIM: usize = 128;
pub const ACT_EMB_DIM: usize = 16;
pub const MV_COND_DIM: usize = 64;
pub const VQ_ANGLE_BINS: usize = 8;
pub const VQ_STRIDE_BINS: usize = 3;
pub const VQ_NUM_BINS: usize = VQ_ANGLE_BINS * VQ_STRIDE_BINS;
pub const MAX_LOOPS_V3: usize = 4;
pub const WORKER_HIDDEN_DIM: usize = 48;
pub const LN_EPS: f32 = 1e-5;

pub const QUEEN_INJECT_ABILITY: u32 = 251;
pub const QUEEN_TUMOR_ABILITY: u32 = 1694;
pub const SPREAD_TUMOR_ABILITY: u32 = 1733;
pub const BUILD_CREEP_TUMOR_ABILITY: u32 = 3691;

const STOP_ABILITY: u32 = 4;
const HOLD_ABILITY: u32 = 18;
const HOLD_HOLD_ABILITY: u32 = 3793;
const DISRUPTOR_NOVA_KIND: u32 = 733;
const ADEPT_SHADE_KIND: u32 = 801;
const SHADE_ABILITY: u32 = 2544;
const BLINK_ABILITY: u32 = 3687;
const BLINK_COOLDOWN_LOOPS: u32 = 160;
const BLINK_POST_REENGAGE_LOOPS: u32 = 20;
const BLINK_RESCUE_STRIDE: f64 = 3.5;
const VOLLEY_COOLDOWN_LOOPS: u32 = 12;
const STIM_MARAUDER_ABILITY: u32 = 253;
const STIM_MARINE_ABILITY: u32 = 380;
const REPAIR_ABILITY: u32 = 316;
const REVELATION_ABILITY: u32 = 2146;
const NEURAL_PARASITE_ABILITY: u32 = 249;
const TRANSFUSE_ABILITY: u32 = 1664;
const FUNGAL_ABILITY: u32 = 74;
const FORCE_FIELD_ABILITY: u32 = 1526;
const PSI_STORM_ABILITY: u32 = 1036;
const EMP_ABILITY: u32 = 1628;
const CORROSIVE_BILE_ABILITY: u32 = 2338;
const KD8_CHARGE_ABILITY: u32 = 2588;
const BLINDING_CLOUD_ABILITY: u32 = 2063;
const GUARDIAN_SHIELD_ABILITY: u32 = 76;
const GRAVITON_BEAM_ABILITY: u32 = 173;
const ABDUCT_ABILITY: u32 = 2067;
const SNIPE_ABILITY: u32 = 2714;
const TRANSPORT_LOAD_ABILITY: u32 = 3668;
const TRANSPORT_UNLOAD_AT_ABILITY: u32 = 3669;
const TRANSPORT_UNLOAD_SELF_ABILITY: u32 = 3664;
const WARP_PRISM_PHASING_ABILITY: u32 = 1528;
const WARP_PRISM_TRANSPORT_ABILITY: u32 = 1530;
const BUNKER_SALVAGE_ABILITY: u32 = 32;
const INTERFERENCE_MATRIX_ABILITY: u32 = 3747;
const ANTI_ARMOR_MISSILE_ABILITY: u32 = 3753;
const AUTO_TURRET_ABILITY: u32 = 1764;
const TAC_NUKE_STRIKE_ABILITY: u32 = 1622;
const HALLUCINATE_SCOUT_ABILITY: u32 = 154;
const HALLUCINATE_COMBAT_ABILITY: u32 = 146;
const STASIS_WARD_ABILITY: u32 = 2503;
const STASIS_WARD_EMIT_ABILITY: u32 = 2505; // Live SC2 BUILD_STASISTRAP (`2503` returns NotSupported/2)
const NEXUS_RECALL_ABILITY: u32 = 3757;
const BATTERY_OVERCHARGE_ABILITY: u32 = 4107;
const VIPER_CONSUME_ABILITY: u32 = 2073;
const VIKING_ASSAULT_ABILITY: u32 = 403;
const VIKING_FIGHTER_ABILITY: u32 = 405;
const YAMATO_CANNON_ABILITY: u32 = 401;
const TACTICAL_JUMP_ABILITY: u32 = 2358;
const PRISMATIC_ALIGNMENT_ABILITY: u32 = 2393;
const CAUSTIC_SPRAY_ABILITY: u32 = 2324;
const MERGE_ARCHON_ABILITY: u32 = 1766;
const THOR_AP_MODE_ABILITY: u32 = 2362;
const THOR_NORMAL_MODE_ABILITY: u32 = 2364;
const SPAWN_LOCUSTS_ABILITY: u32 = 2704;
const LIBERATOR_AG_ABILITY: u32 = 2558;
const LIBERATOR_AA_ABILITY: u32 = 2560;
const ATTR_ARMORED: i32 = 2;
const ATTR_BIOLOGICAL: i32 = 3;
const ATTR_MECHANICAL: i32 = 4;
const ATTR_PSIONIC: i32 = 6;
const ATTR_MASSIVE: i32 = 7;
const ATTR_HEROIC: i32 = 10;
const ESCAPE_COOLDOWN_LOOPS: u32 = 12;
const CAST_COOLDOWN_LOOPS: u32 = 16;
const WORKER_ORDER_COOLDOWN_LOOPS: u32 = 12;
const STIM_FRONT_COOLDOWN_LOOPS: u32 = 12;
const STIM_SQUAD_RADIUS: f64 = 8.0;
const SIEGED_RETARGET_MAX_COOLDOWN: f32 = 6.0;
const BATCH_POINT_TOLERANCE: f64 = 6.0;
const BATCH_UNIT_RADIUS: f64 = 8.0;
const BATCH_COS_THRESHOLD: f64 = 0.82;
const DEDUP_POINT_TOLERANCE: f64 = 3.5;
const DEDUP_COS_THRESHOLD: f64 = 0.85;
const ROUTINE_SAME_ABILITY_COOLDOWN: u32 = 16;
const ROUTINE_SWITCH_COOLDOWN: u32 = 14;
const ROUTINE_PHASE_LOOPS: u32 = 16;
const ROUTINE_ACT_THRESHOLD: f32 = 0.55;
const ROUTINE_ACTIVE_INTERVAL: u32 = 24;
const STALE_ORDER_REFRESH_LOOPS: u32 = 48;
const AOE_DEDUP_MEMORY_LOOPS: u32 = 64;
const SAMPLE_EPOCH_LOOPS: u32 = 20;
const STOCHASTIC_SAME_ABILITY_COOLDOWN: u32 = 24;
const STOCHASTIC_SWITCH_COOLDOWN: u32 = 20;
const STOCHASTIC_ROUTINE_PHASE_LOOPS: u32 = 20;
const STOCHASTIC_SAMPLE_EPOCH_LOOPS: u32 = 32;
const DISTANT_ROUTE_RADIUS: f64 = 20.0;
const MAX_ROUTINE_PROPOSALS_PER_FRONT: usize = 2;
const STOCHASTIC_MAX_ROUTINE_PROPOSALS_PER_FRONT: usize = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Cadence {
    epoch_loops: u32,
    same_ability_cooldown: u32,
    switch_cooldown: u32,
    phase_loops: u32,
    max_routine_per_front: usize,
}

impl Cadence {
    fn for_temperature(temperature: f32) -> Self {
        if temperature.is_finite() && temperature > 1e-4 {
            Self {
                epoch_loops: STOCHASTIC_SAMPLE_EPOCH_LOOPS,
                same_ability_cooldown: STOCHASTIC_SAME_ABILITY_COOLDOWN,
                switch_cooldown: STOCHASTIC_SWITCH_COOLDOWN,
                phase_loops: STOCHASTIC_ROUTINE_PHASE_LOOPS,
                max_routine_per_front: STOCHASTIC_MAX_ROUTINE_PROPOSALS_PER_FRONT,
            }
        } else {
            Self {
                epoch_loops: SAMPLE_EPOCH_LOOPS,
                same_ability_cooldown: ROUTINE_SAME_ABILITY_COOLDOWN,
                switch_cooldown: ROUTINE_SWITCH_COOLDOWN,
                phase_loops: ROUTINE_PHASE_LOOPS,
                max_routine_per_front: MAX_ROUTINE_PROPOSALS_PER_FRONT,
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CombatPolicy {
    #[default]
    Default,
    ProImitation,
    ProHybrid,
}

impl CombatPolicy {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "default" => Ok(Self::Default),
            "pro-imitation" | "pro_imitation" | "imitation" => Ok(Self::ProImitation),
            "pro-hybrid" | "pro_hybrid" | "hybrid" => Ok(Self::ProHybrid),
            other => Err(format!(
                "invalid combat policy '{other}' (expected default, pro-imitation, or pro-hybrid)"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::ProImitation => "pro-imitation",
            Self::ProHybrid => "pro-hybrid",
        }
    }

    pub fn is_active(self) -> bool {
        self != Self::Default
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ProPolicyConfig {
    pub policy: CombatPolicy,
    pub weights_path: Option<PathBuf>,
    pub log_path: Option<PathBuf>,
    pub temperature: f32,
    pub seed: u64,
}

impl Default for ProPolicyConfig {
    fn default() -> Self {
        Self {
            policy: CombatPolicy::Default,
            weights_path: None,
            log_path: None,
            temperature: 0.0,
            seed: 0,
        }
    }
}

impl ProPolicyConfig {
    /// Resolve runtime config with precedence: CLI flag > environment variable > compile-time default.
    pub fn resolve(
        cli_policy: Option<CombatPolicy>,
        cli_weights: Option<PathBuf>,
        cli_log_path: Option<PathBuf>,
        cli_temperature: Option<f32>,
        cli_seed: Option<u64>,
    ) -> Result<Self, String> {
        let policy = if let Some(p) = cli_policy {
            p
        } else if let Ok(raw) = env::var("MOTHMAN_COMBAT_POLICY")
            && !raw.trim().is_empty()
        {
            CombatPolicy::parse(&raw)?
        } else if cfg!(feature = "pro-hybrid") {
            CombatPolicy::ProHybrid
        } else if cfg!(feature = "pro-sparring") {
            CombatPolicy::ProImitation
        } else {
            CombatPolicy::Default
        };

        let weights_path = cli_weights.or_else(|| {
            env::var_os("MOTHMAN_PRO_WEIGHTS")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
        });

        let log_path = cli_log_path.or_else(|| {
            env::var_os("MOTHMAN_PRO_LOG_PATH")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
        });

        let temperature = if let Some(t) = cli_temperature {
            t
        } else if let Ok(raw) = env::var("MOTHMAN_PRO_TEMPERATURE")
            && !raw.trim().is_empty()
        {
            raw.trim()
                .parse::<f32>()
                .map_err(|_| format!("invalid MOTHMAN_PRO_TEMPERATURE: {raw}"))?
        } else {
            0.0
        };
        if !temperature.is_finite() || temperature < 0.0 {
            return Err(format!(
                "pro policy temperature must be finite and >= 0, got {temperature}"
            ));
        }

        let seed = if let Some(s) = cli_seed {
            s
        } else if let Ok(raw) = env::var("MOTHMAN_PRO_SEED")
            && !raw.trim().is_empty()
        {
            raw.trim()
                .parse::<u64>()
                .map_err(|_| format!("invalid MOTHMAN_PRO_SEED: {raw}"))?
        } else {
            0
        };

        Ok(Self {
            policy,
            weights_path,
            log_path,
            temperature,
            seed,
        })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct FrontCluster {
    pub tags: Vec<u64>,
    pub center: (f32, f32),
}

/// Partition live combat units into active local combat fronts BEFORE global strategic routing.
/// Any unit seeing a visible enemy within `ENGAGEMENT_RADIUS` (or weapon reach + 4) seeds a front;
/// allies connected within `ALLY_LINK_RADIUS` join the same local front.
pub fn active_front_clusters(world: &World, data: &UnitData, units: &[u64]) -> Vec<FrontCluster> {
    active_front_clusters_for_policy(world, data, units, CombatPolicy::ProImitation)
}

/// Policy-aware front clustering. `ProImitation` preserves full drill reactivity on any visible
/// enemy; `ProHybrid` adds full-game ladder safety guards so lone enemy scout workers, unarmed
/// or lifted buildings, and lone scouting Overlords/Observers never hijack opening wall guards,
/// Queens, or base-cleanup waves from `Operations`.
pub fn active_front_clusters_for_policy(
    world: &World,
    data: &UnitData,
    units: &[u64],
    policy: CombatPolicy,
) -> Vec<FrontCluster> {
    let hybrid_guards = policy == CombatPolicy::ProHybrid;
    let mut visible_enemies: Vec<&Unit> = world
        .enemies
        .values()
        .filter(|e| {
            e.tag != 0
                && e.health > 0.0
                && !e.hallucination
                && e.cloak != 1
                && !world.dead_units.contains(&e.tag)
                && enemy_visible(world, e)
        })
        .collect();
    if visible_enemies.is_empty() || units.is_empty() {
        return Vec::new();
    }
    visible_enemies.sort_unstable_by_key(|e| e.tag);

    let enemies: Vec<&Unit> = if hybrid_guards {
        let enemy_workers: Vec<&Unit> = visible_enemies
            .iter()
            .copied()
            .filter(|e| worker(e))
            .collect();
        let enemy_halls: Vec<&Unit> = visible_enemies
            .iter()
            .copied()
            .filter(|e| town_hall(e, world) && !e.flying && !e.lifted())
            .collect();
        visible_enemies
            .iter()
            .copied()
            .filter(|e| {
                if worker(e) {
                    // Ignore 1-2 lone scouting workers far from any enemy TownHall; trigger on
                    // worker rushes (>= 3 clustered workers) or enemy miners near a TownHall.
                    let nearby_workers = enemy_workers
                        .iter()
                        .filter(|w| distance_sq(xy(e), xy(w)) <= 144.0)
                        .count();
                    let near_enemy_hall = enemy_halls
                        .iter()
                        .any(|h| distance_sq(xy(e), xy(h)) <= 144.0);
                    nearby_workers >= 3 || near_enemy_hall
                } else if town_hall(e, world) && !e.flying && !e.lifted() {
                    // Allow a local front to sweep behind a grounded enemy TownHall only while
                    // its adjacent mineral line is still fogged (uncovering hidden workers);
                    // once explored with 0 workers left, release cleanly to Operations.
                    mineral_line_centroid_for_hall(world, e)
                        .is_some_and(|(mx, my)| world.visibility(mx as f32, my as f32) != Some(2))
                } else {
                    is_hybrid_combat_seed_enemy(e, data)
                }
            })
            .collect()
    } else {
        visible_enemies
    };
    if enemies.is_empty() {
        return Vec::new();
    }

    let friendly_halls: Vec<Point> = if hybrid_guards {
        world
            .allies
            .values()
            .filter(|u| town_hall(u, world))
            .map(xy)
            .collect()
    } else {
        Vec::new()
    };

    let mut members: Vec<&Unit> = units
        .iter()
        .filter_map(|tag| world.allies.get(tag))
        .filter(|u| {
            u.tag != 0
                && u.health > 0.0
                && !u.hallucination
                && !u.lifted()
                && !crate::perception::in_stasis(u)
                && !world.dead_units.contains(&u.tag)
                && (!hybrid_guards || !is_queen_busy_with_macro(u))
        })
        .collect();
    members.sort_unstable_by_key(|u| u.tag);
    members.dedup_by_key(|u| u.tag);
    if members.is_empty() {
        return Vec::new();
    }

    let n = members.len();
    let mut is_seed = vec![false; n];
    let mut queen_allowed = vec![true; n];
    for (idx, unit) in members.iter().enumerate() {
        // Under ProHybrid, pure utility detectors and empty transports (Observer 82, Overseer 129,
        // empty Overlord Transport 893) never seed a solo front without armed allies.
        // A loaded Overlord Transport (`cargo_space_taken > 0`) carries live combat payload and
        // MUST seed a front so it still unloads over target workers if escorts fall (#728).
        if hybrid_guards
            && (matches!(unit.kind, 82 | 129) || (unit.kind == 893 && unit.cargo_space_taken == 0))
        {
            continue;
        }
        // Under ProHybrid, Queens (126) only join a front when a real combat threat is within
        // 12t of the Queen, threatening her home base within 14t, or she has >=50 energy with
        // an injured high-HP biological ally within 9t while combat enemies are within 16t.
        if hybrid_guards && unit.kind == 126 {
            let up = xy(unit);
            let close_threat = enemies.iter().any(|e| distance_sq(up, xy(e)) <= 144.0);
            let base_threat = friendly_halls.iter().any(|&hp| {
                distance_sq(up, hp) <= 196.0
                    && enemies.iter().any(|e| distance_sq(hp, xy(e)) <= 196.0)
            });
            let transfuse_ally_near = unit.energy >= 50.0
                && enemies.iter().any(|e| distance_sq(up, xy(e)) <= 256.0)
                && world.allies.values().any(|a| {
                    a.tag != unit.tag
                        && a.health > 0.0
                        && !a.hallucination
                        && !world.dead_units.contains(&a.tag)
                        && distance_sq(up, xy(a)) <= 81.0
                        && a.health_max >= 100.0
                        && a.health_max - a.health >= 25.0
                        && data
                            .units
                            .get(&a.kind)
                            .is_none_or(|k| k.race == 2 || !k.structure)
                });
            queen_allowed[idx] = close_threat || base_threat || transfuse_ally_near;
            is_seed[idx] = queen_allowed[idx];
            continue;
        }
        let weapon_span = data
            .units
            .get(&unit.kind)
            .map_or(0.0_f32, |k| k.ground_range.max(k.air_range) + 4.0);
        let radius = ENGAGEMENT_RADIUS.max(weapon_span);
        let r2 = f64::from(radius).powi(2);
        let up = xy(unit);
        is_seed[idx] = enemies.iter().any(|e| distance_sq(up, xy(e)) <= r2);
    }

    let link_r2 = f64::from(ALLY_LINK_RADIUS).powi(2);
    let mut visited = vec![false; n];
    let mut clusters = Vec::new();
    for start in 0..n {
        if visited[start] || !is_seed[start] {
            continue;
        }
        visited[start] = true;
        let mut queue = VecDeque::from([start]);
        let mut group = Vec::new();
        while let Some(cur) = queue.pop_front() {
            group.push(cur);
            let p = xy(members[cur]);
            for next in 0..n {
                if !visited[next]
                    && queen_allowed[next]
                    && distance_sq(p, xy(members[next])) <= link_r2
                {
                    visited[next] = true;
                    queue.push_back(next);
                }
            }
        }
        let mut tags: Vec<u64> = group.iter().map(|&i| members[i].tag).collect();
        tags.sort_unstable();
        let count = group.len() as f32;
        let (sx, sy) = group.iter().fold((0.0_f32, 0.0_f32), |(ax, ay), &i| {
            (ax + members[i].x, ay + members[i].y)
        });
        clusters.push(FrontCluster {
            tags,
            center: (sx / count, sy / count),
        });
    }
    clusters.sort_unstable_by_key(|c| c.tags[0]);
    clusters
}

fn is_unarmed_structure(unit: &Unit, data: &UnitData) -> bool {
    data.units.get(&unit.kind).is_some_and(|k| {
        k.structure
            && k.ground_range <= 0.0
            && k.air_range <= 0.0
            && !matches!(unit.kind, 24 | 25 | 95 | 142 | 491 | 732 | 1910)
    })
}

fn is_passive_non_threat(unit: &Unit) -> bool {
    // Passive utility/scouts/non-threats: Changelings 12-17, Observer 82, Creep Tumor 87/137/139,
    // Egg 103, Overlord 106, Overseer 129, Larva 151, Cocoon/utility 892/1911, Overseer Siege 1912.
    // Overlord Transport (893) is intentionally excluded because it can carry an army drop.
    matches!(
        unit.kind,
        12 | 13
            | 14
            | 15
            | 16
            | 17
            | 82
            | 87
            | 103
            | 106
            | 129
            | 137
            | 139
            | 151
            | 892
            | 1911
            | 1912
    )
}

fn mineral_line_centroid_for_hall(world: &World, hall: &Unit) -> Option<Point> {
    let hp = xy(hall);
    let mut sum_x = 0.0_f64;
    let mut sum_y = 0.0_f64;
    let mut count = 0usize;
    for patch in world.neutral.values() {
        if patch.mineral_contents > 0 && distance_sq(hp, xy(patch)) <= 110.25 {
            sum_x += f64::from(patch.x);
            sum_y += f64::from(patch.y);
            count += 1;
        }
    }
    if count == 0 {
        return None;
    }
    let inv = 1.0 / (count as f64);
    Some((sum_x * inv, sum_y * inv))
}

fn is_hybrid_combat_seed_enemy(enemy: &Unit, data: &UnitData) -> bool {
    if is_passive_non_threat(enemy) {
        return false;
    }
    !is_unarmed_structure(enemy, data)
}

fn is_queen_busy_with_macro(unit: &Unit) -> bool {
    unit.kind == 126
        && unit.orders.first().is_some_and(|o| {
            matches!(
                o.ability,
                169 | QUEEN_INJECT_ABILITY
                    | QUEEN_TUMOR_ABILITY
                    | SPREAD_TUMOR_ABILITY
                    | BUILD_CREEP_TUMOR_ABILITY
            )
        })
}

/// Active-front unit tags that have combat abilities worth querying via SC2 `available_abilities`.
pub fn caster_query_tags(world: &World, tags: &[u64]) -> Vec<u64> {
    let mut out: Vec<u64> = tags
        .iter()
        .copied()
        .filter(|tag| {
            world.allies.get(tag).is_some_and(|u| {
                u.health > 0.0
                    && !u.hallucination
                    && !u.lifted()
                    && match u.kind {
                        56 | 75 | 77 | 126 => u.energy >= 50.0,
                        111 => u.energy >= 75.0,
                        495 => u.energy >= 25.0,
                        9 | 24 | 32 | 33 | 34 | 35 | 48 | 49 | 50 | 51 | 52 | 54 | 55 | 57 | 59
                        | 74 | 76 | 78 | 80 | 81 | 105 | 107 | 110 | 112 | 115 | 117 | 118
                        | 119 | 127 | 136 | 311 | 493 | 494 | 498 | 499 | 500 | 502 | 503 | 688
                        | 689 | 690 | 691 | 692 | 694 | 734 | 893 => true,
                        _ => false,
                    }
            })
        })
        .collect();
    out.sort_unstable();
    out.dedup();
    out
}

/// Resolve a movement vector using an angular pathability fan `[0, +/-22.5, +/-45, +/-67.5 deg]`,
/// falling back to `0.6 * stride` if full stride is blocked. Does not clamp to weapon range.
pub(super) fn resolve_move_destination(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    angle: f64,
    stride: f64,
    hazards: &[Hazard],
) -> Option<Point> {
    let start = xy(unit);
    let stride = stride.clamp(0.5, 20.0);
    if unit.flying {
        let dest = step(start, angle, stride);
        let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
        let x = dest.0.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
        let y = dest.1.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
        return Some((x, y));
    }
    let cliff_jumper = matches!(unit.kind, 4 | 49);
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let offsets = [0, 1, -1, 2, -2, 3, -3];
    for scale in [1.0, 0.6] {
        let len = (stride * scale).max(0.5);
        for offset in offsets {
            let dest = step(start, angle + f64::from(offset) * FRAC_PI_8, len);
            let in_bounds = dest.0 >= f64::from(lo_x) + 1.0
                && dest.0 <= f64::from(hi_x) - 1.0
                && dest.1 >= f64::from(lo_y) + 1.0
                && dest.1 <= f64::from(hi_y) - 1.0;
            if !in_bounds {
                continue;
            }
            // Cliff-jumpers (Reaper 49, Colossus 4) can traverse cliff edges onto any
            // pathable landing tile without requiring straight-line ground walkability.
            let traversable = if cliff_jumper {
                map.pathable(dest.0 as f32, dest.1 as f32)
            } else {
                map.walkable(start, dest)
            };
            if traversable
                && clear_footprint(world, data, dest)
                && (hazards.is_empty()
                    || overlapping(unit, hazards)
                    || opens_hazards(start, dest, unit, hazards))
            {
                return Some(dest);
            }
        }
    }
    None
}

#[derive(Clone, Debug)]
pub struct UnitDecision {
    pub tag: u64,
    pub kind: u32,
    pub ability: u32,
    pub target: Target,
    pub intent: Intent,
    /// Unit-length desired direction for `MOVE` batch compatibility, if applicable.
    pub move_dir: Option<(f64, f64)>,
}

/// Typed partition of unit decisions that makes Invariant #4 (B1) structurally
/// enforceable at compile time: ONLY `ATTACK` and `MOVE` point orders can ever
/// construct `BatchablePoint` and enter centroid-averaging `point_groups`.
/// Every other point-targeted ability unconditionally becomes `ExactPointSpell`.
pub(crate) enum BatchOrder {
    NoTarget {
        ability: u32,
    },
    UnitTarget {
        ability: u32,
        target_tag: u64,
    },
    ExactPointSpell {
        ability: u32,
        x: f32,
        y: f32,
    },
    BatchablePoint {
        ability: u32,
        x: f32,
        y: f32,
        move_dir: Option<(f64, f64)>,
    },
}

impl BatchOrder {
    pub(crate) fn classify(ability: u32, target: Target, move_dir: Option<(f64, f64)>) -> Self {
        match target {
            Target::None => Self::NoTarget { ability },
            Target::Unit(target_tag) => Self::UnitTarget {
                ability,
                target_tag,
            },
            Target::Point { x, y } => {
                if matches!(ability, ATTACK | MOVE) {
                    Self::BatchablePoint {
                        ability,
                        x,
                        y,
                        move_dir,
                    }
                } else {
                    Self::ExactPointSpell { ability, x, y }
                }
            }
        }
    }
}

/// Deterministically batch compatible per-unit decisions into squad-level commands
/// to match pro box/control-group EPM and APM cadence.
pub fn batch_proposals(
    world: &World,
    map: &MapInfo,
    mut decisions: Vec<UnitDecision>,
) -> Vec<super::Proposal> {
    decisions.sort_unstable_by_key(|d| d.tag);
    let mut exact = BTreeMap::<(u8, u32, u64), (Intent, Target, Vec<u64>)>::new();
    let mut exact_points: Vec<super::Proposal> = Vec::new();
    let mut point_groups: Vec<PointBucket> = Vec::new();
    let unit_radius_sq = BATCH_UNIT_RADIUS * BATCH_UNIT_RADIUS;
    let point_tol_sq = BATCH_POINT_TOLERANCE * BATCH_POINT_TOLERANCE;

    for d in decisions {
        let intent_key = match d.intent {
            Intent::Escape => 0,
            Intent::ReadyShot => 1,
            Intent::Routine => 2,
            Intent::Reinforce => 3,
            Intent::Production => 4,
            Intent::Queue => 5,
        };
        match BatchOrder::classify(d.ability, d.target, d.move_dir) {
            BatchOrder::NoTarget { ability } => {
                exact
                    .entry((intent_key, ability, 0))
                    .or_insert_with(|| (d.intent, Target::None, Vec::new()))
                    .2
                    .push(d.tag);
            }
            BatchOrder::UnitTarget {
                ability,
                target_tag,
            } => {
                exact
                    .entry((intent_key, ability, target_tag))
                    .or_insert_with(|| (d.intent, Target::Unit(target_tag), Vec::new()))
                    .2
                    .push(d.tag);
            }
            BatchOrder::ExactPointSpell { ability, x, y } => {
                exact_points.push(super::Proposal {
                    tags: vec![d.tag],
                    order: Order::point(ability, x, y),
                    intent: d.intent,
                });
            }
            BatchOrder::BatchablePoint {
                ability,
                x,
                y,
                move_dir,
            } => {
                let p = (f64::from(x), f64::from(y));
                let unit_pos = world.allies.get(&d.tag).map_or(p, xy);
                let compatible = point_groups.iter_mut().find(|bucket| {
                    if bucket.intent_key != intent_key || bucket.ability != ability {
                        return false;
                    }
                    let units_near = distance_sq(bucket.unit_anchor, unit_pos) <= unit_radius_sq;
                    let points_near = distance_sq(bucket.anchor, p) <= point_tol_sq;
                    let dir_aligned = match (bucket.dir, move_dir) {
                        (Some((bx, by)), Some((dx, dy))) => {
                            bx * dx + by * dy >= BATCH_COS_THRESHOLD
                        }
                        (None, None) => points_near,
                        _ => false,
                    };
                    units_near && dir_aligned
                });
                if let Some(bucket) = compatible {
                    bucket.tags.push(d.tag);
                    bucket.sum_x += p.0;
                    bucket.sum_y += p.1;
                } else {
                    point_groups.push(PointBucket {
                        intent_key,
                        intent: d.intent,
                        ability,
                        unit_anchor: unit_pos,
                        anchor: p,
                        sum_x: p.0,
                        sum_y: p.1,
                        dir: move_dir,
                        tags: vec![d.tag],
                    });
                }
            }
        }
    }

    let mut proposals = Vec::new();
    for ((_, ability, _), (intent, target, mut tags)) in exact {
        tags.sort_unstable();
        // SC2 requires at least 2 Templars in one UnitCommand for MorphArchon (1766).
        if ability == MERGE_ARCHON_ABILITY && tags.len() < 2 {
            continue;
        }
        let order = match target {
            Target::None => Order::none(ability),
            Target::Unit(target) => Order::unit(ability, target),
            Target::Point { x, y } => Order::point(ability, x, y),
        };
        proposals.push(super::Proposal {
            tags,
            order,
            intent,
        });
    }
    proposals.extend(exact_points);
    for mut bucket in point_groups {
        bucket.tags.sort_unstable();
        let count = bucket.tags.len() as f64;
        let centroid = (bucket.sum_x / count, bucket.sum_y / count);
        let point = if bucket.tags.len() == 1 {
            bucket.anchor
        } else if bucket.ability == MOVE {
            let all_walkable = bucket.tags.iter().all(|tag| {
                world
                    .allies
                    .get(tag)
                    .is_some_and(|u| u.flying || map.walkable(xy(u), centroid))
            });
            if all_walkable {
                centroid
            } else {
                bucket.anchor
            }
        } else if map.pathable(centroid.0 as f32, centroid.1 as f32) {
            centroid
        } else {
            bucket.anchor
        };
        proposals.push(super::Proposal {
            tags: bucket.tags,
            order: Order::point(bucket.ability, point.0 as f32, point.1 as f32),
            intent: bucket.intent,
        });
    }
    proposals
}

struct PointBucket {
    intent_key: u8,
    intent: Intent,
    ability: u32,
    unit_anchor: Point,
    anchor: Point,
    sum_x: f64,
    sum_y: f64,
    dir: Option<(f64, f64)>,
    tags: Vec<u64>,
}

pub fn throttle_front_proposals(
    proposals: Vec<super::Proposal>,
    max_routine: usize,
) -> Vec<super::Proposal> {
    let mut high = Vec::new();
    let mut routine = Vec::new();
    for p in proposals {
        let is_spell = !matches!(
            p.order.ability,
            ATTACK | 3674 | MOVE | 3794 | HOLD_ABILITY | HOLD_HOLD_ABILITY | STOP_ABILITY
        );
        if is_spell || p.intent == Intent::Escape {
            high.push(p);
        } else {
            routine.push(p);
        }
    }
    let intent_priority = |intent: Intent| -> u8 {
        match intent {
            Intent::ReadyShot => 0,
            _ => 1,
        }
    };
    routine.sort_by(|a, b| {
        intent_priority(a.intent)
            .cmp(&intent_priority(b.intent))
            .then_with(|| b.tags.len().cmp(&a.tags.len()))
            .then_with(|| a.tags.first().cmp(&b.tags.first()))
            .then_with(|| a.order.ability.cmp(&b.order.ability))
    });
    // Preserve ReadyShot > Routine strict ordering, while preventing multiple small ReadyShot
    // proposals from starving a large (>= 3 unit) squad Routine order when max_routine >= 2.
    if max_routine >= 2 && routine.len() > max_routine {
        let kept_all_ready = routine[..max_routine]
            .iter()
            .all(|p| p.intent == Intent::ReadyShot);
        if kept_all_ready
            && let Some(squad_idx) = routine[max_routine..]
                .iter()
                .position(|p| p.intent != Intent::ReadyShot && p.tags.len() >= 3)
        {
            let squad = routine.remove(max_routine + squad_idx);
            routine.truncate(max_routine - 1);
            routine.push(squad);
        } else {
            routine.truncate(max_routine);
        }
    } else {
        routine.truncate(max_routine);
    }
    high.extend(routine);
    high
}

/// Deterministic argmax (temperature <= 0) or match-seeded softmax sample (temperature > 0).
pub fn deterministic_sample(
    logits: &[f32],
    temperature: f32,
    seed: u64,
    tick: u32,
    tag: u64,
) -> usize {
    if logits.is_empty() {
        return 0;
    }
    if !temperature.is_finite() || temperature <= 1e-4 {
        let mut best_i = 0;
        let mut best_v = f32::NEG_INFINITY;
        for (i, &v) in logits.iter().enumerate() {
            if v.is_finite() && v > best_v {
                best_v = v;
                best_i = i;
            }
        }
        return best_i;
    }
    let max_logit = logits
        .iter()
        .copied()
        .filter(|v| v.is_finite())
        .fold(f32::NEG_INFINITY, f32::max);
    if !max_logit.is_finite() {
        return 0;
    }
    let inv_t = f64::from(1.0 / temperature);
    let mut sum = 0.0_f64;
    let mut weights = Vec::with_capacity(logits.len());
    for &v in logits {
        let w = if v.is_finite() {
            ((f64::from(v) - f64::from(max_logit)) * inv_t).exp()
        } else {
            0.0
        };
        sum += w;
        weights.push(w);
    }
    if sum <= 0.0 || !sum.is_finite() {
        return 0;
    }
    let u = splitmix_unit(seed, tick, tag) * sum;
    let mut acc = 0.0_f64;
    for (i, w) in weights.into_iter().enumerate() {
        acc += w;
        if u <= acc {
            return i;
        }
    }
    logits.len() - 1
}

fn splitmix_unit(seed: u64, tick: u32, tag: u64) -> f64 {
    let mut z = seed
        .wrapping_add(u64::from(tick).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        .wrapping_add(tag.wrapping_mul(0xBF58_476D_1CE4_E5B9));
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^= z >> 31;
    ((z >> 11) as f64) * (1.0 / ((1_u64 << 53) as f64))
}

/// Convert raw `move_params` logits `(cos_raw, sin_raw, log_stride_raw)` in local enemy-axis
/// frame `(ux, uy)` into world-space `(dx, dy, stride)`.
pub fn decode_move_world(
    cos_raw: f32,
    sin_raw: f32,
    log_stride_raw: f32,
    ux: f64,
    uy: f64,
) -> (f64, f64, f64) {
    let c = f64::from(cos_raw);
    let s = f64::from(sin_raw);
    let norm = c.hypot(s);
    let (ca, sa) = if norm > 1e-6 {
        (c / norm, s / norm)
    } else {
        (1.0, 0.0)
    };
    let stride = f64::from(log_stride_raw.clamp(0.0, 4.0))
        .exp_m1()
        .clamp(1.0, 20.0);
    let wdx = (ca * ux - sa * uy) * stride;
    let wdy = (ca * uy + sa * ux) * stride;
    (wdx, wdy, stride)
}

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

    fn apply_into(&self, x: &[f32], out: &mut [f32]) {
        for (dst, (row, &bias)) in out.iter_mut().zip(self.w.iter().zip(&self.b)) {
            *dst = row.iter().zip(x).fold(bias, |acc, (&w, &v)| acc + w * v);
        }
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

#[derive(Clone, Debug, Deserialize)]
pub struct AbilityMeta {
    pub index: usize,
    pub name: String,
    pub target_kind: String,
    pub base75689_api_id: u32,
    pub actor_unit_ids: Vec<u32>,
    pub cast_range: f32,
    pub energy_cost: i32,
    pub upgrade_id: u32,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct RaceCalibration {
    #[serde(default)]
    pub noop_bias: f32,
    #[serde(default)]
    pub cast_bias: f32,
    #[serde(default = "default_one")]
    pub temperature: f32,
}

fn default_one() -> f32 {
    1.0
}

#[derive(Clone, Debug, Deserialize)]
struct MatWeights {
    ln: LayerNormParams,
    qkv: LinearLayer,
    proj: LinearLayer,
    tgt_ctx_gate: Vec<f32>,
}

#[derive(Clone, Copy, Debug, Default, Deserialize)]
pub struct ModelDims {
    #[serde(default)]
    pub actor_feat_dim: usize,
    #[serde(default)]
    pub enemy_feat_dim: usize,
    #[serde(default)]
    pub mat_heads: usize,
    #[serde(default)]
    pub mat_d_attn: usize,
    #[serde(default)]
    pub loop_mid_dim: usize,
    #[serde(default)]
    pub max_loops: usize,
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct AdaptiveExitConfig {
    #[serde(default)]
    pub fixedpt_eps: f32,
    #[serde(default)]
    pub kl_thresh: f32,
    #[serde(default = "default_min_loops")]
    pub min_loops: usize,
}

fn default_min_loops() -> usize {
    2
}

impl Default for AdaptiveExitConfig {
    fn default() -> Self {
        Self {
            fixedpt_eps: 0.0,
            kl_thresh: 0.0,
            min_loops: default_min_loops(),
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct VqCodebookConfig {
    pub angle_centers_rad: [f32; VQ_ANGLE_BINS],
    pub stride_centers_log: [f32; VQ_STRIDE_BINS],
    pub dtheta_max: f32,
    pub dstride_max: f32,
    pub min_stride_tiles: f32,
    pub max_stride_tiles: f32,
}

#[derive(Clone, Copy, Debug)]
pub struct DecodedVqMove {
    pub bin_idx: usize,
    pub cos_local: f32,
    pub sin_local: f32,
    pub log_stride: f32,
    pub stride_tiles: f32,
    pub world_dx: f32,
    pub world_dy: f32,
    pub move_bin_logits: [f32; VQ_NUM_BINS],
    pub move_off: [f32; VQ_NUM_BINS * 2],
}

#[derive(Clone, Debug, Deserialize)]
struct ModelWeights {
    unit_emb: Vec<Vec<f32>>,
    prev_emb: Vec<Vec<f32>>,
    enemy_fc1: LinearLayer,
    enemy_fc2: LinearLayer,
    ally_fc1: LinearLayer,
    fc0: LinearLayer,
    ln0: LayerNormParams,
    #[serde(default)]
    fc1: Option<LinearLayer>,
    #[serde(default)]
    ln1: Option<LayerNormParams>,
    #[serde(default)]
    mat: Option<MatWeights>,
    #[serde(default)]
    core_ln: Option<LayerNormParams>,
    #[serde(default)]
    core_fc1: Option<LinearLayer>,
    #[serde(default)]
    core_fc2: Option<LinearLayer>,
    #[serde(default)]
    step_emb: Option<Vec<Vec<f32>>>,
    fc2: LinearLayer,
    action_heads: [LinearLayer; 3],
    #[serde(default)]
    move_heads: Option<[LinearLayer; 3]>,
    #[serde(default)]
    act_cond_emb: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    mv_cond_fc: Option<LinearLayer>,
    #[serde(default)]
    mv_cond_ln: Option<LayerNormParams>,
    #[serde(default)]
    move_bin_heads: Option<[LinearLayer; 3]>,
    #[serde(default)]
    move_off_head: Option<LinearLayer>,
    target_q: LinearLayer,
    target_k: LinearLayer,
    target_b: LinearLayer,
    ability_head: LinearLayer,
}

#[derive(Clone, Debug, Deserialize)]
struct WorkerPolicyWeights {
    fc1: LinearLayer,
    fc2: LinearLayer,
    out: LinearLayer,
}

#[derive(Clone, Debug, Deserialize)]
struct WorkerPolicyV2Weights {
    fc1: LinearLayer,
    fc2: LinearLayer,
    out: LinearLayer,
}

#[derive(Clone, Debug, Deserialize)]
struct QHeadWeights {
    fc1: LinearLayer,
    #[serde(default)]
    loop_ln: Option<LayerNormParams>,
    #[serde(default)]
    loop_fc1: Option<LinearLayer>,
    #[serde(default)]
    loop_fc2: Option<LinearLayer>,
    #[serde(default)]
    step_emb: Option<Vec<Vec<f32>>>,
    q_bins: LinearLayer,
    #[serde(default)]
    v_bins: Option<LinearLayer>,
}

fn default_one_usize() -> usize {
    1
}

#[derive(Clone, Debug, Deserialize)]
struct QCriticWeights {
    hidden_dim: usize,
    n_bins: usize,
    v_min: f32,
    v_max: f32,
    #[serde(default = "default_one_usize")]
    loop_steps: usize,
    #[serde(default)]
    loop_mid_dim: Option<usize>,
    heads: [QHeadWeights; 3],
}

fn default_min_pro_prob() -> f32 {
    0.03
}

fn default_q_clip() -> f32 {
    1.0
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct QRerankConfig {
    pub beta: f32,
    #[serde(default)]
    pub beta_by_race: Option<[f32; 3]>,
    #[serde(default = "default_min_pro_prob")]
    pub min_pro_prob: f32,
    #[serde(default = "default_q_clip")]
    pub q_clip: f32,
    #[serde(default = "default_true")]
    pub active_only: bool,
}

impl QRerankConfig {
    pub fn beta_for_race(&self, race_idx: usize) -> f32 {
        self.beta_by_race
            .map_or(self.beta, |by_race| by_race[race_idx.min(2)])
    }
}

impl Default for QRerankConfig {
    fn default() -> Self {
        Self {
            beta: 0.0,
            beta_by_race: None,
            min_pro_prob: default_min_pro_prob(),
            q_clip: default_q_clip(),
            active_only: default_true(),
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct ProCombatBundle {
    pub schema: u32,
    pub name: String,
    #[serde(default = "default_ln_eps")]
    pub ln_eps: f32,
    #[serde(default)]
    pub actor_feat_dim: Option<usize>,
    #[serde(default)]
    pub enemy_feat_dim: Option<usize>,
    #[serde(default)]
    pub dims: Option<ModelDims>,
    #[serde(default)]
    pub adaptive_exit: Option<AdaptiveExitConfig>,
    #[serde(default)]
    pub vq_codebook: Option<VqCodebookConfig>,
    #[serde(default)]
    pub enemy_slot_policy: Option<String>,
    #[serde(default)]
    pub high_threat_unit_ids: Vec<u32>,
    pub unit_ids: Vec<u32>,
    pub unit_props: Vec<[f32; 8]>,
    pub abilities: Vec<AbilityMeta>,
    #[serde(default)]
    pub calibration: BTreeMap<String, RaceCalibration>,
    #[serde(default)]
    pub spell_thresholds: BTreeMap<String, f32>,
    weights: ModelWeights,
    #[serde(default)]
    worker_policy: Option<WorkerPolicyWeights>,
    #[serde(default)]
    worker_policy_v2: Option<WorkerPolicyV2Weights>,
    #[serde(default)]
    q_critic: Option<QCriticWeights>,
    #[serde(default)]
    pub q_rerank: Option<QRerankConfig>,
}

fn default_ln_eps() -> f32 {
    LN_EPS
}

fn default_spell_threshold(api_id: u32) -> f32 {
    match api_id {
        32 => 0.30,    // BunkerSalvage
        74 => 0.14,    // FungalGrowth
        76 => 0.055,   // GuardianShield
        140 => 0.025,  // Feedback
        146 => 0.12,   // HallucinateCombat
        154 => 0.10,   // HallucinateScout
        173 => 0.065,  // GravitonBeam
        249 => 0.10,   // NeuralParasite
        316 => 0.05,   // Repair
        388 => 0.28,   // SiegeMode
        390 => 0.55,   // Unsiege
        401 => 0.15,   // YamatoCannon
        403 => 0.22,   // VikingAssault
        405 => 0.22,   // VikingFighter
        1036 => 0.16,  // PsiStorm
        1526 => 0.11,  // ForceField
        1528 => 0.14,  // WarpPrismPhasing
        1530 => 0.25,  // WarpPrismTransport
        1622 => 0.20,  // TacNukeStrike
        1628 => 0.14,  // EMP
        1664 => 0.01,  // Transfuse
        1764 => 0.14,  // AutoTurret
        1766 => 0.25,  // MergeArchon
        2063 => 0.025, // BlindingCloud
        2067 => 0.12,  // Abduct
        2073 => 0.15,  // ViperConsume
        2116 => 0.10,  // MedivacBoost
        2146 => 0.04,  // Revelation
        2324 => 0.15,  // CausticSpray
        2338 => 0.18,  // CorrosiveBile
        2346 => 0.20,  // PurificationNova
        2350 => 0.022, // LockOn
        2358 => 0.25,  // TacticalJump
        2362 => 0.25,  // ThorModeToggle
        2375 => 0.035, // PulsarBeamOn
        2393 => 0.10,  // PrismaticAlignment
        2503 => 0.12,  // StasisWard
        2542 => 0.12,  // ParasiticBomb
        2544 => 0.032, // AdeptShade
        2558 => 0.35,  // LiberatorAG
        2560 => 0.35,  // LiberatorAA
        2588 => 0.035, // KD8Charge
        2704 => 0.10,  // SpawnLocusts
        2714 => 0.12,  // Snipe
        3661 => 0.08,  // BurrowDown
        3662 => 0.55,  // BurrowUp
        3664 => 0.12,  // TransportUnloadSelf
        3668 => 0.12,  // TransportLoad
        3669 => 0.12,  // TransportUnloadAllAt
        3675 => 0.065, // Stimpack
        3676 => 0.045, // CloakOn
        3687 => 0.22,  // Blink
        3747 => 0.14,  // InterferenceMatrix
        3753 => 0.14,  // AntiArmorMissile
        3757 => 0.25,  // NexusRecall
        4107 => 0.15,  // BatteryOvercharge
        _ => 0.15,
    }
}

#[derive(Clone, Debug)]
pub struct ForwardInput {
    pub race_idx: usize,
    pub actor_kind_idx: usize,
    pub prev_orders: [usize; PREV_HISTORY_LEN],
    pub actor_feats: [f32; ACTOR_FEAT_DIM],
    /// Strictly causal v4 nearest-active-hazard features (`actor_feats[42..50]`).
    pub actor_feats_v4: [f32; ACTOR_HAZARD_DIM_V4],
    /// Strictly causal W29 v5 fight-condition features (`actor_feats[50..61]`).
    pub actor_feats_v5: [f32; ACTOR_FIGHT_COND_DIM_V5],
    pub enemy_kind_idx: [usize; K_ENEMIES],
    pub enemy_mask: [f32; K_ENEMIES],
    pub enemy_feats: [[f32; ENEMY_FEAT_DIM]; K_ENEMIES],
    /// Live v3/v4/v5 enemy features `[16 = planned_incoming_dmg_frac, 17 = already_aoe_marked]`.
    pub enemy_feats_v3: [[f32; 2]; K_ENEMIES],
    /// W29 v5 per-enemy fight-condition features `[18 = enemy_elev_delta, 19 = enemy_cloaked_or_burrowed_flag]`.
    pub enemy_feats_v5: [[f32; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES],
    pub ally_kind_idx: [usize; K_ALLIES],
    pub ally_mask: [f32; K_ALLIES],
    pub ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
}

#[derive(Clone, Debug)]
pub struct ForwardOutput {
    pub action_logits: [f32; NUM_ACTIONS],
    pub move_params: [f32; 3],
    pub target_logits: [f32; K_ENEMIES],
    pub ability_logits: Vec<f32>,
    pub q_values: Option<[f32; NUM_ACTIONS]>,
    pub v_value: Option<f32>,
    pub h2: [f32; HEAD_HIDDEN_DIM],
    pub loops_used: usize,
    pub step_rels: Vec<f32>,
    pub move_bin_logits: Option<[f32; VQ_NUM_BINS]>,
    pub move_off: Option<[f32; VQ_NUM_BINS * 2]>,
    pub cond_action_used: Option<usize>,
}

impl ProCombatBundle {
    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let bundle: Self = serde_json::from_str(raw)
            .map_err(|e| format!("failed to parse pro-combat JSON: {e}"))?;
        bundle.validate()?;
        Ok(bundle)
    }

    pub fn actor_feat_dim(&self) -> usize {
        self.actor_feat_dim
            .or_else(|| self.dims.map(|d| d.actor_feat_dim))
            .filter(|&d| d > 0)
            .unwrap_or(if self.schema >= SCHEMA_VERSION_V5 {
                ACTOR_FEAT_DIM_V5
            } else if self.schema >= SCHEMA_VERSION_V4 {
                ACTOR_FEAT_DIM_V4
            } else {
                ACTOR_FEAT_DIM
            })
    }

    pub fn enemy_feat_dim(&self) -> usize {
        self.enemy_feat_dim
            .or_else(|| self.dims.map(|d| d.enemy_feat_dim))
            .filter(|&d| d > 0)
            .unwrap_or(if self.schema >= SCHEMA_VERSION_V5 {
                ENEMY_FEAT_DIM_V5
            } else if self.schema >= SCHEMA_VERSION_V3 {
                ENEMY_FEAT_DIM_V3
            } else {
                ENEMY_FEAT_DIM
            })
    }

    fn validate(&self) -> Result<(), String> {
        let is_v2 = self.schema == SCHEMA_VERSION && self.name == SCHEMA_NAME;
        let is_v3 = self.schema == SCHEMA_VERSION_V3 && self.name == SCHEMA_NAME_V3;
        let is_v4 = self.schema == SCHEMA_VERSION_V4 && self.name == SCHEMA_NAME_V4;
        let is_v5 = self.schema == SCHEMA_VERSION_V5 && self.name == SCHEMA_NAME_V5;
        if !is_v2 && !is_v3 && !is_v4 && !is_v5 {
            return Err(format!(
                "unexpected schema {}/{} (expected {SCHEMA_VERSION}/{SCHEMA_NAME}, {SCHEMA_VERSION_V3}/{SCHEMA_NAME_V3}, {SCHEMA_VERSION_V4}/{SCHEMA_NAME_V4}, or {SCHEMA_VERSION_V5}/{SCHEMA_NAME_V5})",
                self.schema, self.name
            ));
        }
        if self.unit_ids.len() != self.weights.unit_emb.len() {
            return Err("unit_ids length mismatch with unit_emb".into());
        }
        if self.unit_ids.len() != self.unit_props.len() {
            return Err("unit_ids length mismatch with unit_props".into());
        }
        if self.weights.prev_emb.len() != NUM_ACTIONS + 1 {
            return Err("prev_emb row count mismatch".into());
        }
        let a_dim = self.actor_feat_dim();
        if ((is_v2 || is_v3) && a_dim != ACTOR_FEAT_DIM)
            || (is_v4 && a_dim != ACTOR_FEAT_DIM_V4)
            || (is_v5 && a_dim != ACTOR_FEAT_DIM_V5)
        {
            return Err(format!(
                "actor_feat_dim mismatch: got {a_dim} for schema {}",
                self.schema
            ));
        }
        let e_dim = self.enemy_feat_dim();
        if (is_v2 && e_dim != ENEMY_FEAT_DIM)
            || ((is_v3 || is_v4) && e_dim != ENEMY_FEAT_DIM_V3)
            || (is_v5 && e_dim != ENEMY_FEAT_DIM_V5)
        {
            return Err(format!(
                "enemy_feat_dim mismatch: got {e_dim} for schema {}",
                self.schema
            ));
        }
        let expected_fusion_in = UNIT_EMB_DIM
            + PREV_HISTORY_LEN * PREV_EMB_DIM
            + a_dim
            + 2 * ENEMY_HIDDEN_DIM
            + 2 * ALLY_HIDDEN_DIM;
        if self.weights.enemy_fc1.w.len() != ENEMY_HIDDEN_DIM
            || self
                .weights
                .enemy_fc1
                .w
                .first()
                .is_none_or(|r| r.len() != UNIT_EMB_DIM + e_dim)
            || self.weights.enemy_fc2.w.len() != ENEMY_HIDDEN_DIM
            || self.weights.ally_fc1.w.len() != ALLY_HIDDEN_DIM
            || self.weights.fc0.w.len() != BACKBONE_DIM
            || self
                .weights
                .fc0
                .w
                .first()
                .is_none_or(|r| r.len() != expected_fusion_in)
            || self.weights.fc2.w.len() != HEAD_HIDDEN_DIM
        {
            return Err("pro-combat hidden dimension mismatch".into());
        }
        for head in &self.weights.action_heads {
            if head.w.len() != NUM_ACTIONS {
                return Err("action head output dimension mismatch".into());
            }
        }
        if is_v2 {
            let (Some(fc1), Some(ln1), Some(move_heads)) = (
                &self.weights.fc1,
                &self.weights.ln1,
                &self.weights.move_heads,
            ) else {
                return Err("schema=2 requires fc1, ln1, and move_heads".into());
            };
            if fc1.w.len() != BACKBONE_DIM || ln1.w.len() != BACKBONE_DIM {
                return Err("schema=2 fc1/ln1 dimension mismatch".into());
            }
            for head in move_heads {
                if head.w.len() != 3 {
                    return Err("move head output dimension mismatch".into());
                }
            }
        } else {
            let (Some(mat), Some(core_ln), Some(core_fc1), Some(core_fc2)) = (
                &self.weights.mat,
                &self.weights.core_ln,
                &self.weights.core_fc1,
                &self.weights.core_fc2,
            ) else {
                return Err("schema=3 requires mat, core_ln, core_fc1, core_fc2".into());
            };
            if mat.ln.w.len() != ENEMY_HIDDEN_DIM
                || mat.qkv.w.len() != 3 * ENEMY_HIDDEN_DIM
                || mat.proj.w.len() != ENEMY_HIDDEN_DIM
                || mat.tgt_ctx_gate.len() != ENEMY_HIDDEN_DIM
            {
                return Err("schema=3 MAT-lite weight shape mismatch".into());
            }
            let mid = core_fc1.w.len();
            if mid == 0
                || core_ln.w.len() != BACKBONE_DIM
                || core_fc1.w.iter().any(|r| r.len() != BACKBONE_DIM)
                || core_fc2.w.len() != BACKBONE_DIM
                || core_fc2.w.iter().any(|r| r.len() != mid)
            {
                return Err("schema=3 looped Huginn core shape mismatch".into());
            }
            if let Some(se) = &self.weights.step_emb
                && (se.is_empty() || se.iter().any(|r| r.len() != BACKBONE_DIM))
            {
                return Err("schema=3 step_emb shape mismatch".into());
            }
            let (Some(act_emb), Some(mv_fc), Some(mv_ln), Some(mv_bins), Some(mv_off), Some(_cb)) = (
                &self.weights.act_cond_emb,
                &self.weights.mv_cond_fc,
                &self.weights.mv_cond_ln,
                &self.weights.move_bin_heads,
                &self.weights.move_off_head,
                &self.vq_codebook,
            ) else {
                return Err("schema=3 requires VQ-BeT move head weights and vq_codebook".into());
            };
            if act_emb.len() != NUM_ACTIONS
                || act_emb.iter().any(|r| r.len() != ACT_EMB_DIM)
                || mv_fc.w.len() != MV_COND_DIM
                || mv_fc
                    .w
                    .iter()
                    .any(|r| r.len() != HEAD_HIDDEN_DIM + ACT_EMB_DIM + 3)
                || mv_ln.w.len() != MV_COND_DIM
                || mv_bins
                    .iter()
                    .any(|h| h.w.len() != VQ_NUM_BINS || h.w.iter().any(|r| r.len() != MV_COND_DIM))
                || mv_off.w.len() != VQ_NUM_BINS * 2
                || mv_off.w.iter().any(|r| r.len() != MV_COND_DIM)
            {
                return Err("schema=3 VQ-BeT move head shape mismatch".into());
            }
        }
        if !(MIN_ABILITIES..=MAX_ABILITIES).contains(&self.abilities.len())
            || self.weights.ability_head.w.len() != self.abilities.len()
        {
            return Err("ability head output dimension mismatch".into());
        }
        if let Some(wp2) = &self.worker_policy_v2
            && (wp2.fc1.w.len() != WORKER_V2_H1_DIM
                || wp2.fc2.w.len() != WORKER_V2_H2_DIM
                || wp2.out.w.len() != NUM_WORKER_V2_ACTIONS
                || wp2
                    .fc1
                    .w
                    .first()
                    .is_none_or(|r| r.len() != UNIT_EMB_DIM + WORKER_V2_FEAT_DIM))
        {
            return Err("worker_policy_v2 dimension mismatch".into());
        }
        if let Some(qc) = &self.q_critic {
            if qc.hidden_dim == 0 || qc.n_bins == 0 {
                return Err("q_critic hidden_dim and n_bins must be >= 1".into());
            }
            if qc.n_bins > 1
                && (!qc.v_min.is_finite() || !qc.v_max.is_finite() || qc.v_max <= qc.v_min)
            {
                return Err("q_critic v_min/v_max invalid for distributional bins".into());
            }
            for head in &qc.heads {
                if head.fc1.w.len() != qc.hidden_dim
                    || head.fc1.b.len() != qc.hidden_dim
                    || head.fc1.w.iter().any(|r| r.len() != HEAD_HIDDEN_DIM)
                {
                    return Err("q_critic fc1 shape mismatch".into());
                }
                if head.q_bins.w.len() != NUM_ACTIONS * qc.n_bins
                    || head.q_bins.b.len() != NUM_ACTIONS * qc.n_bins
                    || head.q_bins.w.iter().any(|r| r.len() != qc.hidden_dim)
                {
                    return Err("q_critic q_bins shape mismatch".into());
                }
                if let Some(vb) = &head.v_bins
                    && (vb.w.len() != qc.n_bins
                        || vb.b.len() != qc.n_bins
                        || vb.w.iter().any(|r| r.len() != qc.hidden_dim))
                {
                    return Err("q_critic v_bins shape mismatch".into());
                }
                if let Some(se) = &head.step_emb
                    && (se.is_empty() || se.iter().any(|r| r.len() != qc.hidden_dim))
                {
                    return Err("q_critic step_emb shape mismatch".into());
                }
                let has_any_loop =
                    head.loop_ln.is_some() || head.loop_fc1.is_some() || head.loop_fc2.is_some();
                if has_any_loop {
                    let (Some(ln), Some(lfc1), Some(lfc2)) =
                        (&head.loop_ln, &head.loop_fc1, &head.loop_fc2)
                    else {
                        return Err(
                            "q_critic loop head must supply all of loop_ln, loop_fc1, loop_fc2"
                                .into(),
                        );
                    };
                    let mid = qc.loop_mid_dim.unwrap_or(lfc1.w.len());
                    if mid == 0
                        || ln.w.len() != qc.hidden_dim
                        || ln.b.len() != qc.hidden_dim
                        || lfc1.w.len() != mid
                        || lfc1.b.len() != mid
                        || lfc1.w.iter().any(|r| r.len() != qc.hidden_dim)
                        || lfc2.w.len() != qc.hidden_dim
                        || lfc2.b.len() != qc.hidden_dim
                        || lfc2.w.iter().any(|r| r.len() != mid)
                    {
                        return Err("q_critic looped head shape mismatch".into());
                    }
                }
            }
        }
        Ok(())
    }

    pub fn spell_threshold(&self, api_id: u32) -> f32 {
        self.spell_thresholds
            .get(&api_id.to_string())
            .copied()
            .filter(|v| v.is_finite() && *v > 0.0)
            .unwrap_or_else(|| default_spell_threshold(api_id))
    }

    pub fn unit_idx(&self, unit_id: u32) -> usize {
        if let Some(idx) = self.unit_ids.iter().position(|&id| id == unit_id) {
            return idx;
        }
        // Backward-compatible fallback for PlanetaryFortress (130) on legacy 86-unit bundles.
        if unit_id == 130 {
            return self.unit_ids.iter().position(|&id| id == 24).unwrap_or(0);
        }
        0
    }

    pub fn unit_prop(&self, unit_id: u32) -> [f32; 8] {
        if let Some(idx) = self.unit_ids.iter().position(|&id| id == unit_id) {
            return self.unit_props[idx];
        }
        if unit_id == 130 {
            return [6.0, 0.0, 0.0, 0.70, 0.0, 0.0, 1.0, 1.0];
        }
        self.unit_props[0]
    }

    /// Decode the action-conditioned 24-bin VQ-BeT move head once for final action `cond_action`.
    pub fn decode_vq_move(
        &self,
        h2: &[f32; HEAD_HIDDEN_DIM],
        race_idx: usize,
        cond_action: usize,
        ux: f32,
        uy: f32,
    ) -> Option<DecodedVqMove> {
        let w = &self.weights;
        let act_emb = w.act_cond_emb.as_ref()?;
        let mv_fc = w.mv_cond_fc.as_ref()?;
        let mv_ln = w.mv_cond_ln.as_ref()?;
        let mv_bins = w.move_bin_heads.as_ref()?;
        let mv_off = w.move_off_head.as_ref()?;
        let cb = self.vq_codebook.as_ref()?;

        let race = race_idx.min(2);
        let a_idx = cond_action.min(NUM_ACTIONS - 1);
        let mut mv_in = [0.0_f32; HEAD_HIDDEN_DIM + ACT_EMB_DIM + 3];
        mv_in[..HEAD_HIDDEN_DIM].copy_from_slice(h2);
        mv_in[HEAD_HIDDEN_DIM..HEAD_HIDDEN_DIM + ACT_EMB_DIM].copy_from_slice(&act_emb[a_idx]);
        mv_in[HEAD_HIDDEN_DIM + ACT_EMB_DIM + race] = 1.0;

        let mut hm = [0.0_f32; MV_COND_DIM];
        mv_fc.apply_into(&mv_in, &mut hm);
        mv_ln.apply_in_place(&mut hm, self.ln_eps);
        for v in &mut hm {
            *v = v.max(0.0);
        }

        let mut move_bin_logits = [0.0_f32; VQ_NUM_BINS];
        mv_bins[race].apply_into(&hm, &mut move_bin_logits);
        let mut move_off = [0.0_f32; VQ_NUM_BINS * 2];
        mv_off.apply_into(&hm, &mut move_off);

        let mut bin_idx = 0usize;
        let mut best_logit = move_bin_logits[0];
        for (i, &l) in move_bin_logits.iter().enumerate().skip(1) {
            if l > best_logit {
                best_logit = l;
                bin_idx = i;
            }
        }
        let a_hat = bin_idx / VQ_STRIDE_BINS;
        let s_hat = bin_idx % VQ_STRIDE_BINS;
        let theta = cb.angle_centers_rad[a_hat] + cb.dtheta_max * move_off[2 * bin_idx].tanh();
        let log_stride = (cb.stride_centers_log[s_hat]
            + cb.dstride_max * move_off[2 * bin_idx + 1].tanh())
        .clamp(0.0, 4.0);
        let stride_tiles = log_stride
            .exp_m1()
            .clamp(cb.min_stride_tiles, cb.max_stride_tiles);
        let cos_local = theta.cos();
        let sin_local = theta.sin();
        let world_dx = (cos_local * ux - sin_local * uy) * stride_tiles;
        let world_dy = (cos_local * uy + sin_local * ux) * stride_tiles;

        Some(DecodedVqMove {
            bin_idx,
            cos_local,
            sin_local,
            log_stride,
            stride_tiles,
            world_dx,
            world_dy,
            move_bin_logits,
            move_off,
        })
    }

    /// Exact pure-Rust forward pass supporting both `schema = 2` (`pro-combat-v2`) and
    /// `schema = 3` (`pro-combat-v3` with `MAT`-lite, `L=4` Pre-LN Huginn + `step_emb` +
    /// adaptive `fixedpt_eps`, and action-conditioned 24-bin `VQ-BeT`).
    pub fn forward(&self, input: &ForwardInput, apply_calibration: bool) -> ForwardOutput {
        self.forward_with_options(input, apply_calibration, true, None)
    }

    pub fn forward_with_options(
        &self,
        input: &ForwardInput,
        apply_calibration: bool,
        adaptive: bool,
        cond_action_override: Option<usize>,
    ) -> ForwardOutput {
        let w = &self.weights;
        let eps = self.ln_eps;
        let is_v3 = self.schema >= SCHEMA_VERSION_V3;

        // 1. Enemy entity encoder: (K_ENEMIES, 16 + E) -> 48 -> 48 * mask
        let e_dim = self.enemy_feat_dim();
        let mut e_self = [[0.0_f32; ENEMY_HIDDEN_DIM]; K_ENEMIES];
        let mut e_count = 0.0_f32;
        let mut e_in_v2 = [0.0_f32; UNIT_EMB_DIM + ENEMY_FEAT_DIM];
        let mut e_in_v3 = [0.0_f32; UNIT_EMB_DIM + ENEMY_FEAT_DIM_V3];
        let mut e_in_v5 = [0.0_f32; UNIT_EMB_DIM + ENEMY_FEAT_DIM_V5];
        let mut e1 = [0.0_f32; ENEMY_HIDDEN_DIM];

        for (k, es_slot) in e_self.iter_mut().enumerate() {
            let idx = input.enemy_kind_idx[k].min(w.unit_emb.len() - 1);
            if e_dim >= ENEMY_FEAT_DIM_V5 {
                e_in_v5[..UNIT_EMB_DIM].copy_from_slice(&w.unit_emb[idx]);
                e_in_v5[UNIT_EMB_DIM..UNIT_EMB_DIM + ENEMY_FEAT_DIM]
                    .copy_from_slice(&input.enemy_feats[k]);
                e_in_v5[UNIT_EMB_DIM + ENEMY_FEAT_DIM..UNIT_EMB_DIM + ENEMY_FEAT_DIM_V3]
                    .copy_from_slice(&input.enemy_feats_v3[k]);
                e_in_v5[UNIT_EMB_DIM + ENEMY_FEAT_DIM_V3..]
                    .copy_from_slice(&input.enemy_feats_v5[k]);
                w.enemy_fc1.apply_into(&e_in_v5, &mut e1);
            } else if is_v3 {
                e_in_v3[..UNIT_EMB_DIM].copy_from_slice(&w.unit_emb[idx]);
                e_in_v3[UNIT_EMB_DIM..UNIT_EMB_DIM + ENEMY_FEAT_DIM]
                    .copy_from_slice(&input.enemy_feats[k]);
                e_in_v3[UNIT_EMB_DIM + ENEMY_FEAT_DIM..].copy_from_slice(&input.enemy_feats_v3[k]);
                w.enemy_fc1.apply_into(&e_in_v3, &mut e1);
            } else {
                e_in_v2[..UNIT_EMB_DIM].copy_from_slice(&w.unit_emb[idx]);
                e_in_v2[UNIT_EMB_DIM..].copy_from_slice(&input.enemy_feats[k]);
                w.enemy_fc1.apply_into(&e_in_v2, &mut e1);
            }
            for v in &mut e1 {
                *v = v.max(0.0);
            }
            w.enemy_fc2.apply_into(&e1, es_slot);
            let m = input.enemy_mask[k];
            for v in es_slot.iter_mut() {
                *v = v.max(0.0) * m;
            }
            e_count += m;
        }

        // 1b. Optional schema=3 residual-skip MAT-lite (L=1, 4 heads, d=48)
        let mut e_pool = e_self;
        let mut e_tgt = e_self;
        if is_v3 && let Some(mat) = &w.mat {
            if e_count > 0.5 {
                let mut q_all = [[0.0_f32; ENEMY_HIDDEN_DIM]; K_ENEMIES];
                let mut k_all = [[0.0_f32; ENEMY_HIDDEN_DIM]; K_ENEMIES];
                let mut v_all = [[0.0_f32; ENEMY_HIDDEN_DIM]; K_ENEMIES];
                let mut qkv_buf = [0.0_f32; 3 * ENEMY_HIDDEN_DIM];
                for k in 0..K_ENEMIES {
                    let mut x_ln = e_self[k];
                    mat.ln.apply_in_place(&mut x_ln, eps);
                    mat.qkv.apply_into(&x_ln, &mut qkv_buf);
                    q_all[k].copy_from_slice(&qkv_buf[..ENEMY_HIDDEN_DIM]);
                    k_all[k].copy_from_slice(&qkv_buf[ENEMY_HIDDEN_DIM..2 * ENEMY_HIDDEN_DIM]);
                    v_all[k].copy_from_slice(&qkv_buf[2 * ENEMY_HIDDEN_DIM..]);
                }
                let inv_sqrt_dh = 1.0 / (MAT_HEAD_DIM as f32).sqrt();
                let mut gate = [0.0_f32; ENEMY_HIDDEN_DIM];
                for (dst, &g) in gate.iter_mut().zip(&mat.tgt_ctx_gate) {
                    *dst = 1.0 / (1.0 + (-g).exp());
                }
                let mut delta_i = [0.0_f32; ENEMY_HIDDEN_DIM];
                for i in 0..K_ENEMIES {
                    if input.enemy_mask[i] <= 0.5 {
                        e_pool[i] = [0.0; ENEMY_HIDDEN_DIM];
                        e_tgt[i] = [0.0; ENEMY_HIDDEN_DIM];
                        continue;
                    }
                    let mut ctx_i = [0.0_f32; ENEMY_HIDDEN_DIM];
                    for h in 0..MAT_HEADS {
                        let off = h * MAT_HEAD_DIM;
                        let mut scores = [-1e9_f32; K_ENEMIES];
                        let mut max_s = f32::NEG_INFINITY;
                        for j in 0..K_ENEMIES {
                            if input.enemy_mask[j] > 0.5 {
                                let mut dot = 0.0_f32;
                                for d in 0..MAT_HEAD_DIM {
                                    dot += q_all[i][off + d] * k_all[j][off + d];
                                }
                                let s = dot * inv_sqrt_dh;
                                scores[j] = s;
                                max_s = max_s.max(s);
                            }
                        }
                        let mut sum_w = 0.0_f32;
                        let mut attn = [0.0_f32; K_ENEMIES];
                        for j in 0..K_ENEMIES {
                            if input.enemy_mask[j] > 0.5 {
                                let ew = (scores[j] - max_s).exp();
                                attn[j] = ew;
                                sum_w += ew;
                            }
                        }
                        let inv_w = if sum_w > 0.0 { 1.0 / sum_w } else { 0.0 };
                        for j in 0..K_ENEMIES {
                            let w_ij = attn[j] * inv_w;
                            if w_ij > 0.0 {
                                for d in 0..MAT_HEAD_DIM {
                                    ctx_i[off + d] += w_ij * v_all[j][off + d];
                                }
                            }
                        }
                    }
                    mat.proj.apply_into(&ctx_i, &mut delta_i);
                    let m_i = input.enemy_mask[i];
                    for d in 0..ENEMY_HIDDEN_DIM {
                        let d_val = delta_i[d] * m_i;
                        e_pool[i][d] = e_self[i][d] + d_val;
                        e_tgt[i][d] = e_self[i][d] + gate[d] * d_val;
                    }
                }
            } else {
                e_pool = [[0.0; ENEMY_HIDDEN_DIM]; K_ENEMIES];
                e_tgt = [[0.0; ENEMY_HIDDEN_DIM]; K_ENEMIES];
            }
        }

        let mut e_sum = [0.0_f32; ENEMY_HIDDEN_DIM];
        let mut e_max = [f32::NEG_INFINITY; ENEMY_HIDDEN_DIM];
        for (k, slot) in e_pool.iter().enumerate() {
            let m = input.enemy_mask[k];
            for j in 0..ENEMY_HIDDEN_DIM {
                let val = slot[j] * m;
                e_sum[j] += val;
                if m > 0.5 && val > e_max[j] {
                    e_max[j] = val;
                }
            }
        }
        let mut e_mean = [0.0_f32; ENEMY_HIDDEN_DIM];
        if e_count > 0.0 {
            let inv = 1.0 / e_count;
            for j in 0..ENEMY_HIDDEN_DIM {
                e_mean[j] = e_sum[j] * inv;
                if !e_max[j].is_finite() {
                    e_max[j] = 0.0;
                }
            }
        } else {
            e_max = [0.0; ENEMY_HIDDEN_DIM];
        }

        // 2. Ally entity encoder: (K_ALLIES, 16 + 9) -> 32 * mask
        let mut a_sum = [0.0_f32; ALLY_HIDDEN_DIM];
        let mut a_max = [f32::NEG_INFINITY; ALLY_HIDDEN_DIM];
        let mut a_count = 0.0_f32;
        let mut f_in = [0.0_f32; UNIT_EMB_DIM + ALLY_FEAT_DIM];
        let mut a1 = [0.0_f32; ALLY_HIDDEN_DIM];

        for k in 0..K_ALLIES {
            let idx = input.ally_kind_idx[k].min(w.unit_emb.len() - 1);
            f_in[..UNIT_EMB_DIM].copy_from_slice(&w.unit_emb[idx]);
            f_in[UNIT_EMB_DIM..].copy_from_slice(&input.ally_feats[k]);
            w.ally_fc1.apply_into(&f_in, &mut a1);
            let m = input.ally_mask[k];
            for j in 0..ALLY_HIDDEN_DIM {
                let val = a1[j].max(0.0) * m;
                a_sum[j] += val;
                if m > 0.5 && val > a_max[j] {
                    a_max[j] = val;
                }
            }
            a_count += m;
        }
        let mut a_mean = [0.0_f32; ALLY_HIDDEN_DIM];
        if a_count > 0.0 {
            let inv = 1.0 / a_count;
            for j in 0..ALLY_HIDDEN_DIM {
                a_mean[j] = a_sum[j] * inv;
                if !a_max[j].is_finite() {
                    a_max[j] = 0.0;
                }
            }
        } else {
            a_max = [0.0; ALLY_HIDDEN_DIM];
        }

        // 3. Backbone fusion (242d v2/v3 or 250d v4 -> 192 -> v2 ResBlock or v3/v4 L=4 Pre-LN Huginn -> 128)
        let a_dim = self.actor_feat_dim();
        let mut fused = Vec::with_capacity(
            UNIT_EMB_DIM
                + PREV_HISTORY_LEN * PREV_EMB_DIM
                + a_dim
                + 2 * ENEMY_HIDDEN_DIM
                + 2 * ALLY_HIDDEN_DIM,
        );
        let a_idx = input.actor_kind_idx.min(w.unit_emb.len() - 1);
        fused.extend_from_slice(&w.unit_emb[a_idx]);
        for &p in &input.prev_orders {
            let pi = p.min(w.prev_emb.len() - 1);
            fused.extend_from_slice(&w.prev_emb[pi]);
        }
        fused.extend_from_slice(&input.actor_feats);
        if a_dim >= ACTOR_FEAT_DIM_V4 {
            fused.extend_from_slice(&input.actor_feats_v4);
        }
        if a_dim >= ACTOR_FEAT_DIM_V5 {
            fused.extend_from_slice(&input.actor_feats_v5);
        }
        fused.extend_from_slice(&e_max);
        fused.extend_from_slice(&e_mean);
        fused.extend_from_slice(&a_max);
        fused.extend_from_slice(&a_mean);

        let mut h0 = w.fc0.apply(&fused);
        w.ln0.apply_in_place(&mut h0, eps);
        for v in &mut h0 {
            *v = v.max(0.0);
        }

        let mut loops_used = 1usize;
        let mut step_rels = Vec::new();
        let h_final: Vec<f32> = if is_v3
            && let (Some(core_ln), Some(core_fc1), Some(core_fc2)) =
                (&w.core_ln, &w.core_fc1, &w.core_fc2)
        {
            let max_loops = self
                .dims
                .map(|d| d.max_loops)
                .filter(|&l| l > 0)
                .unwrap_or(MAX_LOOPS_V3);
            let exit_cfg = self.adaptive_exit.unwrap_or_default();
            let mut h = h0.clone();
            let mut u_in = vec![0.0_f32; BACKBONE_DIM];
            let mut mid = vec![0.0_f32; core_fc1.w.len()];
            let mut delta = vec![0.0_f32; BACKBONE_DIM];
            loops_used = max_loops;
            step_rels.reserve(max_loops);
            for step in 1..=max_loops {
                let h_prev = h.clone();
                if let Some(se) = &w.step_emb {
                    let s_row = &se[(step - 1).min(se.len() - 1)];
                    for j in 0..BACKBONE_DIM {
                        u_in[j] = h[j] + h0[j] + s_row[j];
                    }
                } else {
                    for j in 0..BACKBONE_DIM {
                        u_in[j] = h[j] + h0[j];
                    }
                }
                core_ln.apply_in_place(&mut u_in, eps);
                core_fc1.apply_into(&u_in, &mut mid);
                for v in &mut mid {
                    *v = v.max(0.0);
                }
                core_fc2.apply_into(&mid, &mut delta);
                let mut diff_sq = 0.0_f32;
                let mut norm_sq = 0.0_f32;
                for j in 0..BACKBONE_DIM {
                    h[j] += delta[j];
                    let d = h[j] - h_prev[j];
                    diff_sq += d * d;
                    norm_sq += h[j] * h[j];
                }
                let rel = diff_sq.sqrt() / (norm_sq.sqrt() + 1e-6);
                step_rels.push(rel);
                if adaptive
                    && step >= exit_cfg.min_loops
                    && exit_cfg.fixedpt_eps > 0.0
                    && rel < exit_cfg.fixedpt_eps
                {
                    loops_used = step;
                    break;
                }
            }
            h
        } else if let (Some(fc1), Some(ln1)) = (&w.fc1, &w.ln1) {
            let mut h1 = fc1.apply(&h0);
            for (dst, &src) in h1.iter_mut().zip(&h0) {
                *dst += src;
            }
            ln1.apply_in_place(&mut h1, eps);
            for v in &mut h1 {
                *v = v.max(0.0);
            }
            h1
        } else {
            h0
        };

        let mut h2 = [0.0_f32; HEAD_HIDDEN_DIM];
        w.fc2.apply_into(&h_final, &mut h2);
        for v in &mut h2 {
            *v = v.max(0.0);
        }

        // 4. Four heads
        let race = input.race_idx.min(2);
        let mut action_logits = [0.0_f32; NUM_ACTIONS];
        w.action_heads[race].apply_into(&h2, &mut action_logits);
        if apply_calibration {
            let race_key = ["T", "P", "Z"][race];
            if let Some(cal) = self.calibration.get(race_key) {
                action_logits[0] += cal.noop_bias;
                if cal.cast_bias != 0.0 {
                    action_logits[11] += cal.cast_bias;
                    action_logits[12] += cal.cast_bias;
                    action_logits[13] += cal.cast_bias;
                }
                let temp = cal.temperature.max(1e-4);
                for v in &mut action_logits {
                    *v /= temp;
                }
            }
        }

        let mut move_params = [0.0_f32; 3];
        let mut move_bin_logits = None;
        let mut move_off = None;
        let mut cond_action_used = None;
        if is_v3 {
            let cond_a = cond_action_override.unwrap_or_else(|| {
                action_logits
                    .iter()
                    .enumerate()
                    .max_by(|(ia, a), (ib, b)| a.total_cmp(b).then(ib.cmp(ia)))
                    .map_or(0, |(idx, _)| idx)
            });
            cond_action_used = Some(cond_a);
            if let Some(dec) = self.decode_vq_move(&h2, race, cond_a, 1.0, 0.0) {
                move_params = [dec.cos_local, dec.sin_local, dec.log_stride];
                move_bin_logits = Some(dec.move_bin_logits);
                move_off = Some(dec.move_off);
            }
        } else if let Some(move_heads) = &w.move_heads {
            move_heads[race].apply_into(&h2, &mut move_params);
        }

        let mut q = [0.0_f32; ENEMY_HIDDEN_DIM];
        w.target_q.apply_into(&h2, &mut q);
        let scale = 1.0 / (ENEMY_HIDDEN_DIM as f32).sqrt();
        let mut target_logits = [-1e9_f32; K_ENEMIES];
        let mut k_vec = [0.0_f32; ENEMY_HIDDEN_DIM];
        let mut b_vec = [0.0_f32; 1];
        for (k, tgt_slot) in target_logits.iter_mut().enumerate() {
            if input.enemy_mask[k] > 0.5 {
                w.target_k.apply_into(&e_tgt[k], &mut k_vec);
                w.target_b.apply_into(&e_tgt[k], &mut b_vec);
                let dot = k_vec
                    .iter()
                    .zip(&q)
                    .fold(0.0_f32, |acc, (&a, &b)| acc + a * b);
                *tgt_slot = dot * scale + b_vec[0];
            }
        }

        let mut ability_logits = vec![0.0_f32; self.abilities.len()];
        w.ability_head.apply_into(&h2, &mut ability_logits);

        let (q_values, v_value) = if let Some(qc) = &self.q_critic {
            let head = &qc.heads[race];
            let mut x_inj = head.fc1.apply(&h2);
            for v in &mut x_inj {
                *v = v.max(0.0);
            }
            let mut qh = x_inj.clone();
            if qc.loop_steps >= 1
                && let (Some(ln), Some(lfc1), Some(lfc2)) =
                    (&head.loop_ln, &head.loop_fc1, &head.loop_fc2)
            {
                let mut u = vec![0.0_f32; qh.len()];
                for step_idx in 0..qc.loop_steps {
                    if let Some(se) = &head.step_emb {
                        let s_row = &se[step_idx.min(se.len() - 1)];
                        for (((dst, &hv), &xv), &sv) in u.iter_mut().zip(&qh).zip(&x_inj).zip(s_row)
                        {
                            *dst = hv + xv + sv;
                        }
                    } else {
                        for ((dst, &hv), &xv) in u.iter_mut().zip(&qh).zip(&x_inj) {
                            *dst = hv + xv;
                        }
                    }
                    ln.apply_in_place(&mut u, 1e-5);
                    let mut mid = lfc1.apply(&u);
                    for v in &mut mid {
                        *v = v.max(0.0);
                    }
                    let delta = lfc2.apply(&mid);
                    for (hv, &dv) in qh.iter_mut().zip(&delta) {
                        *hv += dv;
                    }
                }
            }
            let q_raw = head.q_bins.apply(&qh);
            let mut q_vals = [0.0_f32; NUM_ACTIONS];
            if qc.n_bins == 1 {
                for (dst, &val) in q_vals.iter_mut().zip(&q_raw) {
                    *dst = val;
                }
            } else {
                let nb = qc.n_bins;
                let dz = (qc.v_max - qc.v_min) / nb as f32;
                for (a, dst) in q_vals.iter_mut().enumerate() {
                    *dst = hl_gauss_expected(&q_raw[a * nb..(a + 1) * nb], qc.v_min, dz);
                }
            }
            let v_val = head.v_bins.as_ref().map(|vb| {
                let v_raw = vb.apply(&qh);
                if qc.n_bins == 1 {
                    v_raw[0]
                } else {
                    let dz = (qc.v_max - qc.v_min) / qc.n_bins as f32;
                    hl_gauss_expected(&v_raw, qc.v_min, dz)
                }
            });
            (Some(q_vals), v_val)
        } else {
            (None, None)
        };

        ForwardOutput {
            action_logits,
            move_params,
            target_logits,
            ability_logits,
            q_values,
            v_value,
            h2,
            loops_used,
            step_rels,
            move_bin_logits,
            move_off,
            cond_action_used,
        }
    }

    pub fn worker_forward(
        &self,
        enemy_kind_idx: usize,
        worker_feats: &[f32; WORKER_FEAT_DIM],
    ) -> Option<[f32; NUM_WORKER_ACTIONS]> {
        let wp = self.worker_policy.as_ref()?;
        let idx = enemy_kind_idx.min(self.weights.unit_emb.len() - 1);
        let mut x = [0.0_f32; UNIT_EMB_DIM + WORKER_FEAT_DIM];
        x[..UNIT_EMB_DIM].copy_from_slice(&self.weights.unit_emb[idx]);
        x[UNIT_EMB_DIM..].copy_from_slice(worker_feats);
        let mut h1 = [0.0_f32; WORKER_HIDDEN_DIM];
        wp.fc1.apply_into(&x, &mut h1);
        for v in &mut h1 {
            *v = v.max(0.0);
        }
        let mut h2 = [0.0_f32; WORKER_HIDDEN_DIM];
        wp.fc2.apply_into(&h1, &mut h2);
        for v in &mut h2 {
            *v = v.max(0.0);
        }
        let mut out = [0.0_f32; NUM_WORKER_ACTIONS];
        wp.out.apply_into(&h2, &mut out);
        Some(out)
    }

    pub fn worker_v2_forward(
        &self,
        enemy_kind_idx: usize,
        worker_v2_feats: &[f32; WORKER_V2_FEAT_DIM],
    ) -> Option<[f32; NUM_WORKER_V2_ACTIONS]> {
        let wp2 = self.worker_policy_v2.as_ref()?;
        let idx = enemy_kind_idx.min(self.weights.unit_emb.len() - 1);
        let mut x = [0.0_f32; UNIT_EMB_DIM + WORKER_V2_FEAT_DIM];
        x[..UNIT_EMB_DIM].copy_from_slice(&self.weights.unit_emb[idx]);
        x[UNIT_EMB_DIM..].copy_from_slice(worker_v2_feats);
        let mut h1 = [0.0_f32; WORKER_V2_H1_DIM];
        wp2.fc1.apply_into(&x, &mut h1);
        for v in &mut h1 {
            *v = v.max(0.0);
        }
        let mut h2 = [0.0_f32; WORKER_V2_H2_DIM];
        wp2.fc2.apply_into(&h1, &mut h2);
        for v in &mut h2 {
            *v = v.max(0.0);
        }
        let mut out = [0.0_f32; NUM_WORKER_V2_ACTIONS];
        wp2.out.apply_into(&h2, &mut out);
        Some(out)
    }
}

#[derive(Clone, Copy, Debug)]
struct RecordedOrder {
    tick: u32,
    action_token: usize, // 1..=14 (ACTION_FAMILIES index + 1)
}

#[derive(Default, Clone, Debug)]
struct UnitTrack {
    last_tick: u32,
    prev_pos: Option<(f32, f32)>,
    last_axis: Option<(f64, f64)>,
    vel: (f32, f32),
    prev_vitals: Option<f32>,
    recent_damage: f32,
    prev_cooldown: f32,
    last_shot_tick: Option<u32>,
    last_routine_tick: Option<u32>,
    last_routine_ability: Option<u32>,
    last_escape_tick: Option<u32>,
    last_blink_tick: Option<u32>,
    last_stim_tick: Option<u32>,
    last_cast_tick: Option<u32>,
    unload_cooldown_until: u32,
    last_worker_tick: Option<u32>,
    last_worker_cls: Option<usize>,
    last_worker_v2_cls: Option<usize>,
    orders: [Option<RecordedOrder>; PREV_HISTORY_LEN],
}

#[derive(Serialize)]
struct CombatLogRecord<'a> {
    kind: &'static str,
    tick: u32,
    front_id: u64,
    unit_tag: u64,
    unit_kind: u32,
    race: &'static str,
    actor_idx: usize,
    prev_orders: [u8; PREV_HISTORY_LEN],
    actor_feats: &'a [f32],
    enemy_idx: [u16; K_ENEMIES],
    enemy_mask: [f32; K_ENEMIES],
    enemy_feats: &'a [[f32; ENEMY_FEAT_DIM]; K_ENEMIES],
    enemy_feats_v3: &'a [[f32; 2]; K_ENEMIES],
    #[serde(skip_serializing_if = "Option::is_none")]
    enemy_feats_v5: Option<&'a [[f32; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES]>,
    enemy_tags: [u64; K_ENEMIES],
    ally_idx: [u16; K_ALLIES],
    ally_mask: [f32; K_ALLIES],
    ally_feats: &'a [[f32; ALLY_FEAT_DIM]; K_ALLIES],
    chosen_action: u8,
    action_logits: [f32; NUM_ACTIONS],
    move_pred: [f32; 3],
    target_slot: i8,
    target_unit_tag: u64,
    ability_idx: i8,
    emitted: bool,
    hp: f32,
    shield: f32,
    energy: f32,
    cooldown: f32,
    x: f32,
    y: f32,
    nearest_enemy_dist: f32,
}

#[derive(Serialize)]
struct WorkerLogRecord<'a> {
    kind: &'static str,
    tick: u32,
    unit_tag: u64,
    unit_kind: u32,
    race: &'static str,
    enemy_idx: usize,
    worker_feats: &'a [f32],
    chosen_action: u8,
    worker_logits: [f32; NUM_WORKER_ACTIONS],
    emitted: bool,
    hp: f32,
    shield: f32,
    x: f32,
    y: f32,
    nearest_enemy_dist: f32,
}

#[derive(Serialize)]
struct WorkerV2LogRecord<'a> {
    kind: &'static str,
    tick: u32,
    unit_tag: u64,
    unit_kind: u32,
    race: &'static str,
    enemy_idx: usize,
    worker_v2_feats: &'a [f32],
    chosen_action: u8,
    worker_v2_logits: [f32; NUM_WORKER_V2_ACTIONS],
    emitted: bool,
    hp: f32,
    shield: f32,
    x: f32,
    y: f32,
    nearest_enemy_dist: f32,
}

#[derive(Default)]
pub struct ProPolicyState {
    config: ProPolicyConfig,
    known_enemy_race: Option<usize>,
    q_beta_override: Option<[f32; 3]>,
    model: Option<Arc<ProCombatBundle>>,
    weights_sha256: Option<String>,
    logger: Option<Mutex<BufWriter<File>>>,
    tracks: HashMap<u64, UnitTrack>,
    recent_aoe_casts: Vec<(u32, u32, Point)>,
    hazard_effect_births: BTreeMap<(u32, i32, i32), u32>,
    hazard_unit_births: BTreeMap<u64, u32>,
    combat_start_tick: Option<u32>,
    last_combat_tick: Option<u32>,
    air_or_colossus_seen: bool,
    last_air_or_colossus_tick: Option<u32>,
}

impl ProPolicyState {
    pub fn is_active(&self) -> bool {
        self.config.policy.is_active()
    }

    pub fn set_known_enemy_race(&mut self, race: Option<usize>) {
        self.known_enemy_race = race.filter(|&r| r < 3);
    }

    pub fn config(&self) -> &ProPolicyConfig {
        &self.config
    }

    pub fn has_model(&self) -> bool {
        self.model.is_some()
    }

    pub fn weights_sha256(&self) -> Option<&str> {
        self.weights_sha256.as_deref()
    }

    pub fn has_worker_policy(&self) -> bool {
        self.model
            .as_ref()
            .is_some_and(|m| m.worker_policy_v2.is_some() || m.worker_policy.is_some())
    }

    pub fn configure(&mut self, config: ProPolicyConfig) -> Result<(), String> {
        let (model, weights_sha256) = if config.policy.is_active() {
            if let Some(path) = &config.weights_path {
                let raw = std::fs::read_to_string(path).map_err(|e| {
                    format!("failed to read pro policy weights {}: {e}", path.display())
                })?;
                let sha = sha256_hex(raw.as_bytes());
                let bundle = Arc::new(ProCombatBundle::from_json_str(&raw)?);
                (Some(bundle), Some(sha))
            } else if let Some((bundle, sha)) = load_embedded_bundle()? {
                (Some(bundle), Some(sha))
            } else {
                return Err(format!(
                    "{} combat policy requires pro_combat_v2 weights via --pro-weights, MOTHMAN_PRO_WEIGHTS, or embedded MOTHMAN_PRO_EMBED_WEIGHTS",
                    config.policy.as_str()
                ));
            }
        } else {
            (None, None)
        };
        let logger = if config.policy.is_active()
            && let Some(log_path) = &config.log_path
        {
            if let Some(parent) = log_path.parent()
                && !parent.as_os_str().is_empty()
            {
                std::fs::create_dir_all(parent).map_err(|e| {
                    format!(
                        "failed to create pro trajectory log dir {}: {e}",
                        parent.display()
                    )
                })?;
            }
            let file = OpenOptions::new()
                .create(true)
                .append(true)
                .open(log_path)
                .map_err(|e| {
                    format!(
                        "failed to open pro trajectory log {}: {e}",
                        log_path.display()
                    )
                })?;
            Some(Mutex::new(BufWriter::with_capacity(64 * 1024, file)))
        } else {
            None
        };
        let q_beta_override = match env::var("MOTHMAN_PRO_Q_BETA") {
            Ok(raw) if !raw.trim().is_empty() => {
                let parts: Vec<&str> = raw.trim().split(',').map(str::trim).collect();
                let parsed = match parts.as_slice() {
                    [single] => {
                        let v = single
                            .parse::<f32>()
                            .map_err(|_| format!("invalid MOTHMAN_PRO_Q_BETA: {raw}"))?;
                        [v, v, v]
                    }
                    [t, p, z] => [
                        t.parse::<f32>()
                            .map_err(|_| format!("invalid MOTHMAN_PRO_Q_BETA: {raw}"))?,
                        p.parse::<f32>()
                            .map_err(|_| format!("invalid MOTHMAN_PRO_Q_BETA: {raw}"))?,
                        z.parse::<f32>()
                            .map_err(|_| format!("invalid MOTHMAN_PRO_Q_BETA: {raw}"))?,
                    ],
                    _ => {
                        return Err(format!(
                            "MOTHMAN_PRO_Q_BETA expects 1 float or 3 comma-separated [T,P,Z] floats, got {raw}"
                        ));
                    }
                };
                if parsed.iter().any(|&v| !v.is_finite() || v < 0.0) {
                    return Err(format!(
                        "MOTHMAN_PRO_Q_BETA values must be finite and >= 0, got {raw}"
                    ));
                }
                Some(parsed)
            }
            _ => None,
        };
        self.config = config;
        self.q_beta_override = q_beta_override;
        self.model = model;
        self.weights_sha256 = weights_sha256;
        self.logger = logger;
        self.recent_aoe_casts.clear();
        self.hazard_effect_births.clear();
        self.hazard_unit_births.clear();
        self.combat_start_tick = None;
        self.last_combat_tick = None;
        self.air_or_colossus_seen = false;
        self.last_air_or_colossus_tick = None;
        Ok(())
    }

    fn log_json_line<T: Serialize>(&self, record: &T) {
        let Some(logger) = &self.logger else {
            return;
        };
        if let Ok(mut writer) = logger.lock()
            && serde_json::to_writer(&mut *writer, record).is_ok()
        {
            let _ = writer.write_all(b"\n");
        }
    }

    fn flush_logger(&self) {
        if let Some(logger) = &self.logger
            && let Ok(mut writer) = logger.lock()
        {
            let _ = writer.flush();
        }
    }

    pub fn observe(&mut self, world: &World) {
        if !self.is_active() {
            return;
        }
        let tick = world.tick;
        let visible_enemies: Vec<&Unit> = world
            .enemies
            .values()
            .filter(|e| {
                e.tag != 0
                    && e.health > 0.0
                    && !e.hallucination
                    && e.cloak != 1
                    && !world.dead_units.contains(&e.tag)
                    && enemy_visible(world, e)
            })
            .collect();
        if world.food_used == 0 && visible_enemies.is_empty() {
            self.combat_start_tick = None;
            self.last_combat_tick = None;
            self.air_or_colossus_seen = false;
            self.last_air_or_colossus_tick = None;
        } else if !visible_enemies.is_empty() {
            if self
                .last_combat_tick
                .is_none_or(|lt| tick < lt || tick.saturating_sub(lt) > 112)
            {
                self.combat_start_tick = Some(tick);
                self.air_or_colossus_seen = false;
                self.last_air_or_colossus_tick = None;
            }
            self.last_combat_tick = Some(tick);
            if visible_enemies.iter().any(|e| e.flying || e.kind == 4) {
                self.air_or_colossus_seen = true;
                self.last_air_or_colossus_tick = Some(tick);
            }
        }
        self.tracks
            .retain(|tag, _| world.allies.contains_key(tag) && !world.dead_units.contains(tag));
        self.recent_aoe_casts
            .retain(|&(cast_tick, _, _)| tick.saturating_sub(cast_tick) <= AOE_DEDUP_MEMORY_LOOPS);
        // Track causal first-seen birth ticks for live SC2 effects & hazard units (ProCombat v4).
        let mut live_eff_keys = BTreeSet::new();
        for ef in &world.effects {
            if matches!(ef.id, 1 | 7 | 8 | 9 | 10 | 11 | 12) {
                for &(x, y) in &ef.positions {
                    let key = (ef.id, (x * 2.0).round() as i32, (y * 2.0).round() as i32);
                    live_eff_keys.insert(key);
                    self.hazard_effect_births.entry(key).or_insert(tick);
                }
            }
        }
        self.hazard_effect_births
            .retain(|k, _| live_eff_keys.contains(k));
        let mut live_hz_tags = BTreeSet::new();
        for u in world
            .enemies
            .values()
            .chain(world.allies.values())
            .chain(world.neutral.values())
        {
            if u.tag != 0
                && u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && (matches!(u.kind, 135 | 500 | 732 | 733 | 824 | 830)
                    || u.buffs.iter().any(|&b| matches!(b, 17 | 132)))
            {
                live_hz_tags.insert(u.tag);
                self.hazard_unit_births.entry(u.tag).or_insert(tick);
            }
        }
        self.hazard_unit_births
            .retain(|t, _| live_hz_tags.contains(t));
        for (&tag, u) in &world.allies {
            if u.health <= 0.0 || u.hallucination {
                continue;
            }
            let entry = self.tracks.entry(tag).or_default();
            let vitals = u.health + u.shield;
            if let Some(prev) = entry.prev_pos {
                let dt = tick.saturating_sub(entry.last_tick);
                if (1..=8).contains(&dt) {
                    let inv = 1.0 / (dt as f32);
                    entry.vel = ((u.x - prev.0) * inv, (u.y - prev.1) * inv);
                } else if dt > 8 {
                    entry.vel = (0.0, 0.0);
                }
            }
            if let Some(prev_v) = entry.prev_vitals {
                let dmg = (prev_v - vitals).max(0.0);
                entry.recent_damage = entry.recent_damage * 0.5 + dmg;
            }
            if u.cooldown > entry.prev_cooldown + 0.5 {
                entry.last_shot_tick = Some(tick);
            }
            entry.last_axis = visible_enemies
                .iter()
                .copied()
                .min_by(|a, b| super::by_distance(xy(u), a, b))
                .map(|e| local_frame(xy(u), xy(e)));
            entry.prev_pos = Some((u.x, u.y));
            entry.prev_vitals = Some(vitals);
            entry.prev_cooldown = u.cooldown;
            entry.last_tick = tick;
        }
    }

    pub fn accepted(
        &mut self,
        tick: u32,
        ability: u32,
        target: Target,
        intent: Intent,
        tags: &[u64],
    ) {
        if !self.is_active() {
            return;
        }
        let is_blink = matches!(ability, BLINK_ABILITY | 1442);
        let is_stim = matches!(ability, super::stim::ACTIVATE | 253 | 380);
        let is_spell = is_combat_spell_ability(ability);
        if let Target::Point { x, y } = target
            && matches!(
                ability,
                FUNGAL_ABILITY
                    | PSI_STORM_ABILITY
                    | EMP_ABILITY
                    | CORROSIVE_BILE_ABILITY
                    | KD8_CHARGE_ABILITY
                    | BLINDING_CLOUD_ABILITY
                    | FORCE_FIELD_ABILITY
            )
        {
            self.recent_aoe_casts
                .push((tick, ability, (f64::from(x), f64::from(y))));
        }
        let worker_cls = classify_accepted_worker_cls(ability, target);
        let worker_v2_cls = classify_accepted_worker_v2_cls(ability, target);
        for &tag in tags {
            let entry = self.tracks.entry(tag).or_default();
            let token = classify_accepted_token(ability, target, entry.prev_pos, entry.last_axis);
            let rec = RecordedOrder {
                tick,
                action_token: token,
            };
            entry.orders[2] = entry.orders[1];
            entry.orders[1] = entry.orders[0];
            entry.orders[0] = Some(rec);
            if matches!(ability, ATTACK | 3674 | MOVE | 3794) {
                entry.last_routine_tick = Some(tick);
                entry.last_routine_ability = Some(if matches!(ability, ATTACK | 3674) {
                    ATTACK
                } else {
                    MOVE
                });
            }
            if intent == Intent::Escape {
                entry.last_escape_tick = Some(tick);
            }
            if is_blink {
                entry.last_blink_tick = Some(tick);
            }
            if is_stim {
                entry.last_stim_tick = Some(tick);
            }
            if is_spell {
                entry.last_cast_tick = Some(tick);
            }
            if worker_cls.is_some() || worker_v2_cls.is_some() {
                entry.last_worker_tick = Some(tick);
            }
            if worker_cls.is_some() {
                entry.last_worker_cls = worker_cls;
            }
            if worker_v2_cls.is_some() {
                entry.last_worker_v2_cls = worker_v2_cls;
            }
        }
    }

    /// Back off transport unload casts (`396` / `913` / `1408` / `3664` / `3669`) after SC2
    /// `ActionResult(68) CantUnloadUnitsThere` so a transport over blocked terrain never spams (#679).
    pub fn rejected(&mut self, tick: u32, ability: u32, code: i32, tags: &[u64]) {
        if matches!(ability, 396 | 913 | 1408 | 3664 | 3669) && code == 68 {
            let until = tick.saturating_add(64);
            for &tag in tags {
                let entry = self.tracks.entry(tag).or_default();
                entry.unload_cooldown_until = entry.unload_cooldown_until.max(until);
            }
        }
    }

    /// Execute the companion pro-imitation worker policy (`worker_policy_v2` when present,
    /// falling back cleanly to legacy `worker_policy` + mass worker-rush / SCV repair support).
    pub(super) fn plan_workers(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        hazards: &[Hazard],
    ) -> Vec<super::Proposal> {
        self.plan_workers_inner(world, data, map, hazards, false, None)
    }

    /// Surgical ProHybrid supplement for unclaimed workers: handles SCV structure repair (316)
    /// and attacking mass worker rushes far from home without overriding MineralSupport.
    pub(super) fn plan_worker_rush_and_repair(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        hazards: &[Hazard],
        claimed: &BTreeSet<u64>,
    ) -> Vec<super::Proposal> {
        self.plan_workers_inner(world, data, map, hazards, true, Some(claimed))
    }

    fn plan_workers_inner(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        hazards: &[Hazard],
        rush_and_repair_only: bool,
        claimed: Option<&BTreeSet<u64>>,
    ) -> Vec<super::Proposal> {
        let Some(bundle) = &self.model else {
            return Vec::new();
        };
        if bundle.worker_policy_v2.is_none() && bundle.worker_policy.is_none() {
            return Vec::new();
        }
        let mut visible_enemies: Vec<&Unit> = world
            .enemies
            .values()
            .filter(|e| {
                e.tag != 0
                    && e.health > 0.0
                    && !e.hallucination
                    && e.cloak != 1
                    && !world.dead_units.contains(&e.tag)
                    && enemy_visible(world, e)
            })
            .collect();
        visible_enemies.sort_unstable_by_key(|e| e.tag);

        let home_halls: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world))
            .map(|h| (h.x, h.y))
            .collect();
        let enemy_halls: Vec<(f32, f32)> = visible_enemies
            .iter()
            .copied()
            .filter(|u| town_hall(u, world))
            .map(|h| (h.x, h.y))
            .collect();
        let fallback_enemy_base = estimate_enemy_base(world, map, home_halls.first().copied());

        let mut workers: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                worker(u)
                    && !u.lifted()
                    && !crate::perception::in_stasis(u)
                    && !world.dead_units.contains(&u.tag)
                    && claimed.is_none_or(|c| !c.contains(&u.tag))
            })
            .collect();
        workers.sort_unstable_by_key(|w| w.tag);
        if workers.is_empty() {
            return Vec::new();
        }

        let r10_sq = f64::from(WORKER_THREAT_RADIUS).powi(2);
        let r14_sq = 196.0_f64;
        let r12_sq = 144.0_f64;
        let mut decisions = Vec::new();
        let mut repair_assigned: usize = 0;

        for w in workers {
            let wp = xy(w);
            // (w1) Ground-hazard evacuation (Nuke 7, Storm 1, Liberator AG 8/9, Bile 11,
            // Lurker 12, Disruptor Nova 733, Stasis Trap 732): runs BEFORE visible_enemies check
            // so workers immediately evacuate cloaked Ghost Nukes or out-of-10t Liberator zones.
            if !w.flying
                && overlapping(w, hazards)
                && !already_exiting_hazard(w, hazards)
                && let Some(hz) = hazards
                    .iter()
                    .filter(|h| distance_sq(wp, h.point) < (h.radius + f64::from(w.radius)).powi(2))
                    .min_by(|a, b| distance_sq(wp, a.point).total_cmp(&distance_sq(wp, b.point)))
            {
                let dist_c = distance_sq(wp, hz.point).sqrt();
                let esc_angle = if dist_c > 0.15 {
                    direction(hz.point, wp)
                } else {
                    0.0
                };
                let step_len = (hz.radius + f64::from(w.radius) + 1.5 - dist_c).clamp(
                    2.5,
                    (hz.radius + f64::from(w.radius) + 2.0).clamp(5.0, 11.5),
                );
                if let Some((rx, ry)) =
                    resolve_move_destination(world, data, map, w, esc_angle, step_len, hazards)
                        .or_else(|| {
                            resolve_move_destination(
                                world,
                                data,
                                map,
                                w,
                                esc_angle + std::f64::consts::FRAC_PI_2,
                                step_len,
                                hazards,
                            )
                        })
                {
                    let target = Target::Point {
                        x: rx as f32,
                        y: ry as f32,
                    };
                    if !has_equivalent_active_order(w, MOVE, target) {
                        decisions.push(UnitDecision {
                            tag: w.tag,
                            kind: w.kind,
                            ability: MOVE,
                            target,
                            intent: Intent::Escape,
                            move_dir: Some((esc_angle.cos(), esc_angle.sin())),
                        });
                    }
                    continue;
                }
            }

            // Priority SCV defensive structure repair (sc2-ab-t11/t12): evaluate BEFORE the local
            // 10t enemy radius filter so SCVs standing behind a damaged Bunker/PF/Hall start
            // repairing immediately even when attacking Ravagers/Roaches/Tanks sit 11-15t out.
            let repair_target = (w.kind == 45 && world.minerals >= 5)
                .then(|| find_repair_target(world, data, w))
                .flatten();
            if let Some(dmg_struct) = repair_target {
                let already_repairing = w.orders.first().is_some_and(|o| {
                    matches!(o.ability, REPAIR_ABILITY | 3685) && o.targets_unit(dmg_struct.tag)
                });
                let w_hp_frac = w.health / w.health_max.max(1.0);
                if already_repairing {
                    repair_assigned += 1;
                    continue;
                }
                let max_repairers = if dmg_struct.kind == 130 { 12 } else { 8 };
                if w_hp_frac >= 0.35 && repair_assigned < max_repairers {
                    repair_assigned += 1;
                    decisions.push(UnitDecision {
                        tag: w.tag,
                        kind: w.kind,
                        ability: REPAIR_ABILITY,
                        target: Target::Unit(dmg_struct.tag),
                        intent: Intent::Routine,
                        move_dir: None,
                    });
                    continue;
                }
            }

            // (w2) Unfightable mineral-line threat evacuation:
            // - Always handle undetected cloaked/burrowed raiders (`world.hidden_enemies`) and
            //   Widow Mines (`498 | 500`) across both ProHybrid and ProImitation.
            // - Under ProHybrid (`rush_and_repair_only`), leave visible Banshee/Oracle/Mutalisk
            //   evacuation to `MineralSupport` so the two controllers never ping-pong (`cliff29-02`).
            // - Never include deployed LiberatorAG (`734`) body distance here: its Defender Zone
            //   circle (`EffectId 8|9`) is already handled precisely by `(w1)` (`cliff29-06`).
            let near_home = home_halls.is_empty()
                || home_halls.iter().any(|&(hx, hy)| {
                    distance_sq(wp, (f64::from(hx), f64::from(hy))) <= 14.0_f64.powi(2)
                });
            if near_home {
                let unfightable_threat: Option<(&Unit, f64)> = world
                    .hidden_enemies
                    .values()
                    .filter(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && distance_sq(wp, xy(e)) <= 8.5_f64.powi(2)
                    })
                    .min_by(|a, b| super::by_distance(wp, a, b))
                    .map(|e| (e, 8.5_f64))
                    .or_else(|| {
                        visible_enemies
                            .iter()
                            .copied()
                            .filter_map(|e| {
                                let d2 = distance_sq(wp, xy(e));
                                if matches!(e.kind, 498 | 500) && d2 <= 6.5_f64.powi(2) {
                                    return Some((e, 6.5_f64));
                                }
                                if !rush_and_repair_only
                                    && matches!(e.kind, 55 | 57 | 80 | 108 | 495)
                                {
                                    let reach = data
                                        .units
                                        .get(&e.kind)
                                        .map_or(6.0, |k| k.ground_range.max(3.5))
                                        as f64
                                        + 1.5;
                                    let r = reach.clamp(5.0, 7.5);
                                    if d2 <= r * r {
                                        return Some((e, r));
                                    }
                                }
                                None
                            })
                            .min_by(|a, b| super::by_distance(wp, a.0, b.0))
                    });
                if let Some((threat, threat_reach)) = unfightable_threat {
                    let ally_aa_cover = world.allies.values().any(|a| {
                        a.tag != w.tag
                            && a.health > 0.0
                            && !a.hallucination
                            && !worker(a)
                            && !world.dead_units.contains(&a.tag)
                            && distance_sq(xy(a), xy(threat)) <= 13.0_f64.powi(2)
                            && data.units.get(&a.kind).is_some_and(|k| {
                                if threat.flying {
                                    k.air_range > 0.0
                                } else {
                                    k.ground_range > 0.0
                                }
                            })
                    });
                    let w_hp_frac = (w.health + w.shield) / (w.health_max + w.shield_max).max(1.0);
                    let w_damaged = w_hp_frac < 0.85;
                    let is_cloaked = threat.cloak == 1
                        || world.hidden_enemies.contains_key(&threat.tag)
                        || matches!(threat.kind, 498 | 500);
                    if !ally_aa_cover || w_damaged || is_cloaked {
                        if let Some(patch) =
                            super::mineral_escape::escape_patch(world, data, w, threat)
                        {
                            if !w.orders.first().is_some_and(|o| o.targets_unit(patch)) {
                                decisions.push(UnitDecision {
                                    tag: w.tag,
                                    kind: w.kind,
                                    ability: GATHER_ABILITY,
                                    target: Target::Unit(patch),
                                    intent: Intent::Escape,
                                    move_dir: None,
                                });
                            }
                            continue;
                        }
                        // Prefer mineral-walking to another safe mineral patch at this base
                        // before fleeing off the mineral line via MOVE (avoids 16 <-> 3666 thrash).
                        let safe_local_patch = home_halls
                            .iter()
                            .copied()
                            .min_by(|a, b| {
                                let da = (f64::from(a.0) - wp.0).powi(2)
                                    + (f64::from(a.1) - wp.1).powi(2);
                                let db = (f64::from(b.0) - wp.0).powi(2)
                                    + (f64::from(b.1) - wp.1).powi(2);
                                da.total_cmp(&db)
                            })
                            .and_then(|(hx, hy)| {
                                world
                                    .neutral
                                    .values()
                                    .filter(|p| {
                                        p.mineral_contents > 0
                                            && !world.dead_units.contains(&p.tag)
                                            && distance_sq(xy(p), (f64::from(hx), f64::from(hy)))
                                                <= 11.5_f64.powi(2)
                                            && distance_sq(xy(p), xy(threat))
                                                > (threat_reach + 1.0).powi(2)
                                            && !point_in_hazards(xy(p), w.radius + 0.5, hazards)
                                    })
                                    .min_by(|a, b| super::by_distance(wp, a, b))
                            });
                        if let Some(patch) = safe_local_patch {
                            if !w.orders.first().is_some_and(|o| o.targets_unit(patch.tag)) {
                                decisions.push(UnitDecision {
                                    tag: w.tag,
                                    kind: w.kind,
                                    ability: GATHER_ABILITY,
                                    target: Target::Unit(patch.tag),
                                    intent: Intent::Escape,
                                    move_dir: None,
                                });
                            }
                            continue;
                        }
                        let w_track = self.tracks.get(&w.tag);
                        let w_cd = !w.orders.is_empty()
                            && w_track.and_then(|t| t.last_worker_tick).is_some_and(|lt| {
                                world.tick.saturating_sub(lt) < WORKER_ORDER_COOLDOWN_LOOPS
                            });
                        if !w_cd {
                            let away = direction(xy(threat), wp);
                            if let Some((rx, ry)) =
                                resolve_move_destination(world, data, map, w, away, 4.5, hazards)
                            {
                                let target = Target::Point {
                                    x: rx as f32,
                                    y: ry as f32,
                                };
                                if !has_equivalent_active_order(w, MOVE, target) {
                                    decisions.push(UnitDecision {
                                        tag: w.tag,
                                        kind: w.kind,
                                        ability: MOVE,
                                        target,
                                        intent: Intent::Escape,
                                        move_dir: Some((away.cos(), away.sin())),
                                    });
                                }
                            }
                        }
                        continue;
                    }
                }
            }

            if visible_enemies.is_empty() {
                continue;
            }

            let mut ally_w = 0usize;
            let mut ally_a = 0usize;
            for ally in world.allies.values() {
                if ally.tag == w.tag
                    || ally.health <= 0.0
                    || ally.hallucination
                    || world.dead_units.contains(&ally.tag)
                {
                    continue;
                }
                if distance_sq(wp, xy(ally)) <= r12_sq {
                    let ap = bundle.unit_prop(ally.kind);
                    let is_struct = ap[7] > 0.5
                        || data.units.get(&ally.kind).is_some_and(|k| k.structure)
                        || town_hall(ally, world);
                    if ap[5] > 0.5 || worker(ally) {
                        ally_w += 1;
                    } else if !is_struct && !is_passive_non_threat(ally) {
                        ally_a += 1;
                    }
                }
            }

            let is_mass_worker_group = ally_w >= 3 && ally_a == 0;
            let is_attacking_group = ally_w >= 1 && ally_a == 0;
            let scan_r2 = if is_attacking_group { r14_sq } else { r10_sq };
            let mut near_e: Vec<&Unit> = visible_enemies
                .iter()
                .copied()
                .filter(|e| distance_sq(wp, xy(e)) <= scan_r2)
                .collect();
            if near_e.is_empty() {
                continue;
            }
            let nearest_enemy_hall = near_e
                .iter()
                .copied()
                .filter(|e| town_hall(e, world))
                .min_by(|a, b| super::by_distance(wp, a, b));
            if near_e
                .iter()
                .any(|e| !is_unarmed_structure(e, data) && !is_passive_non_threat(e))
            {
                near_e.retain(|e| !is_unarmed_structure(e, data) && !is_passive_non_threat(e));
            }
            near_e.sort_by(|a, b| super::by_distance(wp, a, b));
            let nearest = near_e[0];
            let nd = distance_sq(wp, xy(nearest)).sqrt() as f32;
            let (ux, uy) = local_frame(wp, xy(nearest));

            let mut home_dist = 24.0_f32;
            let mut home_along = 0.0_f32;
            let mut home_across = 0.0_f32;
            if let Some(&(hx, hy)) = home_halls.iter().min_by(|a, b| {
                let da = (f64::from(a.0) - wp.0).powi(2) + (f64::from(a.1) - wp.1).powi(2);
                let db = (f64::from(b.0) - wp.0).powi(2) + (f64::from(b.1) - wp.1).powi(2);
                da.total_cmp(&db)
            }) {
                let hd = (f64::from(hx) - wp.0).hypot(f64::from(hy) - wp.1) as f32;
                home_dist = hd;
                if hd > 1e-5 {
                    let (hl, hc) = project_local((f64::from(hx), f64::from(hy)), wp, ux, uy);
                    home_along = hl / hd;
                    home_across = hc / hd;
                }
            }

            let enemy_w_cnt = near_e.iter().filter(|e| worker(e)).count();
            let attacking_worker_rush = is_attacking_group
                && home_dist >= 14.0
                && (enemy_w_cnt >= 1 || nearest_enemy_hall.is_some());
            let mass_wvw = is_mass_worker_group && enemy_w_cnt >= 3;
            let defending_worker_rush = is_mass_worker_group && enemy_w_cnt >= 5;

            if rush_and_repair_only
                && repair_target.is_none()
                && !attacking_worker_rush
                && !defending_worker_rush
            {
                continue;
            }

            let race_idx = match w.kind {
                45 => 0,
                84 => 1,
                _ => 2,
            };
            let enemy_idx = bundle.unit_idx(nearest.kind);
            let track = self.tracks.get(&w.tag);
            let worker_cadence = Cadence::for_temperature(self.config.temperature);
            let worker_cd_blocks = !w.orders.is_empty()
                && track
                    .and_then(|t| t.last_worker_tick)
                    .is_some_and(|lt| world.tick.saturating_sub(lt) < WORKER_ORDER_COOLDOWN_LOOPS);

            // Attacking worker rush arriving on the far side of an enemy TownHall before seeing
            // defending miners: sweep directly into the Hall's mineral line instead of fleeing.
            if attacking_worker_rush
                && enemy_w_cnt == 0
                && let Some(hall) = nearest_enemy_hall
            {
                if !worker_cd_blocks {
                    let sweep_pt =
                        mineral_line_centroid_for_hall(world, hall).unwrap_or_else(|| {
                            let hp = xy(hall);
                            step(hp, direction(wp, hp), 4.0)
                        });
                    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                    let tx = sweep_pt
                        .0
                        .clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0)
                        as f32;
                    let ty = sweep_pt
                        .1
                        .clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0)
                        as f32;
                    let target = Target::Point { x: tx, y: ty };
                    if !has_equivalent_active_order(w, ATTACK, target) {
                        decisions.push(UnitDecision {
                            tag: w.tag,
                            kind: w.kind,
                            ability: ATTACK,
                            target,
                            intent: Intent::Routine,
                            move_dir: unit_direction_vec(wp, (f64::from(tx), f64::from(ty))),
                        });
                    }
                }
                continue;
            }

            let v2_feats = build_worker_v2_features(
                bundle,
                world,
                data,
                w,
                race_idx,
                nearest,
                nd,
                (ux, uy),
                &near_e,
                ally_w,
                ally_a,
                home_dist,
                home_along,
                home_across,
                &enemy_halls,
                fallback_enemy_base,
                track,
            );

            // Use worker_policy_v2 when loaded; otherwise run mass-WvW tactical brawl fallback
            // for attacking/defending 4+ worker rushes and legacy worker_policy for normal defense.
            if let Some(logits_v2) = bundle.worker_v2_forward(enemy_idx, &v2_feats) {
                let mut decode_logits = logits_v2;
                let w_hp_frac = (w.health + w.shield) / (w.health_max + w.shield_max).max(1.0);
                // Healthy workers committed to an attacking or defending worker rush must engage
                // rather than fleeing out of sight range on contact; wounded workers keep escape.
                if (attacking_worker_rush || defending_worker_rush)
                    && enemy_w_cnt >= 1
                    && w_hp_frac > 0.45
                {
                    decode_logits[0] = -1e9; // ContinueMine
                    decode_logits[1] = -1e9; // MineralWalkEscape
                    decode_logits[5] = -1e9; // FleeAway
                }
                // Early PvT Reaper cliff-chase guard: keep Probes from chasing a kiting Reaper
                // away from their mineral line / across cliffs where they take free shots.
                if w.kind == 84
                    && nearest.kind == 49
                    && !attacking_worker_rush
                    && (nd > 3.0 || home_dist > 9.5)
                {
                    decode_logits[3] = -1e9; // FocusLowHpWorker
                    decode_logits[4] = -1e9; // AttackMoveCluster
                }
                let cls = deterministic_sample(
                    &decode_logits,
                    self.config.temperature,
                    self.config.seed,
                    world.tick / worker_cadence.epoch_loops,
                    w.tag,
                );
                let before_len = decisions.len();
                if !worker_cd_blocks
                    && let Some(dec) = execute_worker_v2_action(
                        world,
                        data,
                        map,
                        w,
                        nearest,
                        &near_e,
                        hazards,
                        cls,
                        repair_target,
                    )
                {
                    decisions.push(dec);
                }
                if self.logger.is_some() {
                    let rec = WorkerV2LogRecord {
                        kind: "worker_v2",
                        tick: world.tick,
                        unit_tag: w.tag,
                        unit_kind: w.kind,
                        race: ["T", "P", "Z"][race_idx.min(2)],
                        enemy_idx,
                        worker_v2_feats: &v2_feats,
                        chosen_action: cls as u8,
                        worker_v2_logits: logits_v2,
                        emitted: decisions.len() > before_len,
                        hp: finite_or_zero(w.health),
                        shield: finite_or_zero(w.shield),
                        x: finite_or_zero(w.x),
                        y: finite_or_zero(w.y),
                        nearest_enemy_dist: finite_or_zero(nd),
                    };
                    self.log_json_line(&rec);
                }
                continue;
            }

            if mass_wvw {
                let max_v = (w.health_max + w.shield_max).max(1.0);
                let hp_frac = (w.health + w.shield) / max_v;
                let cls = if hp_frac <= 0.35 && w.cooldown > 0.5 {
                    if super::mineral_escape::escape_patch(world, data, w, nearest).is_some() {
                        1 // MineralWalkEscape
                    } else {
                        5 // FleeAway
                    }
                } else if nd <= 3.0 {
                    3 // FocusLowHpWorker
                } else {
                    4 // AttackMoveCluster
                };
                let before_len = decisions.len();
                if !worker_cd_blocks
                    && let Some(dec) = execute_worker_v2_action(
                        world,
                        data,
                        map,
                        w,
                        nearest,
                        &near_e,
                        hazards,
                        cls,
                        repair_target,
                    )
                {
                    decisions.push(dec);
                }
                if self.logger.is_some() {
                    let mut pseudo = [0.0_f32; NUM_WORKER_V2_ACTIONS];
                    pseudo[cls] = 1.0;
                    let rec = WorkerV2LogRecord {
                        kind: "worker_v2",
                        tick: world.tick,
                        unit_tag: w.tag,
                        unit_kind: w.kind,
                        race: ["T", "P", "Z"][race_idx.min(2)],
                        enemy_idx,
                        worker_v2_feats: &v2_feats,
                        chosen_action: cls as u8,
                        worker_v2_logits: pseudo,
                        emitted: decisions.len() > before_len,
                        hp: finite_or_zero(w.health),
                        shield: finite_or_zero(w.shield),
                        x: finite_or_zero(w.x),
                        y: finite_or_zero(w.y),
                        nearest_enemy_dist: finite_or_zero(nd),
                    };
                    self.log_json_line(&rec);
                }
                continue;
            }

            if rush_and_repair_only {
                continue;
            }

            let es = bundle.unit_prop(nearest.kind);
            let mut vec = [0.0_f32; WORKER_FEAT_DIM];
            vec[race_idx] = 1.0;
            vec[3] = (nd / ENGAGEMENT_RADIUS).min(1.0);
            vec[4] = (near_e.len() as f32).ln_1p() / 4.0;
            vec[5] = (ally_w as f32).ln_1p() / 4.0;
            vec[6] = (ally_a as f32).ln_1p() / 4.0;
            vec[7] = if es[5] > 0.5 || worker(nearest) {
                1.0
            } else {
                0.0
            };
            vec[8] = if es[4] > 0.5 || nearest.flying {
                1.0
            } else {
                0.0
            };
            vec[9] = if es[6] > 0.5 { 1.0 } else { 0.0 };
            vec[10] = es[3].min(1.0);
            vec[11] = (home_dist / 16.0).min(1.0);
            vec[12] = home_along;
            vec[13] = home_across;
            if let Some(prev_cls) = track.and_then(|t| t.last_worker_cls) {
                match prev_cls {
                    0 => vec[14] = 1.0,
                    1 => vec[15] = 1.0,
                    2 | 3 => vec[16] = 1.0,
                    4 => vec[17] = 1.0,
                    _ => {}
                }
            }

            let Some(logits) = bundle.worker_forward(enemy_idx, &vec) else {
                continue;
            };
            let cls = deterministic_sample(
                &logits,
                self.config.temperature,
                self.config.seed,
                world.tick / worker_cadence.epoch_loops,
                w.tag,
            );
            let before_len = decisions.len();
            if !worker_cd_blocks {
                match cls {
                    0 => {} // ContinueMine
                    1 => {
                        // MineralWalkEscape
                        if let Some(patch) =
                            super::mineral_escape::escape_patch(world, data, w, nearest)
                            && !w.orders.first().is_some_and(|o| o.targets_unit(patch))
                        {
                            decisions.push(UnitDecision {
                                tag: w.tag,
                                kind: w.kind,
                                ability: GATHER_ABILITY,
                                target: Target::Unit(patch),
                                intent: Intent::Escape,
                                move_dir: None,
                            });
                        }
                    }
                    2 => {
                        // PullTarget
                        if !nearest.flying
                            && targetable(nearest)
                            && !already_attacking(world, &[w.tag], nearest.tag)
                        {
                            decisions.push(UnitDecision {
                                tag: w.tag,
                                kind: w.kind,
                                ability: ATTACK,
                                target: Target::Unit(nearest.tag),
                                intent: Intent::Routine,
                                move_dir: None,
                            });
                        }
                    }
                    3 => {
                        // PullAttackPoint
                        if !nearest.flying && map.pathable(nearest.x, nearest.y) {
                            let target = Target::Point {
                                x: nearest.x,
                                y: nearest.y,
                            };
                            if !has_equivalent_active_order(w, ATTACK, target) {
                                decisions.push(UnitDecision {
                                    tag: w.tag,
                                    kind: w.kind,
                                    ability: ATTACK,
                                    target,
                                    intent: Intent::Routine,
                                    move_dir: None,
                                });
                            }
                        }
                    }
                    4 => {
                        // FleeAway
                        let away = direction(xy(nearest), wp);
                        if let Some((x, y)) =
                            resolve_move_destination(world, data, map, w, away, 3.5, hazards)
                        {
                            let target = Target::Point {
                                x: x as f32,
                                y: y as f32,
                            };
                            if !has_equivalent_active_order(w, MOVE, target) {
                                decisions.push(UnitDecision {
                                    tag: w.tag,
                                    kind: w.kind,
                                    ability: MOVE,
                                    target,
                                    intent: Intent::Escape,
                                    move_dir: Some((away.cos(), away.sin())),
                                });
                            }
                        }
                    }
                    _ => {}
                }
            }
            if self.logger.is_some() {
                let rec = WorkerLogRecord {
                    kind: "worker",
                    tick: world.tick,
                    unit_tag: w.tag,
                    unit_kind: w.kind,
                    race: ["T", "P", "Z"][race_idx.min(2)],
                    enemy_idx,
                    worker_feats: &vec,
                    chosen_action: cls as u8,
                    worker_logits: logits,
                    emitted: decisions.len() > before_len,
                    hp: finite_or_zero(w.health),
                    shield: finite_or_zero(w.shield),
                    x: finite_or_zero(w.x),
                    y: finite_or_zero(w.y),
                    nearest_enemy_dist: finite_or_zero(nd),
                };
                self.log_json_line(&rec);
            }
        }
        self.flush_logger();
        batch_proposals(world, map, decisions)
    }

    /// Execute the unified pro combat execution layer (`ProImitation` == `ProHybrid` combat).
    /// Zero legacy micro gates (`focus()`, `spacing::kite`, `READY_COOLDOWN=5.5`) apply here.
    pub(super) fn plan_front(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        tags: &[u64],
        hazards: &[Hazard],
        _hybrid: bool,
    ) -> Vec<super::Proposal> {
        let world = frame.world;
        if tags.is_empty() {
            return Vec::new();
        }
        let mut sorted_tags: Vec<u64> = tags.to_vec();
        sorted_tags.sort_unstable();
        sorted_tags.dedup();

        let mut visible_enemies: Vec<&Unit> = world
            .enemies
            .values()
            .filter(|e| {
                e.tag != 0
                    && e.health > 0.0
                    && !e.hallucination
                    && e.cloak != 1
                    && !world.dead_units.contains(&e.tag)
                    && enemy_visible(world, e)
            })
            .collect();
        visible_enemies.sort_unstable_by_key(|e| e.tag);

        // Mobile detector illumination (Observer 82, Overseer 129, Raven 56): steer toward any
        // nearby undetected cloaked/burrowed enemy (`world.hidden_enemies` or `EffectId == 12`
        // LurkerSpines) AND keep `detector_seen` active at an 8-9t standoff whenever a detected
        // cloaked/burrowed enemy (`is_burrowed || cloak == 2 || cloak == 3` burrowed kind) is in
        // combat range, preventing reveal-then-flee re-cloak oscillation (#571 pg34-07).
        let mut detector_decisions = Vec::new();
        let mut detector_seen = BTreeSet::new();
        // `(pos, revealed, is_flying)` for cloaked/burrowed detection clustering (#571, #728).
        let mut detect_targets: Vec<(Point, bool, bool)> = Vec::new();
        for e in world.hidden_enemies.values() {
            if !e.hallucination && !world.dead_units.contains(&e.tag) {
                detect_targets.push((xy(e), false, e.flying || e.kind == 55));
            }
        }
        for ef in &world.effects {
            if ef.id == 12
                && ef.alliance != 1
                && let Some(&(lx, ly)) = ef.positions.first()
            {
                let lp = (f64::from(lx), f64::from(ly));
                if !detect_targets
                    .iter()
                    .any(|&(p, _, _)| distance_sq(p, lp) <= 9.0)
                {
                    detect_targets.push((lp, false, false));
                }
            }
        }
        let mut combat_ally_pts: Vec<Point> = Vec::new();
        let mut aa_ally_pts: Vec<Point> = Vec::new();
        for t in &sorted_tags {
            let Some(a) = world.allies.get(t) else {
                continue;
            };
            if a.health <= 0.0 || a.hallucination || matches!(a.kind, 56 | 82 | 129) || worker(a) {
                continue;
            }
            if let Some(k) = data.units.get(&a.kind)
                && !k.structure
                && (k.ground_range > 0.0 || k.air_range > 0.0)
            {
                let ap = xy(a);
                combat_ally_pts.push(ap);
                if k.air_range > 0.0 {
                    aa_ally_pts.push(ap);
                }
            }
        }
        for &e in &visible_enemies {
            let needs_detection = e.is_burrowed
                || e.cloak == 2
                || (e.cloak == 3 && matches!(e.kind, 115 | 118 | 127 | 493 | 500 | 503 | 689));
            if !needs_detection {
                continue;
            }
            let ep = xy(e);
            let in_combat_range = combat_ally_pts.is_empty()
                || combat_ally_pts
                    .iter()
                    .any(|&ap| distance_sq(ap, ep) <= 18.0_f64.powi(2));
            if in_combat_range {
                detect_targets.push((ep, true, e.flying || e.kind == 55));
            }
        }
        if !detect_targets.is_empty() {
            let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
            let enemy_aa: Vec<(Point, f64)> = visible_enemies
                .iter()
                .filter_map(|e| {
                    let k = data.units.get(&e.kind)?;
                    (k.air_range > 0.0).then(|| (xy(e), (f64::from(k.air_range) + 1.5).max(7.5)))
                })
                .collect();
            for &tag in &sorted_tags {
                let Some(u) = world.allies.get(&tag) else {
                    continue;
                };
                if !matches!(u.kind, 56 | 82 | 129)
                    || u.health <= 0.0
                    || u.hallucination
                    || world.dead_units.contains(&tag)
                {
                    continue;
                }
                let up = xy(u);
                if let Some(&(dt0, _, _)) = detect_targets
                    .iter()
                    .filter(|&&(p, _, _)| distance_sq(up, p) <= 28.0_f64.powi(2))
                    .min_by(|a, b| distance_sq(up, a.0).total_cmp(&distance_sq(up, b.0)))
                {
                    // Cluster nearby cloaked/burrowed units (<= 10t of nearest) so groups like 3
                    // cloaked Banshees stay jointly inside 11.0t detection radius without dropping
                    // trailing raiders back into cloak (#728 cliff29-02).
                    let cluster: Vec<(Point, bool, bool)> = detect_targets
                        .iter()
                        .copied()
                        .filter(|&(p, _, _)| distance_sq(dt0, p) <= 100.0)
                        .collect();
                    let inv_c = 1.0 / cluster.len().max(1) as f64;
                    let dt = cluster.iter().fold((0.0, 0.0), |(ax, ay), &(p, _, _)| {
                        (ax + p.0 * inv_c, ay + p.1 * inv_c)
                    });
                    let cluster_r = cluster
                        .iter()
                        .map(|&(p, _, _)| distance_sq(dt, p).sqrt())
                        .fold(0.0_f64, f64::max)
                        .min(5.0);
                    let any_unrevealed = cluster.iter().any(|&(_, rev, _)| !rev);
                    let any_flying = cluster.iter().any(|&(_, _, fly)| fly);
                    let revealed = !any_unrevealed;
                    let d = distance_sq(up, dt).sqrt();
                    let desired_r = if enemy_aa.is_empty() {
                        (8.5 - cluster_r).clamp(4.5, 7.5)
                    } else if revealed {
                        8.5
                    } else {
                        7.5
                    };
                    // Anchor standoff side toward friendly AA-capable defenders (Queens/Hydras/
                    // Marines/Stalkers) when detecting flying cloaked raiders, else combat ally
                    // centroid -- never a single flanking melee unit on the far side (#728).
                    let ally_centroid = |pts: &[Point]| -> Option<Point> {
                        let (sx, sy, n) = pts
                            .iter()
                            .copied()
                            .filter(|&ap| distance_sq(dt, ap) <= 400.0)
                            .fold((0.0_f64, 0.0_f64, 0usize), |(ax, ay, c), p| {
                                (ax + p.0, ay + p.1, c + 1)
                            });
                        (n > 0).then(|| (sx / n as f64, sy / n as f64))
                    };
                    let preferred_anchor = if any_flying {
                        ally_centroid(&aa_ally_pts).or_else(|| ally_centroid(&combat_ally_pts))
                    } else {
                        ally_centroid(&combat_ally_pts)
                    };
                    let base_dir = if let Some(ally_pt) = preferred_anchor
                        && distance_sq(dt, ally_pt) > 0.25
                    {
                        direction(dt, ally_pt)
                    } else {
                        direction(dt, up)
                    };
                    // Pick the safest point inside the 11.0t detection radius around `dt`
                    // (searching radii [desired_r, 9.5, 10.3] x 12 angles) so the detector
                    // stays >= 7.5t (and >= air_range + 1.5t) away from enemy anti-air
                    // (Hydralisks, Marines, Spores) without re-cloaking the target (#599 pg34-07).
                    let clamp_pt = |pt: Point| -> Point {
                        (
                            pt.0.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0),
                            pt.1.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0),
                        )
                    };
                    let min_aa_margin = |pt: Point| -> f64 {
                        enemy_aa
                            .iter()
                            .map(|&(aa, req_r)| distance_sq(pt, aa).sqrt() - req_r)
                            .fold(f64::INFINITY, f64::min)
                    };
                    let up_aa_margin = min_aa_margin(up);
                    let mut best_pt = clamp_pt(step(dt, base_dir, desired_r));
                    let mut best_margin = min_aa_margin(best_pt);
                    if !enemy_aa.is_empty() && best_margin < 0.5 {
                        const ANGLES: [f64; 12] = [
                            0.0,
                            std::f64::consts::FRAC_PI_6,
                            -std::f64::consts::FRAC_PI_6,
                            std::f64::consts::FRAC_PI_3,
                            -std::f64::consts::FRAC_PI_3,
                            std::f64::consts::FRAC_PI_2,
                            -std::f64::consts::FRAC_PI_2,
                            2.0 * std::f64::consts::FRAC_PI_3,
                            -2.0 * std::f64::consts::FRAC_PI_3,
                            5.0 * std::f64::consts::FRAC_PI_6,
                            -5.0 * std::f64::consts::FRAC_PI_6,
                            std::f64::consts::PI,
                        ];
                        let mut found_safe = false;
                        let mut best_safe_cost = f64::INFINITY;
                        for r in [desired_r, 9.5, 10.3] {
                            for offset in ANGLES {
                                let cand = clamp_pt(step(dt, base_dir + offset, r));
                                let margin = min_aa_margin(cand);
                                if margin >= 0.5 {
                                    let mid = ((up.0 + cand.0) * 0.5, (up.1 + cand.1) * 0.5);
                                    let mid_pen = if min_aa_margin(mid) < -0.5 {
                                        100.0
                                    } else {
                                        0.0
                                    };
                                    let cost = mid_pen
                                        + distance_sq(up, cand).sqrt()
                                        + (r - desired_r) * 0.5
                                        + offset.abs() * 0.5;
                                    if !found_safe || cost < best_safe_cost {
                                        found_safe = true;
                                        best_safe_cost = cost;
                                        best_margin = margin;
                                        best_pt = cand;
                                    }
                                } else if !found_safe && margin > best_margin {
                                    best_margin = margin;
                                    best_pt = cand;
                                }
                            }
                        }
                    }
                    // Always claim the detector in `detector_seen` so AA-avoidance never
                    // pushes it past 11.0t and re-cloaks the burrowed/cloaked enemy.
                    detector_seen.insert(tag);
                    let in_aa_danger = up_aa_margin < 0.0;
                    let best_r = distance_sq(dt, best_pt).sqrt();
                    let min_hold_r = if enemy_aa.is_empty() { 4.0 } else { 7.0 };
                    let max_hold_r = if enemy_aa.is_empty() {
                        (desired_r + 1.0)
                            .min(10.0 - cluster_r)
                            .max(min_hold_r + 1.0)
                    } else {
                        (best_r + 0.7)
                            .max(if revealed { 9.2 } else { 8.5 })
                            .min(10.6)
                    };
                    let aa_peel = in_aa_danger && best_margin > up_aa_margin + 0.25;
                    let cluster_edge_out = best_margin >= 0.0
                        && cluster
                            .iter()
                            .any(|&(p, _, _)| distance_sq(up, p) > 10.2_f64.powi(2));
                    let need_reposition = if revealed {
                        d > max_hold_r || d < min_hold_r || aa_peel || cluster_edge_out
                    } else {
                        d > max_hold_r || aa_peel || cluster_edge_out
                    };
                    if need_reposition {
                        let target = Target::Point {
                            x: best_pt.0 as f32,
                            y: best_pt.1 as f32,
                        };
                        if !has_equivalent_active_order(u, MOVE, target) {
                            detector_decisions.push(UnitDecision {
                                tag,
                                kind: u.kind,
                                ability: MOVE,
                                target,
                                intent: Intent::Routine,
                                move_dir: unit_direction_vec(up, best_pt),
                            });
                        }
                    }
                }
            }
        }
        if visible_enemies.is_empty() {
            return batch_proposals(world, map, detector_decisions);
        }

        let Some(bundle) = &self.model else {
            return fallback_point_engage(
                world,
                data,
                map,
                &sorted_tags,
                &visible_enemies,
                hazards,
            );
        };

        let own_race_idx = detect_own_race_idx(world, data, &sorted_tags);
        let enemy_race_idx = self
            .known_enemy_race
            .or_else(|| detect_enemy_race_idx_opt(data, &visible_enemies))
            .unwrap_or(0);
        let home_halls: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world))
            .map(|h| (h.x, h.y))
            .collect();
        let home_pos = nearest_friendly_hall_center(world, &sorted_tags)
            .or_else(|| map.start_locations.first().copied());
        let enemy_base_pos = estimate_enemy_base(world, map, home_pos);
        let front_id = sorted_tags[0];
        let mut front_ctx = build_front_context(world, data, &sorted_tags, &visible_enemies);
        for &(cast_tick, _, pt) in &self.recent_aoe_casts {
            if world.tick.saturating_sub(cast_tick) <= AOE_DEDUP_MEMORY_LOOPS {
                front_ctx.reserved_aoe_points.push(pt);
            }
        }
        for h in hazards {
            front_ctx.reserved_aoe_points.push(h.point);
        }

        let mut decisions = detector_decisions;
        let mut seen = detector_seen;
        let v3_model_first = bundle.schema >= SCHEMA_VERSION_V3;
        let active_hazards_v4 = if bundle.schema >= SCHEMA_VERSION_V4 {
            collect_live_hazards_v4(world, &self.hazard_effect_births, &self.hazard_unit_births)
        } else {
            Vec::new()
        };

        // Full-game away-from-home severely-outnumbered disengage gate:
        // ONLY active in full-game macro context (live friendly Town Hall + >= 12 workers, NEVER
        // on tactical drills or multi-front skirmishes), when far from home (> 28t), locally
        // crushed (val_adv < -0.45 including armed static defenses), AND substantial friendly
        // home-rally reinforcements (>= 8.0 supply within 22t of a Town Hall and out of enemy
        // contact > 14t) exist outside this front.
        let front_crushed_home: Option<(f32, f32)> =
            (!home_halls.is_empty()).then_some(()).and_then(|()| {
                let live_workers = world
                    .allies
                    .values()
                    .filter(|u| {
                        worker(u)
                            && u.health > 0.0
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if live_workers < 12 {
                    return None;
                }
                let (hx, hy) = nearest_friendly_hall_center(world, &sorted_tags)?;
                let mut fcx = 0.0_f64;
                let mut fcy = 0.0_f64;
                let mut f_cnt = 0usize;
                let mut front_ally_val = 0.0_f32;
                let mut front_tag_set: BTreeSet<u64> = BTreeSet::new();
                for &t in &sorted_tags {
                    front_tag_set.insert(t);
                    if let Some(u) = world.allies.get(&t)
                        && u.health > 0.0
                        && !u.hallucination
                        && !world.dead_units.contains(&t)
                    {
                        fcx += f64::from(u.x);
                        fcy += f64::from(u.y);
                        f_cnt += 1;
                        front_ally_val += bundle.unit_prop(u.kind)[3];
                    }
                }
                if f_cnt == 0 {
                    return None;
                }
                let front_center = (fcx / f_cnt as f64, fcy / f_cnt as f64);
                let hp_pt = (f64::from(hx), f64::from(hy));
                if distance_sq(front_center, hp_pt) <= 28.0_f64.powi(2) {
                    return None;
                }
                let reinforcements_supply: f32 = world
                    .allies
                    .values()
                    .filter(|u| {
                        !front_tag_set.contains(&u.tag)
                            && u.health > 0.0
                            && u.progress >= 1.0
                            && !u.hallucination
                            && !u.lifted()
                            && !worker(u)
                            && !world.dead_units.contains(&u.tag)
                            && data.units.get(&u.kind).is_some_and(|k| {
                                !k.structure
                                    && k.movement_speed > 0.0
                                    && (k.ground_range > 0.0 || k.air_range > 0.0)
                            })
                            && home_halls.iter().any(|&(bx, by)| {
                                distance_sq(xy(u), (f64::from(bx), f64::from(by)))
                                    <= 22.0_f64.powi(2)
                            })
                            && !visible_enemies
                                .iter()
                                .any(|e| distance_sq(xy(u), xy(e)) <= 14.0_f64.powi(2))
                    })
                    .map(|u| data.units.get(&u.kind).map_or(0.0, |k| k.food_required))
                    .sum();
                if reinforcements_supply < 8.0 {
                    return None;
                }
                let scan_r2 = 20.0_f64.powi(2);
                let mut front_enemy_val = 0.0_f32;
                for &e in &visible_enemies {
                    if distance_sq(front_center, xy(e)) > scan_r2 {
                        continue;
                    }
                    let p = bundle.unit_prop(e.kind);
                    if p[5] > 0.5 {
                        continue;
                    }
                    if p[7] <= 0.5 || p[0] > 0.0 || p[1] > 0.0 {
                        let v = if e.kind == 24 { p[3].max(0.30) } else { p[3] };
                        front_enemy_val += v;
                    }
                }
                let val_adv =
                    (front_ally_val - front_enemy_val) / (front_ally_val + front_enemy_val + 0.25);
                (val_adv < -0.45).then_some((hx, hy))
            });

        // Unified squad-wide Stim: when any Bio unit on this front qualifies for Stim,
        // stim all eligible unbuffed Marines/Marauders within STIM_SQUAD_RADIUS together in
        // one batched command, gated by a per-front Stim cooldown.
        if world.upgrades.contains(&15) {
            let front_stim_ready = sorted_tags.iter().all(|t| {
                self.tracks
                    .get(t)
                    .and_then(|tr| tr.last_stim_tick)
                    .is_none_or(|lt| world.tick.saturating_sub(lt) >= STIM_FRONT_COOLDOWN_LOOPS)
            });
            if front_stim_ready {
                let trigger_positions: Vec<Point> = sorted_tags
                    .iter()
                    .filter_map(|t| world.allies.get(t))
                    .filter(|u| {
                        u.health > 0.0
                            && !u.hallucination
                            && !u.lifted()
                            && data.units.get(&u.kind).is_some_and(|k| {
                                super::stim::worthwhile(u, k, &visible_enemies, data)
                            })
                            && u.ready
                                .as_ref()
                                .is_none_or(|r| r.iter().any(|&id| matches!(id, 3675 | 253 | 380)))
                    })
                    .map(xy)
                    .collect();
                if !trigger_positions.is_empty() {
                    let r2 = STIM_SQUAD_RADIUS * STIM_SQUAD_RADIUS;
                    for &tag in &sorted_tags {
                        let Some(u) = world.allies.get(&tag) else {
                            continue;
                        };
                        let cost = match u.kind {
                            48 => 10.0,
                            51 => 20.0,
                            _ => continue,
                        };
                        if u.health <= cost
                            || u.health <= u.health_max * 0.5
                            || u.hallucination
                            || u.lifted()
                            || u.buffs.iter().any(|b| matches!(*b, 24 | 27))
                            || !u
                                .ready
                                .as_ref()
                                .is_none_or(|r| r.iter().any(|&id| matches!(id, 3675 | 253 | 380)))
                        {
                            continue;
                        }
                        if trigger_positions
                            .iter()
                            .any(|&tp| distance_sq(xy(u), tp) <= r2)
                        {
                            seen.insert(tag);
                            // Use unit-specific Stim IDs (380 Marine, 253 Marauder) so SC2
                            // Base75689 never double-stims mixed Marine+Marauder batches.
                            decisions.push(UnitDecision {
                                tag,
                                kind: u.kind,
                                ability: specific_stim_ability(u.kind),
                                target: Target::None,
                                intent: Intent::Routine,
                                move_dir: None,
                            });
                        }
                    }
                }
            }
        }

        for &tag in &sorted_tags {
            if !seen.insert(tag) {
                continue;
            }
            let Some(unit) = world.allies.get(&tag) else {
                continue;
            };
            let Some(kind) = data.units.get(&unit.kind) else {
                continue;
            };
            if unit.health <= 0.0
                || unit.hallucination
                || unit.lifted()
                || crate::perception::in_stasis(unit)
                || kind.structure
                || is_morphing(unit)
            {
                continue;
            }

            // Preserve in-flight or channeling combat casts (Snipe, EMP, Storm, Bile, etc.)
            // AND active race-specific transport unload orders (396 Medivac, 913 WarpPrism,
            // 1408 OverlordTransport, 3664/3669) so transports do not cancel their own drop
            // with MOVE (16) or target-thrash every 8-16 loops before arriving (#728 harass30-02).
            let in_hazard = !unit.flying && overlapping(unit, hazards);
            let has_active_unload = unit.cargo_space_taken > 0
                && unit.orders.first().is_some_and(|o| {
                    matches!(o.ability, 396 | 913 | 1408 | 3664 | 3669)
                        && o.point_xy().is_none_or(|(px, py)| {
                            let pt = (f64::from(px), f64::from(py));
                            let hp_frac = (unit.health + unit.shield)
                                / (unit.health_max + unit.shield_max).max(1.0);
                            let emergency_too_far =
                                hp_frac <= 0.30 && distance_sq(xy(unit), pt) > 9.0;
                            !emergency_too_far
                                && transport_unload_site_clear(world, data, map, pt)
                                && !point_in_hazards(pt, 0.75, hazards)
                        })
                });
            if (has_active_cast_order(bundle, unit) || has_active_unload) && !in_hazard {
                continue;
            }
            // If a ground unit is already walking cleanly out of all AoE hazards, let that
            // escape complete instead of re-issuing MOVE or cancelling back into the hazard.
            if in_hazard && already_exiting_hazard(unit, hazards) {
                continue;
            }

            // Steer spawned Disruptor Purification Nova orbs (733) into densest enemy ground cluster.
            if unit.kind == DISRUPTOR_NOVA_KIND {
                if let Some(dec) = steer_disruptor_nova(world, data, map, unit, &visible_enemies) {
                    decisions.push(dec);
                }
                continue;
            }

            // Steer spawned Adept Phase Shift Shades (801) independently toward enemy workers/backline.
            if unit.kind == ADEPT_SHADE_KIND {
                if let Some(dec) =
                    steer_adept_shade(world, map, unit, &visible_enemies, enemy_base_pos)
                {
                    decisions.push(dec);
                }
                continue;
            }

            // Collect local visible enemies within ENGAGEMENT_RADIUS (or weapon reach + 4).
            let span = ENGAGEMENT_RADIUS.max(kind.ground_range.max(kind.air_range) + 4.0);
            let span_sq = f64::from(span).powi(2);
            let mut local_enemies: Vec<&Unit> = visible_enemies
                .iter()
                .copied()
                .filter(|e| distance_sq(xy(unit), xy(e)) <= span_sq)
                .collect();
            if local_enemies.is_empty() {
                local_enemies = visible_enemies
                    .iter()
                    .copied()
                    .filter(|e| distance_sq(xy(unit), xy(e)) <= 24.0_f64.powi(2))
                    .collect();
            }
            if local_enemies.is_empty() {
                continue;
            }
            let is_v3_tactical_building = |e: &Unit| -> bool {
                matches!(
                    e.kind,
                    18 | 19
                        | 24
                        | 25
                        | 47
                        | 59
                        | 60
                        | 86
                        | 87
                        | 95
                        | 100
                        | 101
                        | 130
                        | 132
                        | 137
                        | 138
                        | 142
                        | 491
                        | 732
                        | 1910
                )
            };
            let mut v3_trailing_structures: Vec<&Unit> = Vec::new();
            if local_enemies
                .iter()
                .any(|e| !is_unarmed_structure(e, data) && !is_passive_non_threat(e))
            {
                if v3_model_first {
                    v3_trailing_structures = local_enemies
                        .iter()
                        .copied()
                        .filter(|e| {
                            (is_unarmed_structure(e, data) || is_passive_non_threat(e))
                                && is_v3_tactical_building(e)
                        })
                        .collect();
                    v3_trailing_structures.sort_by(|a, b| super::by_distance(xy(unit), a, b));
                }
                local_enemies
                    .retain(|e| !is_unarmed_structure(e, data) && !is_passive_non_threat(e));
            }
            // In schema=2 (legacy 86-unit vocab), filter 15-mineral Interceptors when a real
            // non-Interceptor target is in reach. In schema>=3 (117-unit MAT-lite), expose
            // Interceptors and Carriers natively so ProCombat v3 selects targets directly.
            if !v3_model_first {
                let has_reachable_non_interceptor = local_enemies.iter().any(|e| {
                    e.kind != 85
                        && targetable(e)
                        && (in_reach(unit, kind, e)
                            || (matches!(unit.kind, 35 | 80 | 112)
                                && weapon_range(kind, e) > 0.0
                                && distance_sq(xy(unit), xy(e))
                                    <= f64::from(
                                        weapon_range(kind, e) + unit.radius + e.radius + 4.0,
                                    )
                                    .powi(2)))
                });
                if has_reachable_non_interceptor {
                    local_enemies.retain(|e| e.kind != 85);
                }
            }
            local_enemies.sort_by(|a, b| super::by_distance(xy(unit), a, b));
            if v3_model_first
                && local_enemies.len() < K_ENEMIES
                && !v3_trailing_structures.is_empty()
            {
                let room = K_ENEMIES - local_enemies.len();
                for s in v3_trailing_structures.into_iter().take(room) {
                    if !local_enemies.iter().any(|e| e.tag == s.tag) {
                        local_enemies.push(s);
                    }
                }
            }
            let nearest_enemy = local_enemies[0];
            let (ux, uy) = local_frame(xy(unit), xy(nearest_enemy));
            let slot_enemies: Vec<&Unit> = if bundle.schema >= SCHEMA_VERSION_V4 {
                select_enemy_slots_v4(bundle, xy(unit), &local_enemies)
            } else {
                local_enemies.iter().copied().take(K_ENEMIES).collect()
            };

            // Runby mineral-line sweep: if armed mobile raiders only see a grounded enemy
            // TownHall whose adjacent mineral line is still fogged, push past the Hall toward
            // the minerals to uncover hidden workers instead of shooting a 1500-HP Hall.
            if !is_immobile_deployed(unit, kind)
                && !is_zero_weapon_caster(unit, kind)
                && local_enemies.iter().all(|e| is_unarmed_structure(e, data))
                && let Some(hall) = local_enemies
                    .iter()
                    .copied()
                    .find(|e| town_hall(e, world) && !e.flying && !e.lifted())
                && let Some((mx, my)) = mineral_line_centroid_for_hall(world, hall)
                && world.visibility(mx as f32, my as f32) != Some(2)
            {
                let sweep_cadence = Cadence::for_temperature(self.config.temperature);
                let track = self.tracks.get(&tag);
                let sweep_bypass = unit.orders.is_empty()
                    || has_distant_route_order(unit, nearest_enemy)
                    || unit
                        .orders
                        .first()
                        .is_some_and(|o| o.targets_unit(hall.tag));
                if !routine_cooldown_blocks(world, unit, track, ATTACK, sweep_bypass, sweep_cadence)
                {
                    let dir = direction(xy(unit), (mx, my));
                    let dest = if unit.flying || map.pathable(mx as f32, my as f32) {
                        Some((mx, my))
                    } else {
                        resolve_move_destination(world, data, map, unit, dir, 4.5, hazards)
                    };
                    if let Some((tx, ty)) = dest {
                        let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                        let target = Target::Point {
                            x: tx.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0) as f32,
                            y: ty.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0) as f32,
                        };
                        if !has_equivalent_active_order(unit, ATTACK, target) {
                            decisions.push(UnitDecision {
                                tag,
                                kind: unit.kind,
                                ability: ATTACK,
                                target,
                                intent: Intent::Routine,
                                move_dir: unit_direction_vec(xy(unit), (tx, ty)),
                            });
                        }
                    }
                }
                continue;
            }

            // Unified safety overlay: imminent Baneling splash defense.
            if !is_zero_weapon_caster(unit, kind)
                && !unit.flying
                && let Some(bane) = local_enemies.iter().copied().find(|e| {
                    e.kind == 9
                        && targetable(e)
                        && in_reach(unit, kind, e)
                        && immobile_attack_in_range(unit, kind, e)
                        && splash::projected_contact(frame, data, e, kind.ground_range).is_some()
                })
            {
                if !already_attacking(world, &[tag], bane.tag) {
                    decisions.push(UnitDecision {
                        tag,
                        kind: unit.kind,
                        ability: ATTACK,
                        target: Target::Unit(bane.tag),
                        intent: Intent::ReadyShot,
                        move_dir: None,
                    });
                }
                continue;
            }

            // Build local ally list within ENGAGEMENT_RADIUS (excluding self).
            let mut local_allies: Vec<&Unit> = frame
                .query_radius(Units::Allies, unit.x, unit.y, ENGAGEMENT_RADIUS)
                .into_iter()
                .filter(|a| {
                    a.tag != unit.tag
                        && a.health > 0.0
                        && !a.hallucination
                        && !a.lifted()
                        && !world.dead_units.contains(&a.tag)
                })
                .collect();
            local_allies.sort_by(|a, b| super::by_distance(xy(unit), a, b));

            let race_idx = race_idx_from_unit(kind.race).unwrap_or(own_race_idx);
            let track = self.tracks.get(&tag);
            let input = build_features(
                bundle,
                world,
                map,
                unit,
                race_idx,
                enemy_race_idx,
                (ux, uy),
                &local_enemies,
                &slot_enemies,
                &local_allies,
                &home_halls,
                enemy_base_pos,
                track,
                Some(&front_ctx),
                &active_hazards_v4,
            );
            let mut output = bundle.forward(&input, true);

            // Mask illegal Cast* and unit-class actions before sampling.
            let mut action_logits = output.action_logits;
            let best_self =
                select_legal_ability(bundle, world, unit, &output.ability_logits, "self");
            let best_point =
                select_legal_ability(bundle, world, unit, &output.ability_logits, "point");
            let best_unit = select_legal_unit_ability(bundle, world, unit, &output.ability_logits);
            if best_self.is_none() {
                action_logits[11] = -1e9;
            }
            if best_point.is_none() {
                action_logits[12] = -1e9;
            }
            if best_unit.is_none() {
                action_logits[13] = -1e9;
            }

            let zero_weapon = is_zero_weapon_caster(unit, kind);
            let immobile = is_immobile_deployed(unit, kind);
            let distant_route = has_distant_route_order(unit, nearest_enemy);
            // In v2.1 (spam-deduped NoOp ~50.5%), an idle mobile unit or a unit still on a
            // cross-map Operations route (>20t away from local combat) should immediately break
            // off and engage locally instead of selecting NoOp under greedy T=0.0.
            // Keep NoOp available for immobile deployed units (e.g. Sieged Tank auto-firing)
            // and for units that already have a local combat order.
            if (unit.orders.is_empty() || distant_route) && !immobile {
                action_logits[0] = -1e9;
            }
            if zero_weapon {
                action_logits[3] = -1e9; // DirectTarget impossible on 0-weapon casters
            }
            if immobile {
                action_logits[1] = -1e9; // AttackPointNear (MustTargetUnit on Sieged Tank)
                action_logits[2] = -1e9; // AttackPointAdvance
                for slot in &mut action_logits[4..=9] {
                    *slot = -1e9; // Move* / HoldPosition (NotSupported on immobile deployed)
                }
                // Deployed LiberatorAG (734) auto-fires inside its Defender circle; manual
                // DirectTarget orders outside the circle fail with SC2 ActionResult=209.
                // Deployed SiegeTankSieged (32) has strict 2.0..=13.0t direct-target bounds.
                let has_target_in_reach = !zero_weapon
                    && unit.kind != 734
                    && slot_enemies.iter().take(K_ENEMIES).any(|e| {
                        targetable(e)
                            && in_reach(unit, kind, e)
                            && immobile_attack_in_range(unit, kind, e)
                            && !sieged_tank_friendly_splash_unsafe(
                                world,
                                data,
                                unit,
                                e,
                                &local_allies,
                                &local_enemies,
                            )
                    });
                if !has_target_in_reach {
                    action_logits[3] = -1e9;
                }
            }

            let has_legal_cast = best_self.is_some() || best_point.is_some() || best_unit.is_some();
            let cadence = Cadence::for_temperature(self.config.temperature);
            let sample_key = correlated_sample_key(front_id, unit, kind, has_legal_cast);
            let sample_epoch = world.tick / cadence.epoch_loops;
            let nearest_dist = distance_sq(xy(unit), xy(nearest_enemy)).sqrt() as f32;
            let max_vitals = (unit.health_max + unit.shield_max).max(1.0);
            let hp_frac = ((unit.health + unit.shield) / max_vitals).clamp(0.0, 1.0);
            let current_target_dead = current_direct_target_dead(world, unit);
            let recent_dmg = track.map_or(0.0, |t| t.recent_damage);

            // Decoupled 2-stage decoding:
            // Stage 1: Trigger legal spells via P(Cast_k | Act-13) >= spell_threshold(api_id)
            //          so NoOp/Move argmax under T=0.0 never starves Stim/Blink/Shade/KD8/Fungal/Transfuse.
            // Stage 2: On active decision ticks (idle, distant route, target died, emergency,
            //          weapon-ready return from Move, or phase tick when model prefers acting
            //          over NoOp or current order is stale), decode across non-spell actions (1..=10)
            //          while holding active Attack orders during weapon-ready shot completion.
            let triggered_spell = try_trigger_calibrated_spell(
                bundle,
                world,
                data,
                unit,
                &action_logits,
                best_self,
                best_point,
                best_unit,
                &local_enemies,
                &local_allies,
                track,
                in_hazard,
                nearest_dist,
                hp_frac,
                recent_dmg,
                &output,
                (ux, uy),
            );
            let max_reach = kind.ground_range.max(kind.air_range);
            let ticks_since_routine = track
                .and_then(|t| t.last_routine_tick)
                .map_or(u32::MAX, |lt| world.tick.saturating_sub(lt));
            let currently_attacking = unit
                .orders
                .first()
                .is_some_and(|o| matches!(o.ability, ATTACK | 3674));
            let currently_moving = unit
                .orders
                .first()
                .is_some_and(|o| matches!(o.ability, MOVE | 3794));
            let ready_to_shoot_soon =
                !zero_weapon && unit.cooldown <= 0.5 && nearest_dist <= max_reach + 2.5;
            let min_return_dt = if nearest_dist <= max_reach + 1.5 {
                8
            } else {
                12
            };
            let weapon_ready_return = !immobile
                && !zero_weapon
                && currently_moving
                && unit.cooldown <= 0.5
                && nearest_dist <= 12.0
                && hp_frac >= 0.40
                && ticks_since_routine >= min_return_dt;
            let attack_bypass = current_target_dead || weapon_ready_return;
            let raw_chosen = if let Some(spell_slot) = triggered_spell {
                spell_slot
            } else {
                let is_emergency = in_hazard || (hp_frac <= 0.40 && recent_dmg >= 10.0);
                let needs_order =
                    (unit.orders.is_empty() || distant_route || current_target_dead) && !immobile;
                let phase_refresh = !immobile && is_routine_phase_tick(world.tick, cadence);
                let immobile_ready = immobile
                    && !zero_weapon
                    && unit.cooldown <= SIEGED_RETARGET_MAX_COOLDOWN
                    && (unit.orders.is_empty() || is_routine_phase_tick(world.tick, cadence));
                let nonspell_probs = softmax_nonspell_11(&action_logits);
                let p_act = 1.0 - nonspell_probs[0];
                let routine_should_act = phase_refresh
                    && ((p_act >= ROUTINE_ACT_THRESHOLD
                        && ticks_since_routine >= ROUTINE_ACTIVE_INTERVAL)
                        || ticks_since_routine >= STALE_ORDER_REFRESH_LOOPS);
                if needs_order
                    || is_emergency
                    || weapon_ready_return
                    || routine_should_act
                    || immobile_ready
                {
                    let mut active_logits = action_logits;
                    active_logits[0] = -1e9;
                    for slot in &mut active_logits[11..NUM_ACTIONS] {
                        *slot = -1e9;
                    }
                    if active_logits[1..11].iter().any(|&v| v > -1e8) {
                        if let Some(q_vals) = &output.q_values {
                            let cfg = bundle.q_rerank.unwrap_or_default();
                            let beta = self.q_beta_override.map_or_else(
                                || {
                                    let b = cfg.beta_for_race(race_idx);
                                    // Protoss (race_idx == 1) in schema >= 3 uses a sharper
                                    // Q-critic; dampen Q-rerank beta from 3.0 -> 1.25 so
                                    // Stalkers/Zealots/Carriers do not over-weight safe moves (#445).
                                    if bundle.schema >= 3 && race_idx == 1 {
                                        b.min(1.25)
                                    } else {
                                        b
                                    }
                                },
                                |ov| ov[race_idx.min(2)],
                            );
                            apply_q_rerank(&mut active_logits, q_vals, output.v_value, beta, &cfg);
                        }
                        let picked = deterministic_sample(
                            &active_logits,
                            self.config.temperature,
                            self.config.seed,
                            sample_epoch,
                            sample_key,
                        );
                        // Suppress ready-weapon move dancing for healthy non-emergency armed units
                        // in weapon reach whether already attacking (keep shot -> 0) or idle/moving
                        // (fire now -> 1), while leaving low-HP retreat/Blink/hazard escape intact (#445).
                        let in_weapon_reach = !zero_weapon
                            && local_enemies
                                .iter()
                                .any(|e| targetable(e) && in_reach(unit, kind, e));
                        if !is_emergency
                            && !zero_weapon
                            && unit.cooldown <= 0.5
                            && hp_frac >= 0.45
                            && (in_weapon_reach || ready_to_shoot_soon)
                            && matches!(picked, 4..=8)
                        {
                            if currently_attacking && !needs_order {
                                0
                            } else {
                                1
                            }
                        } else {
                            picked
                        }
                    } else {
                        0
                    }
                } else {
                    0
                }
            };

            // Unified live-state tactical execution layer (shared identically by ProImitation & ProHybrid):
            // (1) exposed critical Stalker cover-retaining defensive Blink rescue (preferring
            //     !exposed && in_reach back-row tiles when covered by a healthier ally, 160-loop CD),
            // (2) suicidal forward melee-dive Blink suppression,
            // (3) post-Blink re-engagement & home/mineral-line defense commitment,
            // (4) weapon-ready shot protection, healthy near-range commitment, range-asymmetry
            //     anti-kite guard, and lone-flyer off-screen cap,
            // (5) wounded enemy focus-finish + front-level split_fire volley coordination.
            let mut chosen = raw_chosen;
            let mut maybe_decision: Option<UnitDecision> = None;
            let mut hybrid_ability_idx: i8 = -1;
            if !immobile {
                let home_workers_nearby = local_allies
                    .iter()
                    .filter(|a| worker(a) && distance_sq(xy(unit), xy(a)) <= 144.0)
                    .count();
                let worker_raider = local_enemies.iter().copied().find(|e| {
                    targetable(e)
                        && local_allies
                            .iter()
                            .any(|a| worker(a) && distance_sq(xy(a), xy(e)) <= 100.0)
                });
                let defending_mineral_line = home_workers_nearby >= 3;
                let defending_workers = defending_mineral_line || worker_raider.is_some();

                // (1) Exposed critical Stalker cover-retaining defensive Blink rescue:
                // require enemy in reach (<= 6.5t) or AoE hazard, critical HP (<= 0.35) or heavy
                // active damage (>= 15), do not cancel ready shots if unit survives the volley,
                // prefer !exposed && in_reach back-row tiles, never blink into friendly miners,
                // and enforce 160-loop per-unit CD.
                let blink_ready_cd = track
                    .and_then(|t| t.last_blink_tick)
                    .is_none_or(|lt| world.tick.saturating_sub(lt) >= BLINK_COOLDOWN_LOOPS);
                let exposed = in_hazard
                    || (nearest_dist <= 6.5
                        && local_enemies.iter().any(|e| {
                            data.units
                                .get(&e.kind)
                                .is_some_and(|ek| !ek.structure && in_reach(e, ek, unit))
                        }));
                let recent_dmg = track.map_or(0.0, |t| t.recent_damage);
                // If enemy weapon data is available, check whether the visible enemies in range
                // deal lethal damage in a single volley so a Stalker with a ready weapon Blinks
                // immediately instead of dying mid-attack animation; otherwise let it fire first.
                let incoming_volley_dmg: f64 = local_enemies
                    .iter()
                    .filter_map(|e| {
                        let ek = data.units.get(&e.kind)?;
                        if ek.structure || !in_reach(e, ek, unit) {
                            return None;
                        }
                        let w = ek.weapons.iter().find(|w| matches!(w.target_type, 1 | 3))?;
                        let (hit, _) = crate::engagement::damage_per_hit(w, kind)?;
                        Some(f64::from(hit) * f64::from(w.attacks))
                    })
                    .sum();
                let lethal_incoming_volley = incoming_volley_dmg > 0.0
                    && incoming_volley_dmg >= f64::from(unit.health + unit.shield);
                let may_cancel_shot =
                    unit.cooldown > 4.0 || lethal_incoming_volley || hp_frac <= 0.30 || in_hazard;
                if unit.kind == 74
                    && world.upgrades.contains(&87)
                    && blink_ready_cd
                    && exposed
                    && unit.shield <= 15.0
                    && unit.health < unit.health_max
                    && (recent_dmg >= 15.0 || hp_frac <= 0.35)
                    && may_cancel_shot
                    && let Some(blink_meta) =
                        best_point.filter(|a| a.base75689_api_id == BLINK_ABILITY)
                    && let Some((bx, by)) = choose_defensive_blink_point(
                        world,
                        data,
                        map,
                        unit,
                        kind,
                        &local_enemies,
                        &local_allies,
                        hazards,
                        defending_mineral_line,
                        hp_frac,
                        in_hazard,
                    )
                {
                    chosen = 12;
                    hybrid_ability_idx = blink_meta.index as i8;
                    maybe_decision = Some(UnitDecision {
                        tag,
                        kind: unit.kind,
                        ability: blink_meta.base75689_api_id,
                        target: Target::Point {
                            x: bx as f32,
                            y: by as f32,
                        },
                        intent: Intent::Escape,
                        move_dir: None,
                    });
                }

                // (1b) Active ground-hazard step-out (incl. friendly & enemy Corrosive Bile
                // Effect.id == 11, Psionic Storm, Nuke, Lurker Spines, Disruptor Nova): if a
                // ground unit did not Blink out and is standing inside a live hazard, step cleanly
                // outside its radius rather than continuing to attack inside falling AoE damage.
                if maybe_decision.is_none()
                    && in_hazard
                    && !unit.flying
                    && !immobile
                    && let Some(hz) = hazards
                        .iter()
                        .filter(|h| {
                            distance_sq(xy(unit), h.point)
                                < (h.radius + f64::from(unit.radius)).powi(2)
                        })
                        .min_by(|a, b| {
                            distance_sq(xy(unit), a.point)
                                .total_cmp(&distance_sq(xy(unit), b.point))
                        })
                {
                    let start = xy(unit);
                    let dist_c = distance_sq(start, hz.point).sqrt();
                    let esc_angle = if dist_c > 0.15 {
                        direction(hz.point, start)
                    } else if let Some((hx, hy)) = home_pos {
                        direction(start, (f64::from(hx), f64::from(hy)))
                    } else {
                        direction(xy(nearest_enemy), start)
                    };
                    let step_len = (hz.radius + f64::from(unit.radius) + 1.25 - dist_c).clamp(
                        2.2,
                        (hz.radius + f64::from(unit.radius) + 1.75).clamp(5.0, 11.5),
                    );
                    if let Some((rx, ry)) = resolve_move_destination(
                        world, data, map, unit, esc_angle, step_len, hazards,
                    )
                    .or_else(|| {
                        let fallback_angle = esc_angle + std::f64::consts::FRAC_PI_2;
                        resolve_move_destination(
                            world,
                            data,
                            map,
                            unit,
                            fallback_angle,
                            step_len,
                            hazards,
                        )
                    }) {
                        let target = Target::Point {
                            x: rx as f32,
                            y: ry as f32,
                        };
                        if !has_equivalent_active_order(unit, MOVE, target) {
                            chosen = 5;
                            maybe_decision = Some(UnitDecision {
                                tag,
                                kind: unit.kind,
                                ability: MOVE,
                                target,
                                intent: Intent::Escape,
                                move_dir: Some((esc_angle.cos(), esc_angle.sin())),
                            });
                        }
                    }
                }

                // (1c) Unarmed flying transport/detector static-AA suicide avoidance: peel
                // Medivac (54), Warp Prism (81), Observer (82), and Overseer (129) immediately
                // out of enemy Missile Turret (23), Photon Cannon (66), or Spore Crawler (99),
                // without aborting an active drop (`chosen == 12`) by a healthy loaded transport.
                let active_healthy_drop =
                    chosen == 12 && unit.cargo_space_taken > 0 && hp_frac > 0.35;
                if maybe_decision.is_none()
                    && !active_healthy_drop
                    && matches!(unit.kind, 54 | 81 | 82 | 129)
                    && let Some(&(aa, aa_reach)) =
                        nearest_static_aa_threat(xy(unit), &front_ctx.enemy_aa_threats, 1.25)
                {
                    let start = xy(unit);
                    let away = direction(xy(aa), start);
                    let desired = step(xy(aa), away, aa_reach + 2.5);
                    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                    let gx = desired
                        .0
                        .clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
                    let gy = desired
                        .1
                        .clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
                    let target = Target::Point {
                        x: gx as f32,
                        y: gy as f32,
                    };
                    if !has_equivalent_active_order(unit, MOVE, target) {
                        chosen = 5;
                        maybe_decision = Some(UnitDecision {
                            tag,
                            kind: unit.kind,
                            ability: MOVE,
                            target,
                            intent: Intent::Escape,
                            move_dir: unit_direction_vec(start, (gx, gy)),
                        });
                    }
                }

                // (1d) Legacy schema=2 tactical target-priority override (in schema>=3, ProCombat v3
                // sees all 117 units/structures + MAT-lite + 18-dim focus slots directly!).
                if !v3_model_first
                    && maybe_decision.is_none()
                    && !immobile
                    && !zero_weapon
                    && !in_hazard
                    && unit.cooldown <= 0.5
                {
                    let has_enemy_pf_or_bunker = local_enemies
                        .iter()
                        .any(|e| matches!(e.kind, 24 | 130) && e.health > 0.0);
                    let close_unit_threat = local_enemies.iter().any(|e| {
                        !data.units.get(&e.kind).is_some_and(|k| k.structure)
                            && distance_sq(xy(unit), xy(e)) <= 3.5_f64.powi(2)
                    });
                    let priority_target = local_enemies
                        .iter()
                        .copied()
                        .filter_map(|e| {
                            if !targetable(e) || !immobile_attack_in_range(unit, kind, e) {
                                return None;
                            }
                            let wr = weapon_range(kind, e);
                            if wr <= 0.0 {
                                return None;
                            }
                            let d = distance_sq(xy(unit), xy(e)).sqrt();
                            let edge_reach = f64::from(wr + unit.radius + e.radius);
                            let tier: u8 = if matches!(e.kind, 142 | 491) && d <= edge_reach + 2.5 {
                                1
                            } else if (e.kind == 136
                                || (matches!(e.kind, 54 | 81)
                                    && (defending_mineral_line || e.cargo_space_taken > 0)))
                                && d <= edge_reach + 1.5
                            {
                                2
                            } else if e.kind == 734 && d <= edge_reach + 1.5 {
                                3
                            } else if e.kind == 45
                                && has_enemy_pf_or_bunker
                                && d <= edge_reach + 1.5
                                && local_enemies.iter().any(|f| {
                                    matches!(f.kind, 24 | 130)
                                        && distance_sq(xy(e), xy(f)) <= 5.5_f64.powi(2)
                                })
                            {
                                4
                            } else if (matches!(e.kind, 50 | 75 | 111 | 499)
                                && d <= edge_reach + 0.5)
                                || (matches!(e.kind, 57 | 79 | 114 | 496)
                                    && ((matches!(unit.kind, 35 | 80 | 112)
                                        && d <= edge_reach + 4.0)
                                        || (matches!(unit.kind, 74 | 107)
                                            && d <= edge_reach + 1.5)))
                            {
                                5
                            } else if e.kind == 1910
                                && !e.buffs.contains(&301)
                                && e.energy >= 10.0
                                && !close_unit_threat
                                && d <= edge_reach + 0.5
                            {
                                6
                            } else if e.kind == 732
                                && !unit.flying
                                && kind.ground_range >= 4.0
                                && d > 4.5
                                && d <= edge_reach + 0.25
                            {
                                7
                            } else {
                                return None;
                            };
                            Some((tier, d, e))
                        })
                        .min_by(|a, b| {
                            a.0.cmp(&b.0)
                                .then_with(|| a.1.total_cmp(&b.1))
                                .then(a.2.tag.cmp(&b.2.tag))
                        })
                        .map(|(_, _, e)| e);
                    if let Some(ptgt) = priority_target
                        && !already_attacking(world, &[tag], ptgt.tag)
                    {
                        chosen = 3;
                        maybe_decision = Some(UnitDecision {
                            tag,
                            kind: unit.kind,
                            ability: ATTACK,
                            target: Target::Unit(ptgt.tag),
                            intent: Intent::ReadyShot,
                            move_dir: None,
                        });
                    }
                }

                // (1e) Legacy schema=2 Overcharged Battery / pure-melee Fortification retreat
                // (in schema>=3, ProCombat v3 sees PF/Bunker/Battery + Q-critic directly!).
                if !v3_model_first
                    && maybe_decision.is_none()
                    && !immobile
                    && !zero_weapon
                    && !in_hazard
                    && !defending_mineral_line
                {
                    let overcharged_bat = local_enemies.iter().copied().find(|e| {
                        e.kind == 1910
                            && e.buffs.contains(&301)
                            && distance_sq(xy(unit), xy(e)) <= 9.0_f64.powi(2)
                    });
                    let mut ally_v = bundle.unit_prop(unit.kind)[3];
                    let mut has_anti_fort = matches!(
                        unit.kind,
                        4 | 9 | 32 | 33 | 83 | 109 | 114 | 496 | 502 | 503 | 688
                    );
                    for a in &local_allies {
                        if !worker(a) {
                            ally_v += bundle.unit_prop(a.kind)[3];
                            if matches!(
                                a.kind,
                                4 | 9 | 32 | 33 | 83 | 109 | 114 | 496 | 502 | 503 | 688
                            ) {
                                has_anti_fort = true;
                            }
                        }
                    }
                    let mut enemy_v = 0.0_f32;
                    for e in &local_enemies {
                        if !worker(e) {
                            enemy_v += bundle.unit_prop(e.kind)[3];
                        }
                    }
                    let retreat_from: Option<&Unit> = if let Some(bat) = overcharged_bat {
                        (ally_v < (enemy_v + 0.6) * 2.5).then_some(bat)
                    } else if !unit.flying
                        && kind.ground_range > 0.0
                        && kind.ground_range <= 2.0
                        && !has_anti_fort
                    {
                        let close_army_enemy = local_enemies.iter().any(|e| {
                            !worker(e)
                                && !data.units.get(&e.kind).is_some_and(|k| k.structure)
                                && distance_sq(xy(unit), xy(e)) <= 4.5_f64.powi(2)
                        });
                        if close_army_enemy {
                            None
                        } else {
                            let spine_cnt = local_enemies
                                .iter()
                                .filter(|e| {
                                    e.kind == 98 && distance_sq(xy(unit), xy(e)) <= 8.0_f64.powi(2)
                                })
                                .count();
                            let fort = local_enemies.iter().copied().find(|e| {
                                distance_sq(xy(unit), xy(e)) <= 7.5_f64.powi(2)
                                    && ((e.kind == 130 && e.health > e.health_max * 0.40)
                                        || e.kind == 24
                                        || (e.kind == 98 && spine_cnt >= 2))
                            });
                            let fort_v: f32 = local_enemies
                                .iter()
                                .filter(|e| matches!(e.kind, 24 | 98 | 130))
                                .map(|e| match e.kind {
                                    130 => 1.2,
                                    24 => 0.7,
                                    _ => 0.35,
                                })
                                .sum();
                            fort.filter(|_| ally_v < (enemy_v + fort_v) * 2.4)
                        }
                    } else {
                        None
                    };
                    if let Some(anchor) = retreat_from
                        && !escape_cooldown_blocks(world, unit, track)
                    {
                        let start = xy(unit);
                        let away = direction(xy(anchor), start);
                        if let Some((rx, ry)) =
                            resolve_move_destination(world, data, map, unit, away, 6.0, hazards)
                        {
                            let target = Target::Point {
                                x: rx as f32,
                                y: ry as f32,
                            };
                            if !has_equivalent_active_order(unit, MOVE, target) {
                                chosen = 6;
                                maybe_decision = Some(UnitDecision {
                                    tag,
                                    kind: unit.kind,
                                    ability: MOVE,
                                    target,
                                    intent: Intent::Escape,
                                    move_dir: Some((away.cos(), away.sin())),
                                });
                            }
                        }
                    }
                }

                // (2) Prevent suicidal forward Blink into melee/short-range threats (<= 3.5t range,
                //     incl. Archons & Zealots) or without clear local army advantage.
                if maybe_decision.is_none()
                    && chosen == 12
                    && best_point.is_some_and(|a| a.base75689_api_id == BLINK_ABILITY)
                {
                    let (wdx, wdy, stride) = decode_move_world(
                        output.move_params[0],
                        output.move_params[1],
                        output.move_params[2],
                        ux,
                        uy,
                    );
                    let start = xy(unit);
                    let len = stride.min(8.0);
                    let angle = wdy.atan2(wdx);
                    let dest = step(start, angle, len);
                    let dist_after = distance_sq(dest, xy(nearest_enemy)).sqrt() as f32;
                    let is_forward = dist_after + 1.0 < nearest_dist;
                    let enemy_combat = local_enemies.iter().filter(|e| !worker(e)).count();
                    let ally_combat = 1 + local_allies.iter().filter(|a| !worker(a)).count();
                    let lands_near_short = local_enemies.iter().any(|e| {
                        let d2 = distance_sq(dest, xy(e));
                        data.units.get(&e.kind).is_some_and(|ek| {
                            !ek.structure
                                && ((ek.ground_range > 0.0 && ek.ground_range <= 4.0 && d2 <= 16.0)
                                    || ((ek.ground_range > 0.0 || ek.air_range > 0.0)
                                        && d2 <= 12.25
                                        && !(enemy_combat <= 2 && ally_combat >= enemy_combat + 2)))
                        })
                    });
                    let has_finish_target = local_enemies.iter().any(|e| {
                        distance_sq(dest, xy(e)) <= 36.0 && {
                            let emax = (e.health_max + e.shield_max).max(1.0);
                            (e.health + e.shield) / emax <= 0.35
                        }
                    });
                    let safe_offensive = !lands_near_short
                        && ally_combat >= enemy_combat + 2
                        && (has_finish_target || enemy_combat <= 2);
                    if is_forward && !safe_offensive {
                        chosen = 1;
                    }
                }

                if maybe_decision.is_none() && !zero_weapon && !in_hazard {
                    let any_in_reach = local_enemies
                        .iter()
                        .any(|e| targetable(e) && in_reach(unit, kind, e));
                    let just_blinked = unit.kind == 74
                        && unit.orders.is_empty()
                        && track.and_then(|t| t.last_blink_tick).is_some_and(|lt| {
                            world.tick.saturating_sub(lt) < BLINK_POST_REENGAGE_LOOPS
                        });

                    // (3a) Post-Blink re-engagement: after blinking to the back row, fire instead
                    // of running further out of the fight on the next tick.
                    if just_blinked && matches!(chosen, 5..=8) {
                        chosen = 1;
                    }
                    // (3a-ii) Away-from-home severely-outnumbered disengage: when a small vanguard
                    // is crushed far from home (< -0.45 val_adv vs enemy army + static defenses)
                    // while >= 8 supply of reinforcements exist back at home, pull back toward
                    // home instead of feeding piecemeal. Keep `crushed_disengaging` active even
                    // when an equivalent MOVE is already running or on escape cooldown so (4a)/(4b)
                    // melee/short-range commitment rules never snap retreating Zealots/Roaches
                    // back into enemy fire 0.2s later (#605 Target #1 / #5257866 / #5259333).
                    // Skip when a slow ground unit is already caught by strictly faster pursuers
                    // it can shoot back (e.g. off-creep Roaches vs Stalkers, #694/#695).
                    let caught_by_faster =
                        crate::perception::caught_by_faster_pursuer(world, data, unit, 4.0);
                    let mut crushed_disengaging = false;
                    if let Some((hx, hy)) = front_crushed_home
                        && !defending_workers
                        && !just_blinked
                        && !caught_by_faster
                    {
                        let start = xy(unit);
                        let retreat_angle = direction(start, (f64::from(hx), f64::from(hy)));
                        if let Some((rx, ry)) = resolve_move_destination(
                            world,
                            data,
                            map,
                            unit,
                            retreat_angle,
                            5.5,
                            hazards,
                        ) {
                            let target = Target::Point {
                                x: rx as f32,
                                y: ry as f32,
                            };
                            crushed_disengaging = true;
                            chosen = 6;
                            if !has_equivalent_active_order(unit, MOVE, target)
                                && !escape_cooldown_blocks(world, unit, track)
                            {
                                maybe_decision = Some(UnitDecision {
                                    tag,
                                    kind: unit.kind,
                                    ability: MOVE,
                                    target,
                                    intent: Intent::Escape,
                                    move_dir: Some((retreat_angle.cos(), retreat_angle.sin())),
                                });
                            } else {
                                // Already executing the outnumbered disengage MOVE: preserve it
                                // instead of issuing a contradictory ATTACK order below.
                                continue;
                            }
                        }
                    }
                    // (3b) Home/mineral-line defense commitment: do not flee behind your own
                    // miners while armed and ready to fight.
                    if defending_workers
                        && unit.cooldown <= 0.5
                        && hp_frac >= 0.35
                        && nearest_dist <= 12.0
                        && matches!(chosen, 5..=8)
                    {
                        chosen = 1;
                    }
                    // (3c) Slow-unit pursuit-suicide guard: a slow ground unit caught near
                    // range of strictly faster pursuers it can shoot cannot escape on foot.
                    // Override full MoveBackRetreat (6) and ready-weapon KiteBack (5) to
                    // stand and trade instead of dying in the back over a full-map chase (#694).
                    if !crushed_disengaging
                        && caught_by_faster
                        && (chosen == 6 || (chosen == 5 && unit.cooldown <= 0.5))
                    {
                        chosen = 1;
                    }
                    // (4a) Weapon-ready shot protection: healthy armed unit in reach at cd == 0
                    // should take its shot first, then kite during weapon reload.
                    if !crushed_disengaging
                        && unit.cooldown <= 0.5
                        && hp_frac >= 0.45
                        && any_in_reach
                        && matches!(chosen, 4..=8)
                    {
                        chosen = 1;
                    }
                    // (4b) Healthy near-range & melee commitment: close into weapon range rather
                    // than dancing/sidestepping/running out of range at high HP before ever firing
                    // (fixes ops29-10/11 Stalker dancing, fort Zealot/Stalker RdyMvOrd, #445).
                    if !crushed_disengaging
                        && unit.cooldown <= 0.5
                        && hp_frac >= 0.45
                        && max_reach > 0.0
                        && nearest_dist <= max_reach + 3.0
                        && matches!(chosen, 4..=8)
                    {
                        chosen = 1;
                    }
                    // (4b-i) Late-reload micro-kite guard: do not start a brand-new backward kite
                    // when weapon fires in < 9 loops (prevents immediate back->attack thrash and
                    // wasted turn-rate right before the next shot).
                    if !crushed_disengaging
                        && hp_frac >= 0.35
                        && unit.cooldown > 0.5
                        && unit.cooldown < 9.0
                        && max_reach > 0.0
                        && nearest_dist <= max_reach + 1.0
                        && matches!(chosen, 5 | 6)
                    {
                        chosen = if currently_attacking { 0 } else { 1 };
                    }
                    if !crushed_disengaging
                        && unit.cooldown <= 0.5
                        && hp_frac >= 0.45
                        && max_reach > 0.0
                        && max_reach <= 4.5
                        && nearest_dist <= 10.0
                        && matches!(chosen, 4..=8)
                    {
                        chosen = 1;
                    }
                    if !crushed_disengaging
                        && !unit.flying
                        && kind.ground_range > 0.0
                        && kind.ground_range <= 1.5
                        && hp_frac >= 0.45
                        && nearest_dist <= 8.0
                        && matches!(chosen, 4..=8)
                    {
                        chosen = 1;
                    }
                    // (4b-iii) Long-range air capital ship AA standoff (Carrier 79 leash 14t,
                    // reloading Tempest 496 range 10-14t): kite back from close mobile AA
                    // (e.g. Corruptors/Vikings inside 7.5t) instead of stalling on top of them (#445).
                    if (unit.kind == 79 || (unit.kind == 496 && unit.cooldown > 8.0))
                        && let Some(close_aa) = local_enemies
                            .iter()
                            .copied()
                            .filter(|e| {
                                !worker(e)
                                    && distance_sq(xy(unit), xy(e)) <= 56.25
                                    && data.units.get(&e.kind).is_some_and(|ek| {
                                        !ek.structure && ek.air_range > 0.0 && ek.air_range <= 8.0
                                    })
                            })
                            .min_by(|a, b| super::by_distance(xy(unit), a, b))
                    {
                        let start = xy(unit);
                        let away = direction(xy(close_aa), start);
                        if let Some((rx, ry)) =
                            resolve_move_destination(world, data, map, unit, away, 4.0, hazards)
                        {
                            let target = Target::Point {
                                x: rx as f32,
                                y: ry as f32,
                            };
                            if !has_equivalent_active_order(unit, MOVE, target) {
                                chosen = 5;
                                maybe_decision = Some(UnitDecision {
                                    tag,
                                    kind: unit.kind,
                                    ability: MOVE,
                                    target,
                                    intent: Intent::Routine,
                                    move_dir: Some((away.cos(), away.sin())),
                                });
                            }
                        }
                    }
                    // (4b-ii) General range-asymmetry anti-kite guard: a ground unit outranged by
                    // nearby threats (e.g., Zealot/Archon/Adept/Zergling/Roach vs longer-range foes)
                    // cannot kite backward safely; close and fight unless critically escaping.
                    if !unit.flying && max_reach > 0.0 && hp_frac >= 0.25 {
                        let scan_r2 = f64::from(max_reach + 6.0).powi(2);
                        let nearest_threat_reach = local_enemies
                            .iter()
                            .filter(|e| distance_sq(xy(unit), xy(e)) <= scan_r2)
                            .filter_map(|e| {
                                data.units.get(&e.kind).map(|ek| weapon_range(ek, unit))
                            })
                            .fold(0.0_f32, f32::max);
                        if max_reach + 0.5 < nearest_threat_reach
                            && (chosen == 5 || (chosen == 6 && hp_frac >= 0.35))
                        {
                            chosen = 1;
                        }
                    }
                    // (4c) Prevent endless off-screen flyer retreat/chase stalemates:
                    // an armed flyer already >= 10.5t from combat re-engages if healthy;
                    // a flyer with no shootable enemy parks instead of dragging armies off-map.
                    if unit.flying && matches!(chosen, 5 | 6) && nearest_dist >= 10.5 {
                        let can_shoot_any = local_enemies
                            .iter()
                            .any(|e| targetable(e) && weapon_range(kind, e) > 0.0);
                        if can_shoot_any && hp_frac >= 0.35 {
                            chosen = 1;
                        } else if !can_shoot_any {
                            chosen = 0;
                        }
                    }
                    // (4d) Surviving VikingFighter (35) air-only cleanup fix (#571 pg34-01 + #581):
                    // NEVER land on tick-0 vanguard fog before enemy air/Colossi enter vision!
                    // Only land once air/Colossi were actually seen and have stayed dead for >=24L,
                    // OR after >=160L of pure ground combat with no Siege Tank spotting standoff.
                    let air_clear_confirmed = (self.air_or_colossus_seen
                        && self
                            .last_air_or_colossus_tick
                            .is_some_and(|lt| world.tick.saturating_sub(lt) >= 24))
                        || (self
                            .combat_start_tick
                            .is_some_and(|st| world.tick.saturating_sub(st) >= 160)
                            && !(local_allies.iter().any(|a| matches!(a.kind, 32 | 33))
                                && visible_enemies.iter().any(|e| e.kind == 32)));
                    if maybe_decision.is_none()
                        && unit.kind == 35
                        && unit.flying
                        && !in_hazard
                        && air_clear_confirmed
                        && !visible_enemies.iter().any(|e| e.flying || e.kind == 4)
                        && let Some(ground_enemy) = local_enemies
                            .iter()
                            .copied()
                            .find(|e| !e.flying && targetable(e))
                    {
                        let gd = distance_sq(xy(unit), xy(ground_enemy)).sqrt();
                        let ready_land = unit
                            .ready
                            .as_ref()
                            .is_none_or(|r| r.contains(&VIKING_ASSAULT_ABILITY));
                        if gd <= 14.0
                            && map.pathable(unit.x, unit.y)
                            && ready_land
                            && !cast_cooldown_blocks(world, track)
                        {
                            chosen = 11;
                            maybe_decision = Some(UnitDecision {
                                tag,
                                kind: unit.kind,
                                ability: VIKING_ASSAULT_ABILITY,
                                target: Target::None,
                                intent: Intent::Routine,
                                move_dir: None,
                            });
                        } else if matches!(chosen, 1..=3)
                            || gd > 14.0
                            || !map.pathable(unit.x, unit.y)
                        {
                            let start = xy(unit);
                            let toward = direction(start, xy(ground_enemy));
                            let approach_len = (gd - 5.0).clamp(2.5, 8.0);
                            if let Some((mx, my)) = resolve_move_destination(
                                world,
                                data,
                                map,
                                unit,
                                toward,
                                approach_len,
                                hazards,
                            ) {
                                let target = Target::Point {
                                    x: mx as f32,
                                    y: my as f32,
                                };
                                chosen = 4;
                                if !has_equivalent_active_order(unit, MOVE, target)
                                    && !routine_cooldown_blocks(
                                        world,
                                        unit,
                                        track,
                                        MOVE,
                                        distant_route,
                                        cadence,
                                    )
                                {
                                    maybe_decision = Some(UnitDecision {
                                        tag,
                                        kind: unit.kind,
                                        ability: MOVE,
                                        target,
                                        intent: Intent::Routine,
                                        move_dir: unit_direction_vec(start, (mx, my)),
                                    });
                                }
                            }
                        }
                    }
                    // (4e) Symmetric emergency takeoff for landed VikingAssault (34): if ANY
                    // visible enemy flying unit or Colossus (4) appears, immediately lift off
                    // (`VIKING_FIGHTER_ABILITY = 405`) instead of dying grounded (#581).
                    if maybe_decision.is_none()
                        && unit.kind == 34
                        && !unit.flying
                        && visible_enemies.iter().any(|e| e.flying || e.kind == 4)
                    {
                        let ready_takeoff = unit
                            .ready
                            .as_ref()
                            .is_none_or(|r| r.contains(&VIKING_FIGHTER_ABILITY));
                        if ready_takeoff && !cast_cooldown_blocks(world, track) {
                            chosen = 11;
                            maybe_decision = Some(UnitDecision {
                                tag,
                                kind: unit.kind,
                                ability: VIKING_FIGHTER_ABILITY,
                                target: Target::None,
                                intent: Intent::Routine,
                                move_dir: None,
                            });
                        }
                    }
                    // (5) Legacy schema=2 wounded focus-finish (in schema>=3, ProCombat v3 uses
                    // MAT-lite + live 18-dim planned_incoming_dmg_frac for focus-fire directly!).
                    if !v3_model_first
                        && unit.cooldown <= 0.5
                        && matches!(chosen, 1 | 2)
                        && (worker_raider.is_some() || ticks_since_routine >= 20)
                        && let Some(focus_target) = worker_raider
                            .filter(|e| {
                                targetable(e)
                                    && in_reach(unit, kind, e)
                                    && immobile_attack_in_range(unit, kind, e)
                            })
                            .or_else(|| {
                                local_enemies
                                    .iter()
                                    .copied()
                                    .filter(|e| {
                                        targetable(e)
                                            && in_reach(unit, kind, e)
                                            && immobile_attack_in_range(unit, kind, e)
                                            && {
                                                let emax = (e.health_max + e.shield_max).max(1.0);
                                                (e.health + e.shield) / emax <= 0.30
                                            }
                                    })
                                    .min_by(|a, b| {
                                        (a.health + a.shield)
                                            .total_cmp(&(b.health + b.shield))
                                            .then(a.tag.cmp(&b.tag))
                                    })
                            })
                    {
                        chosen = 3;
                        if !already_attacking(world, &[tag], focus_target.tag)
                            && !routine_cooldown_blocks(
                                world,
                                unit,
                                track,
                                ATTACK,
                                distant_route || current_target_dead,
                                cadence,
                            )
                        {
                            maybe_decision = Some(UnitDecision {
                                tag,
                                kind: unit.kind,
                                ability: ATTACK,
                                target: Target::Unit(focus_target.tag),
                                intent: Intent::ReadyShot,
                                move_dir: None,
                            });
                        }
                    }
                }
            }

            // In schema>=3, decode the action-conditioned 24-bin VQ-BeT move vector ONCE
            // conditioned on the final post-Q-rerank action `chosen` (`a*`).
            if v3_model_first
                && maybe_decision.is_none()
                && matches!(chosen, 1 | 2 | 4..=8 | 12)
                && output.cond_action_used != Some(chosen)
                && let Some(vq) =
                    bundle.decode_vq_move(&output.h2, race_idx, chosen, ux as f32, uy as f32)
            {
                output.move_params = [vq.cos_local, vq.sin_local, vq.log_stride];
                output.move_bin_logits = Some(vq.move_bin_logits);
                output.move_off = Some(vq.move_off);
                output.cond_action_used = Some(chosen);
            }

            if maybe_decision.is_none() {
                maybe_decision = execute_action(
                    world,
                    data,
                    map,
                    unit,
                    kind,
                    chosen,
                    &output,
                    (ux, uy),
                    &local_enemies,
                    &slot_enemies,
                    &local_allies,
                    &mut front_ctx,
                    home_pos,
                    enemy_base_pos,
                    hazards,
                    best_self,
                    best_point,
                    best_unit,
                    track,
                    distant_route,
                    attack_bypass,
                    cadence,
                );
            }
            if maybe_decision.is_none()
                && !zero_weapon
                && unit.kind != 734
                && unit.cooldown <= 0.5
                && !routine_cooldown_blocks(
                    world,
                    unit,
                    track,
                    ATTACK,
                    distant_route || current_target_dead,
                    cadence,
                )
                && let Some(raider) = local_enemies.iter().copied().find(|e| {
                    targetable(e)
                        && in_reach(unit, kind, e)
                        && immobile_attack_in_range(unit, kind, e)
                        && !sieged_tank_friendly_splash_unsafe(
                            world,
                            data,
                            unit,
                            e,
                            &local_allies,
                            &local_enemies,
                        )
                        && local_allies
                            .iter()
                            .any(|a| worker(a) && distance_sq(xy(a), xy(e)) <= 64.0)
                })
                && !already_attacking(world, &[tag], raider.tag)
            {
                maybe_decision = Some(UnitDecision {
                    tag,
                    kind: unit.kind,
                    ability: ATTACK,
                    target: Target::Unit(raider.tag),
                    intent: Intent::ReadyShot,
                    move_dir: None,
                });
            } else if maybe_decision.is_none()
                && in_hazard
                && !immobile
                && !already_exiting_hazard(unit, hazards)
                && !escape_cooldown_blocks(world, unit, track)
            {
                // Emergency AoE-hazard step away from the overlapping hazard center,
                // gated by per-unit escape cooldown and active-exit check.
                let (away, step_len) = hazard_escape_vector(unit, nearest_enemy, hazards);
                if let Some((x, y)) =
                    resolve_move_destination(world, data, map, unit, away, step_len, hazards)
                {
                    maybe_decision = Some(UnitDecision {
                        tag,
                        kind: unit.kind,
                        ability: MOVE,
                        target: Target::Point {
                            x: x as f32,
                            y: y as f32,
                        },
                        intent: Intent::Escape,
                        move_dir: Some((away.cos(), away.sin())),
                    });
                }
            }

            if self.logger.is_some() {
                let mut enemy_idx = [0u16; K_ENEMIES];
                let mut enemy_tags = [0u64; K_ENEMIES];
                for (k, &idx) in input.enemy_kind_idx.iter().enumerate() {
                    enemy_idx[k] = idx as u16;
                }
                for (k, &e) in slot_enemies.iter().take(K_ENEMIES).enumerate() {
                    enemy_tags[k] = e.tag;
                }
                let mut ally_idx = [0u16; K_ALLIES];
                for (k, &idx) in input.ally_kind_idx.iter().enumerate() {
                    ally_idx[k] = idx as u16;
                }
                let (target_slot, target_unit_tag) = match maybe_decision.as_ref().map(|d| d.target)
                {
                    Some(Target::Unit(tgt)) => {
                        let slot = slot_enemies
                            .iter()
                            .take(K_ENEMIES)
                            .position(|e| e.tag == tgt)
                            .map_or(-1_i8, |i| i as i8);
                        (slot, tgt)
                    }
                    _ => (-1_i8, 0_u64),
                };
                let mut actor_feats_buf = Vec::with_capacity(ACTOR_FEAT_DIM_V5);
                actor_feats_buf.extend_from_slice(&input.actor_feats);
                if bundle.schema >= SCHEMA_VERSION_V4 {
                    actor_feats_buf.extend_from_slice(&input.actor_feats_v4);
                }
                if bundle.schema >= SCHEMA_VERSION_V5 {
                    actor_feats_buf.extend_from_slice(&input.actor_feats_v5);
                }
                let ability_idx = if hybrid_ability_idx >= 0 {
                    hybrid_ability_idx
                } else {
                    match chosen {
                        11 => best_self.map_or(-1_i8, |m| m.index as i8),
                        12 => best_point.map_or(-1_i8, |m| m.index as i8),
                        13 => best_unit.map_or(-1_i8, |m| m.index as i8),
                        _ => -1_i8,
                    }
                };
                let rec = CombatLogRecord {
                    kind: "combat",
                    tick: world.tick,
                    front_id,
                    unit_tag: unit.tag,
                    unit_kind: unit.kind,
                    race: ["T", "P", "Z"][race_idx.min(2)],
                    actor_idx: input.actor_kind_idx,
                    prev_orders: [
                        input.prev_orders[0] as u8,
                        input.prev_orders[1] as u8,
                        input.prev_orders[2] as u8,
                    ],
                    actor_feats: &actor_feats_buf,
                    enemy_idx,
                    enemy_mask: input.enemy_mask,
                    enemy_feats: &input.enemy_feats,
                    enemy_feats_v3: &input.enemy_feats_v3,
                    enemy_feats_v5: (bundle.schema >= SCHEMA_VERSION_V5)
                        .then_some(&input.enemy_feats_v5),
                    enemy_tags,
                    ally_idx,
                    ally_mask: input.ally_mask,
                    ally_feats: &input.ally_feats,
                    chosen_action: chosen as u8,
                    action_logits: output.action_logits,
                    move_pred: output.move_params,
                    target_slot,
                    target_unit_tag,
                    ability_idx,
                    emitted: maybe_decision.is_some(),
                    hp: finite_or_zero(unit.health),
                    shield: finite_or_zero(unit.shield),
                    energy: finite_or_zero(unit.energy),
                    cooldown: finite_or_zero(unit.cooldown),
                    x: finite_or_zero(unit.x),
                    y: finite_or_zero(unit.y),
                    nearest_enemy_dist: finite_or_zero(nearest_dist),
                };
                self.log_json_line(&rec);
            }

            if let Some(dec) = maybe_decision {
                // Update sequential same-tick focus-fire & AoE coordination state for
                // subsequent units in this front (live 18-dim enemy cols [16..18]).
                if dec.ability == ATTACK
                    && let Target::Unit(tgt_tag) = dec.target
                    && let Some(tgt_enemy) = world.enemies.get(&tgt_tag)
                {
                    let volley_dmg = data
                        .units
                        .get(&tgt_enemy.kind)
                        .and_then(|ek| {
                            let want_air = tgt_enemy.flying;
                            let w = kind.weapons.iter().find(|w| {
                                w.target_type == 3
                                    || (want_air && w.target_type == 2)
                                    || (!want_air && w.target_type == 1)
                            })?;
                            let (hit, _) = crate::engagement::damage_per_hit(w, ek)?;
                            Some(hit * w.attacks as f32)
                        })
                        .unwrap_or(10.0);
                    *front_ctx.planned_incoming_dmg.entry(tgt_tag).or_default() += volley_dmg;
                } else if matches!(
                    dec.ability,
                    FUNGAL_ABILITY
                        | PSI_STORM_ABILITY
                        | EMP_ABILITY
                        | CORROSIVE_BILE_ABILITY
                        | KD8_CHARGE_ABILITY
                        | BLINDING_CLOUD_ABILITY
                        | TAC_NUKE_STRIKE_ABILITY
                        | STASIS_WARD_ABILITY
                        | AUTO_TURRET_ABILITY
                ) && let Target::Point { x, y } = dec.target
                {
                    front_ctx
                        .reserved_aoe_points
                        .push((f64::from(x), f64::from(y)));
                }
                decisions.push(dec);
            }
        }

        let front_unit_count = sorted_tags.len();
        if !v3_model_first {
            coordinate_focus_volleys(
                world,
                data,
                &sorted_tags,
                &visible_enemies,
                hazards,
                &self.tracks,
                &mut decisions,
            );
        }

        self.flush_logger();
        let cadence = Cadence::for_temperature(self.config.temperature);
        let front_max_routine = if front_unit_count >= 8 {
            cadence.max_routine_per_front.max(3)
        } else {
            cadence.max_routine_per_front
        };
        throttle_front_proposals(batch_proposals(world, map, decisions), front_max_routine)
    }
}

#[cfg(feature = "pro-sparring")]
fn load_embedded_bundle() -> Result<Option<(Arc<ProCombatBundle>, String)>, String> {
    const EMBEDDED_JSON: &str =
        include_str!(concat!(env!("OUT_DIR"), "/embedded_pro_combat_v2.json"));
    if EMBEDDED_JSON.trim().is_empty() {
        return Ok(None);
    }
    static EMBEDDED: std::sync::OnceLock<Result<(Arc<ProCombatBundle>, String), String>> =
        std::sync::OnceLock::new();
    match EMBEDDED.get_or_init(|| {
        let sha = sha256_hex(EMBEDDED_JSON.as_bytes());
        ProCombatBundle::from_json_str(EMBEDDED_JSON).map(|b| (Arc::new(b), sha))
    }) {
        Ok((bundle, sha)) => Ok(Some((Arc::clone(bundle), sha.clone()))),
        Err(err) => Err(err.clone()),
    }
}

#[cfg(not(feature = "pro-sparring"))]
fn load_embedded_bundle() -> Result<Option<(Arc<ProCombatBundle>, String)>, String> {
    Ok(None)
}

/// Pure-Rust FIPS-180-4 SHA-256 hex digest (zero external crates, `#![forbid(unsafe_code)]`).
fn sha256_hex(input: &[u8]) -> String {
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
    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity((input.len() + 9).div_ceil(64) * 64);
    padded.extend_from_slice(input);
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in padded.as_chunks::<64>().0 {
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
    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}

fn fallback_point_engage(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    sorted_tags: &[u64],
    visible_enemies: &[&Unit],
    hazards: &[Hazard],
) -> Vec<super::Proposal> {
    let mut decisions = Vec::new();
    for &tag in sorted_tags {
        let Some(unit) = world.allies.get(&tag) else {
            continue;
        };
        let Some(kind) = data.units.get(&unit.kind) else {
            continue;
        };
        if unit.health <= 0.0
            || unit.hallucination
            || unit.lifted()
            || is_morphing(unit)
            || is_immobile_deployed(unit, kind)
        {
            continue;
        }
        if !unit.flying && overlapping(unit, hazards) {
            let angle = visible_enemies
                .iter()
                .min_by(|a, b| super::by_distance(xy(unit), a, b))
                .map_or(0.0, |e| direction(xy(e), xy(unit)));
            if let Some((x, y)) =
                resolve_move_destination(world, data, map, unit, angle, 2.5, hazards)
            {
                decisions.push(UnitDecision {
                    tag,
                    kind: unit.kind,
                    ability: MOVE,
                    target: Target::Point {
                        x: x as f32,
                        y: y as f32,
                    },
                    intent: Intent::Escape,
                    move_dir: Some((angle.cos(), angle.sin())),
                });
                continue;
            }
        }
        if unit.orders.is_empty()
            && let Some(nearest) = visible_enemies
                .iter()
                .copied()
                .min_by(|a, b| super::by_distance(xy(unit), a, b))
        {
            let ability = if is_zero_weapon_caster(unit, kind) {
                MOVE
            } else {
                ATTACK
            };
            decisions.push(UnitDecision {
                tag,
                kind: unit.kind,
                ability,
                target: Target::Point {
                    x: nearest.x,
                    y: nearest.y,
                },
                intent: Intent::Routine,
                move_dir: None,
            });
        }
    }
    batch_proposals(world, map, decisions)
}

fn classify_accepted_worker_cls(ability: u32, target: Target) -> Option<usize> {
    match ability {
        1 | 295 | 298 | 1183 | 3666 => Some(1), // MineralWalkEscape / Gather
        ATTACK | 3674 => match target {
            Target::Unit(_) => Some(2),      // PullTarget
            Target::Point { .. } => Some(3), // PullAttackPoint
            Target::None => Some(3),
        },
        MOVE | 3794 => Some(4), // FleeAway
        _ => None,
    }
}

fn classify_accepted_worker_v2_cls(ability: u32, target: Target) -> Option<usize> {
    match ability {
        1 | 295 | 298 | 1183 | 3666 => Some(1), // MineralWalkEscape / Gather
        ATTACK | 3674 => match target {
            Target::Unit(_) => Some(3),      // FocusLowHpWorker
            Target::Point { .. } => Some(4), // AttackMoveCluster
            Target::None => Some(4),
        },
        MOVE | 3794 => Some(5),    // FleeAway
        REPAIR_ABILITY => Some(6), // RepairOrSupport
        _ => None,
    }
}

fn is_repairable_terran_unit(u: &Unit, data: &UnitData) -> bool {
    if u.health <= 0.0
        || u.health + 5.0 >= u.health_max
        || u.progress < 1.0
        || u.hallucination
        || u.flying
    {
        return false;
    }
    matches!(u.kind, 18 | 19 | 21 | 23 | 24 | 47 | 130 | 132)
        || data
            .units
            .get(&u.kind)
            .is_some_and(|k| k.race == 1 && k.structure)
}

fn find_repair_target<'a>(world: &'a World, data: &UnitData, scv: &Unit) -> Option<&'a Unit> {
    if world.minerals == 0 {
        return None;
    }
    let sp = xy(scv);
    world
        .allies
        .values()
        .filter(|u| {
            let needs_vespene = data.units.get(&u.kind).is_some_and(|k| k.vespene_cost > 0);
            u.tag != scv.tag
                && !world.dead_units.contains(&u.tag)
                && is_repairable_terran_unit(u, data)
                && (!needs_vespene || world.vespene > 0)
                && distance_sq(sp, xy(u)) <= 100.0
        })
        .min_by(|a, b| {
            let a_prio = u8::from(!matches!(a.kind, 130 | 24 | 18 | 132));
            let b_prio = u8::from(!matches!(b.kind, 130 | 24 | 18 | 132));
            let a_frac = a.health / a.health_max.max(1.0);
            let b_frac = b.health / b.health_max.max(1.0);
            a_prio
                .cmp(&b_prio)
                .then_with(|| a_frac.total_cmp(&b_frac))
                .then(a.tag.cmp(&b.tag))
        })
}

#[allow(clippy::too_many_arguments)]
fn build_worker_v2_features(
    bundle: &ProCombatBundle,
    world: &World,
    data: &UnitData,
    w: &Unit,
    race_idx: usize,
    nearest: &Unit,
    nd: f32,
    (ux, uy): (f64, f64),
    near_e: &[&Unit],
    ally_w: usize,
    ally_a: usize,
    home_dist: f32,
    home_along: f32,
    home_across: f32,
    enemy_halls: &[(f32, f32)],
    fallback_enemy_base: Option<(f32, f32)>,
    track: Option<&UnitTrack>,
) -> [f32; WORKER_V2_FEAT_DIM] {
    let wp = xy(w);
    let mut enemy_w = 0usize;
    let mut enemy_a = 0usize;
    let mut surround_cnt = 0usize;
    let mut min_reach_hp = 1.0_f32;
    for e in near_e {
        let d2 = distance_sq(wp, xy(e));
        if d2 <= 100.0 {
            if worker(e) {
                enemy_w += 1;
            } else {
                enemy_a += 1;
            }
        }
        if d2 <= 6.25 {
            surround_cnt += 1;
            let emax = (e.health_max + e.shield_max).max(1.0);
            let efrac = ((e.health + e.shield) / emax).clamp(0.0, 1.0);
            if efrac < min_reach_hp {
                min_reach_hp = efrac;
            }
        }
    }

    let mut enemy_hall_dist = 24.0_f32;
    let mut enemy_hall_along = 0.0_f32;
    let mut enemy_hall_across = 0.0_f32;
    let chosen_ehall = enemy_halls
        .iter()
        .copied()
        .min_by(|a, b| {
            let da = (f64::from(a.0) - wp.0).powi(2) + (f64::from(a.1) - wp.1).powi(2);
            let db = (f64::from(b.0) - wp.0).powi(2) + (f64::from(b.1) - wp.1).powi(2);
            da.total_cmp(&db)
        })
        .or(fallback_enemy_base);
    if let Some((ehx, ehy)) = chosen_ehall {
        let ed = (f64::from(ehx) - wp.0).hypot(f64::from(ehy) - wp.1) as f32;
        enemy_hall_dist = ed;
        if ed > 1e-5 {
            let (el, ec) = project_local((f64::from(ehx), f64::from(ehy)), wp, ux, uy);
            enemy_hall_along = el / ed;
            enemy_hall_across = ec / ed;
        }
    }

    let nearest_mineral_dist = world
        .neutral
        .values()
        .filter(|p| p.mineral_contents > 0)
        .map(|p| distance_sq(wp, xy(p)))
        .filter(|&d2| d2 <= 256.0)
        .fold(f64::INFINITY, f64::min);
    let mineral_dist_norm = if nearest_mineral_dist.is_finite() {
        (nearest_mineral_dist.sqrt() as f32 / 12.0).min(1.0)
    } else {
        1.0
    };

    let max_dmg_frac = world
        .allies
        .values()
        .filter(|s| {
            s.tag != w.tag
                && !world.dead_units.contains(&s.tag)
                && is_repairable_terran_unit(s, data)
                && distance_sq(wp, xy(s)) <= 100.0
        })
        .map(|s| (1.0 - s.health / s.health_max.max(1.0)).clamp(0.0, 1.0))
        .fold(0.0_f32, f32::max);

    let es = bundle.unit_prop(nearest.kind);
    let mut v = [0.0_f32; WORKER_V2_FEAT_DIM];
    v[race_idx.min(2)] = 1.0;
    v[3] = (nd / ENGAGEMENT_RADIUS).min(1.0);
    v[4] = (enemy_w as f32).ln_1p() / 4.0;
    v[5] = (enemy_a as f32).ln_1p() / 4.0;
    v[6] = (ally_w as f32).ln_1p() / 4.0;
    v[7] = (ally_a as f32).ln_1p() / 4.0;
    v[8] = if es[5] > 0.5 || worker(nearest) {
        1.0
    } else {
        0.0
    };
    v[9] = if es[4] > 0.5 || nearest.flying {
        1.0
    } else {
        0.0
    };
    v[10] = if es[6] > 0.5 { 1.0 } else { 0.0 };
    v[11] = es[3].min(1.0);
    v[12] = (home_dist / 24.0).min(1.0);
    v[13] = home_along;
    v[14] = home_across;
    v[15] = (enemy_hall_dist / 24.0).min(1.0);
    v[16] = enemy_hall_along;
    v[17] = enemy_hall_across;
    v[18] = mineral_dist_norm;
    let aw = (ally_w + 1) as f32;
    let ew = enemy_w as f32;
    v[19] = (aw - ew) / (aw + ew + 1e-5);
    if let Some(prev) = track.and_then(|t| t.last_worker_v2_cls) {
        match prev {
            0 => v[20] = 1.0,
            1 | 2 => v[21] = 1.0,
            3 | 4 | 6 => v[22] = 1.0,
            _ => {}
        }
    }
    // Live-only slots [23..30]
    v[23] = 1.0;
    v[24] = (w.health / w.health_max.max(1.0)).clamp(0.0, 1.0);
    v[25] = if w.shield_max > 0.0 {
        (w.shield / w.shield_max).clamp(0.0, 1.0)
    } else {
        0.0
    };
    v[26] = if w.cooldown <= 0.5 { 1.0 } else { 0.0 };
    v[27] = (surround_cnt.min(6) as f32) / 6.0;
    v[28] = min_reach_hp;
    v[29] = max_dmg_frac;
    v
}

#[allow(clippy::too_many_arguments)]
fn execute_worker_v2_action(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    w: &Unit,
    nearest: &Unit,
    near_e: &[&Unit],
    hazards: &[Hazard],
    cls: usize,
    repair_target: Option<&Unit>,
) -> Option<UnitDecision> {
    let wp = xy(w);
    match cls {
        0 => None, // ContinueMine
        1 => {
            // MineralWalkEscape
            let patch = super::mineral_escape::escape_patch(world, data, w, nearest)?;
            if w.orders.first().is_some_and(|o| o.targets_unit(patch)) {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: GATHER_ABILITY,
                target: Target::Unit(patch),
                intent: Intent::Escape,
                move_dir: None,
            })
        }
        2 => {
            // MineralStackDrill: mineral-walk onto combat-side patch closest to enemy cluster
            let ep = xy(nearest);
            let patch = world
                .neutral
                .values()
                .filter(|p| p.mineral_contents > 0 && distance_sq(wp, xy(p)) <= 144.0)
                .min_by(|a, b| {
                    distance_sq(ep, xy(a))
                        .total_cmp(&distance_sq(ep, xy(b)))
                        .then(a.tag.cmp(&b.tag))
                })?;
            if w.orders.first().is_some_and(|o| o.targets_unit(patch.tag)) {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: GATHER_ABILITY,
                target: Target::Unit(patch.tag),
                intent: Intent::Routine,
                move_dir: None,
            })
        }
        3 => {
            // FocusLowHpWorker: lowest-HP reachable ground enemy within 3.5t (fallback nearest)
            let tgt = near_e
                .iter()
                .copied()
                .filter(|e| !e.flying && targetable(e) && distance_sq(wp, xy(e)) <= 12.25)
                .min_by(|a, b| {
                    (a.health + a.shield)
                        .total_cmp(&(b.health + b.shield))
                        .then(a.tag.cmp(&b.tag))
                })
                .or_else(|| (!nearest.flying && targetable(nearest)).then_some(nearest))?;
            if already_attacking(world, &[w.tag], tgt.tag) {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: ATTACK,
                target: Target::Unit(tgt.tag),
                intent: Intent::ReadyShot,
                move_dir: None,
            })
        }
        4 => {
            // AttackMoveCluster
            if nearest.flying {
                return None;
            }
            let target = Target::Point {
                x: nearest.x,
                y: nearest.y,
            };
            if has_equivalent_active_order(w, ATTACK, target) {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: ATTACK,
                target,
                intent: Intent::Routine,
                move_dir: unit_direction_vec(wp, xy(nearest)),
            })
        }
        5 => {
            // FleeAway
            let away = direction(xy(nearest), wp);
            let (x, y) = resolve_move_destination(world, data, map, w, away, 3.5, hazards)?;
            let target = Target::Point {
                x: x as f32,
                y: y as f32,
            };
            if has_equivalent_active_order(w, MOVE, target) {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: MOVE,
                target,
                intent: Intent::Escape,
                move_dir: Some((away.cos(), away.sin())),
            })
        }
        6 => {
            // RepairOrSupport
            let tgt = repair_target?;
            if w.orders
                .first()
                .is_some_and(|o| o.ability == REPAIR_ABILITY && o.targets_unit(tgt.tag))
            {
                return None;
            }
            Some(UnitDecision {
                tag: w.tag,
                kind: w.kind,
                ability: REPAIR_ABILITY,
                target: Target::Unit(tgt.tag),
                intent: Intent::Routine,
                move_dir: None,
            })
        }
        _ => None,
    }
}

fn classify_move_action(along: f64, across: f64, dist: f64) -> usize {
    if dist <= 1e-5 {
        return 5; // MoveBackShort
    }
    let cos = along / dist;
    if cos >= 0.5 {
        4 // MoveForward
    } else if cos <= -0.5 {
        if dist < 5.0 { 5 } else { 6 } // MoveBackShort / MoveBackRetreat
    } else if across >= 0.0 {
        7 // MoveLeft
    } else {
        8 // MoveRight
    }
}

fn classify_accepted_token(
    ability: u32,
    target: Target,
    prev_pos: Option<(f32, f32)>,
    last_axis: Option<(f64, f64)>,
) -> usize {
    match ability {
        ATTACK | 3674 => match target {
            Target::Unit(_) => 4, // DirectTarget (idx 3 + 1)
            Target::Point { x, y } => {
                if let Some((ax, ay)) = prev_pos
                    && f64::from(x - ax).hypot(f64::from(y - ay)) >= 6.0
                {
                    3 // AttackPointAdvance (idx 2 + 1)
                } else {
                    2 // AttackPointNear (idx 1 + 1)
                }
            }
            Target::None => 2,
        },
        MOVE | 3794 => match (target, prev_pos, last_axis) {
            (Target::Point { x, y }, Some((ax, ay)), Some((ux, uy))) => {
                let dx = f64::from(x - ax);
                let dy = f64::from(y - ay);
                let dist = dx.hypot(dy);
                let along = dx * ux + dy * uy;
                let across = -dx * uy + dy * ux;
                classify_move_action(along, across, dist) + 1
            }
            _ => 6,
        },
        HOLD_ABILITY | HOLD_HOLD_ABILITY => 10, // HoldPosition (idx 9 + 1)
        STOP_ABILITY => 11,                     // Stop (idx 10 + 1)
        _ => match target {
            Target::None => 12,         // CastSelf (idx 11 + 1)
            Target::Point { .. } => 13, // CastPoint (idx 12 + 1)
            Target::Unit(_) => 14,      // CastUnit (idx 13 + 1)
        },
    }
}

fn race_idx_from_unit(race: i32) -> Option<usize> {
    // SC2 protobuf Race enum: 1 = Terran, 2 = Zerg, 3 = Protoss -> schema RACES = ("T", "P", "Z")
    match race {
        1 => Some(0), // T
        3 => Some(1), // P
        2 => Some(2), // Z
        _ => None,
    }
}

fn detect_own_race_idx(world: &World, data: &UnitData, tags: &[u64]) -> usize {
    for &tag in tags {
        if let Some(u) = world.allies.get(&tag)
            && let Some(k) = data.units.get(&u.kind)
            && let Some(r) = race_idx_from_unit(k.race)
        {
            return r;
        }
    }
    0
}

fn detect_enemy_race_idx_opt(data: &UnitData, enemies: &[&Unit]) -> Option<usize> {
    for &e in enemies {
        if let Some(k) = data.units.get(&e.kind)
            && let Some(r) = race_idx_from_unit(k.race)
        {
            return Some(r);
        }
    }
    None
}

#[cfg(test)]
fn resolve_enemy_race_idx(
    known_enemy_race: Option<usize>,
    data: &UnitData,
    enemies: &[&Unit],
) -> usize {
    known_enemy_race
        .or_else(|| detect_enemy_race_idx_opt(data, enemies))
        .unwrap_or(0)
}

fn nearest_friendly_hall_center(world: &World, tags: &[u64]) -> Option<(f32, f32)> {
    let first = tags.first().and_then(|t| world.allies.get(t))?;
    world
        .allies
        .values()
        .filter(|u| town_hall(u, world))
        .min_by(|a, b| super::by_distance(xy(first), a, b))
        .map(|h| (h.x, h.y))
}

fn estimate_enemy_base(
    world: &World,
    map: &MapInfo,
    home: Option<(f32, f32)>,
) -> Option<(f32, f32)> {
    if let Some(hall) = world
        .enemies
        .values()
        .filter(|u| matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132) && u.health > 0.0)
        .min_by_key(|u| u.tag)
    {
        return Some((hall.x, hall.y));
    }
    let home = home?;
    map.start_locations
        .iter()
        .copied()
        .filter(|&(x, y)| (x - home.0).hypot(y - home.1) > 20.0)
        .min_by(|a, b| {
            let da = (a.0 - home.0).hypot(a.1 - home.1);
            let db = (b.0 - home.0).hypot(b.1 - home.1);
            da.total_cmp(&db)
        })
}

fn local_frame(actor: Point, nearest: Point) -> (f64, f64) {
    let dx = nearest.0 - actor.0;
    let dy = nearest.1 - actor.1;
    let d = dx.hypot(dy);
    if d > 1e-5 {
        (dx / d, dy / d)
    } else {
        (1.0, 0.0)
    }
}

fn project_local(p: Point, actor: Point, ux: f64, uy: f64) -> (f32, f32) {
    let dx = p.0 - actor.0;
    let dy = p.1 - actor.1;
    ((dx * ux + dy * uy) as f32, (-dx * uy + dy * ux) as f32)
}

fn effective_reach_from_props(actor_prop: [f32; 8], target_id: u32, target_prop: [f32; 8]) -> f32 {
    if target_id == 4 {
        actor_prop[0].max(actor_prop[1])
    } else if target_prop[4] > 0.5 {
        actor_prop[1]
    } else {
        actor_prop[0]
    }
}

/// Exact 33 high-threat backline casters, siege/zone anchors, and capital air / key
/// transports guaranteed representation in ProCombat v4 threat-stratified `K_ENEMIES=8`
/// slot selection (1:1 match with `pro_combat_schema.py::HIGH_THREAT_CASTER_SIEGE_CAPITAL_IDS`).
pub fn is_high_threat_caster_siege_capital(kind: u32) -> bool {
    matches!(
        kind,
        // Casters / Splash (13)
        4 | 50 | 56 | 75 | 77 | 111 | 127 | 141 | 495 | 499 | 688 | 694 | 733
        // Siege / Zone Anchors (11)
        | 32 | 33 | 52 | 109 | 130 | 500 | 502 | 503 | 689 | 691 | 734
        // Capital Air / Key Transports (9)
        | 10 | 54 | 57 | 79 | 80 | 81 | 114 | 136 | 496
    )
}

/// Deterministic threat-stratified top-K enemy slot selection matching
/// `pro_combat_schema.py::select_enemy_slots_v4` 1:1.
/// Input `sorted_enemies` must already be sorted by `(d2, tag)`.
/// Output is always sorted by `(d2, tag)` so slot 0 remains the global nearest anchor.
pub fn select_enemy_slots_v4<'a>(
    bundle: &ProCombatBundle,
    actor_pos: Point,
    sorted_enemies: &[&'a Unit],
) -> Vec<&'a Unit> {
    if sorted_enemies.len() <= K_ENEMIES {
        return sorted_enemies.to_vec();
    }
    let mut chosen: Vec<&'a Unit> = Vec::with_capacity(K_ENEMIES);
    let mut chosen_tags: BTreeSet<u64> = BTreeSet::new();
    // Phase A: keep the K_NEAREST_CORE_V4 (4) closest enemies unconditionally.
    for &e in sorted_enemies.iter().take(K_NEAREST_CORE_V4) {
        chosen.push(e);
        chosen_tags.insert(e.tag);
    }
    // Phase B: promote up to K_HIGH_THREAT_MAX_V4 (4) unchosen high-threat enemies within 16t,
    // sorted by (-value_k, d2, tag), prioritizing distinct unit types first (Pass B1) then copies (B2).
    let mut ht_cands: Vec<&'a Unit> = sorted_enemies[K_NEAREST_CORE_V4..]
        .iter()
        .copied()
        .filter(|e| is_high_threat_caster_siege_capital(e.kind))
        .collect();
    ht_cands.sort_by(|a, b| {
        let va = bundle.unit_prop(a.kind)[3];
        let vb = bundle.unit_prop(b.kind)[3];
        vb.total_cmp(&va)
            .then_with(|| super::by_distance(actor_pos, a, b))
    });
    let phase_b_quota = K_HIGH_THREAT_MAX_V4.min(K_ENEMIES.saturating_sub(chosen.len()));
    let mut phase_b_picked = 0usize;
    let mut seen_ht_kinds: BTreeSet<u32> = BTreeSet::new();
    let mut ht_deferred: Vec<&'a Unit> = Vec::new();
    for e in ht_cands {
        if phase_b_picked >= phase_b_quota {
            break;
        }
        if seen_ht_kinds.insert(e.kind) {
            chosen.push(e);
            chosen_tags.insert(e.tag);
            phase_b_picked += 1;
        } else {
            ht_deferred.push(e);
        }
    }
    for e in ht_deferred {
        if phase_b_picked >= phase_b_quota {
            break;
        }
        chosen.push(e);
        chosen_tags.insert(e.tag);
        phase_b_picked += 1;
    }
    // Phase C: fill any remaining slots with nearest unchosen enemies.
    if chosen.len() < K_ENEMIES {
        for &e in &sorted_enemies[K_NEAREST_CORE_V4..] {
            if chosen_tags.insert(e.tag) {
                chosen.push(e);
                if chosen.len() >= K_ENEMIES {
                    break;
                }
            }
        }
    }
    chosen.sort_by(|a, b| super::by_distance(actor_pos, a, b));
    chosen
}

/// Strictly causal active ground/AoE hazard representation matching
/// `pro_combat_schema.py::ActiveHazard` 1:1.
#[derive(Clone, Copy, Debug)]
pub struct ActiveHazardV4 {
    pub x: f32,
    pub y: f32,
    pub radius: f32,
    pub start_tick: u32,
    pub end_tick: u32,
    /// 0 = dot_aoe, 1 = delayed_burst, 2 = zone_cc
    pub cat_idx: usize,
    pub affects_air: bool,
    pub air_only: bool,
    pub hits_both_sides: bool,
    pub owner_is_ally: bool,
    pub fixed_urgency: Option<f32>,
}

/// Collect strictly causal live SC2 hazards from `world.effects` and live hazard units/buffs.
pub fn collect_live_hazards_v4(
    world: &World,
    effect_births: &BTreeMap<(u32, i32, i32), u32>,
    unit_births: &BTreeMap<u64, u32>,
) -> Vec<ActiveHazardV4> {
    let now = world.tick;
    let mut out = Vec::new();
    struct EffectHazardSpec {
        radius: f32,
        dur: u32,
        cat_idx: usize,
        affects_air: bool,
        air_only: bool,
        hits_both_sides: bool,
        fixed_urgency: Option<f32>,
    }
    for ef in &world.effects {
        let friendly = matches!(ef.alliance, 1 | 2);
        let spec = match ef.id {
            1 => Some(EffectHazardSpec {
                radius: ef.radius.max(2.0),
                dur: 64,
                cat_idx: 0,
                affects_air: true,
                air_only: false,
                hits_both_sides: true,
                fixed_urgency: None,
            }), // PsiStorm
            7 => Some(EffectHazardSpec {
                radius: ef.radius.max(8.0),
                dur: 314,
                cat_idx: 1,
                affects_air: true,
                air_only: false,
                hits_both_sides: true,
                fixed_urgency: None,
            }), // TacNukeStrike
            8 | 9 => Some(EffectHazardSpec {
                radius: ef.radius.max(5.0),
                dur: 224,
                cat_idx: 0,
                affects_air: false,
                air_only: false,
                hits_both_sides: false,
                fixed_urgency: None,
            }), // LiberatorAG
            10 => Some(EffectHazardSpec {
                radius: ef.radius.max(2.0),
                dur: 134,
                cat_idx: 2,
                affects_air: false,
                air_only: false,
                hits_both_sides: false,
                fixed_urgency: None,
            }), // BlindingCloud
            11 => Some(EffectHazardSpec {
                radius: ef.radius.max(1.5),
                dur: 56,
                cat_idx: 1,
                affects_air: true,
                air_only: false,
                hits_both_sides: true,
                fixed_urgency: None,
            }), // CorrosiveBile
            12 => Some(EffectHazardSpec {
                radius: ef.radius.max(2.0),
                dur: 28,
                cat_idx: 0,
                affects_air: false,
                air_only: false,
                hits_both_sides: false,
                fixed_urgency: Some(0.90),
            }), // LurkerSpines
            _ => None,
        };
        if let Some(s) = spec {
            for &(x, y) in &ef.positions {
                let key = (ef.id, (x * 2.0).round() as i32, (y * 2.0).round() as i32);
                let start_tick = effect_births.get(&key).copied().unwrap_or(now);
                out.push(ActiveHazardV4 {
                    x,
                    y,
                    radius: s.radius,
                    start_tick,
                    end_tick: start_tick.saturating_add(s.dur).max(now),
                    cat_idx: s.cat_idx,
                    affects_air: s.affects_air,
                    air_only: s.air_only,
                    hits_both_sides: s.hits_both_sides,
                    owner_is_ally: friendly,
                    fixed_urgency: s.fixed_urgency,
                });
            }
        }
    }
    let push_unit_hazard = |u: &Unit, owner_is_ally: bool, out: &mut Vec<ActiveHazardV4>| {
        if u.tag == 0 || u.health <= 0.0 || u.hallucination || world.dead_units.contains(&u.tag) {
            return;
        }
        let bt = unit_births.get(&u.tag).copied().unwrap_or(now);
        match u.kind {
            733 => out.push(ActiveHazardV4 {
                // DisruptorPhased (PurificationNova orb, friendly fire!)
                x: u.x,
                y: u.y,
                radius: 2.2,
                start_tick: bt,
                end_tick: bt.saturating_add(47).max(now),
                cat_idx: 1,
                affects_air: false,
                air_only: false,
                hits_both_sides: true,
                owner_is_ally,
                fixed_urgency: None,
            }),
            830 => out.push(ActiveHazardV4 {
                // KD8Charge
                x: u.x,
                y: u.y,
                radius: 2.0,
                start_tick: bt,
                end_tick: bt.saturating_add(45).max(now),
                cat_idx: 1,
                affects_air: false,
                air_only: false,
                hits_both_sides: false,
                owner_is_ally,
                fixed_urgency: None,
            }),
            500 => out.push(ActiveHazardV4 {
                // WidowMineBurrowed
                x: u.x,
                y: u.y,
                radius: 2.2,
                start_tick: bt,
                end_tick: now.saturating_add(100),
                cat_idx: 1,
                affects_air: true,
                air_only: false,
                hits_both_sides: false,
                owner_is_ally,
                fixed_urgency: Some(0.75),
            }),
            732 => out.push(ActiveHazardV4 {
                // OracleStasisTrap
                x: u.x,
                y: u.y,
                radius: 4.0,
                start_tick: bt,
                end_tick: now.saturating_add(100),
                cat_idx: 2,
                affects_air: false,
                air_only: false,
                hits_both_sides: false,
                owner_is_ally,
                fixed_urgency: Some(0.80),
            }),
            135 => out.push(ActiveHazardV4 {
                // ForceField (blocks both sides)
                x: u.x,
                y: u.y,
                radius: 1.5,
                start_tick: bt,
                end_tick: bt.saturating_add(246).max(now),
                cat_idx: 2,
                affects_air: false,
                air_only: false,
                hits_both_sides: true,
                owner_is_ally,
                fixed_urgency: None,
            }),
            824 => out.push(ActiveHazardV4 {
                // ParasiticBombDummy (air-only DoT)
                x: u.x,
                y: u.y,
                radius: 3.0,
                start_tick: bt,
                end_tick: bt.saturating_add(157).max(now),
                cat_idx: 0,
                affects_air: true,
                air_only: true,
                hits_both_sides: false,
                owner_is_ally,
                fixed_urgency: None,
            }),
            _ => {}
        }
    };
    for e in world.enemies.values() {
        if enemy_visible(world, e) {
            push_unit_hazard(e, false, &mut out);
        }
    }
    for a in world.allies.values() {
        push_unit_hazard(a, true, &mut out);
        if a.tag != 0 && a.health > 0.0 && !a.hallucination && !world.dead_units.contains(&a.tag) {
            let bt = unit_births.get(&a.tag).copied().unwrap_or(now);
            if a.buffs.contains(&132) {
                // Friendly air unit afflicted by enemy Parasitic Bomb (buff 132)
                out.push(ActiveHazardV4 {
                    x: a.x,
                    y: a.y,
                    radius: 3.0,
                    start_tick: bt,
                    end_tick: bt.saturating_add(157).max(now),
                    cat_idx: 0,
                    affects_air: true,
                    air_only: true,
                    hits_both_sides: false,
                    owner_is_ally: false,
                    fixed_urgency: None,
                });
            }
            if a.buffs.contains(&17) {
                // Friendly unit afflicted by enemy Fungal Growth (buff 17)
                out.push(ActiveHazardV4 {
                    x: a.x,
                    y: a.y,
                    radius: 2.25,
                    start_tick: bt,
                    end_tick: bt.saturating_add(67).max(now),
                    cat_idx: 0,
                    affects_air: true,
                    air_only: false,
                    hits_both_sides: false,
                    owner_is_ally: false,
                    fixed_urgency: None,
                });
            }
        }
    }
    for n in world.neutral.values() {
        if n.kind == 135 {
            push_unit_hazard(n, false, &mut out);
        }
    }
    out
}

/// Compute strictly causal 8-dim nearest-active-hazard vector (`actor_feats[42..50]`)
/// matching `pro_combat_schema.py::compute_hazard_features_v4` 1:1.
pub fn compute_hazard_features_v4(
    actor_pos: Point,
    (ux, uy): (f64, f64),
    actor_is_air: bool,
    now_tick: u32,
    active_hazards: &[ActiveHazardV4],
) -> [f32; ACTOR_HAZARD_DIM_V4] {
    let mut out = [0.0_f32; ACTOR_HAZARD_DIM_V4];
    if active_hazards.is_empty() {
        return out;
    }
    let mut best_key: Option<(u8, f32, f32, f32, f32)> = None;
    let mut best_vals: Option<(f32, f32, f32, f32, f32, usize)> = None;
    for h in active_hazards {
        if now_tick < h.start_tick || now_tick > h.end_tick {
            continue;
        }
        if !h.hits_both_sides && h.owner_is_ally {
            continue;
        }
        if actor_is_air && !h.affects_air {
            continue;
        }
        if !actor_is_air && h.air_only {
            continue;
        }
        let dist = (f64::from(h.x) - actor_pos.0).hypot(f64::from(h.y) - actor_pos.1) as f32;
        let d_edge = dist - h.radius;
        if d_edge > HAZARD_SEARCH_MARGIN_V4 {
            continue;
        }
        let urgency = if let Some(u) = h.fixed_urgency {
            u
        } else {
            let dur = h.end_tick.saturating_sub(h.start_tick).max(1) as f32;
            let frac = (now_tick.saturating_sub(h.start_tick) as f32 / dur).clamp(0.0, 1.0);
            if h.cat_idx == 1 {
                frac.clamp(0.1, 1.0)
            } else {
                (1.0 - 0.5 * frac).clamp(0.5, 1.0)
            }
        };
        let in_rank: u8 = if d_edge <= 0.0 { 0 } else { 1 };
        let key = (in_rank, d_edge, -urgency, h.x, h.y);
        let is_better = best_key.is_none_or(|bk| {
            key.0
                .cmp(&bk.0)
                .then_with(|| key.1.total_cmp(&bk.1))
                .then_with(|| key.2.total_cmp(&bk.2))
                .then_with(|| key.3.total_cmp(&bk.3))
                .then_with(|| key.4.total_cmp(&bk.4))
                .is_lt()
        });
        if is_better {
            best_key = Some(key);
            let (h_along, h_across) =
                project_local((f64::from(h.x), f64::from(h.y)), actor_pos, ux, uy);
            best_vals = Some((
                if d_edge <= 0.0 { 1.0 } else { 0.0 },
                (h_along / HAZARD_SEARCH_MARGIN_V4).clamp(-1.0, 1.0),
                (h_across / HAZARD_SEARCH_MARGIN_V4).clamp(-1.0, 1.0),
                (d_edge / HAZARD_SEARCH_MARGIN_V4).clamp(-1.0, 1.0),
                urgency,
                h.cat_idx,
            ));
        }
    }
    if let Some((in_flag, dx_r, dy_r, d_e_n, urg, cat)) = best_vals {
        out[0] = in_flag;
        out[1] = dx_r;
        out[2] = dy_r;
        out[3] = d_e_n;
        out[4] = urg;
        if cat <= 2 {
            out[5 + cat] = 1.0;
        }
    }
    out
}

/// Build exact pro-combat-v2/v3/v4 actor, K=8 enemy, and K=8 ally feature tensors matching
/// `tools/eval-loop/pro_combat_extract.py::build_combat_features` column-for-column.
#[allow(clippy::too_many_arguments)]
fn build_features(
    bundle: &ProCombatBundle,
    world: &World,
    map: &MapInfo,
    unit: &Unit,
    race_idx: usize,
    enemy_race_idx: usize,
    (ux, uy): (f64, f64),
    local_enemies: &[&Unit],
    slot_enemies: &[&Unit],
    local_allies: &[&Unit],
    home_halls: &[(f32, f32)],
    enemy_base_pos: Option<(f32, f32)>,
    track: Option<&UnitTrack>,
    front_ctx: Option<&FrontContext<'_>>,
    active_hazards_v4: &[ActiveHazardV4],
) -> ForwardInput {
    let mut actor_feats = [0.0_f32; ACTOR_FEAT_DIM];
    // [0..9]: matchup 1-hot (TvT, TvP, TvZ, PvT, PvP, PvZ, ZvT, ZvP, ZvZ)
    let matchup = (race_idx * 3 + enemy_race_idx).min(8);
    actor_feats[matchup] = 1.0;

    let actor_prop = bundle.unit_prop(unit.kind);
    let actor_pos = xy(unit);
    let nearest = local_enemies[0];
    let nearest_dist = distance_sq(actor_pos, xy(nearest)).sqrt() as f32;

    // Allies within ENGAGEMENT_RADIUS (excluding self).
    let mut ally_combat = 0usize;
    let mut ally_packed = 0usize;
    let mut ally_workers = 0usize;
    let mut ally_front = 0usize;
    let mut ally_val = actor_prop[3];
    let mut ally_cx = 0.0_f32;
    let mut ally_cy = 0.0_f32;
    for &a in local_allies {
        let p = bundle.unit_prop(a.kind);
        let d2 = distance_sq(actor_pos, xy(a));
        if p[5] > 0.5 {
            ally_workers += 1;
        } else if p[7] <= 0.5 || p[0] > 0.0 || p[1] > 0.0 {
            ally_combat += 1;
        }
        if d2 <= 9.0 {
            ally_packed += 1;
        }
        let (al, ac) = project_local(xy(a), actor_pos, ux, uy);
        if al > 0.0 {
            ally_front += 1;
        }
        ally_val += p[3];
        ally_cx += al;
        ally_cy += ac;
    }
    if !local_allies.is_empty() {
        let inv = 1.0 / (local_allies.len() as f32);
        ally_cx *= inv;
        ally_cy *= inv;
    }

    // Enemy summary across all local enemies.
    let mut enemy_combat = 0usize;
    let mut enemy_close4 = 0usize;
    let mut enemy_workers = 0usize;
    let mut enemy_val = 0.0_f32;
    let mut enemy_cx = 0.0_f32;
    let mut enemy_cy = 0.0_f32;
    for &e in local_enemies {
        let p = bundle.unit_prop(e.kind);
        let d2 = distance_sq(actor_pos, xy(e));
        if p[5] > 0.5 {
            enemy_workers += 1;
        } else if p[7] <= 0.5 || p[0] > 0.0 || p[1] > 0.0 {
            enemy_combat += 1;
        }
        if d2 <= 16.0 {
            enemy_close4 += 1;
        }
        enemy_val += p[3];
        let (al, ac) = project_local(xy(e), actor_pos, ux, uy);
        enemy_cx += al;
        enemy_cy += ac;
    }
    if !local_enemies.is_empty() {
        let inv = 1.0 / (local_enemies.len() as f32);
        enemy_cx *= inv;
        enemy_cy *= inv;
    }

    // Home base direction (nearest friendly town hall) and enemy starting base direction.
    let mut home_along = 0.0_f32;
    let mut home_across = 0.0_f32;
    let mut home_dist_norm = 1.0_f32;
    if let Some(&(hx, hy)) = home_halls.iter().min_by(|a, b| {
        let da = (f64::from(a.0) - actor_pos.0).powi(2) + (f64::from(a.1) - actor_pos.1).powi(2);
        let db = (f64::from(b.0) - actor_pos.0).powi(2) + (f64::from(b.1) - actor_pos.1).powi(2);
        da.total_cmp(&db)
    }) {
        let hd = (f64::from(hx) - actor_pos.0).hypot(f64::from(hy) - actor_pos.1) as f32;
        home_dist_norm = (hd / 40.0).min(1.0);
        if hd > 1e-5 {
            let (hl, hc) = project_local((f64::from(hx), f64::from(hy)), actor_pos, ux, uy);
            home_along = hl / hd;
            home_across = hc / hd;
        }
    }

    let mut ebase_along = 0.0_f32;
    let mut ebase_across = 0.0_f32;
    let mut ebase_dist_norm = 1.0_f32;
    if let Some((ebx, eby)) = enemy_base_pos {
        let ebd = (f64::from(ebx) - actor_pos.0).hypot(f64::from(eby) - actor_pos.1) as f32;
        ebase_dist_norm = (ebd / 40.0).min(1.0);
        if ebd > 1e-5 {
            let (el, ec) = project_local((f64::from(ebx), f64::from(eby)), actor_pos, ux, uy);
            ebase_along = el / ebd;
            ebase_across = ec / ebd;
        }
    }

    let scale_cnt = |k: usize| (k as f32).ln_1p() / 4.0;
    actor_feats[9] = (nearest_dist / ENGAGEMENT_RADIUS).min(1.0);
    actor_feats[10] = scale_cnt(ally_combat);
    actor_feats[11] = scale_cnt(enemy_combat);
    actor_feats[12] = scale_cnt(ally_packed);
    actor_feats[13] = scale_cnt(enemy_close4);
    actor_feats[14] = scale_cnt(ally_workers);
    actor_feats[15] = scale_cnt(enemy_workers);
    actor_feats[16] = scale_cnt(ally_front);
    actor_feats[17] = ((ally_combat + 1) as f32 - enemy_combat as f32)
        / ((ally_combat + 1 + enemy_combat) as f32 + 1e-5);
    actor_feats[18] = (ally_val - enemy_val) / (ally_val + enemy_val + 0.1);
    actor_feats[19] = (enemy_cx / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0);
    actor_feats[20] = (enemy_cy / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0);
    actor_feats[21] = (ally_cx / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0);
    actor_feats[22] = (ally_cy / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0);
    actor_feats[23] = home_along;
    actor_feats[24] = home_across;
    actor_feats[25] = home_dist_norm;
    actor_feats[26] = ebase_along;
    actor_feats[27] = ebase_across;
    let same_type_local_count = 1 + local_allies.iter().filter(|a| a.kind == unit.kind).count();
    actor_feats[28] = (same_type_local_count.min(20) as f32) / 20.0;
    let loops_since = track
        .and_then(|t| t.orders[0])
        .map_or(48.0, |o| world.tick.saturating_sub(o.tick) as f32);
    actor_feats[29] = (loops_since / 48.0).clamp(0.0, 1.0);
    actor_feats[30] = actor_prop[0] / 13.0;
    actor_feats[31] = actor_prop[1] / 14.0;
    actor_feats[32] = if actor_prop[4] > 0.5 { 1.0 } else { 0.0 };
    actor_feats[33] = if actor_prop[6] > 0.5 { 1.0 } else { 0.0 };

    // [34..37]: race-specific upgrade flags
    let upgrade_ids: [u32; 3] = match race_idx {
        0 => [15, 16, 17],
        1 => [87, 86, 52],
        _ => [66, 2, 75],
    };
    for (slot, uid) in upgrade_ids.into_iter().enumerate() {
        actor_feats[34 + slot] = if world.upgrades.contains(&uid) {
            1.0
        } else {
            0.0
        };
    }

    // [37..42]: live-only slots (zero-weight in Stage-1 BC, populated live for Stage-2)
    let max_vitals = (unit.health_max + unit.shield_max).max(1.0);
    let hp_frac = finite_or_zero((unit.health + unit.shield) / max_vitals).clamp(0.0, 1.0);
    let energy_frac = finite_or_zero(if unit.energy_max > 0.0 {
        unit.energy / unit.energy_max
    } else {
        unit.energy / 200.0
    })
    .clamp(0.0, 1.0);
    let weapon_ready = if unit.cooldown <= 0.5 { 1.0 } else { 0.0 };
    let high_ground_adv = match (
        map.elevation(unit.x, unit.y),
        map.elevation(nearest.x, nearest.y),
    ) {
        (Some(a), Some(b)) => ((f32::from(a) - f32::from(b)) / 32.0).clamp(-1.0, 1.0),
        _ => 0.0,
    };
    actor_feats[37] = 1.0;
    actor_feats[38] = hp_frac;
    actor_feats[39] = energy_frac;
    actor_feats[40] = weapon_ready;
    actor_feats[41] = high_ground_adv;

    // Previous 3 orders (index 0 = most recent)
    let prev_orders = track.map_or([0; PREV_HISTORY_LEN], |t| {
        [
            t.orders[0].map_or(0, |o| o.action_token),
            t.orders[1].map_or(0, |o| o.action_token),
            t.orders[2].map_or(0, |o| o.action_token),
        ]
    });

    // K_ENEMIES entity features (exact match to pro_combat_extract.py + live v3 cols [16..18])
    let mut enemy_kind_idx = [0usize; K_ENEMIES];
    let mut enemy_mask = [0.0_f32; K_ENEMIES];
    let mut enemy_feats = [[0.0_f32; ENEMY_FEAT_DIM]; K_ENEMIES];
    let mut enemy_feats_v3 = [[0.0_f32; 2]; K_ENEMIES];
    let mut enemy_feats_v5 = [[0.0_f32; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES];
    let actor_elev = map.elevation(unit.x, unit.y);
    let prior_target_tag = unit
        .orders
        .first()
        .filter(|o| matches!(o.ability, ATTACK | 3674))
        .and_then(|o| o.target_tag())
        .or_else(|| (unit.engaged_target_tag != 0).then_some(unit.engaged_target_tag));

    for (k, &e) in slot_enemies.iter().take(K_ENEMIES).enumerate() {
        enemy_kind_idx[k] = bundle.unit_idx(e.kind);
        enemy_mask[k] = 1.0;
        let ep = bundle.unit_prop(e.kind);
        let (al, ac) = project_local(xy(e), actor_pos, ux, uy);
        let d = distance_sq(actor_pos, xy(e)).sqrt() as f32;
        let my_reach = effective_reach_from_props(actor_prop, e.kind, ep);
        let foe_reach = effective_reach_from_props(ep, unit.kind, actor_prop);
        let e_max_v = (e.health_max + e.shield_max).max(1.0);
        let e_hp_frac = finite_or_zero((e.health + e.shield) / e_max_v).clamp(0.0, 1.0);
        let e_sh_frac = if e.shield_max > 0.0 {
            finite_or_zero(e.shield / e.shield_max).clamp(0.0, 1.0)
        } else {
            0.0
        };

        enemy_feats[k] = [
            (al / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0),
            (ac / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0),
            (d / ENGAGEMENT_RADIUS).min(1.0),
            if my_reach > 0.0 {
                (d / my_reach.max(1.0)).min(2.0) / 2.0
            } else {
                1.0
            },
            if my_reach > 0.0 && d <= my_reach + 1.0 {
                1.0
            } else {
                0.0
            },
            if foe_reach > 0.0 && d <= foe_reach + 1.0 {
                1.0
            } else {
                0.0
            },
            if ep[5] > 0.5 || worker(e) { 1.0 } else { 0.0 },
            if ep[4] > 0.5 || e.flying { 1.0 } else { 0.0 },
            if ep[6] > 0.5 { 1.0 } else { 0.0 },
            if ep[7] > 0.5 { 1.0 } else { 0.0 },
            ep[3].min(1.0),
            if prior_target_tag == Some(e.tag) {
                1.0
            } else {
                0.0
            },
            if e.kind == nearest.kind { 1.0 } else { 0.0 },
            // Live-only cols [13..16]
            1.0,
            e_hp_frac,
            e_sh_frac,
        ];
        // Live v3 cols [16 = planned_incoming_dmg_frac, 17 = already_aoe_marked]
        let cur_ehp = (e.health + e.shield).max(1.0);
        let planned_dmg = front_ctx
            .and_then(|c| c.planned_incoming_dmg.get(&e.tag).copied())
            .unwrap_or(0.0);
        let aoe_marked = if front_ctx.is_some_and(|c| {
            c.reserved_aoe_points
                .iter()
                .any(|&rp| distance_sq(xy(e), rp) <= 6.25)
        }) {
            1.0
        } else {
            0.0
        };
        enemy_feats_v3[k] = [
            finite_or_zero(planned_dmg / cur_ehp).clamp(0.0, 2.0),
            aoe_marked,
        ];
        if bundle.schema >= SCHEMA_VERSION_V5 {
            let e_elev_delta = match (actor_elev, map.elevation(e.x, e.y)) {
                (Some(a), Some(b)) => ((f32::from(a) - f32::from(b)) / 32.0).clamp(-1.0, 1.0),
                _ => 0.0,
            };
            let e_cloak_flag = if is_cloaked_or_burrowed_v5(e) {
                1.0
            } else {
                0.0
            };
            enemy_feats_v5[k] = [e_elev_delta, e_cloak_flag];
        }
    }

    // K_ALLIES entity features (exact match to pro_combat_extract.py:372-386)
    let mut ally_kind_idx = [0usize; K_ALLIES];
    let mut ally_mask = [0.0_f32; K_ALLIES];
    let mut ally_feats = [[0.0_f32; ALLY_FEAT_DIM]; K_ALLIES];
    for (k, &a) in local_allies.iter().take(K_ALLIES).enumerate() {
        ally_kind_idx[k] = bundle.unit_idx(a.kind);
        ally_mask[k] = 1.0;
        let ap = bundle.unit_prop(a.kind);
        let (al, ac) = project_local(xy(a), actor_pos, ux, uy);
        let d = distance_sq(actor_pos, xy(a)).sqrt() as f32;
        let a_max_v = (a.health_max + a.shield_max).max(1.0);
        let a_hp_frac = finite_or_zero((a.health + a.shield) / a_max_v).clamp(0.0, 1.0);
        ally_feats[k] = [
            (al / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0),
            (ac / ENGAGEMENT_RADIUS).clamp(-1.0, 1.0),
            (d / ENGAGEMENT_RADIUS).min(1.0),
            if ap[5] > 0.5 || worker(a) { 1.0 } else { 0.0 },
            if ap[0].max(ap[1]) >= 3.0 { 1.0 } else { 0.0 },
            if ap[4] > 0.5 || a.flying { 1.0 } else { 0.0 },
            if al > 0.0 { 1.0 } else { 0.0 },
            if a.kind == unit.kind { 1.0 } else { 0.0 },
            // Live-only col [8]
            a_hp_frac,
        ];
    }

    let actor_feats_v4 = if bundle.schema >= SCHEMA_VERSION_V4 {
        compute_hazard_features_v4(
            actor_pos,
            (ux, uy),
            unit.flying || actor_prop[4] > 0.5,
            world.tick,
            active_hazards_v4,
        )
    } else {
        [0.0_f32; ACTOR_HAZARD_DIM_V4]
    };

    let actor_feats_v5 = if bundle.schema >= SCHEMA_VERSION_V5 {
        compute_fight_condition_features_v5(
            world,
            map,
            bundle,
            unit,
            nearest,
            local_allies,
            local_enemies,
            ebase_dist_norm,
        )
    } else {
        [0.0_f32; ACTOR_FIGHT_COND_DIM_V5]
    };

    ForwardInput {
        race_idx,
        actor_kind_idx: bundle.unit_idx(unit.kind),
        prev_orders,
        actor_feats,
        actor_feats_v4,
        actor_feats_v5,
        enemy_kind_idx,
        enemy_mask,
        enemy_feats,
        enemy_feats_v3,
        enemy_feats_v5,
        ally_kind_idx,
        ally_mask,
        ally_feats,
    }
}

/// W29 v5 static-defense cover unit kinds (1:1 with `pro_combat_schema.py::STATIC_DEF_COVER_IDS`).
fn is_static_def_cover_v5(kind: u32) -> bool {
    matches!(kind, 23 | 24 | 66 | 98 | 99 | 130 | 1910)
}

/// W29 v5 detector unit kinds (1:1 with `pro_combat_schema.py::DETECTOR_UNIT_IDS`).
fn is_detector_kind_v5(kind: u32) -> bool {
    matches!(kind, 23 | 56 | 66 | 82 | 99 | 129 | 1911 | 1912)
}

/// W29 v5 cloaked or burrowed enemy check (1:1 with `pro_combat_schema.py::CLOAK_OR_BURROW_UNIT_IDS`
/// plus live SC2 `cloak in {1, 2}` and `is_burrowed`).
fn is_cloaked_or_burrowed_v5(unit: &Unit) -> bool {
    matches!(unit.cloak, 1 | 2)
        || unit.is_burrowed
        || matches!(
            unit.kind,
            76 | 82
                | 115
                | 116
                | 117
                | 118
                | 119
                | 125
                | 127
                | 131
                | 137
                | 493
                | 500
                | 503
                | 732
                | 1911
        )
}

/// Rotation-invariant circular dispersion `1 - R` in `[0.0, 1.0]`
/// (1:1 with `pro_combat_schema.py::compute_circular_dispersion`).
fn compute_circular_dispersion(origin: (f64, f64), points: &[(f64, f64)]) -> f32 {
    let mut sx = 0.0_f64;
    let mut sy = 0.0_f64;
    let mut n = 0usize;
    for &(px, py) in points {
        let dx = px - origin.0;
        let dy = py - origin.1;
        let d = dx.hypot(dy);
        if d >= 0.25 {
            sx += dx / d;
            sy += dy / d;
            n += 1;
        }
    }
    if n < 2 {
        return 0.0;
    }
    let inv = 1.0 / (n as f64);
    let r = (sx * inv).hypot(sy * inv);
    (1.0 - r).clamp(0.0, 1.0) as f32
}

/// Build the 11 W29 v5 actor fight-condition features (`actor_feats[50..61]`)
/// matching `pro_combat_extract.py::build_combat_features` 1:1.
#[allow(clippy::too_many_arguments)]
fn compute_fight_condition_features_v5(
    world: &World,
    map: &MapInfo,
    bundle: &ProCombatBundle,
    unit: &Unit,
    nearest: &Unit,
    local_allies: &[&Unit],
    local_enemies: &[&Unit],
    ebase_dist_norm: f32,
) -> [f32; ACTOR_FIGHT_COND_DIM_V5] {
    let actor_pos = xy(unit);
    let actor_prop = bundle.unit_prop(unit.kind);
    let actor_on_creep = if world.on_creep(unit.x, unit.y) {
        1.0
    } else {
        0.0
    };
    let nearest_on_creep = if world.on_creep(nearest.x, nearest.y) {
        1.0
    } else {
        0.0
    };
    let local_openness = map.local_openness_r5(unit.x, unit.y);
    let on_ramp = if map.is_ramp(unit.x, unit.y) {
        1.0
    } else {
        0.0
    };

    // [54] ally_concave_arc_norm around world centroid of all local enemies (<= 16t).
    let (mut esx, mut esy) = (0.0_f64, 0.0_f64);
    for &e in local_enemies {
        esx += f64::from(e.x);
        esy += f64::from(e.y);
    }
    let ecx_w = if local_enemies.is_empty() {
        actor_pos.0
    } else {
        esx / (local_enemies.len() as f64)
    };
    let ecy_w = if local_enemies.is_empty() {
        actor_pos.1
    } else {
        esy / (local_enemies.len() as f64)
    };
    let mut ally_combat_pts: Vec<(f64, f64)> = Vec::with_capacity(local_allies.len() + 1);
    if actor_prop[5] <= 0.5
        && actor_prop[7] <= 0.5
        && !worker(unit)
        && !is_static_def_cover_v5(unit.kind)
    {
        ally_combat_pts.push(actor_pos);
    }
    for &a in local_allies {
        let ap = bundle.unit_prop(a.kind);
        if ap[5] <= 0.5 && ap[7] <= 0.5 && !worker(a) && !is_static_def_cover_v5(a.kind) {
            ally_combat_pts.push(xy(a));
        }
    }
    let ally_concave = compute_circular_dispersion((ecx_w, ecy_w), &ally_combat_pts);

    // [55] enemy_surround_arc_norm of combat enemies within 10.0t around actor.
    let mut enemy_close_pts: Vec<(f64, f64)> = Vec::new();
    for &e in local_enemies {
        if distance_sq(actor_pos, xy(e)) <= 100.0 {
            let ep = bundle.unit_prop(e.kind);
            if ep[5] <= 0.5 && ep[7] <= 0.5 && !worker(e) && !is_static_def_cover_v5(e.kind) {
                enemy_close_pts.push(xy(e));
            }
        }
    }
    let enemy_surround = compute_circular_dispersion(actor_pos, &enemy_close_pts);

    // [57..58] own static-def cover (<= 9t) & enemy static-def threat (<= 10t).
    let own_sdef = is_static_def_cover_v5(unit.kind)
        || local_allies.iter().any(|&a| {
            a.progress >= 0.99
                && is_static_def_cover_v5(a.kind)
                && distance_sq(actor_pos, xy(a)) <= 81.0
        });
    let enemy_sdef = local_enemies.iter().any(|&e| {
        e.progress >= 0.99
            && is_static_def_cover_v5(e.kind)
            && distance_sq(actor_pos, xy(e)) <= 100.0
    });

    // [59..60] cloaked/burrowed enemy nearby (<= 16t) & own detector cover (<= 11t or scan <= 13t).
    let any_cloak_near = local_enemies.iter().any(|&e| is_cloaked_or_burrowed_v5(e));
    let own_det_unit = (unit.progress >= 0.99 && is_detector_kind_v5(unit.kind))
        || local_allies.iter().any(|&a| {
            a.progress >= 0.99
                && is_detector_kind_v5(a.kind)
                && distance_sq(actor_pos, xy(a)) <= 121.0
        })
        || world.allies.values().any(|a| {
            a.health > 0.0
                && !world.dead_units.contains(&a.tag)
                && !a.hallucination
                && a.progress >= 0.99
                && is_detector_kind_v5(a.kind)
                && distance_sq(actor_pos, xy(a)) <= 121.0
        });
    let own_scan_cover = world.effects.iter().any(|eff| {
        eff.id == 6
            && eff.alliance == 1
            && eff
                .positions
                .iter()
                .any(|&(sx, sy)| distance_sq(actor_pos, (f64::from(sx), f64::from(sy))) <= 169.0)
    });

    [
        actor_on_creep,
        nearest_on_creep,
        local_openness,
        on_ramp,
        ally_concave,
        enemy_surround,
        ebase_dist_norm.clamp(0.0, 1.0),
        if own_sdef { 1.0 } else { 0.0 },
        if enemy_sdef { 1.0 } else { 0.0 },
        if any_cloak_near { 1.0 } else { 0.0 },
        if own_det_unit || own_scan_cover {
            1.0
        } else {
            0.0
        },
    ]
}

fn finite_or_zero(v: f32) -> f32 {
    if v.is_finite() { v } else { 0.0 }
}

fn ability_is_legal(world: &World, unit: &Unit, meta: &AbilityMeta) -> bool {
    if !meta.actor_unit_ids.contains(&unit.kind) {
        return false;
    }
    if meta.energy_cost > 0 && unit.energy < meta.energy_cost as f32 {
        return false;
    }
    if meta.upgrade_id != 0 && !world.upgrades.contains(&meta.upgrade_id) {
        return false;
    }
    // Stim safety: do not re-stim while active or suicide below cost.
    if meta.base75689_api_id == 3675 {
        let cost = if unit.kind == 51 { 20.0 } else { 10.0 };
        if unit.health <= cost + 5.0 || unit.buffs.iter().any(|b| matches!(*b, 24 | 27)) {
            return false;
        }
    }
    // Oracle Pulsar Beam On: skip if already active.
    if meta.base75689_api_id == 2375 && beam_active(unit) {
        return false;
    }
    // Cloak On: skip if already cloaked.
    if meta.base75689_api_id == 3676 && unit.cloak != 0 {
        return false;
    }
    // Burrow Down / Burrow Up state guards.
    if meta.base75689_api_id == 3661 && unit.is_burrowed {
        return false;
    }
    if meta.base75689_api_id == 3662
        && !unit.is_burrowed
        && !matches!(unit.kind, 500 | 503 | 118 | 115 | 127 | 119 | 117 | 690)
    {
        return false;
    }
    // W10 v3 transport, mode, nuke, and utility legality guards.
    let api = meta.base75689_api_id;
    match api {
        TRANSPORT_LOAD_ABILITY => {
            if unit.cargo_space_max <= 0 || unit.cargo_space_taken >= unit.cargo_space_max {
                return false;
            }
        }
        TRANSPORT_UNLOAD_AT_ABILITY | TRANSPORT_UNLOAD_SELF_ABILITY => {
            if unit.cargo_space_taken <= 0 {
                return false;
            }
        }
        WARP_PRISM_PHASING_ABILITY => {
            if unit.kind != 81 || unit.cargo_space_taken > 0 {
                return false;
            }
        }
        WARP_PRISM_TRANSPORT_ABILITY => {
            if unit.kind != 136 {
                return false;
            }
        }
        BUNKER_SALVAGE_ABILITY => {
            if unit.kind != 24 || unit.cargo_space_taken > 0 || unit.progress < 1.0 {
                return false;
            }
        }
        TAC_NUKE_STRIKE_ABILITY => {
            // Require live engine readiness when queried, else a completed Ghost Academy.
            if unit.ready.is_none()
                && !world.allies.values().any(|b| {
                    b.kind == 26
                        && b.health > 0.0
                        && b.progress >= 1.0
                        && !world.dead_units.contains(&b.tag)
                })
            {
                return false;
            }
        }
        VIPER_CONSUME_ABILITY => {
            if unit.energy >= 150.0 {
                return false;
            }
        }
        MERGE_ARCHON_ABILITY => {
            let has_partner = world.allies.values().any(|a| {
                a.tag != unit.tag
                    && a.kind == unit.kind
                    && a.health > 0.0
                    && !a.hallucination
                    && !world.dead_units.contains(&a.tag)
                    && distance_sq(xy(unit), xy(a)) <= 100.0
            });
            if !has_partner {
                return false;
            }
        }
        _ => {}
    }
    // If SC2 available_abilities was queried for this unit, enforce exact engine readiness.
    if let Some(ready) = &unit.ready {
        let ok = ready.iter().any(|&id| {
            id == api
                || (api == 3687 && id == 1442)
                || (api == 3675 && matches!(id, 253 | 380))
                || (api == TRANSFUSE_ABILITY && id == 288)
                || (api == 3676 && matches!(id, 382 | 392))
                || (api == TRANSPORT_LOAD_ABILITY && matches!(id, 394 | 407 | 911 | 1406 | 1437))
                || (api == TRANSPORT_UNLOAD_AT_ABILITY && matches!(id, 396 | 913 | 1408))
                || (api == TRANSPORT_UNLOAD_SELF_ABILITY && matches!(id, 395 | 408 | 912 | 1407))
                || (api == STASIS_WARD_ABILITY && id == STASIS_WARD_EMIT_ABILITY)
                || (api == NEXUS_RECALL_ABILITY && id == 3686)
                || (api == THOR_AP_MODE_ABILITY
                    && unit.kind == 691
                    && id == THOR_NORMAL_MODE_ABILITY)
                || (api == 3661
                    && matches!(
                        id,
                        1360 | 1372
                            | 1374
                            | 1378
                            | 1382
                            | 1386
                            | 1390
                            | 1433
                            | 1444
                            | 1512
                            | 2014
                            | 2095
                            | 2108
                            | 2340
                    ))
                || (api == 3662
                    && matches!(
                        id,
                        1362 | 1370
                            | 1376
                            | 1380
                            | 1384
                            | 1388
                            | 1392
                            | 1435
                            | 1446
                            | 1514
                            | 2016
                            | 2097
                            | 2110
                            | 2342
                    ))
        });
        if !ok {
            return false;
        }
    }
    true
}

fn select_legal_ability<'a>(
    bundle: &'a ProCombatBundle,
    world: &World,
    unit: &Unit,
    ability_logits: &[f32],
    target_kind: &str,
) -> Option<&'a AbilityMeta> {
    bundle
        .abilities
        .iter()
        .filter(|a| a.target_kind == target_kind && ability_is_legal(world, unit, a))
        .max_by(|a, b| {
            let la = ability_logits.get(a.index).copied().unwrap_or(-1e9);
            let lb = ability_logits.get(b.index).copied().unwrap_or(-1e9);
            la.total_cmp(&lb).then(b.index.cmp(&a.index))
        })
}

fn select_legal_unit_ability<'a>(
    bundle: &'a ProCombatBundle,
    world: &World,
    unit: &Unit,
    ability_logits: &[f32],
) -> Option<&'a AbilityMeta> {
    bundle
        .abilities
        .iter()
        .filter(|a| {
            matches!(a.target_kind.as_str(), "unit_enemy" | "unit_ally")
                && ability_is_legal(world, unit, a)
        })
        .max_by(|a, b| {
            let la = ability_logits.get(a.index).copied().unwrap_or(-1e9);
            let lb = ability_logits.get(b.index).copied().unwrap_or(-1e9);
            la.total_cmp(&lb).then(b.index.cmp(&a.index))
        })
}

fn is_morphing(unit: &Unit) -> bool {
    unit.orders.first().is_some_and(|o| {
        matches!(
            o.ability,
            80 | 388
                | 390
                | 403
                | 405
                | 1448
                | 1528
                | 1530
                | 2330
                | 2332
                | 2362
                | 2364
                | 2558
                | 2560
                | 2708
                | 3661
                | 3662
                | 4119
                | 4121
                | 1360
                | 1362
                | 1370
                | 1372
                | 1374
                | 1376
                | 1378
                | 1380
                | 1382
                | 1384
                | 1386
                | 1388
                | 2095
                | 2097
                | 2108
                | 2110
                | 2334
        )
    })
}

/// True if `unit` cannot accept generic ground/air `MOVE` orders (sieged, burrowed,
/// phasing, mid-morph, egg/cocoon, or zero movement speed). Used by `pro_policy`, `squads`,
/// and `player.rs` so immobile/burrowed units never receive `NotSupported (2)` moves (#430).
pub fn is_immobile_unit(unit: &Unit, data: &UnitData) -> bool {
    unit.is_burrowed
        || is_morphing(unit)
        || matches!(
            unit.kind,
            8 | 32
                | 103
                | 115
                | 116
                | 117
                | 118
                | 119
                | 120
                | 121
                | 127
                | 128
                | 131
                | 136
                | 493
                | 500
                | 501
                | 503
                | 687
                | 690
                | 734
                | 892
                | 912
        )
        || data
            .units
            .get(&unit.kind)
            .is_some_and(|k| k.movement_speed <= 0.0)
}

fn sieged_tank_in_range(unit: &Unit, enemy: &Unit) -> bool {
    if unit.kind != 32 {
        return true;
    }
    let dist = (enemy.x - unit.x).hypot(enemy.y - unit.y);
    let edge = dist - unit.radius - enemy.radius;
    edge >= 2.25 && dist <= 13.0
}

/// Strict range envelope for immobile deployed attackers (`SiegeTankSieged (32)` and
/// `LurkerMPBurrowed (503)`) that cannot walk forward even 0.1t if a target steps away
/// during the 4-loop command pipeline (`ActionResult(209) TargetIsOutOfRange`, #774).
/// Leaves razor-edge shots (`within 0.40t` of max range) to SC2 auto-fire so DPS is
/// preserved with zero `23/209` rejects.
fn immobile_attack_in_range(unit: &Unit, kind: &crate::world::UnitType, enemy: &Unit) -> bool {
    if !sieged_tank_in_range(unit, enemy) {
        return false;
    }
    if unit.kind == 503 {
        let range = weapon_range(kind, enemy);
        if range <= 0.0 {
            return false;
        }
        let dist = (enemy.x - unit.x).hypot(enemy.y - unit.y);
        return dist <= range + unit.radius + enemy.radius - 0.40;
    }
    true
}

/// Guard transport `UNLOADALLAT` (`396` / `913` / `1408`) and `UNLOADALL` (`3664`) landing points
/// against unpathable tiles, cliff edges, buildings, mineral patches, geysers, rocks, and Force
/// Fields (`ActionResult(68) CantUnloadUnitsThere`, #679).
fn transport_unload_site_clear(world: &World, data: &UnitData, map: &MapInfo, pt: Point) -> bool {
    let x = pt.0 as f32;
    let y = pt.1 as f32;
    for (dx, dy) in [
        (0.0_f32, 0.0_f32),
        (0.85, 0.0),
        (-0.85, 0.0),
        (0.0, 0.85),
        (0.0, -0.85),
    ] {
        if !map.pathable(x + dx, y + dy) {
            return false;
        }
    }
    for (is_neutral, u) in world
        .allies
        .values()
        .map(|u| (false, u))
        .chain(world.enemies.values().map(|u| (false, u)))
        .chain(world.neutral.values().map(|u| (true, u)))
    {
        if u.flying || world.dead_units.contains(&u.tag) {
            continue;
        }
        if matches!(u.kind, 47 | 87 | 137 | 138) {
            continue;
        }
        let is_obstacle =
            is_neutral || u.kind == 135 || data.units.get(&u.kind).is_some_and(|k| k.structure);
        if !is_obstacle {
            continue;
        }
        let min_sep = u.radius.max(0.75) + 0.65;
        if (u.x - x).hypot(u.y - y) < min_sep {
            return false;
        }
    }
    true
}

fn sieged_tank_friendly_splash_unsafe(
    world: &World,
    data: &UnitData,
    unit: &Unit,
    enemy: &Unit,
    local_allies: &[&Unit],
    local_enemies: &[&Unit],
) -> bool {
    if unit.kind != 32 || enemy.flying {
        return false;
    }
    let unit_val = |kind: u32| -> f32 {
        data.units.get(&kind).map_or(50.0, |k| {
            (k.mineral_cost.saturating_add(k.vespene_cost)).max(25) as f32
        })
    };
    let splash_r = 1.25_f32;
    let ep = (enemy.x, enemy.y);
    let mut ally_val = 0.0_f32;
    for &a in local_allies {
        if a.flying || a.health <= 0.0 || a.hallucination || world.dead_units.contains(&a.tag) {
            continue;
        }
        let d = (a.x - ep.0).hypot(a.y - ep.1);
        if d <= splash_r + a.radius + enemy.radius {
            ally_val += unit_val(a.kind);
        }
    }
    if ally_val <= 0.0 {
        return false;
    }
    let mut enemy_val = 0.0_f32;
    for &e in local_enemies {
        if e.flying || e.health <= 0.0 || e.hallucination || world.dead_units.contains(&e.tag) {
            continue;
        }
        let d = (e.x - ep.0).hypot(e.y - ep.1);
        if d <= splash_r + e.radius + enemy.radius {
            enemy_val += unit_val(e.kind);
        }
    }
    ally_val > enemy_val
}

fn hl_gauss_expected(logits: &[f32], v_min: f32, dz: f32) -> f32 {
    let max_l = logits.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    let mut sum_exp = 0.0_f32;
    let mut weighted = 0.0_f32;
    for (i, &l) in logits.iter().enumerate() {
        let e = (l - max_l).exp();
        sum_exp += e;
        let z = v_min + (i as f32 + 0.5) * dz;
        weighted += e * z;
    }
    if sum_exp > 0.0 && sum_exp.is_finite() {
        weighted / sum_exp
    } else {
        0.0
    }
}

/// Apply IQL + HL-Gauss Q-reranking to active combat action logits (`1..=10` when `active_only`).
/// Leaves `NoOp (0)` and all three Cast classes (`11, 12, 13`) untouched when `active_only == true`,
/// gates by `pi_pro(a|s) >= min_pro_prob` to block OOD critic hallucinations, and is an exact no-op
/// when `beta <= 0.0`.
pub fn apply_q_rerank(
    logits: &mut [f32; NUM_ACTIONS],
    q_values: &[f32; NUM_ACTIONS],
    v_value: Option<f32>,
    beta: f32,
    cfg: &QRerankConfig,
) {
    if !beta.is_finite() || beta <= 0.0 {
        return;
    }
    let (lo, hi) = if cfg.active_only {
        (1usize, 11usize)
    } else {
        (0usize, NUM_ACTIONS)
    };
    let mut max_l = f32::NEG_INFINITY;
    for &l in &logits[lo..hi] {
        if l > -1e8 {
            max_l = max_l.max(l);
        }
    }
    if !max_l.is_finite() {
        return;
    }
    let mut pi = [0.0_f32; NUM_ACTIONS];
    let mut sum_exp = 0.0_f32;
    for a in lo..hi {
        if logits[a] > -1e8 {
            let e = (logits[a] - max_l).exp();
            pi[a] = e;
            sum_exp += e;
        }
    }
    if sum_exp <= 0.0 || !sum_exp.is_finite() {
        return;
    }
    for v in &mut pi[lo..hi] {
        *v /= sum_exp;
    }
    let v_base = v_value.unwrap_or_else(|| {
        (lo..hi)
            .filter(|&a| logits[a] > -1e8)
            .map(|a| pi[a] * q_values[a])
            .sum::<f32>()
    });
    let clip = cfg.q_clip.max(0.0);
    for a in lo..hi {
        if logits[a] > -1e8 && pi[a] >= cfg.min_pro_prob && q_values[a].is_finite() {
            let adv = (q_values[a] - v_base).clamp(-clip, clip);
            logits[a] += beta * adv;
        }
    }
}

fn is_immobile_deployed(unit: &Unit, kind: &crate::world::UnitType) -> bool {
    kind.movement_speed <= 0.0
        || unit.is_burrowed
        || matches!(
            unit.kind,
            8 | 32
                | 103
                | 115
                | 116
                | 117
                | 118
                | 119
                | 120
                | 121
                | 127
                | 128
                | 131
                | 136
                | 493
                | 500
                | 501
                | 503
                | 687
                | 690
                | 734
                | 892
                | 912
        )
}

/// True if `unit` has an active cross-map `ATTACK`/`MOVE` point order targeting > 20 tiles
/// from both the unit and its nearest local enemy (e.g. an Operations route from before
/// local contact). Such orders must be broken immediately upon entering an active front.
fn has_distant_route_order(unit: &Unit, nearest_enemy: &Unit) -> bool {
    let pos = xy(unit);
    let epos = xy(nearest_enemy);
    let r2 = DISTANT_ROUTE_RADIUS * DISTANT_ROUTE_RADIUS;
    unit.orders.iter().any(|o| {
        matches!(o.ability, ATTACK | 3674 | MOVE | 3794)
            && o.point_xy().is_some_and(|(px, py)| {
                let pt = (f64::from(px), f64::from(py));
                distance_sq(pt, pos) > r2 && distance_sq(pt, epos) > r2
            })
    })
}

fn is_zero_weapon_caster(unit: &Unit, kind: &crate::world::UnitType) -> bool {
    (kind.ground_range <= 0.0 && kind.air_range <= 0.0 && !matches!(unit.kind, 9 | 79 | 495))
        || (unit.kind == 495 && !beam_active(unit))
}

fn correlated_sample_key(
    front_id: u64,
    unit: &Unit,
    kind: &crate::world::UnitType,
    has_legal_cast: bool,
) -> u64 {
    let max_vitals = (unit.health_max + unit.shield_max).max(1.0);
    let hp_frac = (unit.health + unit.shield) / max_vitals;
    let role_bucket: u64 = if hp_frac < 0.45 {
        0 // wounded sub-squad
    } else if has_legal_cast {
        1 // caster hotkey group
    } else if unit.flying {
        4 // air squad
    } else if kind.ground_range <= 1.5 {
        2 // melee squad
    } else {
        3 // ranged ground squad
    };
    front_id
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(role_bucket)
}

fn unit_direction_vec(from: Point, to: Point) -> Option<(f64, f64)> {
    let dx = to.0 - from.0;
    let dy = to.1 - from.1;
    let len = dx.hypot(dy);
    (len > 1e-4).then(|| (dx / len, dy / len))
}

fn has_equivalent_active_order(unit: &Unit, ability: u32, target: Target) -> bool {
    let pos = xy(unit);
    let tol_sq = DEDUP_POINT_TOLERANCE * DEDUP_POINT_TOLERANCE;
    let distant_sq = DISTANT_ROUTE_RADIUS * DISTANT_ROUTE_RADIUS;
    match (ability, target) {
        (ATTACK, Target::Point { x, y }) => {
            let new_pt = (f64::from(x), f64::from(y));
            let new_dx = new_pt.0 - pos.0;
            let new_dy = new_pt.1 - pos.1;
            let new_len = new_dx.hypot(new_dy);
            unit.orders.iter().any(|o| {
                if !matches!(o.ability, ATTACK | 3674) {
                    return false;
                }
                let Some((px, py)) = o.point_xy() else {
                    return false;
                };
                let old_pt = (f64::from(px), f64::from(py));
                if distance_sq(old_pt, new_pt) <= tol_sq {
                    return true;
                }
                // Never treat a distant cross-map route (>20t away) as equivalent to a local order.
                if distance_sq(old_pt, pos) > distant_sq && distance_sq(old_pt, new_pt) > distant_sq
                {
                    return false;
                }
                let old_dx = old_pt.0 - pos.0;
                let old_dy = old_pt.1 - pos.1;
                let old_len = old_dx.hypot(old_dy);
                if old_len >= 2.0 && new_len >= 2.0 {
                    let cos = (old_dx * new_dx + old_dy * new_dy) / (old_len * new_len);
                    return cos >= DEDUP_COS_THRESHOLD;
                }
                false
            })
        }
        (MOVE, Target::Point { x, y }) => {
            let new_pt = (f64::from(x), f64::from(y));
            let new_dx = new_pt.0 - pos.0;
            let new_dy = new_pt.1 - pos.1;
            let new_len = new_dx.hypot(new_dy);
            unit.orders.iter().any(|o| {
                if !matches!(o.ability, MOVE | 3794) {
                    return false;
                }
                let Some((px, py)) = o.point_xy() else {
                    return false;
                };
                let old_pt = (f64::from(px), f64::from(py));
                if distance_sq(old_pt, new_pt) <= tol_sq {
                    return true;
                }
                if distance_sq(old_pt, pos) > distant_sq && distance_sq(old_pt, new_pt) > distant_sq
                {
                    return false;
                }
                let old_dx = old_pt.0 - pos.0;
                let old_dy = old_pt.1 - pos.1;
                let old_len = old_dx.hypot(old_dy);
                if old_len >= 1.5 && new_len >= 1.5 {
                    let cos = (old_dx * new_dx + old_dy * new_dy) / (old_len * new_len);
                    return cos >= DEDUP_COS_THRESHOLD;
                }
                false
            })
        }
        (ATTACK, Target::Unit(tgt)) => unit
            .orders
            .iter()
            .any(|o| matches!(o.ability, ATTACK | 3674) && o.targets_unit(tgt)),
        _ => false,
    }
}

fn specific_stim_ability(unit_kind: u32) -> u32 {
    if unit_kind == 51 {
        STIM_MARAUDER_ABILITY
    } else {
        STIM_MARINE_ABILITY
    }
}

fn specific_burrow_down_ability(unit_kind: u32) -> u32 {
    match unit_kind {
        9 => 1374,   // Baneling
        104 => 1378, // Drone
        107 => 1382, // Hydralisk
        110 => 1386, // Roach
        105 => 1390, // Zergling
        126 => 1433, // Queen
        111 => 1444, // Infestor
        109 => 1512, // Ultralisk
        494 => 2014, // SwarmHost
        498 => 2095, // WidowMine
        502 => 2108, // Lurker
        688 => 2340, // Ravager
        _ => 3661,
    }
}

fn specific_burrow_up_ability(unit_kind: u32) -> u32 {
    match unit_kind {
        115 => 1376, // BanelingBurrowed
        116 => 1380, // DroneBurrowed
        117 => 1384, // HydraliskBurrowed
        118 => 1388, // RoachBurrowed
        119 => 1392, // ZerglingBurrowed
        125 => 1435, // QueenBurrowed
        127 => 1446, // InfestorBurrowed
        131 => 1514, // UltraliskBurrowed
        493 => 2016, // SwarmHostBurrowed
        500 => 2097, // WidowMineBurrowed
        503 => 2110, // LurkerBurrowed
        690 => 2342, // RavagerBurrowed
        _ => 3662,
    }
}

fn point_in_hazards(point: Point, unit_radius: f32, hazards: &[Hazard]) -> bool {
    hazards
        .iter()
        .any(|h| distance_sq(point, h.point) < (h.radius + f64::from(unit_radius)).powi(2))
}

fn already_exiting_hazard(unit: &Unit, hazards: &[Hazard]) -> bool {
    unit.orders.first().is_some_and(|o| {
        matches!(o.ability, MOVE | 3794)
            && o.point_xy().is_some_and(|(px, py)| {
                !point_in_hazards((f64::from(px), f64::from(py)), unit.radius, hazards)
            })
    })
}

fn hazard_escape_vector(unit: &Unit, nearest_enemy: &Unit, hazards: &[Hazard]) -> (f64, f64) {
    let pos = xy(unit);
    hazards
        .iter()
        .filter(|h| distance_sq(pos, h.point) < (h.radius + f64::from(unit.radius)).powi(2))
        .min_by(|a, b| distance_sq(pos, a.point).total_cmp(&distance_sq(pos, b.point)))
        .map_or_else(
            || (direction(xy(nearest_enemy), pos), 2.5),
            |h| {
                let dir = if distance_sq(pos, h.point) > 1e-4 {
                    direction(h.point, pos)
                } else {
                    direction(xy(nearest_enemy), pos)
                };
                let dist = (h.radius + f64::from(unit.radius) + 1.2).clamp(
                    2.2,
                    (h.radius + f64::from(unit.radius) + 1.5).clamp(3.5, 11.5),
                );
                (dir, dist)
            },
        )
}

fn is_combat_spell_ability(ability: u32) -> bool {
    !matches!(
        ability,
        0 | ATTACK
            | 3674
            | MOVE
            | 3794
            | HOLD_ABILITY
            | HOLD_HOLD_ABILITY
            | STOP_ABILITY
            | GATHER_ABILITY
            | 1
            | 17
            | 295
            | 298
            | 386
            | 1183
            | 1184
    )
}

fn is_targeted_combat_spell(ability: u32) -> bool {
    matches!(
        ability,
        32 | 74
            | 140
            | 173
            | 249
            | 401
            | 1036
            | 1442
            | 1526
            | 1622
            | 1628
            | 1664
            | 1764
            | 2063
            | 2067
            | 2073
            | 2146
            | 2324
            | 2338
            | 2346
            | 2350
            | 2358
            | 2503
            | 2505
            | 2542
            | 2544
            | 2558
            | 2588
            | 2700
            | 2704
            | 2714
            | 3668
            | 3669
            | 3687
            | 3747
            | 3753
            | 3757
            | 4107
    )
}

fn has_active_cast_order(bundle: &ProCombatBundle, unit: &Unit) -> bool {
    unit.orders.first().is_some_and(|o| {
        is_targeted_combat_spell(o.ability)
            || bundle
                .abilities
                .iter()
                .any(|a| a.target_kind != "self" && a.base75689_api_id == o.ability)
    })
}

fn current_direct_target_dead(world: &World, unit: &Unit) -> bool {
    unit.orders.first().is_some_and(|o| {
        matches!(o.ability, ATTACK | 3674)
            && o.target_tag().is_some_and(|target_tag| {
                world
                    .enemies
                    .get(&target_tag)
                    .is_none_or(|e| e.health <= 0.0 || world.dead_units.contains(&target_tag))
            })
    })
}

fn is_routine_phase_tick(tick: u32, cadence: Cadence) -> bool {
    let q = cadence.phase_loops.max(4);
    tick % q < 4
}

fn escape_cooldown_blocks(world: &World, unit: &Unit, track: Option<&UnitTrack>) -> bool {
    if unit.orders.is_empty() {
        return false;
    }
    track
        .and_then(|t| t.last_escape_tick)
        .is_some_and(|lt| world.tick.saturating_sub(lt) < ESCAPE_COOLDOWN_LOOPS)
}

fn cast_cooldown_blocks(world: &World, track: Option<&UnitTrack>) -> bool {
    track
        .and_then(|t| t.last_cast_tick)
        .is_some_and(|lt| world.tick.saturating_sub(lt) < CAST_COOLDOWN_LOOPS)
}

fn routine_cooldown_blocks(
    world: &World,
    unit: &Unit,
    track: Option<&UnitTrack>,
    ability: u32,
    bypass: bool,
    cadence: Cadence,
) -> bool {
    if bypass || !matches!(ability, ATTACK | MOVE) {
        return false;
    }
    if unit.orders.is_empty() {
        if ability == MOVE
            && let Some(last_tick) = track.and_then(|t| t.last_routine_tick)
            && world.tick.saturating_sub(last_tick) < ESCAPE_COOLDOWN_LOOPS
        {
            return true;
        }
        return false;
    }
    if !is_routine_phase_tick(world.tick, cadence) {
        return true;
    }
    let Some(t) = track else {
        return false;
    };
    let Some((last_tick, last_ab)) = t.last_routine_tick.zip(t.last_routine_ability) else {
        return false;
    };
    let dt = world.tick.saturating_sub(last_tick);
    if last_ab == ability {
        dt < cadence.same_ability_cooldown
    } else {
        dt < cadence.switch_cooldown
    }
}

fn steer_disruptor_nova(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    nova: &Unit,
    visible_enemies: &[&Unit],
) -> Option<UnitDecision> {
    let start = xy(nova);
    let r18_sq = 324.0_f64;
    let ground_enemies: Vec<&Unit> = visible_enemies
        .iter()
        .copied()
        .filter(|e| {
            !e.flying
                && !e.lifted()
                && !is_passive_non_threat(e)
                && data.units.get(&e.kind).is_some_and(|k| !k.structure)
                && distance_sq(start, xy(e)) <= r18_sq
        })
        .collect();
    if ground_enemies.is_empty() {
        return None;
    }
    let ground_allies: Vec<&Unit> = world
        .allies
        .values()
        .filter(|a| {
            a.tag != nova.tag
                && a.health > 0.0
                && !a.flying
                && !a.lifted()
                && !a.hallucination
                && !world.dead_units.contains(&a.tag)
                && data.units.get(&a.kind).is_some_and(|k| !k.structure)
                && distance_sq(start, xy(a)) <= r18_sq
        })
        .collect();

    let mut candidates: Vec<Point> = Vec::with_capacity(ground_enemies.len() * 2);
    for &e in &ground_enemies {
        candidates.push(xy(e));
    }
    for i in 0..ground_enemies.len() {
        let pi = xy(ground_enemies[i]);
        for &ej in &ground_enemies[(i + 1)..] {
            let pj = xy(ej);
            if distance_sq(pi, pj) <= 9.0 {
                candidates.push(((pi.0 + pj.0) * 0.5, (pi.1 + pj.1) * 0.5));
            }
        }
    }

    let blast_r = 1.5_f64;
    let ff_r = 1.8_f64;
    let mut best: Option<(Point, f64)> = None;
    for pt in candidates {
        let mut enemy_val = 0.0_f64;
        for &e in &ground_enemies {
            if distance_sq(pt, xy(e)) <= (blast_r + f64::from(e.radius)).powi(2) {
                let v = f64::from((e.health_max + e.shield_max).max(40.0));
                enemy_val += v;
            }
        }
        if enemy_val <= 0.0 {
            continue;
        }
        let mut ally_penalty = 0.0_f64;
        for &a in &ground_allies {
            if distance_sq(pt, xy(a)) <= (ff_r + f64::from(a.radius)).powi(2) {
                let v = f64::from((a.health_max + a.shield_max).max(40.0));
                ally_penalty += 2.5 * v;
            }
        }
        let dist = distance_sq(start, pt).sqrt();
        let score = (enemy_val - ally_penalty) / (1.0 + 0.15 * dist);
        if score > 0.0 && best.is_none_or(|(_, bs)| score > bs) {
            best = Some((pt, score));
        }
    }
    let (dest, _) = best?;
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let tx = dest.0.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
    let ty = dest.1.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
    let target = Target::Point {
        x: tx as f32,
        y: ty as f32,
    };
    if has_equivalent_active_order(nova, MOVE, target) {
        return None;
    }
    Some(UnitDecision {
        tag: nova.tag,
        kind: nova.kind,
        ability: MOVE,
        target,
        intent: Intent::Escape,
        move_dir: unit_direction_vec(start, (tx, ty)),
    })
}

/// Front-level coordinated non-overkilling focus-fire volley planner reusing `split_fire`.
/// Operates strictly over ready mobile shooters on the front that are already attacking
/// (or chose Attack this tick), assigning exact `lethal_prefix` shooter subsets to killable
/// or critically weakened armed enemies so multiple units focus cleanly without overkill.
fn coordinate_focus_volleys(
    world: &World,
    data: &UnitData,
    sorted_tags: &[u64],
    visible_enemies: &[&Unit],
    hazards: &[Hazard],
    tracks: &HashMap<u64, UnitTrack>,
    decisions: &mut Vec<UnitDecision>,
) {
    let mut dec_idx_by_tag: HashMap<u64, usize> = HashMap::new();
    let mut blocked_tags: BTreeSet<u64> = BTreeSet::new();
    for (idx, d) in decisions.iter().enumerate() {
        dec_idx_by_tag.insert(d.tag, idx);
        if d.ability != ATTACK || d.intent == Intent::Escape {
            blocked_tags.insert(d.tag);
        }
    }

    let mut ready_pool: Vec<&Unit> = Vec::new();
    for &tag in sorted_tags {
        if blocked_tags.contains(&tag) {
            continue;
        }
        let Some(u) = world.allies.get(&tag) else {
            continue;
        };
        let Some(k) = data.units.get(&u.kind) else {
            continue;
        };
        if u.health <= 0.0
            || u.hallucination
            || u.lifted()
            || k.structure
            || u.cooldown > 0.5
            || is_immobile_deployed(u, k)
            || is_zero_weapon_caster(u, k)
        {
            continue;
        }
        let emitting_attack = dec_idx_by_tag.contains_key(&tag);
        let currently_attacking = u
            .orders
            .first()
            .is_some_and(|o| matches!(o.ability, ATTACK | 3674));
        if emitting_attack || currently_attacking {
            ready_pool.push(u);
        }
    }
    if ready_pool.is_empty() {
        return;
    }

    let armed_enemies: Vec<&Unit> = visible_enemies
        .iter()
        .copied()
        .filter(|e| {
            targetable(e)
                && !is_unarmed_structure(e, data)
                && !is_passive_non_threat(e)
                && data.units.get(&e.kind).is_some_and(|ek| {
                    !ek.structure && (ek.ground_range > 0.0 || ek.air_range > 0.0)
                })
        })
        .collect();
    if armed_enemies.is_empty() {
        return;
    }

    let mut available: Vec<&Unit> = ready_pool;
    let mut assigned_enemies: BTreeSet<u64> = BTreeSet::new();
    for _round in 0..3 {
        if available.is_empty() {
            break;
        }
        let mut best: Option<(&Unit, bool, f32, f32, Vec<&Unit>)> = None;
        for &enemy in &armed_enemies {
            if assigned_enemies.contains(&enemy.tag) {
                continue;
            }
            let in_range: Vec<&Unit> = available
                .iter()
                .copied()
                .filter(|u| {
                    data.units.get(&u.kind).is_some_and(|k| {
                        in_reach(u, k, enemy) && immobile_attack_in_range(u, k, enemy)
                    }) && super::split_fire::volley(data, enemy, &[u]).is_some()
                })
                .collect();
            if in_range.len() < 2 {
                continue;
            }
            let Some(v) = super::split_fire::volley(data, enemy, &in_range) else {
                continue;
            };
            let lethal = v.lethal.is_some();
            let e_max = (enemy.health_max + enemy.shield_max).max(1.0);
            let e_hp = enemy.health + enemy.shield;
            let e_frac = e_hp / e_max;
            let qualifies = lethal || (e_frac <= 0.60 && v.remaining_fraction <= 0.35);
            if !qualifies {
                continue;
            }
            let better = match &best {
                None => true,
                Some((be, b_lethal, b_rem, b_hp, _)) => {
                    lethal
                        .cmp(b_lethal)
                        .then_with(|| b_rem.total_cmp(&v.remaining_fraction))
                        .then_with(|| b_hp.total_cmp(&e_hp))
                        .then_with(|| be.tag.cmp(&enemy.tag))
                        == std::cmp::Ordering::Greater
                }
            };
            if better {
                best = Some((enemy, lethal, v.remaining_fraction, e_hp, in_range));
            }
        }
        let Some((enemy, _lethal, _, _, mut chosen_shooters)) = best else {
            break;
        };
        assigned_enemies.insert(enemy.tag);
        super::split_fire::limit_volley(data, enemy, &mut chosen_shooters, hazards, |u| {
            let Some(k) = data.units.get(&u.kind) else {
                return false;
            };
            armed_enemies
                .iter()
                .any(|e| e.tag != enemy.tag && in_reach(u, k, e))
        });
        let e_max = (enemy.health_max + enemy.shield_max).max(1.0);
        let e_frac = (enemy.health + enemy.shield) / e_max;
        if chosen_shooters.len() < 2 && e_frac > 0.35 {
            continue;
        }

        let mut used_tags: BTreeSet<u64> = BTreeSet::new();
        for shooter in chosen_shooters {
            used_tags.insert(shooter.tag);
            if already_attacking(world, &[shooter.tag], enemy.tag) {
                continue;
            }
            let emitting_this_tick = dec_idx_by_tag.contains_key(&shooter.tag);
            let recent_order = tracks
                .get(&shooter.tag)
                .and_then(|t| t.last_routine_tick)
                .is_some_and(|lt| world.tick.saturating_sub(lt) < VOLLEY_COOLDOWN_LOOPS);
            if !emitting_this_tick && recent_order {
                continue;
            }
            let new_dec = UnitDecision {
                tag: shooter.tag,
                kind: shooter.kind,
                ability: ATTACK,
                target: Target::Unit(enemy.tag),
                intent: Intent::ReadyShot,
                move_dir: None,
            };
            if let Some(&idx) = dec_idx_by_tag.get(&shooter.tag) {
                decisions[idx] = new_dec;
            } else {
                dec_idx_by_tag.insert(shooter.tag, decisions.len());
                decisions.push(new_dec);
            }
        }
        available.retain(|u| !used_tags.contains(&u.tag));
    }
}

#[allow(clippy::too_many_arguments)]
fn choose_defensive_blink_point(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    kind: &crate::world::UnitType,
    local_enemies: &[&Unit],
    local_allies: &[&Unit],
    hazards: &[Hazard],
    defending_mineral_line: bool,
    hp_frac: f32,
    in_hazard: bool,
) -> Option<Point> {
    let start = xy(unit);
    let nearest = local_enemies[0];
    let start_dist_nearest = distance_sq(start, xy(nearest)).sqrt();
    let nearest_reach = data.units.get(&nearest.kind).map_or(6.0_f64, |nk| {
        f64::from(if unit.flying {
            nk.air_range
        } else {
            nk.ground_range
        }) + f64::from(nearest.radius + unit.radius)
    });
    let max_tier2_dist = (nearest_reach + 3.5).max(9.5);
    let unit_ehp = unit.health + unit.shield;
    let my_ground_range = kind.ground_range;
    let threats: Vec<(&Unit, &crate::world::UnitType)> = local_enemies
        .iter()
        .copied()
        .filter_map(|e| {
            let ek = data.units.get(&e.kind)?;
            (!ek.structure && (ek.ground_range > 0.0 || ek.air_range > 0.0)).then_some((e, ek))
        })
        .collect();
    let covering_allies: Vec<(&Unit, &crate::world::UnitType)> = local_allies
        .iter()
        .copied()
        .filter_map(|a| {
            if a.tag == unit.tag
                || a.health <= 0.0
                || worker(a)
                || (a.health + a.shield) <= unit_ehp
                || overlapping(a, hazards)
            {
                return None;
            }
            let ak = data.units.get(&a.kind)?;
            (!ak.structure).then_some((a, ak))
        })
        .collect();
    let covered_targets: Vec<&Unit> = threats
        .iter()
        .map(|&(e, _)| e)
        .filter(|e| targetable(e) && covering_allies.iter().any(|&(a, ak)| in_reach(a, ak, e)))
        .collect();

    let mut landing = unit.clone();
    let mut tier1: Option<(Point, f64)> = None; // Cover-retaining back-row tile (in reach, untouchable or behind covering ally)
    let mut tier2: Option<(Point, f64)> = None; // Out of all enemy reach without overshooting
    let mut tier3: Option<(Point, f64)> = None; // Emergency fallback (critical HP / hazard only)
    let mut probe = |pt: Point, stride: f64| {
        if !map.pathable(pt.0 as f32, pt.1 as f32)
            || matches!(world.visibility(pt.0 as f32, pt.1 as f32), Some(0 | 1))
            || !clear_footprint(world, data, pt)
            || point_in_hazards(pt, unit.radius, hazards)
        {
            return;
        }
        let dist_nearest = distance_sq(pt, xy(nearest)).sqrt();
        if !in_hazard && dist_nearest <= start_dist_nearest + 0.75 {
            return;
        }
        if defending_mineral_line
            && (stride > 4.0
                || local_allies
                    .iter()
                    .any(|a| worker(a) && distance_sq(pt, xy(a)) <= 36.0))
        {
            return;
        }
        landing.x = pt.0 as f32;
        landing.y = pt.1 as f32;
        let exposing_threats: Vec<(&Unit, &crate::world::UnitType)> = threats
            .iter()
            .copied()
            .filter(|&(e, ek)| in_reach(e, ek, &landing))
            .collect();
        let still_exposed = !exposing_threats.is_empty();
        let can_shoot_covered = !covered_targets.is_empty()
            && covered_targets.iter().any(|&e| in_reach(&landing, kind, e));
        // Equal-range cover-retaining Blink (e.g. PvP Stalker vs Stalker): landing strictly
        // behind a healthier frontline ally breaks target lock so enemies auto-retarget the
        // closer healthy ally while our wounded Stalker keeps shooting from the back row.
        let behind_covering_ally = hp_frac > 0.20
            && !in_hazard
            && can_shoot_covered
            && exposing_threats.iter().all(|&(e, ek)| {
                ek.ground_range >= my_ground_range - 0.1
                    && covering_allies.iter().any(|&(a, _)| {
                        distance_sq(xy(a), xy(e)).sqrt() + 1.0 < distance_sq(pt, xy(e)).sqrt()
                    })
            });
        if !still_exposed && can_shoot_covered {
            let score = 20.0 - stride;
            if tier1.is_none_or(|(_, s)| score > s) {
                tier1 = Some((pt, score));
            }
        } else if behind_covering_ally {
            let score = 10.0 - stride;
            if tier1.is_none_or(|(_, s)| score > s) {
                tier1 = Some((pt, score));
            }
        } else if !still_exposed && dist_nearest <= max_tier2_dist {
            let ideal = (nearest_reach + 1.5).max(6.5);
            let score = 10.0 - (dist_nearest - ideal).abs() - 0.25 * stride;
            if tier2.is_none_or(|(_, s)| score > s) {
                tier2 = Some((pt, score));
            }
        } else if hp_frac <= 0.25 || in_hazard {
            let score = dist_nearest;
            if tier3.is_none_or(|(_, s)| score > s) {
                tier3 = Some((pt, score));
            }
        }
    };

    for stride in [2.5_f64, BLINK_RESCUE_STRIDE, 4.5, 5.5] {
        for idx in 0..16 {
            let pt = step(start, f64::from(idx) * FRAC_PI_8, stride);
            probe(pt, stride);
        }
    }
    tier1.or(tier2).or(tier3).map(|(pt, _)| pt)
}

fn steer_adept_shade(
    world: &World,
    map: &MapInfo,
    shade: &Unit,
    visible_enemies: &[&Unit],
    enemy_base_pos: Option<(f32, f32)>,
) -> Option<UnitDecision> {
    let pos = xy(shade);
    let r2_workers = 28.0_f64.powi(2);
    let workers: Vec<&Unit> = visible_enemies
        .iter()
        .copied()
        .filter(|e| worker(e) && !e.flying && distance_sq(pos, xy(e)) <= r2_workers)
        .collect();

    let dest = if !workers.is_empty() {
        let count = workers.len() as f64;
        let (sx, sy) = workers.iter().fold((0.0_f64, 0.0_f64), |(ax, ay), e| {
            (ax + f64::from(e.x), ay + f64::from(e.y))
        });
        (sx / count, sy / count)
    } else if let Some(hall) = visible_enemies
        .iter()
        .copied()
        .filter(|e| town_hall(e, world))
        .min_by(|a, b| super::by_distance(pos, a, b))
    {
        xy(hall)
    } else if let Some(backline) = visible_enemies
        .iter()
        .copied()
        .filter(|e| !e.flying && distance_sq(pos, xy(e)) <= 24.0_f64.powi(2))
        .max_by(|a, b| super::by_distance(pos, a, b))
    {
        xy(backline)
    } else if let Some((bx, by)) = enemy_base_pos {
        (f64::from(bx), f64::from(by))
    } else {
        return None;
    };

    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let tx = dest.0.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
    let ty = dest.1.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
    let target = Target::Point {
        x: tx as f32,
        y: ty as f32,
    };
    if has_equivalent_active_order(shade, MOVE, target) {
        return None;
    }
    Some(UnitDecision {
        tag: shade.tag,
        kind: shade.kind,
        ability: MOVE,
        target,
        intent: Intent::Routine,
        move_dir: unit_direction_vec(pos, (tx, ty)),
    })
}

struct FrontContext<'a> {
    ranged_center: Option<Point>,
    frontline_center: Option<Point>,
    front_axis: (f64, f64),
    enemy_aa_threats: Vec<(&'a Unit, f64)>,
    reserved_aoe_points: Vec<Point>,
    planned_incoming_dmg: HashMap<u64, f32>,
}

fn nearest_static_aa_threat<'a, 'b>(
    pos: Point,
    threats: &'b [(&'a Unit, f64)],
    margin: f64,
) -> Option<&'b (&'a Unit, f64)> {
    threats
        .iter()
        .filter(|&&(aa, r)| {
            matches!(aa.kind, 23 | 66 | 99)
                && aa.progress >= 1.0
                && !aa.lifted()
                && distance_sq(pos, xy(aa)) < (r + margin).powi(2)
        })
        .min_by(|a, b| distance_sq(pos, xy(a.0)).total_cmp(&distance_sq(pos, xy(b.0))))
}

fn build_front_context<'a>(
    world: &World,
    data: &UnitData,
    sorted_tags: &[u64],
    visible_enemies: &[&'a Unit],
) -> FrontContext<'a> {
    let (mut rx, mut ry, mut rn) = (0.0_f64, 0.0_f64, 0usize);
    let (mut fx, mut fy, mut fn_cnt) = (0.0_f64, 0.0_f64, 0usize);
    let (mut ax, mut ay, mut an) = (0.0_f64, 0.0_f64, 0usize);
    for &tag in sorted_tags {
        let Some(u) = world.allies.get(&tag) else {
            continue;
        };
        if u.health <= 0.0 || u.hallucination || u.lifted() || worker(u) {
            continue;
        }
        ax += f64::from(u.x);
        ay += f64::from(u.y);
        an += 1;
        if let Some(k) = data.units.get(&u.kind) {
            if k.structure {
                continue;
            }
            let reach = k.ground_range.max(k.air_range);
            if reach > 4.5 {
                rx += f64::from(u.x);
                ry += f64::from(u.y);
                rn += 1;
            } else if reach > 0.0 {
                fx += f64::from(u.x);
                fy += f64::from(u.y);
                fn_cnt += 1;
            }
        }
    }
    let ally_center = if an > 0 {
        (ax / an as f64, ay / an as f64)
    } else {
        (0.0, 0.0)
    };
    let ranged_center = (rn > 0).then(|| (rx / rn as f64, ry / rn as f64));
    let frontline_center = (fn_cnt > 0).then(|| (fx / fn_cnt as f64, fy / fn_cnt as f64));

    let r24_sq = 576.0_f64;
    let (mut ex, mut ey, mut en) = (0.0_f64, 0.0_f64, 0usize);
    let mut enemy_aa_threats = Vec::new();
    for &e in visible_enemies {
        if an > 0 && distance_sq(ally_center, xy(e)) > r24_sq {
            continue;
        }
        if !is_unarmed_structure(e, data) && !is_passive_non_threat(e) {
            ex += f64::from(e.x);
            ey += f64::from(e.y);
            en += 1;
        }
        if let Some(ek) = data.units.get(&e.kind)
            && ek.air_range > 0.0
        {
            enemy_aa_threats.push((e, f64::from(ek.air_range + e.radius)));
        }
    }
    let front_axis = if an > 0 && en > 0 {
        let ec = (ex / en as f64, ey / en as f64);
        local_frame(ally_center, ec)
    } else {
        (1.0, 0.0)
    };
    FrontContext {
        ranged_center,
        frontline_center,
        front_axis,
        enemy_aa_threats,
        reserved_aoe_points: Vec::new(),
        planned_incoming_dmg: HashMap::new(),
    }
}

fn softmax_nonspell_11(action_logits: &[f32; NUM_ACTIONS]) -> [f32; 11] {
    let mut probs = [0.0_f32; 11];
    let mut max_l = f32::NEG_INFINITY;
    for &l in &action_logits[0..11] {
        if l.is_finite() && l > -1e8 && l > max_l {
            max_l = l;
        }
    }
    if !max_l.is_finite() {
        return probs;
    }
    let mut sum = 0.0_f64;
    let mut exps = [0.0_f64; 11];
    for (idx, &l) in action_logits[0..11].iter().enumerate() {
        if l.is_finite() && l > -1e8 {
            let e = (f64::from(l) - f64::from(max_l)).exp();
            exps[idx] = e;
            sum += e;
        }
    }
    if sum > 0.0 && sum.is_finite() {
        let inv = 1.0 / sum;
        for (dst, e) in probs.iter_mut().zip(exps) {
            *dst = (e * inv) as f32;
        }
    }
    probs
}

fn softmax_active_13(action_logits: &[f32; NUM_ACTIONS]) -> [f32; NUM_ACTIONS - 1] {
    let mut probs = [0.0_f32; NUM_ACTIONS - 1];
    let mut max_l = f32::NEG_INFINITY;
    for &l in &action_logits[1..NUM_ACTIONS] {
        if l.is_finite() && l > -1e8 && l > max_l {
            max_l = l;
        }
    }
    if !max_l.is_finite() {
        return probs;
    }
    let mut sum = 0.0_f64;
    let mut exps = [0.0_f64; NUM_ACTIONS - 1];
    for (idx, &l) in action_logits[1..NUM_ACTIONS].iter().enumerate() {
        if l.is_finite() && l > -1e8 {
            let e = (f64::from(l) - f64::from(max_l)).exp();
            exps[idx] = e;
            sum += e;
        }
    }
    if sum > 0.0 && sum.is_finite() {
        let inv = 1.0 / sum;
        for (dst, e) in probs.iter_mut().zip(exps) {
            *dst = (e * inv) as f32;
        }
    }
    probs
}

fn unit_cargo_size(kind: u32) -> i32 {
    match kind {
        45 | 48 | 49 | 84 | 104 | 105 => 1,
        9 | 50 | 51 | 53 | 73 | 74 | 75 | 76 | 77 | 107 | 110 | 126 | 311 | 484 | 498 => 2,
        32 | 33 | 83 | 111 | 141 | 494 | 502 | 688 | 692 | 694 => 4,
        4 | 52 | 109 | 691 => 8,
        _ => 2,
    }
}

fn choose_transfuse_patient<'a>(
    unit: &Unit,
    data: &UnitData,
    local_allies: &[&'a Unit],
    range: f64,
) -> Option<&'a Unit> {
    let start = xy(unit);
    let r2 = range * range;
    local_allies
        .iter()
        .copied()
        .filter(|a| {
            if a.health <= 0.0 || a.progress < 0.999 || distance_sq(start, xy(a)) > r2 {
                return false;
            }
            let is_bio = data
                .units
                .get(&a.kind)
                .is_none_or(|k| k.race == 2 || !k.structure);
            let missing = a.health_max - a.health;
            is_bio && (missing >= 40.0 || (a.health_max >= 100.0 && missing >= 25.0))
        })
        .max_by(|a, b| {
            let score = |u: &&Unit| {
                let missing = (u.health_max - u.health).min(125.0);
                missing * (1.0 + u.health_max / 175.0)
            };
            score(a)
                .total_cmp(&score(b))
                .then_with(|| b.tag.cmp(&a.tag))
        })
}

#[allow(clippy::too_many_arguments)]
fn spell_sanity_guard(
    world: &World,
    data: &UnitData,
    unit: &Unit,
    meta: &AbilityMeta,
    local_enemies: &[&Unit],
    local_allies: &[&Unit],
    track: Option<&UnitTrack>,
    in_hazard: bool,
    nearest_dist: f32,
    hp_frac: f32,
    recent_dmg: f32,
    output: &ForwardOutput,
    (ux, uy): (f64, f64),
) -> bool {
    let start = xy(unit);
    let range = f64::from(meta.cast_range.max(4.0));
    let api = meta.base75689_api_id;
    match api {
        3675 => {
            // Stimpack: only stim when enemies are in active engagement range (<= 12t)
            let cost = if unit.kind == 51 { 20.0 } else { 10.0 };
            unit.health > cost + 5.0
                && !unit.buffs.iter().any(|b| matches!(*b, 24 | 27))
                && nearest_dist <= 12.0
        }
        BLINK_ABILITY => {
            let blink_cd_ok = track
                .and_then(|t| t.last_blink_tick)
                .is_none_or(|lt| world.tick.saturating_sub(lt) >= BLINK_COOLDOWN_LOOPS);
            if !blink_cd_ok {
                return false;
            }
            let home_workers_nearby = local_allies
                .iter()
                .filter(|a| worker(a) && distance_sq(start, xy(a)) <= 144.0)
                .count();
            if home_workers_nearby >= 3 {
                return false;
            }
            let exposed = in_hazard
                || (nearest_dist <= 6.5
                    && local_enemies.iter().any(|e| {
                        data.units
                            .get(&e.kind)
                            .is_some_and(|ek| !ek.structure && in_reach(e, ek, unit))
                    }));
            let defensive_rescue = exposed
                && unit.shield <= 15.0
                && unit.health < unit.health_max
                && (recent_dmg >= 15.0 || hp_frac <= 0.35)
                && (unit.cooldown > 4.0 || hp_frac <= 0.30 || in_hazard);
            if defensive_rescue {
                return true;
            }
            let (wdx, wdy, stride) = decode_move_world(
                output.move_params[0],
                output.move_params[1],
                output.move_params[2],
                ux,
                uy,
            );
            let dest = step(start, wdy.atan2(wdx), stride.min(8.0));
            let dist_after = distance_sq(dest, xy(local_enemies[0])).sqrt() as f32;
            let is_forward = dist_after + 1.0 < nearest_dist;
            let enemy_combat = local_enemies.iter().filter(|e| !worker(e)).count();
            let ally_combat = 1 + local_allies.iter().filter(|a| !worker(a)).count();
            let lands_near_short = local_enemies.iter().any(|e| {
                let d2 = distance_sq(dest, xy(e));
                data.units.get(&e.kind).is_some_and(|ek| {
                    !ek.structure
                        && ((ek.ground_range > 0.0 && ek.ground_range <= 4.0 && d2 <= 16.0)
                            || ((ek.ground_range > 0.0 || ek.air_range > 0.0)
                                && d2 <= 12.25
                                && !(enemy_combat <= 2 && ally_combat >= enemy_combat + 2)))
                })
            });
            let has_finish_target = local_enemies.iter().any(|e| {
                distance_sq(dest, xy(e)) <= 36.0 && {
                    let emax = (e.health_max + e.shield_max).max(1.0);
                    (e.health + e.shield) / emax <= 0.35
                }
            });
            // Offensive/chase Blink only when clearly advantaged (+2 combat), reloading,
            // away from melee/short-range threats (<= 4.0t range) and point-blank dives (< 3.5t),
            // and finishing/cleaning up.
            is_forward
                && !lands_near_short
                && ally_combat >= enemy_combat + 2
                && (has_finish_target || enemy_combat <= 2)
                && unit.cooldown > 4.0
                && hp_frac >= 0.70
                && nearest_dist > 6.5
        }
        SHADE_ABILITY => {
            !world.allies.values().any(|u| u.kind == ADEPT_SHADE_KIND) && nearest_dist <= 15.0
        }
        KD8_CHARGE_ABILITY => local_enemies
            .iter()
            .any(|e| !e.flying && distance_sq(start, xy(e)) <= (range + 1.5).powi(2)),
        FUNGAL_ABILITY | PSI_STORM_ABILITY | CORROSIVE_BILE_ABILITY | BLINDING_CLOUD_ABILITY => {
            local_enemies
                .iter()
                .any(|e| distance_sq(start, xy(e)) <= (range + 1.5).powi(2))
        }
        EMP_ABILITY => local_enemies.iter().any(|e| {
            (e.shield >= 15.0 || e.energy >= 25.0)
                && distance_sq(start, xy(e)) <= (range + 1.5).powi(2)
        }),
        FORCE_FIELD_ABILITY => local_enemies.iter().any(|e| {
            !e.flying
                && distance_sq(start, xy(e)) <= (range + 1.0).powi(2)
                && data.units.get(&e.kind).is_some_and(|ek| {
                    !ek.structure && ek.ground_range > 0.0 && ek.ground_range <= 2.0
                })
        }),
        GUARDIAN_SHIELD_ABILITY => {
            !unit.buffs.contains(&18)
                && local_enemies.iter().any(|e| {
                    distance_sq(start, xy(e)) <= 144.0
                        && data
                            .units
                            .get(&e.kind)
                            .is_some_and(|ek| ek.ground_range > 2.0 || ek.air_range > 2.0)
                })
        }
        TRANSFUSE_ABILITY => {
            choose_transfuse_patient(unit, data, local_allies, range + 2.0).is_some()
        }
        SNIPE_ABILITY => local_enemies.iter().any(|e| {
            snipe_target_valid(e, data) && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
        }),
        GRAVITON_BEAM_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && !e.flying
                && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                && data.units.get(&e.kind).is_some_and(|ek| {
                    !ek.structure
                        && !ek.attributes.contains(&ATTR_MASSIVE)
                        && !ek.attributes.contains(&ATTR_HEROIC)
                })
        }),
        ABDUCT_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|ek| !ek.structure && !ek.attributes.contains(&ATTR_HEROIC))
        }),
        NEURAL_PARASITE_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && (e.health_max + e.shield_max) >= 150.0
                && distance_sq(start, xy(e)) <= (range + 1.5).powi(2)
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|ek| !ek.structure && !ek.attributes.contains(&ATTR_HEROIC))
        }),
        REVELATION_ABILITY => local_enemies.iter().any(|e| {
            distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                && (e.is_burrowed || e.cloak != 0 || local_enemies.len() >= 2)
        }),
        2375 => {
            !beam_active(unit)
                && local_enemies
                    .iter()
                    .any(|e| !e.flying && distance_sq(start, xy(e)) <= 64.0)
        }
        388 => {
            !in_hazard
                && local_enemies.iter().any(|e| {
                    !e.flying && !e.lifted() && (6.25..=182.25).contains(&distance_sq(start, xy(e)))
                })
        }
        390 => {
            in_hazard
                || !local_enemies
                    .iter()
                    .any(|e| !e.flying && !e.lifted() && distance_sq(start, xy(e)) <= 210.25)
        }
        3661 => {
            !unit.is_burrowed
                && if matches!(unit.kind, 498 | 502) {
                    nearest_dist <= 10.0
                } else {
                    hp_frac <= 0.40
                }
        }
        3662 => {
            unit.is_burrowed
                && if matches!(unit.kind, 500 | 503) {
                    nearest_dist > 12.0
                } else {
                    hp_frac >= 0.75
                }
        }
        LIBERATOR_AG_ABILITY => {
            !in_hazard
                && hp_frac >= 0.35
                && !local_enemies.iter().any(|e| {
                    e.flying
                        && data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
                        && distance_sq(start, xy(e)) <= 144.0
                })
                && local_enemies
                    .iter()
                    .any(|e| !e.flying && distance_sq(start, xy(e)) <= (range + 4.0).powi(2))
        }
        LIBERATOR_AA_ABILITY => {
            // Post-siege commitment hysteresis (~80L = 3.5s) prevents immediate 2558/2560
            // cycling when harassed workers step back momentarily; still unsiege immediately
            // if standing in a hazard, critically low HP, or threatened by close flying AA.
            // Check enemies against THIS Liberator's actual friendly Defender Zone circle
            // (`EffectId 8|9`, `alliance 1|2`) rather than 13t from the Liberator body so
            // surviving Liberators advance into the mineral line once defenders die (`cliff29-06`).
            let close_air_aa = local_enemies.iter().any(|e| {
                e.flying
                    && data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
                    && distance_sq(start, xy(e)) <= 100.0
            });
            let dwell_elapsed = track
                .and_then(|t| t.last_cast_tick)
                .is_none_or(|lt| world.tick.saturating_sub(lt) >= 80);
            let own_zone: Option<((f64, f64), f64)> = world
                .effects
                .iter()
                .filter(|ef| matches!(ef.id, 8 | 9) && matches!(ef.alliance, 1 | 2))
                .flat_map(|ef| {
                    let r = f64::from(ef.radius.max(5.0));
                    ef.positions
                        .iter()
                        .map(move |&(x, y)| ((f64::from(x), f64::from(y)), r))
                })
                .filter(|&(pt, _)| distance_sq(start, pt) <= 110.25)
                .min_by(|a, b| distance_sq(start, a.0).total_cmp(&distance_sq(start, b.0)));
            let enemy_in_zone = if let Some((zpt, zr)) = own_zone {
                local_enemies.iter().any(|e| {
                    !e.flying && distance_sq(zpt, xy(e)) <= (zr + f64::from(e.radius) + 1.0).powi(2)
                })
            } else {
                local_enemies
                    .iter()
                    .any(|e| !e.flying && distance_sq(start, xy(e)) <= 100.0)
            };
            in_hazard || hp_frac <= 0.28 || close_air_aa || (dwell_elapsed && !enemy_in_zone)
        }
        TRANSPORT_LOAD_ABILITY => {
            let free_space = unit.cargo_space_max - unit.cargo_space_taken;
            free_space > 0
                && local_allies.iter().any(|a| {
                    !a.flying
                        && !worker(a)
                        && a.health > 0.0
                        && a.shield <= 15.0
                        && (a.health + a.shield) / (a.health_max + a.shield_max).max(1.0) <= 0.35
                        && distance_sq(start, xy(a)) <= (range + 1.0).powi(2)
                        && data
                            .units
                            .get(&a.kind)
                            .is_some_and(|k| !k.structure && unit_cargo_size(a.kind) <= free_space)
                })
        }
        TRANSPORT_UNLOAD_AT_ABILITY | TRANSPORT_UNLOAD_SELF_ABILITY => {
            unit.cargo_space_taken > 0 && !in_hazard && (nearest_dist <= 12.0 || hp_frac <= 0.35)
        }
        WARP_PRISM_PHASING_ABILITY => {
            unit.cargo_space_taken == 0
                && hp_frac >= 0.65
                && nearest_dist >= 8.0
                && !local_enemies.iter().any(|e| {
                    data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
                        && distance_sq(start, xy(e)) <= 100.0
                })
        }
        WARP_PRISM_TRANSPORT_ABILITY => hp_frac < 0.70 || in_hazard || nearest_dist <= 8.5,
        BUNKER_SALVAGE_ABILITY => nearest_dist > 16.0 && hp_frac >= 0.90,
        INTERFERENCE_MATRIX_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && !worker(e)
                && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                && data.units.get(&e.kind).is_some_and(|k| {
                    !k.structure
                        && (k.attributes.contains(&ATTR_MECHANICAL)
                            || k.attributes.contains(&ATTR_PSIONIC))
                })
        }),
        ANTI_ARMOR_MISSILE_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && !e.buffs.contains(&280)
                && distance_sq(start, xy(e)) <= (range + 1.5).powi(2)
                && local_enemies
                    .iter()
                    .filter(|o| {
                        !data.units.get(&o.kind).is_some_and(|k| k.structure)
                            && distance_sq(xy(e), xy(o)) <= 8.1225
                    })
                    .count()
                    >= 2
                && !local_allies
                    .iter()
                    .any(|a| distance_sq(xy(e), xy(a)) <= 8.1225)
        }),
        AUTO_TURRET_ABILITY => {
            !in_hazard
                && local_enemies
                    .iter()
                    .any(|e| distance_sq(start, xy(e)) <= 100.0)
        }
        TAC_NUKE_STRIKE_ABILITY => {
            !in_hazard
                && hp_frac >= 0.50
                && local_enemies.iter().any(|e| {
                    let ep = xy(e);
                    let d = distance_sq(start, ep).sqrt();
                    (8.5..=range + 0.5).contains(&d)
                        && !local_allies.iter().any(|a| distance_sq(ep, xy(a)) <= 64.0)
                })
        }
        HALLUCINATE_SCOUT_ABILITY => {
            unit.energy >= 75.0
                && (unit.energy >= 100.0 || nearest_dist > 9.0)
                && !world
                    .allies
                    .values()
                    .any(|u| u.kind == 78 && u.hallucination && u.health > 0.0)
        }
        HALLUCINATE_COMBAT_ABILITY => {
            unit.energy >= 75.0
                && nearest_dist <= 11.0
                && world
                    .allies
                    .values()
                    .filter(|u| u.hallucination && u.health > 0.0)
                    .count()
                    < 2
        }
        STASIS_WARD_ABILITY => {
            !in_hazard
                && !beam_active(unit)
                && !world
                    .allies
                    .values()
                    .any(|u| u.kind == 732 && u.health > 0.0 && distance_sq(start, xy(u)) <= 36.0)
                && local_enemies
                    .iter()
                    .any(|e| !e.flying && distance_sq(start, xy(e)) <= 144.0)
        }
        NEXUS_RECALL_ABILITY => {
            let far_endangered = world
                .allies
                .values()
                .filter(|a| {
                    a.health > 0.0
                        && !a.hallucination
                        && !worker(a)
                        && data.units.get(&a.kind).is_some_and(|k| !k.structure)
                        && distance_sq(start, xy(a)) > 625.0
                        && (a.health + a.shield) / (a.health_max + a.shield_max).max(1.0) <= 0.55
                })
                .count();
            far_endangered >= 4
        }
        BATTERY_OVERCHARGE_ABILITY => {
            data.ability_available(BATTERY_OVERCHARGE_ABILITY)
                && world.allies.values().any(|b| {
                    b.kind == 1910
                        && b.health > 0.0
                        && b.progress >= 1.0
                        && b.powered
                        && !b.buffs.contains(&301)
                        && distance_sq(start, xy(b)) <= 144.0
                        && local_enemies
                            .iter()
                            .any(|e| distance_sq(xy(b), xy(e)) <= 121.0)
                })
        }
        VIPER_CONSUME_ABILITY => {
            unit.energy < 100.0
                && nearest_dist >= 10.0
                && world.allies.values().any(|b| {
                    b.health >= 450.0
                        && b.progress >= 1.0
                        && data
                            .units
                            .get(&b.kind)
                            .is_some_and(|k| k.structure && k.race == 2)
                        && distance_sq(start, xy(b)) <= (range + 2.0).powi(2)
                })
        }
        VIKING_ASSAULT_ABILITY => {
            !in_hazard
                && hp_frac >= 0.25
                && !local_enemies.iter().any(|e| e.flying || e.kind == 4)
                && local_enemies
                    .iter()
                    .any(|e| !e.flying && distance_sq(start, xy(e)) <= 196.0)
        }
        VIKING_FIGHTER_ABILITY => {
            in_hazard || hp_frac < 0.45 || local_enemies.iter().any(|e| e.flying || e.kind == 4)
        }
        YAMATO_CANNON_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                && (e.health + e.shield >= 120.0 || matches!(e.kind, 23 | 66 | 99 | 130))
        }),
        TACTICAL_JUMP_ABILITY => hp_frac <= 0.35 || (hp_frac >= 0.80 && nearest_dist > 10.0),
        PRISMATIC_ALIGNMENT_ABILITY => local_enemies.iter().any(|e| {
            targetable(e)
                && distance_sq(start, xy(e)) <= 72.25
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|k| k.attributes.contains(&ATTR_ARMORED))
        }),
        CAUSTIC_SPRAY_ABILITY => {
            !local_enemies.iter().any(|e| e.flying || e.kind == 4)
                && local_enemies.iter().any(|e| {
                    targetable(e)
                        && distance_sq(start, xy(e)) <= (range + 2.0).powi(2)
                        && data.units.get(&e.kind).is_some_and(|k| k.structure)
                })
        }
        MERGE_ARCHON_ABILITY => {
            unit.kind == 75
                && unit.energy < 45.0
                && local_allies
                    .iter()
                    .any(|a| a.kind == 75 && a.energy < 45.0 && distance_sq(start, xy(a)) <= 64.0)
        }
        THOR_AP_MODE_ABILITY => {
            let has_massive_air = local_enemies
                .iter()
                .any(|e| matches!(e.kind, 57 | 79 | 80 | 114 | 496 | 689 | 734));
            let light_air_cnt = local_enemies
                .iter()
                .filter(|e| matches!(e.kind, 35 | 78 | 108 | 495))
                .count();
            if unit.kind == 52 {
                has_massive_air && light_air_cnt < 3
            } else {
                light_air_cnt >= 3 && !has_massive_air
            }
        }
        SPAWN_LOCUSTS_ABILITY => local_enemies
            .iter()
            .any(|e| distance_sq(start, xy(e)) <= 400.0),
        _ => local_enemies
            .iter()
            .any(|e| distance_sq(start, xy(e)) <= (range.max(8.0) + 2.0).powi(2)),
    }
}

#[allow(clippy::too_many_arguments)]
fn try_trigger_calibrated_spell(
    bundle: &ProCombatBundle,
    world: &World,
    data: &UnitData,
    unit: &Unit,
    action_logits: &[f32; NUM_ACTIONS],
    best_self: Option<&AbilityMeta>,
    best_point: Option<&AbilityMeta>,
    best_unit: Option<&AbilityMeta>,
    local_enemies: &[&Unit],
    local_allies: &[&Unit],
    track: Option<&UnitTrack>,
    in_hazard: bool,
    nearest_dist: f32,
    hp_frac: f32,
    recent_dmg: f32,
    output: &ForwardOutput,
    (ux, uy): (f64, f64),
) -> Option<usize> {
    if cast_cooldown_blocks(world, track) {
        return None;
    }
    let active_probs = softmax_active_13(action_logits);
    let mut best_slot: Option<(usize, f32)> = None;
    for (slot, maybe_meta) in [(11, best_self), (12, best_point), (13, best_unit)] {
        let Some(meta) = maybe_meta else {
            continue;
        };
        if action_logits[slot] <= -1e8 {
            continue;
        }
        let tau = bundle.spell_threshold(meta.base75689_api_id);
        let p = active_probs[slot - 1];
        let critical_transfuse = meta.base75689_api_id == TRANSFUSE_ABILITY
            && choose_transfuse_patient(
                unit,
                data,
                local_allies,
                f64::from(meta.cast_range.max(4.0)) + 2.0,
            )
            .is_some_and(|a| a.health_max >= 80.0 && a.health_max - a.health >= 50.0);
        // Loaded drop transports (Medivac 54, WarpPrism 81, OverlordTransport 893) arriving
        // over ground enemies/workers or taking fire over a drop zone must actively unload
        // instead of retreating forever with full cargo (#445).
        let loaded_transport_drop = meta.base75689_api_id == TRANSPORT_UNLOAD_AT_ABILITY
            && matches!(unit.kind, 54 | 81 | 893)
            && unit.cargo_space_taken > 0
            && !in_hazard
            && track.is_none_or(|t| world.tick >= t.unload_cooldown_until)
            && (local_enemies
                .iter()
                .any(|e| !e.flying && distance_sq(xy(unit), xy(e)) <= 121.0)
                || (hp_frac <= 0.45 && nearest_dist <= 12.0));
        // Liberator Fighter (689) has zero ground weapon; when positioned over ground enemies
        // with no nearby enemy flying AA, deploy Defender mode (2558) instead of hovering idle (#445).
        let liberator_siege_trigger = meta.base75689_api_id == LIBERATOR_AG_ABILITY
            && unit.kind == 689
            && !in_hazard
            && hp_frac >= 0.40
            && local_enemies
                .iter()
                .any(|e| !e.flying && distance_sq(xy(unit), xy(e)) <= 81.0);
        // LiberatorAG (734) must unsiege and advance once its Defender Zone is cleared (checked by
        // `spell_sanity_guard` below, which enforces the 80L dwell & own-zone enemy check, cliff29-06).
        let liberator_unsiege_trigger =
            meta.base75689_api_id == LIBERATOR_AA_ABILITY && unit.kind == 734;
        if p < tau
            && !critical_transfuse
            && !loaded_transport_drop
            && !liberator_siege_trigger
            && !liberator_unsiege_trigger
        {
            continue;
        }
        if !spell_sanity_guard(
            world,
            data,
            unit,
            meta,
            local_enemies,
            local_allies,
            track,
            in_hazard,
            nearest_dist,
            hp_frac,
            recent_dmg,
            output,
            (ux, uy),
        ) {
            continue;
        }
        // Rank eligible cross-slot spells by margin above threshold (`p - tau`) rather than
        // ratio (`p / tau`) so low-`tau` secondary spells (Feedback `tau=0.025`, BlindingCloud
        // `tau=0.025`) never cannibalize primary spells (PsiStorm `tau=0.16`, Abduct `tau=0.12`)
        // (#613/#614).
        let margin = spell_slot_margin(p, tau);
        if best_slot.is_none_or(|(_, best_m)| margin > best_m) {
            best_slot = Some((slot, margin));
        }
    }
    best_slot.map(|(slot, _)| slot)
}

#[inline]
fn spell_slot_margin(p: f32, tau: f32) -> f32 {
    p - tau
}

fn snipe_target_valid(e: &Unit, data: &UnitData) -> bool {
    // Ghost SteadyTargeting (2714) requires a live biological non-structure combat unit
    // (excludes Stasis, hallucinations, undetected cloak, Creep Tumors 87/137/138, Eggs 103,
    // Larvae 151, and Locusts 489 to eliminate W18 `2714/2` NotSupported rejects).
    if !targetable(e)
        || e.hallucination
        || e.cloak == 1
        || matches!(e.kind, 87 | 103 | 137 | 138 | 151 | 489)
    {
        return false;
    }
    data.units
        .get(&e.kind)
        .is_some_and(|k| !k.structure && k.attributes.contains(&ATTR_BIOLOGICAL))
}

/// Guard `SiegeMode (388)` against unpathable/cliff/ramp-edge tiles and overlapping solid
/// structures, minerals, destructible rocks, or Force Fields (`ActionResult(208)`, #670).
pub fn siege_tank_terrain_clear(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    tank: &Unit,
) -> bool {
    if !tank.x.is_finite() || !tank.y.is_finite() {
        return false;
    }
    let offsets = [
        (0.0_f32, 0.0_f32),
        (0.65, 0.0),
        (-0.65, 0.0),
        (0.0, 0.65),
        (0.0, -0.65),
        (0.5, 0.5),
        (0.5, -0.5),
        (-0.5, 0.5),
        (-0.5, -0.5),
    ];
    for (dx, dy) in offsets {
        if !map.pathable(tank.x + dx, tank.y + dy) {
            return false;
        }
    }
    let tank_r = tank.radius.max(0.875);
    let blocks = |other: &Unit| -> bool {
        if other.tag == tank.tag
            || other.flying
            || other.lifted()
            || other.health <= 0.0
            || world.dead_units.contains(&other.tag)
        {
            return false;
        }
        let is_solid_obstacle = other.kind == 135 // ForceField
            || other.mineral_contents > 0
            || other.vespene_contents > 0
            || data.units.get(&other.kind).is_some_and(|k| {
                k.structure && !matches!(other.kind, 47 | 58 | 87 | 137 | 138 | 1911)
            });
        if !is_solid_obstacle {
            return false;
        }
        let min_sep = tank_r + other.radius.max(0.75) + 0.10;
        (other.x - tank.x).hypot(other.y - tank.y) < min_sep
    };
    !world.allies.values().any(blocks)
        && !world.enemies.values().any(blocks)
        && !world.neutral.values().any(blocks)
}

fn auto_turret_placement_valid(world: &World, map: &MapInfo, pt: Point) -> bool {
    // Auto-Turret (1764) is a 2x2 Terran structure centered on integer coordinates.
    // All 4 footprint cells must be buildable + pathable and clear of ALL ground units/buildings
    // to prevent W18 `1764/44` CantBuildLocationInvalid rejects.
    let cx = pt.0 as f32;
    let cy = pt.1 as f32;
    for (dx, dy) in [(-0.5_f32, -0.5), (0.5, -0.5), (-0.5, 0.5), (0.5, 0.5)] {
        if !map.buildable_or_pathable(cx + dx, cy + dy) || !map.pathable(cx + dx, cy + dy) {
            return false;
        }
    }
    let blocks_turret = |u: &Unit| -> bool {
        !u.flying
            && !u.lifted()
            && !world.dead_units.contains(&u.tag)
            && (u.health > 0.0 || u.mineral_contents > 0 || u.vespene_contents > 0)
            && distance_sq(pt, xy(u)) < (f64::from(u.radius.max(0.375)) + 1.15).powi(2)
    };
    !world.allies.values().any(blocks_turret)
        && !world.enemies.values().any(blocks_turret)
        && !world.neutral.values().any(blocks_turret)
}

fn kd8_placement_valid(world: &World, data: &UnitData, map: &MapInfo, pt: Point) -> bool {
    if !map.pathable(pt.0 as f32, pt.1 as f32) {
        return false;
    }
    let blocks_footprint = |u: &Unit| -> bool {
        !u.flying
            && (u.mineral_contents > 0
                || u.vespene_contents > 0
                || data.units.get(&u.kind).is_some_and(|k| k.structure))
            && distance_sq(pt, xy(u)) < (f64::from(u.radius) + 0.5).powi(2)
    };
    !world.allies.values().any(blocks_footprint)
        && !world.enemies.values().any(blocks_footprint)
        && !world.neutral.values().any(blocks_footprint)
}

#[allow(clippy::too_many_arguments)]
fn choose_aoe_target_point(
    data: &UnitData,
    unit: &Unit,
    api: u32,
    range: f64,
    local_enemies: &[&Unit],
    local_allies: &[&Unit],
    front_ctx: &mut FrontContext<'_>,
    placement_ctx: Option<(&World, &MapInfo)>,
) -> Option<Point> {
    let start = xy(unit);
    let (radius, lead, check_ff) = match api {
        FUNGAL_ABILITY => (2.25_f64, 0.25_f64, false),
        PSI_STORM_ABILITY => (1.5_f64, 0.20_f64, true),
        EMP_ABILITY => (1.5_f64, 0.15_f64, true),
        CORROSIVE_BILE_ABILITY => (0.65_f64, 0.35_f64, true),
        KD8_CHARGE_ABILITY => (2.0_f64, 0.30_f64, true),
        BLINDING_CLOUD_ABILITY => (2.0_f64, 0.10_f64, false),
        REVELATION_ABILITY => (6.0_f64, 0.0_f64, false),
        _ => return None,
    };

    let reachable: Vec<&Unit> = local_enemies
        .iter()
        .copied()
        .take(12)
        .filter(|e| {
            distance_sq(start, xy(e)) <= (range + 1.5).powi(2)
                && (api != KD8_CHARGE_ABILITY || !e.flying)
                && (api != BLINDING_CLOUD_ABILITY || !e.flying)
        })
        .collect();
    if reachable.is_empty() {
        return None;
    }

    let clamp_to_range = |pt: Point| -> Point {
        let d = distance_sq(start, pt).sqrt();
        if d <= range {
            pt
        } else {
            step(start, direction(start, pt), range)
        }
    };

    let lead_pos = |e: &Unit| -> Point {
        let ep = xy(e);
        if lead <= 0.0 || e.flying {
            return ep;
        }
        let ek = data.units.get(&e.kind);
        if ek.is_some_and(|k| !k.structure && k.ground_range > 0.0 && k.ground_range <= 2.0) {
            // Charging melee units close toward our position: lead slightly toward us.
            step(ep, direction(ep, start), (lead * 1.5).min(0.8))
        } else {
            ep
        }
    };

    let mut candidates: Vec<Point> = Vec::with_capacity(reachable.len() * 2);
    for &e in &reachable {
        candidates.push(clamp_to_range(lead_pos(e)));
    }
    let pair_r2 = (2.0 * radius).powi(2);
    for i in 0..reachable.len() {
        let pi = lead_pos(reachable[i]);
        for &ej in &reachable[(i + 1)..] {
            let pj = lead_pos(ej);
            if distance_sq(pi, pj) <= pair_r2 {
                candidates.push(clamp_to_range(((pi.0 + pj.0) * 0.5, (pi.1 + pj.1) * 0.5)));
            }
        }
    }

    let mut best: Option<(Point, f64)> = None;
    for raw_pt in candidates {
        let pt = if api == KD8_CHARGE_ABILITY
            && let Some((world, map)) = placement_ctx
        {
            if kd8_placement_valid(world, data, map, raw_pt) {
                raw_pt
            } else {
                let nudged = clamp_to_range(step(raw_pt, direction(raw_pt, start), 1.0));
                if kd8_placement_valid(world, data, map, nudged) {
                    nudged
                } else {
                    continue;
                }
            }
        } else {
            raw_pt
        };
        if front_ctx
            .reserved_aoe_points
            .iter()
            .any(|&rp| distance_sq(pt, rp) <= 6.25)
        {
            continue;
        }
        let mut score = 0.0_f64;
        let mut enemies_hit = 0usize;
        for &e in local_enemies.iter().take(16) {
            let ep = lead_pos(e);
            if distance_sq(pt, ep) <= (radius + f64::from(e.radius)).powi(2) {
                enemies_hit += 1;
                let ek = data.units.get(&e.kind);
                let w = match api {
                    REVELATION_ABILITY => {
                        if e.is_burrowed || e.cloak != 0 {
                            5.0
                        } else {
                            1.0
                        }
                    }
                    EMP_ABILITY => {
                        if e.energy >= 25.0 {
                            2.5
                        } else if e.shield >= 20.0 {
                            1.5
                        } else {
                            0.3
                        }
                    }
                    BLINDING_CLOUD_ABILITY => {
                        if !e.flying && ek.is_some_and(|k| k.ground_range > 1.5) {
                            2.0
                        } else {
                            0.2
                        }
                    }
                    _ => {
                        let mut base = 1.0;
                        if ek.is_some_and(|k| !k.structure) {
                            base += 0.5;
                        }
                        if e.energy > 0.0
                            || (api == KD8_CHARGE_ABILITY
                                && ek
                                    .is_some_and(|k| k.ground_range > 0.0 && k.ground_range <= 2.0))
                        {
                            base += 0.5;
                        }
                        base
                    }
                };
                score += w;
            }
        }
        if enemies_hit == 0 {
            continue;
        }
        if check_ff {
            let mut allies_hit = 0usize;
            for &a in local_allies.iter().chain(std::iter::once(&unit)) {
                if distance_sq(pt, xy(a)) <= (radius + f64::from(a.radius)).powi(2) {
                    allies_hit += 1;
                    score -= 2.5;
                }
            }
            if allies_hit > enemies_hit
                || (matches!(api, PSI_STORM_ABILITY | EMP_ABILITY)
                    && allies_hit >= 2
                    && enemies_hit < allies_hit * 2)
            {
                continue;
            }
        }
        if score > 0.0 && best.is_none_or(|(_, bs)| score > bs) {
            best = Some((pt, score));
        }
    }
    let (pt, _) = best?;
    front_ctx.reserved_aoe_points.push(pt);
    Some(pt)
}

#[allow(clippy::too_many_arguments)]
fn choose_adept_shade_target(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    range: f64,
    (ux, uy): (f64, f64),
    local_enemies: &[&Unit],
    enemy_base_pos: Option<(f32, f32)>,
    hazards: &[Hazard],
) -> Option<Point> {
    let start = xy(unit);
    let r24_sq = 576.0_f64;
    let workers: Vec<&Unit> = world
        .enemies
        .values()
        .filter(|e| {
            worker(e)
                && !e.flying
                && e.health > 0.0
                && enemy_visible(world, e)
                && distance_sq(start, xy(e)) <= r24_sq
        })
        .collect();
    let goal = if !workers.is_empty() {
        let inv = 1.0 / (workers.len() as f64);
        let (sx, sy) = workers.iter().fold((0.0, 0.0), |(ax, ay), e| {
            (ax + f64::from(e.x), ay + f64::from(e.y))
        });
        Some((sx * inv, sy * inv))
    } else if let Some(hall) = world
        .enemies
        .values()
        .filter(|e| town_hall(e, world) && !e.flying && enemy_visible(world, e))
        .min_by(|a, b| super::by_distance(start, a, b))
    {
        mineral_line_centroid_for_hall(world, hall).or_else(|| {
            let hp = xy(hall);
            Some(step(hp, direction(start, hp), 3.0))
        })
    } else if let Some((bx, by)) = enemy_base_pos
        && distance_sq(start, (f64::from(bx), f64::from(by))) <= 1225.0
    {
        Some((f64::from(bx), f64::from(by)))
    } else {
        // Open-field Shade split (film-note11): project past the enemy frontline at a 40-deg flank
        // so the Shade threatens behind enemy defenders while the Adept body can kite back.
        let forward = uy.atan2(ux);
        let flank_sign = if unit.tag.is_multiple_of(2) {
            1.0
        } else {
            -1.0
        };
        let nearest = local_enemies[0];
        let past_len = (distance_sq(start, xy(nearest)).sqrt() + 5.0).clamp(6.0, range);
        Some(step(start, forward + flank_sign * 0.7, past_len))
    }?;
    let angle = direction(start, goal);
    let len = distance_sq(start, goal).sqrt().clamp(4.0, range);
    resolve_move_destination(world, data, map, unit, angle, len, hazards)
}

#[allow(clippy::too_many_arguments)]
fn execute_action(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    kind: &crate::world::UnitType,
    chosen: usize,
    output: &ForwardOutput,
    (ux, uy): (f64, f64),
    local_enemies: &[&Unit],
    slot_enemies: &[&Unit],
    local_allies: &[&Unit],
    front_ctx: &mut FrontContext<'_>,
    home_pos: Option<(f32, f32)>,
    enemy_base_pos: Option<(f32, f32)>,
    hazards: &[Hazard],
    best_self: Option<&AbilityMeta>,
    best_point: Option<&AbilityMeta>,
    best_unit: Option<&AbilityMeta>,
    track: Option<&UnitTrack>,
    distant_route: bool,
    attack_bypass: bool,
    cadence: Cadence,
) -> Option<UnitDecision> {
    let start = xy(unit);
    let nearest = local_enemies[0];
    let (wdx, wdy, stride) = decode_move_world(
        output.move_params[0],
        output.move_params[1],
        output.move_params[2],
        ux,
        uy,
    );
    let max_vitals = (unit.health_max + unit.shield_max).max(1.0);
    let hp_frac = (unit.health + unit.shield) / max_vitals;

    match chosen {
        // 0: NoOp (authentic pro cadence; let existing order run)
        0 => None,

        // 1: AttackPointNear, 2: AttackPointAdvance
        1 | 2 => {
            if is_immobile_deployed(unit, kind) {
                return None;
            }
            // Zero-weapon support/casters (Medivac, Infestor, Viper, WarpPrism, Disruptor, Overseer)
            // cannot execute SC2 Attack(point) (returns NotSupported); hold backline standoff behind
            // ranged allies (keeping air supports clear of enemy AA), or retreat safely when alone.
            if is_zero_weapon_caster(unit, kind) {
                if routine_cooldown_blocks(world, unit, track, MOVE, distant_route, cadence) {
                    return None;
                }
                let armed: Vec<&Unit> = local_allies
                    .iter()
                    .copied()
                    .filter(|a| {
                        !worker(a)
                            && data.units.get(&a.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            })
                    })
                    .collect();
                let (angle, dist) = if !armed.is_empty() {
                    let inv = 1.0 / (armed.len() as f64);
                    let (sx, sy) = armed.iter().fold((0.0_f64, 0.0_f64), |(ax, ay), a| {
                        (ax + f64::from(a.x), ay + f64::from(a.y))
                    });
                    let anchor = front_ctx
                        .ranged_center
                        .or(front_ctx.frontline_center)
                        .unwrap_or((sx * inv, sy * inv));
                    let standoff = if unit.kind == 54 { 2.5 } else { 3.5 };
                    let (fx, fy) = front_ctx.front_axis;
                    let mut desired = (anchor.0 - fx * standoff, anchor.1 - fy * standoff);
                    let mut aa_threatened = false;
                    if unit.flying
                        && let Some(&(aa, aa_reach)) = front_ctx
                            .enemy_aa_threats
                            .iter()
                            .filter(|&&(aa, r)| {
                                distance_sq(desired, xy(aa)) < (r + 1.5).powi(2)
                                    || distance_sq(start, xy(aa)) < (r + 1.0).powi(2)
                            })
                            .min_by(|a, b| {
                                distance_sq(start, xy(a.0)).total_cmp(&distance_sq(start, xy(b.0)))
                            })
                    {
                        aa_threatened = true;
                        let away_aa = direction(xy(aa), start);
                        desired = step(xy(aa), away_aa, aa_reach + 2.5);
                    }
                    let d = distance_sq(start, desired).sqrt().min(6.0);
                    if d < 2.0 && !aa_threatened {
                        return None;
                    }
                    (direction(start, desired), d.max(1.5))
                } else {
                    let nd = distance_sq(start, xy(nearest)).sqrt();
                    if nd >= 10.5 {
                        return None;
                    }
                    let away_enemy = direction(xy(nearest), start);
                    let chosen_dir = if let Some((hx, hy)) = home_pos {
                        let hp = (f64::from(hx), f64::from(hy));
                        let home_dir = direction(start, hp);
                        let cand = step(start, home_dir, 4.5);
                        let moves_away_from_enemy =
                            distance_sq(cand, xy(nearest)) > distance_sq(start, xy(nearest)) + 1.0;
                        let avoids_miners = !local_allies
                            .iter()
                            .any(|a| worker(a) && distance_sq(cand, xy(a)) <= 36.0);
                        if moves_away_from_enemy && avoids_miners {
                            home_dir
                        } else {
                            away_enemy
                        }
                    } else {
                        away_enemy
                    };
                    (chosen_dir, 4.5)
                };
                let (x, y) =
                    resolve_move_destination(world, data, map, unit, angle, dist, hazards)?;
                let target = Target::Point {
                    x: x as f32,
                    y: y as f32,
                };
                if has_equivalent_active_order(unit, MOVE, target) {
                    return None;
                }
                return Some(UnitDecision {
                    tag: unit.tag,
                    kind: unit.kind,
                    ability: MOVE,
                    target,
                    intent: Intent::Routine,
                    move_dir: Some((angle.cos(), angle.sin())),
                });
            }

            if routine_cooldown_blocks(
                world,
                unit,
                track,
                ATTACK,
                distant_route || attack_bypass,
                cadence,
            ) {
                return None;
            }
            let along = wdx * ux + wdy * uy;
            let (mut tx, mut ty) =
                if chosen == 1 && (stride > 8.0 || along < 0.5 || along < 0.5 * stride) {
                    (f64::from(nearest.x), f64::from(nearest.y))
                } else if chosen == 2 && (along < 0.5 || along < 0.5 * stride) {
                    let adv = stride.clamp(2.0, 12.0);
                    (start.0 + ux * adv, start.1 + uy * adv)
                } else {
                    (start.0 + wdx, start.1 + wdy)
                };
            let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
            tx = tx.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
            ty = ty.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
            if !unit.flying && !map.pathable(tx as f32, ty as f32) {
                tx = f64::from(nearest.x);
                ty = f64::from(nearest.y);
            }
            let target = Target::Point {
                x: tx as f32,
                y: ty as f32,
            };
            if has_equivalent_active_order(unit, ATTACK, target) {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: ATTACK,
                target,
                intent: Intent::Routine,
                move_dir: unit_direction_vec(start, (tx, ty)),
            })
        }

        // 3: DirectTarget (ranked by target_logits over legal enemies)
        3 => {
            if is_zero_weapon_caster(unit, kind) {
                return None;
            }
            if is_immobile_deployed(unit, kind) && unit.cooldown > SIEGED_RETARGET_MAX_COOLDOWN {
                return None;
            }
            if routine_cooldown_blocks(
                world,
                unit,
                track,
                ATTACK,
                distant_route || attack_bypass,
                cadence,
            ) {
                return None;
            }
            let best_in_reach = slot_enemies
                .iter()
                .take(K_ENEMIES)
                .enumerate()
                .filter(|(_, e)| {
                    targetable(e)
                        && in_reach(unit, kind, e)
                        && immobile_attack_in_range(unit, kind, e)
                        && !sieged_tank_friendly_splash_unsafe(
                            world,
                            data,
                            unit,
                            e,
                            local_allies,
                            local_enemies,
                        )
                })
                .max_by(|(ia, ea), (ib, eb)| {
                    output.target_logits[*ia]
                        .total_cmp(&output.target_logits[*ib])
                        .then(eb.tag.cmp(&ea.tag))
                })
                .map(|(_, e)| *e);
            let target_enemy = best_in_reach.or_else(|| {
                if is_immobile_deployed(unit, kind) {
                    return None;
                }
                slot_enemies
                    .iter()
                    .take(K_ENEMIES)
                    .enumerate()
                    .filter(|(_, e)| targetable(e) && weapon_range(kind, e) > 0.0)
                    .max_by(|(ia, ea), (ib, eb)| {
                        output.target_logits[*ia]
                            .total_cmp(&output.target_logits[*ib])
                            .then(eb.tag.cmp(&ea.tag))
                    })
                    .map(|(_, e)| *e)
            });
            let enemy = target_enemy?;
            // Block chasing an out-of-range wounded enemy past a much closer armed frontline foe.
            if best_in_reach.is_none()
                && !is_immobile_deployed(unit, kind)
                && weapon_range(kind, nearest) > 0.0
                && !is_unarmed_structure(nearest, data)
            {
                let d_near = distance_sq(start, xy(nearest)).sqrt();
                let d_tgt = distance_sq(start, xy(enemy)).sqrt();
                if d_tgt >= d_near + 2.0 {
                    let target = Target::Point {
                        x: nearest.x,
                        y: nearest.y,
                    };
                    if has_equivalent_active_order(unit, ATTACK, target) {
                        return None;
                    }
                    return Some(UnitDecision {
                        tag: unit.tag,
                        kind: unit.kind,
                        ability: ATTACK,
                        target,
                        intent: Intent::Routine,
                        move_dir: unit_direction_vec(start, xy(nearest)),
                    });
                }
            }
            if already_attacking(world, &[unit.tag], enemy.tag) {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: ATTACK,
                target: Target::Unit(enemy.tag),
                intent: Intent::ReadyShot,
                move_dir: None,
            })
        }

        // 4..=8: MoveForward, MoveBackShort, MoveBackRetreat, MoveLeft, MoveRight
        4..=8 => {
            if is_immobile_deployed(unit, kind) {
                return None;
            }
            let is_low_hp_retreat = hp_frac < 0.35 && matches!(chosen, 5 | 6);
            let blocked = if is_low_hp_retreat {
                escape_cooldown_blocks(world, unit, track)
            } else {
                routine_cooldown_blocks(world, unit, track, MOVE, distant_route, cadence)
            };
            if blocked {
                return None;
            }
            let forward_angle = uy.atan2(ux);
            let family_angle = match chosen {
                4 => forward_angle,
                5 | 6 => {
                    if chosen == 6
                        && let Some((hx, hy)) = home_pos
                        && distance_sq(start, (f64::from(hx), f64::from(hy))) > 9.0
                    {
                        direction(start, (f64::from(hx), f64::from(hy)))
                    } else {
                        forward_angle + std::f64::consts::PI
                    }
                }
                7 => forward_angle + std::f64::consts::FRAC_PI_2,
                _ => forward_angle - std::f64::consts::FRAC_PI_2,
            };
            let decoded_angle = wdy.atan2(wdx);
            let cos_align = (decoded_angle - family_angle).cos();
            let angle = if cos_align >= 0.35 {
                decoded_angle
            } else {
                family_angle
            };
            let nearest_dist = distance_sq(start, xy(nearest)).sqrt();
            let max_reach = f64::from(kind.ground_range.max(kind.air_range));
            let step_len = if !is_low_hp_retreat
                && !is_zero_weapon_caster(unit, kind)
                && max_reach > 0.0
                && unit.cooldown > 0.5
                && nearest_dist <= max_reach + 4.0
            {
                // Compact reload movement across ALL 4..=8 directions: never overshoot reload
                // completion with an 8t forward/lateral/back move while weapon is cycling.
                let reload_travel =
                    f64::from(kind.movement_speed * unit.cooldown / 16.0).clamp(1.25, 3.5);
                if matches!(chosen, 5 | 6) {
                    let range_headroom = (max_reach - nearest_dist + 1.0).max(1.25);
                    stride
                        .min(reload_travel)
                        .min(range_headroom)
                        .clamp(1.25, 3.5)
                } else {
                    stride.min(reload_travel).clamp(1.25, 3.5)
                }
            } else if !is_low_hp_retreat
                && matches!(chosen, 5 | 6)
                && !is_zero_weapon_caster(unit, kind)
                && max_reach > 0.0
            {
                stride.clamp(1.5, 4.0)
            } else {
                match chosen {
                    5 => stride.clamp(1.5, 3.5),
                    6 if unit.flying => stride.clamp(2.0, 4.0),
                    6 if hp_frac < 0.20 => stride.clamp(3.0, 5.5),
                    6 => stride.clamp(2.5, 4.5),
                    _ => stride.clamp(1.5, 8.0),
                }
            };
            let (mut x, mut y) =
                resolve_move_destination(world, data, map, unit, angle, step_len, hazards)?;
            if unit.kind == 54
                && let Some(&(aa, aa_reach)) =
                    nearest_static_aa_threat((x, y), &front_ctx.enemy_aa_threats, 1.5)
            {
                let away = direction(xy(aa), (x, y));
                let safe = step(xy(aa), away, aa_reach + 2.5);
                let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                x = safe.0.clamp(f64::from(lo_x) + 1.0, f64::from(hi_x) - 1.0);
                y = safe.1.clamp(f64::from(lo_y) + 1.0, f64::from(hi_y) - 1.0);
            }
            if unit.flying && matches!(chosen, 5 | 6) {
                let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                if hi_x.saturating_sub(lo_x) >= 20 && hi_y.saturating_sub(lo_y) >= 20 {
                    x = x.clamp(f64::from(lo_x) + 6.0, f64::from(hi_x) - 6.0);
                    y = y.clamp(f64::from(lo_y) + 6.0, f64::from(hi_y) - 6.0);
                }
            }
            let target = Target::Point {
                x: x as f32,
                y: y as f32,
            };
            if has_equivalent_active_order(unit, MOVE, target) {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: MOVE,
                target,
                intent: if is_low_hp_retreat {
                    Intent::Escape
                } else {
                    Intent::Routine
                },
                move_dir: Some((angle.cos(), angle.sin())),
            })
        }

        // 9: HoldPosition
        9 => {
            if is_immobile_deployed(unit, kind)
                || (!unit.orders.is_empty()
                    && !distant_route
                    && !is_routine_phase_tick(world.tick, cadence))
                || unit
                    .orders
                    .first()
                    .is_some_and(|o| matches!(o.ability, HOLD_ABILITY | HOLD_HOLD_ABILITY))
            {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: HOLD_ABILITY,
                target: Target::None,
                intent: Intent::Routine,
                move_dir: None,
            })
        }

        // 10: Stop
        10 => {
            if unit.orders.is_empty()
                || (!distant_route && !is_routine_phase_tick(world.tick, cadence))
            {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: STOP_ABILITY,
                target: Target::None,
                intent: Intent::Routine,
                move_dir: None,
            })
        }

        // 11: CastSelf
        11 => {
            if cast_cooldown_blocks(world, track) {
                return None;
            }
            let meta = best_self?;
            if meta.base75689_api_id == TRANSPORT_UNLOAD_SELF_ABILITY
                && track.is_some_and(|t| world.tick < t.unload_cooldown_until)
            {
                return None;
            }
            // Guard flying landing/unload self-casts over unpathable chasms or ground obstacles.
            if meta.base75689_api_id == VIKING_ASSAULT_ABILITY
                && unit.flying
                && !map.pathable(unit.x, unit.y)
            {
                return None;
            }
            if meta.base75689_api_id == TRANSPORT_UNLOAD_SELF_ABILITY
                && unit.flying
                && !transport_unload_site_clear(
                    world,
                    data,
                    map,
                    (f64::from(unit.x), f64::from(unit.y)),
                )
            {
                return None;
            }
            let ability = if meta.base75689_api_id == super::stim::ACTIVATE {
                specific_stim_ability(unit.kind)
            } else if meta.base75689_api_id == 3661 {
                specific_burrow_down_ability(unit.kind)
            } else if meta.base75689_api_id == 3662 {
                specific_burrow_up_ability(unit.kind)
            } else if meta.base75689_api_id == THOR_AP_MODE_ABILITY && unit.kind == 691 {
                THOR_NORMAL_MODE_ABILITY
            } else {
                meta.base75689_api_id
            };
            if ability == 388 && !siege_tank_terrain_clear(world, data, map, unit) {
                return None;
            }
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability,
                target: Target::None,
                intent: Intent::Routine,
                move_dir: None,
            })
        }

        // 12: CastPoint
        12 => {
            if cast_cooldown_blocks(world, track) {
                return None;
            }
            let meta = best_point?;
            if meta.base75689_api_id == BLINK_ABILITY
                && track
                    .and_then(|t| t.last_blink_tick)
                    .is_some_and(|lt| world.tick.saturating_sub(lt) < BLINK_COOLDOWN_LOOPS)
            {
                return None;
            }
            let range = f64::from(meta.cast_range.max(4.0));
            let target_pt = match meta.base75689_api_id {
                BLINK_ABILITY => {
                    let angle = wdy.atan2(wdx);
                    let len = stride.min(range);
                    let pt = resolve_move_destination(world, data, map, unit, angle, len, hazards)?;
                    if hp_frac >= 0.65 {
                        let d_now = distance_sq(start, xy(nearest)).sqrt();
                        let d_after = distance_sq(pt, xy(nearest)).sqrt();
                        let enemy_combat = local_enemies.iter().filter(|e| !worker(e)).count();
                        let ally_combat = 1 + local_allies.iter().filter(|a| !worker(a)).count();
                        let lands_near_danger = local_enemies.iter().any(|e| {
                            let d2 = distance_sq(pt, xy(e));
                            data.units.get(&e.kind).is_some_and(|ek| {
                                !ek.structure
                                    && ((ek.ground_range > 0.0
                                        && ek.ground_range <= 4.0
                                        && d2 <= 16.0)
                                        || ((ek.ground_range > 0.0 || ek.air_range > 0.0)
                                            && d2 <= 12.25
                                            && !(enemy_combat <= 2
                                                && ally_combat >= enemy_combat + 2)))
                            })
                        });
                        if d_after + 1.0 < d_now && lands_near_danger {
                            return None;
                        }
                    }
                    pt
                }
                SHADE_ABILITY => choose_adept_shade_target(
                    world,
                    data,
                    map,
                    unit,
                    range,
                    (ux, uy),
                    local_enemies,
                    enemy_base_pos,
                    hazards,
                )?,
                FORCE_FIELD_ABILITY => {
                    let melee = local_enemies
                        .iter()
                        .copied()
                        .filter(|e| {
                            !e.flying
                                && distance_sq(start, xy(e)) <= (range + 1.0).powi(2)
                                && data.units.get(&e.kind).is_some_and(|ek| {
                                    !ek.structure && ek.ground_range > 0.0 && ek.ground_range <= 2.0
                                })
                        })
                        .min_by(|a, b| super::by_distance(start, a, b))?;
                    let mp = xy(melee);
                    let pt = step(mp, direction(mp, start), 1.2);
                    if front_ctx
                        .reserved_aoe_points
                        .iter()
                        .any(|&rp| distance_sq(pt, rp) <= 4.84)
                    {
                        return None;
                    }
                    front_ctx.reserved_aoe_points.push(pt);
                    pt
                }
                FUNGAL_ABILITY
                | PSI_STORM_ABILITY
                | EMP_ABILITY
                | CORROSIVE_BILE_ABILITY
                | KD8_CHARGE_ABILITY
                | BLINDING_CLOUD_ABILITY
                | REVELATION_ABILITY => choose_aoe_target_point(
                    data,
                    unit,
                    meta.base75689_api_id,
                    range,
                    local_enemies,
                    local_allies,
                    front_ctx,
                    Some((world, map)),
                )?,
                TRANSPORT_UNLOAD_AT_ABILITY => {
                    if track.is_some_and(|t| world.tick < t.unload_cooldown_until) {
                        return None;
                    }
                    // Prefer dropping behind enemy workers in a mineral line (offset away from
                    // nearby enemy combat defenders) rather than unloading straight onto front
                    // Marines/Queens (`harass30-05`), else nearest ground enemy or underneath ship.
                    let workers_near: Vec<&Unit> = local_enemies
                        .iter()
                        .copied()
                        .filter(|e| worker(e) && !e.flying && distance_sq(start, xy(e)) <= 144.0)
                        .collect();
                    let worker_pocket = if !workers_near.is_empty() {
                        let inv = 1.0 / workers_near.len() as f64;
                        let wc = workers_near.iter().fold((0.0, 0.0), |(ax, ay), w| {
                            (ax + f64::from(w.x) * inv, ay + f64::from(w.y) * inv)
                        });
                        let nearest_def = local_enemies
                            .iter()
                            .copied()
                            .filter(|e| !worker(e) && !e.flying && distance_sq(wc, xy(e)) <= 100.0)
                            .min_by(|a, b| super::by_distance(wc, a, b));
                        if let Some(def) = nearest_def {
                            Some(step(wc, direction(xy(def), wc), 2.0))
                        } else {
                            Some(wc)
                        }
                    } else {
                        None
                    };
                    let ground_target = local_enemies
                        .iter()
                        .copied()
                        .filter(|e| !e.flying)
                        .min_by(|a, b| super::by_distance(start, a, b));
                    let goal = if hp_frac <= 0.30 {
                        start
                    } else if let Some(wp) = worker_pocket {
                        wp
                    } else if let Some(g) = ground_target {
                        xy(g)
                    } else {
                        xy(nearest)
                    };
                    let dir = direction(start, goal);
                    let dist_g = distance_sq(start, goal).sqrt();
                    let len = dist_g.clamp(0.0, range);
                    let mut chosen_pt = None;
                    if dist_g <= 2.0
                        && transport_unload_site_clear(world, data, map, start)
                        && !point_in_hazards(start, 0.75, hazards)
                    {
                        chosen_pt = Some(start);
                    }
                    if chosen_pt.is_none() {
                        for l_scale in [1.0_f64, 0.5, 0.0] {
                            let step_l =
                                (len * l_scale).max(if l_scale == 0.0 { 0.0 } else { 1.0 });
                            for off in [0, 1, -1, 2, -2, 3, -3, 4] {
                                let cand = step(start, dir + f64::from(off) * FRAC_PI_8, step_l);
                                if transport_unload_site_clear(world, data, map, cand)
                                    && !point_in_hazards(cand, 0.75, hazards)
                                {
                                    chosen_pt = Some(cand);
                                    break;
                                }
                            }
                            if chosen_pt.is_some() {
                                break;
                            }
                        }
                    }
                    if chosen_pt.is_none() {
                        for ring_r in [1.5_f64, 2.5, 3.5] {
                            if ring_r > range.max(3.5) {
                                break;
                            }
                            for off in [0, 1, -1, 2, -2, 3, -3, 4] {
                                let cand = step(start, dir + f64::from(off) * FRAC_PI_8, ring_r);
                                if transport_unload_site_clear(world, data, map, cand)
                                    && !point_in_hazards(cand, 0.75, hazards)
                                {
                                    chosen_pt = Some(cand);
                                    break;
                                }
                            }
                            if chosen_pt.is_some() {
                                break;
                            }
                        }
                    }
                    chosen_pt?
                }
                AUTO_TURRET_ABILITY => {
                    let anchor = xy(nearest);
                    let dir = direction(start, anchor);
                    let max_r = f64::from(meta.cast_range.max(2.0));
                    let desired_len = distance_sq(start, anchor).sqrt().clamp(1.5, max_r);
                    let mut chosen_pt = None;
                    for len_scale in [1.0_f64, 0.75, 0.5] {
                        for off in [0, 1, -1, 2, -2, 3, -3, 4] {
                            let raw = step(
                                start,
                                dir + f64::from(off) * FRAC_PI_8,
                                desired_len * len_scale,
                            );
                            let cand = (raw.0.round(), raw.1.round());
                            if distance_sq(start, cand) <= (max_r + 0.5).powi(2)
                                && auto_turret_placement_valid(world, map, cand)
                                && !front_ctx
                                    .reserved_aoe_points
                                    .iter()
                                    .any(|&rp| distance_sq(cand, rp) <= 4.0)
                            {
                                chosen_pt = Some(cand);
                                break;
                            }
                        }
                        if chosen_pt.is_some() {
                            break;
                        }
                    }
                    let pt = chosen_pt?;
                    front_ctx.reserved_aoe_points.push(pt);
                    pt
                }
                STASIS_WARD_ABILITY => {
                    let anchor = local_enemies
                        .iter()
                        .copied()
                        .find(|e| worker(e) && !e.flying)
                        .or_else(|| local_enemies.iter().copied().find(|e| !e.flying))
                        .map(xy)
                        .unwrap_or(start);
                    let dir = direction(start, anchor);
                    let max_r = f64::from(meta.cast_range.max(2.0));
                    let desired_len = distance_sq(start, anchor).sqrt().clamp(1.0, max_r);
                    let mut chosen_pt = None;
                    for len_scale in [1.0_f64, 0.65] {
                        for off in [0, 1, -1, 2, -2, 3, -3, 4] {
                            let raw = step(
                                start,
                                dir + f64::from(off) * FRAC_PI_8,
                                desired_len * len_scale,
                            );
                            let cand = (raw.0.floor() + 0.5, raw.1.floor() + 0.5);
                            if map.buildable_or_pathable(cand.0 as f32, cand.1 as f32)
                                && kd8_placement_valid(world, data, map, cand)
                                && !front_ctx
                                    .reserved_aoe_points
                                    .iter()
                                    .any(|&rp| distance_sq(cand, rp) <= 4.0)
                            {
                                chosen_pt = Some(cand);
                                break;
                            }
                        }
                        if chosen_pt.is_some() {
                            break;
                        }
                    }
                    let pt = chosen_pt?;
                    front_ctx.reserved_aoe_points.push(pt);
                    pt
                }
                TAC_NUKE_STRIKE_ABILITY => {
                    // Strict zero-FF Nuke placement: Ghost + ALL allies must stay > 8.0t clear!
                    let mut best_nuke: Option<(Point, f64)> = None;
                    for &e in local_enemies.iter().take(12) {
                        let ep = xy(e);
                        let d = distance_sq(start, ep).sqrt();
                        if d < 8.5 || d > range {
                            continue;
                        }
                        if front_ctx
                            .reserved_aoe_points
                            .iter()
                            .any(|&rp| distance_sq(ep, rp) <= 36.0)
                        {
                            continue;
                        }
                        if local_allies.iter().any(|a| distance_sq(ep, xy(a)) <= 64.0) {
                            continue;
                        }
                        let val: f64 = local_enemies
                            .iter()
                            .filter(|o| distance_sq(ep, xy(o)) <= 49.0)
                            .map(|o| {
                                if matches!(o.kind, 18 | 24 | 59 | 86 | 100 | 101 | 130 | 132) {
                                    3.0
                                } else if worker(o) {
                                    1.5
                                } else {
                                    1.2
                                }
                            })
                            .sum();
                        if val >= 2.0 && best_nuke.is_none_or(|(_, bv)| val > bv) {
                            best_nuke = Some((ep, val));
                        }
                    }
                    let (pt, _) = best_nuke?;
                    front_ctx.reserved_aoe_points.push(pt);
                    pt
                }
                NEXUS_RECALL_ABILITY => {
                    let endangered: Vec<&Unit> = world
                        .allies
                        .values()
                        .filter(|a| {
                            a.health > 0.0
                                && !a.hallucination
                                && !worker(a)
                                && data.units.get(&a.kind).is_some_and(|k| !k.structure)
                                && distance_sq(start, xy(a)) > 625.0
                                && (a.health + a.shield) / (a.health_max + a.shield_max).max(1.0)
                                    <= 0.55
                        })
                        .collect();
                    if endangered.len() < 4 {
                        return None;
                    }
                    let inv = 1.0 / endangered.len() as f64;
                    endangered.iter().fold((0.0, 0.0), |(ax, ay), a| {
                        (ax + f64::from(a.x) * inv, ay + f64::from(a.y) * inv)
                    })
                }
                TACTICAL_JUMP_ABILITY => {
                    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                    let raw = if hp_frac <= 0.35 {
                        home_pos.map(|(hx, hy)| (f64::from(hx), f64::from(hy)))?
                    } else {
                        (start.0 + wdx, start.1 + wdy)
                    };
                    (
                        raw.0.clamp(f64::from(lo_x) + 2.0, f64::from(hi_x) - 2.0),
                        raw.1.clamp(f64::from(lo_y) + 2.0, f64::from(hi_y) - 2.0),
                    )
                }
                LIBERATOR_AG_ABILITY => {
                    // Center Defender mode circle over enemy workers (mineral-line centroid) when
                    // harassing a mineral line (`harass30-06`), and spatially de-overlap across
                    // `front_ctx.reserved_aoe_points` (4.0t spacing) so multiple Liberators cover
                    // distinct ground clusters instead of stacking identical circles (#585).
                    let overlaps_reserved = |pt: Point| {
                        front_ctx
                            .reserved_aoe_points
                            .iter()
                            .any(|&rp| distance_sq(pt, rp) < 16.0)
                    };
                    let clamp_to_range = |gp: Point| {
                        let d = distance_sq(start, gp).sqrt();
                        if d <= range {
                            gp
                        } else {
                            step(start, direction(start, gp), range)
                        }
                    };
                    let near_workers: Vec<&Unit> = local_enemies
                        .iter()
                        .copied()
                        .filter(|e| {
                            worker(e)
                                && !e.flying
                                && distance_sq(start, xy(e)) <= (range + 4.5).powi(2)
                        })
                        .collect();
                    let worker_pt = (!near_workers.is_empty()).then(|| {
                        let inv = 1.0 / near_workers.len() as f64;
                        let wc = near_workers.iter().fold((0.0, 0.0), |(ax, ay), w| {
                            (ax + f64::from(w.x) * inv, ay + f64::from(w.y) * inv)
                        });
                        clamp_to_range(wc)
                    });
                    let chosen_pt = if let Some(wp) = worker_pt.filter(|&p| !overlaps_reserved(p)) {
                        wp
                    } else {
                        let g = local_enemies
                            .iter()
                            .copied()
                            .filter(|e| {
                                !e.flying
                                    && distance_sq(start, xy(e)) <= (range + 4.0).powi(2)
                                    && !overlaps_reserved(clamp_to_range(xy(e)))
                            })
                            .min_by(|a, b| super::by_distance(start, a, b))?;
                        clamp_to_range(xy(g))
                    };
                    front_ctx.reserved_aoe_points.push(chosen_pt);
                    chosen_pt
                }
                SPAWN_LOCUSTS_ABILITY => {
                    let ep = xy(nearest);
                    let d = distance_sq(start, ep).sqrt();
                    if d <= range {
                        ep
                    } else {
                        step(start, direction(start, ep), range)
                    }
                }
                _ => {
                    // Other offensive ground/zone casts: target best enemy within cast_range.
                    let best_enemy = slot_enemies
                        .iter()
                        .take(K_ENEMIES)
                        .enumerate()
                        .filter(|(_, e)| distance_sq(start, xy(e)) <= (range + 2.0).powi(2))
                        .max_by(|(ia, ea), (ib, eb)| {
                            output.target_logits[*ia]
                                .total_cmp(&output.target_logits[*ib])
                                .then(eb.tag.cmp(&ea.tag))
                        })
                        .map(|(_, e)| *e)?;
                    let ep = xy(best_enemy);
                    let d = distance_sq(start, ep).sqrt();
                    if d <= range {
                        ep
                    } else {
                        step(start, direction(start, ep), range)
                    }
                }
            };
            let emitted_ability = if meta.base75689_api_id == TRANSPORT_UNLOAD_AT_ABILITY {
                match unit.kind {
                    54 => 396,
                    81 => 913,
                    893 => 1408,
                    _ => TRANSPORT_UNLOAD_AT_ABILITY,
                }
            } else if meta.base75689_api_id == STASIS_WARD_ABILITY {
                STASIS_WARD_EMIT_ABILITY
            } else {
                meta.base75689_api_id
            };
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: emitted_ability,
                target: Target::Point {
                    x: target_pt.0 as f32,
                    y: target_pt.1 as f32,
                },
                intent: Intent::Routine,
                move_dir: None,
            })
        }

        // 13: CastUnit
        13 => {
            if cast_cooldown_blocks(world, track) {
                return None;
            }
            let meta = best_unit?;
            let range = f64::from(meta.cast_range.max(4.0)) + 2.0;
            let r2 = range * range;
            if meta.base75689_api_id == REPAIR_ABILITY {
                let tgt = find_repair_target(world, data, unit)?;
                return Some(UnitDecision {
                    tag: unit.tag,
                    kind: unit.kind,
                    ability: REPAIR_ABILITY,
                    target: Target::Unit(tgt.tag),
                    intent: Intent::Routine,
                    move_dir: None,
                });
            }
            if meta.target_kind == "unit_ally" {
                let patient = match meta.base75689_api_id {
                    TRANSFUSE_ABILITY => choose_transfuse_patient(unit, data, local_allies, range)?,
                    TRANSPORT_LOAD_ABILITY => {
                        let free_space = unit.cargo_space_max - unit.cargo_space_taken;
                        local_allies
                            .iter()
                            .copied()
                            .filter(|a| {
                                !a.flying
                                    && !worker(a)
                                    && a.health > 0.0
                                    && a.shield <= 15.0
                                    && (a.health + a.shield)
                                        / (a.health_max + a.shield_max).max(1.0)
                                        <= 0.35
                                    && distance_sq(start, xy(a)) <= r2
                                    && data.units.get(&a.kind).is_some_and(|k| {
                                        !k.structure && unit_cargo_size(a.kind) <= free_space
                                    })
                            })
                            .min_by(|a, b| {
                                (a.health / a.health_max.max(1.0))
                                    .total_cmp(&(b.health / b.health_max.max(1.0)))
                                    .then(a.tag.cmp(&b.tag))
                            })?
                    }
                    BATTERY_OVERCHARGE_ABILITY => {
                        if !data.ability_available(BATTERY_OVERCHARGE_ABILITY) {
                            return None;
                        }
                        world
                            .allies
                            .values()
                            .filter(|b| {
                                b.kind == 1910
                                    && b.health > 0.0
                                    && b.progress >= 1.0
                                    && b.powered
                                    && !b.buffs.contains(&301)
                                    && distance_sq(start, xy(b)) <= 144.0
                                    && local_enemies
                                        .iter()
                                        .any(|e| distance_sq(xy(b), xy(e)) <= 121.0)
                            })
                            .min_by_key(|b| b.tag)?
                    }
                    VIPER_CONSUME_ABILITY => world
                        .allies
                        .values()
                        .filter(|b| {
                            b.health >= 450.0
                                && b.progress >= 1.0
                                && data
                                    .units
                                    .get(&b.kind)
                                    .is_some_and(|k| k.structure && k.race == 2)
                                && distance_sq(start, xy(b)) <= r2
                        })
                        .max_by(|a, b| a.health.total_cmp(&b.health).then(b.tag.cmp(&a.tag)))?,
                    _ => local_allies
                        .iter()
                        .copied()
                        .filter(|a| {
                            a.health > 0.0
                                && a.progress >= 0.999
                                && a.health + 15.0 < a.health_max
                                && distance_sq(start, xy(a)) <= r2
                        })
                        .min_by(|a, b| {
                            (a.health / a.health_max.max(1.0))
                                .total_cmp(&(b.health / b.health_max.max(1.0)))
                                .then(a.tag.cmp(&b.tag))
                        })?,
                };
                Some(UnitDecision {
                    tag: unit.tag,
                    kind: unit.kind,
                    ability: meta.base75689_api_id,
                    target: Target::Unit(patient.tag),
                    intent: Intent::Routine,
                    move_dir: None,
                })
            } else {
                let target_enemy = slot_enemies
                    .iter()
                    .take(K_ENEMIES)
                    .enumerate()
                    .filter(|(_, e)| {
                        let ek = data.units.get(&e.kind);
                        targetable(e)
                            && distance_sq(start, xy(e)) <= r2
                            && (meta.base75689_api_id != 140 || e.energy > 0.0)
                            && (meta.base75689_api_id != 2542 || e.flying)
                            && (meta.base75689_api_id != SNIPE_ABILITY
                                || snipe_target_valid(e, data))
                            && (meta.base75689_api_id != GRAVITON_BEAM_ABILITY
                                || (!e.flying
                                    && ek.is_some_and(|k| {
                                        !k.structure
                                            && !k.attributes.contains(&ATTR_MASSIVE)
                                            && !k.attributes.contains(&ATTR_HEROIC)
                                    })))
                            && (meta.base75689_api_id != ABDUCT_ABILITY
                                || ek.is_some_and(|k| {
                                    !k.structure && !k.attributes.contains(&ATTR_HEROIC)
                                }))
                            && (meta.base75689_api_id != NEURAL_PARASITE_ABILITY
                                || ((e.health_max + e.shield_max) >= 150.0
                                    && ek.is_some_and(|k| {
                                        !k.structure && !k.attributes.contains(&ATTR_HEROIC)
                                    })))
                            && (meta.base75689_api_id != INTERFERENCE_MATRIX_ABILITY
                                || (!worker(e)
                                    && ek.is_some_and(|k| {
                                        !k.structure
                                            && (k.attributes.contains(&ATTR_MECHANICAL)
                                                || k.attributes.contains(&ATTR_PSIONIC))
                                    })))
                            && (meta.base75689_api_id != ANTI_ARMOR_MISSILE_ABILITY
                                || (!e.buffs.contains(&280)
                                    && !front_ctx
                                        .reserved_aoe_points
                                        .iter()
                                        .any(|&rp| distance_sq(xy(e), rp) <= 9.0)
                                    && !local_allies
                                        .iter()
                                        .any(|a| distance_sq(xy(e), xy(a)) <= 8.1225)))
                            && (meta.base75689_api_id != 2542
                                || !front_ctx
                                    .reserved_aoe_points
                                    .iter()
                                    .any(|&rp| distance_sq(xy(e), rp) <= 9.0))
                            && (meta.base75689_api_id != YAMATO_CANNON_ABILITY
                                || (e.health + e.shield >= 100.0
                                    || matches!(e.kind, 23 | 66 | 99 | 130)))
                            && (meta.base75689_api_id != CAUSTIC_SPRAY_ABILITY
                                || ek.is_some_and(|k| k.structure))
                    })
                    .max_by(|(ia, ea), (ib, eb)| {
                        output.target_logits[*ia]
                            .total_cmp(&output.target_logits[*ib])
                            .then(eb.tag.cmp(&ea.tag))
                    })
                    .map(|(_, e)| *e)?;
                if matches!(meta.base75689_api_id, ANTI_ARMOR_MISSILE_ABILITY | 2542) {
                    front_ctx.reserved_aoe_points.push(xy(target_enemy));
                }
                Some(UnitDecision {
                    tag: unit.tag,
                    kind: unit.kind,
                    ability: meta.base75689_api_id,
                    target: Target::Unit(target_enemy.tag),
                    intent: Intent::Routine,
                    move_dir: None,
                })
            }
        }

        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    fn test_map(pathing: [u8; 32]) -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend(pathing);
        MapInfo::decode(&raw).unwrap()
    }

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            radius: 0.4,
            health: 45.0,
            health_max: 45.0,
            progress: 1.0,
            ..Default::default()
        }
    }

    #[test]
    fn clusters_separate_simultaneous_fronts_and_link_nearby_allies() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            499,
            UnitType {
                movement_speed: 4.13,
                food_required: 3.0,
                ..Default::default()
            },
        );
        world.allies.insert(1, unit(1, 48, 10.0, 10.0));
        world.allies.insert(2, unit(2, 499, 14.5, 10.0));
        world.enemies.insert(100, unit(100, 48, 22.0, 10.0));
        world.allies.insert(3, unit(3, 48, 100.0, 100.0));
        world.enemies.insert(101, unit(101, 48, 110.0, 100.0));
        world.allies.insert(4, unit(4, 48, 50.0, 50.0));

        let clusters = active_front_clusters(&world, &data, &[1, 2, 3, 4]);
        assert_eq!(clusters.len(), 2);
        assert_eq!(clusters[0].tags, vec![1, 2]);
        assert_eq!(clusters[1].tags, vec![3]);
    }

    #[test]
    fn angular_fan_finds_walkable_route_around_blocked_ray() {
        let mut pathing = [0xff; 32];
        pathing[8] &= !(1 << 1);
        let map = test_map(pathing);
        let world = World::default();
        let data = UnitData::default();
        let actor = unit(1, 48, 4.5, 4.5);
        let dest = resolve_move_destination(&world, &data, &map, &actor, 0.0, 2.0, &[]).unwrap();
        assert!(map.walkable((4.5, 4.5), dest));
        assert!((dest.1 - 4.5).abs() > 0.1);
    }

    #[test]
    fn batch_proposals_merges_compatible_squad_moves_and_keeps_opposing_separate() {
        let map = test_map([0xff; 32]);
        let mut world = World::default();
        world.allies.insert(1, unit(1, 48, 4.0, 4.0));
        world.allies.insert(2, unit(2, 48, 4.0, 5.0));
        world.allies.insert(3, unit(3, 48, 4.0, 6.0));
        let decisions = vec![
            UnitDecision {
                tag: 1,
                kind: 48,
                ability: MOVE,
                target: Target::Point { x: 2.0, y: 4.0 },
                intent: Intent::Routine,
                move_dir: Some((-1.0, 0.0)),
            },
            UnitDecision {
                tag: 2,
                kind: 48,
                ability: MOVE,
                target: Target::Point { x: 2.0, y: 5.0 },
                intent: Intent::Routine,
                move_dir: Some((-1.0, 0.0)),
            },
            UnitDecision {
                tag: 3,
                kind: 48,
                ability: MOVE,
                target: Target::Point { x: 6.0, y: 6.0 },
                intent: Intent::Routine,
                move_dir: Some((1.0, 0.0)),
            },
        ];
        let out = batch_proposals(&world, &map, decisions);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].tags, vec![1, 2]);
        assert_eq!(out[1].tags, vec![3]);
    }

    #[test]
    fn deterministic_sampling_is_repeatable() {
        let logits = [0.1, 1.5, 1.4, -0.5, 0.0];
        assert_eq!(deterministic_sample(&logits, 0.0, 42, 100, 7), 1);
        let a = deterministic_sample(&logits, 0.8, 42, 100, 7);
        let b = deterministic_sample(&logits, 0.8, 42, 100, 7);
        assert_eq!(a, b);
    }

    #[test]
    fn combat_policy_parsing_and_move_decoding_work() {
        assert_eq!(
            CombatPolicy::parse("default").unwrap(),
            CombatPolicy::Default
        );
        assert_eq!(
            CombatPolicy::parse("pro-imitation").unwrap(),
            CombatPolicy::ProImitation
        );
        assert_eq!(
            CombatPolicy::parse("pro-hybrid").unwrap(),
            CombatPolicy::ProHybrid
        );
        assert!(CombatPolicy::parse("bogus").is_err());

        let (dx, dy, stride) = decode_move_world(0.0, 1.0, 1.0, 1.0, 0.0);
        assert!(dx.abs() < 1e-6);
        assert!((dy - stride).abs() < 1e-6);
        assert!((stride - 1.0_f64.exp_m1()).abs() < 1e-6);
    }

    #[test]
    #[ignore = "requires MOTHMAN_PRO_GOLDEN_DIR pointing to pro_combat_v2.json + golden_vectors.json"]
    fn pro_combat_v2_golden_vectors_match_python_when_exported() {
        #[derive(Deserialize)]
        struct ExpectedForward {
            action_logits: Vec<f32>,
            move_params: Vec<f32>,
            target_logits: Vec<f32>,
            ability_logits: Vec<f32>,
            #[serde(default)]
            q_values: Option<Vec<f32>>,
            #[serde(default)]
            v_value: Option<f32>,
        }
        #[derive(Deserialize)]
        struct CombatCase {
            name: String,
            race_idx: usize,
            actor_kind_idx: usize,
            prev_orders: [usize; PREV_HISTORY_LEN],
            actor_feats: Vec<f32>,
            enemy_kind_idx: [usize; K_ENEMIES],
            enemy_mask: [f32; K_ENEMIES],
            enemy_feats: [[f32; ENEMY_FEAT_DIM]; K_ENEMIES],
            ally_kind_idx: [usize; K_ALLIES],
            ally_mask: [f32; K_ALLIES],
            ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
            expected_raw: ExpectedForward,
            expected_calibrated: ExpectedForward,
        }
        #[derive(Deserialize)]
        struct WorkerCase {
            name: String,
            enemy_kind_idx: usize,
            worker_feats: [f32; WORKER_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct WorkerV2Case {
            name: String,
            enemy_kind_idx: usize,
            worker_v2_feats: [f32; WORKER_V2_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct GoldenFile {
            schema: u32,
            name: String,
            combat_cases: Vec<CombatCase>,
            #[serde(default)]
            worker_cases: Vec<WorkerCase>,
            #[serde(default)]
            worker_v2_cases: Vec<WorkerV2Case>,
        }

        let dir = PathBuf::from(
            env::var_os("MOTHMAN_PRO_GOLDEN_DIR")
                .expect("MOTHMAN_PRO_GOLDEN_DIR must be set when running golden parity test"),
        );
        let model_path = dir.join("pro_combat_v2.json");
        let golden_path = dir.join("golden_vectors.json");
        let worker_v2_golden_path = dir.join("worker_v2_golden_vectors.json");
        assert!(
            model_path.is_file(),
            "missing model file at {}",
            model_path.display()
        );
        assert!(
            golden_path.is_file() || worker_v2_golden_path.is_file(),
            "missing golden_vectors.json or worker_v2_golden_vectors.json in {}",
            dir.display()
        );
        let bundle = ProCombatBundle::from_json_str(
            &std::fs::read_to_string(&model_path).expect("read pro_combat_v2.json"),
        )
        .expect("parse pro_combat_v2.json");
        let mut global_max_diff = 0.0_f32;
        let mut check_slice = |label: &str, field: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label}:{field} len mismatch");
            let max_diff = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            global_max_diff = global_max_diff.max(max_diff);
            assert!(
                max_diff < 1e-4,
                "{label}:{field} max_diff {max_diff} >= 1e-4 (actual={actual:?}, expected={expected:?})"
            );
        };
        let mut n_combat = 0usize;
        let mut n_worker = 0usize;
        let mut n_worker_v2 = 0usize;
        if golden_path.is_file() {
            let golden: GoldenFile = serde_json::from_str(
                &std::fs::read_to_string(&golden_path).expect("read golden_vectors.json"),
            )
            .expect("parse golden_vectors.json");
            assert_eq!(golden.schema, SCHEMA_VERSION);
            assert_eq!(golden.name, SCHEMA_NAME);
            assert!(golden.combat_cases.len() >= 10);
            n_combat = golden.combat_cases.len();
            n_worker = golden.worker_cases.len();
            n_worker_v2 += golden.worker_v2_cases.len();
            for case in &golden.combat_cases {
                let actor_feats: [f32; ACTOR_FEAT_DIM] = case
                    .actor_feats
                    .clone()
                    .try_into()
                    .expect("actor_feats len 42");
                let input = ForwardInput {
                    race_idx: case.race_idx,
                    actor_kind_idx: case.actor_kind_idx,
                    prev_orders: case.prev_orders,
                    actor_feats,
                    actor_feats_v4: [0.0; ACTOR_HAZARD_DIM_V4],
                    actor_feats_v5: [0.0; ACTOR_FIGHT_COND_DIM_V5],
                    enemy_kind_idx: case.enemy_kind_idx,
                    enemy_mask: case.enemy_mask,
                    enemy_feats: case.enemy_feats,
                    enemy_feats_v3: [[0.0; 2]; K_ENEMIES],
                    enemy_feats_v5: [[0.0; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES],
                    ally_kind_idx: case.ally_kind_idx,
                    ally_mask: case.ally_mask,
                    ally_feats: case.ally_feats,
                };
                let raw = bundle.forward(&input, false);
                check_slice(
                    &case.name,
                    "raw.action",
                    &raw.action_logits,
                    &case.expected_raw.action_logits,
                );
                check_slice(
                    &case.name,
                    "raw.move",
                    &raw.move_params,
                    &case.expected_raw.move_params,
                );
                check_slice(
                    &case.name,
                    "raw.target",
                    &raw.target_logits,
                    &case.expected_raw.target_logits,
                );
                check_slice(
                    &case.name,
                    "raw.ability",
                    &raw.ability_logits,
                    &case.expected_raw.ability_logits,
                );
                if let Some(exp_q) = &case.expected_raw.q_values {
                    let act_q = raw
                        .q_values
                        .as_ref()
                        .expect("expected_raw.q_values present but model lacks q_critic");
                    check_slice(&case.name, "raw.q_values", act_q, exp_q);
                }
                if let Some(exp_v) = case.expected_raw.v_value {
                    let act_v = raw
                        .v_value
                        .expect("expected_raw.v_value present but model lacks q_critic v_bins");
                    check_slice(&case.name, "raw.v_value", &[act_v], &[exp_v]);
                }
                let cal = bundle.forward(&input, true);
                check_slice(
                    &case.name,
                    "cal.action",
                    &cal.action_logits,
                    &case.expected_calibrated.action_logits,
                );
                check_slice(
                    &case.name,
                    "cal.move",
                    &cal.move_params,
                    &case.expected_calibrated.move_params,
                );
                check_slice(
                    &case.name,
                    "cal.target",
                    &cal.target_logits,
                    &case.expected_calibrated.target_logits,
                );
                check_slice(
                    &case.name,
                    "cal.ability",
                    &cal.ability_logits,
                    &case.expected_calibrated.ability_logits,
                );
                if let Some(exp_q) = &case.expected_calibrated.q_values {
                    let act_q = cal
                        .q_values
                        .as_ref()
                        .expect("expected_calibrated.q_values present but model lacks q_critic");
                    check_slice(&case.name, "cal.q_values", act_q, exp_q);
                }
                if let Some(exp_v) = case.expected_calibrated.v_value {
                    let act_v = cal.v_value.expect(
                        "expected_calibrated.v_value present but model lacks q_critic v_bins",
                    );
                    check_slice(&case.name, "cal.v_value", &[act_v], &[exp_v]);
                }
            }
            for wcase in &golden.worker_cases {
                let actual = bundle
                    .worker_forward(wcase.enemy_kind_idx, &wcase.worker_feats)
                    .expect("worker_policy present in bundle");
                check_slice(&wcase.name, "worker", &actual, &wcase.expected_logits);
            }
            for w2case in &golden.worker_v2_cases {
                let actual = bundle
                    .worker_v2_forward(w2case.enemy_kind_idx, &w2case.worker_v2_feats)
                    .expect("worker_policy_v2 present in bundle");
                check_slice(&w2case.name, "worker_v2", &actual, &w2case.expected_logits);
            }
        }
        if worker_v2_golden_path.is_file() {
            #[derive(Deserialize)]
            struct WorkerV2OnlyFile {
                worker_v2_cases: Vec<WorkerV2Case>,
            }
            let w2f: WorkerV2OnlyFile = serde_json::from_str(
                &std::fs::read_to_string(&worker_v2_golden_path)
                    .expect("read worker_v2_golden_vectors.json"),
            )
            .expect("parse worker_v2_golden_vectors.json");
            assert!(!w2f.worker_v2_cases.is_empty());
            n_worker_v2 += w2f.worker_v2_cases.len();
            for w2case in &w2f.worker_v2_cases {
                let actual = bundle
                    .worker_v2_forward(w2case.enemy_kind_idx, &w2case.worker_v2_feats)
                    .expect("worker_policy_v2 present in bundle");
                check_slice(&w2case.name, "worker_v2", &actual, &w2case.expected_logits);
            }
        }
        assert!(global_max_diff < 1e-4);
        eprintln!(
            "pro_combat_v2 golden parity: {} combat cases + {} worker cases + {} worker_v2 cases, max_abs_diff = {:.3e}",
            n_combat, n_worker, n_worker_v2, global_max_diff
        );
    }

    #[test]
    #[ignore = "requires MOTHMAN_PRO_V3_GOLDEN_DIR pointing to pro_combat_v3.json + golden_vectors.json"]
    fn pro_combat_v3_golden_vectors_match_python_when_exported() {
        #[derive(Deserialize)]
        struct ExpectedDecodedMove {
            bin_idx: usize,
            cos_local: f32,
            sin_local: f32,
            log_stride: f32,
            stride_tiles: f32,
            world_dx: f32,
            world_dy: f32,
        }
        #[derive(Deserialize)]
        struct ExpectedV3 {
            loops_used: usize,
            step_rels: Vec<f32>,
            cond_action_used: usize,
            action_logits_raw: Vec<f32>,
            action_logits_calibrated: Vec<f32>,
            move_bin_logits: Vec<f32>,
            move_off: Vec<f32>,
            decoded_move: ExpectedDecodedMove,
            target_logits: Vec<f32>,
            ability_logits: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
        }
        #[derive(Deserialize)]
        struct CombatCaseV3 {
            name: String,
            race_idx: usize,
            actor_kind_idx: usize,
            prev_orders: [usize; PREV_HISTORY_LEN],
            actor_feats: Vec<f32>,
            enemy_kind_idx: [usize; K_ENEMIES],
            enemy_mask: [f32; K_ENEMIES],
            enemy_feats: [[f32; ENEMY_FEAT_DIM_V3]; K_ENEMIES],
            ally_kind_idx: [usize; K_ALLIES],
            ally_mask: [f32; K_ALLIES],
            ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
            cond_action: usize,
            ux: f32,
            uy: f32,
            expected_fixed_max: ExpectedV3,
            expected_adaptive: ExpectedV3,
        }
        #[derive(Deserialize)]
        struct WorkerCaseV3 {
            name: String,
            enemy_kind_idx: usize,
            worker_feats: [f32; WORKER_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct WorkerV2CaseV3 {
            name: String,
            enemy_kind_idx: usize,
            worker_v2_feats: [f32; WORKER_V2_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct GoldenFileV3 {
            schema: u32,
            name: String,
            combat_cases: Vec<CombatCaseV3>,
            #[serde(default)]
            worker_cases: Vec<WorkerCaseV3>,
            #[serde(default)]
            worker_v2_cases: Vec<WorkerV2CaseV3>,
        }

        let dir = PathBuf::from(
            env::var_os("MOTHMAN_PRO_V3_GOLDEN_DIR")
                .expect("MOTHMAN_PRO_V3_GOLDEN_DIR must be set for v3 golden parity test"),
        );
        let model_path = dir.join("pro_combat_v3.json");
        let golden_path = dir.join("golden_vectors.json");
        let bundle = ProCombatBundle::from_json_str(
            &std::fs::read_to_string(&model_path).expect("read pro_combat_v3.json"),
        )
        .expect("parse pro_combat_v3.json");
        let golden: GoldenFileV3 = serde_json::from_str(
            &std::fs::read_to_string(&golden_path).expect("read golden_vectors.json"),
        )
        .expect("parse golden_vectors.json");
        assert_eq!(golden.schema, SCHEMA_VERSION_V3);
        assert_eq!(golden.name, SCHEMA_NAME_V3);
        assert_eq!(golden.combat_cases.len(), 20);

        let mut global_max_diff = 0.0_f32;
        let mut check_slice = |label: &str, field: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label}:{field} len mismatch");
            let max_diff = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            global_max_diff = global_max_diff.max(max_diff);
            assert!(
                max_diff < 1e-4,
                "{label}:{field} max_diff {max_diff} >= 1e-4"
            );
        };

        let mut early_exits = 0usize;
        for case in &golden.combat_cases {
            let actor_feats: [f32; ACTOR_FEAT_DIM] = case
                .actor_feats
                .clone()
                .try_into()
                .expect("actor_feats len 42");
            let mut ef_base = [[0.0_f32; ENEMY_FEAT_DIM]; K_ENEMIES];
            let mut ef_v3 = [[0.0_f32; 2]; K_ENEMIES];
            for k in 0..K_ENEMIES {
                ef_base[k].copy_from_slice(&case.enemy_feats[k][..ENEMY_FEAT_DIM]);
                ef_v3[k].copy_from_slice(&case.enemy_feats[k][ENEMY_FEAT_DIM..]);
            }
            let input = ForwardInput {
                race_idx: case.race_idx,
                actor_kind_idx: case.actor_kind_idx,
                prev_orders: case.prev_orders,
                actor_feats,
                actor_feats_v4: [0.0; ACTOR_HAZARD_DIM_V4],
                actor_feats_v5: [0.0; ACTOR_FIGHT_COND_DIM_V5],
                enemy_kind_idx: case.enemy_kind_idx,
                enemy_mask: case.enemy_mask,
                enemy_feats: ef_base,
                enemy_feats_v3: ef_v3,
                enemy_feats_v5: [[0.0; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES],
                ally_kind_idx: case.ally_kind_idx,
                ally_mask: case.ally_mask,
                ally_feats: case.ally_feats,
            };
            for (mode_label, adaptive, exp) in [
                ("fixed_max", false, &case.expected_fixed_max),
                ("adaptive", true, &case.expected_adaptive),
            ] {
                let tag = format!("{}:{mode_label}", case.name);
                let raw =
                    bundle.forward_with_options(&input, false, adaptive, Some(case.cond_action));
                let cal =
                    bundle.forward_with_options(&input, true, adaptive, Some(case.cond_action));
                assert_eq!(raw.loops_used, exp.loops_used, "{tag} loops_used mismatch");
                assert_eq!(
                    cal.loops_used, exp.loops_used,
                    "{tag} cal loops_used mismatch"
                );
                assert_eq!(raw.cond_action_used, Some(exp.cond_action_used));
                if adaptive && raw.loops_used < MAX_LOOPS_V3 {
                    early_exits += 1;
                }
                check_slice(&tag, "step_rels", &raw.step_rels, &exp.step_rels);
                check_slice(
                    &tag,
                    "action_raw",
                    &raw.action_logits,
                    &exp.action_logits_raw,
                );
                check_slice(
                    &tag,
                    "action_cal",
                    &cal.action_logits,
                    &exp.action_logits_calibrated,
                );
                check_slice(&tag, "target", &raw.target_logits, &exp.target_logits);
                check_slice(&tag, "ability", &raw.ability_logits, &exp.ability_logits);
                check_slice(
                    &tag,
                    "move_bin_logits",
                    &raw.move_bin_logits.expect("v3 move_bin_logits"),
                    &exp.move_bin_logits,
                );
                check_slice(
                    &tag,
                    "move_off",
                    &raw.move_off.expect("v3 move_off"),
                    &exp.move_off,
                );
                let dec = bundle
                    .decode_vq_move(&raw.h2, case.race_idx, case.cond_action, case.ux, case.uy)
                    .expect("decode_vq_move");
                assert_eq!(
                    dec.bin_idx, exp.decoded_move.bin_idx,
                    "{tag} bin_idx mismatch"
                );
                check_slice(
                    &tag,
                    "decoded_move",
                    &[
                        dec.cos_local,
                        dec.sin_local,
                        dec.log_stride,
                        dec.stride_tiles,
                        dec.world_dx,
                        dec.world_dy,
                    ],
                    &[
                        exp.decoded_move.cos_local,
                        exp.decoded_move.sin_local,
                        exp.decoded_move.log_stride,
                        exp.decoded_move.stride_tiles,
                        exp.decoded_move.world_dx,
                        exp.decoded_move.world_dy,
                    ],
                );
                check_slice(
                    &tag,
                    "q_values",
                    &raw.q_values.expect("v3 q_values"),
                    &exp.q_values,
                );
                check_slice(
                    &tag,
                    "v_value",
                    &[raw.v_value.expect("v3 v_value")],
                    &[exp.v_value],
                );
            }
        }
        for wcase in &golden.worker_cases {
            let actual = bundle
                .worker_forward(wcase.enemy_kind_idx, &wcase.worker_feats)
                .expect("worker_policy present");
            check_slice(&wcase.name, "worker", &actual, &wcase.expected_logits);
        }
        for w2case in &golden.worker_v2_cases {
            let actual = bundle
                .worker_v2_forward(w2case.enemy_kind_idx, &w2case.worker_v2_feats)
                .expect("worker_policy_v2 present");
            check_slice(&w2case.name, "worker_v2", &actual, &w2case.expected_logits);
        }
        assert!(global_max_diff < 1e-4);
        assert!(early_exits >= 1, "adaptive exit must trigger on easy cases");
        eprintln!(
            "pro_combat_v3 golden parity: {} combat cases (fixed+adaptive, {} early exits) + {} worker + {} worker_v2, max_abs_diff = {:.3e}",
            golden.combat_cases.len(),
            early_exits,
            golden.worker_cases.len(),
            golden.worker_v2_cases.len(),
            global_max_diff
        );
    }

    #[test]
    #[ignore = "requires MOTHMAN_PRO_V4_GOLDEN_DIR pointing to pro_combat_v4.json + golden_vectors.json"]
    fn pro_combat_v4_golden_vectors_match_python_when_exported() {
        #[derive(Deserialize)]
        struct ExpectedDecodedMove {
            bin_idx: usize,
            cos_local: f32,
            sin_local: f32,
            log_stride: f32,
            stride_tiles: f32,
            world_dx: f32,
            world_dy: f32,
        }
        #[derive(Deserialize)]
        struct ExpectedV4 {
            loops_used: usize,
            step_rels: Vec<f32>,
            cond_action_used: usize,
            action_logits_raw: Vec<f32>,
            action_logits_calibrated: Vec<f32>,
            move_bin_logits: Vec<f32>,
            move_off: Vec<f32>,
            decoded_move: ExpectedDecodedMove,
            target_logits: Vec<f32>,
            ability_logits: Vec<f32>,
            q_values: Vec<f32>,
            v_value: f32,
        }
        #[derive(Deserialize)]
        struct CombatCaseV4 {
            name: String,
            race_idx: usize,
            actor_kind_idx: usize,
            prev_orders: [usize; PREV_HISTORY_LEN],
            actor_feats: Vec<f32>,
            enemy_kind_idx: [usize; K_ENEMIES],
            enemy_mask: [f32; K_ENEMIES],
            enemy_feats: [[f32; ENEMY_FEAT_DIM_V3]; K_ENEMIES],
            ally_kind_idx: [usize; K_ALLIES],
            ally_mask: [f32; K_ALLIES],
            ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
            cond_action: usize,
            ux: f32,
            uy: f32,
            expected_fixed_max: ExpectedV4,
            expected_adaptive: ExpectedV4,
        }
        #[derive(Deserialize)]
        struct WorkerCaseV4 {
            name: String,
            enemy_kind_idx: usize,
            worker_feats: [f32; WORKER_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct WorkerV2CaseV4 {
            name: String,
            enemy_kind_idx: usize,
            worker_v2_feats: [f32; WORKER_V2_FEAT_DIM],
            expected_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct GoldenFileV4 {
            schema: u32,
            name: String,
            combat_cases: Vec<CombatCaseV4>,
            #[serde(default)]
            worker_cases: Vec<WorkerCaseV4>,
            #[serde(default)]
            worker_v2_cases: Vec<WorkerV2CaseV4>,
        }

        let dir = PathBuf::from(
            env::var_os("MOTHMAN_PRO_V4_GOLDEN_DIR")
                .expect("MOTHMAN_PRO_V4_GOLDEN_DIR must be set for v4 golden parity test"),
        );
        let model_path = dir.join("pro_combat_v4.json");
        let golden_path = dir.join("golden_vectors.json");
        let bundle = ProCombatBundle::from_json_str(
            &std::fs::read_to_string(&model_path).expect("read pro_combat_v4.json"),
        )
        .expect("parse pro_combat_v4.json");
        let golden: GoldenFileV4 = serde_json::from_str(
            &std::fs::read_to_string(&golden_path).expect("read golden_vectors.json"),
        )
        .expect("parse golden_vectors.json");
        assert_eq!(golden.schema, SCHEMA_VERSION_V4);
        assert_eq!(golden.name, SCHEMA_NAME_V4);
        assert_eq!(golden.combat_cases.len(), 23);

        let mut global_max_diff = 0.0_f32;
        let mut check_slice = |label: &str, field: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label}:{field} len mismatch");
            let max_diff = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            global_max_diff = global_max_diff.max(max_diff);
            assert!(
                max_diff < 1e-4,
                "{label}:{field} max_diff {max_diff} >= 1e-4"
            );
        };

        let mut early_exits = 0usize;
        for case in &golden.combat_cases {
            assert_eq!(
                case.actor_feats.len(),
                ACTOR_FEAT_DIM_V4,
                "{} actor_feats must have len 50",
                case.name
            );
            let mut actor_feats = [0.0_f32; ACTOR_FEAT_DIM];
            let mut actor_feats_v4 = [0.0_f32; ACTOR_HAZARD_DIM_V4];
            actor_feats.copy_from_slice(&case.actor_feats[..ACTOR_FEAT_DIM]);
            actor_feats_v4.copy_from_slice(&case.actor_feats[ACTOR_FEAT_DIM..]);
            let mut ef_base = [[0.0_f32; ENEMY_FEAT_DIM]; K_ENEMIES];
            let mut ef_v3 = [[0.0_f32; 2]; K_ENEMIES];
            for k in 0..K_ENEMIES {
                ef_base[k].copy_from_slice(&case.enemy_feats[k][..ENEMY_FEAT_DIM]);
                ef_v3[k].copy_from_slice(&case.enemy_feats[k][ENEMY_FEAT_DIM..]);
            }
            let input = ForwardInput {
                race_idx: case.race_idx,
                actor_kind_idx: case.actor_kind_idx,
                prev_orders: case.prev_orders,
                actor_feats,
                actor_feats_v4,
                actor_feats_v5: [0.0; ACTOR_FIGHT_COND_DIM_V5],
                enemy_kind_idx: case.enemy_kind_idx,
                enemy_mask: case.enemy_mask,
                enemy_feats: ef_base,
                enemy_feats_v3: ef_v3,
                enemy_feats_v5: [[0.0; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES],
                ally_kind_idx: case.ally_kind_idx,
                ally_mask: case.ally_mask,
                ally_feats: case.ally_feats,
            };
            for (mode_label, adaptive, exp) in [
                ("fixed_max", false, &case.expected_fixed_max),
                ("adaptive", true, &case.expected_adaptive),
            ] {
                let tag = format!("{}:{mode_label}", case.name);
                let raw =
                    bundle.forward_with_options(&input, false, adaptive, Some(case.cond_action));
                let cal =
                    bundle.forward_with_options(&input, true, adaptive, Some(case.cond_action));
                assert_eq!(raw.loops_used, exp.loops_used, "{tag} loops_used mismatch");
                assert_eq!(
                    cal.loops_used, exp.loops_used,
                    "{tag} cal loops_used mismatch"
                );
                assert_eq!(raw.cond_action_used, Some(exp.cond_action_used));
                if adaptive && raw.loops_used < MAX_LOOPS_V3 {
                    early_exits += 1;
                }
                check_slice(&tag, "step_rels", &raw.step_rels, &exp.step_rels);
                check_slice(
                    &tag,
                    "action_raw",
                    &raw.action_logits,
                    &exp.action_logits_raw,
                );
                check_slice(
                    &tag,
                    "action_cal",
                    &cal.action_logits,
                    &exp.action_logits_calibrated,
                );
                check_slice(&tag, "target", &raw.target_logits, &exp.target_logits);
                check_slice(&tag, "ability", &raw.ability_logits, &exp.ability_logits);
                check_slice(
                    &tag,
                    "move_bin_logits",
                    &raw.move_bin_logits.expect("v4 move_bin_logits"),
                    &exp.move_bin_logits,
                );
                check_slice(
                    &tag,
                    "move_off",
                    &raw.move_off.expect("v4 move_off"),
                    &exp.move_off,
                );
                let dec = bundle
                    .decode_vq_move(&raw.h2, case.race_idx, case.cond_action, case.ux, case.uy)
                    .expect("decode_vq_move");
                assert_eq!(
                    dec.bin_idx, exp.decoded_move.bin_idx,
                    "{tag} bin_idx mismatch"
                );
                check_slice(
                    &tag,
                    "decoded_move",
                    &[
                        dec.cos_local,
                        dec.sin_local,
                        dec.log_stride,
                        dec.stride_tiles,
                        dec.world_dx,
                        dec.world_dy,
                    ],
                    &[
                        exp.decoded_move.cos_local,
                        exp.decoded_move.sin_local,
                        exp.decoded_move.log_stride,
                        exp.decoded_move.stride_tiles,
                        exp.decoded_move.world_dx,
                        exp.decoded_move.world_dy,
                    ],
                );
                check_slice(
                    &tag,
                    "q_values",
                    &raw.q_values.expect("v4 q_values"),
                    &exp.q_values,
                );
                check_slice(
                    &tag,
                    "v_value",
                    &[raw.v_value.expect("v4 v_value")],
                    &[exp.v_value],
                );
            }
        }
        for wcase in &golden.worker_cases {
            let actual = bundle
                .worker_forward(wcase.enemy_kind_idx, &wcase.worker_feats)
                .expect("worker_policy present");
            check_slice(&wcase.name, "worker", &actual, &wcase.expected_logits);
        }
        for w2case in &golden.worker_v2_cases {
            let actual = bundle
                .worker_v2_forward(w2case.enemy_kind_idx, &w2case.worker_v2_feats)
                .expect("worker_policy_v2 present");
            check_slice(&w2case.name, "worker_v2", &actual, &w2case.expected_logits);
        }
        assert!(global_max_diff < 1e-4);
        assert!(early_exits >= 1, "adaptive exit must trigger on easy cases");
        eprintln!(
            "pro_combat_v4 golden parity: {} combat cases (fixed+adaptive, {} early exits) + {} worker + {} worker_v2, max_abs_diff = {:.3e}",
            golden.combat_cases.len(),
            early_exits,
            golden.worker_cases.len(),
            golden.worker_v2_cases.len(),
            global_max_diff
        );
    }

    #[cfg(feature = "pro-sparring")]
    #[test]
    #[ignore = "requires embedded weights or MOTHMAN_PRO_WEIGHTS"]
    fn embedded_pro_combat_v2_plans_front_and_workers_across_races() {
        let mut state = ProPolicyState::default();
        let weights_path = env::var_os("MOTHMAN_PRO_WEIGHTS")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        state
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProImitation,
                weights_path,
                log_path: None,
                temperature: 0.0,
                seed: 7,
            })
            .expect("configure embedded or MOTHMAN_PRO_WEIGHTS pro_combat_v2 bundle");
        assert!(state.logger.is_none());
        assert!(state.has_model());
        assert!(state.weights_sha256().is_some_and(|s| s.len() == 64));
        assert!(state.has_worker_policy());

        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, range, speed) in &[
            (48, 1, 5.0, 3.15),  // Marine
            (74, 3, 6.0, 4.13),  // Stalker
            (105, 2, 0.1, 4.13), // Zergling
            (110, 2, 4.0, 3.15), // Roach
            (45, 1, 0.1, 3.94),  // SCV
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    movement_speed: speed,
                    ground_range: range,
                    air_range: if id == 48 || id == 74 { range } else { 0.0 },
                    food_required: 1.0,
                    ..Default::default()
                },
            );
        }

        // Equal-range Stalker vs Stalker mirror at cooldown == 0.0: verify policy runs cleanly.
        let mut world = World {
            tick: 120,
            ..World::default()
        };
        let mut s1 = unit(1, 74, 6.0, 8.0);
        s1.health = 80.0;
        s1.health_max = 80.0;
        s1.shield = 80.0;
        s1.shield_max = 80.0;
        let mut s2 = unit(2, 74, 6.5, 9.0);
        s2.health = 80.0;
        s2.health_max = 80.0;
        s2.shield = 80.0;
        s2.shield_max = 80.0;
        let scv = unit(3, 45, 4.0, 8.0);
        world.allies.insert(1, s1);
        world.allies.insert(2, s2);
        world.allies.insert(3, scv);

        let mut e1 = unit(101, 74, 11.0, 8.0);
        e1.health = 80.0;
        e1.health_max = 80.0;
        e1.shield = 80.0;
        e1.shield_max = 80.0;
        let mut e2 = unit(102, 105, 6.0, 8.5);
        e2.health = 35.0;
        e2.health_max = 35.0;
        world.enemies.insert(101, e1);
        world.enemies.insert(102, e2);

        state.observe(&world);
        let frame = FramePerception::new(&world);
        let proposals = state.plan_front(&frame, &data, &map, &[1, 2], &[], false);
        assert!(
            proposals.iter().all(|p| !p.tags.is_empty()),
            "proposals must have non-empty tags"
        );
        let worker_proposals = state.plan_workers(&world, &data, &map, &[]);
        assert!(
            worker_proposals.iter().all(|p| p.tags == vec![3]),
            "worker proposals must target threatened SCV only"
        );
    }

    #[test]
    fn v21_legality_dedup_mixed_batching_throttle_and_shade_steering() {
        let map = test_map([0xff; 32]);
        let mut world = World {
            tick: 240,
            ..World::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            51,
            UnitType {
                movement_speed: 3.15,
                ground_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                ground_range: 0.0,
                air_range: 0.0,
                ..Default::default()
            },
        );
        data.units.insert(
            32,
            UnitType {
                movement_speed: 0.0,
                ground_range: 13.0,
                ..Default::default()
            },
        );
        data.units.insert(
            33,
            UnitType {
                movement_speed: 3.15,
                ground_range: 7.0,
                ..Default::default()
            },
        );

        // 1. Mixed-army batching merges Marine (48) + Marauder (51) within 8t moving same direction
        //    even if their unit-relative target points are > 2.5 tiles apart.
        world.allies.insert(1, unit(1, 48, 3.0, 4.0));
        world.allies.insert(2, unit(2, 51, 3.0, 9.0));
        let mixed = batch_proposals(
            &world,
            &map,
            vec![
                UnitDecision {
                    tag: 1,
                    kind: 48,
                    ability: ATTACK,
                    target: Target::Point { x: 10.0, y: 4.0 },
                    intent: Intent::Routine,
                    move_dir: Some((1.0, 0.0)),
                },
                UnitDecision {
                    tag: 2,
                    kind: 51,
                    ability: ATTACK,
                    target: Target::Point { x: 10.0, y: 9.0 },
                    intent: Intent::Routine,
                    move_dir: Some((1.0, 0.0)),
                },
            ],
        );
        assert_eq!(mixed.len(), 1);
        assert_eq!(mixed[0].tags, vec![1, 2]);

        // 2. Order-persistence dedup inspects ALL unit.orders (auto-acquired target at orders[0]
        //    with AttackPoint at orders[1] still deduplicates).
        let mut adept = unit(10, 311, 5.0, 5.0);
        adept.orders = vec![Order::unit(ATTACK, 999), Order::point(ATTACK, 12.0, 5.0)];
        assert!(has_equivalent_active_order(
            &adept,
            ATTACK,
            Target::Point { x: 13.5, y: 5.5 }
        ));
        assert!(!has_equivalent_active_order(
            &adept,
            ATTACK,
            Target::Point { x: 1.0, y: 5.0 }
        ));

        // 3. Routine cadence cooldown: T=0 uses 16t/14t; T>0 uses 24t/20t (bypassed by idle/low-HP).
        let greedy_cadence = Cadence::for_temperature(0.0);
        let stoch_cadence = Cadence::for_temperature(0.7);
        assert_eq!(greedy_cadence.epoch_loops, 20);
        assert_eq!(greedy_cadence.same_ability_cooldown, 16);
        assert_eq!(greedy_cadence.switch_cooldown, 14);
        assert_eq!(greedy_cadence.max_routine_per_front, 2);
        assert_eq!(stoch_cadence.epoch_loops, 32);
        assert_eq!(stoch_cadence.same_ability_cooldown, 24);
        assert_eq!(stoch_cadence.switch_cooldown, 20);
        assert_eq!(stoch_cadence.max_routine_per_front, 1);

        // dt = 14 (240 - 226): allows greedy switch (14 >= 14), blocks greedy same (14 < 16) and stoch switch (14 < 20).
        let track = UnitTrack {
            last_routine_tick: Some(226),
            last_routine_ability: Some(ATTACK),
            ..Default::default()
        };
        assert!(routine_cooldown_blocks(
            &world,
            &adept,
            Some(&track),
            ATTACK,
            false,
            greedy_cadence,
        ));
        assert!(!routine_cooldown_blocks(
            &world,
            &adept,
            Some(&track),
            MOVE,
            false,
            greedy_cadence,
        ));
        assert!(routine_cooldown_blocks(
            &world,
            &adept,
            Some(&track),
            MOVE,
            false,
            stoch_cadence,
        ));
        assert!(!routine_cooldown_blocks(
            &world,
            &adept,
            Some(&track),
            ATTACK,
            true,
            stoch_cadence,
        ));
        let idle = unit(11, 311, 5.0, 5.0);
        assert!(!routine_cooldown_blocks(
            &world,
            &idle,
            Some(&track),
            ATTACK,
            false,
            stoch_cadence,
        ));

        // 4. Legality predicates: morphing tank, sieged tank, zero-weapon Medivac.
        let mut morphing_tank = unit(20, 33, 6.0, 6.0);
        morphing_tank.orders.push(Order::none(388));
        assert!(is_morphing(&morphing_tank));
        let sieged = unit(21, 32, 6.0, 6.0);
        assert!(is_immobile_deployed(&sieged, &data.units[&32]));
        let medivac = unit(22, 54, 6.0, 6.0);
        assert!(is_zero_weapon_caster(&medivac, &data.units[&54]));

        // 5. Per-front throttle keeps ALL spells and escapes, caps routine proposals to 2 largest.
        let throttled = throttle_front_proposals(
            vec![
                super::super::Proposal {
                    tags: vec![1],
                    order: Order::unit(2714, 500), // Snipe spell
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![2],
                    order: Order::point(MOVE, 1.0, 1.0),
                    intent: Intent::Escape,
                },
                super::super::Proposal {
                    tags: vec![3],
                    order: Order::point(MOVE, 2.0, 2.0),
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![4, 5, 6],
                    order: Order::point(ATTACK, 8.0, 8.0),
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![7, 8],
                    order: Order::point(MOVE, 9.0, 9.0),
                    intent: Intent::Routine,
                },
            ],
            greedy_cadence.max_routine_per_front,
        );
        assert_eq!(throttled.len(), 4); // 1 spell + 1 escape + 2 largest routine squads
        assert_eq!(throttled[0].order.ability, 2714);
        assert_eq!(throttled[1].intent, Intent::Escape);
        assert_eq!(throttled[2].tags, vec![4, 5, 6]);
        assert_eq!(throttled[3].tags, vec![7, 8]);
        let stoch_throttled =
            throttle_front_proposals(throttled.clone(), stoch_cadence.max_routine_per_front);
        assert_eq!(stoch_throttled.len(), 3); // 1 spell + 1 escape + 1 largest routine squad

        // 6. Adept Shade (801) steers directly toward enemy workers.
        let shade = unit(30, ADEPT_SHADE_KIND, 4.0, 4.0);
        let drone1 = unit(200, 104, 12.0, 10.0);
        let drone2 = unit(201, 104, 14.0, 10.0);
        let queen = unit(202, 126, 7.0, 5.0);
        let shade_dec =
            steer_adept_shade(&world, &map, &shade, &[&queen, &drone1, &drone2], None).unwrap();
        assert_eq!(shade_dec.ability, MOVE);
        match shade_dec.target {
            Target::Point { x, y } => {
                assert!((x - 13.0).abs() < 0.1 && (y - 10.0).abs() < 0.1);
            }
            other => panic!("expected MOVE to worker centroid, got {other:?}"),
        }

        // 7. v2.1.1: is_immobile_unit catches burrowed WidowMine (500), Lurker (503),
        //    SiegedTank (32), WarpPrismPhasing (136), and any is_burrowed flag.
        let mut burrowed_mine = unit(40, 500, 6.0, 6.0);
        burrowed_mine.is_burrowed = true;
        let mut burrowed_lurker = unit(41, 503, 6.0, 6.0);
        burrowed_lurker.is_burrowed = true;
        let phasing_prism = unit(42, 136, 6.0, 6.0);
        assert!(is_immobile_unit(&burrowed_mine, &data));
        assert!(is_immobile_unit(&burrowed_lurker, &data));
        assert!(is_immobile_unit(&sieged, &data));
        assert!(is_immobile_unit(&phasing_prism, &data));
        assert!(is_immobile_unit(&morphing_tank, &data));
        assert!(!is_immobile_unit(&medivac, &data));

        // 8. v2.1.1: distant cross-map route (>20t from unit & enemy) triggers immediate break-off
        //    and does NOT deduplicate against a local front AttackPoint in the same rough direction.
        let mut zealot = unit(50, 73, 84.0, 90.0);
        zealot.orders.push(Order::point(ATTACK, 131.9, 26.0));
        let local_ling = unit(300, 105, 92.0, 86.0);
        assert!(has_distant_route_order(&zealot, &local_ling));
        assert!(!has_equivalent_active_order(
            &zealot,
            ATTACK,
            Target::Point { x: 92.0, y: 86.0 }
        ));

        // 9. v2.1.1: 20-loop decision epoch keeps correlated sampling steady within an epoch.
        let logits = [0.4, 0.5, 0.6, 0.3, 0.55, 0.45];
        let e1 = deterministic_sample(&logits, 0.7, 101, 200 / SAMPLE_EPOCH_LOOPS, 999);
        let e2 = deterministic_sample(&logits, 0.7, 101, 204 / SAMPLE_EPOCH_LOOPS, 999);
        let e3 = deterministic_sample(&logits, 0.7, 101, 216 / SAMPLE_EPOCH_LOOPS, 999);
        assert_eq!(e1, e2);
        assert_eq!(e2, e3);
    }

    fn zero_linear(out_dim: usize, in_dim: usize, bias: Vec<f32>) -> LinearLayer {
        assert_eq!(bias.len(), out_dim);
        LinearLayer {
            w: vec![vec![0.0_f32; in_dim]; out_dim],
            b: bias,
        }
    }

    fn synthetic_test_bundle(
        action_bias: [f32; NUM_ACTIONS],
        worker_v2_bias: Option<[f32; NUM_WORKER_V2_ACTIONS]>,
    ) -> ProCombatBundle {
        let unit_ids = vec![
            0, 45, 48, 49, 50, 51, 54, 73, 74, 75, 76, 77, 84, 104, 105, 107, 109, 110, 111, 112,
            126, 311,
        ];
        let unit_props = unit_ids
            .iter()
            .map(|&id| match id {
                45 | 84 | 104 => [0.1, 0.0, 0.5, 0.2, 0.0, 1.0, 0.0, 0.0],
                112 => [0.0, 6.0, 0.6, 0.5, 1.0, 0.0, 0.0, 0.0],
                _ => [5.0, 5.0, 0.5, 0.4, 0.0, 0.0, 0.0, 0.0],
            })
            .collect::<Vec<_>>();
        let mut abilities = Vec::with_capacity(NUM_ABILITIES);
        for idx in 0..NUM_ABILITIES {
            let (name, target_kind, api, actors, range, energy, upgrade) = match idx {
                0 => ("Stimpack", "none", 3675, vec![48, 51], 0.0, 0, 15),
                1 => ("Snipe", "unit_enemy", 2714, vec![50], 10.0, 50, 0),
                2 => ("PsiStorm", "point", 1036, vec![75], 9.0, 75, 52),
                3 => ("FungalGrowth", "point", 74, vec![111], 10.0, 75, 0),
                4 => ("Transfuse", "unit_ally", 1664, vec![126], 7.0, 50, 0),
                5 => ("KD8Charge", "point", 2588, vec![49], 5.0, 0, 0),
                6 => ("AdeptShade", "point", 2544, vec![311], 14.0, 0, 0),
                7 => ("CorrosiveBile", "point", 2338, vec![688], 9.0, 0, 0),
                13 => ("Blink", "point", 3687, vec![74], 8.0, 0, 87),
                _ => ("Placeholder", "none", 9000 + idx as u32, vec![], 0.0, 0, 0),
            };
            abilities.push(AbilityMeta {
                index: idx,
                name: name.to_string(),
                target_kind: target_kind.to_string(),
                base75689_api_id: api,
                actor_unit_ids: actors,
                cast_range: range,
                energy_cost: energy,
                upgrade_id: upgrade,
            });
        }
        let fused_dim = UNIT_EMB_DIM
            + PREV_HISTORY_LEN * PREV_EMB_DIM
            + ACTOR_FEAT_DIM
            + 2 * ENEMY_HIDDEN_DIM
            + 2 * ALLY_HIDDEN_DIM;
        let weights = ModelWeights {
            unit_emb: vec![vec![0.0_f32; UNIT_EMB_DIM]; unit_ids.len()],
            prev_emb: vec![vec![0.0_f32; PREV_EMB_DIM]; NUM_ACTIONS + 1],
            enemy_fc1: zero_linear(
                ENEMY_HIDDEN_DIM,
                UNIT_EMB_DIM + ENEMY_FEAT_DIM,
                vec![0.0; ENEMY_HIDDEN_DIM],
            ),
            enemy_fc2: zero_linear(
                ENEMY_HIDDEN_DIM,
                ENEMY_HIDDEN_DIM,
                vec![0.0; ENEMY_HIDDEN_DIM],
            ),
            ally_fc1: zero_linear(
                ALLY_HIDDEN_DIM,
                UNIT_EMB_DIM + ALLY_FEAT_DIM,
                vec![0.0; ALLY_HIDDEN_DIM],
            ),
            fc0: zero_linear(BACKBONE_DIM, fused_dim, vec![0.0; BACKBONE_DIM]),
            ln0: LayerNormParams {
                w: vec![1.0; BACKBONE_DIM],
                b: vec![0.0; BACKBONE_DIM],
            },
            fc1: Some(zero_linear(
                BACKBONE_DIM,
                BACKBONE_DIM,
                vec![0.0; BACKBONE_DIM],
            )),
            ln1: Some(LayerNormParams {
                w: vec![1.0; BACKBONE_DIM],
                b: vec![0.0; BACKBONE_DIM],
            }),
            mat: None,
            core_ln: None,
            core_fc1: None,
            core_fc2: None,
            step_emb: None,
            fc2: zero_linear(HEAD_HIDDEN_DIM, BACKBONE_DIM, vec![0.0; HEAD_HIDDEN_DIM]),
            action_heads: [
                zero_linear(NUM_ACTIONS, HEAD_HIDDEN_DIM, action_bias.to_vec()),
                zero_linear(NUM_ACTIONS, HEAD_HIDDEN_DIM, action_bias.to_vec()),
                zero_linear(NUM_ACTIONS, HEAD_HIDDEN_DIM, action_bias.to_vec()),
            ],
            move_heads: Some([
                zero_linear(3, HEAD_HIDDEN_DIM, vec![1.0, 0.0, 1.0]),
                zero_linear(3, HEAD_HIDDEN_DIM, vec![1.0, 0.0, 1.0]),
                zero_linear(3, HEAD_HIDDEN_DIM, vec![1.0, 0.0, 1.0]),
            ]),
            act_cond_emb: None,
            mv_cond_fc: None,
            mv_cond_ln: None,
            move_bin_heads: None,
            move_off_head: None,
            target_q: zero_linear(
                ENEMY_HIDDEN_DIM,
                HEAD_HIDDEN_DIM,
                vec![0.0; ENEMY_HIDDEN_DIM],
            ),
            target_k: zero_linear(
                ENEMY_HIDDEN_DIM,
                ENEMY_HIDDEN_DIM,
                vec![0.0; ENEMY_HIDDEN_DIM],
            ),
            target_b: zero_linear(1, ENEMY_HIDDEN_DIM, vec![0.0]),
            ability_head: zero_linear(NUM_ABILITIES, HEAD_HIDDEN_DIM, vec![0.0; NUM_ABILITIES]),
        };
        let worker_policy = Some(WorkerPolicyWeights {
            fc1: zero_linear(
                WORKER_HIDDEN_DIM,
                UNIT_EMB_DIM + WORKER_FEAT_DIM,
                vec![0.0; WORKER_HIDDEN_DIM],
            ),
            fc2: zero_linear(
                WORKER_HIDDEN_DIM,
                WORKER_HIDDEN_DIM,
                vec![0.0; WORKER_HIDDEN_DIM],
            ),
            out: zero_linear(
                NUM_WORKER_ACTIONS,
                WORKER_HIDDEN_DIM,
                vec![0.0, 0.0, 1.0, 0.0, 0.0],
            ),
        });
        let worker_policy_v2 = worker_v2_bias.map(|bias| WorkerPolicyV2Weights {
            fc1: zero_linear(
                WORKER_V2_H1_DIM,
                UNIT_EMB_DIM + WORKER_V2_FEAT_DIM,
                vec![0.0; WORKER_V2_H1_DIM],
            ),
            fc2: zero_linear(
                WORKER_V2_H2_DIM,
                WORKER_V2_H1_DIM,
                vec![0.0; WORKER_V2_H2_DIM],
            ),
            out: zero_linear(NUM_WORKER_V2_ACTIONS, WORKER_V2_H2_DIM, bias.to_vec()),
        });
        let bundle = ProCombatBundle {
            schema: SCHEMA_VERSION,
            name: SCHEMA_NAME.to_string(),
            ln_eps: LN_EPS,
            actor_feat_dim: Some(ACTOR_FEAT_DIM),
            enemy_feat_dim: Some(ENEMY_FEAT_DIM),
            dims: None,
            adaptive_exit: None,
            vq_codebook: None,
            enemy_slot_policy: None,
            high_threat_unit_ids: Vec::new(),
            unit_ids,
            unit_props,
            abilities,
            calibration: BTreeMap::new(),
            spell_thresholds: BTreeMap::new(),
            weights,
            worker_policy,
            worker_policy_v2,
            q_critic: None,
            q_rerank: None,
        };
        bundle.validate().expect("synthetic bundle valid");
        bundle
    }

    fn state_with_synthetic_bundle(
        policy: CombatPolicy,
        seed: u64,
        log_path: Option<PathBuf>,
        action_bias: [f32; NUM_ACTIONS],
        worker_v2_bias: Option<[f32; NUM_WORKER_V2_ACTIONS]>,
    ) -> ProPolicyState {
        let logger = log_path.as_ref().map(|p| {
            let file = OpenOptions::new()
                .create(true)
                .append(true)
                .open(p)
                .expect("open test trajectory log");
            Mutex::new(BufWriter::with_capacity(64 * 1024, file))
        });
        ProPolicyState {
            config: ProPolicyConfig {
                policy,
                weights_path: None,
                log_path,
                temperature: 0.0,
                seed,
            },
            q_beta_override: None,
            model: Some(Arc::new(synthetic_test_bundle(action_bias, worker_v2_bias))),
            weights_sha256: Some(sha256_hex(b"synthetic-test-bundle")),
            logger,
            tracks: HashMap::new(),
            recent_aoe_casts: Vec::new(),
            hazard_effect_births: BTreeMap::new(),
            hazard_unit_births: BTreeMap::new(),
            ..ProPolicyState::default()
        }
    }

    #[test]
    fn trajectory_logger_schema_zero_overhead_and_pro_hybrid_tactical_overlays() {
        let mut atk_bias = [0.0_f32; NUM_ACTIONS];
        atk_bias[1] = 2.0; // AttackPointNear
        // 1. Zero-overhead when log_path is None.
        let quiet = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 11, None, atk_bias, None);
        assert!(quiet.logger.is_none());

        // 2. Opt-in JSONL logger writes exact combat + worker schema with live slots populated.
        let tmp_log = std::env::temp_dir().join(format!(
            "mothman_pro_traj_test_{}.jsonl",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&tmp_log);

        let mut state = state_with_synthetic_bundle(
            CombatPolicy::ProHybrid,
            11,
            Some(tmp_log.clone()),
            atk_bias,
            None,
        );
        assert!(state.logger.is_some());

        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, range, speed) in &[
            (74, 3, 6.0, 4.13),  // Stalker
            (73, 3, 0.1, 3.15),  // Zealot
            (110, 2, 4.0, 3.15), // Roach
            (45, 1, 0.1, 3.94),  // SCV
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    movement_speed: speed,
                    ground_range: range,
                    air_range: if id == 74 { range } else { 0.0 },
                    food_required: 1.0,
                    ..Default::default()
                },
            );
        }

        let mut world = World {
            tick: 240,
            ..World::default()
        };
        world.upgrades.push(87); // Blink researched
        // Wounded Stalker (exposed to Roach at 4t, reloading cd=16.0, shield=5 <= 15, hp=50 < 80,
        // hp_frac=0.344 <= 0.45) -> ProHybrid triggers short-stride defensive Blink rescue.
        let mut wounded_stalker = unit(1, 74, 8.0, 8.0);
        wounded_stalker.health = 50.0;
        wounded_stalker.health_max = 80.0;
        wounded_stalker.shield = 5.0;
        wounded_stalker.shield_max = 80.0;
        wounded_stalker.cooldown = 16.0;
        wounded_stalker.ready = Some(vec![3687]);
        // Healthy Stalker with ready weapon (cd=0.0) in reach of a wounded enemy Roach -> ProHybrid focus-finishes.
        let mut healthy_stalker = unit(2, 74, 7.5, 9.0);
        healthy_stalker.health = 80.0;
        healthy_stalker.health_max = 80.0;
        healthy_stalker.shield = 80.0;
        healthy_stalker.shield_max = 80.0;
        healthy_stalker.cooldown = 0.0;
        // Threatened SCV for worker logging.
        let scv = unit(3, 45, 6.0, 8.0);
        world.allies.insert(1, wounded_stalker);
        world.allies.insert(2, healthy_stalker);
        world.allies.insert(3, scv);

        let mut full_roach = unit(101, 110, 12.0, 8.0);
        full_roach.health = 145.0;
        full_roach.health_max = 145.0;
        let mut low_roach = unit(102, 110, 12.0, 9.0);
        low_roach.health = 30.0; // ~20.7% HP <= 45%
        low_roach.health_max = 145.0;
        world.enemies.insert(101, full_roach);
        world.enemies.insert(102, low_roach);

        state.observe(&world);
        let frame = FramePerception::new(&world);
        let proposals = state.plan_front(&frame, &data, &map, &[1, 2], &[], true);
        // Wounded Stalker (tag 1) must defensively Blink away (3687, Intent::Escape).
        let blink_prop = proposals
            .iter()
            .find(|p| p.tags.contains(&1) && p.order.ability == 3687)
            .expect("ProHybrid must emit defensive Blink rescue for wounded Stalker");
        assert_eq!(blink_prop.intent, Intent::Escape);
        // Healthy Stalker (tag 2) at cd == 0 in reach of low-HP Roach (102) must focus-finish (DirectTarget).
        let finish_prop = proposals
            .iter()
            .find(|p| p.tags.contains(&2) && p.order.ability == ATTACK && p.order.targets_unit(102))
            .expect("ProHybrid must focus-finish wounded Roach 102 at cd == 0");
        assert_eq!(finish_prop.intent, Intent::ReadyShot);

        let _ = state.plan_workers(&world, &data, &map, &[]);
        drop(state);

        let content = std::fs::read_to_string(&tmp_log).expect("read trajectory jsonl");
        let _ = std::fs::remove_file(&tmp_log);
        let lines: Vec<serde_json::Value> = content
            .lines()
            .map(|l| serde_json::from_str(l).expect("valid jsonl row"))
            .collect();
        assert_eq!(lines.len(), 3); // 2 combat + 1 worker

        let combat_rows: Vec<&serde_json::Value> =
            lines.iter().filter(|v| v["kind"] == "combat").collect();
        assert_eq!(combat_rows.len(), 2);
        for row in &combat_rows {
            assert_eq!(row["tick"], 240);
            assert_eq!(row["front_id"], 1);
            assert_eq!(row["race"], "P");
            let af = row["actor_feats"].as_array().expect("actor_feats array");
            assert_eq!(af.len(), ACTOR_FEAT_DIM);
            assert_eq!(af[37].as_f64().unwrap(), 1.0); // live_known
            for &idx in &[38, 39, 40] {
                let v = af[idx].as_f64().unwrap();
                assert!((0.0..=1.0).contains(&v), "actor_feats[{idx}]={v}");
            }
            let hg = af[41].as_f64().unwrap();
            assert!((-1.0..=1.0).contains(&hg));
            assert_eq!(row["prev_orders"].as_array().unwrap().len(), 3);
            assert_eq!(row["enemy_idx"].as_array().unwrap().len(), K_ENEMIES);
            assert_eq!(row["enemy_mask"].as_array().unwrap().len(), K_ENEMIES);
            let ef = row["enemy_feats"].as_array().unwrap();
            assert_eq!(ef.len(), K_ENEMIES);
            assert_eq!(ef[0].as_array().unwrap()[13].as_f64().unwrap(), 1.0);
            assert_eq!(row["ally_feats"].as_array().unwrap().len(), K_ALLIES);
            assert_eq!(row["action_logits"].as_array().unwrap().len(), NUM_ACTIONS);
            assert_eq!(row["move_pred"].as_array().unwrap().len(), 3);
            assert!(row["emitted"].as_bool().unwrap());
            assert!(row["hp"].is_number());
            assert!(row["shield"].is_number());
            assert!(row["energy"].is_number());
            assert!(row["cooldown"].is_number());
            assert!(row["x"].is_number());
            assert!(row["y"].is_number());
            assert!(row["nearest_enemy_dist"].is_number());
        }
        assert_eq!(combat_rows[0]["ability_idx"], 13); // Blink index in schema
        assert_eq!(combat_rows[1]["target_unit_tag"], 102);

        let worker_rows: Vec<&serde_json::Value> =
            lines.iter().filter(|v| v["kind"] == "worker").collect();
        assert_eq!(worker_rows.len(), 1);
        assert_eq!(
            worker_rows[0]["worker_feats"].as_array().unwrap().len(),
            WORKER_FEAT_DIM
        );
    }

    #[test]
    fn v23_pro_hybrid_blink_requires_exposure_active_damage_cooldown_and_short_stride() {
        let mut atk_bias = [0.0_f32; NUM_ACTIONS];
        atk_bias[1] = 2.0;
        let mut state =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);

        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                race: 3,
                movement_speed: 4.13,
                ground_range: 6.0,
                air_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                race: 2,
                movement_speed: 3.15,
                ground_range: 4.0,
                ..Default::default()
            },
        );

        let make_stalker = |tag: u64, x: f32, y: f32, hp: f32, sh: f32, cd: f32| {
            let mut s = unit(tag, 74, x, y);
            s.health = hp;
            s.health_max = 80.0;
            s.shield = sh;
            s.shield_max = 80.0;
            s.cooldown = cd;
            s.ready = Some(vec![BLINK_ABILITY]);
            s
        };

        let mut world = World {
            tick: 240,
            ..World::default()
        };
        world.upgrades.push(87);
        // Enemy Roach (range 4.0, radius 0.4) at (12.0, 8.0).
        let mut roach = unit(101, 110, 12.0, 8.0);
        roach.health = 145.0;
        roach.health_max = 145.0;
        world.enemies.insert(101, roach);

        // 1: Unexposed scratched Stalker at 8.0t distance (outside Roach 4.8t reach) -> NO Blink.
        world
            .allies
            .insert(1, make_stalker(1, 4.0, 8.0, 40.0, 0.0, 16.0));
        // 2: Exposed scratched Stalker with hp_frac = 0.444 > 0.35 and recent_damage == 0 -> NO Blink.
        world
            .allies
            .insert(2, make_stalker(2, 8.0, 8.0, 71.0, 0.0, 16.0));
        // 3: Exposed wounded Stalker (hp_frac = 0.344 > 0.30) with ready weapon cd == 0.0 -> NO Blink.
        world
            .allies
            .insert(3, make_stalker(3, 8.0, 8.5, 50.0, 5.0, 0.0));
        // 4: Exposed critical Stalker reloading (cd = 16.0, hp_frac = 0.344 <= 0.35) -> BLINK with ~3.5t stride.
        world
            .allies
            .insert(4, make_stalker(4, 8.0, 7.5, 50.0, 5.0, 16.0));

        state.observe(&world);
        let frame = FramePerception::new(&world);
        let proposals = state.plan_front(&frame, &data, &map, &[1, 2, 3, 4], &[], true);
        let blink_tags: Vec<u64> = proposals
            .iter()
            .filter(|p| p.order.ability == BLINK_ABILITY)
            .flat_map(|p| p.tags.iter().copied())
            .collect();
        assert_eq!(
            blink_tags,
            vec![4],
            "only exposed reloading critical Stalker 4 should Blink"
        );
        let bp = proposals
            .iter()
            .find(|p| p.order.ability == BLINK_ABILITY)
            .unwrap();
        let (bx, by) = bp.order.point_xy().expect("blink point");
        let dist = f64::from(bx - 8.0).hypot(f64::from(by - 7.5));
        assert!(
            (2.0..=BLINK_RESCUE_STRIDE + 0.25).contains(&dist),
            "rescue Blink stride should stay short (~3.5t), got {dist:.2}"
        );

        // When defending friendly miners directly behind the Stalker, do NOT Blink into the mineral line.
        let mut world_miners = world.clone();
        world_miners.allies.insert(50, unit(50, 84, 4.5, 7.5));
        world_miners.allies.insert(51, unit(51, 84, 4.5, 8.5));
        world_miners.allies.insert(52, unit(52, 84, 4.5, 6.5));
        let frame_miners = FramePerception::new(&world_miners);
        let props_miners = state.plan_front(&frame_miners, &data, &map, &[4], &[], true);
        assert!(
            props_miners
                .iter()
                .all(|p| p.order.ability != BLINK_ABILITY),
            "ProHybrid must not Blink back into friendly mineral line"
        );

        // After recording Blink acceptance at tick 240, Stalker 4 is blocked at dt = 100 (< 160).
        state.accepted(
            240,
            BLINK_ABILITY,
            Target::Point { x: bx, y: by },
            Intent::Escape,
            &[4],
        );
        world.tick = 340;
        let frame2 = FramePerception::new(&world);
        let props2 = state.plan_front(&frame2, &data, &map, &[4], &[], true);
        assert!(
            props2.iter().all(|p| p.order.ability != BLINK_ABILITY),
            "per-unit 160-loop Blink cooldown must block repeat Blink at dt=100"
        );
        world.tick = 400;
        let frame3 = FramePerception::new(&world);
        let props3 = state.plan_front(&frame3, &data, &map, &[4], &[], true);
        assert!(
            props3.iter().any(|p| p.order.ability == BLINK_ABILITY),
            "Blink should re-enable once dt >= 160"
        );
    }

    #[test]
    fn v23_bypasses_closed_direct_target_sieged_hazard_escape_cast_and_workers() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            32,
            UnitType {
                race: 1,
                movement_speed: 0.0,
                ground_range: 13.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            50,
            UnitType {
                race: 1,
                movement_speed: 2.81,
                ground_range: 6.0,
                air_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                race: 1,
                movement_speed: 3.94,
                ground_range: 0.1,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 244, // non-phase tick (244 % 16 == 4)
            ..World::default()
        };
        let enemy = unit(100, 48, 10.0, 8.0);
        world.enemies.insert(100, enemy.clone());

        let dummy_output = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [-1.0, 0.0, 1.5], // backward vector
            target_logits: [1.0; K_ENEMIES],
            ability_logits: vec![0.0; NUM_ABILITIES],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let cadence = Cadence::for_temperature(0.0);
        let mut front_ctx = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };

        // 1. Sieged Tank (32) with high cooldown (> 6.0) is blocked from mid-reload DirectTarget spam.
        let mut sieged = unit(1, 32, 5.0, 8.0);
        sieged.cooldown = 35.0;
        let dec_reload = execute_action(
            &world,
            &data,
            &map,
            &sieged,
            &data.units[&32],
            3,
            &dummy_output,
            (1.0, 0.0),
            &[&enemy],
            &[&enemy],
            &[],
            &mut front_ctx,
            None,
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            cadence,
        );
        assert!(
            dec_reload.is_none(),
            "Sieged Tank must not retarget while cd=35 > 6"
        );
        sieged.cooldown = 2.0;
        let dec_ready = execute_action(
            &world,
            &data,
            &map,
            &sieged,
            &data.units[&32],
            3,
            &dummy_output,
            (1.0, 0.0),
            &[&enemy],
            &[&enemy],
            &[],
            &mut front_ctx,
            None,
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            cadence,
        );
        assert!(
            dec_ready.is_some(),
            "idle Sieged Tank near ready (cd=2.0) should target"
        );

        // 2. DirectTarget obeys phase-quantized routine cooldown unless idle or current target died.
        let mut busy_marine = unit(2, 48, 6.0, 8.0);
        busy_marine.orders.push(Order::unit(ATTACK, 100));
        let recent_track = UnitTrack {
            last_routine_tick: Some(240),
            last_routine_ability: Some(ATTACK),
            last_escape_tick: Some(240),
            last_cast_tick: Some(240),
            ..Default::default()
        };
        assert!(routine_cooldown_blocks(
            &world,
            &busy_marine,
            Some(&recent_track),
            ATTACK,
            false,
            cadence,
        ));
        assert!(!routine_cooldown_blocks(
            &world,
            &busy_marine,
            Some(&recent_track),
            ATTACK,
            true, // distant_route or current_target_dead bypasses immediately
            cadence,
        ));

        // 3. Low-HP retreat & hazard escape respect 12-loop escape cooldown and already_exiting_hazard.
        let mut low_marine = unit(3, 48, 6.0, 8.0);
        low_marine.health = 10.0;
        low_marine.orders.push(Order::point(MOVE, 2.0, 8.0));
        assert!(escape_cooldown_blocks(
            &world,
            &low_marine,
            Some(&recent_track)
        ));
        let hazard = Hazard {
            point: (6.0, 8.0),
            radius: 1.5,
        };
        assert!(overlapping(&low_marine, std::slice::from_ref(&hazard)));
        assert!(already_exiting_hazard(
            &low_marine,
            std::slice::from_ref(&hazard)
        ));
        // A unit with an active MOVE ending INSIDE the hazard is NOT yet exiting.
        let mut bad_move = unit(4, 48, 6.0, 8.0);
        bad_move.orders.push(Order::point(MOVE, 6.5, 8.0));
        assert!(!already_exiting_hazard(
            &bad_move,
            std::slice::from_ref(&hazard)
        ));

        // 4. Cast cooldown blocks re-cast for 16 loops, and active cast order is recognized.
        assert!(cast_cooldown_blocks(&world, Some(&recent_track)));
        assert!(is_targeted_combat_spell(2714)); // Snipe
        assert!(is_targeted_combat_spell(1628)); // EMP
        assert!(is_targeted_combat_spell(1036)); // Psi Storm
        assert!(!is_combat_spell_ability(386)); // Medivac Heal auto-cast excluded

        // 5. AttackPointNear forward clamp: backward move_params (-1, 0) must clamp forward to enemy.
        let idle_marine = unit(5, 48, 6.0, 8.0);
        let atk_near = execute_action(
            &world,
            &data,
            &map,
            &idle_marine,
            &data.units[&48],
            1, // AttackPointNear
            &dummy_output,
            (1.0, 0.0),
            &[&enemy],
            &[&enemy],
            &[],
            &mut front_ctx,
            None,
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            cadence,
        )
        .expect("AttackPointNear emits");
        match atk_near.target {
            Target::Point { x, .. } => {
                assert!(
                    x >= 9.0,
                    "AttackPointNear must clamp backward vector forward toward enemy at x=10, got x={x}"
                );
            }
            other => panic!("expected Target::Point, got {other:?}"),
        }

        // 6. Active cast guard + worker 12-loop cooldown (self-contained synthetic bundle).
        {
            let mut atk_bias = [0.0_f32; NUM_ACTIONS];
            atk_bias[1] = 2.0;
            let mut state =
                state_with_synthetic_bundle(CombatPolicy::ProImitation, 3, None, atk_bias, None);

            let mut ghost = unit(10, 50, 5.0, 8.0);
            ghost.orders.push(Order::unit(2714, 100)); // active Snipe channel
            world.allies.insert(10, ghost);
            let frame = FramePerception::new(&world);
            let ghost_props = state.plan_front(&frame, &data, &map, &[10], &[], false);
            assert!(
                ghost_props.is_empty(),
                "active Snipe order (2714) must not be overwritten by MOVE/re-cast"
            );

            // Worker cooldown blocks repeat worker orders for 12 loops while busy.
            let mut scv = unit(20, 45, 7.0, 8.0);
            scv.orders.push(Order::point(MOVE, 3.0, 8.0));
            world.allies.insert(20, scv);
            state.accepted(
                240,
                MOVE,
                Target::Point { x: 3.0, y: 8.0 },
                Intent::Escape,
                &[20],
            );
            let w_props = state.plan_workers(&world, &data, &map, &[]);
            assert!(
                w_props.is_empty(),
                "worker 12-loop cooldown must block repeat worker order at dt=4"
            );
        }
    }

    #[test]
    fn v23_squad_wide_stim_batches_bio_and_enforces_front_cooldown() {
        let mut atk_bias = [0.0_f32; NUM_ACTIONS];
        atk_bias[1] = 2.0;
        let mut state =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 5, None, atk_bias, None);

        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            51,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 6.0,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 240,
            ..World::default()
        };
        world.upgrades.push(15); // Stimpack researched
        let mut m1 = unit(1, 48, 8.0, 8.0); // in 5t reach of enemy at (12.0, 8.0) -> trigger!
        m1.health = 55.0;
        m1.health_max = 55.0;
        let mut m2 = unit(2, 48, 5.0, 8.0); // out of enemy reach (7t), within 8t of trigger -> joins!
        m2.health = 55.0;
        m2.health_max = 55.0;
        let mut mar = unit(3, 51, 5.5, 9.0); // within 8t of trigger -> joins!
        mar.health = 125.0;
        mar.health_max = 125.0;
        let mut far = unit(4, 48, 0.5, 0.5); // > 8t from trigger -> excluded!
        far.health = 55.0;
        far.health_max = 55.0;
        world.allies.insert(1, m1);
        world.allies.insert(2, m2);
        world.allies.insert(3, mar);
        world.allies.insert(4, far);
        world.enemies.insert(100, unit(100, 48, 12.0, 8.0));

        let frame = FramePerception::new(&world);
        let props = state.plan_front(&frame, &data, &map, &[1, 2, 3, 4], &[], true);
        // Unit-specific Stim IDs prevent SC2 Base75689 mixed-selection double-Stim (-20/-40 HP).
        assert!(
            props
                .iter()
                .all(|p| p.order.ability != super::super::stim::ACTIVATE),
            "never emit generic 3675 Stim on mixed Bio squads"
        );
        let marine_stim = props
            .iter()
            .find(|p| p.order.ability == STIM_MARINE_ABILITY)
            .expect("squad-wide Marine Stim (380) should batch nearby Marines");
        assert_eq!(
            marine_stim.tags,
            vec![1, 2],
            "nearby Marines within 8t of trigger should batch into one 380 Stim; far Marine 4 excluded"
        );
        let marauder_stim = props
            .iter()
            .find(|p| p.order.ability == STIM_MARAUDER_ABILITY)
            .expect("squad-wide Marauder Stim (253) should separate Marauders cleanly");
        assert_eq!(marauder_stim.tags, vec![3]);

        // Recording acceptance enforces 12-loop per-front Stim cooldown.
        state.accepted(
            240,
            STIM_MARINE_ABILITY,
            Target::None,
            Intent::Routine,
            &[1, 2],
        );
        state.accepted(
            240,
            STIM_MARAUDER_ABILITY,
            Target::None,
            Intent::Routine,
            &[3],
        );
        world.tick = 248; // dt = 8 < 12
        let mut m5 = unit(5, 48, 6.0, 8.0);
        m5.health = 55.0;
        m5.health_max = 55.0;
        world.allies.insert(5, m5);
        let frame2 = FramePerception::new(&world);
        let props2 = state.plan_front(&frame2, &data, &map, &[1, 2, 3, 5], &[], true);
        assert!(
            props2.iter().all(|p| !matches!(
                p.order.ability,
                3675 | STIM_MARINE_ABILITY | STIM_MARAUDER_ABILITY
            )),
            "per-front 12-loop Stim cooldown must suppress straggler Stim at dt=8"
        );
    }

    #[test]
    fn v23_front_quantized_phase_locks_squad_eligibility_and_keeps_bypasses() {
        let cadence = Cadence::for_temperature(0.0);
        assert!(is_routine_phase_tick(240, cadence));
        assert!(!is_routine_phase_tick(244, cadence));
        assert!(!is_routine_phase_tick(248, cadence));
        assert!(!is_routine_phase_tick(252, cadence));
        assert!(is_routine_phase_tick(256, cadence));

        let mut busy = unit(1, 74, 5.0, 5.0);
        busy.orders.push(Order::point(MOVE, 2.0, 5.0));
        let old_track = UnitTrack {
            last_routine_tick: Some(200),
            last_routine_ability: Some(MOVE),
            ..Default::default()
        };
        let off_phase = World {
            tick: 244,
            ..World::default()
        };
        assert!(
            routine_cooldown_blocks(&off_phase, &busy, Some(&old_track), ATTACK, false, cadence),
            "busy unit must wait for shared phase tick even if dt >= 16"
        );
        assert!(
            !routine_cooldown_blocks(&off_phase, &busy, Some(&old_track), ATTACK, true, cadence),
            "distant_route / target_dead bypasses phase lock immediately"
        );

        let on_phase = World {
            tick: 256,
            ..World::default()
        };
        assert!(
            !routine_cooldown_blocks(&on_phase, &busy, Some(&old_track), ATTACK, false, cadence),
            "squad becomes eligible together on shared phase tick 256"
        );

        // Idle unit after a recent short MOVE (< 12 loops) suppresses rapid MOVE spam,
        // while allowing immediate ATTACK.
        let idle = unit(2, 74, 5.0, 5.0);
        let recent_move = UnitTrack {
            last_routine_tick: Some(240),
            last_routine_ability: Some(MOVE),
            ..Default::default()
        };
        assert!(routine_cooldown_blocks(
            &off_phase,
            &idle,
            Some(&recent_move),
            MOVE,
            false,
            cadence,
        ));
        assert!(!routine_cooldown_blocks(
            &off_phase,
            &idle,
            Some(&recent_move),
            ATTACK,
            false,
            cadence,
        ));
    }

    #[test]
    fn v24_hybrid_front_guards_ignore_lone_scout_unarmed_buildings_and_overlords() {
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            84,
            UnitType {
                race: 3,
                movement_speed: 3.94,
                ground_range: 0.1,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            60,
            UnitType {
                race: 3,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            66,
            UnitType {
                race: 3,
                structure: true,
                ground_range: 7.0,
                air_range: 7.0,
                ..Default::default()
            },
        );
        data.units.insert(
            106,
            UnitType {
                race: 2,
                movement_speed: 0.9,
                ..Default::default()
            },
        );

        let mut world = World::default();
        world.allies.insert(1, unit(1, 48, 20.0, 20.0));

        // 1. Lone enemy scout Probe -> ignored by ProHybrid, still seen by ProImitation.
        world.enemies.insert(100, unit(100, 84, 28.0, 20.0));
        assert!(
            active_front_clusters_for_policy(&world, &data, &[1], CombatPolicy::ProHybrid)
                .is_empty(),
            "ProHybrid must not hijack opening units on a lone scouting Probe"
        );
        assert_eq!(
            active_front_clusters_for_policy(&world, &data, &[1], CombatPolicy::ProImitation).len(),
            1
        );

        // 2. Unarmed enemy Pylon + scouting Overlord -> still ignored by ProHybrid.
        world.enemies.insert(101, unit(101, 60, 26.0, 20.0));
        let mut ovie = unit(102, 106, 25.0, 20.0);
        ovie.flying = true;
        world.enemies.insert(102, ovie);
        assert!(
            active_front_clusters_for_policy(&world, &data, &[1], CombatPolicy::ProHybrid)
                .is_empty(),
            "ProHybrid must ignore unarmed buildings and scouting Overlords"
        );

        // 3. Adding 2 more clustered enemy Probes (total 3 = worker rush / mineral runby) -> triggers!
        world.enemies.insert(103, unit(103, 84, 29.0, 20.0));
        world.enemies.insert(104, unit(104, 84, 30.0, 20.0));
        assert_eq!(
            active_front_clusters_for_policy(&world, &data, &[1], CombatPolicy::ProHybrid).len(),
            1,
            "ProHybrid must engage >= 3 clustered enemy workers (worker rush / runby)"
        );

        // 4. Armed Photon Cannon triggers ProHybrid even with zero mobile enemy units.
        world.enemies.clear();
        world.enemies.insert(105, unit(105, 66, 27.0, 20.0));
        assert_eq!(
            active_front_clusters_for_policy(&world, &data, &[1], CombatPolicy::ProHybrid).len(),
            1,
            "ProHybrid must engage armed static defense (Photon Cannon)"
        );
    }

    #[test]
    fn v24_hybrid_queen_macro_and_utility_detector_protection() {
        let mut data = UnitData::default();
        for &(id, range, speed) in &[
            (126, 5.0, 1.31), // Queen
            (110, 4.0, 3.15), // Roach
            (48, 5.0, 3.15),  // Marine
            (129, 0.0, 2.62), // Overseer
            (82, 0.0, 2.63),  // Observer
        ] {
            data.units.insert(
                id,
                UnitType {
                    movement_speed: speed,
                    ground_range: range,
                    air_range: if id == 126 || id == 48 { range } else { 0.0 },
                    food_required: 1.0,
                    ..Default::default()
                },
            );
        }

        let mut world = World::default();
        world.enemies.insert(200, unit(200, 48, 30.0, 20.0));

        // 1. Lone Observer/Overseer never seeds a ProHybrid front without armed allies.
        world.allies.insert(1, unit(1, 82, 22.0, 20.0));
        world.allies.insert(2, unit(2, 129, 23.0, 20.0));
        assert!(
            active_front_clusters_for_policy(&world, &data, &[1, 2], CombatPolicy::ProHybrid)
                .is_empty(),
            "solo detectors must not seed a ProHybrid combat front"
        );

        // 2. Queen actively injecting (251) is never hijacked even at 6t from an enemy Marine.
        let mut injecting_queen = unit(3, 126, 24.0, 20.0);
        injecting_queen.orders.push(Order::unit(251, 99));
        world.allies.insert(3, injecting_queen);
        assert!(
            active_front_clusters_for_policy(&world, &data, &[3], CombatPolicy::ProHybrid)
                .is_empty(),
            "injecting Queen must not be hijacked by ProHybrid"
        );

        // 3. Idle Queen 13t away from enemy Marine (outside 10t, no threatened Hatchery) is not
        //    pulled off-creep even when a Roach 5t away links toward the Marine.
        world.allies.insert(4, unit(4, 126, 17.0, 20.0)); // 13t from Marine
        world.allies.insert(5, unit(5, 110, 22.0, 20.0)); // 8t from Marine, 5t from Queen & 1t from Overseer
        let clusters =
            active_front_clusters_for_policy(&world, &data, &[2, 4, 5], CombatPolicy::ProHybrid);
        assert_eq!(clusters.len(), 1);
        assert_eq!(
            clusters[0].tags,
            vec![2, 5],
            "Roach + nearby Overseer join active front, while distant Queen 4 stays on macro duty"
        );

        // 4. Queen within 10t of a real enemy Marine DOES defend.
        world.allies.insert(6, unit(6, 126, 22.0, 20.0)); // 8t from Marine
        let clusters_close =
            active_front_clusters_for_policy(&world, &data, &[6], CombatPolicy::ProHybrid);
        assert_eq!(clusters_close.len(), 1);
        assert_eq!(clusters_close[0].tags, vec![6]);
    }

    #[test]
    fn v24_zero_weapon_retreat_when_no_armed_escorts_remain() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            54,
            UnitType {
                race: 1,
                movement_speed: 3.5,
                ground_range: 0.0,
                air_range: 0.0,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                race: 1,
                movement_speed: 3.94,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                race: 3,
                movement_speed: 4.13,
                ground_range: 6.0,
                air_range: 6.0,
                ..Default::default()
            },
        );

        let world = World {
            tick: 240,
            ..World::default()
        };
        let mut medivac = unit(1, 54, 8.0, 8.0);
        medivac.flying = true;
        // Friendly SCV behind Medivac must NOT count as an armed combat escort.
        let scv = unit(2, 45, 5.0, 8.0);
        let stalker = unit(100, 74, 14.0, 8.0); // 6t east of Medivac
        let dummy_output = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [1.0, 0.0, 1.5],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: vec![0.0; NUM_ABILITIES],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let cadence = Cadence::for_temperature(0.0);
        let mut front_ctx = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };

        let dec = execute_action(
            &world,
            &data,
            &map,
            &medivac,
            &data.units[&54],
            1, // AttackPointNear -> zero-weapon fallback
            &dummy_output,
            (1.0, 0.0),
            &[&stalker],
            &[&stalker],
            &[&scv],
            &mut front_ctx,
            Some((4.0, 8.0)),
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            cadence,
        )
        .expect("exposed empty Medivac should retreat away from Stalker");
        assert_eq!(dec.ability, MOVE);
        match dec.target {
            Target::Point { x, .. } => {
                assert!(
                    x < 7.0,
                    "empty Medivac must retreat away from Stalker at x=14, got x={x}"
                );
            }
            other => panic!("expected MOVE point, got {other:?}"),
        }

        // Once already >= 10.5t away from enemies, stop issuing ping-pong moves.
        let mut safe_medivac = unit(3, 54, 2.0, 8.0);
        safe_medivac.flying = true;
        let dec_safe = execute_action(
            &world,
            &data,
            &map,
            &safe_medivac,
            &data.units[&54],
            1,
            &dummy_output,
            (1.0, 0.0),
            &[&stalker],
            &[&stalker],
            &[&scv],
            &mut front_ctx,
            Some((2.0, 8.0)),
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            cadence,
        );
        assert!(
            dec_safe.is_none(),
            "safe empty Medivac >= 10.5t from enemies must park instead of drifting back in"
        );
    }

    #[test]
    fn v25_decoupled_spell_trigger_and_active_decoding_break_noop_paralysis() {
        let mut noop_bias = [-1e9_f32; NUM_ACTIONS];
        noop_bias[0] = 3.0;
        noop_bias[1] = 0.5;
        noop_bias[11] = -1.2;
        let bundle = synthetic_test_bundle(noop_bias, None);
        assert!((bundle.spell_threshold(3675) - 0.065).abs() < 1e-5);
        assert!((bundle.spell_threshold(2544) - 0.032).abs() < 1e-5);
        assert!((bundle.spell_threshold(74) - 0.14).abs() < 1e-5);

        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                race: 2,
                movement_speed: 4.13,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 240,
            ..World::default()
        };
        world.upgrades.push(15);
        let mut marine = unit(1, 48, 8.0, 8.0);
        marine.health = 55.0;
        marine.health_max = 55.0;
        marine.ready = Some(vec![380]);
        let ling = unit(100, 105, 13.0, 8.0);
        world.allies.insert(1, marine.clone());
        world.enemies.insert(100, ling.clone());

        // Even when NoOp (0) dominates raw logits (+3.0 vs CastSelf -1.2 vs AttackNear +0.5),
        // P(CastSelf | Act-13) = exp(-1.2)/(exp(0.5)+exp(-1.2)) ~ 0.154 >= 0.065 triggers Stimpack!
        let stim_meta = bundle
            .abilities
            .iter()
            .find(|a| a.base75689_api_id == 3675)
            .expect("Stimpack meta");
        let dummy_out = ForwardOutput {
            action_logits: noop_bias,
            move_params: [1.0, 0.0, 1.0],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: vec![0.0; bundle.abilities.len()],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let triggered = try_trigger_calibrated_spell(
            &bundle,
            &world,
            &data,
            &marine,
            &noop_bias,
            Some(stim_meta),
            None,
            None,
            &[&ling],
            &[],
            None,
            false,
            5.0,
            1.0,
            0.0,
            &dummy_out,
            (1.0, 0.0),
        );
        assert_eq!(
            triggered,
            Some(11),
            "decoupled threshold must fire CastSelf (Stim) despite NoOp dominating raw argmax"
        );

        // Invariant #1: ProImitation and ProHybrid execute identical combat decisions in plan_front.
        let mut st_imit =
            state_with_synthetic_bundle(CombatPolicy::ProImitation, 7, None, noop_bias, None);
        let mut st_hyb =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 7, None, noop_bias, None);
        let map = test_map([0xff; 32]);
        st_imit.observe(&world);
        st_hyb.observe(&world);
        let frame = FramePerception::new(&world);
        let p_imit = st_imit.plan_front(&frame, &data, &map, &[1], &[], false);
        let p_hyb = st_hyb.plan_front(&frame, &data, &map, &[1], &[], true);
        assert_eq!(p_imit.len(), p_hyb.len());
        for (a, b) in p_imit.iter().zip(&p_hyb) {
            assert_eq!(a.tags, b.tags);
            assert_eq!(a.order.ability, b.order.ability);
            assert_eq!(a.order.target, b.order.target);
            assert_eq!(a.order.point_xy(), b.order.point_xy());
        }
    }

    #[test]
    fn v25_cliff_jumper_backline_standoff_aoe_dedup_and_transfuse() {
        // 16x16 map with a vertical unwalkable cliff at x=6 (column 6 = 0, columns 0..6 and 7..16 pathable).
        let mut pathing = [0xff_u8; 32];
        for y in 0..16 {
            let bit_idx = y * 16 + 6;
            pathing[bit_idx / 8] &= !(1u8 << (7 - (bit_idx % 8)));
        }
        let map = test_map(pathing);
        let mut data = UnitData::default();
        for &(id, race, spd, gr, ar) in &[
            (49u32, 1i32, 5.25f32, 5.0f32, 0.0f32),
            (48, 1, 3.15, 5.0, 5.0),
            (111, 2, 3.15, 0.0, 0.0),
            (109, 2, 4.13, 1.0, 0.0),
            (107, 2, 3.15, 6.0, 6.0),
            (126, 2, 1.31, 5.0, 7.0),
            (105, 2, 4.13, 0.1, 0.0),
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    movement_speed: spd,
                    ground_range: gr,
                    air_range: ar,
                    ..Default::default()
                },
            );
        }
        let world = World {
            tick: 240,
            ..World::default()
        };

        // 1. Reaper (49) at x=8 moving west (-1, 0) by 4t crosses the cliff at x=6 -> lands at x=4!
        let reaper = unit(1, 49, 8.0, 8.0);
        let marine = unit(2, 48, 8.0, 8.0);
        let reaper_dest =
            resolve_move_destination(&world, &data, &map, &reaper, std::f64::consts::PI, 4.0, &[]);
        let marine_dest =
            resolve_move_destination(&world, &data, &map, &marine, std::f64::consts::PI, 4.0, &[]);
        assert!(
            reaper_dest.is_some_and(|(x, _)| x < 5.5),
            "Reaper must cliff-jump across x=6, got {reaper_dest:?}"
        );
        assert!(
            marine_dest.is_none_or(|(x, _)| x > 6.0),
            "ground Marine must not walk through cliff x=6, got {marine_dest:?}"
        );

        // 2. Zero-weapon Infestor (111) holds backline standoff behind ranged/frontline allies.
        let infestor = unit(10, 111, 10.5, 8.0);
        let ultra = unit(11, 109, 11.0, 8.0);
        let hydra = unit(12, 107, 9.0, 8.0);
        let mut e1 = unit(100, 48, 14.0, 8.0);
        let mut e2 = unit(101, 48, 14.2, 8.5);
        let e3 = unit(102, 48, 14.0, 13.0);
        e1.health = 55.0;
        e2.health = 55.0;
        let mut ctx = FrontContext {
            ranged_center: Some((9.0, 8.0)),
            frontline_center: Some((11.0, 8.0)),
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };
        let dummy_out = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [1.0, 0.0, 1.5],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: vec![0.0; NUM_ABILITIES],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let dec_standoff = execute_action(
            &world,
            &data,
            &test_map([0xff; 32]),
            &infestor,
            &data.units[&111],
            1,
            &dummy_out,
            (1.0, 0.0),
            &[&e1, &e2, &e3],
            &[&e1, &e2, &e3],
            &[&ultra, &hydra],
            &mut ctx,
            None,
            None,
            &[],
            None,
            None,
            None,
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("Infestor too close to frontline should step back to backline standoff");
        match dec_standoff.target {
            Target::Point { x, .. } => assert!(
                x < infestor.x - 1.0,
                "Infestor must retreat behind ranged center x=9 (not walk into Bio at x=14), got x={x}"
            ),
            other => panic!("expected MOVE point, got {other:?}"),
        }

        // 3. AOE cluster maximization + tick dedup: 1st Fungal targets the 2-Marine cluster (14, 8.2),
        //    2nd Fungal on the same tick avoids reserved point and targets the 2nd cluster (14, 13).
        let pt1 = choose_aoe_target_point(
            &data,
            &infestor,
            FUNGAL_ABILITY,
            10.0,
            &[&e1, &e2, &e3],
            &[&ultra, &hydra],
            &mut ctx,
            None,
        )
        .expect("first Fungal picks cluster");
        assert!(
            pt1.1 < 9.5,
            "1st Fungal should target 2-Marine cluster near y=8.25, got {pt1:?}"
        );
        let pt2 = choose_aoe_target_point(
            &data,
            &infestor,
            FUNGAL_ABILITY,
            10.0,
            &[&e1, &e2, &e3],
            &[&ultra, &hydra],
            &mut ctx,
            None,
        )
        .expect("second Fungal picks unreserved cluster");
        assert!(
            pt2.1 > 11.5,
            "2nd Fungal on same tick must deduplicate onto y=13 cluster, got {pt2:?}"
        );

        // 4. Transfuse ignores a lightly-wounded 35-HP Zergling and prioritizes a wounded 175-HP Queen.
        let queen = unit(20, 126, 8.0, 8.0);
        let mut ling = unit(21, 105, 9.0, 8.0);
        ling.health = 18.0;
        ling.health_max = 35.0;
        let mut hurt_queen = unit(22, 126, 9.5, 8.0);
        hurt_queen.health = 80.0;
        hurt_queen.health_max = 175.0;
        assert!(
            choose_transfuse_patient(&queen, &data, &[&ling], 9.0).is_none(),
            "must not waste 50 energy transfusing a 35-HP Zergling missing 17 HP"
        );
        let patient = choose_transfuse_patient(&queen, &data, &[&ling, &hurt_queen], 9.0)
            .expect("must transfuse wounded 175-HP Queen");
        assert_eq!(patient.tag, 22);
    }

    #[test]
    fn v25_passive_deprioritization_mineral_sweep_and_scv_repair() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            45,
            UnitType {
                race: 1,
                movement_speed: 3.94,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        data.units.insert(
            130,
            UnitType {
                race: 1,
                structure: true,
                ground_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                race: 2,
                movement_speed: 4.13,
                ground_range: 0.1,
                ..Default::default()
            },
        );
        data.units.insert(
            107,
            UnitType {
                race: 2,
                movement_speed: 3.15,
                ground_range: 6.0,
                ..Default::default()
            },
        );

        // 1. Passive Overseer (129) and Larva (151) are recognized as passive non-threats.
        assert!(is_passive_non_threat(&unit(1, 129, 0.0, 0.0)));
        assert!(is_passive_non_threat(&unit(2, 151, 0.0, 0.0)));
        assert!(!is_passive_non_threat(&unit(3, 104, 0.0, 0.0)));

        // 2. Damaged Planetary Fortress (130) pulls SCV to REPAIR (316) instead of fleeing!
        let mut world = World {
            tick: 240,
            minerals: 200,
            ..World::default()
        };
        let mut pf = unit(10, 130, 8.0, 8.0);
        pf.health = 900.0;
        pf.health_max = 1500.0;
        pf.progress = 1.0;
        let scv = unit(11, 45, 6.5, 8.0);
        let ling = unit(100, 105, 11.0, 8.0);
        world.allies.insert(10, pf);
        world.allies.insert(11, scv);
        world.enemies.insert(100, ling);

        let repair_tgt = find_repair_target(&world, &data, &world.allies[&11])
            .expect("damaged PF within 10t must be selected for SCV Repair");
        assert_eq!(repair_tgt.tag, 10);

        // 3. Enemy Hatchery with fogged mineral patch triggers mineral-line centroid detection.
        let mut w2 = World {
            tick: 700,
            ..World::default()
        };
        let mut hatch = unit(200, 86, 10.0, 10.0);
        hatch.progress = 1.0;
        let mut patch = unit(300, 146, 14.0, 12.0);
        patch.mineral_contents = 1500;
        w2.enemies.insert(200, hatch);
        w2.neutral.insert(300, patch);
        w2.allies.insert(1, unit(1, 107, 5.0, 8.0));
        let centroid = mineral_line_centroid_for_hall(&w2, &w2.enemies[&200])
            .expect("adjacent mineral patch found");
        assert!((centroid.0 - 14.0).abs() < 1e-3 && (centroid.1 - 12.0).abs() < 1e-3);
        // Because world.visibility_map is None (visibility == None != Some(2)), ProHybrid front
        // triggers to sweep behind the Hatchery toward the mineral line!
        let clusters = active_front_clusters_for_policy(&w2, &data, &[1], CombatPolicy::ProHybrid);
        assert_eq!(clusters.len(), 1);
        assert_eq!(clusters[0].tags, vec![1]);

        let _ = map;
    }

    #[test]
    fn b1_batch_proposals_preserves_exact_point_spell_coordinates() {
        let map = test_map([0xff; 32]);
        let mut world = World::default();
        world.allies.insert(1, unit(1, 688, 4.0, 7.0));
        world.allies.insert(2, unit(2, 688, 5.0, 9.0));
        world.allies.insert(3, unit(3, 75, 4.0, 7.0));
        world.allies.insert(4, unit(4, 75, 5.0, 9.0));

        let decisions = vec![
            UnitDecision {
                tag: 1,
                kind: 688,
                ability: CORROSIVE_BILE_ABILITY,
                target: Target::Point { x: 10.0, y: 6.0 },
                intent: Intent::Routine,
                move_dir: None,
            },
            UnitDecision {
                tag: 2,
                kind: 688,
                ability: CORROSIVE_BILE_ABILITY,
                target: Target::Point { x: 10.0, y: 10.0 },
                intent: Intent::Routine,
                move_dir: None,
            },
            UnitDecision {
                tag: 3,
                kind: 75,
                ability: PSI_STORM_ABILITY,
                target: Target::Point { x: 11.0, y: 6.5 },
                intent: Intent::Routine,
                move_dir: None,
            },
            UnitDecision {
                tag: 4,
                kind: 75,
                ability: PSI_STORM_ABILITY,
                target: Target::Point { x: 11.0, y: 9.5 },
                intent: Intent::Routine,
                move_dir: None,
            },
        ];
        let proposals = batch_proposals(&world, &map, decisions);
        assert_eq!(
            proposals.len(),
            4,
            "point spells must never merge or centroid-average across casters"
        );
        let by_tag: BTreeMap<u64, (u32, Option<(f32, f32)>)> = proposals
            .iter()
            .map(|p| {
                assert_eq!(p.tags.len(), 1);
                (p.tags[0], (p.order.ability, p.order.point_xy()))
            })
            .collect();
        assert_eq!(by_tag[&1], (CORROSIVE_BILE_ABILITY, Some((10.0, 6.0))));
        assert_eq!(by_tag[&2], (CORROSIVE_BILE_ABILITY, Some((10.0, 10.0))));
        assert_eq!(by_tag[&3], (PSI_STORM_ABILITY, Some((11.0, 6.5))));
        assert_eq!(by_tag[&4], (PSI_STORM_ABILITY, Some((11.0, 9.5))));
    }

    #[test]
    fn b2_friendly_fire_storm_cross_tick_dedup_and_targeted_spell_attributes() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            75,
            UnitType {
                race: 3,
                movement_speed: 2.82,
                ground_range: 6.0,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            UnitType {
                race: 3,
                movement_speed: 3.15,
                ground_range: 0.1,
                attributes: vec![ATTR_BIOLOGICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                race: 2,
                movement_speed: 4.13,
                ground_range: 0.1,
                attributes: vec![ATTR_BIOLOGICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            50,
            UnitType {
                race: 1,
                movement_speed: 3.94,
                ground_range: 6.0,
                air_range: 6.0,
                attributes: vec![ATTR_BIOLOGICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                race: 3,
                movement_speed: 4.13,
                ground_range: 6.0,
                air_range: 6.0,
                attributes: vec![2, 4], // Armored + Mechanical (NOT Biological)
                ..Default::default()
            },
        );
        data.units.insert(
            109,
            UnitType {
                race: 2,
                movement_speed: 4.13,
                ground_range: 1.0,
                attributes: vec![2, ATTR_BIOLOGICAL, ATTR_MASSIVE],
                ..Default::default()
            },
        );
        data.units.insert(
            78,
            UnitType {
                race: 3,
                movement_speed: 5.95,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            52,
            UnitType {
                race: 1,
                movement_speed: 2.62,
                ground_range: 7.0,
                attributes: vec![2, 4, ATTR_MASSIVE], // Thor (Massive)
                ..Default::default()
            },
        );
        data.units.insert(
            83,
            UnitType {
                race: 3,
                movement_speed: 3.15,
                ground_range: 6.0,
                attributes: vec![2, 4], // Immortal (non-Massive ground)
                ..Default::default()
            },
        );
        data.units.insert(
            114,
            UnitType {
                race: 2,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        data.units.insert(
            59,
            UnitType {
                race: 3,
                structure: true,
                attributes: vec![2, 8], // Structure
                ..Default::default()
            },
        );

        // 1. Exact zz_storm_friendly repro: 1 Ling + 5 friendly Zealots within 0.8t -> NO Storm!
        let ht = unit(1, 75, 4.0, 8.0);
        let ling = unit(100, 105, 10.0, 8.0);
        let z1 = unit(11, 73, 10.4, 8.2);
        let z2 = unit(12, 73, 9.6, 7.8);
        let z3 = unit(13, 73, 10.2, 8.5);
        let z4 = unit(14, 73, 9.8, 8.4);
        let z5 = unit(15, 73, 10.5, 7.7);
        let mut ctx = FrontContext {
            ranged_center: Some((4.0, 8.0)),
            frontline_center: Some((10.0, 8.0)),
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };
        assert!(
            choose_aoe_target_point(
                &data,
                &ht,
                PSI_STORM_ABILITY,
                9.0,
                &[&ling],
                &[&z1, &z2, &z3, &z4, &z5],
                &mut ctx,
                None,
            )
            .is_none(),
            "Storm must NOT cast onto 1 Zergling surrounded by 5 friendly Zealots"
        );

        // Clean enemy cluster -> Storm fires; cross-tick accepted Storm blocks 2nd HT at tick + 8.
        let ling2 = unit(101, 105, 10.3, 8.2);
        let pt = choose_aoe_target_point(
            &data,
            &ht,
            PSI_STORM_ABILITY,
            9.0,
            &[&ling, &ling2],
            &[],
            &mut ctx,
            None,
        )
        .expect("clean enemy cluster fires Storm");
        assert!((pt.0 - 10.0).abs() < 1.5);
        // Cross-tick dedup: once accepted at tick 240, a 2nd Storm at the same spot at tick 248 is blocked.
        let mut storm_bias = [-1e9_f32; NUM_ACTIONS];
        storm_bias[12] = 3.0;
        let mut st =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, storm_bias, None);
        st.accepted(
            240,
            PSI_STORM_ABILITY,
            Target::Point {
                x: pt.0 as f32,
                y: pt.1 as f32,
            },
            Intent::Routine,
            &[1],
        );
        let mut w_storm = World {
            tick: 248,
            ..World::default()
        };
        w_storm.upgrades.push(52);
        let mut ht2 = unit(2, 75, 4.0, 9.0);
        ht2.energy = 100.0;
        ht2.ready = Some(vec![PSI_STORM_ABILITY]);
        w_storm.allies.insert(2, ht2);
        w_storm.enemies.insert(100, ling.clone());
        w_storm.enemies.insert(101, ling2.clone());
        st.observe(&w_storm);
        let storm_props = st.plan_front(
            &FramePerception::new(&w_storm),
            &data,
            &map,
            &[2],
            &[],
            true,
        );
        assert!(
            !storm_props
                .iter()
                .any(|p| p.order.ability == PSI_STORM_ABILITY),
            "2nd HT at tick+8 must not stack duplicate Storm onto same spot"
        );

        // 2. Targeted spell attributes: Snipe (Biological only), GravitonBeam (non-Massive ground), Abduct (non-Structure).
        let world = World {
            tick: 240,
            ..World::default()
        };
        let ghost = unit(20, 50, 4.0, 8.0);
        let stalker = unit(201, 74, 10.0, 8.0);
        let ultra = unit(202, 109, 10.5, 8.0);
        let snipe_meta = AbilityMeta {
            index: 1,
            name: "Snipe".into(),
            target_kind: "unit_enemy".into(),
            base75689_api_id: SNIPE_ABILITY,
            actor_unit_ids: vec![50],
            cast_range: 10.0,
            energy_cost: 50,
            upgrade_id: 0,
        };
        let dummy_out = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [1.0, 0.0, 1.0],
            target_logits: [5.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0], // prefers slot 0 (Stalker) unless filtered!
            ability_logits: vec![0.0; NUM_ABILITIES],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let mut ctx2 = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };
        let snipe_dec = execute_action(
            &world,
            &data,
            &map,
            &ghost,
            &data.units[&50],
            13,
            &dummy_out,
            (1.0, 0.0),
            &[&stalker, &ultra],
            &[&stalker, &ultra],
            &[],
            &mut ctx2,
            None,
            None,
            &[],
            None,
            None,
            Some(&snipe_meta),
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("Snipe must fire on biological Ultralisk");
        assert_eq!(
            snipe_dec.target,
            Target::Unit(202),
            "Snipe must skip Mechanical Stalker (201) and target Biological Ultralisk (202)"
        );

        let phoenix = unit(21, 78, 4.0, 8.0);
        let thor = unit(203, 52, 8.0, 8.0);
        let immortal = unit(204, 83, 8.5, 8.0);
        let grav_meta = AbilityMeta {
            index: 8,
            name: "GravitonBeam".into(),
            target_kind: "unit_enemy".into(),
            base75689_api_id: GRAVITON_BEAM_ABILITY,
            actor_unit_ids: vec![78],
            cast_range: 6.0,
            energy_cost: 50,
            upgrade_id: 0,
        };
        let grav_dec = execute_action(
            &world,
            &data,
            &map,
            &phoenix,
            &data.units[&78],
            13,
            &dummy_out,
            (1.0, 0.0),
            &[&thor, &immortal],
            &[&thor, &immortal],
            &[],
            &mut ctx2,
            None,
            None,
            &[],
            None,
            None,
            Some(&grav_meta),
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("GravitonBeam must lift non-Massive Immortal");
        assert_eq!(
            grav_dec.target,
            Target::Unit(204),
            "GravitonBeam must skip Massive Thor (203) and lift Immortal (204)"
        );

        let viper = unit(22, 114, 4.0, 8.0);
        let nexus = unit(205, 59, 9.0, 8.0);
        let abduct_meta = AbilityMeta {
            index: 9,
            name: "Abduct".into(),
            target_kind: "unit_enemy".into(),
            base75689_api_id: ABDUCT_ABILITY,
            actor_unit_ids: vec![114],
            cast_range: 9.0,
            energy_cost: 75,
            upgrade_id: 0,
        };
        let abduct_dec = execute_action(
            &world,
            &data,
            &map,
            &viper,
            &data.units[&114],
            13,
            &dummy_out,
            (1.0, 0.0),
            &[&nexus, &thor],
            &[&nexus, &thor],
            &[],
            &mut ctx2,
            None,
            None,
            &[],
            None,
            None,
            Some(&abduct_meta),
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("Abduct must pull non-Structure Thor");
        assert_eq!(
            abduct_dec.target,
            Target::Unit(203),
            "Abduct must skip Structure Nexus (205) and target Thor (203)"
        );
    }

    #[test]
    fn b3_queen_macro_orders_stay_out_of_front_selection() {
        let mut data = UnitData::default();
        data.units.insert(
            126,
            UnitType {
                race: 2,
                movement_speed: 1.31,
                ground_range: 5.0,
                air_range: 7.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.enemies.insert(200, unit(200, 48, 12.0, 8.0));
        for (idx, ab) in [
            QUEEN_INJECT_ABILITY,
            QUEEN_TUMOR_ABILITY,
            BUILD_CREEP_TUMOR_ABILITY,
            SPREAD_TUMOR_ABILITY,
        ]
        .into_iter()
        .enumerate()
        {
            let tag = 10 + idx as u64;
            let mut q = unit(tag, 126, 8.0, 8.0);
            q.orders.push(Order::point(ab, 9.0, 8.0));
            world.allies.insert(tag, q);
        }
        assert!(
            active_front_clusters_for_policy(
                &world,
                &data,
                &[10, 11, 12, 13],
                CombatPolicy::ProHybrid,
            )
            .is_empty(),
            "Queens executing 251/1694/3691/1733 must stay out of ProHybrid front selection"
        );
    }

    #[test]
    fn b4_active_policy_without_weights_errors_and_sha256_matches_nist() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        // When no weights are embedded (normal debug test), active policy without weights_path must error.
        if load_embedded_bundle().ok().flatten().is_none() {
            let mut st = ProPolicyState::default();
            let err = st
                .configure(ProPolicyConfig {
                    policy: CombatPolicy::ProHybrid,
                    weights_path: None,
                    log_path: None,
                    temperature: 0.0,
                    seed: 0,
                })
                .expect_err("ProHybrid without embedded or file weights must fail loudly");
            assert!(err.contains("requires pro_combat_v2 weights"));
        }
    }

    #[test]
    fn b5_throttle_front_proposals_ranks_ready_shot_above_routine_within_cap() {
        let proposals = vec![
            super::super::Proposal {
                tags: vec![1, 2, 3, 4, 5],
                order: Order::point(MOVE, 2.0, 2.0),
                intent: Intent::Routine,
            },
            super::super::Proposal {
                tags: vec![6],
                order: Order::unit(ATTACK, 100),
                intent: Intent::ReadyShot,
            },
            super::super::Proposal {
                tags: vec![7, 8],
                order: Order::point(ATTACK, 10.0, 10.0),
                intent: Intent::Routine,
            },
        ];
        let kept = throttle_front_proposals(proposals, 1);
        assert_eq!(kept.len(), 1, "cap must still be respected");
        assert_eq!(
            kept[0].intent,
            Intent::ReadyShot,
            "Intent::ReadyShot must rank strictly above larger Intent::Routine inside cap"
        );
        assert_eq!(kept[0].tags, vec![6]);
    }

    #[test]
    fn b6_overseer_and_siege_overseer_passive_while_overlord_transport_seeds_front() {
        let mut data = UnitData::default();
        for id in [129u32, 1912, 893] {
            data.units.insert(
                id,
                UnitType {
                    race: 2,
                    movement_speed: 2.62,
                    ..Default::default()
                },
            );
        }
        assert!(!is_hybrid_combat_seed_enemy(&unit(1, 129, 0.0, 0.0), &data));
        assert!(!is_hybrid_combat_seed_enemy(
            &unit(2, 1912, 0.0, 0.0),
            &data
        ));
        assert!(is_hybrid_combat_seed_enemy(&unit(3, 893, 0.0, 0.0), &data));
    }

    #[test]
    fn v25b_stage2_anti_thrash_attacking_drone_sweep_and_lone_flyer_cap() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, gr, ar, spd, structure) in &[
            (74u32, 3i32, 6.0f32, 6.0f32, 4.13f32, false),
            (104, 2, 0.1, 0.0, 3.94, false),
            (84, 3, 0.1, 0.0, 3.94, false),
            (59, 3, 0.0, 0.0, 0.0, true),
            (48, 1, 5.0, 5.0, 3.15, false),
            (112, 2, 0.0, 6.0, 4.72, false),
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    structure,
                    ..Default::default()
                },
            );
        }

        // 1. Stage-2 anti-thrash: busy attacking unit at dt=16 with high P(NoOp) holds order;
        //    stale order at dt=48 refreshes cleanly (zero 16-loop thrash, zero 1-click AFK).
        let mut high_noop_bias = [-10.0_f32; NUM_ACTIONS];
        high_noop_bias[0] = 2.0; // P(NoOp) ~ 0.88 > 0.45
        high_noop_bias[5] = 0.0; // MoveBackShort
        let mut st =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, high_noop_bias, None);
        let mut world = World {
            tick: 256,
            ..World::default()
        };
        let mut stalker = unit(1, 74, 5.0, 8.0);
        stalker.health = 80.0;
        stalker.health_max = 80.0;
        stalker.shield = 80.0;
        stalker.shield_max = 80.0;
        stalker.cooldown = 12.0;
        stalker.orders.push(Order::point(ATTACK, 11.0, 8.0));
        world.allies.insert(1, stalker);
        world.enemies.insert(100, unit(100, 48, 11.0, 8.0));
        st.observe(&world);
        st.accepted(
            240,
            ATTACK,
            Target::Point { x: 11.0, y: 8.0 },
            Intent::Routine,
            &[1],
        );
        let props_16 = st.plan_front(&FramePerception::new(&world), &data, &map, &[1], &[], true);
        assert!(
            props_16.is_empty(),
            "busy attacking unit at dt=16 with P(NoOp)=0.88 must hold instead of thrashing"
        );
        world.tick = 288; // dt = 48 >= STALE_ORDER_REFRESH_LOOPS
        let props_48 = st.plan_front(&FramePerception::new(&world), &data, &map, &[1], &[], true);
        assert!(
            !props_48.is_empty(),
            "stale order at dt=48 must refresh to prevent 1-click AFK lock-in"
        );

        // 2. Attacking Zerg Drones far from home never FleeAway even if worker_v2 predicts FleeAway (5),
        //    and sweep into the mineral line when only the enemy Nexus is locally visible.
        let mut flee_w2 = [-5.0_f32; NUM_WORKER_V2_ACTIONS];
        flee_w2[5] = 4.0; // FleeAway
        flee_w2[3] = 1.0; // FocusLowHpWorker
        let st_wr = state_with_synthetic_bundle(
            CombatPolicy::ProHybrid,
            1,
            None,
            high_noop_bias,
            Some(flee_w2),
        );
        let mut w_hall = World {
            tick: 80,
            ..World::default()
        };
        for i in 0..4u64 {
            w_hall
                .allies
                .insert(10 + i, unit(10 + i, 104, 4.0 + i as f32 * 0.5, 8.0));
        }
        let mut nexus = unit(200, 59, 9.0, 8.0);
        nexus.progress = 1.0;
        w_hall.enemies.insert(200, nexus);
        let mut patch = unit(300, 146, 13.0, 8.0);
        patch.mineral_contents = 1500;
        w_hall.neutral.insert(300, patch);
        let hall_props =
            st_wr.plan_worker_rush_and_repair(&w_hall, &data, &map, &[], &BTreeSet::new());
        assert!(
            hall_props.iter().any(|p| p.order.ability == ATTACK),
            "attacking Drones seeing only enemy Nexus must sweep into mineral line with ATTACK"
        );
        // Now enemy Probes are visible too: healthy Drones must attack (cls 3), NOT FleeAway (cls 5)!
        w_hall.enemies.insert(201, unit(201, 84, 11.0, 8.0));
        let rush_props =
            st_wr.plan_worker_rush_and_repair(&w_hall, &data, &map, &[], &BTreeSet::new());
        assert!(
            rush_props.iter().all(|p| p.order.ability == ATTACK),
            "healthy attacking Zerg Drones must engage Probes instead of FleeAway"
        );

        // 3. Lone Corruptor (no shootable ground target) at >= 10.5t from ground Marines parks instead
        //    of fleeing off-map forever.
        let mut retreat_bias = [-10.0_f32; NUM_ACTIONS];
        retreat_bias[6] = 4.0; // MoveBackRetreat
        let mut st_fly =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);
        let mut w_fly = World {
            tick: 300,
            ..World::default()
        };
        let mut corruptor = unit(50, 112, 2.0, 8.0);
        corruptor.flying = true;
        w_fly.allies.insert(50, corruptor);
        w_fly.enemies.insert(300, unit(300, 48, 13.5, 8.0)); // 11.5t away, ground-only
        st_fly.observe(&w_fly);
        let fly_props =
            st_fly.plan_front(&FramePerception::new(&w_fly), &data, &map, &[50], &[], true);
        assert!(
            fly_props.is_empty(),
            "lone Corruptor >= 10.5t from ground-only Marines must park instead of fleeing off-map"
        );

        // 4. Deployed LiberatorAG (734) never issues manual ATTACK (23) DirectTarget (avoids SC2 ActionResult=209).
        data.units.insert(
            734,
            UnitType {
                race: 1,
                ground_range: 10.0,
                ..Default::default()
            },
        );
        data.units.insert(
            32,
            UnitType {
                race: 1,
                ground_range: 13.0,
                ..Default::default()
            },
        );
        let mut direct_bias = [-10.0_f32; NUM_ACTIONS];
        direct_bias[3] = 5.0; // DirectTarget
        let mut st_lib =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, direct_bias, None);
        let mut w_lib = World {
            tick: 240,
            ..World::default()
        };
        let mut lib = unit(60, 734, 4.0, 8.0);
        lib.flying = true;
        w_lib.allies.insert(60, lib);
        w_lib.enemies.insert(301, unit(301, 32, 12.0, 8.0));
        st_lib.observe(&w_lib);
        let lib_props =
            st_lib.plan_front(&FramePerception::new(&w_lib), &data, &map, &[60], &[], true);
        assert!(
            !lib_props.iter().any(|p| p.order.ability == ATTACK),
            "deployed LiberatorAG (734) must never emit manual ATTACK (23)"
        );

        // 5. SCV repairs damaged Bunker immediately even when enemies sit >10t away (nc25-01).
        data.units.insert(
            45,
            UnitType {
                race: 1,
                ground_range: 0.1,
                movement_speed: 3.94,
                ..Default::default()
            },
        );
        data.units.insert(
            24,
            UnitType {
                race: 1,
                structure: true,
                ground_range: 6.0,
                ..Default::default()
            },
        );
        let mut w_rep = World {
            tick: 560,
            minerals: 200,
            ..World::default()
        };
        let mut bunker = unit(70, 24, 6.0, 8.0);
        bunker.health = 260.0;
        bunker.health_max = 400.0;
        bunker.progress = 1.0;
        w_rep.allies.insert(70, bunker);
        w_rep.allies.insert(71, unit(71, 45, 4.0, 8.0));
        // Enemy is 13t away (> WORKER_THREAT_RADIUS=10t), yet SCV must repair Bunker immediately!
        w_rep.enemies.insert(302, unit(302, 48, 17.0, 8.0));
        let rep_props =
            st_wr.plan_worker_rush_and_repair(&w_rep, &data, &map, &[], &BTreeSet::new());
        assert!(
            rep_props
                .iter()
                .any(|p| p.order.ability == REPAIR_ABILITY && p.order.targets_unit(70)),
            "SCV behind damaged Bunker must emit Repair (316) even when enemies sit 13t away"
        );
    }

    #[test]
    fn v26_zero_lag_reload_exit_compact_kite_and_range_asymmetry_guard() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, gr, ar, spd) in &[
            (74u32, 3i32, 6.0f32, 6.0f32, 4.13f32), // Stalker
            (141, 3, 3.0, 3.0, 3.94),               // Archon
            (73, 3, 0.1, 0.0, 3.15),                // Zealot
            (110, 2, 4.0, 0.0, 3.15),               // Roach
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    ..Default::default()
                },
            );
        }

        // 1. Zero-lag reload-exit: a Stalker currently MOVEing at off-phase tick 252
        //    (252 % 16 = 12 >= 4) hits cooldown == 0.0 with dt == 12 -> must bypass
        //    routine_cooldown_blocks and emit ATTACK immediately instead of waiting for tick 256.
        let mut retreat_bias = [-10.0_f32; NUM_ACTIONS];
        retreat_bias[6] = 4.0; // MoveBackRetreat
        retreat_bias[1] = 1.0; // AttackPointNear
        let mut st =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);
        let mut world = World {
            tick: 252,
            ..World::default()
        };
        let mut stalker = unit(1, 74, 8.0, 8.0);
        stalker.health = 80.0;
        stalker.health_max = 80.0;
        stalker.shield = 80.0;
        stalker.shield_max = 80.0;
        stalker.cooldown = 0.0;
        stalker.orders.push(Order::point(MOVE, 1.0, 8.0));
        world.allies.insert(1, stalker);
        world.enemies.insert(100, unit(100, 110, 13.5, 8.0)); // 5.5t away (in 6t range)
        st.observe(&world);
        st.accepted(
            240,
            MOVE,
            Target::Point { x: 1.0, y: 8.0 },
            Intent::Routine,
            &[1],
        );
        let props = st.plan_front(&FramePerception::new(&world), &data, &map, &[1], &[], true);
        assert!(
            props.iter().any(|p| p.order.ability == ATTACK),
            "ready MOVEing unit on off-phase tick 252 (dt=12) must fire ATTACK immediately"
        );

        // 2. Healthy near-range commitment: fresh tick-0 healthy Stalker at 7.5t does not
        //    retreat with MoveBackRetreat (6) when weapon is ready; it commits to ATTACK.
        let mut st_t0 =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);
        let mut w_t0 = World {
            tick: 0,
            ..World::default()
        };
        let mut s_t0 = unit(2, 74, 6.0, 8.0);
        s_t0.health = 80.0;
        s_t0.health_max = 80.0;
        s_t0.shield = 80.0;
        s_t0.shield_max = 80.0;
        s_t0.cooldown = 0.0;
        w_t0.allies.insert(2, s_t0);
        w_t0.enemies.insert(101, unit(101, 74, 13.5, 8.0)); // 7.5t <= reach(6.8)+5.0
        st_t0.observe(&w_t0);
        let props_t0 = st_t0.plan_front(&FramePerception::new(&w_t0), &data, &map, &[2], &[], true);
        assert!(
            props_t0.iter().any(|p| p.order.ability == ATTACK),
            "healthy tick-0 Stalker near range must ATTACK instead of MoveBackRetreat"
        );

        // 3. Compact reload-kite stride: healthy reloading Stalker choosing MoveBackRetreat (6)
        //    caps stride to <= 3.5t (keeping weapon reach instead of walking 10-14t away).
        let mut st_kite =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);
        let mut w_kite = World {
            tick: 240,
            ..World::default()
        };
        let mut s_kite = unit(3, 74, 8.0, 8.0);
        s_kite.health = 80.0;
        s_kite.health_max = 80.0;
        s_kite.shield = 80.0;
        s_kite.shield_max = 80.0;
        s_kite.cooldown = 16.0; // reloading
        w_kite.allies.insert(3, s_kite);
        w_kite.enemies.insert(102, unit(102, 110, 12.5, 8.0)); // 4.5t away
        st_kite.observe(&w_kite);
        let props_kite =
            st_kite.plan_front(&FramePerception::new(&w_kite), &data, &map, &[3], &[], true);
        let mv = props_kite
            .iter()
            .find(|p| p.order.ability == MOVE)
            .expect("reloading Stalker should emit compact MoveBack kite");
        let (mx, my) = mv.order.point_xy().expect("move point");
        let stride = f64::from(mx - 8.0).hypot(f64::from(my - 8.0));
        assert!(
            (1.1..=3.6).contains(&stride),
            "healthy reloading kite stride must stay compact in [1.25, 3.5], got {stride:.2}"
        );

        // 4. General range-asymmetry / melee anti-kite guard: Archon (3t) and Zealot (0.1t)
        //    reloading at hp_frac=0.40 against longer-range Stalker (6t) must NOT MoveBackShort.
        let mut kite_short_bias = [-10.0_f32; NUM_ACTIONS];
        kite_short_bias[5] = 4.0; // MoveBackShort
        kite_short_bias[1] = 1.0; // AttackPointNear
        let mut st_asym =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, kite_short_bias, None);
        let mut w_asym = World {
            tick: 240,
            ..World::default()
        };
        let mut archon = unit(4, 141, 9.0, 8.0);
        archon.health = 10.0;
        archon.health_max = 10.0;
        archon.shield = 135.0;
        archon.shield_max = 350.0; // ~0.40 hp_frac
        archon.cooldown = 12.0;
        w_asym.allies.insert(4, archon);
        let mut zealot = unit(5, 73, 9.0, 7.0);
        zealot.health = 40.0;
        zealot.health_max = 100.0;
        zealot.shield = 20.0;
        zealot.shield_max = 50.0; // 0.40 hp_frac
        zealot.cooldown = 10.0;
        w_asym.allies.insert(5, zealot);
        w_asym.enemies.insert(103, unit(103, 74, 13.5, 8.0)); // Stalker 6t range at 4.5t away
        st_asym.observe(&w_asym);
        let props_asym = st_asym.plan_front(
            &FramePerception::new(&w_asym),
            &data,
            &map,
            &[4, 5],
            &[],
            true,
        );
        assert!(
            !props_asym.is_empty() && props_asym.iter().all(|p| p.order.ability == ATTACK),
            "shorter-range Archon/Zealot must close/attack vs 6t Stalker instead of futile MoveBackShort"
        );

        // 5. Compact reload stride across ALL 4..=8 directions (MoveForward 4 & MoveLeft 7
        //    must stay <= 3.5t while reloading near combat instead of 8.0t) AND late-reload
        //    micro-kite guard (cd=6.0 < 9.0 must not start a brand-new MoveBackShort).
        let mut fwd_bias = [-10.0_f32; NUM_ACTIONS];
        fwd_bias[4] = 5.0; // MoveForward
        let mut st_fwd_mv =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, fwd_bias, None);
        let mut w_fwd_mv = World {
            tick: 240,
            ..World::default()
        };
        let mut s_fwd_mv = unit(6, 74, 6.0, 8.0);
        s_fwd_mv.health = 80.0;
        s_fwd_mv.health_max = 80.0;
        s_fwd_mv.shield = 80.0;
        s_fwd_mv.shield_max = 80.0;
        s_fwd_mv.cooldown = 16.0;
        w_fwd_mv.allies.insert(6, s_fwd_mv);
        w_fwd_mv.enemies.insert(104, unit(104, 74, 13.5, 8.0)); // 7.5t <= reach(6)+4
        st_fwd_mv.observe(&w_fwd_mv);
        let fwd_mv_props = st_fwd_mv.plan_front(
            &FramePerception::new(&w_fwd_mv),
            &data,
            &map,
            &[6],
            &[],
            true,
        );
        let fmv = fwd_mv_props
            .iter()
            .find(|p| p.order.ability == MOVE)
            .expect("reloading Stalker MoveForward should emit compact move");
        let (fx, fy) = fmv.order.point_xy().expect("fwd point");
        let fstride = f64::from(fx - 6.0).hypot(f64::from(fy - 8.0));
        assert!(
            (1.1..=3.6).contains(&fstride),
            "reloading MoveForward stride near combat must be <= 3.5t (not 8t), got {fstride:.2}"
        );

        let mut st_late =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, kite_short_bias, None);
        let mut w_late = World {
            tick: 240,
            ..World::default()
        };
        let mut s_late = unit(7, 74, 8.0, 8.0);
        s_late.health = 80.0;
        s_late.health_max = 80.0;
        s_late.shield = 80.0;
        s_late.shield_max = 80.0;
        s_late.cooldown = 6.0; // < 9.0 loops left before next shot!
        w_late.allies.insert(7, s_late);
        w_late.enemies.insert(105, unit(105, 110, 13.0, 8.0)); // 5.0t <= reach(6)+1
        st_late.observe(&w_late);
        let late_props =
            st_late.plan_front(&FramePerception::new(&w_late), &data, &map, &[7], &[], true);
        assert!(
            late_props.iter().all(|p| p.order.ability != MOVE),
            "Stalker with cd=6.0 (< 9.0) must not start a brand-new backward kite right before shooting"
        );
    }

    #[test]
    fn v26_focus_volley_no_overkill_and_no_out_of_range_frontline_chase() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        let stalker_weapon = crate::world::Weapon {
            target_type: 3,
            damage: 13.0,
            attacks: 1,
            range: 6.0,
            speed: 1.34,
            ..Default::default()
        };
        data.units.insert(
            74,
            UnitType {
                race: 3,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                weapons: vec![stalker_weapon],
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                race: 1,
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );

        // 1. Coordinated non-overkilling focus-fire volley: 5 ready Stalkers face two enemies:
        //    Enemy 100 has 25 HP (lethal in 2 Stalker shots of 13 dmg), Enemy 101 has 38 HP
        //    (lethal in 3 Stalker shots). Exactly 2 Stalkers focus Enemy 100 and 3 focus Enemy 101!
        let mut atk_bias = [-10.0_f32; NUM_ACTIONS];
        atk_bias[1] = 4.0; // AttackPointNear
        let mut st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);
        let mut world = World {
            tick: 240,
            ..World::default()
        };
        for i in 0..5u64 {
            let mut s = unit(1 + i, 74, 5.0, 6.0 + i as f32 * 0.8);
            s.health = 80.0;
            s.health_max = 80.0;
            s.shield = 80.0;
            s.shield_max = 80.0;
            s.cooldown = 0.0;
            world.allies.insert(1 + i, s);
        }
        let mut e1 = unit(100, 48, 10.0, 8.0);
        e1.health = 25.0;
        e1.health_max = 45.0;
        world.enemies.insert(100, e1);
        let mut e2 = unit(101, 48, 10.0, 7.2);
        e2.health = 38.0;
        e2.health_max = 45.0;
        world.enemies.insert(101, e2);

        st.observe(&world);
        let props = st.plan_front(
            &FramePerception::new(&world),
            &data,
            &map,
            &[1, 2, 3, 4, 5],
            &[],
            true,
        );
        let on_e1: usize = props
            .iter()
            .filter(|p| p.order.ability == ATTACK && p.order.targets_unit(100))
            .map(|p| p.tags.len())
            .sum();
        let on_e2: usize = props
            .iter()
            .filter(|p| p.order.ability == ATTACK && p.order.targets_unit(101))
            .map(|p| p.tags.len())
            .sum();
        assert_eq!(
            on_e1, 2,
            "exactly 2 Stalkers should finish 25 HP enemy without overkill"
        );
        assert_eq!(
            on_e2, 3,
            "remaining 3 Stalkers should volley the 38 HP secondary enemy"
        );

        // 2. DirectTarget (3) must NOT chase an out-of-range wounded enemy past a closer (>=2t)
        //    frontline armed enemy.
        let mut dt_bias = [-10.0_f32; NUM_ACTIONS];
        dt_bias[3] = 5.0; // DirectTarget
        let mut st_dt =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, dt_bias, None);
        let mut w_dt = World {
            tick: 240,
            ..World::default()
        };
        let mut s = unit(10, 74, 4.0, 8.0);
        s.health = 80.0;
        s.health_max = 80.0;
        s.shield = 80.0;
        s.shield_max = 80.0;
        s.cooldown = 0.0;
        w_dt.allies.insert(10, s);
        let mut front_enemy = unit(200, 48, 8.5, 8.0); // 4.5t away (in range!)
        front_enemy.health = 45.0;
        front_enemy.health_max = 45.0;
        w_dt.enemies.insert(200, front_enemy);
        let mut back_wounded = unit(201, 48, 13.5, 8.0); // 9.5t away (out of range, >=2t farther!)
        back_wounded.health = 5.0;
        back_wounded.health_max = 45.0;
        w_dt.enemies.insert(201, back_wounded);

        st_dt.observe(&w_dt);
        let dt_props =
            st_dt.plan_front(&FramePerception::new(&w_dt), &data, &map, &[10], &[], true);
        assert!(
            !dt_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(201)),
            "DirectTarget must not chase out-of-range wounded enemy 201 past closer frontline enemy 200"
        );
    }

    #[test]
    fn v26_throttle_squad_preservation_blink_cover_and_disruptor_nova() {
        // 1. throttle_front_proposals with max_routine == 2 preserves a large (>=3 unit) squad
        //    Routine proposal when 2 small ReadyShot proposals would otherwise crowd it out.
        let p_shot1 = super::super::Proposal {
            order: Order::unit(ATTACK, 100),
            tags: vec![1],
            intent: Intent::ReadyShot,
        };
        let p_shot2 = super::super::Proposal {
            order: Order::unit(ATTACK, 101),
            tags: vec![2],
            intent: Intent::ReadyShot,
        };
        let p_squad = super::super::Proposal {
            order: Order::point(ATTACK, 10.0, 8.0),
            tags: vec![3, 4, 5, 6],
            intent: Intent::Routine,
        };
        let kept = throttle_front_proposals(vec![p_shot1, p_shot2, p_squad], 2);
        assert_eq!(kept.len(), 2);
        assert_eq!(kept[0].intent, Intent::ReadyShot);
        assert_eq!(kept[1].intent, Intent::Routine);
        assert_eq!(kept[1].tags, vec![3, 4, 5, 6]);

        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, gr, ar, spd) in &[
            (74u32, 3i32, 6.0f32, 6.0f32, 4.13f32), // Stalker
            (141, 3, 3.0, 3.0, 3.94),               // Archon
            (733, 3, 0.0, 0.0, 5.95),               // DisruptorPhased (Nova orb)
            (48, 1, 5.0, 5.0, 3.15),                // Marine
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    ..Default::default()
                },
            );
        }

        // 2. Cover-retaining defensive Blink in PvP Stalker-vs-Stalker: wounded front Stalker
        //    covered by healthier frontline ally blinks to a back-row tile strictly behind ally
        //    while staying inside 6t weapon reach!
        let mut w_cov = World {
            tick: 240,
            ..World::default()
        };
        w_cov.upgrades.push(87);
        let mut wounded = unit(1, 74, 8.5, 8.0);
        wounded.health = 50.0;
        wounded.health_max = 80.0;
        wounded.shield = 0.0;
        wounded.shield_max = 80.0;
        wounded.cooldown = 16.0;
        wounded.ready = Some(vec![BLINK_ABILITY]);
        let mut cover_ally = unit(2, 74, 7.5, 8.8);
        cover_ally.health = 80.0;
        cover_ally.health_max = 80.0;
        cover_ally.shield = 80.0;
        cover_ally.shield_max = 80.0;
        let mut enemy_s = unit(100, 74, 12.0, 8.0);
        enemy_s.health = 80.0;
        enemy_s.health_max = 80.0;
        enemy_s.shield = 80.0;
        enemy_s.shield_max = 80.0;
        w_cov.allies.insert(1, wounded.clone());
        w_cov.allies.insert(2, cover_ally.clone());
        w_cov.enemies.insert(100, enemy_s.clone());
        let blink_pt = choose_defensive_blink_point(
            &w_cov,
            &data,
            &map,
            &wounded,
            data.units.get(&74).unwrap(),
            &[&enemy_s],
            &[&wounded, &cover_ally],
            &[],
            false,
            50.0 / 160.0,
            false,
        )
        .expect("wounded Stalker covered by healthy ally should find back-row Blink tile");
        let dist_to_enemy = distance_sq(blink_pt, xy(&enemy_s)).sqrt();
        let cover_dist = distance_sq(xy(&cover_ally), xy(&enemy_s)).sqrt();
        assert!(
            dist_to_enemy <= 6.8 + 0.05 && dist_to_enemy > cover_dist + 0.9,
            "Tier-1B Blink must land behind covering ally ({cover_dist:.2}t) yet inside 6.8t reach, got {dist_to_enemy:.2}t"
        );

        // 3. Suicidal healthy forward Blink into Archon (range 3.0 <= 3.5) within 4.0t is blocked!
        let mut blink_fwd_bias = [-10.0_f32; NUM_ACTIONS];
        blink_fwd_bias[12] = 6.0; // CastMovement (Blink)
        let mut st_fwd =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, blink_fwd_bias, None);
        let mut w_fwd = World {
            tick: 240,
            ..World::default()
        };
        w_fwd.upgrades.push(87);
        for i in 0..4u64 {
            let mut s = unit(10 + i, 74, 4.0, 6.5 + i as f32 * 0.9);
            s.health = 80.0;
            s.health_max = 80.0;
            s.shield = 80.0;
            s.shield_max = 80.0;
            s.cooldown = 0.0;
            s.ready = Some(vec![BLINK_ABILITY]);
            w_fwd.allies.insert(10 + i, s);
        }
        let mut archon = unit(200, 141, 10.0, 8.0);
        archon.health = 10.0;
        archon.health_max = 10.0;
        archon.shield = 60.0;
        archon.shield_max = 350.0; // low HP finish target, yet an Archon!
        w_fwd.enemies.insert(200, archon);
        st_fwd.observe(&w_fwd);
        let fwd_props = st_fwd.plan_front(
            &FramePerception::new(&w_fwd),
            &data,
            &map,
            &[10, 11, 12, 13],
            &[],
            true,
        );
        assert!(
            fwd_props.iter().all(|p| p.order.ability != BLINK_ABILITY),
            "healthy Stalker must never Blink forward into <4t of an Archon (ground_range 3.0)"
        );

        // 4. DisruptorPhased (733) is included in perception::combat_units AND steers toward
        //    the clustered enemy ground squad while avoiding friendly ground units!
        let mut w_nova = World {
            tick: 240,
            ..World::default()
        };
        w_nova
            .allies
            .insert(30, unit(30, DISRUPTOR_NOVA_KIND, 5.0, 8.0));
        // Friendly Stalker near solo enemy at (9.0, 5.0) -> friendly-fire penalized!
        w_nova.allies.insert(31, unit(31, 74, 9.2, 5.0));
        w_nova.enemies.insert(300, unit(300, 48, 9.0, 5.0));
        // Dense enemy cluster of 3 Marines at (10.0, 11.0) with no allies nearby -> optimal target!
        w_nova.enemies.insert(301, unit(301, 48, 10.0, 10.8));
        w_nova.enemies.insert(302, unit(302, 48, 10.2, 11.2));
        w_nova.enemies.insert(303, unit(303, 48, 9.8, 11.2));
        let frame_nova = FramePerception::new(&w_nova);
        assert!(
            crate::perception::combat_units(&w_nova, &data).contains(&30),
            "perception::combat_units must include active DisruptorPhased (733) orbs"
        );
        let mut st_nova =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, blink_fwd_bias, None);
        st_nova.observe(&w_nova);
        let nova_props = st_nova.plan_front(&frame_nova, &data, &map, &[30], &[], true);
        let nova_mv = nova_props
            .iter()
            .find(|p| p.order.ability == MOVE && p.tags == vec![30])
            .expect("DisruptorPhased (733) must emit MOVE steering toward enemy cluster");
        let (nx, ny) = nova_mv.order.point_xy().expect("nova steer point");
        assert!(
            ny > 9.5 && nx > 8.5,
            "Disruptor Nova must steer toward clean 3-Marine cluster near (10, 11), not ally-adjacent solo Marine near (9, 5); got ({nx:.2}, {ny:.2})"
        );
    }

    #[test]
    fn v26b_full_game_reject_guards_and_midpoint_in_range_return() {
        let mut data = UnitData::default();
        data.units.insert(
            126,
            UnitType {
                race: 2,
                ground_range: 5.0,
                air_range: 7.0,
                movement_speed: 2.62,
                ..Default::default()
            },
        );
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                race: 1,
                ground_range: 0.1,
                movement_speed: 3.94,
                ..Default::default()
            },
        );
        data.units.insert(
            24,
            UnitType {
                race: 1,
                structure: true,
                mineral_cost: 100,
                vespene_cost: 0,
                ..Default::default()
            },
        );
        data.units.insert(
            27,
            UnitType {
                race: 1,
                structure: true,
                mineral_cost: 150,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        data.units.insert(
            49,
            UnitType {
                race: 1,
                ground_range: 5.0,
                movement_speed: 5.25,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                race: 3,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );

        // 1. Transfuse (1664) must ignore under-construction allies (progress < 0.999)
        //    to avoid SC2 ActionResult(150) CantTargetUnderConstructionUnits.
        let queen = unit(1, 126, 6.0, 8.0);
        let mut morphing_hatch = unit(2, 86, 8.0, 8.0);
        morphing_hatch.health = 400.0;
        morphing_hatch.health_max = 1500.0;
        morphing_hatch.progress = 0.45;
        assert!(
            choose_transfuse_patient(&queen, &data, &[&morphing_hatch], 9.0).is_none(),
            "Transfuse must skip under-construction Hatchery (progress=0.45)"
        );
        let mut ready_hatch = morphing_hatch.clone();
        ready_hatch.tag = 3;
        ready_hatch.progress = 1.0;
        assert_eq!(
            choose_transfuse_patient(&queen, &data, &[&morphing_hatch, &ready_hatch], 9.0)
                .map(|u| u.tag),
            Some(3),
            "Transfuse must pick completed damaged Hatchery (progress=1.0)"
        );

        // 2. Repair (316) must require minerals >= 1 AND (vespene >= 1 if target costs gas)
        //    to avoid SC2 ActionResult(10) NotEnoughVespene.
        let mut w_rep = World {
            minerals: 100,
            vespene: 0,
            ..World::default()
        };
        let scv = unit(10, 45, 5.0, 8.0);
        let mut factory = unit(11, 27, 7.0, 8.0);
        factory.health = 600.0;
        factory.health_max = 1250.0;
        factory.progress = 1.0;
        w_rep.allies.insert(10, scv.clone());
        w_rep.allies.insert(11, factory.clone());
        assert!(
            find_repair_target(&w_rep, &data, &scv).is_none(),
            "Repair must skip gas-costing Factory (vespene_cost=100) when vespene == 0"
        );
        // Add a mineral-only Bunker -> SCV repairs Bunker even at 0 gas!
        let mut bunker = unit(12, 24, 7.0, 9.0);
        bunker.health = 200.0;
        bunker.health_max = 400.0;
        bunker.progress = 1.0;
        w_rep.allies.insert(12, bunker);
        assert_eq!(
            find_repair_target(&w_rep, &data, &scv).map(|u| u.tag),
            Some(12),
            "Repair must still pick mineral-only Bunker when minerals=100, vespene=0"
        );
        // With vespene > 0, Factory becomes eligible too; with minerals == 0, nothing is eligible.
        w_rep.vespene = 25;
        assert!(find_repair_target(&w_rep, &data, &scv).is_some());
        w_rep.minerals = 0;
        assert!(
            find_repair_target(&w_rep, &data, &scv).is_none(),
            "Repair must return None when minerals == 0"
        );

        // 3. KD8Charge (2588) must skip unpathable tiles to avoid SC2 ActionResult(41).
        let unpathable_map = test_map([0x00; 32]);
        let pathable_map = test_map([0xff; 32]);
        let w_kd8 = World::default();
        let reaper = unit(20, 49, 4.0, 8.0);
        let target_q = unit(200, 126, 8.0, 8.0);
        let mut ctx = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };
        assert!(
            choose_aoe_target_point(
                &data,
                &reaper,
                KD8_CHARGE_ABILITY,
                5.0,
                &[&target_q],
                &[],
                &mut ctx,
                Some((&w_kd8, &unpathable_map)),
            )
            .is_none(),
            "KD8Charge must return None on fully unpathable terrain"
        );
        assert!(
            choose_aoe_target_point(
                &data,
                &reaper,
                KD8_CHARGE_ABILITY,
                5.0,
                &[&target_q],
                &[],
                &mut ctx,
                Some((&w_kd8, &pathable_map)),
            )
            .is_some(),
            "KD8Charge must succeed on clear pathable ground"
        );

        // 4. Midpoint weapon_ready_return: in-range ready MOVEing Stalker (dist=5.5 <= reach+1.5)
        //    fires immediately at dt=8 (off-phase tick 248), whereas out-of-range (dist=9.5) waits until dt=12.
        let mut retreat_bias = [-10.0_f32; NUM_ACTIONS];
        retreat_bias[6] = 4.0;
        retreat_bias[1] = 1.0;
        let mut st_in =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);
        let mut w_in = World {
            tick: 248,
            ..World::default()
        };
        let mut s_in = unit(30, 74, 6.0, 8.0);
        s_in.health = 80.0;
        s_in.health_max = 80.0;
        s_in.shield = 80.0;
        s_in.shield_max = 80.0;
        s_in.cooldown = 0.0;
        s_in.orders.push(Order::point(MOVE, 1.0, 8.0));
        w_in.allies.insert(30, s_in);
        w_in.enemies.insert(300, unit(300, 74, 11.5, 8.0)); // 5.5t <= reach(6)+1.5
        st_in.observe(&w_in);
        st_in.accepted(
            240,
            MOVE,
            Target::Point { x: 1.0, y: 8.0 },
            Intent::Routine,
            &[30],
        );
        let in_props = st_in.plan_front(
            &FramePerception::new(&w_in),
            &data,
            &pathable_map,
            &[30],
            &[],
            true,
        );
        assert!(
            in_props.iter().any(|p| p.order.ability == ATTACK),
            "in-range ready MOVEing Stalker must fire at dt=8 (4L lag)"
        );
    }

    #[test]
    fn v27_schema_pf_static_defense_tank_clamp_and_outnumbered_disengage() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, gr, ar, spd, food, structure) in &[
            (32u32, 1i32, 13.0f32, 0.0f32, 0.0f32, 3.0f32, false), // SiegeTankSieged
            (105, 2, 0.1, 0.0, 4.13, 0.5, false),                  // Zergling
            (110, 2, 4.0, 0.0, 3.15, 2.0, false),                  // Roach
            (66, 3, 7.0, 7.0, 0.0, 0.0, true),                     // PhotonCannon
            (130, 1, 6.0, 0.0, 0.0, 0.0, true),                    // PlanetaryFortress
            (86, 2, 0.0, 0.0, 0.0, 0.0, true),                     // Hatchery
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    food_required: food,
                    structure,
                    ..Default::default()
                },
            );
        }

        // 1. Legacy 86-unit bundle fallback for PlanetaryFortress (130) & non-sorted unit_ids lookup.
        let mut bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        assert_eq!(
            bundle.unit_prop(130),
            [6.0, 0.0, 0.0, 0.70, 0.0, 0.0, 1.0, 1.0],
            "legacy bundle without 130 must return exact PF properties"
        );
        bundle.unit_ids.push(130);
        bundle
            .unit_props
            .push([6.0, 0.0, 0.0, 0.70, 0.0, 0.0, 1.0, 1.0]);
        assert_eq!(
            bundle.unit_idx(130),
            bundle.unit_ids.len() - 1,
            "linear scan unit_idx must locate appended PlanetaryFortress (130) at end"
        );
        assert_eq!(default_spell_threshold(BLINK_ABILITY), 0.22);

        // 2. Armed static defenses (PhotonCannon 66 + PlanetaryFortress 130) counted in enemy_combat.
        let mut w_sd = World {
            tick: 240,
            ..World::default()
        };
        let roach = unit(1, 110, 6.0, 8.0);
        let cannon = unit(100, 66, 11.0, 8.0);
        let pf = unit(101, 130, 12.0, 8.0);
        w_sd.allies.insert(1, roach.clone());
        w_sd.enemies.insert(100, cannon.clone());
        w_sd.enemies.insert(101, pf.clone());
        let feats = build_features(
            &bundle,
            &w_sd,
            &map,
            &roach,
            2,
            0,
            (1.0, 0.0),
            &[&cannon, &pf],
            &[&cannon, &pf],
            &[],
            &[],
            None,
            None,
            None,
            &[],
        );
        assert!(
            feats.actor_feats[11] > 0.0,
            "armed static defenses (Cannon + PF) must count in enemy_combat actor_feats[11], got {}",
            feats.actor_feats[11]
        );

        // 3. SiegeTankSieged (32) strict 2.0..=13.0t direct-target clamp.
        let mut dt_bias = [-10.0_f32; NUM_ACTIONS];
        dt_bias[3] = 5.0; // DirectTarget
        let mut st_tank =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, dt_bias, None);
        let mut w_tank = World {
            tick: 240,
            ..World::default()
        };
        let mut tank = unit(10, 32, 2.0, 8.0);
        tank.radius = 0.875;
        let mut ling_far = unit(200, 105, 15.7, 8.0); // 13.7t > 13.0t
        ling_far.radius = 0.375;
        w_tank.allies.insert(10, tank);
        w_tank.enemies.insert(200, ling_far);
        st_tank.observe(&w_tank);
        let far_props = st_tank.plan_front(
            &FramePerception::new(&w_tank),
            &data,
            &map,
            &[10],
            &[],
            true,
        );
        assert!(
            far_props.is_empty(),
            "SiegeTankSieged must not manual-target Zergling at 13.7t (> 13.0t)"
        );
        w_tank.enemies.get_mut(&200).unwrap().x = 14.0; // 12.0t <= 13.0t
        let ok_props = st_tank.plan_front(
            &FramePerception::new(&w_tank),
            &data,
            &map,
            &[10],
            &[],
            true,
        );
        assert!(
            ok_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(200)),
            "SiegeTankSieged must still target enemy cleanly at 12.0t (<= 13.0t)"
        );
        // Edge-to-edge min range guard: Zealot (r=0.50) at center 3.37t from Tank (r=0.875)
        // has edge distance 1.995t (< 2.25t) -> must NOT manual-target (prevents 23/210).
        let zealot_close = w_tank.enemies.get_mut(&200).unwrap();
        zealot_close.kind = 73;
        zealot_close.radius = 0.50;
        zealot_close.x = 2.0 + 3.37;
        let close_props = st_tank.plan_front(
            &FramePerception::new(&w_tank),
            &data,
            &map,
            &[10],
            &[],
            true,
        );
        assert!(
            close_props.is_empty(),
            "SiegeTankSieged must not manual-target Zealot at 3.37t center (edge 1.995t < 2.25t)"
        );

        // 4. Away-from-home severely-outnumbered disengage: MUST NOT trigger on tactical drills
        // (< 12 workers), and MUST disengage toward home in full-game macro (>= 12 workers +
        // >= 8 supply home-rally reinforcements).
        let mut atk_bias = [-10.0_f32; NUM_ACTIONS];
        atk_bias[1] = 6.0;
        let mut st_dis =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);
        let mut w_dis = World {
            tick: 240,
            ..World::default()
        };
        let mut hatch = unit(50, 86, 4.0, 8.0);
        hatch.progress = 1.0;
        w_dis.allies.insert(50, hatch);
        for i in 0..5u64 {
            w_dis
                .allies
                .insert(60 + i, unit(60 + i, 110, 6.0 + i as f32 * 0.5, 8.0));
        }
        let mut vanguard = unit(70, 110, 40.0, 8.0);
        vanguard.health = 145.0;
        vanguard.health_max = 145.0;
        w_dis.allies.insert(70, vanguard);
        w_dis.enemies.insert(300, unit(300, 130, 45.0, 8.0));
        w_dis.enemies.insert(301, unit(301, 130, 45.0, 9.0));
        w_dis.enemies.insert(302, unit(302, 66, 45.0, 7.0));
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut wide_map = MapInfo::decode(&bytes).unwrap();
        wide_map.start_locations = vec![(4.0, 8.0)];
        st_dis.observe(&w_dis);
        // Without >= 12 workers (tactical drill / multi-front skirmish), must NOT force Escape!
        let drill_props = st_dis.plan_front(
            &FramePerception::new(&w_dis),
            &data,
            &wide_map,
            &[70],
            &[],
            true,
        );
        assert!(
            !drill_props.iter().any(|p| p.intent == Intent::Escape),
            "tactical drill without >=12 workers must not trigger full-game home disengage: {drill_props:?}"
        );
        // With >= 12 workers (real full-game macro) + >= 8 supply home-rally reinforcements, disengage!
        for i in 0..12u64 {
            w_dis
                .allies
                .insert(400 + i, unit(400 + i, 104, 5.0 + i as f32 * 0.1, 8.0));
        }
        let dis_props = st_dis.plan_front(
            &FramePerception::new(&w_dis),
            &data,
            &wide_map,
            &[70],
            &[],
            true,
        );
        assert!(
            dis_props
                .iter()
                .any(|p| p.order.ability == MOVE && p.intent == Intent::Escape),
            "crushed away-from-home vanguard in full game with >=12 workers & >=8 supply home reinforcements must disengage toward home, got {dis_props:?}"
        );
    }

    #[test]
    fn v28_q_critic_hl_gauss_rerank_and_tank_ff_guard() {
        // 1. apply_q_rerank: beta == 0.0 -> exact zero delta; active_only leaves 0,11,12,13 untouched;
        //    min_pro_prob blocks OOD actions even with huge Q; in-support actions rerank cleanly.
        let base_logits = [
            2.0_f32, 1.0, 0.9, 0.2, -10.0, 0.8, 0.1, 0.0, 0.0, -5.0, -5.0, 1.5, 1.2, 0.9,
        ];
        let q_vals = [
            5.0_f32, -0.5, 0.8, 0.2, 10.0, 0.9, -0.4, 0.0, 0.0, 0.0, 0.0, 5.0, 5.0, 5.0,
        ];
        let cfg = QRerankConfig {
            beta: 0.5,
            beta_by_race: Some([2.5, 3.5, 4.0]),
            min_pro_prob: 0.03,
            q_clip: 1.0,
            active_only: true,
        };
        assert_eq!(cfg.beta_for_race(0), 2.5);
        assert_eq!(cfg.beta_for_race(1), 3.5);
        assert_eq!(cfg.beta_for_race(2), 4.0);
        let cfg_fallback = QRerankConfig {
            beta_by_race: None,
            ..cfg
        };
        assert_eq!(cfg_fallback.beta_for_race(0), 0.5);
        let mut l_zero = base_logits;
        apply_q_rerank(&mut l_zero, &q_vals, Some(0.1), 0.0, &cfg);
        assert_eq!(l_zero, base_logits, "beta=0.0 must be exact zero delta");

        let mut l_rerank = base_logits;
        apply_q_rerank(&mut l_rerank, &q_vals, Some(0.1), 0.5, &cfg);
        assert_eq!(l_rerank[0], base_logits[0], "NoOp (0) must stay unshifted");
        assert_eq!(
            l_rerank[11], base_logits[11],
            "CastSelf (11) must stay unshifted"
        );
        assert_eq!(
            l_rerank[12], base_logits[12],
            "CastPoint (12) must stay unshifted"
        );
        assert_eq!(
            l_rerank[13], base_logits[13],
            "CastUnit (13) must stay unshifted"
        );
        assert_eq!(
            l_rerank[4], base_logits[4],
            "OOD action below min_pro_prob must stay unshifted despite Q=10"
        );
        assert!(
            l_rerank[2] > l_rerank[1],
            "higher-Q in-support action 2 should overtake action 1"
        );

        // 2. HL-Gauss mid-bin expectation (51 bins on [-1, 1]): sharp peak on bin 50 -> +0.9804.
        let mut peak = vec![-100.0_f32; 51];
        peak[50] = 0.0;
        let expected_top = hl_gauss_expected(&peak, -1.0, 2.0 / 51.0);
        assert!(
            (expected_top - (-1.0 + 50.5 * 2.0 / 51.0)).abs() < 1e-5,
            "unexpected HL-Gauss top bin expectation: {expected_top}"
        );

        // 3. SiegeTankSieged friendly-fire guard skips enemy surrounded by friendly melee clump.
        let mut data_ff = UnitData::default();
        data_ff.units.insert(
            48,
            UnitType {
                mineral_cost: 50,
                ..Default::default()
            },
        );
        data_ff.units.insert(
            105,
            UnitType {
                mineral_cost: 25,
                ..Default::default()
            },
        );
        let mut w_ff = World::default();
        let tank = unit(1, 32, 0.0, 0.0);
        let ling = unit(10, 105, 8.0, 0.0);
        let m1 = unit(2, 48, 8.4, 0.2);
        let m2 = unit(3, 48, 8.4, -0.2);
        let m3 = unit(4, 48, 7.6, 0.0);
        w_ff.allies.insert(1, tank.clone());
        w_ff.allies.insert(2, m1.clone());
        w_ff.allies.insert(3, m2.clone());
        w_ff.allies.insert(4, m3.clone());
        w_ff.enemies.insert(10, ling.clone());
        assert!(
            sieged_tank_friendly_splash_unsafe(
                &w_ff,
                &data_ff,
                &tank,
                &ling,
                &[&m1, &m2, &m3],
                &[&ling]
            ),
            "SiegeTankSieged must avoid shelling lone Zergling surrounded by 3 Marines"
        );
        assert!(
            !sieged_tank_friendly_splash_unsafe(&w_ff, &data_ff, &tank, &ling, &[], &[&ling]),
            "SiegeTankSieged should target isolated Zergling freely"
        );
    }

    #[test]
    fn v28b_looped_q_critic_allied_bile_dodge_and_medivac_static_aa_peel() {
        // 1. Contract A looped QCriticWeights (loop_steps=3) changes output vs legacy loop_ln=None
        //    and validates cleanly.
        let mut bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        let mk_head = |looped: bool| QHeadWeights {
            fc1: LinearLayer {
                w: vec![vec![0.02; HEAD_HIDDEN_DIM]; 4],
                b: vec![0.1, 0.2, 0.3, 0.4],
            },
            loop_ln: looped.then(|| LayerNormParams {
                w: vec![1.0; 4],
                b: vec![0.0; 4],
            }),
            loop_fc1: looped.then(|| LinearLayer {
                w: vec![vec![0.15; 4]; 3],
                b: vec![0.05; 3],
            }),
            loop_fc2: looped.then(|| LinearLayer {
                w: vec![vec![0.2; 3]; 4],
                b: vec![0.02; 4],
            }),
            step_emb: None,
            q_bins: LinearLayer {
                w: vec![vec![0.25; 4]; NUM_ACTIONS],
                b: (0..NUM_ACTIONS).map(|i| i as f32 * 0.01).collect(),
            },
            v_bins: Some(LinearLayer {
                w: vec![vec![0.2; 4]],
                b: vec![0.05],
            }),
        };
        let input = ForwardInput {
            race_idx: 0,
            actor_kind_idx: 1,
            prev_orders: [0; PREV_HISTORY_LEN],
            actor_feats: [0.2; ACTOR_FEAT_DIM],
            actor_feats_v4: [0.0; ACTOR_HAZARD_DIM_V4],
            actor_feats_v5: [0.0; ACTOR_FIGHT_COND_DIM_V5],
            enemy_kind_idx: [0; K_ENEMIES],
            enemy_mask: [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
            enemy_feats: [[0.1; ENEMY_FEAT_DIM]; K_ENEMIES],
            enemy_feats_v3: [[0.0; 2]; K_ENEMIES],
            enemy_feats_v5: [[0.0; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES],
            ally_kind_idx: [0; K_ALLIES],
            ally_mask: [0.0; K_ALLIES],
            ally_feats: [[0.0; ALLY_FEAT_DIM]; K_ALLIES],
        };
        bundle.q_critic = Some(QCriticWeights {
            hidden_dim: 4,
            n_bins: 1,
            v_min: -1.0,
            v_max: 1.0,
            loop_steps: 1,
            loop_mid_dim: None,
            heads: [mk_head(false), mk_head(false), mk_head(false)],
        });
        bundle.validate().expect("legacy q_critic valid");
        let out_legacy = bundle.forward(&input, false);

        bundle.q_critic = Some(QCriticWeights {
            hidden_dim: 4,
            n_bins: 1,
            v_min: -1.0,
            v_max: 1.0,
            loop_steps: 3,
            loop_mid_dim: Some(3),
            heads: [mk_head(true), mk_head(true), mk_head(true)],
        });
        bundle.validate().expect("looped q_critic valid");
        let out_loop3 = bundle.forward(&input, false);
        assert!(
            (out_loop3.v_value.unwrap() - out_legacy.v_value.unwrap()).abs() > 1e-3,
            "looped Q-critic residual steps must refine V(s)"
        );

        // 2. Melee ally standing inside a friendly Corrosive Bile (Effect.id == 11, alliance == 1)
        //    steps cleanly out (Intent::Escape, MOVE) even when policy prefers DirectTarget.
        let mut atk_bias = [-10.0_f32; NUM_ACTIONS];
        atk_bias[3] = 8.0; // strong DirectTarget bias
        let mut st_bile =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);
        let mut data = UnitData::default();
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                movement_speed: 4.13,
                mineral_cost: 25,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                mineral_cost: 50,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                mineral_cost: 100,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        data.units.insert(
            23,
            UnitType {
                structure: true,
                air_range: 7.0,
                mineral_cost: 100,
                ..Default::default()
            },
        );
        let map = test_map([0xff; 32]);
        let mut w_bile = World {
            tick: 240,
            ..Default::default()
        };
        let mut ling = unit(10, 105, 8.0, 8.0);
        ling.radius = 0.375;
        w_bile.allies.insert(10, ling);
        w_bile.enemies.insert(200, unit(200, 48, 9.0, 8.0));
        w_bile.effects.push(crate::world::Effect {
            id: 11,
            alliance: 1, // friendly Corrosive Bile!
            positions: vec![(8.2, 8.0)],
            radius: 1.5,
            owner: 1,
        });
        st_bile.observe(&w_bile);
        let hz = crate::defense::hazards(&w_bile);
        let bile_props = st_bile.plan_front(
            &FramePerception::new(&w_bile),
            &data,
            &map,
            &[10],
            &hz,
            true,
        );
        assert!(
            bile_props
                .iter()
                .any(|p| p.order.ability == MOVE && p.intent == Intent::Escape),
            "melee Zergling inside friendly Corrosive Bile must step out, got {bile_props:?}"
        );

        // 3. Medivac (54) inside enemy Missile Turret (23) static-AA range peels outside AA reach.
        let mut noop_bias = [-10.0_f32; NUM_ACTIONS];
        noop_bias[0] = 8.0; // policy prefers NoOp
        let mut st_med =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, noop_bias, None);
        let mut w_med = World {
            tick: 240,
            ..Default::default()
        };
        let mut med = unit(30, 54, 7.0, 8.0);
        med.flying = true;
        med.radius = 0.75;
        let mut turret = unit(300, 23, 12.0, 8.0);
        turret.progress = 1.0;
        turret.radius = 0.75;
        w_med.allies.insert(30, med);
        w_med.enemies.insert(300, turret);
        st_med.observe(&w_med);
        let med_props =
            st_med.plan_front(&FramePerception::new(&w_med), &data, &map, &[30], &[], true);
        assert!(
            med_props.iter().any(|p| {
                p.order.ability == MOVE
                    && p.intent == Intent::Escape
                    && p.order
                        .point_xy()
                        .is_some_and(|(x, y)| (x - 12.0).hypot(y - 8.0) >= 9.0)
            }),
            "Medivac inside Missile Turret AA range must peel cleanly outside turret range, got {med_props:?}"
        );
    }

    #[test]
    fn w09_nydus_worm_and_tactical_structures_seed_and_focus_priority() {
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                mineral_cost: 50,
                ..Default::default()
            },
        );
        data.units.insert(
            142,
            UnitType {
                structure: true,
                mineral_cost: 100,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        data.units.insert(
            25,
            UnitType {
                structure: true,
                mineral_cost: 125,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        let worm = unit(500, 142, 10.0, 8.0);
        let sensor = unit(501, 25, 11.0, 8.0);
        assert!(is_hybrid_combat_seed_enemy(&worm, &data));
        assert!(is_hybrid_combat_seed_enemy(&sensor, &data));

        let map = test_map([0xff; 32]);
        let mut noop_bias = [-10.0_f32; NUM_ACTIONS];
        noop_bias[0] = 8.0; // even if policy prefers NoOp, emerging Nydus Worm gets focus-fired!
        let mut st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, noop_bias, None);
        let mut w = World {
            tick: 240,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 48, 7.0, 8.0));
        w.enemies.insert(500, worm);
        st.observe(&w);
        let props = st.plan_front(&FramePerception::new(&w), &data, &map, &[1], &[], true);
        assert!(
            props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(500)),
            "Marine near emerging Nydus Worm must immediately focus-fire it, got {props:?}"
        );
    }

    #[test]
    fn w09_defensive_cliffs_nuke_cloak_fort_battery_prism_stasis_hallucination() {
        let mut data = UnitData::default();
        for &(id, gr, ar, spd, m, g, st) in &[
            (45u32, 0.1f32, 0.0f32, 3.94f32, 50u32, 0u32, false), // SCV
            (48, 5.0, 5.0, 3.15, 50, 0, false),                   // Marine
            (55, 6.0, 0.0, 3.85, 150, 100, false),                // Banshee
            (73, 0.1, 0.0, 3.15, 100, 0, false),                  // Zealot
            (130, 6.0, 0.0, 0.0, 550, 150, true),                 // PlanetaryFortress
            (136, 0.0, 0.0, 0.0, 250, 0, false),                  // WarpPrismPhasing
            (732, 0.0, 0.0, 0.0, 0, 0, true),                     // OracleStasisTrap
            (734, 5.0, 0.0, 0.0, 150, 150, false),                // LiberatorAG
            (1910, 0.0, 0.0, 0.0, 100, 0, true),                  // ShieldBattery
        ] {
            data.units.insert(
                id,
                UnitType {
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    mineral_cost: m,
                    vespene_cost: g,
                    structure: st,
                    ..Default::default()
                },
            );
        }
        let map = test_map([0xff; 32]);
        let mut noop_bias = [-10.0_f32; NUM_ACTIONS];
        noop_bias[0] = 8.0;

        // 1. Tactical Nuke (Effect 7, data.pb dot radius 0.5 -> real 9.0t blast floor):
        //    both workers (even with 0 visible enemies!) and combat units evacuate cleanly!
        let st_nuke =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, noop_bias, None);
        let mut w_nuke = World {
            tick: 400,
            ..Default::default()
        };
        w_nuke.allies.insert(1, unit(1, 45, 10.0, 10.0));
        w_nuke.effects.push(crate::world::Effect {
            id: 7,
            alliance: 4,
            positions: vec![(14.0, 10.0)],
            radius: 0.5, // exact Base75689 data.pb dot radius!
            owner: 2,
        });
        assert!(
            w_nuke.effects[0].ground_hazard_radius().unwrap() >= 8.0,
            "Nuke ground_hazard_radius must floor to >= 8.0t despite 0.5t dot radius"
        );
        let hz_nuke = crate::defense::hazards(&w_nuke);
        let w_props = st_nuke.plan_workers(&w_nuke, &data, &map, &hz_nuke);
        assert!(
            w_props
                .iter()
                .any(|p| p.order.ability == MOVE && p.intent == Intent::Escape),
            "worker 4t from Nuke dot must evacuate even with 0 visible enemies, got {w_props:?}"
        );

        // 2. Cloaked Banshee in world.hidden_enemies -> worker evacuates immediately!
        let mut w_cloak = World {
            tick: 400,
            ..Default::default()
        };
        w_cloak.allies.insert(2, unit(2, 45, 10.0, 10.0));
        let mut cloak_ban = unit(200, 55, 13.0, 10.0);
        cloak_ban.flying = true;
        cloak_ban.cloak = 1;
        w_cloak.hidden_enemies.insert(200, cloak_ban);
        let cloak_props = st_nuke.plan_workers(&w_cloak, &data, &map, &[]);
        assert!(
            cloak_props.iter().any(|p| p.intent == Intent::Escape),
            "worker under cloaked Banshee must evacuate, got {cloak_props:?}"
        );

        // 3. Repairing SCV next to Planetary Fortress gets focus-fired by ranged unit,
        //    while unsupported melee Zealot pulls back from PF instead of suiciding!
        let mut st_pf =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, noop_bias, None);
        let mut w_pf = World {
            tick: 400,
            ..Default::default()
        };
        w_pf.allies.insert(10, unit(10, 48, 8.0, 10.0)); // Marine
        let mut pf = unit(300, 130, 14.0, 10.0);
        pf.health = 1400.0;
        pf.health_max = 1500.0;
        w_pf.enemies.insert(300, pf.clone());
        w_pf.enemies.insert(301, unit(301, 45, 12.0, 10.0)); // Repairing SCV
        st_pf.observe(&w_pf);
        let pf_props =
            st_pf.plan_front(&FramePerception::new(&w_pf), &data, &map, &[10], &[], true);
        assert!(
            pf_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(301)),
            "Marine should focus-fire repairing SCV next to PF, got {pf_props:?}"
        );

        let mut w_pf_melee = World {
            tick: 400,
            ..Default::default()
        };
        w_pf_melee.allies.insert(11, unit(11, 73, 10.0, 10.0)); // lone Zealot
        w_pf_melee.enemies.insert(300, pf);
        let mut atk_bias = [-10.0_f32; NUM_ACTIONS];
        atk_bias[1] = 8.0; // policy wants to attack-point
        let mut st_melee =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);
        st_melee.observe(&w_pf_melee);
        let melee_props = st_melee.plan_front(
            &FramePerception::new(&w_pf_melee),
            &data,
            &map,
            &[11],
            &[],
            true,
        );
        assert!(
            melee_props
                .iter()
                .any(|p| p.order.ability == MOVE && p.intent == Intent::Escape),
            "lone Zealot should pull back from healthy Planetary Fortress, got {melee_props:?}"
        );

        // 4. Overcharged ShieldBattery (1910 + buff 301) triggers pull-back,
        //    and detected Hallucinations are completely ignored!
        let mut w_bat = World {
            tick: 400,
            ..Default::default()
        };
        w_bat.allies.insert(20, unit(20, 48, 8.0, 10.0));
        let mut bat = unit(400, 1910, 13.0, 10.0);
        bat.buffs.push(301); // BatteryOvercharge
        bat.energy = 100.0;
        let mut hallu = unit(401, 73, 10.0, 10.0);
        hallu.hallucination = true;
        w_bat.enemies.insert(400, bat);
        w_bat.enemies.insert(401, hallu);
        st_melee.observe(&w_bat);
        let bat_props =
            st_melee.plan_front(&FramePerception::new(&w_bat), &data, &map, &[20], &[], true);
        assert!(
            bat_props
                .iter()
                .any(|p| p.order.ability == MOVE && p.intent == Intent::Escape)
                && !bat_props.iter().any(|p| p.order.targets_unit(401)),
            "should pull back from Overcharged Battery and ignore Hallucination, got {bat_props:?}"
        );

        // 5. Phasing Warp Prism (136) gets top-priority AA focus-fire!
        let mut w_prism = World {
            tick: 400,
            ..Default::default()
        };
        w_prism.allies.insert(30, unit(30, 48, 8.0, 10.0));
        let mut prism = unit(500, 136, 12.0, 10.0);
        prism.flying = true;
        w_prism.enemies.insert(500, prism);
        st_pf.observe(&w_prism);
        let prism_props = st_pf.plan_front(
            &FramePerception::new(&w_prism),
            &data,
            &map,
            &[30],
            &[],
            true,
        );
        assert!(
            prism_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(500)),
            "Marine must immediately AA focus-fire phasing Warp Prism (136), got {prism_props:?}"
        );

        // 6. Corruptor ignores Interceptors (85) and focuses Carrier (79),
        //    and Overseer (129) steers directly toward hidden Cloaked Ghost even with 0 visible enemies!
        data.units.insert(
            112,
            UnitType {
                air_range: 6.0,
                movement_speed: 4.725,
                mineral_cost: 150,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        data.units.insert(
            79,
            UnitType {
                mineral_cost: 350,
                vespene_cost: 250,
                ..Default::default()
            },
        );
        data.units.insert(
            85,
            UnitType {
                ground_range: 2.0,
                air_range: 2.0,
                mineral_cost: 15,
                ..Default::default()
            },
        );
        data.units.insert(
            129,
            UnitType {
                movement_speed: 2.62,
                mineral_cost: 150,
                vespene_cost: 50,
                ..Default::default()
            },
        );
        let mut w_air = World {
            tick: 400,
            ..Default::default()
        };
        let mut cor = unit(40, 112, 8.0, 10.0);
        cor.flying = true;
        let mut inter = unit(600, 85, 10.0, 10.0);
        inter.flying = true;
        let mut carrier = unit(601, 79, 14.0, 10.0);
        carrier.flying = true;
        w_air.allies.insert(40, cor);
        w_air.enemies.insert(600, inter);
        w_air.enemies.insert(601, carrier);
        st_pf.observe(&w_air);
        let air_props =
            st_pf.plan_front(&FramePerception::new(&w_air), &data, &map, &[40], &[], true);
        assert!(
            air_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(601)),
            "Corruptor must ignore Interceptor (85) and focus Carrier (79), got {air_props:?}"
        );

        // Ground Hydralisk (107) shoots reachable Interceptor (85) when Carrier (79) is out of
        // weapon range (11t), but focuses Carrier when Carrier is in weapon range (5t).
        data.units.insert(
            107,
            UnitType {
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 3.15,
                mineral_cost: 100,
                vespene_cost: 50,
                ..Default::default()
            },
        );
        let mut dir_bias = [-10.0_f32; NUM_ACTIONS];
        dir_bias[3] = 8.0; // prefer DirectTarget
        let mut st_hydra =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, dir_bias, None);
        let mut w_far = World {
            tick: 400,
            ..Default::default()
        };
        w_far.allies.insert(41, unit(41, 107, 4.0, 10.0));
        let mut inter_near = unit(602, 85, 8.0, 10.0);
        inter_near.flying = true;
        let mut carrier_far = unit(603, 79, 15.0, 10.0);
        carrier_far.flying = true;
        w_far.enemies.insert(602, inter_near.clone());
        w_far.enemies.insert(603, carrier_far);
        st_hydra.observe(&w_far);
        let hydra_far_props =
            st_hydra.plan_front(&FramePerception::new(&w_far), &data, &map, &[41], &[], true);
        assert!(
            hydra_far_props.iter().any(|p| {
                p.order.ability == ATTACK
                    && !p.order.targets_unit(603)
                    && (p.order.targets_unit(602)
                        || p.order
                            .point_xy()
                            .is_some_and(|(x, y)| (x - 8.0).hypot(y - 10.0) <= 1.5))
            }),
            "Hydralisk with out-of-range Carrier (11t) must attack reachable Interceptor (4t) instead of chasing Carrier, got {hydra_far_props:?}"
        );

        let mut w_near = World {
            tick: 400,
            ..Default::default()
        };
        w_near.allies.insert(42, unit(42, 107, 4.0, 10.0));
        let mut carrier_near = unit(604, 79, 9.0, 10.0);
        carrier_near.flying = true;
        w_near.enemies.insert(602, inter_near);
        w_near.enemies.insert(604, carrier_near);
        st_hydra.observe(&w_near);
        let hydra_near_props = st_hydra.plan_front(
            &FramePerception::new(&w_near),
            &data,
            &map,
            &[42],
            &[],
            true,
        );
        assert!(
            hydra_near_props
                .iter()
                .any(|p| p.order.ability == ATTACK && p.order.targets_unit(604)),
            "Hydralisk with in-range Carrier (5t) must focus Carrier over Interceptor, got {hydra_near_props:?}"
        );

        let mut w_ov = World {
            tick: 400,
            ..Default::default()
        };
        let mut ov = unit(50, 129, 4.0, 10.0);
        ov.flying = true;
        let mut ghost = unit(700, 50, 16.0, 10.0);
        ghost.cloak = 1;
        w_ov.allies.insert(50, ov);
        w_ov.hidden_enemies.insert(700, ghost);
        let ov_props =
            st_pf.plan_front(&FramePerception::new(&w_ov), &data, &map, &[50], &[], true);
        assert!(
            ov_props.iter().any(|p| p.order.ability == MOVE),
            "Overseer must move to illuminate hidden Cloaked Ghost when visible_enemies is empty, got {ov_props:?}"
        );
    }

    #[test]
    fn w10_v3_forward_mat_huginn_adaptive_vq_and_18dim_focus_aoe() {
        // Construct a minimal valid schema=3 bundle with MAT-lite, L=4 Pre-LN Huginn + step_emb,
        // adaptive exit, and 24-bin VQ-BeT move head.
        let mut bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        bundle.schema = SCHEMA_VERSION_V3;
        bundle.name = SCHEMA_NAME_V3.to_string();
        bundle.enemy_feat_dim = Some(ENEMY_FEAT_DIM_V3);
        bundle.dims = Some(ModelDims {
            actor_feat_dim: ACTOR_FEAT_DIM,
            enemy_feat_dim: ENEMY_FEAT_DIM_V3,
            mat_heads: MAT_HEADS,
            mat_d_attn: ENEMY_HIDDEN_DIM,
            loop_mid_dim: 128,
            max_loops: MAX_LOOPS_V3,
        });
        bundle.adaptive_exit = Some(AdaptiveExitConfig {
            fixedpt_eps: 0.14,
            kl_thresh: 0.0,
            min_loops: 2,
        });
        bundle.vq_codebook = Some(VqCodebookConfig {
            angle_centers_rad: [
                0.0,
                std::f32::consts::FRAC_PI_4,
                std::f32::consts::FRAC_PI_2,
                3.0 * std::f32::consts::FRAC_PI_4,
                std::f32::consts::PI,
                -3.0 * std::f32::consts::FRAC_PI_4,
                -std::f32::consts::FRAC_PI_2,
                -std::f32::consts::FRAC_PI_4,
            ],
            stride_centers_log: [1.5, 2.26, 2.82],
            dtheta_max: std::f32::consts::FRAC_PI_8,
            dstride_max: 0.85,
            min_stride_tiles: 1.0,
            max_stride_tiles: 20.0,
        });
        bundle.weights.enemy_fc1 = zero_linear(
            ENEMY_HIDDEN_DIM,
            UNIT_EMB_DIM + ENEMY_FEAT_DIM_V3,
            vec![0.1; ENEMY_HIDDEN_DIM],
        );
        bundle.weights.fc1 = None;
        bundle.weights.ln1 = None;
        bundle.weights.move_heads = None;
        bundle.weights.mat = Some(MatWeights {
            ln: LayerNormParams {
                w: vec![1.0; ENEMY_HIDDEN_DIM],
                b: vec![0.0; ENEMY_HIDDEN_DIM],
            },
            qkv: zero_linear(
                3 * ENEMY_HIDDEN_DIM,
                ENEMY_HIDDEN_DIM,
                vec![0.05; 3 * ENEMY_HIDDEN_DIM],
            ),
            proj: zero_linear(
                ENEMY_HIDDEN_DIM,
                ENEMY_HIDDEN_DIM,
                vec![0.02; ENEMY_HIDDEN_DIM],
            ),
            tgt_ctx_gate: vec![0.0; ENEMY_HIDDEN_DIM],
        });
        bundle.weights.core_ln = Some(LayerNormParams {
            w: vec![1.0; BACKBONE_DIM],
            b: vec![0.0; BACKBONE_DIM],
        });
        bundle.weights.core_fc1 = Some(zero_linear(128, BACKBONE_DIM, vec![0.01; 128]));
        bundle.weights.core_fc2 = Some(zero_linear(BACKBONE_DIM, 128, vec![0.0; BACKBONE_DIM]));
        bundle.weights.step_emb = Some(vec![vec![0.0; BACKBONE_DIM]; MAX_LOOPS_V3]);
        bundle.weights.act_cond_emb = Some(vec![vec![0.0; ACT_EMB_DIM]; NUM_ACTIONS]);
        bundle.weights.mv_cond_fc = Some(zero_linear(
            MV_COND_DIM,
            HEAD_HIDDEN_DIM + ACT_EMB_DIM + 3,
            vec![0.1; MV_COND_DIM],
        ));
        bundle.weights.mv_cond_ln = Some(LayerNormParams {
            w: vec![1.0; MV_COND_DIM],
            b: vec![0.0; MV_COND_DIM],
        });
        let mut bin_bias = vec![0.0; VQ_NUM_BINS];
        bin_bias[7] = 3.0; // angle bin 2 (pi/2), stride bin 1 (2.26)
        bundle.weights.move_bin_heads = Some([
            zero_linear(VQ_NUM_BINS, MV_COND_DIM, bin_bias.clone()),
            zero_linear(VQ_NUM_BINS, MV_COND_DIM, bin_bias.clone()),
            zero_linear(VQ_NUM_BINS, MV_COND_DIM, bin_bias),
        ]);
        bundle.weights.move_off_head = Some(zero_linear(
            VQ_NUM_BINS * 2,
            MV_COND_DIM,
            vec![0.0; VQ_NUM_BINS * 2],
        ));
        bundle.validate().expect("synthetic schema=3 bundle valid");

        // Build live 18-dim enemy features with planned incoming damage + reserved AoE mark!
        let map = test_map([0xff; 32]);
        let mut w = World {
            tick: 400,
            ..Default::default()
        };
        let marine = unit(1, 48, 5.0, 8.0);
        let mut enemy = unit(100, 48, 9.0, 8.0);
        enemy.health = 45.0;
        enemy.health_max = 45.0;
        w.allies.insert(1, marine.clone());
        w.enemies.insert(100, enemy.clone());
        let mut ctx = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: vec![(9.5, 8.0)],
            planned_incoming_dmg: HashMap::from([(100, 22.5)]),
        };
        let inp = build_features(
            &bundle,
            &w,
            &map,
            &marine,
            0,
            0,
            (1.0, 0.0),
            &[&enemy],
            &[&enemy],
            &[],
            &[],
            None,
            None,
            Some(&ctx),
            &[],
        );
        assert!((inp.enemy_feats_v3[0][0] - 0.5).abs() < 1e-4);
        assert_eq!(inp.enemy_feats_v3[0][1], 1.0);

        // Adaptive exit stops early at min_loops=2 when core delta is zero, whereas fixed runs 4.
        let out_adap = bundle.forward_with_options(&inp, false, true, Some(5));
        let out_fixed = bundle.forward_with_options(&inp, false, false, Some(5));
        assert_eq!(out_adap.loops_used, 2);
        assert_eq!(out_fixed.loops_used, MAX_LOOPS_V3);
        let vq = bundle
            .decode_vq_move(&out_adap.h2, 0, 5, 1.0, 0.0)
            .expect("vq decode");
        assert_eq!(vq.bin_idx, 7);
        assert!(vq.sin_local > 0.99 && vq.stride_tiles > 5.0);
        ctx.planned_incoming_dmg.clear();
    }

    #[test]
    fn w10_v3_new_abilities_legality_sanity_and_dispatch() {
        let map = test_map([0xff; 32]);
        let mut data = UnitData::default();
        for &(id, race, gr, ar, spd, structure, attrs) in &[
            (56u32, 1i32, 0.0f32, 0.0f32, 4.13f32, false, &[2, 4][..]), // Raven
            (50, 1, 6.0, 6.0, 3.94, false, &[3, 6]),                    // Ghost
            (52, 1, 7.0, 10.0, 2.62, false, &[2, 4, 7]),                // Thor
            (691, 1, 7.0, 11.0, 2.62, false, &[2, 4, 7]),               // ThorAP
            (57, 1, 6.0, 6.0, 2.62, false, &[2, 4, 7]),                 // Battlecruiser
            (80, 3, 6.0, 6.0, 3.85, false, &[2, 4]),                    // VoidRay
            (112, 2, 0.0, 6.0, 4.725, false, &[2, 3]),                  // Corruptor
            (33, 1, 7.0, 0.0, 3.15, false, &[2, 4]),                    // SiegeTank
            (48, 1, 5.0, 5.0, 3.15, false, &[1, 3]),                    // Marine
            (108, 2, 3.0, 3.0, 5.6, false, &[1, 3]),                    // Mutalisk
            (59, 3, 0.0, 0.0, 0.0, true, &[2, 8]),                      // Nexus
            (26, 1, 0.0, 0.0, 0.0, true, &[2, 4, 8]),                   // GhostAcademy
        ] {
            data.units.insert(
                id,
                UnitType {
                    race,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    structure,
                    attributes: attrs.to_vec(),
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 800,
            ..Default::default()
        };
        world.allies.insert(900, unit(900, 26, 1.0, 1.0)); // GhostAcademy

        let dummy_out = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [1.0, 0.0, 1.5],
            target_logits: [1.0; K_ENEMIES],
            ability_logits: vec![0.0; 56],
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let mut ctx = FrontContext {
            ranged_center: None,
            frontline_center: None,
            front_axis: (1.0, 0.0),
            enemy_aa_threats: Vec::new(),
            reserved_aoe_points: Vec::new(),
            planned_incoming_dmg: HashMap::new(),
        };

        // 1. Raven Interference Matrix (3747) targets Mechanical SiegeTank (33), skips Bio Marine (48).
        let mut raven = unit(1, 56, 4.0, 8.0);
        raven.energy = 100.0;
        raven.flying = true;
        let marine = unit(100, 48, 8.0, 8.0);
        let tank = unit(101, 33, 9.0, 8.0);
        let im_meta = AbilityMeta {
            index: 37,
            name: "InterferenceMatrix".into(),
            target_kind: "unit_enemy".into(),
            base75689_api_id: INTERFERENCE_MATRIX_ABILITY,
            actor_unit_ids: vec![56],
            cast_range: 9.0,
            energy_cost: 75,
            upgrade_id: 0,
        };
        assert!(ability_is_legal(&world, &raven, &im_meta));
        let im_dec = execute_action(
            &world,
            &data,
            &map,
            &raven,
            &data.units[&56],
            13,
            &dummy_out,
            (1.0, 0.0),
            &[&marine, &tank],
            &[&marine, &tank],
            &[],
            &mut ctx,
            None,
            None,
            &[],
            None,
            None,
            Some(&im_meta),
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("InterferenceMatrix must pick SiegeTank");
        assert_eq!(im_dec.ability, INTERFERENCE_MATRIX_ABILITY);
        assert_eq!(im_dec.target, Target::Unit(101));

        // 2. Ghost TacNukeStrike (1622) refuses friendly-fire when ally is within 8t, fires cleanly when clear (>8.5t).
        let ghost = unit(2, 50, 2.0, 8.0);
        let enemy_nexus = unit(200, 59, 12.0, 8.0); // 10t from Ghost
        let ally_near = unit(3, 48, 10.0, 8.0); // 2t from Nexus -> FF!
        let nuke_meta = AbilityMeta {
            index: 40,
            name: "TacNukeStrike".into(),
            target_kind: "point".into(),
            base75689_api_id: TAC_NUKE_STRIKE_ABILITY,
            actor_unit_ids: vec![50],
            cast_range: 12.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        assert!(!spell_sanity_guard(
            &world,
            &data,
            &ghost,
            &nuke_meta,
            &[&enemy_nexus],
            &[&ally_near],
            None,
            false,
            10.0,
            1.0,
            0.0,
            &dummy_out,
            (1.0, 0.0),
        ));
        assert!(spell_sanity_guard(
            &world,
            &data,
            &ghost,
            &nuke_meta,
            &[&enemy_nexus],
            &[],
            None,
            false,
            10.0,
            1.0,
            0.0,
            &dummy_out,
            (1.0, 0.0),
        ));

        // 3. ThorAP (691) mode toggle maps 2362 -> 2364 (ThorNormalMode) vs Mutalisk swarm.
        let thor_ap = unit(4, 691, 5.0, 8.0);
        let mut m1 = unit(301, 108, 10.0, 8.0);
        m1.flying = true;
        let mut m2 = unit(302, 108, 10.5, 8.0);
        m2.flying = true;
        let mut m3 = unit(303, 108, 11.0, 8.0);
        m3.flying = true;
        let thor_meta = AbilityMeta {
            index: 54,
            name: "ThorModeToggle".into(),
            target_kind: "self".into(),
            base75689_api_id: THOR_AP_MODE_ABILITY,
            actor_unit_ids: vec![52, 691],
            cast_range: 0.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        assert!(spell_sanity_guard(
            &world,
            &data,
            &thor_ap,
            &thor_meta,
            &[&m1, &m2, &m3],
            &[],
            None,
            false,
            5.0,
            1.0,
            0.0,
            &dummy_out,
            (1.0, 0.0),
        ));
        let thor_dec = execute_action(
            &world,
            &data,
            &map,
            &thor_ap,
            &data.units[&691],
            11,
            &dummy_out,
            (1.0, 0.0),
            &[&m1, &m2, &m3],
            &[&m1, &m2, &m3],
            &[],
            &mut ctx,
            None,
            None,
            &[],
            Some(&thor_meta),
            None,
            None,
            None,
            false,
            false,
            Cadence::for_temperature(0.0),
        )
        .expect("ThorAP toggle fires");
        assert_eq!(thor_dec.ability, THOR_NORMAL_MODE_ABILITY);

        // 4. Single-tag MergeArchon (1766) is dropped by batch_proposals to prevent SC2 rejects.
        let single_archon = vec![UnitDecision {
            tag: 50,
            kind: 75,
            ability: MERGE_ARCHON_ABILITY,
            target: Target::None,
            intent: Intent::Routine,
            move_dir: None,
        }];
        assert!(batch_proposals(&world, &map, single_archon).is_empty());

        // 5. All Zerg cocoons, burrowed forms, and morphing orders are treated as immobile
        // so neither ProCombat nor external controllers ever send MOVE (16/2) to them (#430).
        for immobile_kind in [8u32, 103, 115, 118, 119, 127, 501, 687, 892] {
            let u = unit(500 + u64::from(immobile_kind), immobile_kind, 10.0, 10.0);
            assert!(
                is_immobile_unit(&u, &data),
                "kind {immobile_kind} must be immobile"
            );
        }
        let mut morphing_ling = unit(600, 105, 10.0, 10.0);
        morphing_ling.orders.push(crate::world::Order::none(4121));
        assert!(is_immobile_unit(&morphing_ling, &data));
        let mut mobile_ling = unit(601, 105, 10.0, 10.0);
        mobile_ling.is_burrowed = false;
        assert!(!is_immobile_unit(&mobile_ling, &data));
        mobile_ling.is_burrowed = true;
        assert!(is_immobile_unit(&mobile_ling, &data));

        // 6. W10-v3.0-rc3 (#445): Loaded Medivac (54) & WarpPrism (81) trigger UnloadAllAt
        // (396 / 913) over enemy workers even when action_logits prefer Move, and LiberatorAG
        // stays sieged at 35% HP while ground enemies remain in zone!
        let mut loaded_med = unit(700, 54, 10.0, 10.0);
        loaded_med.flying = true;
        loaded_med.cargo_space_taken = 8;
        loaded_med.cargo_space_max = 8;
        let mut drone = unit(701, 104, 14.0, 10.0);
        drone.health = 40.0;
        drone.health_max = 40.0;
        let unload_meta = AbilityMeta {
            index: 32,
            name: "TransportUnloadAllAt".into(),
            target_kind: "point".into(),
            base75689_api_id: TRANSPORT_UNLOAD_AT_ABILITY,
            actor_unit_ids: vec![54, 81, 893],
            cast_range: 6.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        let mut move_heavy_logits = [0.0_f32; NUM_ACTIONS];
        move_heavy_logits[5] = 4.0; // MoveBack strongly preferred by base policy
        move_heavy_logits[12] = -2.0; // CastPoint below normal tau
        let synth_bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        let trig = try_trigger_calibrated_spell(
            &synth_bundle,
            &world,
            &data,
            &loaded_med,
            &move_heavy_logits,
            None,
            Some(&unload_meta),
            None,
            &[&drone],
            &[],
            None,
            false,
            4.0,
            1.0,
            0.0,
            &dummy_out,
            (1.0, 0.0),
        );
        assert_eq!(
            trig,
            Some(12),
            "loaded Medivac over enemy workers must trigger UnloadAllAt (slot 12)"
        );

        let mut lib_ag = unit(702, 734, 10.0, 10.0);
        lib_ag.flying = true;
        lib_ag.health = 63.0;
        lib_ag.health_max = 180.0; // 35% HP
        let lib_aa_meta = AbilityMeta {
            index: 6,
            name: "LiberatorAA".into(),
            target_kind: "self".into(),
            base75689_api_id: LIBERATOR_AA_ABILITY,
            actor_unit_ids: vec![734],
            cast_range: 0.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        assert!(
            !spell_sanity_guard(
                &world,
                &data,
                &lib_ag,
                &lib_aa_meta,
                &[&drone],
                &[],
                None,
                false,
                4.0,
                0.35,
                0.0,
                &dummy_out,
                (1.0, 0.0),
            ),
            "LiberatorAG must stay sieged at 35% HP while ground enemies are in zone"
        );
        let mut lib_fighter = unit(703, 689, 10.0, 10.0);
        lib_fighter.flying = true;
        let lib_ag_meta = AbilityMeta {
            index: 5,
            name: "LiberatorAG".into(),
            target_kind: "point".into(),
            base75689_api_id: LIBERATOR_AG_ABILITY,
            actor_unit_ids: vec![689],
            cast_range: 5.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        assert_eq!(
            try_trigger_calibrated_spell(
                &synth_bundle,
                &world,
                &data,
                &lib_fighter,
                &move_heavy_logits,
                None,
                Some(&lib_ag_meta),
                None,
                &[&drone],
                &[],
                None,
                false,
                4.0,
                1.0,
                0.0,
                &dummy_out,
                (1.0, 0.0),
            ),
            Some(12),
            "Liberator Fighter over ground enemies must deploy LiberatorAG (slot 12)"
        );
    }

    #[test]
    fn protoss_ready_weapon_fires_instead_of_dancing_and_carrier_kites_close_aa() {
        let mut data = UnitData::default();
        data.units.insert(
            74,
            crate::world::UnitType {
                race: 3,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            crate::world::UnitType {
                race: 3,
                ground_range: 0.1,
                movement_speed: 4.725,
                ..Default::default()
            },
        );
        data.units.insert(
            79,
            crate::world::UnitType {
                race: 3,
                ground_range: 0.0,
                air_range: 0.0,
                movement_speed: 2.625,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            crate::world::UnitType {
                race: 1,
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        data.units.insert(
            112,
            crate::world::UnitType {
                race: 2,
                ground_range: 0.0,
                air_range: 6.0,
                movement_speed: 4.725,
                ..Default::default()
            },
        );
        let map = test_map([0xff; 32]);

        // Strong MoveSideLeft bias (slot 7): idle Stalker (74) at 5.5t & moving Zealot (73)
        // at 3.5t with cooldown == 0 & healthy HP MUST attack instead of dancing (#445).
        let mut side_bias = [0.0_f32; NUM_ACTIONS];
        side_bias[7] = 5.0;
        let mut state =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 7, None, side_bias, None);
        let mut world = World {
            tick: 800,
            ..Default::default()
        };
        let mut stalker = Unit {
            tag: 10,
            kind: 74,
            x: 6.0,
            y: 8.0,
            health: 80.0,
            health_max: 80.0,
            shield: 80.0,
            shield_max: 80.0,
            progress: 1.0,
            radius: 0.625,
            ..Default::default()
        };
        stalker.cooldown = 0.0;
        let mut zealot = Unit {
            tag: 11,
            kind: 73,
            x: 8.0,
            y: 8.0,
            health: 100.0,
            health_max: 100.0,
            shield: 50.0,
            shield_max: 50.0,
            progress: 1.0,
            radius: 0.5,
            ..Default::default()
        };
        zealot
            .orders
            .push(crate::world::Order::point(MOVE, 3.0, 8.0));
        let marine = Unit {
            tag: 20,
            kind: 48,
            x: 11.5,
            y: 8.0,
            health: 45.0,
            health_max: 45.0,
            progress: 1.0,
            radius: 0.375,
            ..Default::default()
        };
        world.allies.insert(10, stalker);
        world.allies.insert(11, zealot);
        world.enemies.insert(20, marine);

        state.observe(&world);
        let frame = FramePerception::new(&world);
        let props = state.plan_front(&frame, &data, &map, &[10, 11], &[], true);
        assert!(
            !props.is_empty(),
            "healthy weapon-ready Stalker & Zealot must emit combat proposals"
        );
        for p in &props {
            assert_eq!(
                p.order.ability, ATTACK,
                "weapon-ready Stalker/Zealot must ATTACK instead of dancing with MOVE"
            );
        }

        // Carrier (79) with close enemy Corruptor (112) at 5.0t must kite away instead of stalling.
        let mut atk_bias = [0.0_f32; NUM_ACTIONS];
        atk_bias[1] = 5.0;
        let mut state_car =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 9, None, atk_bias, None);
        let mut w_air = World {
            tick: 900,
            ..Default::default()
        };
        let carrier = Unit {
            tag: 30,
            kind: 79,
            x: 8.0,
            y: 8.0,
            flying: true,
            health: 300.0,
            health_max: 300.0,
            shield: 150.0,
            shield_max: 150.0,
            progress: 1.0,
            radius: 1.25,
            ..Default::default()
        };
        let corruptor = Unit {
            tag: 40,
            kind: 112,
            x: 13.0,
            y: 8.0,
            flying: true,
            health: 200.0,
            health_max: 200.0,
            progress: 1.0,
            radius: 0.625,
            ..Default::default()
        };
        w_air.allies.insert(30, carrier);
        w_air.enemies.insert(40, corruptor);
        state_car.observe(&w_air);
        let air_frame = FramePerception::new(&w_air);
        let air_props = state_car.plan_front(&air_frame, &data, &map, &[30], &[], true);
        assert_eq!(air_props.len(), 1);
        assert_eq!(air_props[0].order.ability, MOVE);
        let (mx, _) = air_props[0].order.point_xy().expect("move point");
        assert!(
            mx < 8.0,
            "Carrier must kite away from Corruptor at x=13.0, got x={mx}"
        );

        // W11 LiberatorAG (734) post-siege dwell hysteresis: blocks premature unsiege (2560)
        // at +20L after sieging when healthy & out of hazard, allows unsiege when hp <= 0.25
        // or after >= 80L dwell with no ground enemies.
        let lib_ag = Unit {
            tag: 50,
            kind: 734,
            x: 8.0,
            y: 8.0,
            flying: true,
            health: 180.0,
            health_max: 180.0,
            progress: 1.0,
            ..Default::default()
        };
        let meta_aa = AbilityMeta {
            index: 6,
            name: "LiberatorAA".into(),
            target_kind: "self".into(),
            base75689_api_id: LIBERATOR_AA_ABILITY,
            actor_unit_ids: vec![734],
            cast_range: 0.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        let mut trk = UnitTrack {
            last_cast_tick: Some(880),
            ..Default::default()
        };
        let dummy_out = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [0.0; 3],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: Vec::new(),
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        assert!(
            !spell_sanity_guard(
                &w_air,
                &data,
                &lib_ag,
                &meta_aa,
                &[],
                &[],
                Some(&trk),
                false,
                20.0,
                1.0,
                0.0,
                &dummy_out,
                (1.0, 0.0),
            ),
            "LiberatorAG must hold Defender Mode during 80L post-siege dwell"
        );
        trk.last_cast_tick = Some(800);
        assert!(
            spell_sanity_guard(
                &w_air,
                &data,
                &lib_ag,
                &meta_aa,
                &[],
                &[],
                Some(&trk),
                false,
                20.0,
                1.0,
                0.0,
                &dummy_out,
                (1.0, 0.0),
            ),
            "LiberatorAG must unsiege cleanly after >= 80L dwell with no ground targets"
        );
    }

    #[test]
    fn pro_combat_v4_threat_stratified_enemy_slots_promotes_backline_ht_and_lurkers() {
        let mut bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        // Ensure Zergling (105), HighTemplar (75), and LurkerMPBurrowed (503) have exact value_k.
        for (uid, val_k) in [(105u32, 0.025_f32), (75u32, 0.20_f32), (503u32, 0.30_f32)] {
            if let Some(pos) = bundle.unit_ids.iter().position(|&id| id == uid) {
                bundle.unit_props[pos][3] = val_k;
            } else {
                bundle.unit_ids.push(uid);
                bundle
                    .unit_props
                    .push([0.0, 0.0, 3.0, val_k, 0.0, 0.0, 1.0, 0.0]);
                bundle.weights.unit_emb.push(vec![0.0; UNIT_EMB_DIM]);
            }
        }
        let actor_pos = (0.0_f64, 0.0_f64);
        let mut units: Vec<Unit> = Vec::new();
        // 12 frontline Zerglings at x = 3.0..8.5
        for i in 0..12u64 {
            units.push(Unit {
                tag: 100 + i,
                kind: 105,
                x: 3.0 + (i as f32) * 0.5,
                y: 0.0,
                health: 35.0,
                health_max: 35.0,
                progress: 1.0,
                ..Default::default()
            });
        }
        // 2 backline High Templar at x = 10.0, 11.0
        for (idx, x) in [(0u64, 10.0_f32), (1u64, 11.0_f32)] {
            units.push(Unit {
                tag: 200 + idx,
                kind: 75,
                x,
                y: 0.5,
                health: 40.0,
                health_max: 40.0,
                shield: 40.0,
                shield_max: 40.0,
                progress: 1.0,
                ..Default::default()
            });
        }
        // 2 backline Burrowed Lurkers at x = 12.0, 13.0
        for (idx, x) in [(0u64, 12.0_f32), (1u64, 13.0_f32)] {
            units.push(Unit {
                tag: 300 + idx,
                kind: 503,
                x,
                y: -0.5,
                health: 200.0,
                health_max: 200.0,
                is_burrowed: true,
                progress: 1.0,
                ..Default::default()
            });
        }
        let mut refs: Vec<&Unit> = units.iter().collect();
        refs.sort_by(|a, b| super::super::by_distance(actor_pos, a, b));

        // <= 8 enemies stays bit-identical to pure nearest.
        let small = select_enemy_slots_v4(&bundle, actor_pos, &refs[..8]);
        assert_eq!(
            small.iter().map(|u| u.tag).collect::<Vec<_>>(),
            refs[..8].iter().map(|u| u.tag).collect::<Vec<_>>()
        );

        // 16 enemies: slot 0 is global nearest Zergling (100), both HTs (200,201) AND both
        // Lurkers (300,301) are promoted into K_ENEMIES=8, and output is sorted by (d2, tag).
        let picked = select_enemy_slots_v4(&bundle, actor_pos, &refs);
        assert_eq!(picked.len(), K_ENEMIES);
        assert_eq!(picked[0].tag, 100, "slot 0 must stay global nearest anchor");
        let picked_tags: BTreeSet<u64> = picked.iter().map(|u| u.tag).collect();
        for req in [100u64, 101, 102, 103, 200, 201, 300, 301] {
            assert!(
                picked_tags.contains(&req),
                "expected tag {req} in threat-stratified slots, got {picked_tags:?}"
            );
        }
        for pair in picked.windows(2) {
            assert!(
                super::super::by_distance(actor_pos, pair[0], pair[1]).is_le(),
                "selected slots must be monotonic by (d2, tag)"
            );
        }
    }

    #[test]
    fn pro_combat_v4_causal_hazard_features_all_three_categories_and_air_filters() {
        let mut w = World {
            tick: 528,
            ..Default::default()
        };
        let mut eff_births = BTreeMap::new();
        let mut unit_births = BTreeMap::new();

        // 1. Delayed burst: Corrosive Bile (EffectId 11, dur=56) at (11.0, 10.0) born at 500 -> frac = 28/56 = 0.5
        w.effects.push(crate::world::Effect {
            id: 11,
            positions: vec![(11.0, 10.0)],
            owner: 2,
            alliance: 4,
            radius: 0.5,
        });
        eff_births.insert((11, 22, 20), 500);
        let hz_bile = collect_live_hazards_v4(&w, &eff_births, &unit_births);
        let f_bile = compute_hazard_features_v4((10.0, 10.0), (1.0, 0.0), false, 528, &hz_bile);
        assert_eq!(
            f_bile[0], 1.0,
            "unit 1.0t from Bile (r=1.5) is inside hazard"
        );
        assert!((f_bile[1] - 0.125).abs() < 1e-5);
        assert!((f_bile[3] - (-0.5 / 8.0)).abs() < 1e-5);
        assert!(
            (f_bile[4] - 0.5).abs() < 1e-5,
            "delayed burst urgency ramps to 0.5"
        );
        assert_eq!([f_bile[5], f_bile[6], f_bile[7]], [0.0, 1.0, 0.0]);

        // 2. DoT AoE: LiberatorAG (EffectId 8) affects ground only, NOT air; ParasiticBomb (buff 132) affects air only!
        w.effects.clear();
        eff_births.clear();
        w.effects.push(crate::world::Effect {
            id: 8,
            positions: vec![(10.0, 10.0)],
            owner: 2,
            alliance: 4,
            radius: 5.0,
        });
        eff_births.insert((8, 20, 20), 528);
        let mut pb_ally = Unit {
            tag: 900,
            kind: 108,
            x: 12.0,
            y: 10.0,
            flying: true,
            health: 120.0,
            health_max: 120.0,
            progress: 1.0,
            ..Default::default()
        };
        pb_ally.buffs.push(132);
        w.allies.insert(900, pb_ally);
        unit_births.insert(900, 528);
        let hz_dot = collect_live_hazards_v4(&w, &eff_births, &unit_births);
        let f_gnd = compute_hazard_features_v4((10.0, 10.0), (1.0, 0.0), false, 528, &hz_dot);
        assert_eq!(f_gnd[0], 1.0);
        assert_eq!([f_gnd[5], f_gnd[6], f_gnd[7]], [1.0, 0.0, 0.0]);
        let f_air = compute_hazard_features_v4((11.0, 10.0), (1.0, 0.0), true, 528, &hz_dot);
        assert_eq!(
            f_air[0], 1.0,
            "air unit ignores LiberatorAG but sees ParasiticBomb"
        );
        assert!((f_air[1] - 0.125).abs() < 1e-5);
        assert_eq!([f_air[5], f_air[6], f_air[7]], [1.0, 0.0, 0.0]);

        // 3. Zone CC: Oracle Stasis Trap (732, r=4.0, fixed urgency=0.80) affects ground only.
        w.effects.clear();
        w.allies.clear();
        w.enemies.insert(
            901,
            Unit {
                tag: 901,
                kind: 732,
                x: 15.0,
                y: 10.0,
                health: 30.0,
                health_max: 30.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let hz_zone = collect_live_hazards_v4(&w, &eff_births, &unit_births);
        let f_zone_g = compute_hazard_features_v4((10.0, 10.0), (1.0, 0.0), false, 528, &hz_zone);
        assert_eq!(
            f_zone_g[0], 0.0,
            "5.0t from r=4.0 trap -> d_edge=+1.0t outside"
        );
        assert!((f_zone_g[3] - 0.125).abs() < 1e-5);
        assert!((f_zone_g[4] - 0.80).abs() < 1e-5);
        assert_eq!([f_zone_g[5], f_zone_g[6], f_zone_g[7]], [0.0, 0.0, 1.0]);
        let f_zone_air = compute_hazard_features_v4((10.0, 10.0), (1.0, 0.0), true, 528, &hz_zone);
        assert_eq!(
            f_zone_air, [0.0; ACTOR_HAZARD_DIM_V4],
            "air ignores ground StasisTrap"
        );
    }

    #[test]
    fn liberator_unsieges_when_own_defender_zone_is_empty_even_with_probes_outside() {
        let mut world = World {
            tick: 520,
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            734,
            UnitType {
                movement_speed: 0.0,
                ..Default::default()
            },
        );
        data.units.insert(
            84,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.94,
                ..Default::default()
            },
        );
        let mut lib_ag = unit(700, 734, 75.5, 168.1);
        lib_ag.flying = true;
        lib_ag.health = 180.0;
        lib_ag.health_max = 180.0;
        // Friendly Defender Zone sits south at (75.5, 163.1), radius 5.0; enemy Probe sits north
        // at (75.5, 179.5) (11.4t from Liberator body, formerly blocked by 13t check, but 16.4t
        // from zone center -- completely outside the circle!).
        world.effects.push(crate::world::Effect {
            id: 8,
            alliance: 1,
            radius: 5.0,
            positions: vec![(75.5, 163.1)],
            ..Default::default()
        });
        let probe = unit(800, 84, 75.5, 179.5);
        let meta_aa = AbilityMeta {
            index: 6,
            name: "LiberatorAA".into(),
            target_kind: "self".into(),
            base75689_api_id: LIBERATOR_AA_ABILITY,
            actor_unit_ids: vec![734],
            cast_range: 0.0,
            energy_cost: 0,
            upgrade_id: 0,
        };
        let trk = UnitTrack {
            last_cast_tick: Some(264),
            ..Default::default()
        };
        let dummy_out = ForwardOutput {
            action_logits: [0.0; NUM_ACTIONS],
            move_params: [0.0; 3],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: Vec::new(),
            q_values: None,
            v_value: None,
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        assert!(
            spell_sanity_guard(
                &world,
                &data,
                &lib_ag,
                &meta_aa,
                &[&probe],
                &[],
                Some(&trk),
                false,
                11.4,
                1.0,
                0.0,
                &dummy_out,
                (0.0, 1.0),
            ),
            "LiberatorAG must unsiege once its friendly Defender Zone circle is empty"
        );
        // Move a Probe inside the friendly Defender Zone -> must stay sieged.
        let probe_inside = unit(801, 84, 75.5, 165.0);
        assert!(
            !spell_sanity_guard(
                &world,
                &data,
                &lib_ag,
                &meta_aa,
                &[&probe_inside],
                &[],
                Some(&trk),
                false,
                3.1,
                1.0,
                0.0,
                &dummy_out,
                (0.0, -1.0),
            ),
            "LiberatorAG must stay sieged while an enemy ground unit is inside its Defender Zone"
        );
        // Verify try_trigger_calibrated_spell triggers LIBERATOR_AA_ABILITY even under low spell logit.
        let bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        let mut logits = [-10.0_f32; NUM_ACTIONS];
        logits[1] = 2.0;
        logits[11] = -2.0;
        let trig = try_trigger_calibrated_spell(
            &bundle,
            &world,
            &data,
            &lib_ag,
            &logits,
            Some(&meta_aa),
            None,
            None,
            &[&probe],
            &[],
            Some(&trk),
            false,
            11.4,
            1.0,
            0.0,
            &dummy_out,
            (0.0, 1.0),
        );
        assert_eq!(
            trig,
            Some(11),
            "LiberatorAG with empty zone after 80L dwell must trigger LiberatorAA (slot 11)"
        );
    }

    #[test]
    fn stasis_frozen_units_are_excluded_from_active_fronts() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );
        let mut frozen = unit(1, 48, 20.0, 20.0);
        frozen.buffs.push(crate::perception::STASIS_WARD_BUFF);
        world.allies.insert(1, frozen);
        world.allies.insert(2, unit(2, 48, 21.0, 20.0));
        world.enemies.insert(10, unit(10, 48, 25.0, 20.0));
        let clusters =
            active_front_clusters_for_policy(&world, &data, &[1, 2], CombatPolicy::ProHybrid);
        assert_eq!(clusters.len(), 1);
        assert_eq!(
            clusters[0].tags,
            vec![2],
            "Stasis-frozen Marine (tag 1) must be excluded from active combat front"
        );
    }

    #[test]
    fn defending_worker_rush_engages_five_or_more_rushing_workers_but_ignores_single_scout() {
        let mut data = UnitData::default();
        for (kind, speed) in [(84, 3.94), (104, 3.94), (59, 0.0)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: if kind == 59 { 0.0 } else { 0.1 },
                    movement_speed: speed,
                    structure: kind == 59,
                    ..Default::default()
                },
            );
        }
        let map = test_map([0xff; 32]);
        let st = state_with_synthetic_bundle(
            CombatPolicy::ProHybrid,
            1,
            None,
            [0.0; NUM_ACTIONS],
            Some([5.0, -5.0, -5.0, 1.0, -5.0, 4.0, -5.0]), // prefers ContinueMine/FleeAway unless clamped
        );
        let mut w = World {
            tick: 120,
            ..World::default()
        };
        let mut nexus = unit(1, 59, 8.0, 8.0);
        nexus.progress = 1.0;
        w.allies.insert(1, nexus);
        for i in 0..6u64 {
            w.allies
                .insert(10 + i, unit(10 + i, 84, 6.0 + i as f32 * 0.4, 7.0));
        }
        // Single enemy scout worker: ProHybrid must stay out (normal opening untouched).
        w.enemies.insert(100, unit(100, 104, 8.0, 6.0));
        assert!(
            st.plan_worker_rush_and_repair(&w, &data, &map, &[], &BTreeSet::new())
                .is_empty(),
            "single scout worker must not trigger ProHybrid defending_worker_rush"
        );
        // 5+ rushing enemy workers in mineral line: healthy defending Probes actively engage!
        for i in 1..5u64 {
            w.enemies
                .insert(100 + i, unit(100 + i, 104, 7.5 + i as f32 * 0.3, 6.0));
        }
        let props = st.plan_worker_rush_and_repair(&w, &data, &map, &[], &BTreeSet::new());
        assert!(
            !props.is_empty() && props.iter().all(|p| p.order.ability == ATTACK),
            "5+ rushing enemy workers must trigger active defending worker focus-fire micro"
        );
    }

    #[test]
    fn observer_maintains_standoff_on_revealed_burrowed_lurkers_without_recloaking() {
        let mut data = UnitData::default();
        data.units.insert(
            82,
            UnitType {
                movement_speed: 2.625,
                ..Default::default()
            },
        );
        data.units.insert(
            83,
            UnitType {
                ground_range: 6.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        data.units.insert(
            503,
            UnitType {
                ground_range: 8.0,
                ..Default::default()
            },
        );
        data.units.insert(
            107,
            UnitType {
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        let map = test_map([0xff; 32]);
        let mut bias = [0.0_f32; NUM_ACTIONS];
        bias[6] = 6.0; // neural head would flee backward if detector_seen did not claim Observer
        let st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, bias, None);

        // Revealed burrowed Lurker (cloak == 3, is_burrowed == true) with EMPTY hidden_enemies
        // and nearby Hydralisk AA: Observer MUST stay in `detector_seen` inside 11.0t detection
        // radius (holding 7-9.2t standoff), never retreating past 11.0t and re-cloaking Lurker!
        let mut w = World {
            tick: 400,
            ..World::default()
        };
        let mut obs = unit(10, 82, 4.0, 8.0);
        obs.flying = true;
        w.allies.insert(10, obs);
        w.allies.insert(11, unit(11, 83, 5.0, 8.0));

        let mut lurker = unit(100, 503, 14.5, 8.0); // 10.5t from Observer (about to lose 11t vision)
        lurker.is_burrowed = true;
        lurker.cloak = 3;
        w.enemies.insert(100, lurker);
        w.enemies.insert(101, unit(101, 107, 15.0, 8.0)); // Hydra AA right behind Lurker
        assert!(w.hidden_enemies.is_empty());

        let props = st.plan_front(&FramePerception::new(&w), &data, &map, &[10, 11], &[], true);
        let obs_prop = props
            .iter()
            .find(|p| p.tags.contains(&10))
            .expect("Observer at 10.5t must step inward to maintain 8.5t standoff");
        assert_eq!(obs_prop.order.ability, MOVE);
        let (gx, gy) = obs_prop.order.point_xy().expect("move point");
        let dist_to_lurker = (gx - 14.5).hypot(gy - 8.0);
        assert!(
            (7.0..=9.5).contains(&dist_to_lurker),
            "Observer target ({gx:.2}, {gy:.2}) must keep 7-9.5t detection standoff from Lurker, got {dist_to_lurker:.2}"
        );

        // Once Observer is already cleanly at 8.5t from Lurker and outside 6.5t Hydra AA,
        // it must hold steady (zero flee proposals past 11t).
        w.allies.get_mut(&10).unwrap().x = 6.0; // 8.5t from Lurker (14.5), 9.0t from Hydra (15.0)
        let hold_props =
            st.plan_front(&FramePerception::new(&w), &data, &map, &[10, 11], &[], true);
        assert!(
            !hold_props.iter().any(|p| p.tags.contains(&10)),
            "Observer at clean 8.5t standoff must hold steady rather than fleeing past 11t, got {hold_props:?}"
        );
    }

    #[test]
    fn observer_peels_outside_hydralisk_aa_range_while_keeping_lurker_revealed() {
        let mut data = UnitData::default();
        data.units.insert(
            82,
            UnitType {
                movement_speed: 2.625,
                ..Default::default()
            },
        );
        data.units.insert(
            83,
            UnitType {
                ground_range: 6.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        data.units.insert(
            503,
            UnitType {
                ground_range: 8.0,
                ..Default::default()
            },
        );
        data.units.insert(
            107,
            UnitType {
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        let mut map = test_map([0xff; 32]);
        map.playable = ((0, 0), (40, 40));
        let mut bias = [0.0_f32; NUM_ACTIONS];
        bias[6] = 6.0;
        let st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, bias, None);

        // #599 pg34-07 geometry: Hydralisk advances between Observer and burrowed Lurker
        // (Observer at 9.2t from Lurker, only 4.7t from Hydralisk). Observer MUST peel to
        // >= 7.5t from Hydralisk while staying strictly inside 11.0t Lurker detection radius.
        let mut w = World {
            tick: 480,
            ..World::default()
        };
        let mut obs = unit(10, 82, 15.3, 20.0);
        obs.flying = true;
        w.allies.insert(10, obs);
        w.allies.insert(11, unit(11, 83, 15.0, 20.0));

        let mut lurker = unit(100, 503, 24.5, 20.0);
        lurker.is_burrowed = true;
        lurker.cloak = 3;
        w.enemies.insert(100, lurker);
        w.enemies.insert(101, unit(101, 107, 20.0, 20.0));

        let props = st.plan_front(&FramePerception::new(&w), &data, &map, &[10, 11], &[], true);
        let obs_prop = props
            .iter()
            .find(|p| p.tags.contains(&10))
            .expect("Observer at 4.7t from Hydralisk must peel outside AA range");
        assert_eq!(obs_prop.order.ability, MOVE);
        let (gx, gy) = obs_prop.order.point_xy().expect("move point");
        let dist_to_hydra = (gx - 20.0).hypot(gy - 20.0);
        let dist_to_lurker = (gx - 24.5).hypot(gy - 20.0);
        assert!(
            dist_to_hydra >= 7.5,
            "Observer peel target ({gx:.2}, {gy:.2}) must stay >= 7.5t from Hydralisk, got {dist_to_hydra:.2}"
        );
        assert!(
            dist_to_lurker <= 10.5,
            "Observer peel target ({gx:.2}, {gy:.2}) must stay inside 11.0t Lurker detection, got {dist_to_lurker:.2}"
        );

        // Once Observer arrives at that peeled standoff point, it holds steady (no oscillation).
        let obs_mut = w.allies.get_mut(&10).unwrap();
        obs_mut.x = gx;
        obs_mut.y = gy;
        let hold_props =
            st.plan_front(&FramePerception::new(&w), &data, &map, &[10, 11], &[], true);
        assert!(
            !hold_props.iter().any(|p| p.tags.contains(&10)),
            "Observer at peeled AA-safe standoff ({gx:.2}, {gy:.2}) must hold steady, got {hold_props:?}"
        );

        // Also verify unrevealed LurkerSpines (EffectId == 12) peels away from advancing Hydra.
        let mut w_hidden = World {
            tick: 480,
            ..World::default()
        };
        let mut obs2 = unit(10, 82, 16.5, 20.0);
        obs2.flying = true;
        w_hidden.allies.insert(10, obs2);
        w_hidden.allies.insert(11, unit(11, 83, 15.0, 20.0));
        w_hidden.enemies.insert(101, unit(101, 107, 20.0, 20.0));
        w_hidden.effects.push(crate::world::Effect {
            id: 12,
            owner: 2,
            alliance: 4,
            positions: vec![(24.5, 20.0)],
            radius: 0.5,
        });
        let hidden_props = st.plan_front(
            &FramePerception::new(&w_hidden),
            &data,
            &map,
            &[10, 11],
            &[],
            true,
        );
        let obs_hidden = hidden_props
            .iter()
            .find(|p| p.tags.contains(&10))
            .expect("Observer near unrevealed LurkerSpines + Hydralisk at 3.5t must peel");
        let (hx, hy) = obs_hidden.order.point_xy().expect("move point");
        assert!(
            (hx - 20.0).hypot(hy - 20.0) >= 7.5 && (hx - 24.5).hypot(hy - 20.0) <= 10.5,
            "Hidden-target Observer peel ({hx:.2}, {hy:.2}) must keep >= 7.5t from Hydra and <= 10.5t from LurkerSpines"
        );
    }

    #[test]
    fn crushed_melee_and_short_range_disengage_does_not_ping_pong_back_to_attack() {
        let mut data = UnitData::default();
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            84,
            UnitType {
                movement_speed: 2.8125,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(4.0, 8.0)];
        let mut atk_bias = [-10.0_f32; NUM_ACTIONS];
        atk_bias[1] = 6.0;
        let st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, atk_bias, None);

        let mut w = World {
            tick: 8000,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 59, 4.0, 8.0));
        for t in 10..22 {
            w.allies
                .insert(t, unit(t, 84, 5.0 + (t - 10) as f32 * 0.1, 8.0));
        }
        // 10 supply of home-rally reinforcements so outnumbered vanguard disengages.
        for t in 30..35 {
            w.allies
                .insert(t, unit(t, 73, 8.0, 8.0 + (t - 30) as f32 * 0.3));
        }
        // 1 lonely healthy Zealot far from home at (40, 8) vs 8 enemy Marines at (45, 8).
        let mut zealot = unit(50, 73, 40.0, 8.0);
        zealot.health = 100.0;
        zealot.health_max = 100.0;
        zealot.cooldown = 0.0;
        w.allies.insert(50, zealot);
        for t in 100..108 {
            w.enemies
                .insert(t, unit(t, 48, 45.0, 8.0 + (t - 100) as f32 * 0.25));
        }

        // Tick 1: outnumbered Zealot disengages toward home with MOVE (Intent::Escape).
        let props1 = st.plan_front(&FramePerception::new(&w), &data, &map, &[50], &[], true);
        let escape = props1
            .iter()
            .find(|p| p.tags.contains(&50) && p.order.ability == MOVE && p.intent == Intent::Escape)
            .expect("crushed away-from-home Zealot must disengage toward home");
        let (rx, ry) = escape.order.point_xy().expect("retreat move target");

        // Tick 2: while already executing that disengage MOVE, (4a)/(4b) MUST NOT overwrite it
        // with ATTACK (eliminates the 0.2-0.6s ATK <-> MOVE ping-pong loop in #5257866).
        w.allies
            .get_mut(&50)
            .unwrap()
            .orders
            .push(crate::world::Order::point(MOVE, rx, ry));
        let props2 = st.plan_front(&FramePerception::new(&w), &data, &map, &[50], &[], true);
        assert!(
            !props2
                .iter()
                .any(|p| p.tags.contains(&50) && p.order.ability == ATTACK),
            "retreating outnumbered Zealot must NOT be snapped back to ATTACK by (4a)/(4b), got {props2:?}"
        );
    }

    #[test]
    fn calibrated_spell_slot_margin_prevents_low_tau_feedback_cannibalizing_psistorm() {
        // Exact #613/#614 numbers: PsiStorm (p=0.24, tau=0.16 -> margin +0.08) MUST beat
        // Feedback (p=0.04, tau=0.025 -> margin +0.015), whereas p/tau (1.50 vs 1.60) let
        // Feedback steal 50 energy and lock HT out of 75-energy PsiStorm!
        assert!(spell_slot_margin(0.24, 0.16) > spell_slot_margin(0.04, 0.025));

        let mut data = UnitData::default();
        data.units.insert(
            75,
            UnitType {
                movement_speed: 2.625,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );
        const FEEDBACK_API: u32 = 140;
        let mut w = World {
            tick: 1000,
            ..Default::default()
        };
        w.upgrades.push(52); // Psi Storm researched
        let mut ht = unit(10, 75, 10.0, 10.0);
        ht.energy = 100.0;
        ht.ready = Some(vec![PSI_STORM_ABILITY, FEEDBACK_API]);
        w.allies.insert(10, ht);
        // 3 enemy Marines clustered in Storm range + 1 Medivac with 80 energy in Feedback range.
        for t in 100..103 {
            w.enemies
                .insert(t, unit(t, 48, 16.0, 10.0 + (t - 100) as f32 * 0.6));
        }
        let mut med = unit(105, 54, 16.0, 10.0);
        med.flying = true;
        med.energy = 80.0;
        w.enemies.insert(105, med);

        let st =
            state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, [0.0; NUM_ACTIONS], None);
        let mut bundle = Arc::try_unwrap(st.model.expect("synthetic bundle")).expect("sole owner");
        // Set exact calibrated thresholds from #613: PsiStorm tau=0.16, Feedback tau=0.025.
        bundle
            .spell_thresholds
            .insert(PSI_STORM_ABILITY.to_string(), 0.16);
        bundle
            .spell_thresholds
            .insert(FEEDBACK_API.to_string(), 0.025);

        // Craft active logits (slots 1..=13) whose softmax yields p_point ~ 0.24, p_unit ~ 0.04.
        let mut action_logits = [-1e9_f32; NUM_ACTIONS];
        action_logits[1] = 0.72_f32.ln();
        action_logits[12] = 0.24_f32.ln(); // CastPoint (PsiStorm)
        action_logits[13] = 0.04_f32.ln(); // CastUnit (Feedback)
        let storm_meta = AbilityMeta {
            index: 0,
            name: "PsiStorm".to_owned(),
            target_kind: "point".to_owned(),
            base75689_api_id: PSI_STORM_ABILITY,
            actor_unit_ids: vec![75],
            cast_range: 9.0,
            energy_cost: 75,
            upgrade_id: 52,
        };
        let feedback_meta = AbilityMeta {
            index: 1,
            name: "Feedback".to_owned(),
            target_kind: "unit".to_owned(),
            base75689_api_id: FEEDBACK_API,
            actor_unit_ids: vec![75],
            cast_range: 10.0,
            energy_cost: 50,
            upgrade_id: 0,
        };
        let enemies: Vec<&Unit> = [100, 101, 102, 105].iter().map(|t| &w.enemies[t]).collect();
        let out = ForwardOutput {
            action_logits,
            move_params: [0.0; 3],
            target_logits: [0.0; K_ENEMIES],
            ability_logits: vec![0.0; 2],
            q_values: Some([0.0; NUM_ACTIONS]),
            v_value: Some(0.0),
            h2: [0.0; HEAD_HIDDEN_DIM],
            loops_used: 1,
            step_rels: Vec::new(),
            move_bin_logits: None,
            move_off: None,
            cond_action_used: None,
        };
        let winner = try_trigger_calibrated_spell(
            &bundle,
            &w,
            &data,
            &w.allies[&10],
            &action_logits,
            None,
            Some(&storm_meta),
            Some(&feedback_meta),
            &enemies,
            &[],
            None,
            false,
            6.0,
            1.0,
            0.0,
            &out,
            (1.0, 0.0),
        );
        assert_eq!(
            winner,
            Some(12),
            "CastPoint PsiStorm (p=0.24, tau=0.16, margin=+0.08) MUST beat CastUnit Feedback (p=0.04, tau=0.025, margin=+0.015)"
        );
    }

    #[test]
    fn viking_fighter_lands_when_all_enemy_air_dead_and_ground_targets_remain() {
        let mut data = UnitData::default();
        data.units.insert(
            35,
            UnitType {
                air_range: 9.0,
                ground_range: 0.0,
                movement_speed: 3.85,
                ..Default::default()
            },
        );
        data.units.insert(
            34,
            UnitType {
                ground_range: 6.0,
                air_range: 0.0,
                movement_speed: 2.25,
                ..Default::default()
            },
        );
        data.units.insert(
            33,
            UnitType {
                ground_range: 7.0,
                air_range: 0.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        data.units.insert(
            4,
            UnitType {
                ground_range: 7.0,
                air_range: 0.0,
                movement_speed: 2.25,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                ..Default::default()
            },
        );
        let map = test_map([0xff; 32]);
        let mut bias = [0.0_f32; NUM_ACTIONS];
        bias[1] = 6.0; // neural head prefers AttackPointNear even when air-only
        let mut st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 0, None, bias, None);

        // 1. Opening tick with ONLY ground vanguard visible: VikingFighter MUST stay airborne
        //    so it never lands prematurely into fogged Liberators or Colossi (#581).
        let mut w = World {
            tick: 1200,
            ..World::default()
        };
        let mut vik = unit(20, 35, 6.0, 8.0);
        vik.flying = true;
        vik.ready = Some(vec![VIKING_ASSAULT_ABILITY]);
        w.allies.insert(20, vik);
        w.enemies.insert(200, unit(200, 33, 12.0, 8.0));
        st.observe(&w);
        let opening_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[20], &[], true);
        assert!(
            !opening_props
                .iter()
                .any(|p| p.order.ability == VIKING_ASSAULT_ABILITY),
            "VikingFighter must NOT land on tick-0 ground vanguard fog, got {opening_props:?}"
        );

        // 2. While enemy air (Medivac 54) is alive, VikingFighter stays airborne.
        w.tick = 1208;
        let mut med = unit(201, 54, 14.0, 8.0);
        med.flying = true;
        w.enemies.insert(201, med);
        st.observe(&w);
        let air_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[20], &[], true);
        assert!(
            !air_props
                .iter()
                .any(|p| p.order.ability == VIKING_ASSAULT_ABILITY),
            "VikingFighter must NOT land while enemy air units remain alive, got {air_props:?}"
        );

        // 3. Once previously-seen enemy air dies and stays gone >=24L, VikingFighter lands (`403`).
        w.enemies.remove(&201);
        w.tick = 1236;
        st.observe(&w);
        let props = st.plan_front(&FramePerception::new(&w), &data, &map, &[20], &[], true);
        assert!(
            props
                .iter()
                .any(|p| p.tags.contains(&20) && p.order.ability == VIKING_ASSAULT_ABILITY),
            "surviving VikingFighter after confirmed air kill must land (403) against ground Tanks, got {props:?}"
        );

        // 4. Symmetric emergency takeoff: landed VikingAssault (34) seeing a Colossus (4)
        //    must immediately lift off (`VIKING_FIGHTER_ABILITY = 405`).
        let mut landed = unit(20, 34, 6.0, 8.0);
        landed.flying = false;
        landed.ready = Some(vec![VIKING_FIGHTER_ABILITY]);
        w.allies.insert(20, landed);
        w.enemies.insert(202, unit(202, 4, 13.0, 8.0));
        w.tick = 1244;
        st.observe(&w);
        let takeoff_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[20], &[], true);
        assert!(
            takeoff_props
                .iter()
                .any(|p| p.tags.contains(&20) && p.order.ability == VIKING_FIGHTER_ABILITY),
            "landed VikingAssault seeing Colossus must immediately take off (405), got {takeoff_props:?}"
        );
    }

    #[test]
    fn w20_reject_hygiene_stasis_129_tank_min_range_auto_turret_and_snipe_targets() {
        // 1. Stasis Ward buff is SC2 129 (NOT 11 = QueenSpawnLarvaTimer), and targetable() skips it.
        assert_eq!(crate::perception::STASIS_WARD_BUFF, 129);
        let mut injected_hatch = unit(1, 86, 5.0, 5.0);
        injected_hatch.buffs.push(11);
        assert!(!crate::perception::in_stasis(&injected_hatch));
        let mut frozen = unit(2, 48, 8.0, 5.0);
        frozen.buffs.push(129);
        assert!(crate::perception::in_stasis(&frozen));
        assert!(!targetable(&frozen));

        // 2. Sieged Tank (kind 32) min-range rejects targets inside 2.25t edge distance.
        let mut tank = unit(3, 32, 10.0, 10.0);
        tank.radius = 0.875;
        let mut close_ling = unit(4, 105, 12.0, 10.0);
        close_ling.radius = 0.375;
        let mut far_roach = unit(5, 110, 17.0, 10.0);
        far_roach.radius = 0.625;
        assert!(!sieged_tank_in_range(&tank, &close_ling));
        assert!(sieged_tank_in_range(&tank, &far_roach));

        // 3. Auto-Turret (1764) requires 2x2 buildable+pathable cells clear of ground units.
        let map = test_map([0xff; 32]);
        let unbuildable = test_map([0x00; 32]);
        let mut w = World::default();
        assert!(auto_turret_placement_valid(&w, &map, (8.0, 8.0)));
        assert!(!auto_turret_placement_valid(&w, &unbuildable, (8.0, 8.0)));
        // A ground Marine standing inside the 2x2 footprint invalidates turret placement.
        let mut blocker = unit(6, 48, 8.5, 8.0);
        blocker.radius = 0.375;
        w.enemies.insert(6, blocker);
        assert!(!auto_turret_placement_valid(&w, &map, (8.0, 8.0)));
        // A flying Medivac overhead does NOT block ground turret placement.
        w.enemies.get_mut(&6).unwrap().flying = true;
        assert!(auto_turret_placement_valid(&w, &map, (8.0, 8.0)));

        // 4. Ghost SteadyTargeting (2714) requires live non-structure biological combat units
        //    and excludes non-bio, Stasis, Creep Tumors (87/137/138), Eggs (103), Larvae (151), Locusts (489).
        let mut data = UnitData::default();
        data.units.insert(
            688,
            UnitType {
                attributes: vec![ATTR_BIOLOGICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                attributes: vec![ATTR_ARMORED, ATTR_MECHANICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            489,
            UnitType {
                attributes: vec![ATTR_BIOLOGICAL],
                ..Default::default()
            },
        );
        data.units.insert(
            137,
            UnitType {
                attributes: vec![ATTR_BIOLOGICAL],
                structure: true,
                ..Default::default()
            },
        );
        let ravager = unit(10, 688, 15.0, 10.0);
        assert!(snipe_target_valid(&ravager, &data));
        let mut stasis_rav = unit(11, 688, 15.0, 10.0);
        stasis_rav.buffs.push(129);
        assert!(!snipe_target_valid(&stasis_rav, &data));
        assert!(!snipe_target_valid(&unit(12, 74, 15.0, 10.0), &data));
        assert!(!snipe_target_valid(&unit(13, 489, 15.0, 10.0), &data));
        assert!(!snipe_target_valid(&unit(14, 137, 15.0, 10.0), &data));
    }

    #[test]
    fn w21_siege_tank_terrain_clear_blocks_unpathable_and_overlapping_obstacles() {
        let map = test_map([0xff; 32]);
        let unpathable = test_map([0x00; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            19,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            47,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World::default();
        let mut tank = unit(1, 33, 8.0, 8.0);
        tank.radius = 0.875;
        assert!(siege_tank_terrain_clear(&w, &data, &map, &tank));
        assert!(!siege_tank_terrain_clear(&w, &data, &unpathable, &tank));

        // Raised Supply Depot (19) overlapping siege footprint blocks 388.
        let mut depot = unit(2, 19, 9.2, 8.0);
        depot.radius = 1.0;
        w.allies.insert(2, depot);
        assert!(!siege_tank_terrain_clear(&w, &data, &map, &tank));

        // Lowered Supply Depot (47) does NOT block SiegeMode.
        w.allies.get_mut(&2).unwrap().kind = 47;
        assert!(siege_tank_terrain_clear(&w, &data, &map, &tank));

        // Force Field (135) overlapping Tank blocks SiegeMode.
        let mut ff = unit(3, 135, 9.0, 8.0);
        ff.radius = 1.5;
        w.neutral.insert(3, ff);
        assert!(!siege_tank_terrain_clear(&w, &data, &map, &tank));
    }

    #[test]
    fn w21_raider_worker_defense_respects_sieged_tank_range_and_friendly_splash() {
        let mut data = UnitData::default();
        data.units.insert(
            32,
            UnitType {
                ground_range: 13.0,
                movement_speed: 0.0,
                mineral_cost: 150,
                vespene_cost: 125,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                mineral_cost: 50,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.94,
                mineral_cost: 50,
                ..Default::default()
            },
        );
        let map = test_map([0xff; 32]);
        let mut bias = [0.0_f32; NUM_ACTIONS];
        bias[3] = 6.0; // DirectTarget: falls through execute_action when out of sieged_tank_in_range
        let mut st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 0, None, bias, None);

        // 1. Exact #677 edge case: Sieged Tank (32, r=0.875) vs raiding Marine (48, r=0.375)
        //    at dist = 14.20t (<= 14.25 in_reach, > 13.0 sieged_tank_in_range) near allied SCV:
        //    must NOT emit ATTACK (23) -> prevents 23/209 TargetOutOfRange.
        let mut w = World {
            tick: 6_448,
            ..World::default()
        };
        let mut tank = unit(1, 32, 8.0, 1.0);
        tank.radius = 0.875;
        let mut marine = unit(10, 48, 8.33, 15.20);
        marine.radius = 0.375;
        let mut scv1 = unit(2, 45, 5.0, 14.0);
        scv1.radius = 0.375;
        w.allies.insert(1, tank.clone());
        w.allies.insert(2, scv1);
        w.enemies.insert(10, marine);
        st.observe(&w);
        let far_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[1], &[], true);
        assert!(
            !far_props.iter().any(|p| p.order.ability == ATTACK),
            "Sieged Tank must NOT attack raider at dist=14.20t (> 13.0t): {far_props:?}"
        );

        // 2. Raider within 13.0t (dist=11.0t) but surrounded by 3 allied SCVs inside splash:
        //    friendly splash guard must suppress Tank ATTACK (23).
        w.tick = 6_460;
        w.enemies.get_mut(&10).unwrap().x = 8.0;
        w.enemies.get_mut(&10).unwrap().y = 12.0;
        for (idx, (sx, sy)) in [(8.4, 12.0), (7.6, 12.0), (8.0, 12.4)]
            .into_iter()
            .enumerate()
        {
            let mut scv = unit(20 + idx as u64, 45, sx, sy);
            scv.radius = 0.375;
            w.allies.insert(20 + idx as u64, scv);
        }
        st.observe(&w);
        let splash_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[1], &[], true);
        assert!(
            !splash_props.iter().any(|p| p.order.ability == ATTACK),
            "Sieged Tank must NOT shell raider surrounded by allied SCVs: {splash_props:?}"
        );

        // 3. Raider within 13.0t (dist=11.0t) with SCV 4.5t away (worker-defense radius, outside
        //    1.25t splash): Sieged Tank cleanly fires ATTACK (23) at the raider.
        w.tick = 6_472;
        w.allies.remove(&20);
        w.allies.remove(&21);
        w.allies.remove(&22);
        w.allies.get_mut(&2).unwrap().x = 3.5;
        w.allies.get_mut(&2).unwrap().y = 12.0;
        st.observe(&w);
        let ok_props = st.plan_front(&FramePerception::new(&w), &data, &map, &[1], &[], true);
        assert!(
            ok_props
                .iter()
                .any(|p| p.tags.contains(&1) && p.order.ability == ATTACK),
            "Sieged Tank must cleanly fire ATTACK on clear raider at dist=11.0t: {ok_props:?}"
        );
    }

    #[test]
    fn w21_transport_unload_guards_unpathable_obstacles_and_code68_backoff() {
        let map = test_map([0xff; 32]);
        let unpathable = test_map([0x00; 32]);
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 24_956,
            ..World::default()
        };
        // Open interior tile is clear; unpathable map and map-edge tile are rejected.
        assert!(transport_unload_site_clear(&w, &data, &map, (8.0, 8.0)));
        assert!(!transport_unload_site_clear(
            &w,
            &data,
            &unpathable,
            (8.0, 8.0)
        ));
        assert!(!transport_unload_site_clear(&w, &data, &map, (0.2, 8.0)));

        // Ground structure (Hatchery) and neutral mineral/rock block unload at that coordinate.
        let mut hatch = unit(10, 86, 8.0, 8.0);
        hatch.radius = 2.5;
        w.enemies.insert(10, hatch);
        assert!(!transport_unload_site_clear(&w, &data, &map, (8.0, 8.0)));
        w.enemies.remove(&10);

        let mut mineral = unit(11, 341, 8.0, 8.0);
        mineral.radius = 0.75;
        w.neutral.insert(11, mineral);
        assert!(!transport_unload_site_clear(&w, &data, &map, (8.0, 8.0)));

        // ActionResult(68) reject sets 64L unload backoff on that transport tag.
        let mut st = ProPolicyState::default();
        st.rejected(24_956, 396, 68, &[700]);
        assert_eq!(st.tracks.get(&700).unwrap().unload_cooldown_until, 25_020);
    }

    #[test]
    fn w24_slow_off_creep_roach_fights_faster_stalker_instead_of_fleeing() {
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        ); // Hatchery
        data.units.insert(
            104,
            UnitType {
                race: 2,
                movement_speed: 2.8125,
                food_required: 1.0,
                ..Default::default()
            },
        ); // Drone
        data.units.insert(
            110,
            UnitType {
                race: 2,
                ground_range: 4.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        ); // Roach
        data.units.insert(
            74,
            UnitType {
                race: 3,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                food_required: 2.0,
                ..Default::default()
            },
        ); // Stalker

        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(4.0, 8.0)];

        // Neural policy strongly prefers MoveBackRetreat (6).
        let mut retreat_bias = [-10.0_f32; NUM_ACTIONS];
        retreat_bias[6] = 6.0;
        let st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, retreat_bias, None);

        let mut w = World {
            tick: 9_000,
            ..Default::default()
        };
        let mut hatch = unit(1, 86, 4.0, 8.0);
        hatch.progress = 1.0;
        w.allies.insert(1, hatch);
        for t in 10..22 {
            w.allies
                .insert(t, unit(t, 104, 5.0 + (t - 10) as f32 * 0.1, 8.0));
        }
        // >= 8 supply home reinforcements to arm `front_crushed_home`.
        for t in 30..35 {
            w.allies
                .insert(t, unit(t, 110, 8.0, 8.0 + (t - 30) as f32 * 0.3));
        }
        // Injured off-creep Roach (35% HP, cd=0) far from home chased by 6 Stalkers at 6.0t.
        let mut roach = unit(50, 110, 36.0, 8.0);
        roach.health = 50.0;
        roach.health_max = 145.0;
        roach.cooldown = 0.0;
        roach.radius = 0.5;
        w.allies.insert(50, roach);
        for t in 100..106 {
            let mut stalker = unit(t, 74, 42.0, 8.0 + (t - 100) as f32 * 0.3);
            stalker.radius = 0.625;
            w.enemies.insert(t, stalker);
        }

        let props = st.plan_front(&FramePerception::new(&w), &data, &map, &[50], &[], true);
        assert!(
            props
                .iter()
                .any(|p| p.tags.contains(&50) && p.order.ability == ATTACK),
            "slow off-creep Roach caught by faster Stalkers must stand and ATTACK, not flee: {props:?}"
        );
        assert!(
            !props
                .iter()
                .any(|p| p.tags.contains(&50) && p.order.ability == MOVE),
            "slow off-creep Roach must not emit MoveBackRetreat when caught by faster Stalkers: {props:?}"
        );
    }

    #[test]
    fn w28_dropperlord_preserves_unload_1408_seeds_loaded_front_and_overseer_anchors_on_aa_defenders()
     {
        let mut data = UnitData::default();
        for &(id, gr, ar, spd, st) in &[
            (74u32, 6.0f32, 6.0f32, 4.13f32, false), // Stalker
            (84, 0.1, 0.0, 3.94, false),             // Probe
            (893, 0.0, 0.0, 1.27, false),            // OverlordTransport
            (105, 0.1, 0.0, 6.58, false),            // Zergling
            (107, 6.0, 6.0, 3.15, false),            // Hydralisk
            (126, 5.0, 7.0, 1.31, false),            // Queen
            (129, 0.0, 0.0, 2.62, false),            // Overseer
            (55, 6.0, 0.0, 3.85, false),             // Banshee (air, 0 air_range)
            (53, 5.0, 0.0, 5.95, false),             // Hellion (0 air_range)
            (495, 4.0, 0.0, 5.60, false),            // Oracle
        ] {
            data.units.insert(
                id,
                UnitType {
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    structure: st,
                    ..Default::default()
                },
            );
        }
        let mut map = test_map([0xff; 32]);
        map.playable = ((0, 0), (40, 40));

        // 1. Loaded OverlordTransport (893, cargo=8) MUST seed a ProHybrid combat front even
        //    with zero allied Zerglings left, while empty OverlordTransport (cargo=0) does NOT!
        let mut w_drop = World {
            tick: 480,
            ..Default::default()
        };
        let mut loaded_ov = unit(10, 893, 6.0, 8.0);
        loaded_ov.flying = true;
        loaded_ov.cargo_space_taken = 8;
        loaded_ov.cargo_space_max = 8;
        w_drop.allies.insert(10, loaded_ov.clone());
        w_drop.enemies.insert(20, unit(20, 84, 10.0, 8.0)); // Probe (cleanly inside 16x16 pathing)
        w_drop.enemies.insert(21, unit(21, 74, 12.0, 8.0)); // Stalker
        let fronts_loaded =
            active_front_clusters_for_policy(&w_drop, &data, &[10], CombatPolicy::ProHybrid);
        assert_eq!(
            fronts_loaded.len(),
            1,
            "loaded OverlordTransport must seed a ProHybrid combat front"
        );
        w_drop.allies.get_mut(&10).unwrap().cargo_space_taken = 0;
        let fronts_empty =
            active_front_clusters_for_policy(&w_drop, &data, &[10], CombatPolicy::ProHybrid);
        assert!(
            fronts_empty.is_empty(),
            "empty OverlordTransport must stay excluded from solo ProHybrid front seeding"
        );

        // 2. Active OVERLORD_UNLOAD_ALL_AT (1408) on loaded OverlordTransport MUST be preserved
        //    (zero MOVE 16 cancellation or 1408 target-thrashing!) until cargo empties.
        let mut move_bias = [-10.0_f32; NUM_ACTIONS];
        move_bias[4] = 8.0; // neural policy strongly prefers Move
        let st = state_with_synthetic_bundle(CombatPolicy::ProHybrid, 1, None, move_bias, None);
        w_drop.allies.get_mut(&10).unwrap().cargo_space_taken = 8;
        w_drop
            .allies
            .get_mut(&10)
            .unwrap()
            .orders
            .push(crate::world::Order::point(1408, 10.0, 8.0));
        let props_keep = st.plan_front(
            &FramePerception::new(&w_drop),
            &data,
            &map,
            &[10],
            &[],
            true,
        );
        assert!(
            !props_keep.iter().any(|p| p.tags.contains(&10)),
            "in-flight 1408 unload order to a clear point must not be cancelled by MOVE or re-targeted: {props_keep:?}"
        );

        // 3. cliff29-02 geometry: Overseer detecting 3 cloaked Banshees with 2 Queens at Hatchery
        //    (south-east) and 1 lone Zergling flanking NORTH-WEST behind the Banshees MUST stay
        //    anchored on the Queen/AA side (south-east), NEVER flying north-west across Banshees!
        let mut w_ban = World {
            tick: 260,
            ..Default::default()
        };
        let mut ov = unit(10, 129, 20.0, 15.0);
        ov.flying = true;
        w_ban.allies.insert(10, ov);
        w_ban.allies.insert(11, unit(11, 126, 20.5, 15.0)); // Queen 1 (AA)
        w_ban.allies.insert(12, unit(12, 126, 21.0, 16.0)); // Queen 2 (AA)
        w_ban.allies.insert(13, unit(13, 105, 14.0, 26.0)); // Lone flanking Zergling NORTH of Banshees!
        for (idx, (bx, by)) in [(15.0, 20.0), (16.0, 21.0), (17.0, 22.0)]
            .into_iter()
            .enumerate()
        {
            let mut b = unit(100 + idx as u64, 55, bx, by);
            b.flying = true;
            b.cloak = 2; // CloakedDetected
            w_ban.enemies.insert(b.tag, b);
        }
        let props_ov = st.plan_front(
            &FramePerception::new(&w_ban),
            &data,
            &map,
            &[10, 11, 12, 13],
            &[],
            true,
        );
        if let Some(ov_cmd) = props_ov.iter().find(|p| p.tags.contains(&10)) {
            let (gx, gy) = ov_cmd.order.point_xy().expect("move point");
            assert!(
                gy < 21.0 && gx > 16.0,
                "Overseer must stay on Queen AA defender side (SE), not follow lone Zergling NW: ({gx:.2}, {gy:.2})"
            );
            for &(bx, by) in &[(15.0_f32, 20.0_f32), (16.0, 21.0), (17.0, 22.0)] {
                assert!(
                    (gx - bx).hypot(gy - by) <= 10.5,
                    "Overseer ({gx:.2}, {gy:.2}) must keep all 3 Banshees inside 11t detection"
                );
            }
        }

        // 4. Stasis Ward: ProCombat ability_ready matches live SC2 2505 and emits 2505 (never 2503!).
        let stasis_meta = AbilityMeta {
            index: 43,
            name: "StasisWard".into(),
            target_kind: "point".into(),
            base75689_api_id: STASIS_WARD_ABILITY,
            actor_unit_ids: vec![495],
            cast_range: 4.0,
            energy_cost: 50,
            upgrade_id: 0,
        };
        let mut oracle = unit(30, 495, 10.0, 10.0);
        oracle.flying = true;
        oracle.energy = 60.0;
        oracle.ready = Some(vec![1, 16, 2146, 2375, 2505]);
        assert!(
            ability_is_legal(&w_drop, &oracle, &stasis_meta),
            "ability_is_legal must recognize live SC2 BUILD_STASISTRAP (2505) for StasisWard (2503)"
        );
        oracle.ready = Some(vec![1, 16, 2146, 2375]);
        assert!(
            !ability_is_legal(&w_drop, &oracle, &stasis_meta),
            "ability_is_legal must reject StasisWard when SC2 ready list omits 2505"
        );
    }

    #[test]
    fn pro_combat_v5_golden_parity() {
        #[derive(Deserialize)]
        struct ExpectedDecodedMoveV5 {
            bin_idx: usize,
        }
        #[derive(Deserialize)]
        struct ExpectedV5 {
            loops_used: usize,
            step_rels: Vec<f32>,
            action_logits_raw: Vec<f32>,
            action_logits_calibrated: Vec<f32>,
            move_bin_logits: Vec<f32>,
            move_off: Vec<f32>,
            decoded_move: ExpectedDecodedMoveV5,
            target_logits: Vec<f32>,
            ability_logits: Vec<f32>,
        }
        #[derive(Deserialize)]
        struct CombatCaseV5 {
            name: String,
            race_idx: usize,
            actor_kind_idx: usize,
            prev_orders: [usize; PREV_HISTORY_LEN],
            actor_feats: Vec<f32>,
            enemy_kind_idx: [usize; K_ENEMIES],
            enemy_mask: [f32; K_ENEMIES],
            enemy_feats: [Vec<f32>; K_ENEMIES],
            ally_kind_idx: [usize; K_ALLIES],
            ally_mask: [f32; K_ALLIES],
            ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
            cond_action: usize,
            ux: f32,
            uy: f32,
            expected_fixed_max: ExpectedV5,
            expected_adaptive: ExpectedV5,
        }
        #[derive(Deserialize)]
        struct GoldenFileV5 {
            schema: u32,
            name: String,
            combat_cases: Vec<CombatCaseV5>,
        }

        let Ok(dir) = std::env::var("PRO_COMBAT_V5_PARITY_DIR") else {
            return;
        };
        let dir = PathBuf::from(dir);
        let model_path = dir.join("pro_combat_v5.json");
        let golden_path = dir.join("golden_vectors.json");
        let bundle = ProCombatBundle::from_json_str(
            &std::fs::read_to_string(&model_path).expect("read pro_combat_v5.json"),
        )
        .expect("parse pro_combat_v5.json");
        let golden: GoldenFileV5 = serde_json::from_str(
            &std::fs::read_to_string(&golden_path).expect("read golden_vectors.json"),
        )
        .expect("parse golden_vectors.json");
        assert_eq!(golden.schema, SCHEMA_VERSION_V5);
        assert_eq!(golden.name, SCHEMA_NAME_V5);
        assert!(!golden.combat_cases.is_empty());

        let mut global_max_diff = 0.0_f32;
        let mut check_slice = |label: &str, field: &str, actual: &[f32], expected: &[f32]| {
            assert_eq!(actual.len(), expected.len(), "{label}:{field} len mismatch");
            let max_diff = actual
                .iter()
                .zip(expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0.0_f32, f32::max);
            global_max_diff = global_max_diff.max(max_diff);
            assert!(
                max_diff < 1e-4,
                "{label}:{field} max_diff {max_diff} >= 1e-4"
            );
        };

        for case in &golden.combat_cases {
            assert_eq!(
                case.actor_feats.len(),
                ACTOR_FEAT_DIM_V5,
                "{} actor_feats must have len 61",
                case.name
            );
            let mut actor_feats = [0.0_f32; ACTOR_FEAT_DIM];
            let mut actor_feats_v4 = [0.0_f32; ACTOR_HAZARD_DIM_V4];
            let mut actor_feats_v5 = [0.0_f32; ACTOR_FIGHT_COND_DIM_V5];
            actor_feats.copy_from_slice(&case.actor_feats[..ACTOR_FEAT_DIM]);
            actor_feats_v4.copy_from_slice(&case.actor_feats[ACTOR_FEAT_DIM..ACTOR_FEAT_DIM_V4]);
            actor_feats_v5.copy_from_slice(&case.actor_feats[ACTOR_FEAT_DIM_V4..]);

            let mut ef_base = [[0.0_f32; ENEMY_FEAT_DIM]; K_ENEMIES];
            let mut ef_v3 = [[0.0_f32; 2]; K_ENEMIES];
            let mut ef_v5 = [[0.0_f32; ENEMY_FIGHT_COND_DIM_V5]; K_ENEMIES];
            for k in 0..K_ENEMIES {
                assert_eq!(case.enemy_feats[k].len(), ENEMY_FEAT_DIM_V5);
                ef_base[k].copy_from_slice(&case.enemy_feats[k][..ENEMY_FEAT_DIM]);
                ef_v3[k].copy_from_slice(&case.enemy_feats[k][ENEMY_FEAT_DIM..ENEMY_FEAT_DIM_V3]);
                ef_v5[k].copy_from_slice(&case.enemy_feats[k][ENEMY_FEAT_DIM_V3..]);
            }

            let input = ForwardInput {
                race_idx: case.race_idx,
                actor_kind_idx: case.actor_kind_idx,
                prev_orders: case.prev_orders,
                actor_feats,
                actor_feats_v4,
                actor_feats_v5,
                enemy_kind_idx: case.enemy_kind_idx,
                enemy_mask: case.enemy_mask,
                enemy_feats: ef_base,
                enemy_feats_v3: ef_v3,
                enemy_feats_v5: ef_v5,
                ally_kind_idx: case.ally_kind_idx,
                ally_mask: case.ally_mask,
                ally_feats: case.ally_feats,
            };
            for (mode_label, adaptive, exp) in [
                ("fixed_max", false, &case.expected_fixed_max),
                ("adaptive", true, &case.expected_adaptive),
            ] {
                let tag = format!("{}:{mode_label}", case.name);
                let raw =
                    bundle.forward_with_options(&input, false, adaptive, Some(case.cond_action));
                let cal =
                    bundle.forward_with_options(&input, true, adaptive, Some(case.cond_action));
                assert_eq!(raw.loops_used, exp.loops_used, "{tag} loops_used mismatch");
                check_slice(&tag, "step_rels", &raw.step_rels, &exp.step_rels);
                check_slice(
                    &tag,
                    "action_raw",
                    &raw.action_logits,
                    &exp.action_logits_raw,
                );
                check_slice(
                    &tag,
                    "action_cal",
                    &cal.action_logits,
                    &exp.action_logits_calibrated,
                );
                check_slice(&tag, "target", &raw.target_logits, &exp.target_logits);
                check_slice(&tag, "ability", &raw.ability_logits, &exp.ability_logits);
                check_slice(
                    &tag,
                    "move_bin_logits",
                    &raw.move_bin_logits.expect("v5 move_bin_logits"),
                    &exp.move_bin_logits,
                );
                check_slice(
                    &tag,
                    "move_off",
                    &raw.move_off.expect("v5 move_off"),
                    &exp.move_off,
                );
                let dec = bundle
                    .decode_vq_move(&raw.h2, case.race_idx, case.cond_action, case.ux, case.uy)
                    .expect("decode_vq_move");
                assert_eq!(dec.bin_idx, exp.decoded_move.bin_idx);
            }
        }
        eprintln!(
            "pro_combat_v5 golden parity: {} cases, max_abs_diff = {:.3e}",
            golden.combat_cases.len(),
            global_max_diff
        );
    }

    #[test]
    fn pro_combat_v5_live_fight_condition_features_match_spec() {
        // Synthetic 64x64 map: high ground y < 30 (elev=159), narrow 3-tile ramp y=30..36 x=30..33,
        // low ground y >= 36 (elev=143).
        let (w_sz, h_sz) = (64u32, 64u32);
        let mut pathable = vec![1u8; (w_sz * h_sz) as usize];
        let mut terrain = vec![143u8; (w_sz * h_sz) as usize];
        for y in 0..30 {
            for x in 0..w_sz {
                terrain[(y * w_sz + x) as usize] = 159;
            }
        }
        for y in 30..36 {
            for x in 0..w_sz {
                pathable[(y * w_sz + x) as usize] = 0;
            }
            for x in 30..33 {
                pathable[(y * w_sz + x) as usize] = 1;
                terrain[(y * w_sz + x) as usize] = 159 - ((y - 29) as u8) * 2;
            }
        }
        let map = MapInfo::from_test_grids(w_sz, h_sz, pathable, Some(terrain), vec![(50.0, 50.0)]);

        let mut world = World {
            tick: 5_000,
            ..Default::default()
        };
        // Creep covers y >= 32 (so low ground and ramp bottom are on creep; high ground y=26 is off creep).
        let mut creep_px = vec![0u8; (w_sz * h_sz) as usize];
        for y in 32..h_sz {
            for x in 0..w_sz {
                creep_px[(y * w_sz + x) as usize] = 1;
            }
        }
        world.creep_map =
            crate::world::CreepMap::from_pixels(w_sz as usize, h_sz as usize, creep_px);

        let mut bundle = synthetic_test_bundle([0.0; NUM_ACTIONS], None);
        bundle.schema = SCHEMA_VERSION_V5;
        bundle.name = SCHEMA_NAME_V5.to_owned();

        // Actor Marine on high ground at (31.5, 26.0), two allied Marines forming a concave arc
        // around enemy centroid, completed friendly Bunker <= 9t, and completed Raven detector <= 11t.
        let mut actor = unit(1, 48, 31.5, 26.0);
        actor.progress = 1.0;
        let ally_l = unit(2, 48, 25.5, 30.0);
        let ally_r = unit(3, 48, 37.5, 30.0);
        let mut bunker = unit(4, 24, 31.5, 20.0); // dist 6.0 <= 9.0
        bunker.progress = 1.0;
        let mut raven = unit(5, 56, 31.5, 18.0); // dist 8.0 <= 11.0
        raven.progress = 1.0;
        for u in [&actor, &ally_l, &ally_r, &bunker, &raven] {
            world.allies.insert(u.tag, u.clone());
        }

        // Enemies: nearest enemy Stalker on low-ground creep at (31.5, 38.0, elev=143 -> delta=+0.50),
        // cloaked Dark Templar at (31.5, 34.0, cloak=2, on creep), enemy Spine Crawler at (31.5, 35.5, dist=9.5 <= 10.0),
        // plus two enemies flanking actor within 10t at (26.5, 26.0) and (36.5, 26.0) -> high surround!
        let e_low = unit(10, 74, 31.5, 38.0);
        let mut e_dt = unit(11, 76, 31.5, 34.0);
        e_dt.cloak = 2;
        let mut e_spine = unit(12, 98, 31.5, 35.5);
        e_spine.progress = 1.0;
        let e_flank_l = unit(13, 105, 26.5, 26.0);
        let e_flank_r = unit(14, 105, 36.5, 26.0);

        let local_allies = vec![&ally_l, &ally_r, &bunker, &raven];
        let local_enemies = vec![&e_flank_l, &e_flank_r, &e_dt, &e_spine, &e_low];

        let fi = build_features(
            &bundle,
            &world,
            &map,
            &actor,
            0, // Terran
            1, // Protoss -> TvP
            (0.0, 1.0),
            &local_enemies,
            &local_enemies,
            &local_allies,
            &[(10.0, 10.0)],
            Some((51.5, 26.0)), // dist = 20.0 -> enemy_base_dist_norm = 0.5
            None,
            None,
            &[],
        );

        // actor[41] high_ground_adv vs nearest (e_flank_l at y=26, elev=159 -> 0.0)
        assert!((fi.actor_feats[41] - 0.0).abs() < 1e-4);
        // v5[0] actor_on_creep = 0 (y=26 < 32), v5[1] nearest_on_creep = 0 (y=26 < 32)
        assert_eq!(fi.actor_feats_v5[0], 0.0);
        assert_eq!(fi.actor_feats_v5[1], 0.0);
        // v5[2] openness at (31.5, 26.0) < 1.0 because cliff band at y=30..36 cuts into r=5 stencil
        assert!(fi.actor_feats_v5[2] > 0.3 && fi.actor_feats_v5[2] < 0.95);
        // v5[3] on_ramp = 0 on flat high ground (y=26)
        assert_eq!(fi.actor_feats_v5[3], 0.0);
        // v5[4] ally_concave_arc_norm > 0.20 (wide arc of 3 allies around enemy centroid)
        assert!(fi.actor_feats_v5[4] > 0.20);
        // v5[5] enemy_surround_arc_norm > 0.50 (enemies on opposite sides of actor!)
        assert!(fi.actor_feats_v5[5] > 0.50);
        // v5[6] enemy_base_dist_norm = 20 / 40 = 0.50
        assert!((fi.actor_feats_v5[6] - 0.50).abs() < 1e-4);
        // v5[7..10]: own static def=1, enemy static def=1, cloak near=1, detector cover=1
        assert_eq!(fi.actor_feats_v5[7], 1.0);
        assert_eq!(fi.actor_feats_v5[8], 1.0);
        assert_eq!(fi.actor_feats_v5[9], 1.0);
        assert_eq!(fi.actor_feats_v5[10], 1.0);

        // Per-enemy v5[18..19]: slot 2 = e_dt (cloak=1), slot 4 = e_low (elev_delta=+0.50, cloak=0)
        assert_eq!(fi.enemy_feats_v5[2][1], 1.0);
        assert!((fi.enemy_feats_v5[4][0] - 0.50).abs() < 1e-4);
        assert_eq!(fi.enemy_feats_v5[4][1], 0.0);

        // Now verify actor ON ramp + ON creep at (31.5, 33.0) with nearest enemy on creep!
        let mut ramp_actor = unit(20, 48, 31.5, 33.0);
        ramp_actor.progress = 1.0;
        let fi_ramp = build_features(
            &bundle,
            &world,
            &map,
            &ramp_actor,
            0,
            2, // Zerg -> TvZ
            (0.0, 1.0),
            &[&e_low],
            &[&e_low],
            &[],
            &[(10.0, 10.0)],
            None,
            None,
            None,
            &[],
        );
        assert_eq!(fi_ramp.actor_feats_v5[0], 1.0); // actor_on_creep
        assert_eq!(fi_ramp.actor_feats_v5[1], 1.0); // nearest_on_creep
        assert_eq!(fi_ramp.actor_feats_v5[3], 1.0); // on_ramp_flag
        assert!(fi_ramp.actor_feats_v5[2] < 0.65); // tight 3-tile ramp choke openness
        assert_eq!(fi_ramp.actor_feats_v5[6], 1.0); // unknown enemy_base_pos -> 1.0
    }

    #[test]
    fn w30_immobile_lurker_trims_outer_range_margin_to_prevent_23_209_rejects() {
        let mut lurker = unit(1, 503, 50.0, 129.0);
        lurker.radius = 0.75;
        lurker.is_burrowed = true;
        let lurker_kind = crate::world::UnitType {
            ground_range: 8.0,
            movement_speed: 0.0,
            ..Default::default()
        };
        let mut edge_queen = unit(2, 126, 50.0 + 9.55, 129.0);
        edge_queen.radius = 0.875;
        let mut safe_queen = unit(3, 126, 50.0 + 9.00, 129.0);
        safe_queen.radius = 0.875;

        // Edge shot at 9.55t (<= 9.625 in_reach) triggered ActionResult(209) TargetIsOutOfRange
        // when Queen stepped away -> must be filtered out and left to SC2 auto-fire.
        assert!(in_reach(&lurker, &lurker_kind, &edge_queen));
        assert!(!immobile_attack_in_range(
            &lurker,
            &lurker_kind,
            &edge_queen
        ));
        assert!(immobile_attack_in_range(&lurker, &lurker_kind, &safe_queen));

        // Mobile units are completely unaffected.
        let mut roach = unit(4, 110, 50.0, 129.0);
        roach.radius = 0.625;
        let roach_kind = crate::world::UnitType {
            ground_range: 4.0,
            movement_speed: 3.15,
            ..Default::default()
        };
        let mut edge_target = unit(5, 126, 50.0 + 5.45, 129.0);
        edge_target.radius = 0.875;
        assert!(immobile_attack_in_range(&roach, &roach_kind, &edge_target));
    }

    #[test]
    fn w31_known_enemy_race_prevents_defaulting_matchup_to_terran() {
        let mut data = UnitData::default();
        // Neutral / unmapped enemy unit with race == 0 (unknown).
        data.units.insert(
            999,
            crate::world::UnitType {
                race: 0,
                ..Default::default()
            },
        );
        let unknown_enemy = unit(1, 999, 30.0, 30.0);
        // Without known_enemy_race, unknown unit defaults to 0 (Terran).
        assert_eq!(resolve_enemy_race_idx(None, &data, &[&unknown_enemy]), 0);
        // With known_enemy_race = Some(2) (Zerg) or Some(1) (Protoss), ProCombat uses exact
        // opponent race instead of silently defaulting actor_feats[0..9] to Terran (#787).
        let mut st = ProPolicyState::default();
        st.set_known_enemy_race(Some(2));
        assert_eq!(
            resolve_enemy_race_idx(st.known_enemy_race, &data, &[&unknown_enemy]),
            2
        );
        st.set_known_enemy_race(Some(1));
        assert_eq!(
            resolve_enemy_race_idx(st.known_enemy_race, &data, &[&unknown_enemy]),
            1
        );
        // Out-of-range race values are ignored safely.
        st.set_known_enemy_race(Some(9));
        assert_eq!(st.known_enemy_race, None);
    }
}
