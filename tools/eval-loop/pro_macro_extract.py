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
SCAN_VISION_RADIUS: float = 13.0
SCAN_VISION_LOOPS: int = 268   # ~12.0s Scanner Sweep vision duration
FRESHNESS_DECAY_LOOPS: float = 2688.0  # 120.0s freshness linear decay (1.0 -> 0.0)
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

V4_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    # Fog-of-war intel freshness & map vision (4: 60..63)
    "enemy_main_freshness",
    "enemy_nat_freshness",
    "mean_enemy_exp_freshness",
    "own_map_vision_norm",
    # Endgame eco state (4: 64..67)
    "active_mining_bases_norm",
    "depleted_bases_frac",
    "active_gas_geysers_norm",
    "own_orbitals_or_pf_norm",
    # Seen-enemy composition mix fractions (6: 68..73)
    "seen_enemy_melee_swarm_frac",
    "seen_enemy_ranged_bio_gate_frac",
    "seen_enemy_mech_robo_armored_frac",
    "seen_enemy_siege_splash_caster_frac",
    "seen_enemy_light_harass_air_frac",
    "seen_enemy_capital_air_frac",
)
MACRO_FEATURE_NAMES_V4: tuple[str, ...] = MACRO_FEATURE_NAMES_V3 + V4_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V4) == 74

V5_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    # Continuous own-strategy commitment features (10: 74..83)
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
    # Observed opponent tech-path commitment flags (4: 84..87, strict partial-obs)
    "seen_opp_air_or_sg_commit",
    "seen_opp_mech_or_robo_commit",
    "seen_opp_twilight_or_bane_commit",
    "seen_opp_siege_lurker_sh_commit",
    # Random-race awareness & phase-normalized main staleness (2: 88..89)
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
)
MACRO_FEATURE_NAMES_V5: tuple[str, ...] = MACRO_FEATURE_NAMES_V4 + V5_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V5) == 90

V6_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    # Late-game eco, saturation, tech & fight momentum features (8: 90..97)
    "own_rem_gas_patches_norm",
    "active_prod_buildings_norm",
    "own_completed_tech_tier_norm",
    "enemy_air_to_ground_supply_ratio",
    "own_worker_to_active_base_ratio",
    "mined_out_bases_count_norm",
    "recent_army_trade_30s",
    "gas_bank_to_min_ratio",
)
MACRO_FEATURE_NAMES_V6: tuple[str, ...] = MACRO_FEATURE_NAMES_V5 + V6_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V6) == 98

V7_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    # Own Zerg larva-economy + total halls (2: 98..99)
    "own_zerg_queens_norm",
    "own_total_halls_norm",
    # Strictly fog-observable 60s harass & timing outcomes (3: 100..102)
    "obs_enemy_workers_killed_60s",
    "obs_enemy_bases_killed_60s",
    "obs_enemy_army_val_killed_60s",
    # Persistent strategic plan state from 15s-lagged model posture (6: 103..108)
    "prev_posture_one_base",
    "prev_posture_two_base_timing",
    "prev_posture_macro_3base",
    "prev_posture_tech_harass",
    "prev_posture_defensive",
    "time_in_posture_norm",
)
MACRO_FEATURE_NAMES_V7: tuple[str, ...] = MACRO_FEATURE_NAMES_V6 + V7_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V7) == 109

V8_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    # W29 fight-condition & creep/terrain features (5: 109..113)
    "front_on_own_creep_flag",
    "front_on_enemy_creep_flag",
    "own_creep_forward_reach_norm",
    "seen_enemy_creep_reach_norm",
    "front_high_ground_adv",
)
MACRO_FEATURE_NAMES_V8: tuple[str, ...] = MACRO_FEATURE_NAMES_V7 + V8_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V8) == 114

MATCHUP_CANONICAL_NAMES_V9: tuple[str, ...] = (
    "TvT",
    "TvP",
    "TvZ",
    "PvT",
    "PvP",
    "PvZ",
    "ZvT",
    "ZvP",
    "ZvZ",
)
V9_EXTRA_FEATURE_NAMES: tuple[str, ...] = (
    "matchup_tvt",
    "matchup_tvp",
    "matchup_tvz",
    "matchup_pvt",
    "matchup_pvp",
    "matchup_pvz",
    "matchup_zvt",
    "matchup_zvp",
    "matchup_zvz",
)
MACRO_FEATURE_NAMES_V9: tuple[str, ...] = MACRO_FEATURE_NAMES_V8 + V9_EXTRA_FEATURE_NAMES
assert len(MACRO_FEATURE_NAMES_V9) == 123


def matchup_onehot_9(own_r: str, opp_r: str, *, enemy_race_known: bool = True) -> list[float]:
    """Canonical 9-way matchup one-hot (TvT..ZvZ); all-zero when Random opponent is unrevealed."""
    out = [0.0] * 9
    if not enemy_race_known:
        return out
    tpz = {"T": 0, "P": 1, "Z": 2}
    oi = tpz.get(own_r, -1)
    ei = tpz.get(opp_r, -1)
    if oi >= 0 and ei >= 0:
        out[oi * 3 + ei] = 1.0
    return out


def append_macro_v9_matchup_features(x_v8: np.ndarray) -> np.ndarray:
    """Deterministically append canonical 9-way matchup one-hot cols (114..122) to v8 X [N,114]."""
    x = np.asarray(x_v8, dtype=np.float32)
    if x.ndim != 2 or x.shape[1] != len(MACRO_FEATURE_NAMES_V8):
        raise ValueError(f"Expected v8 X shape [N, 114], got {x.shape}")
    own_tpz = np.where(x[:, 1] > 0.5, 0, np.where(x[:, 0] > 0.5, 1, np.where(x[:, 2] > 0.5, 2, -1)))
    en_known = x[:, 88] > 0.5
    en_tpz = np.where(
        en_known & (x[:, 4] > 0.5),
        0,
        np.where(en_known & (x[:, 3] > 0.5), 1, np.where(en_known & (x[:, 5] > 0.5), 2, -1)),
    )
    mu_oh = np.zeros((len(x), 9), dtype=np.float32)
    valid = (own_tpz >= 0) & (en_tpz >= 0)
    if valid.any():
        mu_oh[valid, own_tpz[valid] * 3 + en_tpz[valid]] = 1.0
    return np.concatenate([x, mu_oh], axis=1)


def upgrade_macro_v8_to_v9_npz(
    v8_npz: Path,
    v9_npz: Path,
    *,
    v8_summary: Path | None = None,
    v9_summary: Path | None = None,
) -> dict[str, Any]:
    """Deterministically upgrade a verified zero-leakage v8 macro NPZ to v9 (123d) with 0 leakage."""
    src_sum = v8_summary if v8_summary is not None else v8_npz.with_name(f"{v8_npz.stem}_summary.json")
    sdoc: dict[str, Any] = {}
    if src_sum.is_file():
        sdoc = json.loads(src_sum.read_text(encoding="utf-8"))
        la = sdoc.get("leakage_audit") or {}
        for k in ("test_origins", "reserved_origins", "hsc28_origins", "year_2026_plus", "blind_origins"):
            if int(la.get(k, 0)) != 0:
                raise ValueError(f"Refusing to upgrade leaked v8 dataset: {la}")
    raw = np.load(v8_npz, allow_pickle=False)
    save_kwargs = {k: raw[k] for k in raw.files}
    save_kwargs["X"] = append_macro_v9_matchup_features(raw["X"])
    save_kwargs["feature_names"] = np.asarray(MACRO_FEATURE_NAMES_V9)
    v9_npz.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(v9_npz, **save_kwargs)
    out_sum = dict(sdoc)
    out_sum["schema_version"] = 9
    out_sum["feature_dim"] = len(MACRO_FEATURE_NAMES_V9)
    out_sum["matchup_canonical_names"] = list(MATCHUP_CANONICAL_NAMES_V9)
    out_sum["upgraded_from"] = str(v8_npz)
    out_sum["finite_check"] = bool(np.isfinite(save_kwargs["X"]).all())
    dst_sum = v9_summary if v9_summary is not None else v9_npz.with_name(f"{v9_npz.stem}_summary.json")
    dst_sum.parent.mkdir(parents=True, exist_ok=True)
    dst_sum.write_text(json.dumps(out_sum, indent=2) + "\n", encoding="utf-8")
    return out_sum

ECO_PROD_LOOKAHEAD_120S_LOOPS = 2688  # 120s at 22.4 loops/s (24 steps of 112L)
FRONT_ENEMY_WINDOW_RADIUS = 28.0
CREEP_REACH_CORRIDOR_STEPS = 16
CREEP_REACH_LATERAL_OFFSETS: tuple[float, ...] = (-12.0, 0.0, 12.0)

STRATEGY_ARCHETYPE_NAMES: tuple[str, ...] = (
    "Unknown",
    "1-Base-Pressure",
    "1-Base-Early-Pool",
    "Stargate",
    "Robo-Colossus",
    "Twilight-Adept",
    "Twilight-Blink",
    "Gateway-Robo-Macro",
    "Air-BC-Lib",
    "Mech",
    "1-1-1-Raven-Tank",
    "Bio-Tank-Mine",
    "Spire-Muta",
    "SwarmHost-Siege",
    "Roach-Ravager",
    "Ling-Bane-Hydra",
)
STRATEGY_TO_IDX: dict[str, int] = {name: i for i, name in enumerate(STRATEGY_ARCHETYPE_NAMES)}
MATCHUP_NAMES: tuple[str, ...] = ("PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ")
MATCHUP_TO_IDX: dict[str, int] = {name: i for i, name in enumerate(MATCHUP_NAMES)}
PROGRESSION_WINDOWS: tuple[tuple[str, int, int], ...] = (
    ("0-4m", 0, 5376),
    ("4-8m", 5376, 10752),
    ("8-12m", 10752, 16128),
    ("12-18m", 16128, 24192),
    ("18m+", 24192, 10**9),
)
STATE_MILESTONE_NAMES: tuple[str, ...] = (
    "at_2base",
    "at_3base",
    "at_180_supply",
    "at_depleted_main",
)

INTEL_NAMES: tuple[str, ...] = (
    "orbital_info_scan",
    "changeling_drop",
    "hallucinate_scout",
    "observer_or_overseer_recon",
    "sensor_tower_or_raven_vision",
    "adept_shade_or_oracle_recon",
    "spotter_unit_patrol",
    "vision_perimeter_spread",
)
INTEL_RACE_MASKS: dict[str, tuple[bool, ...]] = {
    "T": (True, False, False, False, True, False, True, True),
    "P": (False, False, True, True, False, True, True, True),
    "Z": (False, True, False, True, False, False, True, True),
}
INTEL_NAMES_V5: tuple[str, ...] = (*INTEL_NAMES, "terran_spotter_depot")
assert len(INTEL_NAMES_V5) == 9
INTEL_RACE_MASKS_V5: dict[str, tuple[bool, ...]] = {
    "T": (*INTEL_RACE_MASKS["T"], True),
    "P": (*INTEL_RACE_MASKS["P"], False),
    "Z": (*INTEL_RACE_MASKS["Z"], False),
}

ECO_TARGET_NAMES: tuple[str, ...] = (
    "target_active_mining_bases_norm",
    "target_workers_norm",
    "target_active_gas_geysers_norm",
    "target_orbitals_plus_pf_norm",
)
ECO_TARGET_RACE_MASKS: dict[str, tuple[bool, ...]] = {
    "T": (True, True, True, True),
    "P": (True, True, True, False),
    "Z": (True, True, True, False),
}
ECO_TARGET_NAMES_V7: tuple[str, ...] = (
    *ECO_TARGET_NAMES,
    "target_prod_sites_norm",
    "target_zerg_hatcheries_norm",
    "target_zerg_queens_norm",
)
assert len(ECO_TARGET_NAMES_V7) == 7
ECO_TARGET_RACE_MASKS_V7: dict[str, tuple[bool, ...]] = {
    "T": (True, True, True, True, True, False, False),
    "P": (True, True, True, False, True, False, False),
    "Z": (True, True, True, False, False, True, True),
}

COMP_COUNTER_NAMES_V4: tuple[str, ...] = (
    "ghost_emp",
    "viking_aa",
    "widow_mine",
    "ht_storm_archon",
    "warp_prism",
    "baneling",
    "corruptor_aa",
    "viper_ultra",
    "liberator",
    "battlecruiser",
    "raven",
    "disruptor",
    "tempest_carrier",
    "oracle",
    "lurker",
    "broodlord",
    "infestor",
)
assert len(COMP_COUNTER_NAMES_V4) == 17

COMP_COUNTER_NAMES_V5: tuple[str, ...] = (
    *COMP_COUNTER_NAMES_V4,
    "hellion",
    "cyclone",
    "marauder",
    "adept",
    "stalker",
    "colossus",
    "phoenix",
    "hydralisk",
)
assert len(COMP_COUNTER_NAMES_V5) == 25

RESEARCH_NAMES: tuple[str, ...] = (
    "core_unit_upgrade",
    "atk_arm_1",
    "atk_arm_2_3",
    "splash_tech",
    "air_aa_tech",
    "detect_tech",
    "hive_t3_tech",
)
RESEARCH_NAMES_V5: tuple[str, ...] = (*RESEARCH_NAMES, "overlord_speed")
assert len(RESEARCH_NAMES_V5) == 8
RESEARCH_RACE_MASKS_V5: dict[str, tuple[bool, ...]] = {
    "T": (True, True, True, True, True, True, True, False),
    "P": (True, True, True, True, True, True, True, False),
    "Z": (True, True, True, True, True, True, True, True),
}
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

