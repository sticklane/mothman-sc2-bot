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
pub const ENGAGEMENT_RADIUS: f32 = 16.0;
pub const WORKER_THREAT_RADIUS: f32 = 10.0;
pub const ALLY_LINK_RADIUS: f32 = 6.0;
pub const FRONT_GROUP_BASE: u32 = 100;
const GATHER_ABILITY: u32 = 3666;

pub const K_ENEMIES: usize = 8;
pub const K_ALLIES: usize = 8;
pub const NUM_ACTIONS: usize = 14;
pub const NUM_ABILITIES: usize = 28;
pub const NUM_WORKER_ACTIONS: usize = 5;
pub const PREV_HISTORY_LEN: usize = 3;
pub const ACTOR_FEAT_DIM: usize = 42;
pub const ENEMY_FEAT_DIM: usize = 16;
pub const ALLY_FEAT_DIM: usize = 9;
pub const WORKER_FEAT_DIM: usize = 18;
pub const UNIT_EMB_DIM: usize = 16;
pub const PREV_EMB_DIM: usize = 8;
pub const ENEMY_HIDDEN_DIM: usize = 48;
pub const ALLY_HIDDEN_DIM: usize = 32;
pub const BACKBONE_DIM: usize = 192;
pub const HEAD_HIDDEN_DIM: usize = 128;
pub const WORKER_HIDDEN_DIM: usize = 48;
pub const LN_EPS: f32 = 1e-5;

const STOP_ABILITY: u32 = 4;
const HOLD_ABILITY: u32 = 18;
const HOLD_HOLD_ABILITY: u32 = 3793;
const ADEPT_SHADE_KIND: u32 = 801;
const BLINK_ABILITY: u32 = 3687;
const BLINK_COOLDOWN_LOOPS: u32 = 160;
const BLINK_RESCUE_STRIDE: f64 = 3.5;
const BLINK_POST_REENGAGE_LOOPS: u32 = 20;
const STIM_MARAUDER_ABILITY: u32 = 253;
const STIM_MARINE_ABILITY: u32 = 380;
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
        visible_enemies
            .iter()
            .copied()
            .filter(|e| {
                if worker(e) {
                    // Ignore 1-2 lone scouting workers; trigger on worker rushes or enemy mineral lines (>= 3).
                    let nearby_workers = enemy_workers
                        .iter()
                        .filter(|w| distance_sq(xy(e), xy(w)) <= 144.0)
                        .count();
                    nearby_workers >= 3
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
        // Under ProHybrid, pure utility detectors/transports (Observer 82, Overseer 129,
        // Overlord Transport 893) never seed a solo front without armed allies.
        if hybrid_guards && matches!(unit.kind, 82 | 129 | 893) {
            continue;
        }
        // Under ProHybrid, Queens (126) only join a front when a real combat threat is within
        // 10t of the Queen or threatening her home base within 14t (never pulled off-creep).
        if hybrid_guards && unit.kind == 126 {
            let up = xy(unit);
            let close_threat = enemies.iter().any(|e| distance_sq(up, xy(e)) <= 100.0);
            let base_threat = friendly_halls.iter().any(|&hp| {
                distance_sq(up, hp) <= 196.0
                    && enemies.iter().any(|e| distance_sq(hp, xy(e)) <= 196.0)
            });
            queen_allowed[idx] = close_threat || base_threat;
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
            && !matches!(unit.kind, 24 | 1910)
    })
}

fn is_hybrid_combat_seed_enemy(enemy: &Unit, data: &UnitData) -> bool {
    // Exclude passive utility/scouts (Changelings 12-17, Observer 82, Creep Tumor 87/137/139,
    // Egg 103, Overlord 106, Larva 151, Cocoon/utility 892/1911).
    if matches!(
        enemy.kind,
        12 | 13 | 14 | 15 | 16 | 17 | 82 | 87 | 103 | 106 | 137 | 139 | 151 | 892 | 1911
    ) {
        return false;
    }
    !is_unarmed_structure(enemy, data)
}

fn is_queen_busy_with_macro(unit: &Unit) -> bool {
    unit.kind == 126
        && unit
            .orders
            .first()
            .is_some_and(|o| matches!(o.ability, 169 | 251 | 1733))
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
                    && matches!(
                        u.kind,
                        9 | 32
                            | 33
                            | 48
                            | 49
                            | 50
                            | 51
                            | 54
                            | 55
                            | 56
                            | 57
                            | 74
                            | 75
                            | 76
                            | 77
                            | 78
                            | 80
                            | 81
                            | 105
                            | 107
                            | 110
                            | 111
                            | 115
                            | 117
                            | 118
                            | 119
                            | 126
                            | 127
                            | 311
                            | 495
                            | 498
                            | 499
                            | 500
                            | 502
                            | 503
                            | 688
                            | 689
                            | 690
                            | 692
                            | 694
                            | 734
                            | 893
                    )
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
    let offsets = [0, 1, -1, 2, -2, 3, -3];
    for scale in [1.0, 0.6] {
        let len = (stride * scale).max(0.5);
        for offset in offsets {
            let dest = step(start, angle + f64::from(offset) * FRAC_PI_8, len);
            if map.walkable(start, dest)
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

/// Deterministically batch compatible per-unit decisions into squad-level commands
/// to match pro box/control-group EPM and APM cadence.
pub fn batch_proposals(
    world: &World,
    map: &MapInfo,
    mut decisions: Vec<UnitDecision>,
) -> Vec<super::Proposal> {
    decisions.sort_unstable_by_key(|d| d.tag);
    let mut exact = BTreeMap::<(u8, u32, u64), (Intent, Target, Vec<u64>)>::new();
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
        match d.target {
            Target::None => {
                exact
                    .entry((intent_key, d.ability, 0))
                    .or_insert_with(|| (d.intent, Target::None, Vec::new()))
                    .2
                    .push(d.tag);
            }
            Target::Unit(target_tag) => {
                exact
                    .entry((intent_key, d.ability, target_tag))
                    .or_insert_with(|| (d.intent, Target::Unit(target_tag), Vec::new()))
                    .2
                    .push(d.tag);
            }
            Target::Point { x, y } => {
                let p = (f64::from(x), f64::from(y));
                let unit_pos = world.allies.get(&d.tag).map_or(p, xy);
                let mixed_army_ok = matches!(d.ability, ATTACK | MOVE);
                let compatible = point_groups.iter_mut().find(|bucket| {
                    if bucket.intent_key != intent_key || bucket.ability != d.ability {
                        return false;
                    }
                    if !mixed_army_ok && bucket.kind != d.kind {
                        return false;
                    }
                    let units_near = distance_sq(bucket.unit_anchor, unit_pos) <= unit_radius_sq;
                    let points_near = distance_sq(bucket.anchor, p) <= point_tol_sq;
                    let dir_aligned = match (bucket.dir, d.move_dir) {
                        (Some((bx, by)), Some((dx, dy))) => {
                            bx * dx + by * dy >= BATCH_COS_THRESHOLD
                        }
                        (None, None) => points_near,
                        _ => false,
                    };
                    if mixed_army_ok {
                        units_near && dir_aligned
                    } else {
                        units_near && points_near && dir_aligned
                    }
                });
                if let Some(bucket) = compatible {
                    bucket.tags.push(d.tag);
                    bucket.sum_x += p.0;
                    bucket.sum_y += p.1;
                } else {
                    point_groups.push(PointBucket {
                        intent_key,
                        intent: d.intent,
                        ability: d.ability,
                        kind: d.kind,
                        unit_anchor: unit_pos,
                        anchor: p,
                        sum_x: p.0,
                        sum_y: p.1,
                        dir: d.move_dir,
                        tags: vec![d.tag],
                    });
                }
            }
        }
    }

    let mut proposals = Vec::new();
    for ((_, ability, _), (intent, target, mut tags)) in exact {
        tags.sort_unstable();
        let order = match target {
            Target::None => Order {
                ability,
                target: 0,
                point: None,
            },
            Target::Unit(target) => Order {
                ability,
                target,
                point: None,
            },
            Target::Point { x, y } => Order {
                ability,
                target: 0,
                point: Some((x, y)),
            },
        };
        proposals.push(super::Proposal {
            tags,
            order,
            intent,
        });
    }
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
            order: Order {
                ability: bucket.ability,
                target: 0,
                point: Some((point.0 as f32, point.1 as f32)),
            },
            intent: bucket.intent,
        });
    }
    proposals
}

