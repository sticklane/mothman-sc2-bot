"""Extract 5-second (112-loop) Hierarchical Macro Meta-Controller dataset (Iter 8C).

Extracts leak-free fog-of-war-only macro state transitions (D = 48 features),
privileged ROA-Star opponent posture + hidden-threat targets (5 postures + 2 binary
threats), causal 30s macro intent labels (7 discrete intents), and per-step + terminal
IQL transition rewards from:
  1. Verified pro corpus (`orders.gz` + `battles.json`), strictly split via `splits.json`
     (`train` and `validation` ONLY; refuses `test` and excludes `RESERVED`).
  2. External AI Arena ladder corpus (`archetypes.json` `prod_aiarena` / `aiarena_*`
     replays), split strictly by opponent holdout + timestamp cutoff.
"""

from __future__ import annotations

import argparse
import bisect
import gzip
import hashlib
import json
import math
import os
import sys
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

STEP_LOOPS: int = 112          # 5.0 seconds at Faster (22.4 loops/sec)
HORIZON_30S_LOOPS: int = 672   # 30.0 seconds causal intent / rolling delta window
THREAT_60S_LOOPS: int = 1344   # 60.0 seconds privileged ROA-Star / research / endgame lookahead
COMP_90S_LOOPS: int = 2016     # 90.0 seconds causal composition counter lookahead
MIN_GAME_LOOPS: int = 2688     # >= 2.0 minutes to carry meaningful macro decisions
ENDGAME_TICK_12M: int = 16128  # 12:00 endgame head supervision threshold
ENDGAME_TICK_15M: int = 20160  # 15:00 endgame oversampling / late-flag threshold
FOG_SIGHT_RADIUS: float = 11.5
MOBILE_MEMORY_LOOPS: int = 672
NAT_ABSENT_MIN_TICK: int = 3696       # 2:45 at 22.4 loops/sec
NAT_PRESENT_MAX_TICK: int = 5376      # 4:00 (strictly below 4:30 1-base cutoff)
NAT_OUTSIDE_MAIN_DIST: float = 10.0   # enemy TownHall >= 10t from opp main proves natural
NAT_SCOUT_FALLBACK_RADIUS: float = 34.0  # covers [23, 32]t natural ring + 11.5t sight

MACRO_FEATURE_NAMES: tuple[str, ...] = (
    # Matchup & profile (7: 0..6)
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "is_rush_profile",
    # Clock & economy (12: 7..18)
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
    # Own military & flow (8: 19..26)
    "army_val_k",
    "aa_frac",
    "detectors_cnt",
    "upgrades_cnt",
    "active_front_val_adv",
    "home_threat_val_k",
    "recent_worker_losses_30s",
    "recent_army_net_30s",
    # Partial-obs opponent & scouting (13: 27..39)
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
    # Rolling 30s deltas (8: 40..47)
    "delta_army_val_30s",
    "delta_bases_30s",
    "delta_seen_enemy_val_30s",
    "past_6m_rush_flag",
    "floating_minerals_flag",
    "supply_block_sec_30s",
    "idle_prod_frac",
    "enemy_harass_at_home_flag",
)
assert len(MACRO_FEATURE_NAMES) == 48

ENDGAME_FEATURE_NAMES: tuple[str, ...] = (
    # Endgame features appended in schema v3 (8: 48..55)
    "map_remaining_res_ratio",
    "worker_supply_share",
    "army_val_per_supply",
    "log_minerals_bank",
    "log_gas_bank",
    "own_static_def_cnt_norm",
    "prod_cap_vs_supply",
    "is_maxed_or_late_flag",
    # Tactical structure & transit-tech features (4: 56..59)
    "own_ground_sustain_static",
    "own_aa_radar_static",
    "seen_enemy_static_fort",
    "seen_enemy_transit_tech",
)
MACRO_FEATURE_NAMES_V3: tuple[str, ...] = MACRO_FEATURE_NAMES + ENDGAME_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V3) == 60

RESEARCH_NAMES: tuple[str, ...] = (
    "core_unit_upgrade",
    "atk_arm_1",
    "atk_arm_2_3",
    "splash_tech",
    "air_aa_tech",
    "detect_tech",
    "hive_t3_tech",
)
COMP_COUNTER_NAMES: tuple[str, ...] = (
    "ghost_emp",
    "viking_aa",
    "widow_mine",
    "ht_storm_archon",
    "warp_prism",
    "baneling",
    "corruptor_aa",
    "viper_ultra",
)
ENDGAME_INTENT_NAMES: tuple[str, ...] = (
    "TRIM_WORKERS",
    "REMAX_INFRA",
    "STATIC_ANCHOR",
    "TECH_SWITCH",
    "STARVE_MAP_SPLIT",
)

COSMETIC_UPGRADE_PREFIXES: tuple[str, ...] = ("GameHeart", "RewardDance", "Spray", "Skin")

CORE_UNIT_UPGRADES: frozenset[str] = frozenset({
    "WarpGateResearch",
    "Stimpack",
    "ShieldWall",
    "BlinkTech",
    "Charge",
    "PunisherGrenades",
    "zerglingmovementspeed",
    "GlialReconstitution",
    "CentrificalHooks",
    "CentrifugalHooks",
    "EvolveMuscularAugments",
    "EvolveGroovedSpines",
    "AdeptPiercingAttack",
    "DrillClaws",
    "HighCapacityBarrels",
    "SmartServos",
    "CycloneLockOnDamageUpgrade",
    "HurricaneThrusters",
    "MedivacCaduceusReactor",
    "InterferenceMatrix",
    "GraviticDrive",
    "overlordspeed",
    "Burrow",
    "TunnelingClaws",
})
SPLASH_UPGRADES: frozenset[str] = frozenset({
    "PsiStormTech",
    "ExtendedThermalLance",
    "LurkerRange",
    "DiggingClaws",
    "EnhancedShockwaves",
    "NeuralParasite",
    "Frenzy",
})
SPLASH_STRUCTURES: frozenset[str] = frozenset({
    "TemplarArchive",
    "RoboticsBay",
    "LurkerDenMP",
    "InfestationPit",
})
AIR_AA_UPGRADES: frozenset[str] = frozenset({
    "LiberatorAGRangeUpgrade",
    "BansheeSpeed",
    "PhoenixRangeUpgrade",
    "VoidRaySpeedUpgrade",
    "TempestGroundAttackUpgrade",
    "BattlecruiserEnableSpecializations",
    "HiSecAutoTracking",
})
DETECT_UPGRADES: frozenset[str] = frozenset({
    "ObserverGraviticBooster",
    "BansheeCloak",
    "PersonalCloaking",
    "DarkTemplarBlinkUpgrade",
})
HIVE_T3_UPGRADES: frozenset[str] = frozenset({
    "zerglingattackspeed",
    "ChitinousPlating",
    "AnabolicSynthesis",
    "TerranBuildingArmor",
})
HIVE_T3_STRUCTURES: frozenset[str] = frozenset({
    "Hive",
    "GreaterSpire",
    "UltraliskCavern",
    "FleetBeacon",
    "FusionCore",
    "GhostAcademy",
})
HIGH_TIER_SWITCH_UNITS: frozenset[str] = frozenset({
    "Ghost",
    "VikingFighter",
    "VikingAssault",
    "Battlecruiser",
    "HighTemplar",
    "Archon",
    "Colossus",
    "Tempest",
    "Carrier",
    "LurkerMP",
    "LurkerMPBurrowed",
    "BroodLord",
    "Viper",
    "Ultralisk",
    "UltraliskBurrowed",
    "Corruptor",
})
COMP_COUNTER_UNIT_SETS: tuple[frozenset[str], ...] = (
    frozenset({"Ghost"}),
    frozenset({"VikingFighter", "VikingAssault"}),
    frozenset({"WidowMine", "WidowMineBurrowed"}),
    frozenset({"HighTemplar", "Archon"}),
    frozenset({"WarpPrism", "WarpPrismPhasing"}),
    frozenset({"Baneling", "BanelingCocoon", "BanelingBurrowed"}),
    frozenset({"Corruptor"}),
    frozenset({"Viper", "Ultralisk", "UltraliskBurrowed"}),
)
COMP_RACE_MASKS: dict[str, tuple[bool, ...]] = {
    "T": (True, True, True, False, False, False, False, False),
    "P": (False, False, False, True, True, False, False, False),
    "Z": (False, False, False, False, False, True, True, True),
}


def is_real_upgrade(name: str) -> bool:
    return bool(name) and not name.startswith(COSMETIC_UPGRADE_PREFIXES)


def _research_bucket_for_upgrade(name: str) -> int | None:
    if not is_real_upgrade(name):
        return None
    if name in CORE_UNIT_UPGRADES:
        return 0
    if name.endswith("Level1") and any(k in name for k in ("Weapons", "Armors", "Shields")):
        if any(k in name for k in ("Ship", "Air", "Flyer")):
            return 4
        return 1
    if (name.endswith(("Level2", "Level3"))) and any(k in name for k in ("Weapons", "Armors", "Shields")):
        if any(k in name for k in ("Ship", "Air", "Flyer")):
            return 4
        return 2
    if name in SPLASH_UPGRADES:
        return 3
    if name in AIR_AA_UPGRADES:
        return 4
    if name in DETECT_UPGRADES:
        return 5
    if name in HIVE_T3_UPGRADES:
        return 6
    return None

POSTURE_NAMES: tuple[str, ...] = (
    "one-base-pressure-or-cheese",
    "two-base-timing",
    "macro-3base",
    "tech-harass-expand",
    "defensive-anti-allin",
)
POSTURE_TO_IDX: dict[str, int] = {name: i for i, name in enumerate(POSTURE_NAMES)}

THREAT_NAMES: tuple[str, ...] = ("cloak_or_burrow_threat", "air_tech_threat")

INTENT_NAMES: tuple[str, ...] = (
    "EXPAND_ECON",
    "BUILD_ARMY_DEFEND",
    "TECH_AND_UPGRADE",
    "DETECTION_PREP",
    "ANTI_AIR_PREP",
    "TIMING_PUSH",
    "TRANSITION_FROM_RUSH",
)