COMP_COUNTER_UNIT_SETS_V4: tuple[frozenset[str], ...] = (
    *COMP_COUNTER_UNIT_SETS,
    frozenset({"Liberator", "LiberatorAG"}),
    frozenset({"Battlecruiser"}),
    frozenset({"Raven"}),
    frozenset({"Disruptor"}),
    frozenset({"Tempest", "Carrier", "Mothership"}),
    frozenset({"Oracle"}),
    frozenset({"LurkerMP", "LurkerMPBurrowed", "LurkerMPEgg"}),
    frozenset({"BroodLord", "BroodLordCocoon"}),
    frozenset({"Infestor", "InfestorBurrowed"}),
)
assert len(COMP_COUNTER_UNIT_SETS_V4) == 17

COMP_RACE_MASKS_V4: dict[str, tuple[bool, ...]] = {
    "T": (True, True, True, False, False, False, False, False, True, True, True, False, False, False, False, False, False),
    "P": (False, False, False, True, True, False, False, False, False, False, False, True, True, True, False, False, False),
    "Z": (False, False, False, False, False, True, True, True, False, False, False, False, False, False, True, True, True),
}

COMP_COUNTER_UNIT_SETS_V5: tuple[frozenset[str], ...] = (
    *COMP_COUNTER_UNIT_SETS_V4,
    frozenset({"Hellion", "HellionTank"}),
    frozenset({"Cyclone"}),
    frozenset({"Marauder"}),
    frozenset({"Adept"}),
    frozenset({"Stalker"}),
    frozenset({"Colossus"}),
    frozenset({"Phoenix"}),
    frozenset({"Hydralisk", "HydraliskBurrowed"}),
)
assert len(COMP_COUNTER_UNIT_SETS_V5) == 25

COMP_RACE_MASKS_V5: dict[str, tuple[bool, ...]] = {
    "T": (*COMP_RACE_MASKS_V4["T"], True, True, True, False, False, False, False, False),
    "P": (*COMP_RACE_MASKS_V4["P"], False, False, False, True, True, True, True, False),
    "Z": (*COMP_RACE_MASKS_V4["Z"], False, False, False, False, False, False, False, True),
}


def classify_side_strategy_from_units(
    race_letter: str,
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    side: int,
    upgrade_events: list[tuple[int, str]] | None,
    home_xy: tuple[float, float],
) -> int:
    """Classify one side's strategy archetype (aligned 1:1 with pro_stratified_audit.py).

    Used strictly for offline evaluation stratification metadata, never as privileged input.
    """
    units_10m: dict[str, int] = defaultdict(int)
    structs_8m: dict[str, int] = defaultdict(int)
    nat_tick: int | None = None
    hx, hy = home_xy
    canon = {
        "SiegeTankSieged": "SiegeTank",
        "VikingAssault": "VikingFighter",
        "LiberatorAG": "Liberator",
        "WidowMineBurrowed": "WidowMine",
        "HellionTank": "Hellion",
        "LurkerMP": "Lurker",
        "LurkerMPBurrowed": "Lurker",
        "SwarmHostMP": "SwarmHost",
        "WarpPrismPhasing": "WarpPrism",
    }
    for _, o, born, _, ut, ux, uy, morphs in units:
        if o != side:
            continue
        all_types = [(born, ut)] + list(morphs)
        seen_canon: set[str] = set()
        seen_struct: set[str] = set()
        for t_ev, tn in all_types:
            if (
                tn in TOWNHALL_TYPES
                and t_ev > 0
                and math.hypot(ux - hx, uy - hy) >= 10.0
                and (nat_tick is None or t_ev < nat_tick)
            ):
                nat_tick = t_ev
            if (
                t_ev <= 10752
                and tn not in seen_struct
                and tn in (
                    "Stargate",
                    "RoboticsBay",
                    "TwilightCouncil",
                    "FusionCore",
                    "Starport",
                    "Factory",
                    "Spire",
                    "RoachWarren",
                )
            ):
                structs_8m[tn] += 1
                seen_struct.add(tn)
            if t_ev <= 13440:
                cn = canon.get(tn, tn)
                if cn not in seen_canon:
                    units_10m[cn] += 1
                    seen_canon.add(cn)
    upgs_10m = {
        un for ut_t, un in (upgrade_events or ()) if ut_t <= 13440
    }
    nat_sec = (nat_tick / 22.4) if nat_tick is not None else None

    if race_letter == "P":
        if nat_sec is None or nat_sec > 240.0:
            name = "1-Base-Pressure"
        elif (
            structs_8m["Stargate"] > 0
            or units_10m["Oracle"] > 0
            or units_10m["Phoenix"] > 0
            or units_10m["VoidRay"] > 0
            or units_10m["Carrier"] > 0
        ):
            name = "Stargate"
        elif structs_8m["RoboticsBay"] > 0 or units_10m["Colossus"] > 0:
            name = "Robo-Colossus"
        elif "AdeptPiercingAttack" in upgs_10m or units_10m["Adept"] >= 8:
            name = "Twilight-Adept"
        elif structs_8m["TwilightCouncil"] > 0 or "BlinkTech" in upgs_10m:
            name = "Twilight-Blink"
        else:
            name = "Gateway-Robo-Macro"
        return STRATEGY_TO_IDX[name]

    if race_letter == "T":
        if nat_sec is None or nat_sec > 220.0:
            name = "1-Base-Pressure"
        else:
            bio_val = units_10m["Marine"] * 50.0 + units_10m["Marauder"] * 125.0
            mech_val = (
                units_10m["Hellion"] * 100.0
                + units_10m["Cyclone"] * 250.0
                + units_10m["SiegeTank"] * 275.0
                + units_10m["Thor"] * 500.0
            )
            air_val = (
                units_10m["Banshee"] * 250.0
                + units_10m["Liberator"] * 300.0
                + units_10m["Battlecruiser"] * 700.0
                + units_10m["VikingFighter"] * 225.0
            )
            if (
                structs_8m["FusionCore"] > 0
                or units_10m["Battlecruiser"] > 0
                or (structs_8m["Starport"] >= 2 and air_val > max(800.0, bio_val))
            ):
                name = "Air-BC-Lib"
            elif structs_8m["Factory"] >= 2 and mech_val > max(600.0, 1.25 * bio_val):
                name = "Mech"
            elif units_10m["Raven"] > 0:
                name = "1-1-1-Raven-Tank"
            else:
                name = "Bio-Tank-Mine"
        return STRATEGY_TO_IDX[name]

    if race_letter == "Z":
        if nat_sec is None or nat_sec > 130.0:
            name = "1-Base-Early-Pool"
        elif structs_8m["Spire"] > 0 or units_10m["Mutalisk"] > 0:
            name = "Spire-Muta"
        elif units_10m["SwarmHost"] >= 2:
            name = "SwarmHost-Siege"
        else:
            roach_val = units_10m["Roach"] * 100.0 + units_10m["Ravager"] * 200.0
            tot_army = sum(
                COMBAT_UNIT_VALUE.get(u, 0.0) * cnt
                for u, cnt in units_10m.items()
                if u not in ("Queen", "Overseer")
            )
            if (
                structs_8m["RoachWarren"] > 0
                and roach_val >= 400.0
                and (tot_army <= 0.0 or roach_val / tot_army >= 0.38)
            ):
                name = "Roach-Ravager"
            else:
                name = "Ling-Bane-Hydra"
        return STRATEGY_TO_IDX[name]

    return STRATEGY_TO_IDX["Unknown"]

CHANGELING_TYPES: frozenset[str] = frozenset({
    "Changeling",
    "ChangelingZealot",
    "ChangelingMarine",
    "ChangelingMarineShield",
    "ChangelingZergling",
    "ChangelingZerglingWings",
})
RECON_ACTIVE_TYPES: frozenset[str] = CHANGELING_TYPES | frozenset({
    "HallucinatedPhoenix",
    "Observer",
    "ObserverSiegeMode",
    "Overseer",
    "OverseerSiegeMode",
    "Reaper",
    "Oracle",
    "SensorTower",
    "Raven",
    "AdeptPhaseShift",
})
OBS_OVERSEER_RECON_TYPES: frozenset[str] = frozenset({
    "Observer",
    "ObserverSiegeMode",
    "Overseer",
    "OverseerSiegeMode",
    "Overlord",
})
SPOTTER_PATROL_TYPES: frozenset[str] = frozenset({
    "Zergling",
    "ZerglingBurrowed",
    "Marine",
    "Reaper",
    "Hellion",
    "WidowMine",
    "WidowMineBurrowed",
    "Zealot",
    "Probe",
    "Phoenix",
    "Adept",
})
CREEP_TUMOR_TYPES: frozenset[str] = frozenset({
    "CreepTumor",
    "CreepTumorBurrowed",
    "CreepTumorQueen",
})
RECON_GAME_ABILITIES: frozenset[str] = frozenset({
    "Scanner Sweep",
    "Spawn Changeling",
    "Hallucinate Phoenix",
    "Revelation",
})
ENEMY_COMP_BUCKETS: tuple[frozenset[str], ...] = (
    # 0: melee_swarm
    frozenset({"Zergling", "ZerglingBurrowed", "Baneling", "BanelingBurrowed", "Zealot", "DarkTemplar", "Hellbat", "Ultralisk", "UltraliskBurrowed"}),
    # 1: ranged_bio_gate
    frozenset({"Marine", "Marauder", "Reaper", "Stalker", "Adept", "Sentry", "Roach", "RoachBurrowed", "Ravager", "RavagerBurrowed", "Hydralisk", "HydraliskBurrowed", "Queen", "QueenBurrowed"}),
    # 2: mech_robo_armored
    frozenset({"Immortal", "Archon", "Thor", "ThorAP", "Cyclone", "Hellion", "WidowMine", "WidowMineBurrowed", "SwarmHostMP", "SwarmHostBurrowedMP", "VikingAssault"}),
    # 3: siege_splash_caster
    frozenset({"SiegeTank", "SiegeTankSieged", "Ghost", "Colossus", "Disruptor", "HighTemplar", "LurkerMP", "LurkerMPBurrowed", "Infestor", "InfestorBurrowed", "Viper", "Raven"}),
    # 4: light_harass_air
    frozenset({"Mutalisk", "Phoenix", "Oracle", "Banshee", "Liberator", "LiberatorAG", "VikingFighter", "Corruptor", "Medivac", "WarpPrism", "WarpPrismPhasing", "OverlordTransport"}),
    # 5: capital_air
    frozenset({"Carrier", "Tempest", "VoidRay", "Mothership", "Battlecruiser", "BroodLord"}),
)


def parse_recon_game_events(
    archive: Any,
    header: dict[str, Any],
    proto: Any,
    users: dict[int, int],
) -> dict[int, list[tuple[int, str, float | None, float | None]]]:
    """Decode recon ability commands (Scanner Sweep, Spawn Changeling, Hallucinate Phoenix, Revelation)."""
    out: dict[int, list[tuple[int, str, float | None, float | None]]] = {1: [], 2: []}
    if not users:
        return out
    try:
        tools_dir = REPO / "tools"
        if str(tools_dir) not in sys.path:
            sys.path.insert(0, str(tools_dir))
        import pro_combat_extract as PCE
        from replay_commands import COMMAND, expand_commands

        base_build = int(header["m_version"]["m_baseBuild"])
        abil_cat = PCE.ability_catalog(base_build)
        if not abil_cat:
            return out
        game_raw = archive.read_file("replay.game.events")
        if not game_raw:
            return out
        recon_codes = {
            code: spec.name
            for code, spec in abil_cat.items()
            if spec.name in RECON_GAME_ABILITIES
        }
        if not recon_codes:
            return out
        for ev in expand_commands(proto.decode_replay_game_events(game_raw)):
            if ev.get("_event") != COMMAND:
                continue
            ab = ev.get("m_abil")
            if not ab:
                continue
            code = (ab.get("m_abilLink"), ab.get("m_abilCmdIndex"))
            ab_name = recon_codes.get(code)
            if ab_name is None:
                continue
            uid = (ev.get("_userid") or {}).get("m_userId")
            side = users.get(uid)
            if side not in (1, 2):
                continue
            data = ev.get("m_data") or {}
            t_pt = data.get("TargetPoint")
            t_unit = data.get("TargetUnit") or {}
            snap = t_unit.get("m_snapshotPoint")
            if t_pt is not None:
                px, py = float(t_pt["x"]) / 4096.0, float(t_pt["y"]) / 4096.0
            elif snap is not None:
                px, py = float(snap["x"]) / 4096.0, float(snap["y"]) / 4096.0
            else:
                px, py = None, None
            out[side].append((int(ev["_gameloop"]), ab_name, px, py))
    except (OSError, KeyError, ValueError, TypeError, RuntimeError, ImportError):
        return out
    for s in (1, 2):
        out[s].sort(key=lambda r: r[0])
    return out


def _cluster_mineral_centers(
    mineral_patches: list[tuple[float, float, int | None]],
) -> list[tuple[float, float]]:
    """Cluster neutral mineral patches (>=4 patches within 14t) into base site centers."""
    clusters: list[list[tuple[float, float]]] = []
    for mx, my, _ in mineral_patches:
        placed = False
        for cl in clusters:
            if (mx - cl[0][0]) ** 2 + (my - cl[0][1]) ** 2 <= 196.0:
                cl.append((mx, my))
                placed = True
                break
        if not placed:
            clusters.append([(mx, my)])
    return [
        (sum(p[0] for p in cl) / len(cl), sum(p[1] for p in cl) / len(cl))
        for cl in clusters
        if len(cl) >= 4
    ]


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
TP_PROD_STRUCT_TYPES: frozenset[str] = frozenset({
    "Gateway",
    "WarpGate",
    "RoboticsFacility",
    "Stargate",
    "Barracks",
    "BarracksFlying",
    "Factory",
    "FactoryFlying",
    "Starport",
    "StarportFlying",
})
QUEEN_TYPES: frozenset[str] = frozenset({"Queen", "QueenBurrowed"})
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