struct PointBucket {
    intent_key: u8,
    intent: Intent,
    ability: u32,
    kind: u32,
    unit_anchor: Point,
    anchor: Point,
    sum_x: f64,
    sum_y: f64,
    dir: Option<(f64, f64)>,
    tags: Vec<u64>,
}

fn throttle_front_proposals(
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
    routine.sort_by(|a, b| {
        b.tags
            .len()
            .cmp(&a.tags.len())
            .then_with(|| a.tags.first().cmp(&b.tags.first()))
            .then_with(|| a.order.ability.cmp(&b.order.ability))
    });
    routine.truncate(max_routine);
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
struct ModelWeights {
    unit_emb: Vec<Vec<f32>>,
    prev_emb: Vec<Vec<f32>>,
    enemy_fc1: LinearLayer,
    enemy_fc2: LinearLayer,
    ally_fc1: LinearLayer,
    fc0: LinearLayer,
    ln0: LayerNormParams,
    fc1: LinearLayer,
    ln1: LayerNormParams,
    fc2: LinearLayer,
    action_heads: [LinearLayer; 3],
    move_heads: [LinearLayer; 3],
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
pub struct ProCombatBundle {
    pub schema: u32,
    pub name: String,
    #[serde(default = "default_ln_eps")]
    pub ln_eps: f32,
    pub unit_ids: Vec<u32>,
    pub unit_props: Vec<[f32; 8]>,
    pub abilities: Vec<AbilityMeta>,
    #[serde(default)]
    pub calibration: BTreeMap<String, RaceCalibration>,
    weights: ModelWeights,
    #[serde(default)]
    worker_policy: Option<WorkerPolicyWeights>,
}

fn default_ln_eps() -> f32 {
    LN_EPS
}

#[derive(Clone, Debug)]
pub struct ForwardInput {
    pub race_idx: usize,
    pub actor_kind_idx: usize,
    pub prev_orders: [usize; PREV_HISTORY_LEN],
    pub actor_feats: [f32; ACTOR_FEAT_DIM],
    pub enemy_kind_idx: [usize; K_ENEMIES],
    pub enemy_mask: [f32; K_ENEMIES],
    pub enemy_feats: [[f32; ENEMY_FEAT_DIM]; K_ENEMIES],
    pub ally_kind_idx: [usize; K_ALLIES],
    pub ally_mask: [f32; K_ALLIES],
    pub ally_feats: [[f32; ALLY_FEAT_DIM]; K_ALLIES],
}

#[derive(Clone, Debug)]
pub struct ForwardOutput {
    pub action_logits: [f32; NUM_ACTIONS],
    pub move_params: [f32; 3],
    pub target_logits: [f32; K_ENEMIES],
    pub ability_logits: [f32; NUM_ABILITIES],
}

impl ProCombatBundle {
    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let bundle: Self = serde_json::from_str(raw)
            .map_err(|e| format!("failed to parse pro-combat-v2 JSON: {e}"))?;
        bundle.validate()?;
        Ok(bundle)
    }

    fn validate(&self) -> Result<(), String> {
        if self.schema != SCHEMA_VERSION || self.name != SCHEMA_NAME {
            return Err(format!(
                "unexpected schema {}/{} (expected {SCHEMA_VERSION}/{SCHEMA_NAME})",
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
        if self.weights.enemy_fc1.w.len() != ENEMY_HIDDEN_DIM
            || self.weights.enemy_fc2.w.len() != ENEMY_HIDDEN_DIM
            || self.weights.ally_fc1.w.len() != ALLY_HIDDEN_DIM
            || self.weights.fc0.w.len() != BACKBONE_DIM
            || self.weights.fc1.w.len() != BACKBONE_DIM
            || self.weights.fc2.w.len() != HEAD_HIDDEN_DIM
        {
            return Err("pro-combat-v2 hidden dimension mismatch".into());
        }
        for head in &self.weights.action_heads {
            if head.w.len() != NUM_ACTIONS {
                return Err("action head output dimension mismatch".into());
            }
        }
        for head in &self.weights.move_heads {
            if head.w.len() != 3 {
                return Err("move head output dimension mismatch".into());
            }
        }
        if self.weights.ability_head.w.len() != NUM_ABILITIES {
            return Err("ability head output dimension mismatch".into());
        }
        Ok(())
    }

    pub fn unit_idx(&self, unit_id: u32) -> usize {
        self.unit_ids.binary_search(&unit_id).unwrap_or(0)
    }

    pub fn unit_prop(&self, unit_id: u32) -> [f32; 8] {
        let idx = self.unit_idx(unit_id);
        self.unit_props[idx]
    }

    /// Exact pure-Rust forward pass matching `pro_combat_schema.py::reference_forward`.
    pub fn forward(&self, input: &ForwardInput, apply_calibration: bool) -> ForwardOutput {
        let w = &self.weights;
        let eps = self.ln_eps;

        // 1. Enemy entity encoder: (K_ENEMIES, 16 + 16) -> 48 -> 48 * mask
        let mut e2 = [[0.0_f32; ENEMY_HIDDEN_DIM]; K_ENEMIES];
        let mut e_sum = [0.0_f32; ENEMY_HIDDEN_DIM];
        let mut e_max = [f32::NEG_INFINITY; ENEMY_HIDDEN_DIM];
        let mut e_count = 0.0_f32;
        let mut e_in = [0.0_f32; UNIT_EMB_DIM + ENEMY_FEAT_DIM];
        let mut e1 = [0.0_f32; ENEMY_HIDDEN_DIM];

        for (k, e2_slot) in e2.iter_mut().enumerate() {
            let idx = input.enemy_kind_idx[k].min(w.unit_emb.len() - 1);
            e_in[..UNIT_EMB_DIM].copy_from_slice(&w.unit_emb[idx]);
            e_in[UNIT_EMB_DIM..].copy_from_slice(&input.enemy_feats[k]);
            w.enemy_fc1.apply_into(&e_in, &mut e1);
            for v in &mut e1 {
                *v = v.max(0.0);
            }
            w.enemy_fc2.apply_into(&e1, e2_slot);
            let m = input.enemy_mask[k];
            for j in 0..ENEMY_HIDDEN_DIM {
                let val = e2_slot[j].max(0.0) * m;
                e2_slot[j] = val;
                e_sum[j] += val;
                if m > 0.5 && val > e_max[j] {
                    e_max[j] = val;
                }
            }
            e_count += m;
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

        // 3. Backbone fusion (242 -> 192 -> ResBlock(192) -> 128)
        let mut fused = Vec::with_capacity(
            UNIT_EMB_DIM
                + PREV_HISTORY_LEN * PREV_EMB_DIM
                + ACTOR_FEAT_DIM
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
        fused.extend_from_slice(&e_max);
        fused.extend_from_slice(&e_mean);
        fused.extend_from_slice(&a_max);
        fused.extend_from_slice(&a_mean);

        let mut h0 = w.fc0.apply(&fused);
        w.ln0.apply_in_place(&mut h0, eps);
        for v in &mut h0 {
            *v = v.max(0.0);
        }

        let mut h1 = w.fc1.apply(&h0);
        for (dst, &src) in h1.iter_mut().zip(&h0) {
            *dst += src;
        }
        w.ln1.apply_in_place(&mut h1, eps);
        for v in &mut h1 {
            *v = v.max(0.0);
        }

        let mut h2 = w.fc2.apply(&h1);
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
        w.move_heads[race].apply_into(&h2, &mut move_params);

        let mut q = [0.0_f32; ENEMY_HIDDEN_DIM];
        w.target_q.apply_into(&h2, &mut q);
        let scale = 1.0 / (ENEMY_HIDDEN_DIM as f32).sqrt();
        let mut target_logits = [-1e9_f32; K_ENEMIES];
        let mut k_vec = [0.0_f32; ENEMY_HIDDEN_DIM];
        let mut b_vec = [0.0_f32; 1];
        for (k, tgt_slot) in target_logits.iter_mut().enumerate() {
            if input.enemy_mask[k] > 0.5 {
                w.target_k.apply_into(&e2[k], &mut k_vec);
                w.target_b.apply_into(&e2[k], &mut b_vec);
                let dot = k_vec
                    .iter()
                    .zip(&q)
                    .fold(0.0_f32, |acc, (&a, &b)| acc + a * b);
                *tgt_slot = dot * scale + b_vec[0];
            }
        }

        let mut ability_logits = [0.0_f32; NUM_ABILITIES];
        w.ability_head.apply_into(&h2, &mut ability_logits);

        ForwardOutput {
            action_logits,
            move_params,
            target_logits,
            ability_logits,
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
    last_worker_tick: Option<u32>,
    last_worker_cls: Option<usize>,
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

#[derive(Default)]
pub struct ProPolicyState {
    config: ProPolicyConfig,
    model: Option<Arc<ProCombatBundle>>,
    logger: Option<Mutex<BufWriter<File>>>,
    tracks: HashMap<u64, UnitTrack>,
}

impl ProPolicyState {
    pub fn is_active(&self) -> bool {
        self.config.policy.is_active()
    }

    pub fn config(&self) -> &ProPolicyConfig {
        &self.config
    }

    pub fn has_model(&self) -> bool {
        self.model.is_some()
    }

    pub fn has_worker_policy(&self) -> bool {
        self.model
            .as_ref()
            .is_some_and(|m| m.worker_policy.is_some())
    }

    pub fn configure(&mut self, config: ProPolicyConfig) -> Result<(), String> {
        let model = if config.policy.is_active() {
            if let Some(path) = &config.weights_path {
                let raw = std::fs::read_to_string(path).map_err(|e| {
                    format!("failed to read pro policy weights {}: {e}", path.display())
                })?;
                Some(Arc::new(ProCombatBundle::from_json_str(&raw)?))
            } else {
                load_embedded_bundle()?
            }
        } else {
            None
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
        self.config = config;
        self.model = model;
        self.logger = logger;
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
        self.tracks
            .retain(|tag, _| world.allies.contains_key(tag) && !world.dead_units.contains(tag));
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
        let is_blink = matches!(ability, BLINK_ABILITY | 1442 | 3700);
        let is_stim = matches!(ability, super::stim::ACTIVATE | 253 | 380);
        let is_spell = is_combat_spell_ability(ability);
        let worker_cls = classify_accepted_worker_cls(ability, target);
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
            if worker_cls.is_some() {
                entry.last_worker_tick = Some(tick);
            }
            entry.last_worker_cls = worker_cls;
        }
    }

    /// Execute the companion pro-imitation worker-defense MLP on threatened workers.
    pub(super) fn plan_workers(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        hazards: &[Hazard],
    ) -> Vec<super::Proposal> {
        let Some(bundle) = &self.model else {
            return Vec::new();
        };
        if bundle.worker_policy.is_none() {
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
        if visible_enemies.is_empty() {
            return Vec::new();
        }
        visible_enemies.sort_unstable_by_key(|e| e.tag);

        let home_halls: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world))
            .map(|h| (h.x, h.y))
            .collect();

        let mut workers: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| worker(u) && !u.lifted() && !world.dead_units.contains(&u.tag))
            .collect();
        workers.sort_unstable_by_key(|w| w.tag);
        if workers.is_empty() {
            return Vec::new();
        }

        let r2 = f64::from(WORKER_THREAT_RADIUS).powi(2);
        let r12_sq = 144.0_f64;
        let mut decisions = Vec::new();
        for w in workers {
            let wp = xy(w);
            let mut near_e: Vec<&Unit> = visible_enemies
                .iter()
                .copied()
                .filter(|e| distance_sq(wp, xy(e)) <= r2)
                .collect();
            if near_e.is_empty() {
                continue;
            }
            near_e.sort_by(|a, b| super::by_distance(wp, a, b));
            let nearest = near_e[0];
            let nd = distance_sq(wp, xy(nearest)).sqrt() as f32;
            let (ux, uy) = local_frame(wp, xy(nearest));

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
                    if ap[5] > 0.5 || worker(ally) {
                        ally_w += 1;
                    } else if ap[7] <= 0.5 {
                        ally_a += 1;
                    }
                }
            }

            let mut home_dist_norm = 1.0_f32;
            let mut home_along = 0.0_f32;
            let mut home_across = 0.0_f32;
            if let Some(&(hx, hy)) = home_halls.iter().min_by(|a, b| {
                let da = (f64::from(a.0) - wp.0).powi(2) + (f64::from(a.1) - wp.1).powi(2);
                let db = (f64::from(b.0) - wp.0).powi(2) + (f64::from(b.1) - wp.1).powi(2);
                da.total_cmp(&db)
            }) {
                let hd = (f64::from(hx) - wp.0).hypot(f64::from(hy) - wp.1) as f32;
                home_dist_norm = (hd / 16.0).min(1.0);
                if hd > 1e-5 {
                    let (hl, hc) = project_local((f64::from(hx), f64::from(hy)), wp, ux, uy);
                    home_along = hl / hd;
                    home_across = hc / hd;
                }
            }

            let race_idx = match w.kind {
                45 => 0,
                84 => 1,
                _ => 2,
            };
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
            vec[11] = home_dist_norm;
            vec[12] = home_along;
            vec[13] = home_across;
            if let Some(prev_cls) = self.tracks.get(&w.tag).and_then(|t| t.last_worker_cls) {
                match prev_cls {
                    0 => vec[14] = 1.0,
                    1 => vec[15] = 1.0,
                    2 | 3 => vec[16] = 1.0,
                    4 => vec[17] = 1.0,
                    _ => {}
                }
            }

            let enemy_idx = bundle.unit_idx(nearest.kind);
            let Some(logits) = bundle.worker_forward(enemy_idx, &vec) else {
                continue;
            };
            let worker_cadence = Cadence::for_temperature(self.config.temperature);
            let cls = deterministic_sample(
                &logits,
                self.config.temperature,
                self.config.seed,
                world.tick / worker_cadence.epoch_loops,
                w.tag,
            );
            let worker_cd_blocks = !w.orders.is_empty()
                && self
                    .tracks
                    .get(&w.tag)
                    .and_then(|t| t.last_worker_tick)
                    .is_some_and(|lt| world.tick.saturating_sub(lt) < WORKER_ORDER_COOLDOWN_LOOPS);
            let before_len = decisions.len();
            if !worker_cd_blocks {
                match cls {
                    0 => {} // ContinueMine
                    1 => {
                        // MineralWalkEscape
                        if let Some(patch) =
                            super::mineral_escape::escape_patch(world, data, w, nearest)
                            && !w.orders.first().is_some_and(|o| o.target == patch)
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

    /// Execute the pro-imitation (or hybrid) policy for one active combat front.
    /// Zero legacy micro gates (`focus()`, `spacing::kite`, `READY_COOLDOWN=5.5`) apply here.
    pub(super) fn plan_front(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        tags: &[u64],
        hazards: &[Hazard],
        hybrid: bool,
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
        if visible_enemies.is_empty() {
            return Vec::new();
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
        let enemy_race_idx = detect_enemy_race_idx(data, &visible_enemies);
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

        let mut decisions = Vec::new();
        let mut seen = BTreeSet::new();

        // Squad-wide Stim (ProHybrid): when any Bio unit on this front qualifies for Stim,
        // stim all eligible unbuffed Marines/Marauders within STIM_SQUAD_RADIUS together in
        // one batched command, gated by a per-front Stim cooldown.
        if hybrid && world.upgrades.contains(&15) {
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

        for tag in sorted_tags {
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
                || kind.structure
                || is_morphing(unit)
            {
                continue;
            }

            // Preserve in-flight or channeling combat casts (Snipe, EMP, Storm, Bile, etc.)
            // unless the caster is standing inside an AoE hazard.
            let in_hazard = !unit.flying && overlapping(unit, hazards);
            if has_active_cast_order(bundle, unit) && !in_hazard {
                continue;
            }
            // If a ground unit is already walking cleanly out of all AoE hazards, let that
            // escape complete instead of re-issuing MOVE or cancelling back into the hazard.
            if in_hazard && already_exiting_hazard(unit, hazards) {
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
            if hybrid && local_enemies.iter().any(|e| !is_unarmed_structure(e, data)) {
                local_enemies.retain(|e| !is_unarmed_structure(e, data));
            }
            local_enemies.sort_by(|a, b| super::by_distance(xy(unit), a, b));
            let nearest_enemy = local_enemies[0];
            let (ux, uy) = local_frame(xy(unit), xy(nearest_enemy));

            // Hybrid-only safety overlay: imminent Baneling splash defense.
            if hybrid
                && !is_zero_weapon_caster(unit, kind)
                && !unit.flying
                && let Some(bane) = local_enemies.iter().copied().find(|e| {
                    e.kind == 9
                        && in_reach(unit, kind, e)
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
                &local_allies,
                &home_halls,
                enemy_base_pos,
                track,
            );
            let output = bundle.forward(&input, true);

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
                let has_target_in_reach = !zero_weapon
                    && local_enemies
                        .iter()
                        .take(K_ENEMIES)
                        .any(|e| targetable(e) && in_reach(unit, kind, e));
                if !has_target_in_reach {
                    action_logits[3] = -1e9;
                }
            }

            let has_legal_cast = best_self.is_some() || best_point.is_some() || best_unit.is_some();
            let cadence = Cadence::for_temperature(self.config.temperature);
            let sample_key = correlated_sample_key(front_id, unit, kind, has_legal_cast);
            let sample_epoch = world.tick / cadence.epoch_loops;
            let raw_chosen = deterministic_sample(
                &action_logits,
                self.config.temperature,
                self.config.seed,
                sample_epoch,
                sample_key,
            );
            let nearest_dist = distance_sq(xy(unit), xy(nearest_enemy)).sqrt() as f32;
            let max_vitals = (unit.health_max + unit.shield_max).max(1.0);
            let hp_frac = ((unit.health + unit.shield) / max_vitals).clamp(0.0, 1.0);
            let current_target_dead = current_direct_target_dead(world, unit);

            // Surgical ProHybrid-only live-state overlays grounded in dev27 forensics:
            // (1) exposed critical Stalker defensive Blink rescue (short 3.5t back-row stride,
            //     never blinking into friendly miners, 160-loop CD),
            // (2) home/mineral-line defense commitment + post-Blink re-engagement,
            // (3) suicide forward-Blink suppression,
            // (4) weapon-ready shot protection & healthy short-range commitment,
            // (5) wounded enemy focus-finish inside weapon reach (cadence gated).
            let mut chosen = raw_chosen;
            let mut maybe_decision: Option<UnitDecision> = None;
            let mut hybrid_ability_idx: i8 = -1;
            if hybrid && !immobile {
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

                // (1) Exposed critical Stalker defensive Blink rescue:
                // require enemy in reach (<= 6.5t) or AoE hazard, critical HP (<= 0.35) or heavy
                // active damage (>= 15), do not cancel ready shots unless critical/in-hazard,
                // never blink into friendly mineral line, and enforce 160-loop per-unit CD.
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
                if unit.kind == 74
                    && world.upgrades.contains(&87)
                    && blink_ready_cd
                    && exposed
                    && unit.shield <= 15.0
                    && unit.health < unit.health_max
                    && (recent_dmg >= 15.0 || hp_frac <= 0.35)
                    && (unit.cooldown > 4.0 || hp_frac <= 0.30 || in_hazard)
                    && let Some(blink_meta) =
                        best_point.filter(|a| a.base75689_api_id == BLINK_ABILITY)
                {
                    let away = direction(xy(nearest_enemy), xy(unit));
                    if let Some((bx, by)) = resolve_move_destination(
                        world,
                        data,
                        map,
                        unit,
                        away,
                        BLINK_RESCUE_STRIDE,
                        hazards,
                    ) && !point_in_hazards((bx, by), unit.radius, hazards)
                        && !(defending_mineral_line
                            && local_allies
                                .iter()
                                .any(|a| worker(a) && distance_sq((bx, by), xy(a)) <= 36.0))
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
                }

                // (2) Prevent ProHybrid suicide forward Blink into melee or larger enemy armies.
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
                    let lands_near_melee = local_enemies.iter().any(|e| {
                        distance_sq(dest, xy(e)) <= 25.0
                            && data.units.get(&e.kind).is_some_and(|ek| {
                                !ek.structure && ek.ground_range > 0.0 && ek.ground_range <= 2.0
                            })
                    });
                    let enemy_combat = local_enemies.iter().filter(|e| !worker(e)).count();
                    let ally_combat = 1 + local_allies.iter().filter(|a| !worker(a)).count();
                    if is_forward && (lands_near_melee || enemy_combat >= ally_combat) {
                        chosen = 1;
                    }
                }

                if maybe_decision.is_none() && !zero_weapon && !in_hazard {
                    let any_in_reach = local_enemies
                        .iter()
                        .any(|e| targetable(e) && in_reach(unit, kind, e));
                    let max_reach = kind.ground_range.max(kind.air_range);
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
                    // (4a) Weapon-ready shot protection: healthy armed unit in reach at cd == 0
                    // should take its shot first, then kite during weapon reload.
                    if unit.cooldown <= 0.5
                        && hp_frac >= 0.45
                        && any_in_reach
                        && matches!(chosen, 4..=8)
                    {
                        chosen = 1;
                    }
                    // (4b) Healthy short-range & melee commitment: close into weapon range rather
                    // than running out of range at full HP before ever firing.
                    if unit.cooldown <= 0.5
                        && hp_frac >= 0.65
                        && max_reach > 0.0
                        && max_reach <= 4.5
                        && nearest_dist <= 10.0
                        && matches!(chosen, 5..=8)
                    {
                        chosen = 1;
                    }
                    if !unit.flying
                        && kind.ground_range > 0.0
                        && kind.ground_range <= 1.5
                        && hp_frac >= 0.50
                        && nearest_dist <= 8.0
                        && matches!(chosen, 5 | 7 | 8)
                    {
                        chosen = 1;
                    }
                    // (5) Wounded focus-finish: when firing a ready shot with a <=60% HP enemy in
                    // reach (or a raider threatening nearby workers), focus-fire the lowest-HP
                    // reachable target while respecting routine cadence.
                    if unit.cooldown <= 0.5
                        && matches!(chosen, 1 | 2)
                        && let Some(focus_target) = worker_raider
                            .filter(|e| in_reach(unit, kind, e))
                            .or_else(|| {
                                local_enemies
                                    .iter()
                                    .copied()
                                    .filter(|e| {
                                        targetable(e) && in_reach(unit, kind, e) && {
                                            let emax = (e.health_max + e.shield_max).max(1.0);
                                            (e.health + e.shield) / emax <= 0.60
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
                    &local_allies,
                    home_pos,
                    hazards,
                    best_self,
                    best_point,
                    best_unit,
                    track,
                    distant_route,
                    current_target_dead,
                    cadence,
                );
            }
            if maybe_decision.is_none()
                && hybrid
                && !zero_weapon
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
                for (k, &e) in local_enemies.iter().take(K_ENEMIES).enumerate() {
                    enemy_tags[k] = e.tag;
                }
                let mut ally_idx = [0u16; K_ALLIES];
                for (k, &idx) in input.ally_kind_idx.iter().enumerate() {
                    ally_idx[k] = idx as u16;
                }
                let (target_slot, target_unit_tag) = match maybe_decision.as_ref().map(|d| d.target)
                {
                    Some(Target::Unit(tgt)) => {
                        let slot = local_enemies
                            .iter()
                            .take(K_ENEMIES)
                            .position(|e| e.tag == tgt)
                            .map_or(-1_i8, |i| i as i8);
                        (slot, tgt)
                    }
                    _ => (-1_i8, 0_u64),
                };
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
                    actor_feats: &input.actor_feats,
                    enemy_idx,
                    enemy_mask: input.enemy_mask,
                    enemy_feats: &input.enemy_feats,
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
                decisions.push(dec);
            }
        }

        self.flush_logger();
        let cadence = Cadence::for_temperature(self.config.temperature);
        throttle_front_proposals(
            batch_proposals(world, map, decisions),
            cadence.max_routine_per_front,
        )
    }
}

#[cfg(feature = "pro-sparring")]
fn load_embedded_bundle() -> Result<Option<Arc<ProCombatBundle>>, String> {
    const EMBEDDED_JSON: &str =
        include_str!(concat!(env!("OUT_DIR"), "/embedded_pro_combat_v2.json"));
    if EMBEDDED_JSON.trim().is_empty() {
        return Ok(None);
    }
    static EMBEDDED: std::sync::OnceLock<Result<Arc<ProCombatBundle>, String>> =
        std::sync::OnceLock::new();
    match EMBEDDED.get_or_init(|| ProCombatBundle::from_json_str(EMBEDDED_JSON).map(Arc::new)) {
        Ok(bundle) => Ok(Some(Arc::clone(bundle))),
        Err(err) => Err(err.clone()),
    }
}

#[cfg(not(feature = "pro-sparring"))]
fn load_embedded_bundle() -> Result<Option<Arc<ProCombatBundle>>, String> {
    Ok(None)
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

fn detect_enemy_race_idx(data: &UnitData, enemies: &[&Unit]) -> usize {
    for &e in enemies {
        if let Some(k) = data.units.get(&e.kind)
            && let Some(r) = race_idx_from_unit(k.race)
        {
            return r;
        }
    }
    0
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

/// Build exact pro-combat-v2 actor, K=8 enemy, and K=8 ally feature tensors matching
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
    local_allies: &[&Unit],
    home_halls: &[(f32, f32)],
    enemy_base_pos: Option<(f32, f32)>,
    track: Option<&UnitTrack>,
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
        } else if p[7] <= 0.5 {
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
        } else if p[7] <= 0.5 {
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
    if let Some((ebx, eby)) = enemy_base_pos {
        let ebd = (f64::from(ebx) - actor_pos.0).hypot(f64::from(eby) - actor_pos.1) as f32;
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

    // K_ENEMIES entity features (exact match to pro_combat_extract.py:345-367)
    let mut enemy_kind_idx = [0usize; K_ENEMIES];
    let mut enemy_mask = [0.0_f32; K_ENEMIES];
    let mut enemy_feats = [[0.0_f32; ENEMY_FEAT_DIM]; K_ENEMIES];
    let prior_target_tag = unit
        .orders
        .first()
        .filter(|o| matches!(o.ability, ATTACK | 3674))
        .map(|o| o.target)
        .filter(|&t| t != 0)
        .or_else(|| (unit.engaged_target_tag != 0).then_some(unit.engaged_target_tag));

    for (k, &e) in local_enemies.iter().take(K_ENEMIES).enumerate() {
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

    ForwardInput {
        race_idx,
        actor_kind_idx: bundle.unit_idx(unit.kind),
        prev_orders,
        actor_feats,
        enemy_kind_idx,
        enemy_mask,
        enemy_feats,
        ally_kind_idx,
        ally_mask,
        ally_feats,
    }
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
    // If SC2 available_abilities was queried for this unit, enforce exact engine readiness.
    if let Some(ready) = &unit.ready {
        let api = meta.base75689_api_id;
        let ok = ready.iter().any(|&id| {
            id == api
                || (api == 3687 && matches!(id, 1442 | 3700))
                || (api == 3675 && matches!(id, 253 | 380))
                || (api == 3676 && matches!(id, 382 | 392))
                || (api == 3661
                    && matches!(
                        id,
                        1360 | 1372 | 1374 | 1376 | 1380 | 1382 | 1386 | 2095 | 2108 | 2332
                    ))
                || (api == 3662
                    && matches!(id, 1362 | 1370 | 1378 | 1384 | 1388 | 2097 | 2110 | 2334))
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
    ability_logits: &[f32; NUM_ABILITIES],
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
    ability_logits: &[f32; NUM_ABILITIES],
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
            388 | 390
                | 2558
                | 2560
                | 3661
                | 3662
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
                | 2332
                | 2334
        )
    })
}

/// True if `unit` cannot accept generic ground/air `MOVE` orders (sieged, burrowed,
/// phasing, mid-morph, or zero movement speed). Used by `pro_policy` and `player.rs`
/// when `CombatPolicy` is active so immobile units never receive `NotSupported` moves.
pub fn is_immobile_unit(unit: &Unit, data: &UnitData) -> bool {
    unit.is_burrowed
        || is_morphing(unit)
        || matches!(
            unit.kind,
            32 | 136 | 500 | 503 | 734 | 912 | 115 | 117 | 119 | 690
        )
        || data
            .units
            .get(&unit.kind)
            .is_some_and(|k| k.movement_speed <= 0.0)
}

fn is_immobile_deployed(unit: &Unit, kind: &crate::world::UnitType) -> bool {
    kind.movement_speed <= 0.0
        || matches!(
            unit.kind,
            32 | 136 | 500 | 503 | 734 | 912 | 115 | 117 | 119 | 690
        )
        || (unit.is_burrowed && !matches!(unit.kind, 118 | 127))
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
            && o.target == 0
            && o.point.is_some_and(|(px, py)| {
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
                if !matches!(o.ability, ATTACK | 3674) || o.target != 0 {
                    return false;
                }
                let Some((px, py)) = o.point else {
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
                let Some((px, py)) = o.point else {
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
            .any(|o| matches!(o.ability, ATTACK | 3674) && o.target == tgt),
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

fn point_in_hazards(point: Point, unit_radius: f32, hazards: &[Hazard]) -> bool {
    hazards
        .iter()
        .any(|h| distance_sq(point, h.point) < (h.radius + f64::from(unit_radius)).powi(2))
}

fn already_exiting_hazard(unit: &Unit, hazards: &[Hazard]) -> bool {
    unit.orders.first().is_some_and(|o| {
        matches!(o.ability, MOVE | 3794)
            && o.point.is_some_and(|(px, py)| {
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
                let dist = (h.radius + f64::from(unit.radius) + 0.8).clamp(2.0, 3.5);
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
        74 | 140
            | 173
            | 249
            | 401
            | 1036
            | 1442
            | 1526
            | 1628
            | 1664
            | 2063
            | 2067
            | 2338
            | 2346
            | 2350
            | 2542
            | 2544
            | 2558
            | 2588
            | 2700
            | 2714
            | 3687
            | 3700
            | 3747
            | 3753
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
            && o.target != 0
            && world
                .enemies
                .get(&o.target)
                .is_none_or(|e| e.health <= 0.0 || world.dead_units.contains(&o.target))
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
    local_allies: &[&Unit],
    home_pos: Option<(f32, f32)>,
    hazards: &[Hazard],
    best_self: Option<&AbilityMeta>,
    best_point: Option<&AbilityMeta>,
    best_unit: Option<&AbilityMeta>,
    track: Option<&UnitTrack>,
    distant_route: bool,
    current_target_dead: bool,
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
            // cannot execute SC2 Attack(point) (returns NotSupported); move toward armed allies,
            // or retreat safely away from enemies (clear of mineral lines) when no armed allies remain.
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
                    let support_pt = (sx * inv, sy * inv);
                    let d = distance_sq(start, support_pt).sqrt().min(6.0);
                    if d < 1.5 {
                        return None;
                    }
                    (direction(start, support_pt), d)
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

            if routine_cooldown_blocks(world, unit, track, ATTACK, distant_route, cadence) {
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
                distant_route || current_target_dead,
                cadence,
            ) {
                return None;
            }
            let best_in_reach = local_enemies
                .iter()
                .take(K_ENEMIES)
                .enumerate()
                .filter(|(_, e)| targetable(e) && in_reach(unit, kind, e))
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
                local_enemies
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
            let step_len = match chosen {
                5 => stride.clamp(1.5, 4.5),
                6 => stride.clamp(5.0, 14.0),
                _ => stride.clamp(1.5, 8.0),
            };
            let (x, y) =
                resolve_move_destination(world, data, map, unit, angle, step_len, hazards)?;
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
            let ability = if meta.base75689_api_id == super::stim::ACTIVATE {
                specific_stim_ability(unit.kind)
            } else {
                meta.base75689_api_id
            };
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
            let target_pt = if matches!(meta.base75689_api_id, 3687 | 2544) {
                // Mobility casts (Blink, Adept Shade): use move vector clamped to cast_range.
                let angle = wdy.atan2(wdx);
                let len = stride.min(range);
                resolve_move_destination(world, data, map, unit, angle, len, hazards)?
            } else {
                // Offensive ground/zone casts: target best enemy within cast_range.
                let best_enemy = local_enemies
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
            };
            Some(UnitDecision {
                tag: unit.tag,
                kind: unit.kind,
                ability: meta.base75689_api_id,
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
            if meta.target_kind == "unit_ally" {
                let patient = local_allies
                    .iter()
                    .copied()
                    .filter(|a| {
                        a.health > 0.0
                            && a.health + 15.0 < a.health_max
                            && distance_sq(start, xy(a)) <= r2
                    })
                    .min_by(|a, b| {
                        (a.health / a.health_max.max(1.0))
                            .total_cmp(&(b.health / b.health_max.max(1.0)))
                            .then(a.tag.cmp(&b.tag))
                    })?;
                Some(UnitDecision {
                    tag: unit.tag,
                    kind: unit.kind,
                    ability: meta.base75689_api_id,
                    target: Target::Unit(patient.tag),
                    intent: Intent::Routine,
                    move_dir: None,
                })
            } else {
                let target_enemy = local_enemies
                    .iter()
                    .take(K_ENEMIES)
                    .enumerate()
                    .filter(|(_, e)| {
                        targetable(e)
                            && distance_sq(start, xy(e)) <= r2
                            && (meta.base75689_api_id != 140 || e.energy > 0.0)
                            && (meta.base75689_api_id != 2542 || e.flying)
                            && (meta.base75689_api_id != 173 || !e.flying)
                    })
                    .max_by(|(ia, ea), (ib, eb)| {
                        output.target_logits[*ia]
                            .total_cmp(&output.target_logits[*ib])
                            .then(eb.tag.cmp(&ea.tag))
                    })
                    .map(|(_, e)| *e)?;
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
    fn pro_combat_v2_golden_vectors_match_python_when_exported() {
        #[derive(Deserialize)]
        struct ExpectedForward {
            action_logits: Vec<f32>,
            move_params: Vec<f32>,
            target_logits: Vec<f32>,
            ability_logits: Vec<f32>,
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
        struct GoldenFile {
            schema: u32,
            name: String,
            combat_cases: Vec<CombatCase>,
            #[serde(default)]
            worker_cases: Vec<WorkerCase>,
        }

        let dir = env::var_os("MOTHMAN_PRO_GOLDEN_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let v21 = PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models-v2.1",
                );
                if v21.join("pro_combat_v2.json").is_file()
                    && v21.join("golden_vectors.json").is_file()
                {
                    v21
                } else {
                    PathBuf::from(
                        "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models",
                    )
                }
            });
        let model_path = dir.join("pro_combat_v2.json");
        let golden_path = dir.join("golden_vectors.json");
        if !model_path.is_file() || !golden_path.is_file() {
            return;
        }
        let bundle = ProCombatBundle::from_json_str(
            &std::fs::read_to_string(&model_path).expect("read pro_combat_v2.json"),
        )
        .expect("parse pro_combat_v2.json");
        let golden: GoldenFile = serde_json::from_str(
            &std::fs::read_to_string(&golden_path).expect("read golden_vectors.json"),
        )
        .expect("parse golden_vectors.json");
        assert_eq!(golden.schema, SCHEMA_VERSION);
        assert_eq!(golden.name, SCHEMA_NAME);
        assert!(golden.combat_cases.len() >= 10);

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
                enemy_kind_idx: case.enemy_kind_idx,
                enemy_mask: case.enemy_mask,
                enemy_feats: case.enemy_feats,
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
        }

        for wcase in &golden.worker_cases {
            let actual = bundle
                .worker_forward(wcase.enemy_kind_idx, &wcase.worker_feats)
                .expect("worker_policy present in bundle");
            check_slice(&wcase.name, "worker", &actual, &wcase.expected_logits);
        }
        assert!(global_max_diff < 1e-4);
        eprintln!(
            "pro_combat_v2 golden parity: {} combat cases + {} worker cases, max_abs_diff = {:.3e}",
            golden.combat_cases.len(),
            golden.worker_cases.len(),
            global_max_diff
        );
    }

    #[cfg(feature = "pro-sparring")]
    #[test]
    fn embedded_pro_combat_v2_plans_front_and_workers_across_races() {
        let mut state = ProPolicyState::default();
        let fallback_path = {
            let v21 = PathBuf::from(
                "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models-v2.1/pro_combat_v2.json",
            );
            if v21.is_file() {
                v21
            } else {
                PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models/pro_combat_v2.json",
                )
            }
        };
        state
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProImitation,
                weights_path: None,
                log_path: None,
                temperature: 0.0,
                seed: 7,
            })
            .expect("configure embedded pro_combat_v2 bundle");
        if !state.has_model() {
            if !fallback_path.is_file() {
                return;
            }
            state
                .configure(ProPolicyConfig {
                    policy: CombatPolicy::ProImitation,
                    weights_path: Some(fallback_path),
                    log_path: None,
                    temperature: 0.0,
                    seed: 7,
                })
                .expect("load fallback pro_combat_v2 bundle");
        }
        assert!(state.logger.is_none());
        assert!(state.has_model());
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
        adept.orders = vec![
            Order {
                ability: ATTACK,
                target: 999,
                point: None,
            },
            Order {
                ability: ATTACK,
                target: 0,
                point: Some((12.0, 5.0)),
            },
        ];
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
        morphing_tank.orders.push(Order {
            ability: 388,
            target: 0,
            point: None,
        });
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
                    order: Order {
                        ability: 2714, // Snipe spell
                        target: 500,
                        point: None,
                    },
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![2],
                    order: Order {
                        ability: MOVE,
                        target: 0,
                        point: Some((1.0, 1.0)),
                    },
                    intent: Intent::Escape,
                },
                super::super::Proposal {
                    tags: vec![3],
                    order: Order {
                        ability: MOVE,
                        target: 0,
                        point: Some((2.0, 2.0)),
                    },
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![4, 5, 6],
                    order: Order {
                        ability: ATTACK,
                        target: 0,
                        point: Some((8.0, 8.0)),
                    },
                    intent: Intent::Routine,
                },
                super::super::Proposal {
                    tags: vec![7, 8],
                    order: Order {
                        ability: MOVE,
                        target: 0,
                        point: Some((9.0, 9.0)),
                    },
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
        zealot.orders.push(Order {
            ability: ATTACK,
            target: 0,
            point: Some((131.9, 26.0)),
        });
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

    #[test]
    fn trajectory_logger_schema_zero_overhead_and_pro_hybrid_tactical_overlays() {
        let model_path = PathBuf::from(
            "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models-v2.1/pro_combat_v2.json",
        );
        if !model_path.is_file() {
            return;
        }
        // 1. Zero-overhead when log_path is None.
        let mut quiet = ProPolicyState::default();
        quiet
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProHybrid,
                weights_path: Some(model_path.clone()),
                log_path: None,
                temperature: 0.0,
                seed: 11,
            })
            .expect("configure quiet hybrid");
        assert!(quiet.logger.is_none());

        // 2. Opt-in JSONL logger writes exact combat + worker schema with live slots populated.
        let tmp_log = std::env::temp_dir().join(format!(
            "mothman_pro_traj_test_{}.jsonl",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&tmp_log);

        let mut state = ProPolicyState::default();
        state
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProHybrid,
                weights_path: Some(model_path),
                log_path: Some(tmp_log.clone()),
                temperature: 0.0,
                seed: 11,
            })
            .expect("configure logged hybrid");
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
            .find(|p| p.tags.contains(&2) && p.order.ability == ATTACK && p.order.target == 102)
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

    fn v23_test_model_path() -> Option<PathBuf> {
        for cand in [
            "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2.2-stage2/models-v2.2/balanced/pro_combat_v2.json",
            "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/pro-combat-v2-20261227/models-v2.1/pro_combat_v2.json",
        ] {
            let p = PathBuf::from(cand);
            if p.is_file() {
                return Some(p);
            }
        }
        None
    }

    #[test]
    fn v23_pro_hybrid_blink_requires_exposure_active_damage_cooldown_and_short_stride() {
        let Some(model_path) = v23_test_model_path() else {
            return;
        };
        let mut state = ProPolicyState::default();
        state
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProHybrid,
                weights_path: Some(model_path),
                log_path: None,
                temperature: 0.0,
                seed: 1,
            })
            .expect("configure hybrid");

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
        let (bx, by) = bp.order.point.expect("blink point");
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
            ability_logits: [0.0; NUM_ABILITIES],
        };
        let cadence = Cadence::for_temperature(0.0);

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
            &[],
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
            &[],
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
        busy_marine.orders.push(Order {
            ability: ATTACK,
            target: 100,
            point: None,
        });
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
        low_marine.orders.push(Order {
            ability: MOVE,
            target: 0,
            point: Some((2.0, 8.0)),
        });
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
        bad_move.orders.push(Order {
            ability: MOVE,
            target: 0,
            point: Some((6.5, 8.0)),
        });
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
            &[],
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

        // 6. Active cast guard + worker 12-loop cooldown with real bundle if present.
        if let Some(model_path) = v23_test_model_path() {
            let mut state = ProPolicyState::default();
            state
                .configure(ProPolicyConfig {
                    policy: CombatPolicy::ProImitation,
                    weights_path: Some(model_path),
                    log_path: None,
                    temperature: 0.0,
                    seed: 3,
                })
                .expect("configure imitation");

            let mut ghost = unit(10, 50, 5.0, 8.0);
            ghost.orders.push(Order {
                ability: 2714, // active Snipe channel
                target: 100,
                point: None,
            });
            world.allies.insert(10, ghost);
            let frame = FramePerception::new(&world);
            let ghost_props = state.plan_front(&frame, &data, &map, &[10], &[], false);
            assert!(
                ghost_props.is_empty(),
                "active Snipe order (2714) must not be overwritten by MOVE/re-cast"
            );

            // Worker cooldown blocks repeat worker orders for 12 loops while busy.
            let mut scv = unit(20, 45, 7.0, 8.0);
            scv.orders.push(Order {
                ability: MOVE,
                target: 0,
                point: Some((3.0, 8.0)),
            });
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
        let Some(model_path) = v23_test_model_path() else {
            return;
        };
        let mut state = ProPolicyState::default();
        state
            .configure(ProPolicyConfig {
                policy: CombatPolicy::ProHybrid,
                weights_path: Some(model_path),
                log_path: None,
                temperature: 0.0,
                seed: 5,
            })
            .expect("configure hybrid");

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
        busy.orders.push(Order {
            ability: MOVE,
            target: 0,
            point: Some((2.0, 5.0)),
        });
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
        injecting_queen.orders.push(Order {
            ability: 251,
            target: 99,
            point: None,
        });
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
            ability_logits: [0.0; NUM_ABILITIES],
        };
        let cadence = Cadence::for_temperature(0.0);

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
            &[&scv],
            Some((4.0, 8.0)),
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
            &[&scv],
            Some((2.0, 8.0)),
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
}