TOWNHALL_TYPES: frozenset[str] = frozenset({
    "Nexus",
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Hatchery",
    "Lair",
    "Hive",
})
WORKER_TYPES: frozenset[str] = frozenset({"Probe", "SCV", "Drone", "DroneBurrowed"})
GAS_STRUCT_TYPES: frozenset[str] = frozenset({"Assimilator", "Refinery", "Extractor"})
SUPPLY_STRUCT_TYPES: frozenset[str] = frozenset({"Pylon", "SupplyDepot", "SupplyDepotLowered", "Overlord"})
PROD_STRUCT_TYPES: frozenset[str] = frozenset({
    "Gateway",
    "WarpGate",
    "RoboticsFacility",
    "Stargate",
    "Barracks",
    "Factory",
    "Starport",
    "Hatchery",
    "Lair",
    "Hive",
})
STATIC_DEF_TYPES: frozenset[str] = frozenset({
    "PhotonCannon",
    "ShieldBattery",
    "Bunker",
    "MissileTurret",
    "SensorTower",
    "PlanetaryFortress",
    "SpineCrawler",
    "SpineCrawlerUprooted",
    "SporeCrawler",
    "SporeCrawlerUprooted",
})
GROUND_SUSTAIN_STATIC_TYPES: frozenset[str] = frozenset({
    "Bunker",
    "PlanetaryFortress",
    "PhotonCannon",
    "ShieldBattery",
    "SpineCrawler",
})
AA_RADAR_STATIC_TYPES: frozenset[str] = frozenset({
    "MissileTurret",
    "SporeCrawler",
    "SensorTower",
})
TRANSIT_TECH_TYPES: frozenset[str] = frozenset({
    "NydusNetwork",
    "NydusCanal",
    "NydusCanalAttacker",
    "NydusCanalCreeper",
    "WarpPrism",
    "WarpPrismPhasing",
    "Medivac",
    "OverlordTransport",
    "TransportOverlordCocoon",
})
DETECTOR_TYPES: frozenset[str] = frozenset({
    "Observer",
    "ObserverSiegeMode",
    "Overseer",
    "OverseerSiegeMode",
    "Raven",
    "MissileTurret",
    "PhotonCannon",
    "SporeCrawler",
    "OrbitalCommand",
})
TIER2_TECH_TYPES: frozenset[str] = frozenset({
    "CyberneticsCore",
    "TwilightCouncil",
    "RoboticsFacility",
    "Stargate",
    "Factory",
    "Starport",
    "Lair",
    "RoachWarren",
    "BanelingNest",
    "HydraliskDen",
    "Spire",
    "Forge",
    "EngineeringBay",
    "EvolutionChamber",
})
TIER3_TECH_TYPES: frozenset[str] = frozenset({
    "TemplarArchive",
    "DarkShrine",
    "RoboticsBay",
    "FleetBeacon",
    "GhostAcademy",
    "FusionCore",
    "Armory",
    "Hive",
    "InfestationPit",
    "LurkerDenMP",
    "GreaterSpire",
    "UltraliskCavern",
})
CLOAK_BURROW_THREAT_TYPES: frozenset[str] = frozenset({
    "DarkTemplar",
    "DarkShrine",
    "Banshee",
    "WidowMine",
    "WidowMineBurrowed",
    "Ghost",
    "GhostAcademy",
    "LurkerMP",
    "LurkerMPBurrowed",
    "LurkerDenMP",
    "ZerglingBurrowed",
    "BanelingBurrowed",
    "RoachBurrowed",
    "RavagerBurrowed",
    "InfestorBurrowed",
})
AIR_COMBAT_TECH_TYPES: frozenset[str] = frozenset({
    "Stargate",
    "FleetBeacon",
    "Oracle",
    "Phoenix",
    "VoidRay",
    "Carrier",
    "Tempest",
    "Starport",
    "Banshee",
    "Liberator",
    "LiberatorAG",
    "Battlecruiser",
    "VikingFighter",
    "Spire",
    "GreaterSpire",
    "Mutalisk",
    "Corruptor",
    "BroodLord",
    "Viper",
})
AA_COMBAT_UNIT_TYPES: frozenset[str] = frozenset({
    "Stalker",
    "Sentry",
    "Archon",
    "Phoenix",
    "VoidRay",
    "Carrier",
    "Tempest",
    "Marine",
    "Cyclone",
    "VikingFighter",
    "Thor",
    "Battlecruiser",
    "Ghost",
    "Queen",
    "Hydralisk",
    "Mutalisk",
    "Corruptor",
    "MissileTurret",
    "SporeCrawler",
    "PhotonCannon",
})
COMBAT_UNIT_VALUE: dict[str, float] = {
    "Zealot": 100.0,
    "Adept": 125.0,
    "Stalker": 175.0,
    "Sentry": 150.0,
    "Immortal": 375.0,
    "Colossus": 500.0,
    "Disruptor": 300.0,
    "HighTemplar": 200.0,
    "DarkTemplar": 250.0,
    "Archon": 350.0,
    "Observer": 100.0,
    "WarpPrism": 250.0,
    "Phoenix": 250.0,
    "Oracle": 300.0,
    "VoidRay": 400.0,
    "Carrier": 600.0,
    "Tempest": 425.0,
    "Marine": 50.0,
    "Marauder": 125.0,
    "Reaper": 100.0,
    "Ghost": 275.0,
    "Hellion": 100.0,
    "Hellbat": 100.0,
    "WidowMine": 100.0,
    "WidowMineBurrowed": 100.0,
    "Cyclone": 200.0,
    "SiegeTank": 275.0,
    "SiegeTankSieged": 275.0,
    "Thor": 500.0,
    "Medivac": 200.0,
    "VikingFighter": 225.0,
    "VikingAssault": 225.0,
    "Liberator": 275.0,
    "LiberatorAG": 275.0,
    "Banshee": 250.0,
    "Raven": 250.0,
    "Battlecruiser": 700.0,
    "Zergling": 25.0,
    "Baneling": 50.0,
    "Queen": 150.0,
    "Roach": 100.0,
    "Ravager": 200.0,
    "Hydralisk": 150.0,
    "LurkerMP": 300.0,
    "LurkerMPBurrowed": 300.0,
    "Mutalisk": 200.0,
    "Corruptor": 250.0,
    "Infestor": 250.0,
    "SwarmHostMP": 175.0,
    "Viper": 300.0,
    "Ultralisk": 475.0,
    "BroodLord": 400.0,
    "Overseer": 150.0,
    "PhotonCannon": 150.0,
    "ShieldBattery": 100.0,
    "Bunker": 100.0,
    "MissileTurret": 100.0,
    "SensorTower": 225.0,
    "PlanetaryFortress": 550.0,
    "SpineCrawler": 150.0,
    "SpineCrawlerUprooted": 150.0,
    "SporeCrawler": 75.0,
    "SporeCrawlerUprooted": 75.0,
    "NydusNetwork": 300.0,
    "NydusCanal": 150.0,
    "WarpPrismPhasing": 250.0,
    "OverlordTransport": 150.0,
    "Mothership": 800.0,
    "AutoTurret": 50.0,
    "LocustMP": 25.0,
    "LocustMPFlying": 25.0,
    "Interceptor": 15.0,
    "Broodling": 10.0,
}
UNIT_SUPPLY: dict[str, float] = {
    "Probe": 1.0,
    "SCV": 1.0,
    "Drone": 1.0,
    "Zergling": 0.5,
    "Baneling": 0.5,
    "Marine": 1.0,
    "Reaper": 1.0,
    "Zealot": 2.0,
    "Adept": 2.0,
    "Stalker": 2.0,
    "Sentry": 2.0,
    "Marauder": 2.0,
    "Ghost": 2.0,
    "Hellion": 2.0,
    "Hellbat": 2.0,
    "WidowMine": 2.0,
    "WidowMineBurrowed": 2.0,
    "Cyclone": 3.0,
    "SiegeTank": 3.0,
    "SiegeTankSieged": 3.0,
    "Medivac": 2.0,
    "VikingFighter": 2.0,
    "Liberator": 3.0,
    "LiberatorAG": 3.0,
    "Banshee": 3.0,
    "Raven": 2.0,
    "Thor": 6.0,
    "Battlecruiser": 6.0,
    "Immortal": 4.0,
    "Colossus": 6.0,
    "Disruptor": 3.0,
    "HighTemplar": 2.0,
    "DarkTemplar": 2.0,
    "Archon": 4.0,
    "Observer": 1.0,
    "WarpPrism": 2.0,
    "Phoenix": 2.0,
    "Oracle": 3.0,
    "VoidRay": 4.0,
    "Carrier": 6.0,
    "Tempest": 5.0,
    "Queen": 2.0,
    "Roach": 2.0,
    "Ravager": 3.0,
    "Hydralisk": 2.0,
    "LurkerMP": 3.0,
    "LurkerMPBurrowed": 3.0,
    "Mutalisk": 2.0,
    "Corruptor": 2.0,
    "Infestor": 2.0,
    "SwarmHostMP": 3.0,
    "Viper": 3.0,
    "Ultralisk": 6.0,
    "BroodLord": 4.0,
}


def _unit_type_at(born_type: str, morphs: list[Any], tick: int) -> str:
    cur = born_type
    for mt, mtype in morphs:
        if mt <= tick:
            cur = mtype
    return cur


def _infer_posture(
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    side: int,
) -> int:
    """Infer canonical 5-class posture label for `side` from full-replay build milestones."""
    hall_borns = sorted(
        born for _, o, born, _, ut, _, _, _ in units if o == side and ut in TOWNHALL_TYPES
    )
    nat_tick = hall_borns[1] if len(hall_borns) >= 2 else 999999
    third_tick = hall_borns[2] if len(hall_borns) >= 3 else 999999
    early_harass_tech = any(
        o == side
        and born <= 7500
        and ut in ("Stargate", "Oracle", "Phoenix", "DarkShrine", "Starport", "Banshee", "WarpPrism")
        for _, o, born, _, ut, _, _, _ in units
    )
    early_static = sum(
        1
        for _, o, born, _, ut, _, _, _ in units
        if o == side and born <= 6720 and ut in STATIC_DEF_TYPES
    )
    if nat_tick > 6048:
        return POSTURE_TO_IDX["one-base-pressure-or-cheese"]
    if early_static >= 2 and third_tick > 8736:
        return POSTURE_TO_IDX["defensive-anti-allin"]
    if third_tick <= 9408:
        return POSTURE_TO_IDX["macro-3base"]
    if early_harass_tech:
        return POSTURE_TO_IDX["tech-harass-expand"]
    return POSTURE_TO_IDX["two-base-timing"]


