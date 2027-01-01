"""Shared schema, feature specification, and reference forward pass for pro-combat-v2.

This module is the single source of truth shared between the Python extraction/training
pipeline (`pro_combat_extract.py`, `train_pro_combat_v2.py`) and the pure-Rust runtime
controller (`crates/mothman/src/defense/pro_policy.rs`).
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

SCHEMA_VERSION = 2
SCHEMA_NAME = "pro-combat-v2"
SCHEMA_VERSION_V3 = 3
SCHEMA_NAME_V3 = "pro-combat-v3"
SCHEMA_VERSION_V4 = 4
SCHEMA_NAME_V4 = "pro-combat-v4"
SCHEMA_VERSION_V5 = 5
SCHEMA_NAME_V5 = "pro-combat-v5"

RACES = ("T", "P", "Z")
MATCHUPS = ("TvT", "TvP", "TvZ", "PvT", "PvP", "PvZ", "ZvT", "ZvP", "ZvZ")

ENGAGEMENT_RADIUS = 16.0
K_ENEMIES = 8
K_ALLIES = 8
LN_EPS = 1e-5

# 14 coordinated tactical action families.
# Index 0 is NoOp so the policy learns authentic pro micro cadence (4-loop step).
ACTION_FAMILIES = (
    "NoOp",
    "AttackPointNear",
    "AttackPointAdvance",
    "DirectTarget",
    "MoveForward",
    "MoveBackShort",
    "MoveBackRetreat",
    "MoveLeft",
    "MoveRight",
    "HoldPosition",
    "Stop",
    "CastSelf",
    "CastPoint",
    "CastUnit",
)
ACTION_TO_IDX = {name: i for i, name in enumerate(ACTION_FAMILIES)}
NUM_ACTIONS = len(ACTION_FAMILIES)

# Previous order token vocabulary: 0 = Unknown, 1..14 = ACTION_FAMILIES index + 1.
PREV_VOCAB_SIZE = NUM_ACTIONS + 1
PREV_HISTORY_LEN = 3

# Spatial actions whose target point supervises the move_params head (cos, sin, log1p(stride)).
SPATIAL_ACTION_INDICES = frozenset(
    {
        ACTION_TO_IDX["AttackPointNear"],
        ACTION_TO_IDX["AttackPointAdvance"],
        ACTION_TO_IDX["MoveForward"],
        ACTION_TO_IDX["MoveBackShort"],
        ACTION_TO_IDX["MoveBackRetreat"],
        ACTION_TO_IDX["MoveLeft"],
        ACTION_TO_IDX["MoveRight"],
        ACTION_TO_IDX["CastPoint"],
    }
)

# Companion worker-under-threat micro policy classes (v1 legacy, kept for compatibility).
WORKER_ACTIONS = (
    "ContinueMine",
    "MineralWalkEscape",
    "PullTarget",
    "PullAttackPoint",
    "FleeAway",
)
WORKER_ACTION_TO_IDX = {name: i for i, name in enumerate(WORKER_ACTIONS)}
NUM_WORKER_ACTIONS = len(WORKER_ACTIONS)
WORKER_FEAT_DIM = 18

# Worker-Rush & Mineral-Defense v2 policy classes (7 actions, 30 features incl. 7 live slots).
WORKER_V2_ACTIONS = (
    "ContinueMine",
    "MineralWalkEscape",
    "MineralStackDrill",
    "FocusLowHpWorker",
    "AttackMoveCluster",
    "FleeAway",
    "RepairOrSupport",
)
WORKER_V2_ACTION_TO_IDX = {name: i for i, name in enumerate(WORKER_V2_ACTIONS)}
NUM_WORKER_V2_ACTIONS = len(WORKER_V2_ACTIONS)
WORKER_V2_FEAT_DIM = 30
# Live-only columns zeroed during Stage-1 offline pretraining, unlocked in Stage-2 live RL:
# [23]=live_known, [24]=self_hp_frac, [25]=self_shield_frac, [26]=weapon_ready,
# [27]=enemies_in_melee_norm, [28]=min_reachable_enemy_hp_frac,
# [29]=damaged_friendly_struct_missing_hp.
WORKER_V2_LIVE_COLS = (23, 24, 25, 26, 27, 28, 29)
WORKER_V2_HIDDEN1_DIM = 96
WORKER_V2_HIDDEN2_DIM = 64

# Feature dimensions (fixed contract with Rust).
# actor_feats[28] is action-independent same_type_local_count:
# min(count_of_same_unit_id_within_16t_including_self, 20) / 20.0.
ACTOR_FEAT_DIM = 42
ACTOR_FEAT_DIM_V4 = 50
ACTOR_FEAT_DIM_V5 = 61
ENEMY_FEAT_DIM = 16
ENEMY_FEAT_DIM_V3 = 18
ENEMY_FEAT_DIM_V5 = 20
ALLY_FEAT_DIM = 9

# Live-only feature column indices zeroed during Stage-1 s2protocol pretraining
# so populating real HP/shield/energy/cooldown/elevation in Rust causes zero OOD drift.
# In schema v3, enemy cols 16 (planned_incoming_dmg_frac) and 17 (already_aoe_marked)
# carry strictly causal Stage-1 coordination signals matched 1:1 by live Rust execution.
# In schema v4, actor cols 42..49 carry strictly causal nearest-active-hazard features
# active in BOTH Stage-1 pro replay extraction and live Rust execution:
#   42: in_hazard_flag
#   43: hazard_dx_rot / 8.0
#   44: hazard_dy_rot / 8.0
#   45: hazard_dist_to_edge / 8.0
#   46: hazard_urgency_norm
#   47: hazard_is_dot_aoe (PsiStorm, FungalGrowth, LurkerSpines, LiberatorAG, ParasiticBomb)
#   48: hazard_is_delayed_burst (CorrosiveBile, TacNukeStrike, PurificationNova, KD8Charge, WidowMine)
#   49: hazard_is_zone_cc (OracleStasisTrap, BlindingCloud, EMP, ForceField)
# In schema v5, actor col 41 (high_ground_adv) is populated during Stage-1 from offline
# terrain grids (so ACTOR_LIVE_COLS_V5 = (37, 38, 39, 40)), and 11 fight-condition slots
# [50..60] + 2 per-enemy slots [18..19] are active in BOTH Stage-1 and live Rust:
#   50: actor_on_creep
#   51: nearest_enemy_on_creep
#   52: local_openness_r5 (21-pt radius-5.0 pathable fraction)
#   53: on_ramp_flag (5x5 pathable elevation span 4..24)
#   54: ally_concave_arc_norm (1 - R circular dispersion around enemy centroid)
#   55: enemy_surround_arc_norm (1 - R circular dispersion of enemies <= 10t around actor)
#   56: enemy_base_dist_norm (min(dist(actor, enemy_start) / 40.0, 1.0))
#   57: own_static_def_cover_flag (completed friendly static def/battery <= 9.0t)
#   58: enemy_static_def_threat_flag (completed visible enemy static def/battery <= 10.0t)
#   59: any_cloaked_or_burrowed_near_flag (any local enemy <= 16.0t cloaked/burrowed)
#   60: own_detector_cover_flag (friendly detector <= 11.0t or scan <= 13.0t)
#   enemy[18]: enemy_elev_delta (((elev(actor) - elev(enemy)) / 32.0).clamp(-1, 1))
#   enemy[19]: enemy_cloaked_or_burrowed_flag
ACTOR_LIVE_COLS = (37, 38, 39, 40, 41)
ACTOR_LIVE_COLS_V5 = (37, 38, 39, 40)
ACTOR_HAZARD_COLS_V4 = (42, 43, 44, 45, 46, 47, 48, 49)
ACTOR_FIGHT_COND_COLS_V5 = (50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60)
ENEMY_LIVE_COLS = (13, 14, 15)
ENEMY_COORD_COLS_V3 = (16, 17)
ENEMY_FIGHT_COND_COLS_V5 = (18, 19)
ALLY_LIVE_COLS = (8,)

# Canonical W29 v5 unit-ID sets shared 1:1 with Rust `pro_policy.rs`.
STATIC_DEF_COVER_IDS: frozenset[int] = frozenset({23, 24, 66, 98, 99, 130, 1910})
DETECTOR_UNIT_IDS: frozenset[int] = frozenset({23, 56, 66, 82, 99, 129, 1911, 1912})
PERMA_CLOAK_UNIT_IDS: frozenset[int] = frozenset({76, 82, 1911})
BURROWED_UNIT_IDS: frozenset[int] = frozenset(
    {115, 116, 117, 118, 119, 125, 127, 131, 137, 493, 500, 503, 732}
)
CLOAK_OR_BURROW_UNIT_IDS: frozenset[int] = PERMA_CLOAK_UNIT_IDS | BURROWED_UNIT_IDS
ACTIVE_BURROW_THREAT_IDS: frozenset[int] = frozenset({500, 503})

# Network architecture dimensions.
UNIT_EMB_DIM = 16
PREV_EMB_DIM = 8
ENEMY_HIDDEN_DIM = 48
ALLY_HIDDEN_DIM = 32
BACKBONE_DIM = 192
HEAD_HIDDEN_DIM = 128
Q_CRITIC_HIDDEN_DIM = 64
WORKER_HIDDEN_DIM = 48

# Fusion input width:
# v2/v3: unit_emb(16) + 3*prev_emb(24) + actor_feats(42) + enemy_pool(96) + ally_pool(64) = 242.
# v4:    unit_emb(16) + 3*prev_emb(24) + actor_feats(50) + enemy_pool(96) + ally_pool(64) = 250.
FUSION_IN_DIM = (
    UNIT_EMB_DIM
    + PREV_HISTORY_LEN * PREV_EMB_DIM
    + ACTOR_FEAT_DIM
    + 2 * ENEMY_HIDDEN_DIM
    + 2 * ALLY_HIDDEN_DIM
)
FUSION_IN_DIM_V4 = (
    UNIT_EMB_DIM
    + PREV_HISTORY_LEN * PREV_EMB_DIM
    + ACTOR_FEAT_DIM_V4
    + 2 * ENEMY_HIDDEN_DIM
    + 2 * ALLY_HIDDEN_DIM
)
FUSION_IN_DIM_V5 = (
    UNIT_EMB_DIM
    + PREV_HISTORY_LEN * PREV_EMB_DIM
    + ACTOR_FEAT_DIM_V5
    + 2 * ENEMY_HIDDEN_DIM
    + 2 * ALLY_HIDDEN_DIM
)


@dataclass(frozen=True)
class UnitSpec:
    unit_id: int
    name: str
    ground_range: float
    air_range: float
    speed_faster: float
    value_k: float
    is_air: bool
    is_worker: bool
    is_caster_or_splash: bool
    is_structure: bool


# Index 0 is UNK (unit_id=0); indices 1..85 are sorted SC2 integer unit type IDs.
# Speeds are in Faster game speed (1.4x Normal, tiles/sec). Ranges and costs from Base75689 data.pb.
_RAW_UNIT_SPECS: tuple[UnitSpec, ...] = (
    UnitSpec(0, "Unknown", 0.0, 0.0, 3.15, 0.10, False, False, False, False),
    UnitSpec(4, "Colossus", 7.0, 0.0, 3.15, 0.50, False, False, True, False),
    UnitSpec(9, "Baneling", 0.5, 0.0, 3.50, 0.075, False, False, True, False),
    UnitSpec(10, "Mothership", 7.0, 7.0, 2.83, 0.60, True, False, True, False),
    UnitSpec(23, "MissileTurret", 0.0, 7.0, 0.0, 0.10, False, False, False, True),
    UnitSpec(24, "Bunker", 6.0, 6.0, 0.0, 0.30, False, False, False, True),
    UnitSpec(31, "AutoTurret", 6.0, 6.0, 0.0, 0.05, False, False, False, True),
    UnitSpec(32, "SiegeTankSieged", 13.0, 0.0, 0.0, 0.275, False, False, True, False),
    UnitSpec(33, "SiegeTank", 7.0, 0.0, 3.15, 0.275, False, False, True, False),
    UnitSpec(34, "VikingAssault", 6.0, 0.0, 3.15, 0.225, False, False, False, False),
    UnitSpec(35, "VikingFighter", 0.0, 9.0, 3.85, 0.225, True, False, False, False),
    UnitSpec(45, "SCV", 0.2, 0.0, 3.94, 0.05, False, True, False, False),
    UnitSpec(48, "Marine", 5.0, 5.0, 3.15, 0.05, False, False, False, False),
    UnitSpec(49, "Reaper", 5.0, 0.0, 5.25, 0.10, False, False, False, False),
    UnitSpec(50, "Ghost", 6.0, 6.0, 3.94, 0.275, False, False, True, False),
    UnitSpec(51, "Marauder", 6.0, 0.0, 3.15, 0.125, False, False, False, False),
    UnitSpec(52, "Thor", 7.0, 10.0, 2.63, 0.50, False, False, True, False),
    UnitSpec(53, "Hellion", 5.0, 0.0, 5.95, 0.10, False, False, True, False),
    UnitSpec(54, "Medivac", 0.0, 0.0, 3.50, 0.20, True, False, True, False),
    UnitSpec(55, "Banshee", 6.0, 0.0, 3.85, 0.25, True, False, False, False),
    UnitSpec(56, "Raven", 0.0, 0.0, 4.13, 0.25, True, False, True, False),
    UnitSpec(57, "Battlecruiser", 6.0, 6.0, 2.63, 0.70, True, False, True, False),
    UnitSpec(66, "PhotonCannon", 7.0, 7.0, 0.0, 0.15, False, False, False, True),
    UnitSpec(73, "Zealot", 0.1, 0.0, 3.15, 0.10, False, False, False, False),
    UnitSpec(74, "Stalker", 6.0, 6.0, 4.13, 0.175, False, False, False, False),
    UnitSpec(75, "HighTemplar", 6.0, 0.0, 2.83, 0.20, False, False, True, False),
    UnitSpec(76, "DarkTemplar", 0.1, 0.0, 3.94, 0.25, False, False, False, False),
    UnitSpec(77, "Sentry", 5.0, 5.0, 3.50, 0.15, False, False, True, False),
    UnitSpec(78, "Phoenix", 0.0, 5.0, 5.95, 0.25, True, False, True, False),
    UnitSpec(79, "Carrier", 8.0, 8.0, 2.63, 0.60, True, False, False, False),
    UnitSpec(80, "VoidRay", 6.0, 6.0, 3.85, 0.40, True, False, False, False),
    UnitSpec(81, "WarpPrism", 0.0, 0.0, 4.13, 0.25, True, False, True, False),
    UnitSpec(82, "Observer", 0.0, 0.0, 2.83, 0.10, True, False, False, False),
    UnitSpec(83, "Immortal", 6.0, 0.0, 3.15, 0.375, False, False, False, False),
    UnitSpec(84, "Probe", 0.2, 0.0, 3.94, 0.05, False, True, False, False),
    UnitSpec(85, "Interceptor", 2.0, 2.0, 10.50, 0.015, True, False, False, False),
    UnitSpec(98, "SpineCrawler", 7.0, 0.0, 0.0, 0.15, False, False, False, True),
    UnitSpec(99, "SporeCrawler", 0.0, 7.0, 0.0, 0.125, False, False, False, True),
    UnitSpec(104, "Drone", 0.2, 0.0, 3.94, 0.05, False, True, False, False),
    UnitSpec(105, "Zergling", 0.1, 0.0, 4.13, 0.025, False, False, False, False),
    UnitSpec(106, "Overlord", 0.0, 0.0, 0.90, 0.10, True, False, False, False),
    UnitSpec(107, "Hydralisk", 5.0, 5.0, 3.15, 0.15, False, False, False, False),
    UnitSpec(108, "Mutalisk", 3.0, 3.0, 5.60, 0.20, True, False, False, False),
    UnitSpec(109, "Ultralisk", 1.0, 0.0, 4.13, 0.475, False, False, True, False),
    UnitSpec(110, "Roach", 4.0, 0.0, 3.15, 0.10, False, False, False, False),
    UnitSpec(111, "Infestor", 0.0, 0.0, 3.15, 0.25, False, False, True, False),
    UnitSpec(112, "Corruptor", 0.0, 6.0, 4.73, 0.25, True, False, False, False),
    UnitSpec(114, "BroodLord", 10.0, 0.0, 2.63, 0.55, True, False, True, False),
    UnitSpec(115, "BanelingBurrowed", 0.0, 0.0, 0.0, 0.075, False, False, True, False),
    UnitSpec(116, "DroneBurrowed", 0.0, 0.0, 0.0, 0.05, False, True, False, False),
    UnitSpec(117, "HydraliskBurrowed", 0.0, 0.0, 0.0, 0.15, False, False, False, False),
    UnitSpec(118, "RoachBurrowed", 0.0, 0.0, 2.80, 0.10, False, False, False, False),
    UnitSpec(119, "ZerglingBurrowed", 0.0, 0.0, 0.0, 0.025, False, False, False, False),
    UnitSpec(125, "QueenBurrowed", 0.0, 0.0, 0.0, 0.15, False, False, True, False),
    UnitSpec(126, "Queen", 5.0, 8.0, 1.31, 0.15, False, False, True, False),
    UnitSpec(127, "InfestorBurrowed", 0.0, 0.0, 2.80, 0.25, False, False, True, False),
    UnitSpec(129, "Overseer", 0.0, 0.0, 2.63, 0.20, True, False, False, False),
    UnitSpec(131, "UltraliskBurrowed", 0.0, 0.0, 0.0, 0.475, False, False, True, False),
    UnitSpec(136, "WarpPrismPhasing", 0.0, 0.0, 0.0, 0.25, True, False, True, False),
    UnitSpec(141, "Archon", 3.0, 3.0, 3.94, 0.40, False, False, True, False),
    UnitSpec(289, "Broodling", 0.1, 0.0, 4.13, 0.01, False, False, False, False),
    UnitSpec(311, "Adept", 4.0, 0.0, 3.50, 0.125, False, False, True, False),
    UnitSpec(484, "Hellbat", 2.0, 0.0, 3.15, 0.10, False, False, True, False),
    UnitSpec(489, "LocustMP", 3.0, 0.0, 2.63, 0.02, False, False, False, False),
    UnitSpec(494, "SwarmHostMP", 0.0, 0.0, 4.13, 0.175, False, False, True, False),
    UnitSpec(495, "Oracle", 4.0, 0.0, 5.60, 0.30, True, False, True, False),
    UnitSpec(496, "Tempest", 10.0, 14.0, 3.15, 0.425, True, False, False, False),
    UnitSpec(498, "WidowMine", 0.0, 0.0, 3.94, 0.10, False, False, True, False),
    UnitSpec(499, "Viper", 0.0, 0.0, 4.13, 0.30, True, False, True, False),
    UnitSpec(500, "WidowMineBurrowed", 5.0, 5.0, 0.0, 0.10, False, False, True, False),
    UnitSpec(502, "LurkerMP", 0.0, 0.0, 4.13, 0.30, False, False, True, False),
    UnitSpec(503, "LurkerMPBurrowed", 8.0, 0.0, 0.0, 0.30, False, False, True, False),
    UnitSpec(688, "Ravager", 6.0, 0.0, 3.85, 0.20, False, False, True, False),
    UnitSpec(689, "Liberator", 0.0, 5.0, 4.73, 0.275, True, False, True, False),
    UnitSpec(690, "RavagerBurrowed", 0.0, 0.0, 0.0, 0.20, False, False, True, False),
    UnitSpec(691, "ThorAP", 7.0, 11.0, 2.63, 0.50, False, False, False, False),
    UnitSpec(692, "Cyclone", 6.0, 6.0, 3.94, 0.175, False, False, True, False),
    UnitSpec(693, "LocustMPFlying", 0.0, 0.0, 3.68, 0.02, True, False, False, False),
    UnitSpec(694, "Disruptor", 0.0, 0.0, 3.15, 0.30, False, False, True, False),
    UnitSpec(733, "DisruptorPhased", 0.0, 0.0, 5.95, 0.05, False, False, True, False),
    UnitSpec(734, "LiberatorAG", 10.0, 0.0, 0.0, 0.275, True, False, True, False),
    UnitSpec(801, "AdeptPhaseShift", 0.0, 0.0, 5.60, 0.01, False, False, True, False),
    UnitSpec(893, "OverlordTransport", 0.0, 0.0, 1.27, 0.15, True, False, False, False),
    UnitSpec(1910, "ShieldBattery", 0.0, 0.0, 0.0, 0.10, False, False, True, True),
    UnitSpec(1911, "ObserverSiegeMode", 0.0, 0.0, 0.0, 0.10, True, False, False, False),
    UnitSpec(1912, "OverseerSiegeMode", 0.0, 0.0, 0.0, 0.20, True, False, False, False),
    # v2.7 appended at index 86 (keeping 0..85 identical for backward compatibility).
    UnitSpec(130, "PlanetaryFortress", 6.0, 0.0, 0.0, 0.70, False, False, True, True),
    # v3.0 full-SC2 tactical structure, summon, and cocoon coverage (indices 87..116).
    UnitSpec(8, "BanelingCocoon", 0.0, 0.0, 3.50, 0.087, False, False, True, False),
    UnitSpec(12, "Changeling", 0.0, 0.0, 3.15, 0.01, False, False, False, False),
    UnitSpec(13, "ChangelingZealot", 0.1, 0.0, 3.15, 0.01, False, False, False, False),
    UnitSpec(15, "ChangelingMarine", 5.0, 5.0, 3.15, 0.01, False, False, False, False),
    UnitSpec(17, "ChangelingZergling", 0.1, 0.0, 4.13, 0.01, False, False, False, False),
    UnitSpec(18, "CommandCenter", 0.0, 0.0, 0.0, 0.40, False, False, False, True),
    UnitSpec(19, "SupplyDepot", 0.0, 0.0, 0.0, 0.10, False, False, False, True),
    UnitSpec(25, "SensorTower", 0.0, 0.0, 0.0, 0.175, False, False, True, True),
    UnitSpec(47, "SupplyDepotLowered", 0.0, 0.0, 0.0, 0.10, False, False, False, True),
    UnitSpec(58, "Nuke", 0.0, 0.0, 0.0, 0.25, False, False, True, False),
    UnitSpec(59, "Nexus", 0.0, 0.0, 0.0, 0.40, False, False, True, True),
    UnitSpec(60, "Pylon", 0.0, 0.0, 0.0, 0.10, False, False, False, True),
    UnitSpec(86, "Hatchery", 0.0, 0.0, 0.0, 0.325, False, False, False, True),
    UnitSpec(87, "CreepTumor", 0.0, 0.0, 0.0, 0.01, False, False, False, True),
    UnitSpec(95, "NydusNetwork", 0.0, 0.0, 0.0, 0.425, False, False, True, True),
    UnitSpec(100, "Lair", 0.0, 0.0, 0.0, 0.625, False, False, False, True),
    UnitSpec(101, "Hive", 0.0, 0.0, 0.0, 1.05, False, False, False, True),
    UnitSpec(113, "BroodLordCocoon", 0.0, 0.0, 1.97, 0.675, True, False, True, False),
    UnitSpec(132, "OrbitalCommand", 0.0, 0.0, 0.0, 0.55, False, False, True, True),
    UnitSpec(137, "CreepTumorBurrowed", 0.0, 0.0, 0.0, 0.01, False, False, False, True),
    UnitSpec(138, "CreepTumorQueen", 0.0, 0.0, 0.0, 0.01, False, False, False, True),
    UnitSpec(139, "SpineCrawlerUprooted", 0.0, 0.0, 1.40, 0.15, False, False, False, True),
    UnitSpec(140, "SporeCrawlerUprooted", 0.0, 0.0, 1.40, 0.125, False, False, False, True),
    UnitSpec(142, "NydusCanal", 0.0, 0.0, 0.0, 0.188, False, False, True, True),
    UnitSpec(268, "MULE", 0.0, 0.0, 3.94, 0.05, False, True, False, False),
    UnitSpec(493, "SwarmHostBurrowedMP", 0.0, 0.0, 0.0, 0.212, False, False, True, False),
    UnitSpec(501, "LurkerMPEgg", 0.0, 0.0, 0.0, 0.30, False, False, True, False),
    UnitSpec(687, "RavagerCocoon", 0.0, 0.0, 0.0, 0.20, False, False, True, False),
    UnitSpec(732, "OracleStasisTrap", 0.0, 0.0, 0.0, 0.05, False, False, True, True),
    UnitSpec(830, "KD8Charge", 0.0, 0.0, 0.0, 0.01, False, False, True, True),
)

UNIT_SPECS: tuple[UnitSpec, ...] = _RAW_UNIT_SPECS
UNIT_IDS: tuple[int, ...] = tuple(u.unit_id for u in UNIT_SPECS)
LEGACY_UNIT_VOCAB_SIZE = 86
V2_UNIT_VOCAB_SIZE = 87
UNIT_VOCAB_SIZE = len(UNIT_IDS)
assert UNIT_VOCAB_SIZE == 117
UNIT_ID_TO_IDX: dict[int, int] = {uid: i for i, uid in enumerate(UNIT_IDS)}
UNIT_SPEC_BY_ID: dict[int, UnitSpec] = {u.unit_id: u for u in UNIT_SPECS}
V2_UNIT_ID_SET: frozenset[int] = frozenset(UNIT_IDS[:V2_UNIT_VOCAB_SIZE])

# Rare / high-leverage tactical units & buildings boosted during v3 Stage-1 training.
RARE_TACTICAL_UNIT_IDS: frozenset[int] = frozenset({
    24,    # Bunker
    25,    # SensorTower
    50,    # Ghost
    52,    # Thor
    55,    # Banshee
    56,    # Raven
    57,    # Battlecruiser
    58,    # Nuke
    76,    # DarkTemplar
    79,    # Carrier
    95,    # NydusNetwork
    108,   # Mutalisk
    111,   # Infestor
    114,   # BroodLord
    119,   # ZerglingBurrowed
    130,   # PlanetaryFortress
    136,   # WarpPrismPhasing
    142,   # NydusCanal
    496,   # Tempest
    499,   # Viper
    500,   # WidowMineBurrowed
    503,   # LurkerMPBurrowed
    691,   # ThorAP
    732,   # OracleStasisTrap
    734,   # LiberatorAG
    893,   # OverlordTransport
    1910,  # ShieldBattery
})

# Tactical structures & transports permitted as active actors in v3 ability/target extraction.
V3_ABILITY_ACTOR_EXTRA_IDS: frozenset[int] = frozenset({
    23, 24, 59, 66, 86, 95, 98, 99, 100, 101, 130, 132, 139, 140, 142, 893, 1910,
})

# High-threat backline casters, siege/zone anchors, and capital air / key transports
# guaranteed representation in v4 threat-stratified K_ENEMIES=8 slot selection (33 IDs).
HIGH_THREAT_CASTER_SIEGE_CAPITAL_IDS: frozenset[int] = frozenset({
    # Casters / Splash (13)
    4,    # Colossus
    50,   # Ghost
    56,   # Raven
    75,   # HighTemplar
    77,   # Sentry
    111,  # Infestor
    127,  # InfestorBurrowed
    141,  # Archon
    495,  # Oracle
    499,  # Viper
    688,  # Ravager
    694,  # Disruptor
    733,  # DisruptorPhased
    # Siege / Zone Anchors (11)
    32,   # SiegeTankSieged
    33,   # SiegeTank
    52,   # Thor
    109,  # Ultralisk
    130,  # PlanetaryFortress
    500,  # WidowMineBurrowed
    502,  # LurkerMP
    503,  # LurkerMPBurrowed
    689,  # Liberator
    691,  # ThorAP
    734,  # LiberatorAG
    # Capital Air / Key Transports (9)
    10,   # Mothership
    54,   # Medivac
    57,   # Battlecruiser
    79,   # Carrier
    80,   # VoidRay
    81,   # WarpPrism
    114,  # BroodLord
    136,  # WarpPrismPhasing
    496,  # Tempest
})
K_NEAREST_CORE_V4 = 4
K_HIGH_THREAT_MAX_V4 = 4
HAZARD_SEARCH_MARGIN_V4 = 8.0


@dataclass(frozen=True)
class HazardAbilityRule:
    radius: float
    duration_loops: int
    cat_idx: int  # 0=dot_aoe, 1=delayed_burst, 2=zone_cc
    affects_air: bool
    air_only: bool
    hits_both_sides: bool
    fixed_urgency: float | None = None


@dataclass
class ActiveHazard:
    x: float
    y: float
    radius: float
    start_tick: int
    end_tick: int
    cat_idx: int
    affects_air: bool
    air_only: bool
    hits_both_sides: bool
    owner_side: int
    fixed_urgency: float | None = None
    source_tag: int | None = None
    target_tag: int | None = None


# Canonical SC2 Base75689 ground/AoE hazard parameters keyed by AbilitySpec.index.
# Radii match crates/mothman/src/world.rs::ground_hazard_radius() & tactics.rs 1:1.
HAZARD_ABILITY_RULES: dict[int, HazardAbilityRule] = {
    # cat_idx=0: DoT / continuous fire zones
    17: HazardAbilityRule(2.0, 64, 0, True, False, True),        # PsiStorm (EffectId 1)
    24: HazardAbilityRule(2.25, 67, 0, True, False, False),      # FungalGrowth
    5: HazardAbilityRule(5.0, 224, 0, False, False, False),      # LiberatorAG (EffectId 8|9)
    27: HazardAbilityRule(3.0, 157, 0, True, True, False),       # ParasiticBomb (air-only)
    # cat_idx=1: Delayed bursts (dodge before detonation)
    22: HazardAbilityRule(1.5, 56, 1, True, False, True),        # CorrosiveBile (EffectId 11)
    40: HazardAbilityRule(8.0, 314, 1, True, False, True),       # TacNukeStrike (EffectId 7)
    19: HazardAbilityRule(2.2, 47, 1, False, False, True),       # PurificationNova (uid 733)
    11: HazardAbilityRule(2.0, 45, 1, False, False, False),      # KD8Charge (uid 830)
    # cat_idx=2: Zone CC / shield-drain AoE
    43: HazardAbilityRule(4.0, 300, 2, False, False, False, 0.80),  # OracleStasisTrap (uid 732)
    26: HazardAbilityRule(2.0, 134, 2, False, False, False),        # BlindingCloud (EffectId 10)
    8: HazardAbilityRule(1.75, 22, 2, True, False, False, 0.80),    # EMP
    15: HazardAbilityRule(1.5, 246, 2, False, False, True),         # ForceField
}
HAZARD_DYNAMIC_UNIT_IDS: frozenset[int] = frozenset({500, 732, 733, 830})


def select_enemy_slots_v4(
    near_enemies: list[tuple[float, int, Any]],
    *,
    k_total: int = K_ENEMIES,
    k_nearest: int = K_NEAREST_CORE_V4,
    k_high_threat: int = K_HIGH_THREAT_MAX_V4,
) -> tuple[list[tuple[float, int, Any]], bool]:
    """Deterministic threat-stratified top-K enemy selection matching Rust pro_policy.rs 1:1.

    Input `near_enemies` must be sorted by `(d2, tag)` and contain `(d2, tag, obj)` where
    `obj` has `.unit_id` (int) or is itself an int `unit_id`.
    Returns `(selected_sorted_by_d2_tag, promoted_any_backline_threat)`.
    """
    if len(near_enemies) <= k_total:
        return list(near_enemies), False

    def _uid(item: tuple[float, int, Any]) -> int:
        obj = item[2]
        return int(obj.unit_id) if hasattr(obj, "unit_id") else int(obj)

    top_pure_tags = {item[1] for item in near_enemies[:k_total]}

    # Phase A: keep the k_nearest closest threats unconditionally (slot 0 = global nearest).
    chosen: list[tuple[float, int, Any]] = list(near_enemies[:k_nearest])
    chosen_tags: set[int] = {item[1] for item in chosen}

    # Phase B: up to k_high_threat unchosen high-threat casters/siege/capital-air within 16t.
    # Pass B1 prioritizes distinct high-threat unit types first; Pass B2 fills remaining copies.
    ht_cands = [
        item
        for item in near_enemies[k_nearest:]
        if _uid(item) in HIGH_THREAT_CASTER_SIEGE_CAPITAL_IDS
    ]
    ht_cands.sort(key=lambda item: (-unit_spec(_uid(item)).value_k, item[0], item[1]))

    phase_b_quota = min(k_high_threat, max(0, k_total - len(chosen)))
    phase_b_picked = 0
    seen_ht_uids: set[int] = set()
    ht_deferred: list[tuple[float, int, Any]] = []
    for item in ht_cands:
        if phase_b_picked >= phase_b_quota:
            break
        uid_i = _uid(item)
        if uid_i not in seen_ht_uids:
            chosen.append(item)
            chosen_tags.add(item[1])
            seen_ht_uids.add(uid_i)
            phase_b_picked += 1
        else:
            ht_deferred.append(item)
    for item in ht_deferred:
        if phase_b_picked >= phase_b_quota:
            break
        chosen.append(item)
        chosen_tags.add(item[1])
        phase_b_picked += 1

    # Phase C: fill any remaining slots with nearest unchosen enemies.
    if len(chosen) < k_total:
        for item in near_enemies[k_nearest:]:
            if item[1] not in chosen_tags:
                chosen.append(item)
                chosen_tags.add(item[1])
                if len(chosen) >= k_total:
                    break

    # Final ordering: monotonic by (d2, tag) so slot 0 stays global nearest anchor.
    chosen.sort(key=lambda item: (item[0], item[1]))
    promoted = any(item[1] not in top_pure_tags for item in chosen)
    return chosen, promoted


def compute_hazard_features_v4(
    ax: float,
    ay: float,
    ux: float,
    uy: float,
    actor_is_air: bool,
    actor_owner: int,
    now_tick: int,
    active_hazards: list[ActiveHazard] | None,
) -> np.ndarray:
    """Compute strictly causal 8-dim nearest-active-hazard vector (actor_feats[42..49])."""
    out = np.zeros(8, dtype=np.float32)
    if not active_hazards:
        return out

    best_key: tuple[int, float, float, float, float] | None = None
    best_vals: tuple[float, float, float, float, float, int] | None = None

    for h in active_hazards:
        if now_tick < h.start_tick or now_tick > h.end_tick:
            continue
        if not h.hits_both_sides and h.owner_side == actor_owner:
            continue
        if actor_is_air and not h.affects_air:
            continue
        if (not actor_is_air) and h.air_only:
            continue
        dist = math.hypot(h.x - ax, h.y - ay)
        d_edge = dist - h.radius
        if d_edge > HAZARD_SEARCH_MARGIN_V4:
            continue
        if h.fixed_urgency is not None:
            urgency = float(h.fixed_urgency)
        else:
            dur = max(1, h.end_tick - h.start_tick)
            frac = max(0.0, min(1.0, (now_tick - h.start_tick) / float(dur)))
            if h.cat_idx == 1:
                # Delayed burst: ramps UP 0.1 -> 1.0 as detonation nears!
                urgency = max(0.1, min(1.0, frac))
            else:
                # Active DoT or zone CC: starts at 1.0, decays smoothly to 0.5 while active.
                urgency = max(0.5, min(1.0, 1.0 - 0.5 * frac))
        in_rank = 0 if d_edge <= 0.0 else 1
        key = (in_rank, d_edge, -urgency, h.x, h.y)
        if best_key is None or key < best_key:
            best_key = key
            h_along, h_across = project_local(h.x, h.y, ax, ay, ux, uy)
            best_vals = (
                1.0 if d_edge <= 0.0 else 0.0,
                max(-1.0, min(1.0, h_along / HAZARD_SEARCH_MARGIN_V4)),
                max(-1.0, min(1.0, h_across / HAZARD_SEARCH_MARGIN_V4)),
                max(-1.0, min(1.0, d_edge / HAZARD_SEARCH_MARGIN_V4)),
                urgency,
                h.cat_idx,
            )

    if best_vals is not None:
        in_flag, dx_r, dy_r, d_e_n, urg, cat = best_vals
        out[0] = in_flag
        out[1] = dx_r
        out[2] = dy_r
        out[3] = d_e_n
        out[4] = urg
        if 0 <= cat <= 2:
            out[5 + cat] = 1.0
    return out


def is_armed_static_defense_spec(spec: UnitSpec) -> bool:
    """True for armed static-defense structures (Turret/Bunker/AutoTurret/Cannon/Spine/Spore/PF)."""
    return spec.is_structure and (spec.ground_range > 0.0 or spec.air_range > 0.0)


ARMED_STATIC_DEFENSE_IDS = frozenset(
    u.unit_id for u in UNIT_SPECS if is_armed_static_defense_spec(u)
)
FORTIFIED_DEFENSE_IDS = ARMED_STATIC_DEFENSE_IDS | frozenset({32, 503, 734, 1910})

# Normalized lowercase name -> unit_id for tracker string lookup.
NAME_TO_UNIT_ID: dict[str, int] = {
    u.name.lower(): u.unit_id for u in UNIT_SPECS if u.unit_id != 0
}
NAME_TO_UNIT_ID.update(
    {
        "helliontank": 484,
        "swarmhost": 494,
        "lurker": 502,
        "lurkerburrowed": 503,
        "ghostalternate": 50,
        "stasisward": 732,
        "stasistrap": 732,
    }
)

WORKER_UNIT_IDS = frozenset({45, 84, 104})
NON_COMBAT_ACTOR_IDS = frozenset({45, 84, 104, 106, 893, 82, 1911, 129, 1912, 116})

# Race-specific upgrade flag triplets (matching ACTOR_FEAT_DIM[34..37]).
RACE_UPGRADE_IDS: dict[str, tuple[int, int, int]] = {
    "T": (15, 16, 17),  # Stimpack, ShieldWall, PunisherGrenades
    "P": (87, 86, 52),  # BlinkTech, Charge, PsiStormTech
    "Z": (66, 2, 75),  # zerglingmovementspeed, GlialReconstitution, CentrificalHooks
}
UPGRADE_NAME_TO_ID: dict[str, int] = {
    "Stimpack": 15,
    "ShieldWall": 16,
    "PunisherGrenades": 17,
    "BlinkTech": 87,
    "Charge": 86,
    "PsiStormTech": 52,
    "zerglingmovementspeed": 66,
    "GlialReconstitution": 2,
    "CentrificalHooks": 75,
    "Burrow": 64,
    "ExtendedThermalLance": 50,
    "AdeptPiercingAttack": 130,
    "EvolveGroovedSpines": 134,
    "EvolveMuscularAugments": 135,
}


@dataclass(frozen=True)
class AbilitySpec:
    index: int
    name: str
    target_kind: str  # "self", "point", "unit_enemy", "unit_ally"
    base75689_api_id: int
    actor_unit_ids: tuple[int, ...]
    cast_range: float
    energy_cost: int
    upgrade_id: int
    timeline_names: tuple[str, ...]
    patch_50x_note: str = ""


# 28 combat abilities covering all 3 races, verified against Base75689 data.pb and spell_timeline.py.
ABILITIES: tuple[AbilitySpec, ...] = (
    AbilitySpec(0, "Stimpack", "self", 3675, (48, 51), 0.0, 0, 15, ("Stimpack",)),
    AbilitySpec(1, "SiegeMode", "self", 388, (33,), 0.0, 0, 0, ("Siege Mode",)),
    AbilitySpec(2, "Unsiege", "self", 390, (32,), 0.0, 0, 0, ("Unsiege",)),
    AbilitySpec(
        3,
        "BurrowDown",
        "self",
        3661,
        (498, 502, 110, 9, 111, 105, 107, 688, 494, 126, 109),
        0.0,
        0,
        0,
        ("Burrow",),
    ),
    AbilitySpec(
        4,
        "BurrowUp",
        "self",
        3662,
        (500, 503, 118, 115, 127, 119, 117, 690, 493, 125, 131),
        0.0,
        0,
        0,
        ("Unburrow",),
    ),
    AbilitySpec(5, "LiberatorAG", "point", 2558, (689,), 5.0, 0, 0, ("Defender Mode",)),
    AbilitySpec(6, "LiberatorAA", "self", 2560, (734,), 0.0, 0, 0, ("Fighter Mode",)),
    AbilitySpec(
        7, "MedivacBoost", "self", 2116, (54,), 0.0, 0, 0, ("Ignite Afterburners",)
    ),
    AbilitySpec(8, "EMP", "point", 1628, (50,), 10.0, 75, 0, ("EMP Round",)),
    AbilitySpec(
        9, "Snipe", "unit_enemy", 2714, (50,), 10.0, 50, 0, ("Steady Targeting",)
    ),
    AbilitySpec(10, "CloakOn", "self", 3676, (50, 55), 0.0, 25, 0, ("Cloak",)),
    AbilitySpec(11, "KD8Charge", "point", 2588, (49,), 5.0, 0, 0, ("KD8 Charge",)),
    AbilitySpec(12, "LockOn", "unit_enemy", 2350, (692,), 7.0, 0, 0, ("Lock On",)),
    AbilitySpec(
        13, "Blink", "point", 3687, (74, 76), 8.0, 0, 87, ("Blink", "Shadow Stride")
    ),
    AbilitySpec(
        14, "AdeptShade", "point", 2544, (311,), 12.0, 0, 0, ("Psionic Transfer",)
    ),
    AbilitySpec(15, "ForceField", "point", 1526, (77,), 9.0, 50, 0, ("Force Field",)),
    AbilitySpec(
        16, "GuardianShield", "self", 76, (77,), 0.0, 75, 0, ("Guardian Shield",)
    ),
    AbilitySpec(17, "PsiStorm", "point", 1036, (75,), 9.0, 75, 52, ("Psionic Storm",)),
    AbilitySpec(18, "Feedback", "unit_enemy", 140, (75,), 10.0, 50, 0, ("Feedback",)),
    AbilitySpec(
        19,
        "PurificationNova",
        "point",
        2346,
        (694,),
        11.0,
        0,
        0,
        ("Purification Nova",),
    ),
    AbilitySpec(
        20, "GravitonBeam", "unit_enemy", 173, (78,), 4.0, 50, 0, ("Graviton Beam",)
    ),
    AbilitySpec(
        21, "PulsarBeamOn", "self", 2375, (495,), 0.0, 25, 0, ("Pulsar Beam On",)
    ),
    AbilitySpec(
        22, "CorrosiveBile", "point", 2338, (688,), 9.0, 0, 0, ("Corrosive Bile",)
    ),
    AbilitySpec(23, "Transfuse", "unit_ally", 1664, (126,), 7.0, 50, 0, ("Transfuse",)),
    AbilitySpec(
        24, "FungalGrowth", "point", 74, (111, 127), 10.0, 75, 0, ("Fungal Growth",)
    ),
    AbilitySpec(25, "Abduct", "unit_enemy", 2067, (499,), 9.0, 75, 0, ("Abduct",)),
    AbilitySpec(
        26, "BlindingCloud", "point", 2063, (499,), 10.0, 100, 0, ("Blinding Cloud",)
    ),
    AbilitySpec(
        27, "ParasiticBomb", "unit_enemy", 2542, (499,), 8.0, 125, 0, ("Parasitic Bomb",)
    ),
    # v2.5 extended abilities (indices 28..30; legacy 28-ability bundles remain valid).
    AbilitySpec(
        28, "Revelation", "point", 2146, (495,), 9.0, 25, 0, ("Revelation",)
    ),
    AbilitySpec(
        29,
        "NeuralParasite",
        "unit_enemy",
        249,
        (111, 127),
        9.0,
        100,
        0,
        ("Neural Parasite",),
    ),
    AbilitySpec(
        30, "Repair", "unit_ally", 316, (45,), 1.0, 0, 0, ("Repair",)
    ),
    # v3.0 full-SC2 transport, caster, morph, and tactical-structure abilities (indices 31..55).
    AbilitySpec(
        31,
        "TransportLoad",
        "unit_ally",
        3668,
        (54, 81, 893, 24, 95, 142),
        6.0,
        0,
        0,
        ("Load",),
    ),
    AbilitySpec(
        32,
        "TransportUnloadAllAt",
        "point",
        3669,
        (54, 81, 893, 24, 95, 142),
        6.0,
        0,
        0,
        ("Unload All", "Unload"),
    ),
    AbilitySpec(
        33,
        "TransportUnloadSelf",
        "self",
        3664,
        (54, 81, 893, 24, 95, 142),
        0.0,
        0,
        0,
        (),
    ),
    AbilitySpec(
        34, "WarpPrismPhasing", "self", 1528, (81,), 0.0, 0, 0, ("Phasing Mode",)
    ),
    AbilitySpec(
        35, "WarpPrismTransport", "self", 1530, (136,), 0.0, 0, 0, ("Transport Mode",)
    ),
    AbilitySpec(
        36, "BunkerSalvage", "self", 32, (24,), 0.0, 0, 0, ("Salvage",)
    ),
    AbilitySpec(
        37,
        "InterferenceMatrix",
        "unit_enemy",
        3747,
        (56,),
        9.0,
        75,
        0,
        ("Interference Matrix",),
        "Base75689 drift",
    ),
    AbilitySpec(
        38,
        "AntiArmorMissile",
        "unit_enemy",
        3753,
        (56,),
        10.0,
        75,
        0,
        ("Anti-Armor Missile",),
        "Base75689 drift",
    ),
    AbilitySpec(
        39, "AutoTurret", "point", 1764, (56,), 2.0, 50, 0, ("Auto-Turret",)
    ),
    AbilitySpec(
        40, "TacNukeStrike", "point", 1622, (50,), 12.0, 0, 0, ("Nuclear Strike",)
    ),
    AbilitySpec(
        41,
        "HallucinateScout",
        "self",
        154,
        (77,),
        0.0,
        75,
        0,
        (
            "Hallucinate Phoenix",
            "Hallucinate Oracle",
            "Hallucinate Warp Prism",
            "Hallucinate Probe",
        ),
    ),
    AbilitySpec(
        42,
        "HallucinateCombat",
        "self",
        146,
        (77,),
        0.0,
        75,
        0,
        (
            "Hallucinate Archon",
            "Hallucinate Colossus",
            "Hallucinate Immortal",
            "Hallucinate Stalker",
            "Hallucinate Zealot",
            "Hallucinate Void Ray",
            "Hallucinate High Templar",
            "Hallucinate Disruptor",
            "Hallucinate Adept",
        ),
    ),
    AbilitySpec(
        43, "StasisWard", "point", 2503, (495,), 4.0, 50, 0, ("Stasis Ward",)
    ),
    AbilitySpec(
        44,
        "NexusRecall",
        "point",
        3757,
        (59, 10),
        500.0,
        50,
        0,
        ("Strategic Recall", "Mass Recall"),
    ),
    AbilitySpec(
        45,
        "BatteryOvercharge",
        "unit_ally",
        4107,
        (59,),
        500.0,
        50,
        0,
        ("Battery Overcharge",),
        "Post-4.10 patch",
    ),
    AbilitySpec(
        46, "ViperConsume", "unit_ally", 2073, (499,), 7.0, 0, 0, ("Consume",)
    ),
    AbilitySpec(
        47, "VikingAssault", "self", 403, (35,), 0.0, 0, 0, ("Assault Mode",)
    ),
    AbilitySpec(
        48, "VikingFighter", "self", 405, (34,), 0.0, 0, 0, ("Fighter Mode",)
    ),
    AbilitySpec(
        49, "YamatoCannon", "unit_enemy", 401, (57,), 10.0, 0, 0, ("Yamato Cannon",)
    ),
    AbilitySpec(
        50, "TacticalJump", "point", 2358, (57,), 500.0, 0, 0, ("Tactical Jump",)
    ),
    AbilitySpec(
        51,
        "PrismaticAlignment",
        "self",
        2393,
        (80,),
        0.0,
        0,
        0,
        ("Prismatic Alignment",),
    ),
    AbilitySpec(
        52, "CausticSpray", "unit_enemy", 2324, (112,), 6.0, 0, 0, ("Caustic Spray",)
    ),
    AbilitySpec(
        53, "MergeArchon", "self", 1766, (75, 76), 0.0, 0, 0, ("Merge Archon",)
    ),
    AbilitySpec(
        54,
        "ThorModeToggle",
        "self",
        2362,
        (52, 691),
        0.0,
        0,
        0,
        ("High Impact Payload", "Explosive Payload"),
    ),
    AbilitySpec(
        55,
        "SpawnLocusts",
        "point",
        2704,
        (494, 493),
        13.0,
        0,
        0,
        ("Spawn Locusts",),
    ),
)
LEGACY_NUM_ABILITIES = 28
V2_NUM_ABILITIES = 31
NUM_ABILITIES = len(ABILITIES)
assert NUM_ABILITIES == 56
ABILITY_BY_NAME: dict[str, AbilitySpec] = {a.name: a for a in ABILITIES}
TIMELINE_TO_ABILITY: dict[str, AbilitySpec] = {
    tname: a for a in ABILITIES for tname in a.timeline_names
}
AOE_ABILITY_INDICES: frozenset[int] = frozenset({8, 11, 17, 19, 22, 24, 26, 38, 40, 43})

# Approximate single-shot damage and max EHP (HP+shield) for causal v3 overkill slot 16.
APPROX_SHOT_DAMAGE: dict[int, float] = {
    4: 20.0, 9: 20.0, 23: 20.0, 24: 24.0, 31: 18.0, 32: 40.0, 33: 15.0,
    34: 12.0, 35: 20.0, 45: 5.0, 48: 6.0, 49: 8.0, 50: 10.0, 51: 10.0,
    52: 30.0, 53: 8.0, 55: 24.0, 57: 8.0, 66: 20.0, 73: 16.0, 74: 13.0,
    75: 4.0, 76: 45.0, 77: 6.0, 78: 10.0, 79: 40.0, 80: 12.0, 83: 20.0,
    84: 5.0, 98: 25.0, 99: 15.0, 104: 5.0, 105: 5.0, 107: 12.0, 108: 9.0,
    109: 35.0, 110: 16.0, 112: 14.0, 114: 20.0, 126: 8.0, 130: 40.0,
    141: 25.0, 311: 10.0, 484: 18.0, 495: 15.0, 496: 40.0, 500: 125.0,
    503: 20.0, 688: 16.0, 689: 10.0, 691: 40.0, 692: 18.0, 734: 75.0,
}
APPROX_MAX_EHP: dict[int, float] = {
    4: 350.0, 9: 30.0, 10: 700.0, 18: 1500.0, 19: 400.0, 23: 250.0, 24: 400.0,
    25: 200.0, 31: 150.0, 32: 175.0, 33: 175.0, 34: 135.0, 35: 135.0, 45: 45.0,
    47: 400.0, 48: 55.0, 49: 60.0, 50: 100.0, 51: 125.0, 52: 400.0, 53: 90.0,
    54: 150.0, 55: 140.0, 56: 140.0, 57: 550.0, 59: 2000.0, 60: 400.0, 66: 300.0,
    73: 150.0, 74: 160.0, 75: 80.0, 76: 120.0, 77: 80.0, 78: 180.0, 79: 450.0,
    80: 250.0, 81: 180.0, 82: 60.0, 83: 300.0, 84: 40.0, 85: 80.0, 86: 1500.0,
    95: 850.0, 98: 300.0, 99: 400.0, 100: 2000.0, 101: 2500.0, 104: 40.0,
    105: 35.0, 106: 200.0, 107: 90.0, 108: 120.0, 109: 500.0, 110: 145.0,
    111: 90.0, 112: 200.0, 114: 225.0, 126: 175.0, 129: 200.0, 130: 1500.0,
    132: 1500.0, 136: 180.0, 141: 360.0, 142: 300.0, 311: 140.0, 484: 135.0,
    489: 50.0, 494: 160.0, 495: 160.0, 496: 300.0, 498: 90.0, 499: 150.0,
    500: 90.0, 502: 200.0, 503: 200.0, 688: 120.0, 689: 180.0, 691: 400.0,
    692: 130.0, 694: 200.0, 732: 30.0, 734: 180.0, 893: 200.0, 1910: 300.0,
}


def approx_shot_damage(unit_id: int) -> float:
    return APPROX_SHOT_DAMAGE.get(unit_id, 12.0)


def approx_max_ehp(unit_id: int) -> float:
    return APPROX_MAX_EHP.get(unit_id, 120.0)

# Calibrated P(Cast | Act-13) thresholds keyed by canonical Base75689 API ability ID string.
# Grounded in validation_combat.npz NoPrevCast quantiles and live .pb frame calibration so
# decoupled 2-stage decoding fires authentic pro spells without T=0.0 argmax suppression.
DEFAULT_SPELL_THRESHOLDS: dict[str, float] = {
    "3675": 0.065,  # Stimpack
    "388": 0.28,  # SiegeMode
    "390": 0.55,  # Unsiege (high so active tanks do not unsiege while shelling in reach)
    "3661": 0.08,  # BurrowDown
    "3662": 0.55,  # BurrowUp
    "2558": 0.35,  # LiberatorAG
    "2560": 0.35,  # LiberatorAA
    "2116": 0.10,  # MedivacBoost
    "1628": 0.14,  # EMP
    "2714": 0.12,  # Snipe
    "3676": 0.045,  # CloakOn
    "2588": 0.035,  # KD8Charge
    "2350": 0.022,  # LockOn
    "3687": 0.22,  # Blink (calibrated for HP-gated Stage-2 Stalker selectivity)
    "2544": 0.032,  # AdeptShade
    "1526": 0.11,  # ForceField
    "76": 0.055,  # GuardianShield
    "1036": 0.16,  # PsiStorm
    "140": 0.025,  # Feedback
    "2346": 0.20,  # PurificationNova
    "173": 0.065,  # GravitonBeam
    "2375": 0.035,  # PulsarBeamOn
    "2338": 0.18,  # CorrosiveBile
    "1664": 0.010,  # Transfuse (guarded live by injured bio ally + energy >= 50)
    "74": 0.14,  # FungalGrowth
    "2067": 0.12,  # Abduct
    "2063": 0.025,  # BlindingCloud
    "2542": 0.12,  # ParasiticBomb
    "2146": 0.04,  # Revelation
    "249": 0.10,  # NeuralParasite
    "316": 0.05,  # Repair
    # v3.0 extended spell/transport/morph thresholds
    "3668": 0.12,  # TransportLoad
    "3669": 0.12,  # TransportUnloadAllAt
    "3664": 0.12,  # TransportUnloadSelf
    "1528": 0.14,  # WarpPrismPhasing
    "1530": 0.25,  # WarpPrismTransport
    "32": 0.30,  # BunkerSalvage
    "3747": 0.14,  # InterferenceMatrix
    "3753": 0.14,  # AntiArmorMissile
    "1764": 0.14,  # AutoTurret
    "1622": 0.20,  # TacNukeStrike
    "154": 0.10,  # HallucinateScout
    "146": 0.12,  # HallucinateCombat
    "2503": 0.12,  # StasisWard
    "3757": 0.25,  # NexusRecall
    "4107": 0.15,  # BatteryOvercharge
    "2073": 0.15,  # ViperConsume
    "403": 0.22,  # VikingAssault
    "405": 0.22,  # VikingFighter
    "401": 0.15,  # YamatoCannon
    "2358": 0.25,  # TacticalJump
    "2393": 0.10,  # PrismaticAlignment
    "2324": 0.15,  # CausticSpray
    "1766": 0.25,  # MergeArchon
    "2362": 0.25,  # ThorModeToggle
    "2704": 0.10,  # SpawnLocusts
}


def unit_idx(unit_id: int) -> int:
    return UNIT_ID_TO_IDX.get(unit_id, 0)


def unit_spec(unit_id: int) -> UnitSpec:
    return UNIT_SPEC_BY_ID.get(unit_id, UNIT_SPECS[0])


def effective_reach(actor_id: int, target_id: int) -> float:
    """Weapon reach of actor_id against target_id (Colossus is hit by both ground and air)."""
    a = unit_spec(actor_id)
    t = unit_spec(target_id)
    if target_id == 4:
        return max(a.ground_range, a.air_range)
    return a.air_range if t.is_air else a.ground_range


def local_frame(ax: float, ay: float, nx: float, ny: float) -> tuple[float, float]:
    """Unit forward axis (ux, uy) from actor toward nearest enemy; left axis is (-uy, ux)."""
    dx, dy = nx - ax, ny - ay
    d = math.hypot(dx, dy)
    if d > 1e-5:
        return dx / d, dy / d
    return 1.0, 0.0


def project_local(
    px: float, py: float, ax: float, ay: float, ux: float, uy: float
) -> tuple[float, float]:
    dx, dy = px - ax, py - ay
    return dx * ux + dy * uy, -dx * uy + dy * ux


def compute_circular_dispersion(
    origin_x: float,
    origin_y: float,
    points: list[tuple[float, float]],
) -> float:
    """Rotation-invariant circular dispersion `1 - R` in `[0, 1]` (1:1 with Rust `pro_policy.rs`).

    Returns `0.0` if fewer than 2 points lie at distance >= 0.25 from `(origin_x, origin_y)`.
    """
    sx = 0.0
    sy = 0.0
    n = 0
    for px, py in points:
        dx = px - origin_x
        dy = py - origin_y
        d = math.hypot(dx, dy)
        if d >= 0.25:
            sx += dx / d
            sy += dy / d
            n += 1
    if n < 2:
        return 0.0
    r = math.hypot(sx / n, sy / n)
    return max(0.0, min(1.0, 1.0 - r))


def decode_move_world(
    cos_raw: float,
    sin_raw: float,
    log_stride_raw: float,
    ux: float,
    uy: float,
) -> tuple[float, float, float]:
    """Convert raw move_params logits into world-space (dx, dy, stride)."""
    norm = math.hypot(cos_raw, sin_raw)
    if norm > 1e-6:
        ca, sa = cos_raw / norm, sin_raw / norm
    else:
        ca, sa = 1.0, 0.0
    stride = min(20.0, max(1.0, math.expm1(max(0.0, min(4.0, log_stride_raw)))))
    wdx = (ca * ux - sa * uy) * stride
    wdy = (ca * uy + sa * ux) * stride
    return wdx, wdy, stride


def classify_move_action(along: float, across: float, dist: float) -> int:
    """Map a move click vector in local enemy-axis coordinates to one of the 5 Move families."""
    if dist <= 1e-5:
        return ACTION_TO_IDX["MoveBackShort"]
    cos = along / dist
    if cos >= 0.5:
        return ACTION_TO_IDX["MoveForward"]
    if cos <= -0.5:
        return (
            ACTION_TO_IDX["MoveBackShort"]
            if dist < 5.0
            else ACTION_TO_IDX["MoveBackRetreat"]
        )
    return ACTION_TO_IDX["MoveLeft"] if across >= 0.0 else ACTION_TO_IDX["MoveRight"]


def schema_metadata() -> dict[str, Any]:
    """Static metadata block embedded inside exported `pro_combat_v2.json` files."""
    return {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "races": list(RACES),
        "matchups": list(MATCHUPS),
        "engagement_radius": ENGAGEMENT_RADIUS,
        "k_enemies": K_ENEMIES,
        "k_allies": K_ALLIES,
        "ln_eps": LN_EPS,
        "actions": list(ACTION_FAMILIES),
        "prev_vocab_size": PREV_VOCAB_SIZE,
        "prev_history_len": PREV_HISTORY_LEN,
        "actor_feat_dim": ACTOR_FEAT_DIM,
        "enemy_feat_dim": ENEMY_FEAT_DIM,
        "ally_feat_dim": ALLY_FEAT_DIM,
        "actor_live_cols": list(ACTOR_LIVE_COLS),
        "enemy_live_cols": list(ENEMY_LIVE_COLS),
        "ally_live_cols": list(ALLY_LIVE_COLS),
        "unit_ids": list(UNIT_IDS),
        "unit_props": [
            [
                u.ground_range,
                u.air_range,
                u.speed_faster,
                u.value_k,
                int(u.is_air),
                int(u.is_worker),
                int(u.is_caster_or_splash),
                int(u.is_structure),
            ]
            for u in UNIT_SPECS
        ],
        "race_upgrade_ids": {r: list(ids) for r, ids in RACE_UPGRADE_IDS.items()},
        "abilities": [
            {
                "index": a.index,
                "name": a.name,
                "target_kind": a.target_kind,
                "base75689_api_id": a.base75689_api_id,
                "actor_unit_ids": list(a.actor_unit_ids),
                "cast_range": a.cast_range,
                "energy_cost": a.energy_cost,
                "upgrade_id": a.upgrade_id,
            }
            for a in ABILITIES
        ],
        "worker_actions": list(WORKER_ACTIONS),
        "worker_feat_dim": WORKER_FEAT_DIM,
        "worker_v2_actions": list(WORKER_V2_ACTIONS),
        "worker_v2_feat_dim": WORKER_V2_FEAT_DIM,
        "worker_v2_live_cols": list(WORKER_V2_LIVE_COLS),
        "dims": {
            "unit_emb": UNIT_EMB_DIM,
            "prev_emb": PREV_EMB_DIM,
            "enemy_hidden": ENEMY_HIDDEN_DIM,
            "ally_hidden": ALLY_HIDDEN_DIM,
            "fusion_in": FUSION_IN_DIM,
            "backbone": BACKBONE_DIM,
            "head_hidden": HEAD_HIDDEN_DIM,
            "worker_hidden": WORKER_HIDDEN_DIM,
            "worker_v2_hidden1": WORKER_V2_HIDDEN1_DIM,
            "worker_v2_hidden2": WORKER_V2_HIDDEN2_DIM,
        },
    }


def _linear(x: np.ndarray, layer: dict[str, Any]) -> np.ndarray:
    w = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    return x @ w.T + b


def _layernorm(x: np.ndarray, layer: dict[str, Any], eps: float = LN_EPS) -> np.ndarray:
    g = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    mean = x.mean(axis=-1, keepdims=True)
    var = ((x - mean) ** 2).mean(axis=-1, keepdims=True)
    return (x - mean) / np.sqrt(var + eps) * g + b


def _relu(x: np.ndarray) -> np.ndarray:
    return np.maximum(x, 0.0)


def reference_forward(
    bundle: dict[str, Any],
    race_idx: int,
    actor_kind_idx: int,
    prev_orders: list[int] | tuple[int, ...],
    actor_feats: list[float] | np.ndarray,
    enemy_kind_idx: list[int] | np.ndarray,
    enemy_mask: list[float] | np.ndarray,
    enemy_feats: list[list[float]] | np.ndarray,
    ally_kind_idx: list[int] | np.ndarray,
    ally_mask: list[float] | np.ndarray,
    ally_feats: list[list[float]] | np.ndarray,
    *,
    apply_calibration: bool = False,
) -> dict[str, list[float]]:
    """Pure-NumPy single-example reference forward pass matching Rust bit-for-bit (<1e-5)."""
    weights = bundle["weights"]
    unit_emb = np.asarray(weights["unit_emb"], dtype=np.float32)
    prev_emb = np.asarray(weights["prev_emb"], dtype=np.float32)

    a_vec = np.asarray(actor_feats, dtype=np.float32)
    e_idx = np.asarray(enemy_kind_idx, dtype=np.int64)
    e_msk = np.asarray(enemy_mask, dtype=np.float32)
    e_ft = np.asarray(enemy_feats, dtype=np.float32)
    f_idx = np.asarray(ally_kind_idx, dtype=np.int64)
    f_msk = np.asarray(ally_mask, dtype=np.float32)
    f_ft = np.asarray(ally_feats, dtype=np.float32)

    # Enemy encoder: (K_ENEMIES, 16 + 16) -> 48 -> 48
    e_in = np.concatenate([unit_emb[e_idx], e_ft], axis=-1)
    e1 = _relu(_linear(e_in, weights["enemy_fc1"]))
    e2 = _relu(_linear(e1, weights["enemy_fc2"])) * e_msk[:, None]
    e_count = float(e_msk.sum())
    if e_count > 0.0:
        e_mean = e2.sum(axis=0) / e_count
        e_masked_max = np.where(e_msk[:, None] > 0.5, e2, -1e9)
        e_max = e_masked_max.max(axis=0)
    else:
        e_mean = np.zeros(ENEMY_HIDDEN_DIM, dtype=np.float32)
        e_max = np.zeros(ENEMY_HIDDEN_DIM, dtype=np.float32)

    # Ally encoder: (K_ALLIES, 16 + 9) -> 32
    f_in = np.concatenate([unit_emb[f_idx], f_ft], axis=-1)
    a1 = _relu(_linear(f_in, weights["ally_fc1"])) * f_msk[:, None]
    a_count = float(f_msk.sum())
    if a_count > 0.0:
        a_mean = a1.sum(axis=0) / a_count
        a_masked_max = np.where(f_msk[:, None] > 0.5, a1, -1e9)
        a_max = a_masked_max.max(axis=0)
    else:
        a_mean = np.zeros(ALLY_HIDDEN_DIM, dtype=np.float32)
        a_max = np.zeros(ALLY_HIDDEN_DIM, dtype=np.float32)

    # Fusion backbone
    p_vecs = [prev_emb[int(p)] for p in prev_orders]
    fused = np.concatenate(
        [unit_emb[int(actor_kind_idx)], *p_vecs, a_vec, e_max, e_mean, a_max, a_mean],
        axis=0,
    )
    h0 = _relu(_layernorm(_linear(fused, weights["fc0"]), weights["ln0"]))
    h1 = _relu(_layernorm(_linear(h0, weights["fc1"]) + h0, weights["ln1"]))
    h2 = _relu(_linear(h1, weights["fc2"]))

    # 4 heads
    act_logits = _linear(h2, weights["action_heads"][race_idx]).astype(np.float32)
    if apply_calibration and "calibration" in bundle:
        cal = bundle["calibration"][RACES[race_idx]]
        act_logits = act_logits.copy()
        act_logits[0] += float(cal.get("noop_bias", 0.0))
        cast_bias = float(cal.get("cast_bias", 0.0))
        if cast_bias != 0.0:
            act_logits[11] += cast_bias
            act_logits[12] += cast_bias
            act_logits[13] += cast_bias
        temp = max(float(cal.get("temperature", 1.0)), 1e-4)
        act_logits = act_logits / temp

    move_params = _linear(h2, weights["move_heads"][race_idx]).astype(np.float32)

    # Target rank cross-attention over K_ENEMIES
    q = _linear(h2, weights["target_q"])
    k = _linear(e2, weights["target_k"])
    tb = _linear(e2, weights["target_b"]).squeeze(-1)
    scale = 1.0 / math.sqrt(ENEMY_HIDDEN_DIM)
    tgt_logits = (k @ q) * scale + tb
    tgt_logits = np.where(e_msk > 0.5, tgt_logits, -1e9).astype(np.float32)

    abil_logits = _linear(h2, weights["ability_head"]).astype(np.float32)
    return {
        "action_logits": act_logits.tolist(),
        "move_params": move_params.tolist(),
        "target_logits": tgt_logits.tolist(),
        "ability_logits": abil_logits.tolist(),
    }


def _softmax_1d(x: np.ndarray) -> np.ndarray:
    z = x - float(np.max(x))
    e = np.exp(z)
    return e / float(np.sum(e))


def reference_q_critic_from_h2(
    bundle: dict[str, Any],
    race_idx: int,
    h2: np.ndarray,
) -> tuple[list[float], float | None] | None:
    """Pure-NumPy forward pass for optional `q_critic` head from post-ReLU h2 (128d)."""
    qc = bundle.get("q_critic")
    if qc is None:
        return None
    n_bins = int(qc["n_bins"])
    v_min = float(qc["v_min"])
    v_max = float(qc["v_max"])
    loop_steps = int(qc.get("loop_steps", 1))
    head = qc["heads"][race_idx]

    x_inj = _relu(_linear(h2, head["fc1"]))
    h_q = x_inj
    if (
        head.get("loop_ln") is not None
        and head.get("loop_fc1") is not None
        and head.get("loop_fc2") is not None
        and loop_steps >= 1
    ):
        for _ in range(loop_steps):
            u = _layernorm(h_q + x_inj, head["loop_ln"])
            h_q = h_q + _linear(_relu(_linear(u, head["loop_fc1"])), head["loop_fc2"])
    q_raw = _linear(h_q, head["q_bins"]).astype(np.float32)
    if n_bins == 1:
        q_vals = q_raw.tolist()
    else:
        dz = (v_max - v_min) / float(n_bins)
        z = np.asarray([v_min + (i + 0.5) * dz for i in range(n_bins)], dtype=np.float32)
        q_mat = q_raw.reshape(NUM_ACTIONS, n_bins)
        q_vals = [float(np.dot(_softmax_1d(q_mat[a]), z)) for a in range(NUM_ACTIONS)]

    v_val: float | None = None
    if head.get("v_bins") is not None:
        v_raw = _linear(h_q, head["v_bins"]).astype(np.float32)
        if n_bins == 1:
            v_val = float(v_raw[0])
        else:
            dz = (v_max - v_min) / float(n_bins)
            z = np.asarray([v_min + (i + 0.5) * dz for i in range(n_bins)], dtype=np.float32)
            v_val = float(np.dot(_softmax_1d(v_raw), z))
    return q_vals, v_val


def reference_q_forward(
    bundle: dict[str, Any],
    race_idx: int,
    actor_kind_idx: int,
    prev_orders: list[int] | tuple[int, ...],
    actor_feats: list[float] | np.ndarray,
    enemy_kind_idx: list[int] | np.ndarray,
    enemy_mask: list[float] | np.ndarray,
    enemy_feats: list[list[float]] | np.ndarray,
    ally_kind_idx: list[int] | np.ndarray,
    ally_mask: list[float] | np.ndarray,
    ally_feats: list[list[float]] | np.ndarray,
) -> tuple[list[float], float | None] | None:
    """Compute exact (q_values[14], v_value) from raw inputs matching Rust bit-for-bit."""
    if bundle.get("q_critic") is None:
        return None
    weights = bundle["weights"]
    unit_emb = np.asarray(weights["unit_emb"], dtype=np.float32)
    prev_emb = np.asarray(weights["prev_emb"], dtype=np.float32)

    a_vec = np.asarray(actor_feats, dtype=np.float32)
    e_idx = np.asarray(enemy_kind_idx, dtype=np.int64)
    e_msk = np.asarray(enemy_mask, dtype=np.float32)
    e_ft = np.asarray(enemy_feats, dtype=np.float32)
    f_idx = np.asarray(ally_kind_idx, dtype=np.int64)
    f_msk = np.asarray(ally_mask, dtype=np.float32)
    f_ft = np.asarray(ally_feats, dtype=np.float32)

    e_in = np.concatenate([unit_emb[e_idx], e_ft], axis=-1)
    e1 = _relu(_linear(e_in, weights["enemy_fc1"]))
    e2 = _relu(_linear(e1, weights["enemy_fc2"])) * e_msk[:, None]
    e_count = float(e_msk.sum())
    if e_count > 0.0:
        e_mean = e2.sum(axis=0) / e_count
        e_max = np.where(e_msk[:, None] > 0.5, e2, -1e9).max(axis=0)
    else:
        e_mean = np.zeros(ENEMY_HIDDEN_DIM, dtype=np.float32)
        e_max = np.zeros(ENEMY_HIDDEN_DIM, dtype=np.float32)

    f_in = np.concatenate([unit_emb[f_idx], f_ft], axis=-1)
    a1 = _relu(_linear(f_in, weights["ally_fc1"])) * f_msk[:, None]
    a_count = float(f_msk.sum())
    if a_count > 0.0:
        a_mean = a1.sum(axis=0) / a_count
        a_max = np.where(f_msk[:, None] > 0.5, a1, -1e9).max(axis=0)
    else:
        a_mean = np.zeros(ALLY_HIDDEN_DIM, dtype=np.float32)
        a_max = np.zeros(ALLY_HIDDEN_DIM, dtype=np.float32)

    p_vecs = [prev_emb[int(p)] for p in prev_orders]
    fused = np.concatenate(
        [unit_emb[int(actor_kind_idx)], *p_vecs, a_vec, e_max, e_mean, a_max, a_mean],
        axis=0,
    )
    h0 = _relu(_layernorm(_linear(fused, weights["fc0"]), weights["ln0"]))
    h1 = _relu(_layernorm(_linear(h0, weights["fc1"]) + h0, weights["ln1"]))
    h2 = _relu(_linear(h1, weights["fc2"]))
    return reference_q_critic_from_h2(bundle, race_idx, h2)


def reference_worker_forward(
    bundle: dict[str, Any],
    enemy_kind_idx: int,
    worker_feats: list[float] | np.ndarray,
) -> list[float]:
    """Pure-NumPy forward pass for the optional companion worker-defense MLP."""
    wmod = bundle["worker_policy"]
    unit_emb = np.asarray(bundle["weights"]["unit_emb"], dtype=np.float32)
    x = np.concatenate(
        [unit_emb[int(enemy_kind_idx)], np.asarray(worker_feats, dtype=np.float32)],
        axis=0,
    )
    h1 = _relu(_linear(x, wmod["fc1"]))
    h2 = _relu(_linear(h1, wmod["fc2"]))
    return _linear(h2, wmod["out"]).astype(np.float32).tolist()


def reference_worker_v2_forward(
    bundle: dict[str, Any],
    enemy_kind_idx: int,
    worker_v2_feats: list[float] | np.ndarray,
) -> list[float]:
    """Pure-NumPy forward pass for optional worker_policy_v2 (30d + 16d emb -> 96 -> 64 -> 7)."""
    wmod = bundle["worker_policy_v2"]
    unit_emb = np.asarray(bundle["weights"]["unit_emb"], dtype=np.float32)
    feats = np.asarray(worker_v2_feats, dtype=np.float32)
    if feats.shape != (WORKER_V2_FEAT_DIM,):
        raise ValueError(
            f"worker_v2_feats shape {feats.shape} != ({WORKER_V2_FEAT_DIM},)"
        )
    x = np.concatenate([unit_emb[int(enemy_kind_idx)], feats], axis=0)
    h1 = _relu(_linear(x, wmod["fc1"]))
    h2 = _relu(_linear(h1, wmod["fc2"]))
    return _linear(h2, wmod["out"]).astype(np.float32).tolist()


def validate_bundle(bundle: dict[str, Any]) -> None:
    """Validate structure and tensor shapes of an exported `pro_combat_v2.json` bundle."""
    if bundle.get("schema") != SCHEMA_VERSION or bundle.get("name") != SCHEMA_NAME:
        raise ValueError("unexpected pro-combat-v2 schema header")
    if tuple(bundle.get("actions", ())) != ACTION_FAMILIES:
        raise ValueError("action family mismatch")
    bundle_unit_ids = tuple(bundle.get("unit_ids", ()))
    n_u = len(bundle_unit_ids)
    if not (LEGACY_UNIT_VOCAB_SIZE <= n_u <= UNIT_VOCAB_SIZE) or bundle_unit_ids != UNIT_IDS[:n_u]:
        raise ValueError("unit_ids vocabulary mismatch")
    if len(bundle.get("unit_props", ())) != n_u:
        raise ValueError("unit_props length mismatch with unit_ids")
    w = bundle["weights"]
    expected = {
        "unit_emb": (n_u, UNIT_EMB_DIM),
        "prev_emb": (PREV_VOCAB_SIZE, PREV_EMB_DIM),
    }
    for key, shape in expected.items():
        arr = np.asarray(w[key])
        if arr.shape != shape:
            raise ValueError(f"{key} shape {arr.shape} != {shape}")
    if len(w["action_heads"]) != 3 or len(w["move_heads"]) != 3:
        raise ValueError("expected 3 race heads")
    n_ab_meta = len(bundle.get("abilities", ()))
    n_ab_head = len(w["ability_head"]["b"])
    if n_ab_meta != n_ab_head or not (LEGACY_NUM_ABILITIES <= n_ab_head <= NUM_ABILITIES):
        raise ValueError(
            f"ability_head length {n_ab_head} mismatch with abilities metadata {n_ab_meta}"
        )
    if "spell_thresholds" in bundle:
        st = bundle["spell_thresholds"]
        if not isinstance(st, dict):
            raise ValueError("spell_thresholds must be an object")
        for k, v in st.items():
            if not isinstance(k, str) or not k.isdigit():
                raise ValueError(f"invalid spell_thresholds key: {k!r}")
            fv = float(v)
            if not (0.0 <= fv <= 1.0):
                raise ValueError(f"spell_thresholds[{k}] out of [0, 1]: {fv}")
    if "worker_policy_v2" in bundle:
        wp2 = bundle["worker_policy_v2"]
        fc1_w = np.asarray(wp2["fc1"]["w"])
        fc2_w = np.asarray(wp2["fc2"]["w"])
        out_w = np.asarray(wp2["out"]["w"])
        in_dim = UNIT_EMB_DIM + WORKER_V2_FEAT_DIM
        if fc1_w.shape != (WORKER_V2_HIDDEN1_DIM, in_dim):
            raise ValueError(f"worker_policy_v2.fc1.w shape {fc1_w.shape}")
        if fc2_w.shape != (WORKER_V2_HIDDEN2_DIM, WORKER_V2_HIDDEN1_DIM):
            raise ValueError(f"worker_policy_v2.fc2.w shape {fc2_w.shape}")
        if out_w.shape != (NUM_WORKER_V2_ACTIONS, WORKER_V2_HIDDEN2_DIM):
            raise ValueError(f"worker_policy_v2.out.w shape {out_w.shape}")
    if bundle.get("q_critic") is not None:
        qc = bundle["q_critic"]
        h_dim = int(qc.get("hidden_dim", 0))
        if h_dim < 1:
            raise ValueError(f"q_critic.hidden_dim must be >= 1, got {h_dim}")
        n_bins = int(qc.get("n_bins", 0))
        if n_bins < 1:
            raise ValueError(f"q_critic.n_bins must be >= 1, got {n_bins}")
        v_min = float(qc["v_min"])
        v_max = float(qc["v_max"])
        if not (math.isfinite(v_min) and math.isfinite(v_max) and v_min < v_max):
            raise ValueError(f"q_critic invalid support [{v_min}, {v_max}]")
        heads = qc.get("heads", ())
        if len(heads) != 3:
            raise ValueError(f"q_critic.heads length {len(heads)} != 3")
        loop_steps_raw = qc.get("loop_steps", 1)
        if isinstance(loop_steps_raw, bool) or not isinstance(loop_steps_raw, int) or loop_steps_raw < 1:
            raise ValueError(f"q_critic.loop_steps must be int >= 1, got {loop_steps_raw!r}")
        loop_mid_raw = qc.get("loop_mid_dim")
        if loop_mid_raw is not None and (
            isinstance(loop_mid_raw, bool) or not isinstance(loop_mid_raw, int) or loop_mid_raw < 1
        ):
            raise ValueError(f"q_critic.loop_mid_dim must be int >= 1, got {loop_mid_raw!r}")
        for r_i, head in enumerate(heads):
            fc1_w = np.asarray(head["fc1"]["w"])
            fc1_b = np.asarray(head["fc1"]["b"])
            q_w = np.asarray(head["q_bins"]["w"])
            q_b = np.asarray(head["q_bins"]["b"])
            if fc1_w.shape != (h_dim, HEAD_HIDDEN_DIM) or fc1_b.shape != (h_dim,):
                raise ValueError(f"q_critic.heads[{r_i}].fc1 shape {fc1_w.shape}/{fc1_b.shape}")
            if q_w.shape != (NUM_ACTIONS * n_bins, h_dim) or q_b.shape != (NUM_ACTIONS * n_bins,):
                raise ValueError(f"q_critic.heads[{r_i}].q_bins shape {q_w.shape}/{q_b.shape}")
            if head.get("v_bins") is not None:
                v_w = np.asarray(head["v_bins"]["w"])
                v_b = np.asarray(head["v_bins"]["b"])
                if v_w.shape != (n_bins, h_dim) or v_b.shape != (n_bins,):
                    raise ValueError(f"q_critic.heads[{r_i}].v_bins shape {v_w.shape}/{v_b.shape}")
            loop_parts = (head.get("loop_ln"), head.get("loop_fc1"), head.get("loop_fc2"))
            if any(p is not None for p in loop_parts):
                if not all(p is not None for p in loop_parts):
                    raise ValueError(
                        f"q_critic.heads[{r_i}] must define all of loop_ln, loop_fc1, loop_fc2"
                    )
                ln_w = np.asarray(head["loop_ln"]["w"])
                ln_b = np.asarray(head["loop_ln"]["b"])
                if ln_w.shape != (h_dim,) or ln_b.shape != (h_dim,):
                    raise ValueError(f"q_critic.heads[{r_i}].loop_ln shape {ln_w.shape}/{ln_b.shape}")
                l1_w = np.asarray(head["loop_fc1"]["w"])
                l1_b = np.asarray(head["loop_fc1"]["b"])
                l2_w = np.asarray(head["loop_fc2"]["w"])
                l2_b = np.asarray(head["loop_fc2"]["b"])
                mid_dim = int(loop_mid_raw) if loop_mid_raw is not None else int(l1_b.shape[0])
                if mid_dim < 1:
                    raise ValueError(f"q_critic.heads[{r_i}] loop mid_dim < 1")
                if l1_w.shape != (mid_dim, h_dim) or l1_b.shape != (mid_dim,):
                    raise ValueError(f"q_critic.heads[{r_i}].loop_fc1 shape {l1_w.shape}/{l1_b.shape}")
                if l2_w.shape != (h_dim, mid_dim) or l2_b.shape != (h_dim,):
                    raise ValueError(f"q_critic.heads[{r_i}].loop_fc2 shape {l2_w.shape}/{l2_b.shape}")
    if bundle.get("q_rerank") is not None:
        qr = bundle["q_rerank"]
        beta = float(qr["beta"])
        if not (math.isfinite(beta) and beta >= 0.0):
            raise ValueError(f"q_rerank.beta must be finite >= 0, got {qr['beta']}")
        if not (0.0 <= float(qr["min_pro_prob"]) <= 1.0):
            raise ValueError(f"q_rerank.min_pro_prob out of [0,1]: {qr['min_pro_prob']}")
        if float(qr["q_clip"]) <= 0.0:
            raise ValueError(f"q_rerank.q_clip must be > 0, got {qr['q_clip']}")
        if not isinstance(qr["active_only"], bool):
            raise ValueError("q_rerank.active_only must be bool")
        if qr.get("beta_by_race") is not None:
            bbr = qr["beta_by_race"]
            if not isinstance(bbr, (list, tuple)) or len(bbr) != 3:
                raise ValueError(f"q_rerank.beta_by_race must be list of 3 floats, got {bbr!r}")
            for r_i, val in enumerate(bbr):
                if isinstance(val, bool) or not isinstance(val, (int, float)):
                    raise TypeError(f"q_rerank.beta_by_race[{r_i}] must be numeric, got {val!r}")
                fv = float(val)
                if not (math.isfinite(fv) and fv >= 0.0):
                    raise ValueError(f"q_rerank.beta_by_race[{r_i}] must be finite >= 0, got {val!r}")


def load_bundle(path: Path) -> dict[str, Any]:
    data = json.loads(path.read_bytes())
    validate_bundle(data)
    return data