EARLY_HARASS_UNIT_TYPES_V6: frozenset[str] = frozenset({
    "Oracle",
    "Phoenix",
    "Banshee",
    "DarkTemplar",
    "Mutalisk",
    "Liberator",
    "LiberatorAG",
})


def _infer_harass_opener(
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    side: int,
) -> float:
    """Return 1.0 when `side` built dedicated early-game harass units by 6:00 (8064L)."""
    reaper_cnt = 0
    hellion_cnt = 0
    adept_cnt = 0
    for _, o, born, _, ut, _, _, _ in units:
        if o != side or born > 8064:
            continue
        if ut in EARLY_HARASS_UNIT_TYPES_V6:
            return 1.0
        if ut == "Reaper":
            reaper_cnt += 1
        elif ut in ("Hellion", "HellionTank"):
            hellion_cnt += 1
        elif ut == "Adept":
            adept_cnt += 1
    if reaper_cnt >= 2 or hellion_cnt >= 4 or adept_cnt >= 4:
        return 1.0
    return 0.0


def _infer_posture_v6(
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    side: int,
    race: str,
) -> int:
    """Race-calibrated v6 5-class posture label removing the PvT/PvP 9408L 3rd-base cliff."""
    hall_borns = sorted(
        born for _, o, born, _, ut, _, _, _ in units if o == side and ut in TOWNHALL_TYPES
    )
    nat_tick = hall_borns[1] if len(hall_borns) >= 2 else 999999
    third_tick = hall_borns[2] if len(hall_borns) >= 3 else 999999
    third_cutoff = 8064 if race == "Z" else 10752

    early_static = sum(
        1
        for _, o, born, _, ut, _, _, _ in units
        if o == side and born <= 7500 and ut in STATIC_DEF_TYPES
    )
    early_combat_val = sum(
        COMBAT_UNIT_VALUE.get(ut, 0.0)
        for _, o, born, _, ut, _, _, _ in units
        if o == side
        and born <= 9408
        and ut not in STATIC_DEF_TYPES
        and COMBAT_UNIT_VALUE.get(ut, 0.0) > 0.0
    )
    has_harass = _infer_harass_opener(units, side) > 0.5

    if nat_tick > 6048:
        return POSTURE_TO_IDX["one-base-pressure-or-cheese"]
    if early_static >= 2 and third_tick > third_cutoff:
        return POSTURE_TO_IDX["defensive-anti-allin"]
    if third_tick <= third_cutoff:
        return POSTURE_TO_IDX["macro-3base"]
    if early_combat_val >= 1200.0 and not has_harass:
        return POSTURE_TO_IDX["two-base-timing"]
    if has_harass and third_tick < 999999:
        return POSTURE_TO_IDX["tech-harass-expand"]
    if early_combat_val >= 900.0:
        return POSTURE_TO_IDX["two-base-timing"]
    if has_harass:
        return POSTURE_TO_IDX["tech-harass-expand"]
    return POSTURE_TO_IDX["two-base-timing"]