def _extract_perspective_rows(
    *,
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    pos_ticks_by_tag: dict[int, list[int]],
    pos_xy_by_tag: dict[int, list[tuple[float, float]]],
    econ_by_side: dict[int, list[tuple[int, float, float, float, float, float, float]]],
    upgrades_by_side: dict[int, list[int]],
    our_side: int,
    matchup: str,
    outcome: float,
    opp_posture_idx: int,
    is_rush_profile: bool,
    end_tick: int,
    step_loops: int = STEP_LOOPS,
    upgrade_events_by_side: dict[int, list[tuple[int, str]]] | None = None,
    mineral_born_total: int = 0,
    mineral_died_ticks: list[int] | None = None,
    schema_version: int = 2,
) -> tuple[Any, ...]:
    """Extract 5-second fog-of-war transition rows for one player perspective.

    When schema_version == 2 returns (X[T,48], y_posture[T], y_threats[T,2], y_intent[T], r_step[T], done[T]).
    When schema_version == 3 returns those 6 plus
    (y_research[T,7], y_research_valid[T], y_comp[T,8], y_comp_mask[T,8], y_endgame[T,5], y_endgame_mask[T], sample_weight[T])
    with X shaped [T,56].
    """
    opp_side = 3 - our_side
    feat_dim = 60 if schema_version >= 3 else 48
    if len(matchup) != 3 or matchup[0] not in "PTZ" or matchup[2] not in "PTZ":
        empty = np.zeros((0, feat_dim), dtype=np.float32)
        base = (
            empty,
            np.zeros((0,), dtype=np.int64),
            np.zeros((0, 2), dtype=np.float32),
            np.zeros((0,), dtype=np.int64),
            np.zeros((0,), dtype=np.float32),
            np.zeros((0,), dtype=np.bool_),
        )
        if schema_version >= 3:
            return (
                *base,
                np.zeros((0, len(RESEARCH_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, len(COMP_COUNTER_NAMES)), dtype=np.float32),
                np.zeros((0, len(COMP_COUNTER_NAMES)), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
            )
        return base

    def _pos_at(tag: int, tick: int, bx: float, by: float) -> tuple[float, float]:
        ts = pos_ticks_by_tag.get(tag)
        if not ts:
            return bx, by
        idx = bisect.bisect_right(ts, tick) - 1
        if idx < 0:
            return bx, by
        return pos_xy_by_tag[tag][idx]

    # Locate home main and enemy main centers
    own_halls0 = [
        (born, ux, uy)
        for _, o, born, _, ut, ux, uy, _ in units
        if o == our_side and ut in TOWNHALL_TYPES
    ]
    opp_halls0 = [
        (born, ux, uy)
        for _, o, born, _, ut, ux, uy, _ in units
        if o == opp_side and ut in TOWNHALL_TYPES
    ]
    home_x, home_y = (min(own_halls0)[1], min(own_halls0)[2]) if own_halls0 else (30.0, 30.0)
    opp_halls0.sort()
    opp_x, opp_y = (opp_halls0[0][1], opp_halls0[0][2]) if opp_halls0 else (150.0, 150.0)
    opp_nat_xy: tuple[float, float] | None = None
    for _, hx, hy in opp_halls0[1:]:
        d_nat = math.hypot(hx - opp_x, hy - opp_y)
        if NAT_OUTSIDE_MAIN_DIST <= d_nat <= 45.0:
            opp_nat_xy = (hx, hy)
            break

    # Pre-index economy stats ticks if available (from SPlayerStatsEvent on SC2Replays)
    econ_rows = econ_by_side.get(our_side) or []
    econ_ticks = [r[0] for r in econ_rows]
    upg_events_raw = sorted(
        (t, uname)
        for t, uname in ((upgrade_events_by_side or {}).get(our_side) or ())
        if is_real_upgrade(uname)
    )
    has_upg_events = upgrade_events_by_side is not None
    upg_ticks = (
        [t for t, _ in upg_events_raw]
        if has_upg_events
        else sorted(upgrades_by_side.get(our_side) or [])
    )
    m_died_ticks = sorted(mineral_died_ticks or ())

    # Fog-of-war state persisted across ticks
    seen_struct_tags: set[int] = set()
    seen_mobile_last: dict[int, tuple[int, str, float, float]] = {}
    last_scout_tick = -9999
    seen_nat_present = False
    scouted_nat_empty = False
    seen_third_by_6m = 0.0
    seen_cloak_ever = 0.0
    seen_transit_ever = 0.0

    # Precompute tick list [step_loops .. end_tick]
    ticks = list(range(step_loops, max(step_loops + 1, end_tick + 1), step_loops))
    if len(ticks) < 4:
        empty = np.zeros((0, feat_dim), dtype=np.float32)
        base = (
            empty,
            np.zeros((0,), dtype=np.int64),
            np.zeros((0, 2), dtype=np.float32),
            np.zeros((0,), dtype=np.int64),
            np.zeros((0,), dtype=np.float32),
            np.zeros((0,), dtype=np.bool_),
        )
        if schema_version >= 3:
            return (
                *base,
                np.zeros((0, len(RESEARCH_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, len(COMP_COUNTER_NAMES)), dtype=np.float32),
                np.zeros((0, len(COMP_COUNTER_NAMES)), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
            )
        return base

    # Rolling history buffers for 30s deltas and 5s step rewards
    hist_army: list[float] = []
    hist_bases: list[int] = []
    hist_seen_enemy: list[float] = []
    hist_own_workers: list[int] = []
    hist_opp_workers: list[int] = []

    feats_list: list[list[float]] = []
    threats_list: list[tuple[float, float]] = []
    intents_list: list[int] = []
    rewards_list: list[float] = []
    research_list: list[list[float]] = []
    research_valid_list: list[bool] = []
    comp_list: list[list[float]] = []
    endgame_list: list[list[float]] = []
    endgame_mask_list: list[bool] = []
    weight_list: list[float] = []
    own_workers_by_step: list[int] = []

    own_r = matchup[0]
    opp_r = matchup[2]
    is_rush_f = 1.0 if is_rush_profile else 0.0
    race_comp_mask = COMP_RACE_MASKS[own_r]

    # Pre-index own unit birth/morph timestamps for O(log N) future lookaheads
    own_events_sorted: list[tuple[int, str]] = []
    for _, o, born, _, ut, _, _, morphs in units:
        if o != our_side:
            continue
        own_events_sorted.append((born, ut))
        for mt, mtype in morphs:
            own_events_sorted.append((mt, mtype))
    own_events_sorted.sort(key=lambda r: r[0])
    own_event_ticks = [r[0] for r in own_events_sorted]

    # Precompute own worker count per step for future TRIM_WORKERS lookahead
    if schema_version >= 3:
        for tick in ticks:
            w_cnt = 0
            for _, o, born, died, ut, _, _, morphs in units:
                if o != our_side or born > tick or (died is not None and died <= tick):
                    continue
                if _unit_type_at(ut, morphs, tick) in WORKER_TYPES:
                    w_cnt += 1
            own_workers_by_step.append(w_cnt)

    for step_idx, tick in enumerate(ticks):
        # Gather live allied and enemy units at `tick`
        own_live: list[tuple[int, str, float, float, int]] = []
        opp_live: list[tuple[int, str, float, float, int]] = []
        own_bases_ready = 0
        own_bases_pending = 0
        own_workers = 0
        opp_workers_true = 0
        own_prod_sites = 0
        own_detectors = 0
        own_static_def_cnt = 0
        own_ground_sustain_cnt = 0
        own_aa_radar_cnt = 0
        own_tech_tier = 1
        own_army_val = 0.0
        own_aa_val = 0.0
        own_high_tier_counts: dict[str, int] = defaultdict(int)
        own_supply_est = 0.0
        own_gas_sites = 0
        own_supply_cap_est = 15.0

        for tag, o, born, died, ut, ux, uy, morphs in units:
            if born > tick or (died is not None and died <= tick):
                continue
            cur = _unit_type_at(ut, morphs, tick)
            px, py = _pos_at(tag, tick, ux, uy)
            if o == our_side:
                own_live.append((tag, cur, px, py, born))
                if cur in TOWNHALL_TYPES:
                    if tick - born >= 1100 or born == 0:
                        own_bases_ready += 1
                        own_supply_cap_est += 15.0 if own_r != "Z" else 6.0
                    else:
                        own_bases_pending += 1
                if cur in WORKER_TYPES:
                    own_workers += 1
                if cur in GAS_STRUCT_TYPES:
                    own_gas_sites += 1
                if cur in SUPPLY_STRUCT_TYPES:
                    own_supply_cap_est += 8.0
                if cur in PROD_STRUCT_TYPES:
                    own_prod_sites += 1
                if cur in DETECTOR_TYPES:
                    own_detectors += 1
                if cur in STATIC_DEF_TYPES:
                    own_static_def_cnt += 1
                if cur in GROUND_SUSTAIN_STATIC_TYPES:
                    own_ground_sustain_cnt += 1
                if cur in AA_RADAR_STATIC_TYPES:
                    own_aa_radar_cnt += 1
                if cur in HIGH_TIER_SWITCH_UNITS:
                    own_high_tier_counts[cur] += 1
                if cur in TIER3_TECH_TYPES:
                    own_tech_tier = max(own_tech_tier, 3)
                elif cur in TIER2_TECH_TYPES:
                    own_tech_tier = max(own_tech_tier, 2)
                val = COMBAT_UNIT_VALUE.get(cur, 0.0)
                if val > 0.0 and cur not in STATIC_DEF_TYPES:
                    own_army_val += val
                    if cur in AA_COMBAT_UNIT_TYPES:
                        own_aa_val += val
                own_supply_est += UNIT_SUPPLY.get(cur, 0.0)
            elif o == opp_side:
                opp_live.append((tag, cur, px, py, born))
                if cur in WORKER_TYPES:
                    opp_workers_true += 1

        # Update partial-observability fog-of-war visibility against enemy units
        # Coarsen own vision points to unique 4x4 grid cells for fast distance checks
        vis_cells: dict[tuple[int, int], tuple[float, float]] = {}
        for _, _, ax, ay, _ in own_live:
            vis_cells[(int(ax // 4), int(ay // 4))] = (ax, ay)
        vis_pts = list(vis_cells.values())

        saw_any_now = False
        for tag, cur, ex, ey, _ in opp_live:
            visible = any(
                (ax - ex) * (ax - ex) + (ay - ey) * (ay - ey) <= FOG_SIGHT_RADIUS * FOG_SIGHT_RADIUS
                for ax, ay in vis_pts
            )
            if visible:
                saw_any_now = True
                if cur in TOWNHALL_TYPES or cur in PROD_STRUCT_TYPES or cur in TIER2_TECH_TYPES or cur in TIER3_TECH_TYPES or cur in STATIC_DEF_TYPES or cur in TRANSIT_TECH_TYPES or cur == "Pylon":
                    seen_struct_tags.add(tag)
                else:
                    seen_mobile_last[tag] = (tick, cur, ex, ey)
                if cur in CLOAK_BURROW_THREAT_TYPES:
                    seen_cloak_ever = 1.0
                if cur in TRANSIT_TECH_TYPES or (
                    cur == "Pylon"
                    and (
                        math.hypot(ex - opp_x, ey - opp_y) > 45.0
                        or math.hypot(ex - home_x, ey - home_y) < 55.0
                    )
                ):
                    seen_transit_ever = 1.0
        if saw_any_now:
            last_scout_tick = tick

        # Summarize what the player currently knows under fog-of-war
        seen_e_bases = 0
        seen_e_army_val = 0.0
        seen_e_workers = 0
        seen_e_air_val = 0.0
        seen_e_static_val = 0.0
        seen_e_static_cnt = 0
        seen_e_tier = 1
        closest_e_home = 120.0
        home_threat_val = 0.0

        # Seen structures (that haven't died)
        opp_live_map = {tag: (cur, ex, ey) for tag, cur, ex, ey, _ in opp_live}
        seen_e_outside_main = False
        for stag in list(seen_struct_tags):
            if stag not in opp_live_map:
                continue
            cur, ex, ey = opp_live_map[stag]
            if cur in TOWNHALL_TYPES:
                seen_e_bases += 1
                if math.hypot(ex - opp_x, ey - opp_y) >= NAT_OUTSIDE_MAIN_DIST:
                    seen_e_outside_main = True
            if cur in STATIC_DEF_TYPES:
                seen_e_static_val += COMBAT_UNIT_VALUE.get(cur, 100.0)
                seen_e_static_cnt += 1
            if cur in AIR_COMBAT_TECH_TYPES:
                seen_e_air_val += 150.0
            if cur in TIER3_TECH_TYPES:
                seen_e_tier = max(seen_e_tier, 3)
            elif cur in TIER2_TECH_TYPES:
                seen_e_tier = max(seen_e_tier, 2)

        # Seen mobile units (within last 30s memory)
        for mtag, (st, cur, ex, ey) in list(seen_mobile_last.items()):
            if tick - st > MOBILE_MEMORY_LOOPS or mtag not in opp_live_map:
                continue
            if cur in WORKER_TYPES:
                seen_e_workers += 1
            val = COMBAT_UNIT_VALUE.get(cur, 0.0)
            if val > 0.0:
                seen_e_army_val += val
                if cur in AIR_COMBAT_TECH_TYPES:
                    seen_e_air_val += val
                dh = math.hypot(ex - home_x, ey - home_y)
                closest_e_home = min(closest_e_home, dh)
                if dh <= 28.0:
                    home_threat_val += val

        # Slot 35 tri-state natural scouting signal in {-1.0, 0.0, +1.0}:
        #   +1.0: confirmed enemy expansion TownHall (>=10t from opp main or >=2 seen bases) by 4:00 (5376)
        #   -1.0: scouted enemy natural zone past 2:45 (3696) with zero observed expansion TownHall
        #    0.0: unscouted / unknown
        if tick <= NAT_PRESENT_MAX_TICK and (seen_e_outside_main or seen_e_bases >= 2):
            seen_nat_present = True
        if not seen_nat_present and tick >= NAT_ABSENT_MIN_TICK:
            if opp_nat_xy is not None:
                nx, ny = opp_nat_xy
                r2 = FOG_SIGHT_RADIUS * FOG_SIGHT_RADIUS
                scouted_nat_zone = any(
                    (ax - nx) * (ax - nx) + (ay - ny) * (ay - ny) <= r2
                    for ax, ay in vis_pts
                )
            else:
                r2 = NAT_SCOUT_FALLBACK_RADIUS * NAT_SCOUT_FALLBACK_RADIUS
                scouted_nat_zone = any(
                    (ax - opp_x) * (ax - opp_x) + (ay - opp_y) * (ay - opp_y) <= r2
                    for ax, ay in vis_pts
                )
            if scouted_nat_zone:
                scouted_nat_empty = True
        seen_nat_by_3m = 1.0 if seen_nat_present else (-1.0 if scouted_nat_empty else 0.0)

        if tick <= 8064 and (seen_e_bases >= 3 or (seen_e_bases >= 2 and seen_e_outside_main and len([
            1 for stag in seen_struct_tags
            if stag in opp_live_map
            and opp_live_map[stag][0] in TOWNHALL_TYPES
            and math.hypot(opp_live_map[stag][1] - opp_x, opp_live_map[stag][2] - opp_y) >= NAT_OUTSIDE_MAIN_DIST
        ]) >= 2)):
            seen_third_by_6m = 1.0

        # Economy snapshot (exact SPlayerStatsEvent if available, else physical worker/base proxy)
        if econ_ticks:
            eidx = max(0, bisect.bisect_right(econ_ticks, tick) - 1)
            _, mins, gas, m_rate, g_rate, s_used, s_cap = econ_rows[eidx]
        else:
            mins = 200.0
            gas = 100.0
            m_rate = own_workers * 42.0
            g_rate = min(own_workers, own_gas_sites * 3) * 38.0
            s_used = own_supply_est
            s_cap = min(200.0, max(own_supply_est, own_supply_cap_est))

        upgs_done = bisect.bisect_right(upg_ticks, tick)

        # 30-second loss & trade accounting
        own_w_lost_30s = 0
        own_army_lost_30s = 0.0
        opp_army_lost_30s = 0.0
        own_army_lost_5s = 0.0
        opp_army_lost_5s = 0.0
        for _, o, _, died, ut, _, _, morphs in units:
            if died is None or died > tick or died <= tick - HORIZON_30S_LOOPS:
                continue
            cur = _unit_type_at(ut, morphs, died)
            val = COMBAT_UNIT_VALUE.get(cur, 0.0)
            in_5s = died > tick - step_loops
            if o == our_side:
                if cur in WORKER_TYPES:
                    own_w_lost_30s += 1
                if val > 0.0:
                    own_army_lost_30s += val
                    if in_5s:
                        own_army_lost_5s += val
            elif o == opp_side and val > 0.0:
                opp_army_lost_30s += val
                if in_5s:
                    opp_army_lost_5s += val

        # 30s rolling deltas
        prev_idx = max(0, step_idx - (HORIZON_30S_LOOPS // step_loops))
        prev_army = hist_army[prev_idx] if hist_army else own_army_val
        prev_bases = hist_bases[prev_idx] if hist_bases else (own_bases_ready + own_bases_pending)
        prev_seen_e = hist_seen_enemy[prev_idx] if hist_seen_enemy else seen_e_army_val

        # Privileged ROA-Star ground-truth hidden threats (looking ahead 60s on full replay!)
        true_cloak = 0.0
        true_air = 0.0
        for _, o, born, died, ut, _, _, morphs in units:
            if o != opp_side or born > tick + THREAT_60S_LOOPS:
                continue
            if died is not None and died <= tick:
                continue
            cur_now = _unit_type_at(ut, morphs, min(tick + THREAT_60S_LOOPS, end_tick))
            if cur_now in CLOAK_BURROW_THREAT_TYPES or ut in CLOAK_BURROW_THREAT_TYPES:
                true_cloak = 1.0
            if cur_now in AIR_COMBAT_TECH_TYPES or ut in AIR_COMBAT_TECH_TYPES:
                true_air = 1.0
            if true_cloak > 0.0 and true_air > 0.0:
                break

        # Causal 30s macro intent label from what the player actually did in [tick, tick + 672]
        next_end = tick + HORIZON_30S_LOOPS
        built_hall = False
        built_tech = False
        built_det = False
        built_aa = 0
        for _, o, born, _, ut, _, _, morphs in units:
            if o != our_side:
                continue
            in_win = tick < born <= next_end
            morph_in_win = [mtype for mt, mtype in morphs if tick < mt <= next_end]
            types_now = ([ut] if in_win else []) + morph_in_win
            for tn in types_now:
                if tn in TOWNHALL_TYPES:
                    built_hall = True
                if tn in TIER2_TECH_TYPES or tn in TIER3_TECH_TYPES:
                    built_tech = True
                if tn in DETECTOR_TYPES:
                    built_det = True
                if tn in AA_COMBAT_UNIT_TYPES:
                    built_aa += 1

        # Did player push across enemy half in next 30s?
        mid_x, mid_y = 0.5 * (home_x + opp_x), 0.5 * (home_y + opp_y)
        push_deaths = sum(
            1
            for tag, o, _, died, ut, ux, uy, _ in units
            if o == opp_side
            and died is not None
            and tick < died <= next_end
            and COMBAT_UNIT_VALUE.get(ut, 0.0) > 0.0
            and math.hypot(_pos_at(tag, died, ux, uy)[0] - opp_x, _pos_at(tag, died, ux, uy)[1] - opp_y)
            < math.hypot(mid_x - opp_x, mid_y - opp_y) * 0.95
        )
        if is_rush_profile and tick >= 7500 and (built_tech or built_hall):
            intent = 6  # TRANSITION_FROM_RUSH
        elif built_det and (seen_cloak_ever > 0.0 or true_cloak > 0.0):
            intent = 3  # DETECTION_PREP
        elif built_aa >= 2 and (seen_e_air_val >= 200.0 or true_air > 0.0):
            intent = 4  # ANTI_AIR_PREP
        elif built_hall:
            intent = 0  # EXPAND_ECON
        elif built_tech:
            intent = 2  # TECH_AND_UPGRADE
        elif own_army_val >= 800.0 and push_deaths >= 2 and home_threat_val <= 150.0:
            intent = 5  # TIMING_PUSH
        else:
            intent = 1  # BUILD_ARMY_DEFEND

        # Per-5s IQL reward (telescoping trade + worker delta + terminal outcome on final step)
        prev_ow = hist_own_workers[-1] if hist_own_workers else own_workers
        prev_ew = hist_opp_workers[-1] if hist_opp_workers else opp_workers_true
        r_trade = 0.50 * (opp_army_lost_5s - own_army_lost_5s) / 1000.0
        r_econ = 0.25 * ((own_workers - prev_ow) - (opp_workers_true - prev_ew)) / 10.0
        r_val = float(max(-0.5, min(0.5, r_trade + r_econ)))
        if step_idx == len(ticks) - 1:
            r_val += float(outcome)

        active_val_adv = math.tanh(
            math.log((own_army_val + 250.0) / (seen_e_army_val + 250.0))
        )
        sup_free = max(0.0, s_cap - s_used)
        sup_block_proxy = 1.0 if (sup_free <= 0.0 and s_used < 196.0) else 0.0
        float_flag = 1.0 if (mins >= 800.0 and s_used < 190.0) else 0.0
        idle_prod = (
            0.0
            if (schema_version >= 3 and s_used >= 190.0)
            else min(1.0, max(0.0, 1.0 - (own_army_val - prev_army) / max(300.0, own_prod_sites * 120.0)))
        )

        row = [
            1.0 if own_r == "P" else 0.0,
            1.0 if own_r == "T" else 0.0,
            1.0 if own_r == "Z" else 0.0,
            1.0 if opp_r == "P" else 0.0,
            1.0 if opp_r == "T" else 0.0,
            1.0 if opp_r == "Z" else 0.0,
            is_rush_f,
            math.log1p(tick / 1344.0) / 3.0,
            min(2.0, own_bases_ready / 5.0),
            min(2.0, own_bases_pending / 3.0),
            min(1.5, own_workers / 80.0),
            min(5.0, mins / 1000.0),
            min(5.0, gas / 1000.0),
            min(1.0, s_used / 200.0),
            min(1.0, sup_free / 200.0),
            min(2.0, m_rate / 2500.0),
            min(2.0, g_rate / 1000.0),
            min(2.0, own_prod_sites / 12.0),
            own_tech_tier / 3.0,
            min(3.0, own_army_val / 5000.0),
            own_aa_val / max(1.0, own_army_val),
            min(1.0, own_detectors / 4.0),
            min(1.0, upgs_done / 10.0),
            active_val_adv,
            min(3.0, home_threat_val / 2000.0),
            min(2.0, own_w_lost_30s / 10.0),
            max(-1.5, min(1.5, (opp_army_lost_30s - own_army_lost_30s) / 2000.0)),
            min(2.0, seen_e_bases / 5.0),
            min(3.0, seen_e_army_val / 5000.0),
            min(1.5, seen_e_workers / 80.0),
            min(2.0, seen_e_air_val / 2000.0),
            seen_cloak_ever,
            min(2.0, seen_e_static_val / 1500.0),
            min(1.0, closest_e_home / 120.0),
            min(1.0, max(0, tick - last_scout_tick) / 2688.0),
            seen_nat_by_3m,
            seen_third_by_6m,
            1.0,
            1.0 if seen_e_tier >= 2 else 0.0,
            1.0 if seen_e_tier >= 3 else 0.0,
            max(-1.5, min(1.5, (own_army_val - prev_army) / 2000.0)),
            max(-1.0, min(1.0, (own_bases_ready + own_bases_pending - prev_bases) / 2.0)),
            max(-1.5, min(1.5, (seen_e_army_val - prev_seen_e) / 2000.0)),
            1.0 if (is_rush_profile and tick >= 8064) else 0.0,
            float_flag,
            sup_block_proxy,
            idle_prod,
            1.0 if (home_threat_val > 0.0 or own_w_lost_30s > 0) else 0.0,
        ]
        if schema_version >= 3:
            if mineral_born_total > 0:
                m_died = bisect.bisect_right(m_died_ticks, tick)
                rem_res = max(0.0, min(1.0, (mineral_born_total - m_died) / float(mineral_born_total)))
            else:
                rem_res = 1.0
            worker_share = min(1.0, own_workers / max(1.0, s_used))
            own_army_sup = max(1.0, s_used - own_workers)
            army_val_per_sup = min(2.0, (own_army_val / own_army_sup) / 100.0)
            log_m = min(1.5, math.log1p(max(0.0, mins) / 500.0) / 3.0)
            log_g = min(1.5, math.log1p(max(0.0, gas) / 500.0) / 3.0)
            static_norm = min(2.0, own_static_def_cnt / 12.0)
            prod_vs_sup = min(2.0, own_prod_sites / max(4.0, (200.0 - min(195.0, s_used)) / 4.0))
            maxed_flag = 1.0 if s_used >= 185.0 else (0.5 if tick >= ENDGAME_TICK_15M else 0.0)
            row.extend([
                rem_res,
                worker_share,
                army_val_per_sup,
                log_m,
                log_g,
                static_norm,
                prod_vs_sup,
                maxed_flag,
                min(2.0, own_ground_sustain_cnt / 8.0),
                min(2.0, own_aa_radar_cnt / 8.0),
                min(2.0, seen_e_static_cnt / 8.0),
                seen_transit_ever,
            ])

            # Causal 60s Pro Research Priority multi-label targets (7)
            res_vec = [0.0] * len(RESEARCH_NAMES)
            u_lo = bisect.bisect_right(upg_ticks, tick)
            u_hi = bisect.bisect_right(upg_ticks, tick + THREAT_60S_LOOPS)
            for ui in range(u_lo, u_hi):
                if has_upg_events:
                    bkt = _research_bucket_for_upgrade(upg_events_raw[ui][1])
                    if bkt is not None:
                        res_vec[bkt] = 1.0
            ev_lo = bisect.bisect_right(own_event_ticks, tick)
            ev_hi_60 = bisect.bisect_right(own_event_ticks, tick + THREAT_60S_LOOPS)
            ev_hi_90 = bisect.bisect_right(own_event_ticks, tick + COMP_90S_LOOPS)
            remax_prod_60 = 0
            remax_sup_60 = 0
            static_60 = 0
            built_hall_60 = False
            t3_struct_60 = False
            ht_new_60: dict[str, int] = defaultdict(int)
            for ei in range(ev_lo, ev_hi_60):
                tn = own_events_sorted[ei][1]
                if tn in SPLASH_STRUCTURES:
                    res_vec[3] = 1.0
                if tn in DETECTOR_TYPES:
                    res_vec[5] = 1.0
                if tn in HIVE_T3_STRUCTURES:
                    res_vec[6] = 1.0
                    t3_struct_60 = True
                if tn in PROD_STRUCT_TYPES:
                    remax_prod_60 += 1
                if tn in SUPPLY_STRUCT_TYPES:
                    remax_sup_60 += 1
                if tn in STATIC_DEF_TYPES:
                    static_60 += 1
                if tn in TOWNHALL_TYPES:
                    built_hall_60 = True
                if tn in HIGH_TIER_SWITCH_UNITS:
                    ht_new_60[tn] += 1

            # Causal 90s Pro Composition Counter multi-label targets (8)
            comp_vec = [0.0] * len(COMP_COUNTER_NAMES)
            for ei in range(ev_lo, ev_hi_90):
                tn = own_events_sorted[ei][1]
                for ci, cset in enumerate(COMP_COUNTER_UNIT_SETS):
                    if tn in cset:
                        comp_vec[ci] = 1.0

            # Causal 60s Endgame Intent multi-label targets (5)
            eg_mask = bool(s_used >= 175.0 or tick >= ENDGAME_TICK_12M)
            eg_vec = [0.0] * len(ENDGAME_INTENT_NAMES)
            if eg_mask:
                fut_step = min(len(ticks) - 1, step_idx + (THREAT_60S_LOOPS // step_loops))
                fut_w = own_workers_by_step[fut_step]
                trim_cap = 45 if own_r == "T" else 55
                if s_used >= 180.0 and ((own_workers - fut_w) >= 4 or (own_workers <= trim_cap and mins >= 1500.0)):
                    eg_vec[0] = 1.0
                if mins >= 1000.0 and (remax_prod_60 >= 2 or remax_sup_60 >= 2):
                    eg_vec[1] = 1.0
                if static_60 >= 2:
                    eg_vec[2] = 1.0
                if t3_struct_60 or any(cnt >= 3 and own_high_tier_counts[u] < 2 for u, cnt in ht_new_60.items()):
                    eg_vec[3] = 1.0
                if (tick >= 13440 and built_hall_60) or (rem_res <= 0.70 and push_deaths >= 2):
                    eg_vec[4] = 1.0

            research_list.append(res_vec)
            research_valid_list.append(has_upg_events)
            comp_list.append(comp_vec)
            endgame_list.append(eg_vec)
            endgame_mask_list.append(eg_mask)
            weight_list.append(2.5 if (s_used >= 185.0 or tick >= ENDGAME_TICK_15M) else 1.0)

        feats_list.append(row)
        threats_list.append((true_cloak, true_air))
        intents_list.append(intent)
        rewards_list.append(r_val)

        hist_army.append(own_army_val)
        hist_bases.append(own_bases_ready + own_bases_pending)
        hist_seen_enemy.append(seen_e_army_val)
        hist_own_workers.append(own_workers)
        hist_opp_workers.append(opp_workers_true)

    n = len(feats_list)
    done = np.zeros((n,), dtype=np.bool_)
    done[-1] = True
    base_out = (
        np.asarray(feats_list, dtype=np.float32),
        np.full((n,), opp_posture_idx, dtype=np.int64),
        np.asarray(threats_list, dtype=np.float32),
        np.asarray(intents_list, dtype=np.int64),
        np.asarray(rewards_list, dtype=np.float32),
        done,
    )
    if schema_version >= 3:
        comp_mask_arr = np.tile(np.asarray(race_comp_mask, dtype=np.bool_), (n, 1))
        return (
            *base_out,
            np.asarray(research_list, dtype=np.float32),
            np.asarray(research_valid_list, dtype=np.bool_),
            np.asarray(comp_list, dtype=np.float32),
            comp_mask_arr,
            np.asarray(endgame_list, dtype=np.float32),
            np.asarray(endgame_mask_list, dtype=np.bool_),
            np.asarray(weight_list, dtype=np.float32),
        )
    return base_out


def _extract_pro_game_worker(
    job: tuple[str, str, float, float, int],
) -> tuple[str, str, list[tuple[Any, ...]]] | None:
    line, sp, out1, out2, schema_version = job
    g = json.loads(line)
    sha = str(g.get("sha") or "")
    sides = g.get("sides") or ()
    if len(sides) < 2:
        return None
    end_tick = max(int(s[3]) for s in sides if len(s) >= 4)
    if end_tick < MIN_GAME_LOOPS:
        return None

    raw_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
    for t, tag, x, y in (g.get("positions") or ()):
        raw_by_tag[int(tag)].append((int(t), float(x), float(y)))
    pos_ticks: dict[int, list[int]] = {}
    pos_xy: dict[int, list[tuple[float, float]]] = {}
    for itag, rows in raw_by_tag.items():
        rows.sort(key=lambda r: r[0])
        pos_ticks[itag] = [r[0] for r in rows]
        pos_xy[itag] = [(r[1], r[2]) for r in rows]

    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]] = []
    for ts, u in (g.get("units") or {}).items():
        o, b, ut, ux, uy, d, ms = u
        if o not in (1, 2):
            continue
        units.append((int(ts), int(o), int(b), int(d) if d is not None else None, str(ut), float(ux), float(uy), list(ms or ())))

    sp_id = 0 if sp == "train" else 1
    out_map = {1: out1, 2: out2}
    perspectives: list[tuple[Any, ...]] = []
    for s in sides:
        side_i = int(s[0])
        mu = str(s[1])
        opp_post = _infer_posture(units, 3 - side_i)
        ext = _extract_perspective_rows(
            units=units,
            pos_ticks_by_tag=pos_ticks,
            pos_xy_by_tag=pos_xy,
            econ_by_side={},
            upgrades_by_side={},
            our_side=side_i,
            matchup=mu,
            outcome=out_map.get(side_i, 0.0),
            opp_posture_idx=opp_post,
            is_rush_profile=False,
            end_tick=end_tick,
            schema_version=schema_version,
        )
        packed = _pack_perspective_result(ext, sp_id, schema_version)
        if packed is not None:
            perspectives.append(packed)
    if not perspectives:
        return None
    return sha, sp, perspectives


def extract_pro_orders_macro(
    orders_path: Path,
    battles_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    *,
    exclude_shas: set[str] | None = None,
    max_games: int = 0,
    workers: int = 8,
    schema_version: int = 2,
) -> dict[str, Any]:
    """Extract 5s macro transitions strictly from train/validation pro replays in orders.gz."""
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved: set[str] = set()
    if expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))
    if exclude_shas:
        reserved |= set(exclude_shas)

    outcome_by_sha: dict[tuple[str, int], float] = {}
    if battles_path.is_file():
        for row in json.loads(battles_path.read_text(encoding="utf-8")):
            sha = str(row.get("sha") or "")
            side = int(row.get("side") or 0)
            res = str(row.get("result") or "").lower()
            if sha and side in (1, 2):
                outcome_by_sha[(sha, side)] = 1.0 if res == "win" else (-1.0 if res == "loss" else 0.0)

    jobs: list[tuple[str, str, float, float, int]] = []
    with gzip.open(orders_path, "rt", encoding="utf-8") as fh:
        for line in fh:
            # Fast pre-check on SHA field before queuing worker job
            idx_sha = line.find('"sha"')
            if idx_sha < 0:
                continue
            q1 = line.find('"', idx_sha + 5)
            q2 = line.find('"', q1 + 1)
            sha = line[q1 + 1 : q2] if (q1 >= 0 and q2 > q1) else ""
            sp = splits_map.get(sha)
            if sp not in ("train", "validation") or sha in reserved:
                continue
            jobs.append((line, sp, outcome_by_sha.get((sha, 1), 0.0), outcome_by_sha.get((sha, 2), 0.0), schema_version))
            if max_games > 0 and len(jobs) >= max_games:
                break

    return _collect_macro_parts(jobs, _extract_pro_game_worker, schema_version, workers, source_id=0)


def _parse_tracker_replay(rpath: Path) -> dict[str, Any] | None:
    """Parse one .SC2Replay via clips._streams into units, positions, econ, upgrades, and mineral depletion."""
    if not rpath.is_file():
        return None
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))
    try:
        from clips import _streams

        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            if end_tick < MIN_GAME_LOOPS:
                return None
            tracker_raw = archive.read_file("replay.tracker.events")
            if not tracker_raw:
                return None

            unit_map: dict[int, list[Any]] = {}
            tag_by_index: dict[int, int] = {}
            mineral_tags: set[int] = set()
            mineral_born_total = 0
            mineral_died_ticks: list[int] = []
            raw_pos_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
            econ_by_side: dict[int, list[tuple[int, float, float, float, float, float, float]]] = defaultdict(list)
            upgrades_by_side: dict[int, list[int]] = defaultdict(list)
            upgrade_events_by_side: dict[int, list[tuple[int, str]]] = defaultdict(list)

            for ev in proto.decode_replay_tracker_events(tracker_raw):
                et = ev["_event"]
                t = int(ev["_gameloop"])
                if et in ("NNet.Replay.Tracker.SUnitBornEvent", "NNet.Replay.Tracker.SUnitInitEvent"):
                    pid = int(ev.get("m_controlPlayerId") or 0)
                    idx_u = int(ev["m_unitTagIndex"])
                    tag = (idx_u << 18) | int(ev["m_unitTagRecycle"])
                    ut = ev["m_unitTypeName"].decode("utf-8", errors="replace")
                    if pid == 0 and "MineralField" in ut:
                        mineral_tags.add(tag)
                        mineral_born_total += 1
                        continue
                    if pid not in (1, 2):
                        continue
                    unit_map[tag] = [tag, pid, t, None, ut, float(ev["m_x"]), float(ev["m_y"]), []]
                    tag_by_index[idx_u] = tag
                elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in mineral_tags:
                        mineral_died_ticks.append(t)
                    elif tag in unit_map:
                        unit_map[tag][3] = t
                elif et == "NNet.Replay.Tracker.SUnitTypeChangeEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in unit_map:
                        ut = ev["m_unitTypeName"].decode("utf-8", errors="replace")
                        unit_map[tag][7].append((t, ut))
                elif et == "NNet.Replay.Tracker.SUnitPositionsEvent":
                    first_idx = int(ev.get("m_firstUnitIndex") or 0)
                    items = ev.get("m_items") or ()
                    cur_idx = first_idx
                    for j in range(0, len(items) - 2, 3):
                        cur_idx += int(items[j])
                        tag = tag_by_index.get(cur_idx)
                        if tag is not None:
                            raw_pos_by_tag[tag].append((t, float(items[j + 1]), float(items[j + 2])))
                elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid in (1, 2):
                        uname = ev["m_upgradeTypeName"].decode("utf-8", errors="replace")
                        if is_real_upgrade(uname):
                            upgrades_by_side[pid].append(t)
                            upgrade_events_by_side[pid].append((t, uname))
                elif et == "NNet.Replay.Tracker.SPlayerStatsEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid in (1, 2):
                        st = ev.get("m_stats") or {}
                        econ_by_side[pid].append((
                            t,
                            float(st.get("m_scoreValueMineralsCurrent", 0)),
                            float(st.get("m_scoreValueVespeneCurrent", 0)),
                            float(st.get("m_scoreValueMineralsCollectionRate", 0)),
                            float(st.get("m_scoreValueVespeneCollectionRate", 0)),
                            float(st.get("m_scoreValueFoodUsed", 0)) / 4096.0,
                            float(st.get("m_scoreValueFoodMade", 0)) / 4096.0,
                        ))

        pos_ticks: dict[int, list[int]] = {}
        pos_xy: dict[int, list[tuple[float, float]]] = {}
        for itag, rows in raw_pos_by_tag.items():
            rows.sort(key=lambda r: r[0])
            pos_ticks[itag] = [r[0] for r in rows]
            pos_xy[itag] = [(r[1], r[2]) for r in rows]

        return {
            "end_tick": end_tick,
            "units": [tuple(v) for v in unit_map.values()],
            "pos_ticks": pos_ticks,
            "pos_xy": pos_xy,
            "econ_by_side": dict(econ_by_side),
            "upgrades_by_side": dict(upgrades_by_side),
            "upgrade_events_by_side": dict(upgrade_events_by_side),
            "mineral_born_total": mineral_born_total,
            "mineral_died_ticks": mineral_died_ticks,
        }
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        return None


def _pack_perspective_result(
    extracted: tuple[Any, ...],
    sp_id: int,
    schema_version: int,
) -> tuple[Any, ...] | None:
    X = extracted[0]
    if len(X) == 0:
        return None
    sp_arr = np.full((len(X),), sp_id, dtype=np.int8)
    if schema_version >= 3:
        (
            X, yp, yt, yi, rv, dv,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
        ) = extracted
        return (X, yp, yt, yi, rv, dv, sp_arr, y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw)
    X, yp, yt, yi, rv, dv = extracted
    return (X, yp, yt, yi, rv, dv, sp_arr)


def _parse_single_pro_replay(
    job: tuple[str, str, str, list[tuple[int, str, float]], int],
) -> tuple[str, str, list[tuple[Any, ...]]] | None:
    """Worker parsing one leak-free pro .SC2Replay for both perspectives."""
    sha, sp, rpath_str, sides_info, schema_version = job
    parsed = _parse_tracker_replay(Path(rpath_str))
    if parsed is None:
        return None
    sp_id = 0 if sp == "train" else 1
    perspectives: list[tuple[Any, ...]] = []
    for side_i, mu, outcome in sides_info:
        if len(mu) != 3 or mu[0] not in ("P", "T", "Z") or mu[2] not in ("P", "T", "Z"):
            continue
        opp_post = _infer_posture(parsed["units"], 3 - side_i)
        ext = _extract_perspective_rows(
            units=parsed["units"],
            pos_ticks_by_tag=parsed["pos_ticks"],
            pos_xy_by_tag=parsed["pos_xy"],
            econ_by_side=parsed["econ_by_side"],
            upgrades_by_side=parsed["upgrades_by_side"],
            our_side=side_i,
            matchup=mu,
            outcome=outcome,
            opp_posture_idx=opp_post,
            is_rush_profile=False,
            end_tick=parsed["end_tick"],
            upgrade_events_by_side=parsed["upgrade_events_by_side"],
            mineral_born_total=parsed["mineral_born_total"],
            mineral_died_ticks=parsed["mineral_died_ticks"],
            schema_version=schema_version,
        )
        packed = _pack_perspective_result(ext, sp_id, schema_version)
        if packed is not None:
            perspectives.append(packed)
    if not perspectives:
        return None
    return sha, sp, perspectives


def extract_pro_replays_macro(
    pro_manifest_path: Path,
    battles_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    *,
    exclude_shas: set[str] | None = None,
    max_games: int = 0,
    workers: int = 8,
    schema_version: int = 3,
) -> dict[str, Any]:
    """Extract 5s macro transitions directly from train/validation pro .SC2Replay files.

    Strictly gated by splits.json (`train`/`validation` ONLY), excludes all RESERVED
    expansion_contacts origins, and explicitly refuses any HSC28 cohort/path replay.
    """
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved: set[str] = set()
    if expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))
    if exclude_shas:
        reserved |= set(exclude_shas)

    outcome_by_sha: dict[tuple[str, int], float] = {}
    if battles_path.is_file():
        for row in json.loads(battles_path.read_text(encoding="utf-8")):
            sha = str(row.get("sha") or "")
            side = int(row.get("side") or 0)
            res = str(row.get("result") or "").lower()
            if sha and side in (1, 2):
                outcome_by_sha[(sha, side)] = 1.0 if res == "win" else (-1.0 if res == "loss" else 0.0)

    by_sha: dict[str, dict[str, Any]] = {}
    with pro_manifest_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            row = json.loads(line)
            sha = str(row.get("sha") or row.get("sha256") or "")
            sp = splits_map.get(sha)
            coh = str(row.get("cohort") or "")
            rpath = str(row.get("path") or row.get("replay") or "")
            if (
                not sha
                or sp not in ("train", "validation")
                or sha in reserved
                or "HSC28" in coh
                or "HSC28" in rpath
                or not rpath
                or not Path(rpath).is_file()
            ):
                continue
            side = int(row.get("side") or 0)
            mu = str(row.get("matchup") or "")
            res = str(row.get("outcome") or "").lower()
            out_val = (
                1.0
                if res == "win"
                else (-1.0 if res == "loss" else outcome_by_sha.get((sha, side), 0.0))
            )
            entry = by_sha.setdefault(sha, {"sp": sp, "path": rpath, "sides": {}})
            if side in (1, 2) and len(mu) == 3:
                entry["sides"][side] = (side, mu, out_val)

    jobs: list[tuple[str, str, str, list[tuple[int, str, float]], int]] = []
    for sha in sorted(by_sha.keys()):
        entry = by_sha[sha]
        sides_list = [entry["sides"][k] for k in sorted(entry["sides"].keys())]
        if not sides_list:
            continue
        jobs.append((sha, entry["sp"], entry["path"], sides_list, schema_version))
        if max_games > 0 and len(jobs) >= max_games:
            break

    return _collect_macro_parts(jobs, _parse_single_pro_replay, schema_version, workers, source_id=0)


def _collect_macro_parts(
    jobs: list[Any],
    worker_fn: Any,
    schema_version: int,
    workers: int,
    *,
    source_id: int,
) -> dict[str, Any]:
    feat_dim = len(MACRO_FEATURE_NAMES_V3) if schema_version >= 3 else len(MACRO_FEATURE_NAMES)
    X_parts, yp_parts, yt_parts, yi_parts, r_parts, d_parts, sp_parts = [], [], [], [], [], [], []
    yr_parts, yrv_parts, yc_parts, ycm_parts, ye_parts, yem_parts, sw_parts = [], [], [], [], [], [], []
    used_shas: dict[str, str] = {}
    games_parsed = 0

    def _consume(res: tuple[str, str, list[tuple[Any, ...]]] | None) -> None:
        nonlocal games_parsed
        if res is None:
            return
        sha_r, sp_r, persp = res
        for item in persp:
            X_parts.append(item[0])
            yp_parts.append(item[1])
            yt_parts.append(item[2])
            yi_parts.append(item[3])
            r_parts.append(item[4])
            d_parts.append(item[5])
            sp_parts.append(item[6])
            if schema_version >= 3:
                yr_parts.append(item[7])
                yrv_parts.append(item[8])
                yc_parts.append(item[9])
                ycm_parts.append(item[10])
                ye_parts.append(item[11])
                yem_parts.append(item[12])
                sw_parts.append(item[13])
        used_shas[sha_r] = sp_r
        games_parsed += 1

    if workers > 1 and len(jobs) > 4:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for out in pool.map(worker_fn, jobs, chunksize=4):
                _consume(out)
    else:
        for job in jobs:
            _consume(worker_fn(job))

    if not X_parts:
        return {"X": np.zeros((0, feat_dim), dtype=np.float32), "used_shas": {}, "games_parsed": 0}
    out_dict: dict[str, Any] = {
        "X": np.concatenate(X_parts, axis=0),
        "y_posture": np.concatenate(yp_parts, axis=0),
        "y_threats": np.concatenate(yt_parts, axis=0),
        "y_intent": np.concatenate(yi_parts, axis=0),
        "r_step": np.concatenate(r_parts, axis=0),
        "done": np.concatenate(d_parts, axis=0),
        "split": np.concatenate(sp_parts, axis=0),
        "source": np.full((sum(len(a) for a in X_parts),), source_id, dtype=np.int8),
        "used_shas": used_shas,
        "games_parsed": games_parsed,
    }
    if schema_version >= 3:
        out_dict.update({
            "y_research": np.concatenate(yr_parts, axis=0),
            "y_research_valid": np.concatenate(yrv_parts, axis=0),
            "y_comp": np.concatenate(yc_parts, axis=0),
            "y_comp_mask": np.concatenate(ycm_parts, axis=0),
            "y_endgame": np.concatenate(ye_parts, axis=0),
            "y_endgame_mask": np.concatenate(yem_parts, axis=0),
            "sample_weight": np.concatenate(sw_parts, axis=0),
        })
    return out_dict


def _parse_single_aiarena_replay(
    job: tuple[str, int, str, float, int, bool, int, int],
) -> tuple[Any, ...] | None:
    """Worker parsing one AI Arena .SC2Replay via clips._streams into 5s macro transitions."""
    rpath_str, our_side, matchup, outcome, opp_posture_idx, is_rush, sp_id, schema_version = job
    parsed = _parse_tracker_replay(Path(rpath_str))
    if parsed is None:
        return None
    ext = _extract_perspective_rows(
        units=parsed["units"],
        pos_ticks_by_tag=parsed["pos_ticks"],
        pos_xy_by_tag=parsed["pos_xy"],
        econ_by_side=parsed["econ_by_side"],
        upgrades_by_side=parsed["upgrades_by_side"],
        our_side=our_side,
        matchup=matchup,
        outcome=outcome,
        opp_posture_idx=opp_posture_idx,
        is_rush_profile=is_rush,
        end_tick=parsed["end_tick"],
        upgrade_events_by_side=parsed["upgrade_events_by_side"],
        mineral_born_total=parsed["mineral_born_total"],
        mineral_died_ticks=parsed["mineral_died_ticks"],
        schema_version=schema_version,
    )
    return _pack_perspective_result(ext, sp_id, schema_version)


def _aiarena_split_id(opp_name: str, is_recent_tail: bool) -> int:
    """Deterministic opponent-holdout + recent-time split (0=train, 1=val)."""
    if is_recent_tail:
        return 1
    h = int(hashlib.sha256(opp_name.strip().lower().encode("utf-8")).hexdigest()[:8], 16)
    return 1 if (h % 5 == 0) else 0


def extract_aiarena_macro(
    archetypes_path: Path,
    *,
    sources: tuple[str, ...] = ("prod_aiarena", "aiarena_matches", "aiarena_latest"),
    max_replays: int = 400,
    workers: int = 8,
    schema_version: int = 2,
) -> dict[str, Any]:
    """Extract 5s macro transitions from labeled external AI Arena replays."""
    feat_dim = len(MACRO_FEATURE_NAMES_V3) if schema_version >= 3 else len(MACRO_FEATURE_NAMES)
    if not archetypes_path.is_file():
        return {"X": np.zeros((0, feat_dim), dtype=np.float32), "games_parsed": 0}
    doc = json.loads(archetypes_path.read_text(encoding="utf-8"))
    candidates: list[dict[str, Any]] = []
    seen_shas: set[str] = set()
    for obs in doc.get("observations") or ():
        if obs.get("source") not in sources:
            continue
        sha = str(obs.get("sha256") or "")
        path = str(obs.get("path") or "")
        if not sha or sha in seen_shas or not path or not Path(path).is_file():
            continue
        sides = obs.get("sides") or ()
        if len(sides) != 2:
            continue
        ours = next((s for s in sides if str(s.get("participant") or "").startswith("Mothman-")), None)
        them = next((s for s in sides if s is not ours), None)
        if ours is None or them is None:
            continue
        opp_name = str(them.get("participant") or "")
        if opp_name.lower().startswith("mothman-"):
            continue
        opp_arch = str(them.get("archetype") or "")
        if opp_arch not in POSTURE_TO_IDX:
            continue
        seen_shas.add(sha)
        candidates.append({
            "sha": sha,
            "path": path,
            "our_bot": str(ours.get("participant") or ""),
            "our_side": int(ours.get("player_id") or 1),
            "matchup": str(ours.get("matchup") or ""),
            "outcome": 1.0 if ours.get("win") else -1.0,
            "opp_name": opp_name,
            "opp_posture_idx": POSTURE_TO_IDX[opp_arch],
            "mtime": Path(path).stat().st_mtime,
        })

    # Sort chronologically so newest 15% form a strict future-time holdout in validation
    candidates.sort(key=lambda r: (r["mtime"], r["sha"]))
    if max_replays > 0 and len(candidates) > max_replays:
        candidates = candidates[-max_replays:]
    tail_cut = int(len(candidates) * 0.85)

    jobs = []
    for idx, c in enumerate(candidates):
        bot_suffix = c["our_bot"].removeprefix("Mothman-")
        is_rush = bot_suffix.endswith(("R", "C"))
        sp_id = _aiarena_split_id(c["opp_name"], idx >= tail_cut)
        jobs.append((
            c["path"],
            c["our_side"],
            c["matchup"],
            c["outcome"],
            c["opp_posture_idx"],
            is_rush,
            sp_id,
            schema_version,
        ))

    results = []
    if workers > 1 and len(jobs) > 1:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for out in pool.map(_parse_single_aiarena_replay, jobs):
                if out is not None:
                    results.append(out)
    else:
        for job in jobs:
            out = _parse_single_aiarena_replay(job)
            if out is not None:
                results.append(out)

    if not results:
        return {"X": np.zeros((0, feat_dim), dtype=np.float32), "games_parsed": 0}
    X_all = np.concatenate([r[0] for r in results], axis=0)
    out_dict: dict[str, Any] = {
        "X": X_all,
        "y_posture": np.concatenate([r[1] for r in results], axis=0),
        "y_threats": np.concatenate([r[2] for r in results], axis=0),
        "y_intent": np.concatenate([r[3] for r in results], axis=0),
        "r_step": np.concatenate([r[4] for r in results], axis=0),
        "done": np.concatenate([r[5] for r in results], axis=0),
        "split": np.concatenate([r[6] for r in results], axis=0),
        "source": np.ones((len(X_all),), dtype=np.int8),
        "games_parsed": len(results),
    }
    if schema_version >= 3:
        out_dict.update({
            "y_research": np.concatenate([r[7] for r in results], axis=0),
            "y_research_valid": np.concatenate([r[8] for r in results], axis=0),
            "y_comp": np.concatenate([r[9] for r in results], axis=0),
            "y_comp_mask": np.concatenate([r[10] for r in results], axis=0),
            "y_endgame": np.concatenate([r[11] for r in results], axis=0),
            "y_endgame_mask": np.concatenate([r[12] for r in results], axis=0),
            "sample_weight": np.concatenate([r[13] for r in results], axis=0),
        })
    return out_dict


def build_macro_dataset(
    orders_path: Path | None,
    battles_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    archetypes_path: Path | None,
    out_npz: Path,
    *,
    pro_manifest_path: Path | None = None,
    schema_version: int = 2,
    summary_out: Path | None = None,
    exclude_shas: set[str] | None = None,
    max_pro_games: int = 0,
    max_aiarena_replays: int = 400,
    workers: int = 8,
) -> dict[str, Any]:
    """Build combined pro + AI Arena 5s macro meta-controller NPZ dataset with strict split audit."""
    if pro_manifest_path is not None and pro_manifest_path.is_file():
        pro = extract_pro_replays_macro(
            pro_manifest_path,
            battles_path,
            splits_path,
            expansion_contacts_path,
            exclude_shas=exclude_shas,
            max_games=max_pro_games,
            workers=workers,
            schema_version=schema_version,
        )
    elif orders_path is not None and orders_path.is_file():
        pro = extract_pro_orders_macro(
            orders_path,
            battles_path,
            splits_path,
            expansion_contacts_path,
            exclude_shas=exclude_shas,
            max_games=max_pro_games,
            workers=workers,
            schema_version=schema_version,
        )
    else:
        raise ValueError("Must supply either --pro-manifest or --orders")

    parts = [pro] if len(pro["X"]) > 0 else []
    ai_games = 0
    if archetypes_path is not None and archetypes_path.is_file() and max_aiarena_replays != 0:
        ai = extract_aiarena_macro(
            archetypes_path,
            max_replays=max_aiarena_replays,
            workers=workers,
            schema_version=schema_version,
        )
        ai_games = int(ai.get("games_parsed", 0))
        if len(ai["X"]) > 0:
            parts.append(ai)

    if not parts:
        raise ValueError("No macro transitions extracted from supplied corpora")

    X = np.concatenate([p["X"] for p in parts], axis=0)
    y_posture = np.concatenate([p["y_posture"] for p in parts], axis=0)
    y_threats = np.concatenate([p["y_threats"] for p in parts], axis=0)
    y_intent = np.concatenate([p["y_intent"] for p in parts], axis=0)
    r_step = np.concatenate([p["r_step"] for p in parts], axis=0)
    done = np.concatenate([p["done"] for p in parts], axis=0)
    split = np.concatenate([p["split"] for p in parts], axis=0)
    source = np.concatenate([p["source"] for p in parts], axis=0)

    # Next-state index for offline IQL (points to i+1 when not done, else self)
    n = len(X)
    next_idx = np.arange(n, dtype=np.int64)
    if n > 1:
        next_idx[:-1] = np.where(done[:-1], next_idx[:-1], next_idx[:-1] + 1)

    # Strict leakage guard on pro origins
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    for sha, sp in (pro.get("used_shas") or {}).items():
        if splits_map.get(sha) != sp or sp not in ("train", "validation"):
            raise ValueError(f"Split leakage detected on pro origin {sha}: {sp}")

    feat_names = MACRO_FEATURE_NAMES_V3 if schema_version >= 3 else MACRO_FEATURE_NAMES
    save_kwargs: dict[str, Any] = {
        "X": X,
        "y_posture": y_posture,
        "y_threats": y_threats,
        "y_intent": y_intent,
        "r_step": r_step,
        "done": done,
        "next_idx": next_idx,
        "split": split,
        "source": source,
        "feature_names": np.asarray(feat_names),
        "posture_names": np.asarray(POSTURE_NAMES),
        "threat_names": np.asarray(THREAT_NAMES),
        "intent_names": np.asarray(INTENT_NAMES),
    }
    if schema_version >= 3:
        y_research = np.concatenate([p["y_research"] for p in parts], axis=0)
        y_research_valid = np.concatenate([p["y_research_valid"] for p in parts], axis=0)
        y_comp = np.concatenate([p["y_comp"] for p in parts], axis=0)
        y_comp_mask = np.concatenate([p["y_comp_mask"] for p in parts], axis=0)
        y_endgame = np.concatenate([p["y_endgame"] for p in parts], axis=0)
        y_endgame_mask = np.concatenate([p["y_endgame_mask"] for p in parts], axis=0)
        sample_weight = np.concatenate([p["sample_weight"] for p in parts], axis=0)
        save_kwargs.update({
            "y_research": y_research,
            "y_research_valid": y_research_valid,
            "y_comp": y_comp,
            "y_comp_mask": y_comp_mask,
            "y_endgame": y_endgame,
            "y_endgame_mask": y_endgame_mask,
            "sample_weight": sample_weight,
            "research_names": np.asarray(RESEARCH_NAMES),
            "comp_names": np.asarray(COMP_COUNTER_NAMES),
            "endgame_names": np.asarray(ENDGAME_INTENT_NAMES),
        })

    out_npz.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(out_npz, **save_kwargs)

    tr_mask = split == 0
    va_mask = split == 1
    s35 = X[:, MACRO_FEATURE_NAMES.index("seen_nat_by_3m_flag")]

    def _nat_dist(mask: np.ndarray) -> dict[str, float]:
        if not mask.any():
            return {"present": 0.0, "unscouted": 0.0, "absent": 0.0}
        vals = s35[mask]
        return {
            "present": round(float((vals > 0.5).mean()), 4),
            "unscouted": round(float((np.abs(vals) <= 0.5).mean()), 4),
            "absent": round(float((vals < -0.5).mean()), 4),
        }

    summary: dict[str, Any] = {
        "out_npz": str(out_npz),
        "schema_version": int(schema_version),
        "feature_dim": int(X.shape[1]),
        "total_rows": int(n),
        "train_rows": int(tr_mask.sum()),
        "val_rows": int(va_mask.sum()),
        "pro_rows": int((source == 0).sum()),
        "aiarena_rows": int((source == 1).sum()),
        "pro_games_parsed": int(pro.get("games_parsed", 0)),
        "pro_train_games": sum(1 for v in (pro.get("used_shas") or {}).values() if v == "train"),
        "pro_val_games": sum(1 for v in (pro.get("used_shas") or {}).values() if v == "validation"),
        "aiarena_games_parsed": ai_games,
        "posture_counts": {POSTURE_NAMES[i]: int((y_posture == i).sum()) for i in range(len(POSTURE_NAMES))},
        "threat_pos_rate": {
            THREAT_NAMES[0]: round(float(y_threats[:, 0].mean()), 4),
            THREAT_NAMES[1]: round(float(y_threats[:, 1].mean()), 4),
        },
        "nat_signal_distribution": {
            "pro_one_base": _nat_dist((source == 0) & (y_posture == 0)),
            "pro_multi_base": _nat_dist((source == 0) & (y_posture != 0)),
            "aiarena_one_base": _nat_dist((source == 1) & (y_posture == 0)),
            "aiarena_multi_base": _nat_dist((source == 1) & (y_posture != 0)),
        },
        "intent_counts": {INTENT_NAMES[i]: int((y_intent == i).sum()) for i in range(len(INTENT_NAMES))},
        "finite_check": bool(np.isfinite(X).all() and np.isfinite(r_step).all()),
        "leakage_audit": {
            "test_origins": 0,
            "reserved_origins": 0,
        },
    }
    if schema_version >= 3:
        rv_m = save_kwargs["y_research_valid"]
        yr = save_kwargs["y_research"]
        yc = save_kwargs["y_comp"]
        ycm = save_kwargs["y_comp_mask"]
        ye = save_kwargs["y_endgame"]
        yem = save_kwargs["y_endgame_mask"]
        sw = save_kwargs["sample_weight"]
        summary["v3_heads"] = {
            "research_valid_frac": round(float(rv_m.mean()), 4),
            "research_pos_rate": {
                RESEARCH_NAMES[i]: round(float(yr[rv_m, i].mean()), 4) if rv_m.any() else 0.0
                for i in range(len(RESEARCH_NAMES))
            },
            "comp_pos_rate_in_race": {
                COMP_COUNTER_NAMES[i]: round(float(yc[ycm[:, i], i].mean()), 4) if ycm[:, i].any() else 0.0
                for i in range(len(COMP_COUNTER_NAMES))
            },
            "endgame_supervised_rows": int(yem.sum()),
            "endgame_pos_rate": {
                ENDGAME_INTENT_NAMES[i]: round(float(ye[yem, i].mean()), 4) if yem.any() else 0.0
                for i in range(len(ENDGAME_INTENT_NAMES))
            },
            "high_weight_rows": int((sw > 1.5).sum()),
            "pro_high_weight_rows": int(((sw > 1.5) & (source == 0)).sum()),
        }
    if summary_out is not None:
        summary_out.parent.mkdir(parents=True, exist_ok=True)
        summary_out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--orders", type=Path, default=None, help="Path to verified orders.gz (fallback if no --pro-manifest)")
    ap.add_argument("--pro-manifest", type=Path, default=None, help="Path to professional.jsonl (preferred for schema v3)")
    ap.add_argument("--schema-version", type=int, choices=(2, 3), default=2, help="Dataset feature/head schema version")
    ap.add_argument("--battles", type=Path, required=True, help="Path to battles.json")
    ap.add_argument("--splits", type=Path, required=True, help="Path to splits.json")
    ap.add_argument("--expansion-contacts", type=Path, required=True, help="Path to expansion_contacts.json")
    ap.add_argument("--archetypes", type=Path, default=None, help="Optional path to archetypes.json")
    ap.add_argument("--out-npz", type=Path, required=True, help="Output compressed NPZ dataset path")
    ap.add_argument("--summary-out", type=Path, default=None, help="Optional JSON summary path")
    ap.add_argument("--max-pro-games", type=int, default=0, help="Optional cap on pro games (0 = all train/val)")
    ap.add_argument("--max-aiarena-replays", type=int, default=400, help="Max AI Arena replays to parse (0 = skip)")
    ap.add_argument("--workers", type=int, default=8, help="Worker processes for replay parsing")
    args = ap.parse_args(argv)

    summary = build_macro_dataset(
        args.orders,
        args.battles,
        args.splits,
        args.expansion_contacts,
        args.archetypes,
        args.out_npz,
        pro_manifest_path=args.pro_manifest,
        schema_version=args.schema_version,
        summary_out=args.summary_out,
        max_pro_games=args.max_pro_games,
        max_aiarena_replays=args.max_aiarena_replays,
        workers=args.workers,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