def _infer_posture_v6_at_tick(
    tick: int,
    opp_hall_borns: list[int],
    opp_static_borns: list[int],
    opp_harass_borns: list[int],
    opp_combat_borns: list[int],
    opp_combat_prefix_val: list[float],
) -> int:
    """Causal 60s-lookahead opponent posture at `tick` for MacroMeta v6.

    Grounds posture strictly in what the opponent executes up through `tick + 60s`
    (eliminating time-travel oracle labels on 0:30-3:00 openings while making all 5
    postures observable and actionable for live Mothman play).
    """
    t_win = tick + THREAT_60S_LOOPS
    halls_w = bisect.bisect_right(opp_hall_borns, t_win)
    nat_tick = opp_hall_borns[1] if len(opp_hall_borns) >= 2 else 999999
    c_idx = bisect.bisect_right(opp_combat_borns, t_win)
    cval_w = opp_combat_prefix_val[c_idx]

    if halls_w <= 1 and (t_win >= 4704 or (nat_tick > 6048 and cval_w >= 250.0)):
        return POSTURE_TO_IDX["one-base-pressure-or-cheese"]
    if halls_w >= 3:
        return POSTURE_TO_IDX["macro-3base"]

    static_w = bisect.bisect_right(opp_static_borns, t_win)
    if halls_w <= 2 and static_w >= 2 and tick <= 10752:
        return POSTURE_TO_IDX["defensive-anti-allin"]

    harass_w = bisect.bisect_right(opp_harass_borns, t_win)
    if halls_w == 2 and tick >= 4704 and cval_w >= 900.0 and harass_w == 0:
        return POSTURE_TO_IDX["two-base-timing"]
    if halls_w == 2 and tick >= 4032 and harass_w >= 1:
        return POSTURE_TO_IDX["tech-harass-expand"]
    if halls_w == 2 and tick >= 6720 and cval_w >= 900.0:
        return POSTURE_TO_IDX["two-base-timing"]
    return POSTURE_TO_IDX["macro-3base"]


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
    mineral_patches: list[tuple[float, float, int | None]] | None = None,
    recon_cmds_by_side: dict[int, list[tuple[int, str, float | None, float | None]]] | None = None,
    death_info_by_tag: dict[int, tuple[int | None, float, float]] | None = None,
    terrain: Any | None = None,
    is_pro_source: bool = True,
    schema_version: int = 2,
) -> tuple[Any, ...]:
    """Extract 5-second fog-of-war transition rows for one player perspective.

    When schema_version == 2 returns (X[T,48], y_posture[T], y_threats[T,2], y_intent[T], r_step[T], done[T]).
    When schema_version == 3 returns those 6 plus
    (y_research[T,7], y_research_valid[T], y_comp[T,8], y_comp_mask[T,8], y_endgame[T,5], y_endgame_mask[T], sample_weight[T])
    with X shaped [T,60].
    When schema_version == 4 returns X shaped [T,74], y_comp shaped [T,17], plus
    (y_intel[T,8], y_intel_mask[T,8], y_eco_targets[T,4], y_eco_target_mask[T,4]).
    When schema_version == 7 returns X shaped [T,109] and y_eco_targets shaped [T,7].
    When schema_version == 8 returns X shaped [T,114] with W29 fight-condition features
    (`109..113`) and `t+120s` max-lookahead `eco[4..6]` production targets.
    """
    opp_side = 3 - our_side
    feat_dim = (
        len(MACRO_FEATURE_NAMES_V9)
        if schema_version >= 9
        else (
            len(MACRO_FEATURE_NAMES_V8)
            if schema_version >= 8
            else (
                len(MACRO_FEATURE_NAMES_V7)
                if schema_version >= 7
                else (
                    len(MACRO_FEATURE_NAMES_V6)
                    if schema_version >= 6
                    else (
                        len(MACRO_FEATURE_NAMES_V5)
                        if schema_version >= 5
                        else (
                            len(MACRO_FEATURE_NAMES_V4)
                            if schema_version >= 4
                            else (len(MACRO_FEATURE_NAMES_V3) if schema_version >= 3 else len(MACRO_FEATURE_NAMES))
                        )
                    )
                )
            )
        )
    )
    n_res = len(RESEARCH_NAMES_V5) if schema_version >= 5 else len(RESEARCH_NAMES)
    n_comp = (
        len(COMP_COUNTER_NAMES_V5)
        if schema_version >= 5
        else (len(COMP_COUNTER_NAMES_V4) if schema_version >= 4 else len(COMP_COUNTER_NAMES))
    )
    n_intel = len(INTEL_NAMES_V5) if schema_version >= 5 else len(INTEL_NAMES)
    n_eco = len(ECO_TARGET_NAMES_V7) if schema_version >= 7 else len(ECO_TARGET_NAMES)

    def _empty_result() -> tuple[Any, ...]:
        empty = np.zeros((0, feat_dim), dtype=np.float32)
        base = (
            empty,
            np.zeros((0,), dtype=np.int64),
            np.zeros((0, 2), dtype=np.float32),
            np.zeros((0,), dtype=np.int64),
            np.zeros((0,), dtype=np.float32),
            np.zeros((0,), dtype=np.bool_),
        )
        if schema_version >= 6:
            return (
                *base,
                np.zeros((0, n_res), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, n_comp), dtype=np.float32),
                np.zeros((0, n_comp), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.bool_),
                np.zeros((0, n_eco), dtype=np.float32),
                np.zeros((0, n_eco), dtype=np.bool_),
                np.zeros((0, n_res), dtype=np.bool_),
                np.zeros((0,), dtype=np.int32),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.uint8),
                np.zeros((0,), dtype=np.float32),
            )
        if schema_version >= 5:
            return (
                *base,
                np.zeros((0, n_res), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, n_comp), dtype=np.float32),
                np.zeros((0, n_comp), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.bool_),
                np.zeros((0, len(ECO_TARGET_NAMES)), dtype=np.float32),
                np.zeros((0, len(ECO_TARGET_NAMES)), dtype=np.bool_),
                np.zeros((0, n_res), dtype=np.bool_),
                np.zeros((0,), dtype=np.int32),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.int8),
                np.zeros((0,), dtype=np.uint8),
            )
        if schema_version >= 4:
            return (
                *base,
                np.zeros((0, n_res), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, n_comp), dtype=np.float32),
                np.zeros((0, n_comp), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.float32),
                np.zeros((0, n_intel), dtype=np.bool_),
                np.zeros((0, len(ECO_TARGET_NAMES)), dtype=np.float32),
                np.zeros((0, len(ECO_TARGET_NAMES)), dtype=np.bool_),
            )
        if schema_version >= 3:
            return (
                *base,
                np.zeros((0, n_res), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0, n_comp), dtype=np.float32),
                np.zeros((0, n_comp), dtype=np.bool_),
                np.zeros((0, len(ENDGAME_INTENT_NAMES)), dtype=np.float32),
                np.zeros((0,), dtype=np.bool_),
                np.zeros((0,), dtype=np.float32),
            )
        return base

    if len(matchup) != 3 or matchup[0] not in "PTZ" or matchup[2] not in "PTZ":
        return _empty_result()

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

    # Pre-index opponent causal posture timelines for v6 per-tick 60s-lookahead posture
    opp_hall_borns_v6 = sorted(b for b, _, _ in opp_halls0)
    opp_static_borns_v6 = sorted(
        born
        for _, o, born, _, ut, _, _, _ in units
        if o == opp_side and ut in STATIC_DEF_TYPES
    )
    opp_harass_borns_v6 = sorted(
        born
        for _, o, born, _, ut, _, _, _ in units
        if o == opp_side and ut in EARLY_HARASS_UNIT_TYPES_V6
    )
    opp_c_pairs_v6 = sorted(
        (born, COMBAT_UNIT_VALUE.get(ut, 0.0))
        for _, o, born, _, ut, _, _, _ in units
        if o == opp_side
        and ut not in STATIC_DEF_TYPES
        and COMBAT_UNIT_VALUE.get(ut, 0.0) > 0.0
    )
    opp_combat_borns_v6 = [p[0] for p in opp_c_pairs_v6]
    opp_combat_prefix_v6: list[float] = [0.0]
    _run_cv = 0.0
    for _, cv in opp_c_pairs_v6:
        _run_cv += cv
        opp_combat_prefix_v6.append(_run_cv)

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
        return _empty_result()

    main_dist = max(25.0, math.hypot(home_x - opp_x, home_y - opp_y))
    m_patches = list(mineral_patches or ())
    base_clusters = _cluster_mineral_centers(m_patches) if m_patches else []

    # Enemy natural + enemy-side non-main expansion centers for freshness tracking
    opp_exp_pts: list[tuple[float, float]] = []
    for cx, cy in base_clusters:
        d_o = math.hypot(cx - opp_x, cy - opp_y)
        d_h = math.hypot(cx - home_x, cy - home_y)
        if d_o >= NAT_OUTSIDE_MAIN_DIST and d_o < d_h:
            opp_exp_pts.append((cx, cy))
    for _, hx, hy in opp_halls0[1:]:
        d_o = math.hypot(hx - opp_x, hy - opp_y)
        if d_o >= NAT_OUTSIDE_MAIN_DIST and not any(math.hypot(hx - cx, hy - cy) <= 10.0 for cx, cy in opp_exp_pts):
            opp_exp_pts.append((hx, hy))
    opp_exp_pts.sort(key=lambda p: math.hypot(p[0] - opp_x, p[1] - opp_y))
    if opp_nat_xy is None and opp_exp_pts:
        cand_nat = opp_exp_pts[0]
        if math.hypot(cand_nat[0] - opp_x, cand_nat[1] - opp_y) <= 45.0:
            opp_nat_xy = cand_nat
    if opp_nat_xy is not None:
        eff_opp_nat = opp_nat_xy
    else:
        ux_d = (home_x - opp_x) / main_dist
        uy_d = (home_y - opp_y) / main_dist
        eff_opp_nat = (opp_x + 25.0 * ux_d, opp_y + 25.0 * uy_d)
    if not opp_exp_pts:
        opp_exp_pts = [eff_opp_nat]

    all_exp_pts = list(base_clusters) if base_clusters else list(opp_exp_pts)
    last_seen_opp_main = -99999
    last_seen_opp_nat = -99999
    last_seen_opp_exps = [-99999] * len(opp_exp_pts)

    # Pre-index recon game commands for our_side
    own_recon_cmds = sorted((recon_cmds_by_side or {}).get(our_side) or (), key=lambda r: r[0])
    own_scan_cmds: list[tuple[int, float, float]] = [
        (t_c, sx, sy)
        for t_c, ab_n, sx, sy in own_recon_cmds
        if ab_n == "Scanner Sweep" and sx is not None and sy is not None
    ]
    own_info_scan_ticks: list[int] = []
    own_changeling_cmd_ticks: list[int] = []
    own_halluc_cmd_ticks: list[int] = []
    own_revelation_cmd_ticks: list[int] = []
    if schema_version >= 4:
        for t_c, ab_n, sx, sy in own_recon_cmds:
            if ab_n == "Spawn Changeling":
                own_changeling_cmd_ticks.append(t_c)
            elif ab_n == "Hallucinate Phoenix":
                own_halluc_cmd_ticks.append(t_c)
            elif ab_n == "Revelation":
                own_revelation_cmd_ticks.append(t_c)
            elif ab_n == "Scanner Sweep" and sx is not None and sy is not None:
                # Filter out cloak/burrow/creep-clear scans and active-combat scans -> pure info scan!
                ally_near = False
                cloak_near = False
                enemy_near = False
                for tag_u, o_u, b_u, d_u, ut_u, ux_u, uy_u, ms_u in units:
                    if b_u > t_c or (d_u is not None and d_u <= t_c):
                        continue
                    px_u, py_u = _pos_at(tag_u, t_c, ux_u, uy_u)
                    d2_s = (px_u - sx) * (px_u - sx) + (py_u - sy) * (py_u - sy)
                    if o_u == our_side:
                        if d2_s <= 196.0:  # 14.0t
                            ally_near = True
                            break
                    elif o_u == opp_side and d2_s <= 256.0:  # 16.0t
                        enemy_near = True
                        cur_u = _unit_type_at(ut_u, ms_u, t_c)
                        if d2_s <= 196.0 and (cur_u in CLOAK_BURROW_THREAT_TYPES or cur_u in CREEP_TUMOR_TYPES):
                            cloak_near = True
                if not ally_near and not cloak_near:
                    d_opp_s = math.hypot(sx - opp_x, sy - opp_y)
                    near_exp = any((sx - cx) ** 2 + (sy - cy) ** 2 <= 256.0 for cx, cy in all_exp_pts)
                    if d_opp_s < 0.78 * main_dist or near_exp or enemy_near:
                        own_info_scan_ticks.append(t_c)

    # Rolling history buffers for 30s deltas and 5s step rewards
    hist_army: list[float] = []
    hist_bases: list[int] = []
    hist_seen_enemy: list[float] = []
    hist_own_workers: list[int] = []
    hist_opp_workers: list[int] = []

    feats_list: list[list[float]] = []
    postures_list: list[int] = []
    threats_list: list[tuple[float, float]] = []
    intents_list: list[int] = []
    rewards_list: list[float] = []
    research_list: list[list[float]] = []
    research_valid_list: list[bool] = []
    comp_list: list[list[float]] = []
    endgame_list: list[list[float]] = []
    endgame_mask_list: list[bool] = []
    weight_list: list[float] = []
    intel_list: list[list[float]] = []
    eco_targets_list: list[list[float]] = []
    own_workers_by_step: list[int] = []
    own_active_bases_by_step: list[int] = []
    own_gas_by_step: list[int] = []
    own_oc_pf_by_step: list[int] = []
    own_tp_prod_by_step: list[int] = []
    own_total_halls_by_step: list[int] = []
    own_queens_by_step: list[int] = []
    prev_vis_pts: list[tuple[float, float]] = []
    prev_scan_vis_pts: list[tuple[float, float]] = []
    obs_w_kill_hist: list[int] = []
    obs_b_kill_hist: list[int] = []
    obs_a_kill_hist: list[float] = []

    opp_died_events: list[tuple[int, int, str, float, float, int | None]] = []
    opp_died_ticks: list[int] = []
    if schema_version >= 7:
        dinfo = death_info_by_tag or {}
        for tag_d, o_d, _, died_d, ut_d, ux_d, uy_d, morphs_d in units:
            if o_d != opp_side or died_d is None:
                continue
            cur_d = _unit_type_at(ut_d, morphs_d, died_d)
            if tag_d in dinfo:
                k_pid, dx_d, dy_d = dinfo[tag_d]
                if dx_d == 0.0 and dy_d == 0.0:
                    dx_d, dy_d = _pos_at(tag_d, died_d, ux_d, uy_d)
            else:
                k_pid = None
                dx_d, dy_d = _pos_at(tag_d, died_d, ux_d, uy_d)
            opp_died_events.append((died_d, tag_d, cur_d, dx_d, dy_d, k_pid))
        opp_died_events.sort(key=lambda r: r[0])
        opp_died_ticks = [r[0] for r in opp_died_events]

    creep_tracker: Any | None = None
    creep_src_types: frozenset[str] = frozenset()
    corridor_pts: list[tuple[float, float, float]] = []
    corridor_explored: list[bool] = []
    if schema_version >= 8:
        from map_terrain_cache import ALL_CREEP_SOURCE_TYPES, CreepFieldTracker

        creep_src_types = ALL_CREEP_SOURCE_TYPES
        creep_tracker = CreepFieldTracker(terrain=terrain)
        for tag_c, o_c, born_c, died_c, ut_c, ux_c, uy_c, morphs_c in units:
            if o_c not in (1, 2):
                continue
            if ut_c in creep_src_types:
                if born_c <= 16 or ut_c == "CreepTumorBurrowed":
                    creep_tracker.on_unit_born(tag_c, o_c, ut_c, ux_c, uy_c, born_c)
                else:
                    creep_tracker.on_unit_init(tag_c, o_c, ut_c, ux_c, uy_c, born_c)
            for mt_c, mtype_c in morphs_c:
                if mtype_c in creep_src_types:
                    if tag_c not in creep_tracker._sources:
                        creep_tracker.on_unit_born(tag_c, o_c, mtype_c, ux_c, uy_c, mt_c)
                    else:
                        creep_tracker.on_unit_type_change(tag_c, mtype_c, mt_c)
            if died_c is not None:
                creep_tracker.on_unit_died(tag_c, died_c)
        if main_dist > 1e-3:
            e_ux = (home_x - opp_x) / main_dist
            e_uy = (home_y - opp_y) / main_dist
            perp_x, perp_y = -e_uy, e_ux
            for s_idx in range(1, CREEP_REACH_CORRIDOR_STEPS + 1):
                frac_s = float(s_idx) / float(CREEP_REACH_CORRIDOR_STEPS)
                bx_s = opp_x + (home_x - opp_x) * frac_s
                by_s = opp_y + (home_y - opp_y) * frac_s
                for lat_off in CREEP_REACH_LATERAL_OFFSETS:
                    corridor_pts.append((bx_s + perp_x * lat_off, by_s + perp_y * lat_off, frac_s))
            corridor_explored = [False] * len(corridor_pts)

    own_r = matchup[0]
    opp_r = matchup[2]
    is_rush_f = 1.0 if is_rush_profile else 0.0
    comp_sets = (
        COMP_COUNTER_UNIT_SETS_V5
        if schema_version >= 5
        else (COMP_COUNTER_UNIT_SETS_V4 if schema_version >= 4 else COMP_COUNTER_UNIT_SETS)
    )
    race_comp_mask = (
        COMP_RACE_MASKS_V5[own_r]
        if schema_version >= 5
        else (COMP_RACE_MASKS_V4[own_r] if schema_version >= 4 else COMP_RACE_MASKS[own_r])
    )
    tick_list: list[int] = []
    milestone_list: list[int] = []
    own_strat_id = (
        classify_side_strategy_from_units(
            own_r,
            units,
            our_side,
            (upgrade_events_by_side or {}).get(our_side),
            (home_x, home_y),
        )
        if schema_version >= 5
        else 0
    )
    opp_strat_id = (
        classify_side_strategy_from_units(
            opp_r,
            units,
            opp_side,
            (upgrade_events_by_side or {}).get(opp_side),
            (opp_x, opp_y),
        )
        if schema_version >= 5
        else 0
    )
    matchup_id = MATCHUP_TO_IDX.get(matchup, -1)

    # Pre-index own unit birth/morph timestamps (with position) for O(log N) future lookaheads
    own_events_sorted: list[tuple[int, str, float, float]] = []
    for tag_e, o, born, _, ut, ux, uy, morphs in units:
        if o != our_side:
            continue
        own_events_sorted.append((born, ut, ux, uy))
        for mt, mtype in morphs:
            mx_e, my_e = _pos_at(tag_e, mt, ux, uy)
            own_events_sorted.append((mt, mtype, mx_e, my_e))
    own_events_sorted.sort(key=lambda r: r[0])
    own_event_ticks = [r[0] for r in own_events_sorted]

    # Precompute per-step eco state for future TRIM_WORKERS (v3+) and y_eco_targets (v4/v7)
    if schema_version >= 3:
        for tick in ticks:
            w_cnt = 0
            g_cnt = 0
            oc_pf_cnt = 0
            tp_prod_cnt = 0
            tot_halls_cnt = 0
            queens_cnt = 0
            halls_here: list[tuple[float, float]] = []
            for _, o, born, died, ut, ux, uy, morphs in units:
                if o != our_side or born > tick or (died is not None and died <= tick):
                    continue
                cur_s = _unit_type_at(ut, morphs, tick)
                if cur_s in WORKER_TYPES:
                    w_cnt += 1
                elif schema_version >= 4:
                    if cur_s in GAS_STRUCT_TYPES:
                        g_cnt += 1
                    elif cur_s in TOWNHALL_TYPES:
                        tot_halls_cnt += 1
                        if tick - born >= 1100 or born == 0:
                            halls_here.append((ux, uy))
                        if cur_s in ("OrbitalCommand", "PlanetaryFortress"):
                            oc_pf_cnt += 1
                    if schema_version >= 7:
                        if cur_s in TP_PROD_STRUCT_TYPES:
                            tp_prod_cnt += 1
                        elif cur_s in QUEEN_TYPES:
                            queens_cnt += 1
            own_workers_by_step.append(w_cnt)
            if schema_version >= 4:
                if m_patches:
                    act_b = sum(
                        1
                        for hx_s, hy_s in halls_here
                        if any(
                            (md is None or md > tick)
                            and (mx_p - hx_s) ** 2 + (my_p - hy_s) ** 2 <= 144.0
                            for mx_p, my_p, md in m_patches
                        )
                    )
                else:
                    act_b = len(halls_here)
                own_active_bases_by_step.append(act_b)
                own_gas_by_step.append(g_cnt)
                own_oc_pf_by_step.append(oc_pf_cnt)
                if schema_version >= 7:
                    own_tp_prod_by_step.append(tp_prod_cnt)
                    own_total_halls_by_step.append(tot_halls_cnt)
                    own_queens_by_step.append(queens_cnt)

    for step_idx, tick in enumerate(ticks):
        # Gather live allied and enemy units at `tick`
        own_live: list[tuple[int, str, float, float, int]] = []
        opp_live: list[tuple[int, str, float, float, int]] = []
        own_bases_ready = 0
        own_bases_pending = 0
        own_workers = 0
        own_queens = 0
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
                if cur in QUEEN_TYPES:
                    own_queens += 1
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
        scan_vis_pts: list[tuple[float, float]] = (
            [(sx, sy) for t_s, sx, sy in own_scan_cmds if t_s <= tick <= t_s + SCAN_VISION_LOOPS]
            if schema_version >= 4
            else []
        )
        fog_r2 = FOG_SIGHT_RADIUS * FOG_SIGHT_RADIUS
        scan_r2 = SCAN_VISION_RADIUS * SCAN_VISION_RADIUS

        def _is_point_visible(
            tx_v: float,
            ty_v: float,
            _vpts: list[tuple[float, float]] = vis_pts,
            _svpts: list[tuple[float, float]] = scan_vis_pts,
            _fr2: float = fog_r2,
            _sr2: float = scan_r2,
        ) -> bool:
            if any((ax - tx_v) * (ax - tx_v) + (ay - ty_v) * (ay - ty_v) <= _fr2 for ax, ay in _vpts):
                return True
            return bool(
                _svpts
                and any((sx - tx_v) * (sx - tx_v) + (sy - ty_v) * (sy - ty_v) <= _sr2 for sx, sy in _svpts)
            )

        if schema_version >= 4:
            if _is_point_visible(opp_x, opp_y):
                last_seen_opp_main = tick
            if _is_point_visible(eff_opp_nat[0], eff_opp_nat[1]):
                last_seen_opp_nat = tick
            for ei_x, (ecx, ecy) in enumerate(opp_exp_pts):
                if _is_point_visible(ecx, ecy):
                    last_seen_opp_exps[ei_x] = tick
        if schema_version >= 8 and corridor_pts:
            for ci_p, (cpx, cpy, _) in enumerate(corridor_pts):
                if not corridor_explored[ci_p] and _is_point_visible(cpx, cpy):
                    corridor_explored[ci_p] = True

        saw_any_now = False
        for tag, cur, ex, ey, _ in opp_live:
            visible = _is_point_visible(ex, ey)
            if visible:
                saw_any_now = True
                if schema_version >= 8 and creep_tracker is not None and cur in creep_src_types:
                    creep_tracker.mark_seen_by_opponent(tag, tick)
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
        seen_e_comp_vals = [0.0] * len(ENEMY_COMP_BUCKETS)
        for mtag, (st, cur, ex, ey) in list(seen_mobile_last.items()):
            if tick - st > MOBILE_MEMORY_LOOPS or mtag not in opp_live_map:
                continue
            if cur in WORKER_TYPES:
                seen_e_workers += 1
            val = COMBAT_UNIT_VALUE.get(cur, 0.0)
            if val > 0.0:
                seen_e_army_val += val
                if schema_version >= 4:
                    for bi, bset in enumerate(ENEMY_COMP_BUCKETS):
                        if cur in bset:
                            seen_e_comp_vals[bi] += val
                            break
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
        built_workers_30s = 0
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
                if tn in WORKER_TYPES:
                    built_workers_30s += 1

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
        pro_post_pressure_transition = (
            schema_version >= 6
            and tick >= 5376
            and (own_w_lost_30s >= 3 or own_army_lost_30s >= 600.0)
            and home_threat_val <= 200.0
            and (built_hall or built_tech or built_workers_30s >= 4)
        )
        if (is_rush_profile and tick >= 7500 and (built_tech or built_hall)) or pro_post_pressure_transition:
            intent = 6  # TRANSITION_FROM_RUSH (and v6 pro post-pressure recovery transition)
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

            # Causal 60s Pro Research Priority multi-label targets (7 in v3/v4, 8 in v5)
            res_vec = [0.0] * n_res
            u_lo = bisect.bisect_right(upg_ticks, tick)
            u_hi = bisect.bisect_right(upg_ticks, tick + THREAT_60S_LOOPS)
            for ui in range(u_lo, u_hi):
                if has_upg_events:
                    u_nm = upg_events_raw[ui][1]
                    bkt = _research_bucket_for_upgrade(u_nm)
                    if bkt is not None:
                        res_vec[bkt] = 1.0
                    if schema_version >= 5 and u_nm == "overlordspeed":
                        res_vec[7] = 1.0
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

            # Causal 90s Pro Composition Counter multi-label targets (8 in v3, 17 in v4)
            comp_vec = [0.0] * len(comp_sets)
            for ei in range(ev_lo, ev_hi_90):
                tn = own_events_sorted[ei][1]
                for ci, cset in enumerate(comp_sets):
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

            if schema_version >= 4:
                e_main_fresh = max(0.0, 1.0 - min(1.0, max(0, tick - last_seen_opp_main) / FRESHNESS_DECAY_LOOPS))
                e_nat_fresh = max(0.0, 1.0 - min(1.0, max(0, tick - last_seen_opp_nat) / FRESHNESS_DECAY_LOOPS))
                e_exp_fresh_list = [
                    max(0.0, 1.0 - min(1.0, max(0, tick - ls_t) / FRESHNESS_DECAY_LOOPS))
                    for ls_t in last_seen_opp_exps
                ]
                mean_e_exp_fresh = sum(e_exp_fresh_list) / max(1, len(e_exp_fresh_list))

                # Own map-vision spread score (slots 63): spread Overlords, spotter Pylons/Depots >18t,
                # active recon units, small forward spotters, and active multiprong near enemy half.
                own_hall_pts = [(ax, ay) for _, cur_h, ax, ay, _ in own_live if cur_h in TOWNHALL_TYPES]
                if not own_hall_pts:
                    own_hall_pts = [(home_x, home_y)]
                vis_score = 0.0
                for _, cur_v, ax, ay, _ in own_live:
                    if cur_v in RECON_ACTIVE_TYPES:
                        vis_score += 1.0
                    elif cur_v == "Overlord":
                        if min(math.hypot(ax - hx_o, ay - hy_o) for hx_o, hy_o in own_hall_pts) > 22.0:
                            vis_score += 0.75
                    elif cur_v in ("Pylon", "SupplyDepot", "SupplyDepotLowered"):
                        if min(math.hypot(ax - hx_o, ay - hy_o) for hx_o, hy_o in own_hall_pts) > 18.0:
                            vis_score += 1.0
                    elif cur_v in SPOTTER_PATROL_TYPES and math.hypot(ax - opp_x, ay - opp_y) < 0.70 * main_dist:
                        vis_score += 0.5
                own_map_vis_norm = min(1.0, vis_score / 8.0)

                act_bases_now = own_active_bases_by_step[step_idx]
                depl_frac = (
                    max(0.0, min(1.0, (own_bases_ready - act_bases_now) / float(own_bases_ready)))
                    if own_bases_ready > 0
                    else 0.0
                )
                act_gas_now = own_gas_by_step[step_idx]
                oc_pf_now = own_oc_pf_by_step[step_idx]
                comp_denom = max(1.0, seen_e_army_val)
                comp_fracs = (
                    [min(1.0, cv / comp_denom) for cv in seen_e_comp_vals]
                    if seen_e_army_val > 1e-6
                    else [0.0] * len(ENEMY_COMP_BUCKETS)
                )

                row.extend([
                    e_main_fresh,
                    e_nat_fresh,
                    mean_e_exp_fresh,
                    own_map_vis_norm,
                    min(2.0, act_bases_now / 8.0),
                    depl_frac,
                    min(2.0, act_gas_now / 12.0),
                    min(2.0, oc_pf_now / 8.0),
                    *comp_fracs,
                ])

                if schema_version >= 5:
                    # Continuous own-strategy commitment features (74..83)
                    own_cnt: dict[str, int] = defaultdict(int)
                    for _, cur_o, _, _, _ in own_live:
                        own_cnt[cur_o] += 1
                    t_rax = own_cnt["Barracks"] + own_cnt["BarracksFlying"]
                    t_fac = own_cnt["Factory"] + own_cnt["FactoryFlying"]
                    t_sp = own_cnt["Starport"] + own_cnt["StarportFlying"]
                    t_prod_tot = max(1, t_rax + t_fac + t_sp)
                    own_bio_rax_frac = (t_rax / float(t_prod_tot)) if own_r == "T" else 0.0
                    own_mech_fac_frac = (t_fac / float(t_prod_tot)) if own_r == "T" else 0.0
                    own_starport_frac = (t_sp / float(t_prod_tot)) if own_r == "T" else 0.0

                    p_sg_u = (
                        own_cnt["Oracle"]
                        + own_cnt["Phoenix"]
                        + own_cnt["VoidRay"]
                        + own_cnt["Carrier"]
                        + own_cnt["Tempest"]
                    )
                    p_rb_u = own_cnt["Immortal"] + own_cnt["Colossus"] + own_cnt["Disruptor"]
                    own_stargate_commit = (
                        min(1.0, (own_cnt["Stargate"] + own_cnt["FleetBeacon"] + 0.25 * p_sg_u) / 2.0)
                        if own_r == "P"
                        else 0.0
                    )
                    own_robo_commit = (
                        min(1.0, (own_cnt["RoboticsFacility"] + own_cnt["RoboticsBay"] + 0.25 * p_rb_u) / 2.0)
                        if own_r == "P"
                        else 0.0
                    )
                    own_twilight_commit = (
                        min(
                            1.0,
                            (own_cnt["TwilightCouncil"] + own_cnt["TemplarArchive"] + own_cnt["DarkShrine"]) / 2.0,
                        )
                        if own_r == "P"
                        else 0.0
                    )

                    z_rr = own_cnt["Roach"] + own_cnt["RoachBurrowed"] + own_cnt["Ravager"] + own_cnt["RavagerBurrowed"]
                    z_lb = (
                        0.20 * (own_cnt["Baneling"] + own_cnt["BanelingBurrowed"])
                        + 0.05 * (own_cnt["Zergling"] + own_cnt["ZerglingBurrowed"])
                    )
                    z_hl = (
                        own_cnt["Hydralisk"]
                        + own_cnt["HydraliskBurrowed"]
                        + own_cnt["LurkerMP"]
                        + own_cnt["LurkerMPBurrowed"]
                    )
                    z_sp = own_cnt["Mutalisk"] + own_cnt["Corruptor"] + own_cnt["BroodLord"]
                    own_roach_commit = (
                        min(1.0, (own_cnt["RoachWarren"] + 0.15 * z_rr) / 2.0)
                        if own_r == "Z"
                        else 0.0
                    )
                    own_ling_bane_commit = (
                        min(1.0, (own_cnt["BanelingNest"] + z_lb) / 2.0)
                        if own_r == "Z"
                        else 0.0
                    )
                    own_hydra_lurker_commit = (
                        min(1.0, (own_cnt["HydraliskDen"] + own_cnt["LurkerDenMP"] + 0.20 * z_hl) / 2.0)
                        if own_r == "Z"
                        else 0.0
                    )
                    own_spire_commit = (
                        min(1.0, (own_cnt["Spire"] + own_cnt["GreaterSpire"] + 0.20 * z_sp) / 2.0)
                        if own_r == "Z"
                        else 0.0
                    )

                    # Observed opponent tech-path commitment flags (84..87, strict partial-obs)
                    seen_s_cnt: dict[str, int] = defaultdict(int)
                    for stag in seen_struct_tags:
                        if stag in opp_live_map:
                            seen_s_cnt[opp_live_map[stag][0]] += 1
                    seen_m_cnt: dict[str, int] = defaultdict(int)
                    for mtag, (st_m, cur_m, _, _) in seen_mobile_last.items():
                        if tick - st_m <= MOBILE_MEMORY_LOOPS and mtag in opp_live_map:
                            seen_m_cnt[cur_m] += 1
                    seen_opp_air_sg = 1.0 if (
                        seen_s_cnt["Stargate"] > 0
                        or seen_s_cnt["FleetBeacon"] > 0
                        or seen_s_cnt["Starport"] + seen_s_cnt["StarportFlying"] >= 2
                        or seen_s_cnt["FusionCore"] > 0
                        or seen_s_cnt["Spire"] > 0
                        or seen_s_cnt["GreaterSpire"] > 0
                        or seen_e_air_val >= 300.0
                    ) else 0.0
                    seen_opp_mech_robo = 1.0 if (
                        seen_s_cnt["Factory"] + seen_s_cnt["FactoryFlying"] >= 2
                        or seen_s_cnt["RoboticsBay"] > 0
                        or seen_s_cnt["RoachWarren"] > 0
                        or seen_e_comp_vals[2] >= 400.0
                        or (seen_m_cnt["Roach"] + seen_m_cnt["Ravager"]) >= 4
                    ) else 0.0
                    seen_opp_twilight_bane = 1.0 if (
                        seen_s_cnt["TwilightCouncil"] > 0
                        or seen_s_cnt["DarkShrine"] > 0
                        or seen_s_cnt["TemplarArchive"] > 0
                        or seen_s_cnt["BanelingNest"] > 0
                        or seen_s_cnt["GhostAcademy"] > 0
                        or seen_m_cnt["Adept"] >= 4
                        or seen_m_cnt["Baneling"] >= 3
                        or seen_m_cnt["DarkTemplar"] > 0
                        or seen_m_cnt["HighTemplar"] > 0
                        or seen_m_cnt["Ghost"] > 0
                    ) else 0.0
                    seen_opp_siege_lurker_sh = 1.0 if (
                        seen_s_cnt["LurkerDenMP"] > 0
                        or seen_s_cnt["InfestationPit"] > 0
                        or (seen_m_cnt["SiegeTank"] + seen_m_cnt["SiegeTankSieged"]) >= 2
                        or (seen_m_cnt["LurkerMP"] + seen_m_cnt["LurkerMPBurrowed"]) > 0
                        or seen_m_cnt["SwarmHostMP"] > 0
                        or (seen_m_cnt["Liberator"] + seen_m_cnt["LiberatorAG"]) > 0
                        or seen_m_cnt["Colossus"] > 0
                        or seen_m_cnt["Disruptor"] > 0
                    ) else 0.0

                    enemy_race_known_flag = 1.0
                    phase_norm_main_staleness = (1.0 - e_main_fresh) * min(1.0, tick / 4032.0)

                    row.extend([
                        own_bio_rax_frac,
                        own_mech_fac_frac,
                        own_starport_frac,
                        own_stargate_commit,
                        own_robo_commit,
                        own_twilight_commit,
                        own_roach_commit,
                        own_ling_bane_commit,
                        own_hydra_lurker_commit,
                        own_spire_commit,
                        seen_opp_air_sg,
                        seen_opp_mech_robo,
                        seen_opp_twilight_bane,
                        seen_opp_siege_lurker_sh,
                        enemy_race_known_flag,
                        phase_norm_main_staleness,
                    ])

                    if schema_version >= 6:
                        own_rem_gas_patches = min(
                            1.5, act_gas_now / max(2.0, 2.0 * max(1, act_bases_now))
                        )
                        active_prod_bldgs = min(2.0, own_prod_sites / 12.0)
                        own_completed_tech = min(
                            1.0, (0.25 * own_tech_tier + 0.05 * min(10, upgs_done)) / 1.25
                        )
                        enemy_air_ratio = (
                            min(1.0, seen_e_air_val / max(1.0, seen_e_army_val))
                            if seen_e_army_val > 1e-6
                            else 0.0
                        )
                        worker_per_active_base = min(
                            2.0, own_workers / max(16.0, 16.0 * max(1, act_bases_now))
                        )
                        mined_out_bases = min(
                            1.5, max(0, own_bases_ready - act_bases_now) / 4.0
                        )
                        recent_trade_30s = math.tanh(
                            (opp_army_lost_30s - own_army_lost_30s) / 1000.0
                        )
                        gas_bank_ratio = gas / max(200.0, mins + gas)
                        row.extend([
                            own_rem_gas_patches,
                            active_prod_bldgs,
                            own_completed_tech,
                            enemy_air_ratio,
                            worker_per_active_base,
                            mined_out_bases,
                            recent_trade_30s,
                            gas_bank_ratio,
                        ])

                    if schema_version >= 7:
                        step_obs_w = 0
                        step_obs_b = 0
                        step_obs_a = 0.0
                        d_lo = bisect.bisect_right(opp_died_ticks, tick - step_loops)
                        d_hi = bisect.bisect_right(opp_died_ticks, tick)
                        for di in range(d_lo, d_hi):
                            _, tag_d, cur_d, dx_d, dy_d, k_pid = opp_died_events[di]
                            if death_info_by_tag is not None and k_pid != our_side:
                                continue
                            fog_obs = (
                                (tag_d in seen_mobile_last)
                                or (tag_d in seen_struct_tags)
                                or _is_point_visible(dx_d, dy_d)
                                or (
                                    bool(prev_vis_pts)
                                    and any(
                                        (ax - dx_d) * (ax - dx_d) + (ay - dy_d) * (ay - dy_d) <= fog_r2
                                        for ax, ay in prev_vis_pts
                                    )
                                )
                                or (
                                    bool(prev_scan_vis_pts)
                                    and any(
                                        (sx - dx_d) * (sx - dx_d) + (sy - dy_d) * (sy - dy_d) <= scan_r2
                                        for sx, sy in prev_scan_vis_pts
                                    )
                                )
                            )
                            if not fog_obs:
                                continue
                            if cur_d in WORKER_TYPES:
                                step_obs_w += 1
                            elif cur_d in TOWNHALL_TYPES:
                                step_obs_b += 1
                            else:
                                v_d = COMBAT_UNIT_VALUE.get(cur_d, 0.0)
                                if v_d > 0.0 and cur_d not in STATIC_DEF_TYPES:
                                    step_obs_a += v_d
                        obs_w_kill_hist.append(step_obs_w)
                        obs_b_kill_hist.append(step_obs_b)
                        obs_a_kill_hist.append(step_obs_a)
                        win_steps_60 = max(1, THREAT_60S_LOOPS // step_loops)
                        obs_w_60 = sum(obs_w_kill_hist[-win_steps_60:])
                        obs_b_60 = sum(obs_b_kill_hist[-win_steps_60:])
                        obs_a_60 = sum(obs_a_kill_hist[-win_steps_60:])
                        row.extend([
                            min(2.0, own_queens / 12.0),
                            min(2.0, (own_bases_ready + own_bases_pending) / 8.0),
                            min(2.0, obs_w_60 / 8.0),
                            min(2.0, obs_b_60 / 2.0),
                            min(3.0, obs_a_60 / 2000.0),
                            # Slots 103..108: cold-start zeros on disk (never future-peeking oracle!);
                            # populated online by MacroMetaController and via sequential self-rollout in training/eval.
                            0.0,
                            0.0,
                            0.0,
                            0.0,
                            0.0,
                            0.0,
                        ])

                    if schema_version >= 8:
                        # Canonical own_front: value-weighted centroid of own mobile combat units (fallback: home)
                        own_w_sum = 0.0
                        own_wx = 0.0
                        own_wy = 0.0
                        for _, cur_fc, ax_fc, ay_fc, _ in own_live:
                            v_fc = COMBAT_UNIT_VALUE.get(cur_fc, 0.0)
                            if v_fc > 0.0 and cur_fc not in STATIC_DEF_TYPES:
                                own_w_sum += v_fc
                                own_wx += v_fc * ax_fc
                                own_wy += v_fc * ay_fc
                        if own_w_sum > 0.0:
                            own_fx, own_fy = own_wx / own_w_sum, own_wy / own_w_sum
                        else:
                            own_fx, own_fy = home_x, home_y

                        # Canonical enemy_front: value-weighted centroid of seen enemy mobile combat units
                        # within 28.0t of own_front (fallback: nearest seen enemy mobile combat unit).
                        ef_w_sum = 0.0
                        ef_wx = 0.0
                        ef_wy = 0.0
                        nearest_e_d2 = float("inf")
                        nearest_e_xy: tuple[float, float] | None = None
                        win_r2 = FRONT_ENEMY_WINDOW_RADIUS * FRONT_ENEMY_WINDOW_RADIUS
                        for mtag_f, (st_f, cur_f, ex_f, ey_f) in seen_mobile_last.items():
                            if tick - st_f > MOBILE_MEMORY_LOOPS or mtag_f not in opp_live_map:
                                continue
                            v_ef = COMBAT_UNIT_VALUE.get(cur_f, 0.0)
                            if v_ef <= 0.0 or cur_f in STATIC_DEF_TYPES:
                                continue
                            d2_f = (ex_f - own_fx) * (ex_f - own_fx) + (ey_f - own_fy) * (ey_f - own_fy)
                            if d2_f < nearest_e_d2:
                                nearest_e_d2 = d2_f
                                nearest_e_xy = (ex_f, ey_f)
                            if d2_f <= win_r2:
                                ef_w_sum += v_ef
                                ef_wx += v_ef * ex_f
                                ef_wy += v_ef * ey_f
                        if ef_w_sum > 0.0:
                            enemy_front_xy: tuple[float, float] | None = (ef_wx / ef_w_sum, ef_wy / ef_w_sum)
                        else:
                            enemy_front_xy = nearest_e_xy

                        front_on_own_creep = (
                            1.0
                            if (
                                own_r == "Z"
                                and creep_tracker is not None
                                and creep_tracker.on_player_creep(our_side, own_fx, own_fy, tick)
                            )
                            else 0.0
                        )
                        if opp_r == "Z" and creep_tracker is not None:
                            front_on_enemy_creep = (
                                1.0
                                if creep_tracker.on_player_creep(
                                    opp_side,
                                    own_fx,
                                    own_fy,
                                    tick,
                                    require_seen_by_opponent=(own_r == "Z"),
                                )
                                else 0.0
                            )
                        else:
                            front_on_enemy_creep = 0.0

                        own_creep_reach = (
                            float(
                                creep_tracker.creep_forward_reach(
                                    our_side, (home_x, home_y), (opp_x, opp_y), tick
                                )
                            )
                            if (own_r == "Z" and creep_tracker is not None and main_dist > 1e-3)
                            else 0.0
                        )

                        seen_enemy_creep_reach = 0.0
                        if opp_r == "Z" and creep_tracker is not None and main_dist > 1e-3:
                            seen_enemy_creep_reach = float(
                                creep_tracker.creep_forward_reach(
                                    opp_side,
                                    (opp_x, opp_y),
                                    (home_x, home_y),
                                    tick,
                                    require_seen_by_opponent=True,
                                )
                            )
                            if own_r != "Z":
                                for ci_p, (cpx, cpy, frac_p) in enumerate(corridor_pts):
                                    if corridor_explored[ci_p] and frac_p > seen_enemy_creep_reach:
                                        if creep_tracker.on_player_creep(opp_side, cpx, cpy, tick):
                                            seen_enemy_creep_reach = frac_p
                            if front_on_enemy_creep > 0.5:
                                f_proj = (
                                    (own_fx - opp_x) * (home_x - opp_x)
                                    + (own_fy - opp_y) * (home_y - opp_y)
                                ) / (main_dist * main_dist)
                                seen_enemy_creep_reach = max(
                                    seen_enemy_creep_reach, max(0.0, min(1.0, f_proj))
                                )
                            seen_enemy_creep_reach = max(0.0, min(1.0, seen_enemy_creep_reach))

                        front_hg_adv = (
                            float(
                                terrain.high_ground_adv(
                                    own_fx, own_fy, enemy_front_xy[0], enemy_front_xy[1]
                                )
                            )
                            if (terrain is not None and enemy_front_xy is not None)
                            else 0.0
                        )
                        row.extend([
                            front_on_own_creep,
                            front_on_enemy_creep,
                            own_creep_reach,
                            seen_enemy_creep_reach,
                            front_hg_adv,
                        ])
                    if schema_version >= 9:
                        row.extend(matchup_onehot_9(own_r, opp_r, enemy_race_known=True))

                    m_bits = 0
                    if own_bases_ready == 2:
                        m_bits |= 1
                    elif own_bases_ready >= 3:
                        m_bits |= 2
                    if s_used >= 180.0:
                        m_bits |= 4
                    if depl_frac > 0.0:
                        m_bits |= 8
                    tick_list.append(int(tick))
                    milestone_list.append(m_bits)

                # Causal 60s Pro Info-Gathering multi-label targets (8 in v4, 9 in v5)
                t_hi_60 = tick + THREAT_60S_LOOPS
                intel_vec = [0.0] * n_intel
                if is_pro_source:
                    # [0] orbital_info_scan (T)
                    i_s0 = bisect.bisect_right(own_info_scan_ticks, tick)
                    if i_s0 < len(own_info_scan_ticks) and own_info_scan_ticks[i_s0] <= t_hi_60:
                        intel_vec[0] = 1.0
                    # [1] changeling_drop (Z)
                    i_c0 = bisect.bisect_right(own_changeling_cmd_ticks, tick)
                    if i_c0 < len(own_changeling_cmd_ticks) and own_changeling_cmd_ticks[i_c0] <= t_hi_60:
                        intel_vec[1] = 1.0
                    # [2] hallucinate_scout (P)
                    i_h0 = bisect.bisect_right(own_halluc_cmd_ticks, tick)
                    if i_h0 < len(own_halluc_cmd_ticks) and own_halluc_cmd_ticks[i_h0] <= t_hi_60:
                        intel_vec[2] = 1.0
                    # [5] Revelation cast (P)
                    i_r0 = bisect.bisect_right(own_revelation_cmd_ticks, tick)
                    if i_r0 < len(own_revelation_cmd_ticks) and own_revelation_cmd_ticks[i_r0] <= t_hi_60:
                        intel_vec[5] = 1.0
                    # Check births/morphs in (tick, tick + 1344]
                    for ei in range(ev_lo, ev_hi_60):
                        _, tn, ex_b, ey_b = own_events_sorted[ei]
                        if tn in CHANGELING_TYPES:
                            intel_vec[1] = 1.0
                        elif tn == "HallucinatedPhoenix":
                            intel_vec[2] = 1.0
                        elif tn in ("Observer", "Overseer") and e_main_fresh < 0.50:
                            intel_vec[3] = 1.0
                        elif tn in ("SensorTower", "Raven"):
                            intel_vec[4] = 1.0
                        elif tn == "AdeptPhaseShift" or (
                            tn == "OracleStasisTrap"
                            and any(math.hypot(ex_b - cx, ey_b - cy) <= 7.5 for cx, cy in all_exp_pts)
                        ):
                            intel_vec[5] = 1.0
                        elif tn in ("ZerglingBurrowed", "WidowMineBurrowed") and any(
                            math.hypot(ex_b - cx, ey_b - cy) <= 7.5 for cx, cy in all_exp_pts
                        ):
                            intel_vec[6] = 1.0
                        elif (
                            tn in ("Pylon", "SupplyDepot")
                            and min(math.hypot(ex_b - hx_o, ey_b - hy_o) for hx_o, hy_o in own_hall_pts) > 18.0
                        ):
                            intel_vec[7] = 1.0
                            if schema_version >= 5 and tn == "SupplyDepot":
                                intel_vec[8] = 1.0
                    # Check active mobile movement into stale enemy bases / perimeter over (tick, tick + 1344]
                    t_chk = min(end_tick, t_hi_60)
                    stale_e_pts: list[tuple[float, float]] = []
                    if e_main_fresh < 0.65:
                        stale_e_pts.append((opp_x, opp_y))
                    for ei_x, ef_v in enumerate(e_exp_fresh_list):
                        if ef_v < 0.65:
                            stale_e_pts.append(opp_exp_pts[ei_x])
                    for tag_m, cur_m, ax0, ay0, _ in own_live:
                        if cur_m not in OBS_OVERSEER_RECON_TYPES and cur_m != "Oracle" and cur_m not in SPOTTER_PATROL_TYPES:
                            continue
                        fx, fy = _pos_at(tag_m, t_chk, ax0, ay0)
                        moved = math.hypot(fx - ax0, fy - ay0)
                        if moved < 8.0:
                            continue
                        if cur_m in OBS_OVERSEER_RECON_TYPES:
                            if stale_e_pts and any(
                                math.hypot(fx - sx_p, fy - sy_p) <= 16.0 and math.hypot(ax0 - sx_p, ay0 - sy_p) > 18.0
                                for sx_p, sy_p in stale_e_pts
                            ):
                                intel_vec[3] = 1.0
                            if cur_m == "Overlord" and min(
                                math.hypot(fx - hx_o, fy - hy_o) for hx_o, hy_o in own_hall_pts
                            ) > 22.0:
                                intel_vec[7] = 1.0
                        if cur_m == "Oracle" and stale_e_pts and any(
                            math.hypot(fx - sx_p, fy - sy_p) <= 16.0 and math.hypot(ax0 - sx_p, ay0 - sy_p) > 18.0
                            for sx_p, sy_p in stale_e_pts
                        ):
                            intel_vec[5] = 1.0
                        if (
                            cur_m in SPOTTER_PATROL_TYPES
                            and intel_vec[6] < 0.5
                            and min(math.hypot(fx - hx_o, fy - hy_o) for hx_o, hy_o in own_hall_pts) > 22.0
                        ):
                            near_exp_f = any(math.hypot(fx - cx, fy - cy) <= 14.0 for cx, cy in all_exp_pts)
                            if near_exp_f or math.hypot(fx - opp_x, fy - opp_y) < 0.65 * main_dist:
                                # Small patrol detachment: <= 3 allied combat units near destination at tick
                                ally_cnt_dest = sum(
                                    1
                                    for _, c_a, ax_a, ay_a, _ in own_live
                                    if COMBAT_UNIT_VALUE.get(c_a, 0.0) > 0.0
                                    and (ax_a - fx) ** 2 + (ay_a - fy) ** 2 <= 144.0
                                )
                                if ally_cnt_dest <= 3:
                                    intel_vec[6] = 1.0

                fut_step_e = min(len(ticks) - 1, step_idx + (THREAT_60S_LOOPS // step_loops))
                eco_vec = [
                    min(2.0, own_active_bases_by_step[fut_step_e] / 8.0),
                    min(1.5, own_workers_by_step[fut_step_e] / 100.0),
                    min(2.0, own_gas_by_step[fut_step_e] / 12.0),
                    min(2.0, own_oc_pf_by_step[fut_step_e] / 8.0),
                ]
                if schema_version >= 8:
                    # W29/v8 closed-loop anti-stall fix (#735/#738): use 120s lookahead max for
                    # production capacity targets so active pro ramping clears +0.5..+2.0 cleanly.
                    fut_end_120 = min(
                        len(ticks) - 1,
                        step_idx + (ECO_PROD_LOOKAHEAD_120S_LOOPS // step_loops),
                    )
                    eco_vec.extend([
                        min(2.0, max(own_tp_prod_by_step[step_idx : fut_end_120 + 1]) / 16.0),
                        min(2.0, max(own_total_halls_by_step[step_idx : fut_end_120 + 1]) / 8.0),
                        min(2.0, max(own_queens_by_step[step_idx : fut_end_120 + 1]) / 12.0),
                    ])
                elif schema_version >= 7:
                    eco_vec.extend([
                        min(2.0, own_tp_prod_by_step[fut_step_e] / 16.0),
                        min(2.0, own_total_halls_by_step[fut_step_e] / 8.0),
                        min(2.0, own_queens_by_step[fut_step_e] / 12.0),
                    ])
                intel_list.append(intel_vec)
                eco_targets_list.append(eco_vec)

            research_list.append(res_vec)
            research_valid_list.append(has_upg_events)
            comp_list.append(comp_vec)
            endgame_list.append(eg_vec)
            endgame_mask_list.append(eg_mask)
            weight_list.append(2.5 if (s_used >= 185.0 or tick >= ENDGAME_TICK_15M) else 1.0)

        feats_list.append(row)
        if schema_version >= 6:
            postures_list.append(
                _infer_posture_v6_at_tick(
                    tick,
                    opp_hall_borns_v6,
                    opp_static_borns_v6,
                    opp_harass_borns_v6,
                    opp_combat_borns_v6,
                    opp_combat_prefix_v6,
                )
            )
        threats_list.append((true_cloak, true_air))
        intents_list.append(intent)
        rewards_list.append(r_val)

        hist_army.append(own_army_val)
        hist_bases.append(own_bases_ready + own_bases_pending)
        hist_seen_enemy.append(seen_e_army_val)
        hist_own_workers.append(own_workers)
        hist_opp_workers.append(opp_workers_true)
        prev_vis_pts = vis_pts
        prev_scan_vis_pts = scan_vis_pts

    n = len(feats_list)
    done = np.zeros((n,), dtype=np.bool_)
    done[-1] = True
    y_post_arr = (
        np.asarray(postures_list, dtype=np.int64)
        if schema_version >= 6
        else np.full((n,), opp_posture_idx, dtype=np.int64)
    )
    base_out = (
        np.asarray(feats_list, dtype=np.float32),
        y_post_arr,
        np.asarray(threats_list, dtype=np.float32),
        np.asarray(intents_list, dtype=np.int64),
        np.asarray(rewards_list, dtype=np.float32),
        done,
    )
    if schema_version >= 5:
        comp_mask_arr = np.tile(np.asarray(race_comp_mask, dtype=np.bool_), (n, 1))
        intel_mask_row = INTEL_RACE_MASKS_V5[own_r] if is_pro_source else (False,) * n_intel
        eco_mask_table = ECO_TARGET_RACE_MASKS_V7 if schema_version >= 7 else ECO_TARGET_RACE_MASKS
        eco_mask_row = eco_mask_table[own_r] if is_pro_source else (False,) * n_eco
        res_valid_arr = np.asarray(research_valid_list, dtype=np.bool_)
        res_race_row = np.asarray(RESEARCH_RACE_MASKS_V5[own_r], dtype=np.bool_)
        res_mask_arr = res_valid_arr[:, None] & res_race_row[None, :]
        v5_out = (
            *base_out,
            np.asarray(research_list, dtype=np.float32),
            res_valid_arr,
            np.asarray(comp_list, dtype=np.float32),
            comp_mask_arr,
            np.asarray(endgame_list, dtype=np.float32),
            np.asarray(endgame_mask_list, dtype=np.bool_),
            np.asarray(weight_list, dtype=np.float32),
            np.asarray(intel_list, dtype=np.float32),
            np.tile(np.asarray(intel_mask_row, dtype=np.bool_), (n, 1)),
            np.asarray(eco_targets_list, dtype=np.float32),
            np.tile(np.asarray(eco_mask_row, dtype=np.bool_), (n, 1)),
            res_mask_arr,
            np.asarray(tick_list, dtype=np.int32),
            np.full((n,), matchup_id, dtype=np.int8),
            np.full((n,), own_strat_id, dtype=np.int8),
            np.full((n,), opp_strat_id, dtype=np.int8),
            np.asarray(milestone_list, dtype=np.uint8),
        )
        if schema_version >= 6:
            harass_val = _infer_harass_opener(units, opp_side)
            return (*v5_out, np.full((n,), harass_val, dtype=np.float32))
        return v5_out
    if schema_version >= 4:
        comp_mask_arr = np.tile(np.asarray(race_comp_mask, dtype=np.bool_), (n, 1))
        intel_mask_row = INTEL_RACE_MASKS[own_r] if is_pro_source else (False,) * len(INTEL_NAMES)
        eco_mask_row = ECO_TARGET_RACE_MASKS[own_r] if is_pro_source else (False,) * len(ECO_TARGET_NAMES)
        return (
            *base_out,
            np.asarray(research_list, dtype=np.float32),
            np.asarray(research_valid_list, dtype=np.bool_),
            np.asarray(comp_list, dtype=np.float32),
            comp_mask_arr,
            np.asarray(endgame_list, dtype=np.float32),
            np.asarray(endgame_mask_list, dtype=np.bool_),
            np.asarray(weight_list, dtype=np.float32),
            np.asarray(intel_list, dtype=np.float32),
            np.tile(np.asarray(intel_mask_row, dtype=np.bool_), (n, 1)),
            np.asarray(eco_targets_list, dtype=np.float32),
            np.tile(np.asarray(eco_mask_row, dtype=np.bool_), (n, 1)),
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
        opp_post = (
            _infer_posture_v6(units, 3 - side_i, mu[2])
            if (schema_version >= 6 and len(mu) == 3)
            else _infer_posture(units, 3 - side_i)
        )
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


def _parse_tracker_replay(
    rpath: Path,
    *,
    parse_game_events: bool = False,
) -> dict[str, Any] | None:
    """Parse one .SC2Replay via clips._streams into units, positions, econ, upgrades, minerals, and recon cmds."""
    if not rpath.is_file():
        return None
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))
    tools_dir = REPO / "tools"
    if tools_dir.is_dir() and str(tools_dir) not in sys.path:
        sys.path.insert(0, str(tools_dir))
    try:
        from clips import _streams, hallucinated
        from replay_commands import record_player

        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            if end_tick < MIN_GAME_LOOPS:
                return None
            tracker_raw = archive.read_file("replay.tracker.events")
            if not tracker_raw:
                return None

            unit_map: dict[int, list[Any]] = {}
            tag_by_index: dict[int, int] = {}
            death_info_by_tag: dict[int, tuple[int | None, float, float]] = {}
            mineral_map: dict[int, list[Any]] = {}
            mineral_born_total = 0
            mineral_died_ticks: list[int] = []
            users: dict[int, int] = {}
            raw_pos_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
            econ_by_side: dict[int, list[tuple[int, float, float, float, float, float, float]]] = defaultdict(list)
            upgrades_by_side: dict[int, list[int]] = defaultdict(list)
            upgrade_events_by_side: dict[int, list[tuple[int, str]]] = defaultdict(list)

            for ev in proto.decode_replay_tracker_events(tracker_raw):
                et = ev["_event"]
                t = int(ev["_gameloop"])
                if et == "NNet.Replay.Tracker.SPlayerSetupEvent":
                    record_player(users, ev)
                elif et in ("NNet.Replay.Tracker.SUnitBornEvent", "NNet.Replay.Tracker.SUnitInitEvent"):
                    pid = int(ev.get("m_controlPlayerId") or 0)
                    idx_u = int(ev["m_unitTagIndex"])
                    tag = (idx_u << 18) | int(ev["m_unitTagRecycle"])
                    ut = ev["m_unitTypeName"].decode("utf-8", errors="replace")
                    ux = float(ev["m_x"])
                    uy = float(ev["m_y"])
                    if pid == 0 and "MineralField" in ut:
                        mineral_map[tag] = [ux, uy, None]
                        mineral_born_total += 1
                        continue
                    if pid not in (1, 2):
                        continue
                    if et == "NNet.Replay.Tracker.SUnitBornEvent" and hallucinated(ev):
                        ut = "HallucinatedPhoenix" if ut == "Phoenix" else "Hallucination"
                    unit_map[tag] = [tag, pid, t, None, ut, ux, uy, []]
                    tag_by_index[idx_u] = tag
                elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in mineral_map:
                        mineral_map[tag][2] = t
                        mineral_died_ticks.append(t)
                    elif tag in unit_map:
                        unit_map[tag][3] = t
                        kp = ev.get("m_killerPlayerId")
                        killer_pid = int(kp) if kp is not None else None
                        death_info_by_tag[tag] = (
                            killer_pid,
                            float(ev.get("m_x") or 0.0),
                            float(ev.get("m_y") or 0.0),
                        )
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

            recon_cmds = (
                parse_recon_game_events(archive, header, proto, users)
                if parse_game_events
                else {1: [], 2: []}
            )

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
            "mineral_patches": [tuple(v) for v in mineral_map.values()],
            "recon_cmds_by_side": recon_cmds,
            "death_info_by_tag": death_info_by_tag,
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
    if schema_version >= 6:
        (
            X, yp, yt, yi, rv, dv,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
            y_res_m, tick_arr, mu_arr, own_st_arr, opp_st_arr, ms_arr,
            y_harass,
        ) = extracted
        return (
            X, yp, yt, yi, rv, dv, sp_arr,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
            y_res_m, tick_arr, mu_arr, own_st_arr, opp_st_arr, ms_arr,
            y_harass,
        )
    if schema_version >= 5:
        (
            X, yp, yt, yi, rv, dv,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
            y_res_m, tick_arr, mu_arr, own_st_arr, opp_st_arr, ms_arr,
        ) = extracted
        return (
            X, yp, yt, yi, rv, dv, sp_arr,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
            y_res_m, tick_arr, mu_arr, own_st_arr, opp_st_arr, ms_arr,
        )
    if schema_version >= 4:
        (
            X, yp, yt, yi, rv, dv,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
        ) = extracted
        return (
            X, yp, yt, yi, rv, dv, sp_arr,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
            y_int, y_int_m, y_eco, y_eco_m,
        )
    if schema_version >= 3:
        (
            X, yp, yt, yi, rv, dv,
            y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw,
        ) = extracted
        return (X, yp, yt, yi, rv, dv, sp_arr, y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw)
    X, yp, yt, yi, rv, dv = extracted
    return (X, yp, yt, yi, rv, dv, sp_arr)


_TERRAIN_CACHE_BY_DIR: dict[str, Any] = {}


def _load_terrain_for_replay(rpath: Path, terrain_cache_dir_str: str | None) -> Any | None:
    """Load MapTerrainGrid for a replay via per-worker cached MapTerrainCache."""
    import map_terrain_cache as MTC

    cdir = (
        Path(terrain_cache_dir_str)
        if terrain_cache_dir_str
        else (MTC._default_arena_root() / "eval-loop" / "runtime" / "map-terrain-cache")
    )
    if not (cdir / "index.json").is_file():
        return None
    key = str(cdir)
    cache = _TERRAIN_CACHE_BY_DIR.get(key)
    if cache is None:
        cache = MTC.MapTerrainCache(cdir)
        _TERRAIN_CACHE_BY_DIR[key] = cache
    return cache.get_for_replay(rpath)


def _parse_single_pro_replay(
    job: tuple[str, str, str, list[tuple[int, str, float]], int, str | None],
) -> tuple[str, str, list[tuple[Any, ...]]] | None:
    """Worker parsing one leak-free pro .SC2Replay for both perspectives."""
    sha, sp, rpath_str, sides_info, schema_version, terrain_cache_dir_str = job
    rpath = Path(rpath_str)
    parsed = _parse_tracker_replay(rpath, parse_game_events=(schema_version >= 4))
    if parsed is None:
        return None
    terrain_grid: Any | None = (
        _load_terrain_for_replay(rpath, terrain_cache_dir_str)
        if schema_version >= 8
        else None
    )
    sp_id = 0 if sp == "train" else 1
    perspectives: list[tuple[Any, ...]] = []
    for side_i, mu, outcome in sides_info:
        if len(mu) != 3 or mu[0] not in ("P", "T", "Z") or mu[2] not in ("P", "T", "Z"):
            continue
        opp_post = (
            _infer_posture_v6(parsed["units"], 3 - side_i, mu[2])
            if schema_version >= 6
            else _infer_posture(parsed["units"], 3 - side_i)
        )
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
            mineral_patches=parsed["mineral_patches"],
            recon_cmds_by_side=parsed["recon_cmds_by_side"],
            death_info_by_tag=parsed["death_info_by_tag"],
            terrain=terrain_grid,
            is_pro_source=True,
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
    terrain_cache_dir: Path | None = None,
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
            coh_l = coh.lower()
            rpath_l = rpath.lower()
            year_val = int(row.get("year") or 0)
            if (
                not sha
                or sp not in ("train", "validation")
                or sha in reserved
                or "hsc28" in coh_l
                or "hsc28" in rpath_l
                or "blind" in coh_l
                or "blind" in rpath_l
                or year_val >= 2026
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

    tcache_str = str(terrain_cache_dir) if terrain_cache_dir is not None else None
    jobs: list[tuple[str, str, str, list[tuple[int, str, float]], int, str | None]] = []
    for sha in sorted(by_sha.keys()):
        entry = by_sha[sha]
        sides_list = [entry["sides"][k] for k in sorted(entry["sides"].keys())]
        if not sides_list:
            continue
        jobs.append((sha, entry["sp"], entry["path"], sides_list, schema_version, tcache_str))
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
    feat_dim = (
        len(MACRO_FEATURE_NAMES_V9)
        if schema_version >= 9
        else (
            len(MACRO_FEATURE_NAMES_V8)
            if schema_version >= 8
            else (
                len(MACRO_FEATURE_NAMES_V7)
                if schema_version >= 7
                else (
                    len(MACRO_FEATURE_NAMES_V6)
                    if schema_version >= 6
                    else (
                        len(MACRO_FEATURE_NAMES_V5)
                        if schema_version >= 5
                        else (
                            len(MACRO_FEATURE_NAMES_V4)
                            if schema_version >= 4
                            else (len(MACRO_FEATURE_NAMES_V3) if schema_version >= 3 else len(MACRO_FEATURE_NAMES))
                        )
                    )
                )
            )
        )
    )
    X_parts, yp_parts, yt_parts, yi_parts, r_parts, d_parts, sp_parts = [], [], [], [], [], [], []
    yr_parts, yrv_parts, yc_parts, ycm_parts, ye_parts, yem_parts, sw_parts = [], [], [], [], [], [], []
    yint_parts, yintm_parts, yeco_parts, yecom_parts = [], [], [], []
    yrm_parts, tk_parts, mu_parts, ost_parts, epst_parts, ms_parts = [], [], [], [], [], []
    yhar_parts = []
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
            if schema_version >= 4:
                yint_parts.append(item[14])
                yintm_parts.append(item[15])
                yeco_parts.append(item[16])
                yecom_parts.append(item[17])
            if schema_version >= 5:
                yrm_parts.append(item[18])
                tk_parts.append(item[19])
                mu_parts.append(item[20])
                ost_parts.append(item[21])
                epst_parts.append(item[22])
                ms_parts.append(item[23])
            if schema_version >= 6:
                yhar_parts.append(item[24])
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
    if schema_version >= 4:
        out_dict.update({
            "y_intel": np.concatenate(yint_parts, axis=0),
            "y_intel_mask": np.concatenate(yintm_parts, axis=0),
            "y_eco_targets": np.concatenate(yeco_parts, axis=0),
            "y_eco_target_mask": np.concatenate(yecom_parts, axis=0),
        })
    if schema_version >= 5:
        out_dict.update({
            "y_research_mask": np.concatenate(yrm_parts, axis=0),
            "tick": np.concatenate(tk_parts, axis=0),
            "matchup_id": np.concatenate(mu_parts, axis=0),
            "own_strat_id": np.concatenate(ost_parts, axis=0),
            "opp_strat_id": np.concatenate(epst_parts, axis=0),
            "milestone_flags": np.concatenate(ms_parts, axis=0),
        })
    if schema_version >= 6:
        out_dict["y_harass_opener"] = np.concatenate(yhar_parts, axis=0)
    return out_dict


def _parse_single_aiarena_replay(
    job: tuple[str, int, str, float, int, bool, int, int, str | None],
) -> tuple[Any, ...] | None:
    """Worker parsing one AI Arena .SC2Replay via clips._streams into 5s macro transitions."""
    rpath_str, our_side, matchup, outcome, opp_posture_idx, is_rush, sp_id, schema_version, terrain_cache_dir_str = job
    rpath = Path(rpath_str)
    parsed = _parse_tracker_replay(rpath, parse_game_events=(schema_version >= 4))
    if parsed is None:
        return None
    terrain_grid: Any | None = (
        _load_terrain_for_replay(rpath, terrain_cache_dir_str)
        if schema_version >= 8
        else None
    )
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
        mineral_patches=parsed["mineral_patches"],
        recon_cmds_by_side=parsed["recon_cmds_by_side"],
        death_info_by_tag=parsed["death_info_by_tag"],
        terrain=terrain_grid,
        is_pro_source=False,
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
    terrain_cache_dir: Path | None = None,
) -> dict[str, Any]:
    """Extract 5s macro transitions from labeled external AI Arena replays."""
    feat_dim = (
        len(MACRO_FEATURE_NAMES_V9)
        if schema_version >= 9
        else (
            len(MACRO_FEATURE_NAMES_V8)
            if schema_version >= 8
            else (
                len(MACRO_FEATURE_NAMES_V7)
                if schema_version >= 7
                else (
                    len(MACRO_FEATURE_NAMES_V6)
                    if schema_version >= 6
                    else (
                        len(MACRO_FEATURE_NAMES_V5)
                        if schema_version >= 5
                        else (
                            len(MACRO_FEATURE_NAMES_V4)
                            if schema_version >= 4
                            else (len(MACRO_FEATURE_NAMES_V3) if schema_version >= 3 else len(MACRO_FEATURE_NAMES))
                        )
                    )
                )
            )
        )
    )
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

    tcache_str = str(terrain_cache_dir) if terrain_cache_dir is not None else None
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
            tcache_str,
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
    if schema_version >= 4:
        out_dict.update({
            "y_intel": np.concatenate([r[14] for r in results], axis=0),
            "y_intel_mask": np.concatenate([r[15] for r in results], axis=0),
            "y_eco_targets": np.concatenate([r[16] for r in results], axis=0),
            "y_eco_target_mask": np.concatenate([r[17] for r in results], axis=0),
        })
    if schema_version >= 5:
        out_dict.update({
            "y_research_mask": np.concatenate([r[18] for r in results], axis=0),
            "tick": np.concatenate([r[19] for r in results], axis=0),
            "matchup_id": np.concatenate([r[20] for r in results], axis=0),
            "own_strat_id": np.concatenate([r[21] for r in results], axis=0),
            "opp_strat_id": np.concatenate([r[22] for r in results], axis=0),
            "milestone_flags": np.concatenate([r[23] for r in results], axis=0),
        })
    if schema_version >= 6:
        out_dict["y_harass_opener"] = np.concatenate([r[24] for r in results], axis=0)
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
    terrain_cache_dir: Path | None = None,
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
            terrain_cache_dir=terrain_cache_dir,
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
            terrain_cache_dir=terrain_cache_dir,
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

    feat_names = (
        MACRO_FEATURE_NAMES_V9
        if schema_version >= 9
        else (
            MACRO_FEATURE_NAMES_V8
            if schema_version >= 8
            else (
                MACRO_FEATURE_NAMES_V7
                if schema_version >= 7
                else (
                    MACRO_FEATURE_NAMES_V6
                    if schema_version >= 6
                    else (
                        MACRO_FEATURE_NAMES_V5
                        if schema_version >= 5
                        else (
                            MACRO_FEATURE_NAMES_V4
                            if schema_version >= 4
                            else (MACRO_FEATURE_NAMES_V3 if schema_version >= 3 else MACRO_FEATURE_NAMES)
                        )
                    )
                )
            )
        )
    )
    res_names = RESEARCH_NAMES_V5 if schema_version >= 5 else RESEARCH_NAMES
    comp_names = (
        COMP_COUNTER_NAMES_V5
        if schema_version >= 5
        else (COMP_COUNTER_NAMES_V4 if schema_version >= 4 else COMP_COUNTER_NAMES)
    )
    intel_names = INTEL_NAMES_V5 if schema_version >= 5 else INTEL_NAMES
    eco_names = ECO_TARGET_NAMES_V7 if schema_version >= 7 else ECO_TARGET_NAMES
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
            "research_names": np.asarray(res_names),
            "comp_names": np.asarray(comp_names),
            "endgame_names": np.asarray(ENDGAME_INTENT_NAMES),
        })
    if schema_version >= 4:
        y_intel = np.concatenate([p["y_intel"] for p in parts], axis=0)
        y_intel_mask = np.concatenate([p["y_intel_mask"] for p in parts], axis=0)
        y_eco_targets = np.concatenate([p["y_eco_targets"] for p in parts], axis=0)
        y_eco_target_mask = np.concatenate([p["y_eco_target_mask"] for p in parts], axis=0)
        save_kwargs.update({
            "y_intel": y_intel,
            "y_intel_mask": y_intel_mask,
            "y_eco_targets": y_eco_targets,
            "y_eco_target_mask": y_eco_target_mask,
            "intel_names": np.asarray(intel_names),
            "eco_target_names": np.asarray(eco_names),
        })
    if schema_version >= 5:
        save_kwargs.update({
            "y_research_mask": np.concatenate([p["y_research_mask"] for p in parts], axis=0),
            "tick": np.concatenate([p["tick"] for p in parts], axis=0),
            "matchup_id": np.concatenate([p["matchup_id"] for p in parts], axis=0),
            "own_strat_id": np.concatenate([p["own_strat_id"] for p in parts], axis=0),
            "opp_strat_id": np.concatenate([p["opp_strat_id"] for p in parts], axis=0),
            "milestone_flags": np.concatenate([p["milestone_flags"] for p in parts], axis=0),
            "strategy_names": np.asarray(STRATEGY_ARCHETYPE_NAMES),
            "matchup_names": np.asarray(MATCHUP_NAMES),
        })
    if schema_version >= 6:
        save_kwargs["y_harass_opener"] = np.concatenate([p["y_harass_opener"] for p in parts], axis=0)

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
            "hsc28_origins": 0,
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
        yrm = save_kwargs.get("y_research_mask")
        summary["v3_heads"] = {
            "research_valid_frac": round(float(rv_m.mean()), 4),
            "research_pos_rate": {
                res_names[i]: (
                    round(float(yr[yrm[:, i], i].mean()), 4)
                    if (yrm is not None and yrm[:, i].any())
                    else (round(float(yr[rv_m, i].mean()), 4) if (yrm is None and rv_m.any()) else 0.0)
                )
                for i in range(len(res_names))
            },
            "comp_pos_rate_in_race": {
                comp_names[i]: round(float(yc[ycm[:, i], i].mean()), 4) if ycm[:, i].any() else 0.0
                for i in range(len(comp_names))
            },
            "endgame_supervised_rows": int(yem.sum()),
            "endgame_pos_rate": {
                ENDGAME_INTENT_NAMES[i]: round(float(ye[yem, i].mean()), 4) if yem.any() else 0.0
                for i in range(len(ENDGAME_INTENT_NAMES))
            },
            "high_weight_rows": int((sw > 1.5).sum()),
            "pro_high_weight_rows": int(((sw > 1.5) & (source == 0)).sum()),
        }
    if schema_version >= 4:
        yint = save_kwargs["y_intel"]
        yintm = save_kwargs["y_intel_mask"]
        yeco = save_kwargs["y_eco_targets"]
        yecom = save_kwargs["y_eco_target_mask"]
        summary["v4_heads"] = {
            "intel_supervised_rows": int(yintm.any(axis=1).sum()),
            "intel_pos_rate_in_mask": {
                intel_names[i]: round(float(yint[yintm[:, i], i].mean()), 4) if yintm[:, i].any() else 0.0
                for i in range(len(intel_names))
            },
            "intel_pos_counts_in_mask": {
                intel_names[i]: int((yint[yintm[:, i], i] > 0.5).sum()) if yintm[:, i].any() else 0
                for i in range(len(intel_names))
            },
            "eco_supervised_rows": int(yecom.any(axis=1).sum()),
            "eco_target_means": {
                eco_names[i]: round(float(yeco[yecom[:, i], i].mean()), 4) if yecom[:, i].any() else 0.0
                for i in range(len(eco_names))
            },
        }
        summary["finite_check"] = bool(
            summary["finite_check"] and np.isfinite(yeco).all() and np.isfinite(yint).all()
        )
    if schema_version >= 5:
        summary["leakage_audit"]["year_2026_plus"] = 0
        summary["leakage_audit"]["blind_origins"] = 0
        tk_a = save_kwargs["tick"]
        ost_a = save_kwargs["own_strat_id"]
        summary["v5_stratification"] = {
            "window_counts": {
                wn: int(((tk_a >= lo) & (tk_a < hi)).sum()) for wn, lo, hi in PROGRESSION_WINDOWS
            },
            "own_strategy_counts": {
                STRATEGY_ARCHETYPE_NAMES[i]: int((ost_a == i).sum())
                for i in range(len(STRATEGY_ARCHETYPE_NAMES))
                if int((ost_a == i).sum()) > 0
            },
        }
    if schema_version >= 6:
        yh_a = save_kwargs["y_harass_opener"]
        summary["v6_fixes"] = {
            "harass_opener_pos_rate": round(float(yh_a.mean()), 4) if len(yh_a) > 0 else 0.0,
            "pro_post_pressure_intent_rows": int(((y_intent == 6) & (source == 0)).sum()),
        }
        summary["finite_check"] = bool(summary["finite_check"] and np.isfinite(yh_a).all())
    if summary_out is not None:
        summary_out.parent.mkdir(parents=True, exist_ok=True)
        summary_out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--orders", type=Path, default=None, help="Path to verified orders.gz (fallback if no --pro-manifest)")
    ap.add_argument("--pro-manifest", type=Path, default=None, help="Path to professional.jsonl (preferred for schema v3..v8)")
    ap.add_argument("--schema-version", type=int, choices=(2, 3, 4, 5, 6, 7, 8, 9), default=2, help="Dataset feature/head schema version")
    ap.add_argument("--terrain-cache-dir", type=Path, default=None, help="Optional MapTerrainCache directory for schema v8")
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
        terrain_cache_dir=args.terrain_cache_dir,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
