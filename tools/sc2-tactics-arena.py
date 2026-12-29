#!/usr/bin/env python3
"""
Real-SC2_x64 Physics-Accurate Micro Skirmish Arena 2.0 (`tools/sc2-tactics-arena.py`)

Runs deterministic, multi-scenario real-SC2_x64 (Blizzard 4.10) micro skirmishes
inside `docker.io/aiarena/arenaclient-combined:v0.8.0` using SC2 `RequestDebug`
(`DebugCreateUnit` + `DebugKillUnit` + `DebugGameState`), resetting units cleanly
between scenarios WITHOUT rebooting SC2_x64.

Modes:
  --mode probe             : Standalone 1-SC2 RequestDebug feasibility check.
  --mode duel              : 2-Participant real-SC2_x64 physics skirmish arena:
      --opponent dummy     : Legacy scripted diagnostic fixtures only.
      --opponent self      : Default live duel. Use --rival rotate for a seeded roster opponent.
                             Without a roster this is self-play (LIVE Mothman on BOTH P1 & P2,
                             matching each scenario's `our_race` and `enemy_race`!).

Terrain Modes (computed directly from real SC2 map grids & mineral patches):
  open | high-ground-ramp | flank-surround | cliff-air-chasm | mineral-line-harass

Selective Per-Player Upgrades & Unit States:
  Supports per-scenario `upgrades`, `p1_upgrades`, `p2_upgrades` (Burrow, TunnelingClaws,
  GlialReconstitution, MetabolicBoost, CentrifugalHooks, LurkerRange, AdaptiveTalons,
  GroovedSpines, MuscularAugments, Blink, Charge, ThermalLance, PsiStorm, Stim,
  CombatShield, ConcussiveShells, DrillingClaws, SmartServos, Cloak/BansheeCloak/
  PersonalCloaking, AdvancedBallistics), pre-burrowed & pre-sieged units, and pre-cloak.

Usage (from host):
  python3 tools/sc2-tactics-arena.py --mode duel --race all --out out.json --render-dir visuals/
  python3 tools/sc2-tactics-arena.py --mode duel --opponent self --scenario z09 --render-dir /tmp/self_z09
  python3 tools/sc2-tactics-arena.py --mode duel --terrain high-ground-ramp --out /tmp/ramps.json
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import concurrent.futures
import copy
import fcntl
import hashlib
import json
import math
import os
import subprocess
import sys
import tempfile
import time
from collections import Counter, deque
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

DEFAULT_IMAGE = "docker.io/aiarena/arenaclient-combined:v0.8.0"
DEFAULT_MAPS_DIR = Path("/home/sjaconette/sc2-local-arena/maps")
DEFAULT_ARENA_DIR = Path("/home/sjaconette/sc2-local-arena")
DEFAULT_REPO_DIR = Path("/home/sjaconette/repos/mothman-sc2-bot")
DEFAULT_MAP = "AcropolisAIE.SC2Map"
DEFAULT_SCENARIOS_FILE = Path(__file__).resolve().parent / "arena-scenarios.json"
CORROSIVE_BILE = 2338
CORROSIVE_BILE_EFFECT = 11

VALID_TERRAINS = (
    "open",
    "high-ground-ramp",
    "flank-surround",
    "cliff-air-chasm",
    "mineral-line-harass",
    "mineral-wall",
    "destructible-rock",
    "collapsible-tower",
    "main-ramp-wall",
    "natural-expand",
)
VALID_TIERS = ("canonical", "regression", "econ-harass", "non-combat")
VALID_SCORING_MODES = ("combat", "mineral-defense", "worker-runby", "non-combat")
VALID_NON_COMBAT_OBJECTIVES = (
    "support-survival",
    "mining-priority",
    "probe-harass-disrupt",
    "worker-stack-drill",
    "mineral-wall-clear",
    "destructible-rocks",
    "deployable-wall-control",
    "worker-only-path",
    "stasis-and-utility",
    "repair-hold",
    "building-cleanup",
)
VALID_CATEGORIES = (
    "detection-snipe",
    "stalker-blink",
    "runby-offense",
    "runby-defense",
    "stasis-ward",
    "yamato-jump",
    "transport-nydus",
    "burrow-micro",
    "spellcasters",
    "ability-mastery",
    "non-combat",
    "kiting-concave",
    "flank-surround",
    "high-ground-ramp",
    "air-superiority",
    "early-rush-defense",
    "capital-endgame",
    "regression",
)
VALID_RACES = ("Protoss", "Terran", "Zerg")
VALID_P2_WORKER_MICROS = ("brawl", "cooldown-weave-kite")
MINING_ORDER_ABILITY_IDS = {295, 296, 298, 299, 1183, 1184, 3666}
# Include the generic return command alongside race-specific harvest orders.
ACTIVE_MINING_ORDERS = MINING_ORDER_ABILITY_IDS | {3667}
CARRYING_MINERAL_BUFF_IDS = {271, 272}

# Canonical SC2 UnitTypeIds (Blizzard 4.10/5.0.14 — synced with add-arena-scenario skill)
UNIT_IDS: dict[str, int] = {
    # Terran (33)
    "marine": 48,
    "reaper": 49,
    "marauder": 51,
    "medivac": 54,
    "siege-tank": 33,
    "siege-tank-sieged": 32,
    "hellion": 53,
    "hellbat": 484,
    "ghost": 50,
    "raven": 56,
    "auto-turret": 31,
    "thor": 52,
    "thor-ap": 691,
    "viking-fighter": 35,
    "viking-assault": 34,
    "banshee": 55,
    "widow-mine": 498,
    "widow-mine-burrowed": 500,
    "liberator": 689,
    "liberator-ag": 734,
    "cyclone": 692,
    "battlecruiser": 57,
    "scv": 45,
    "planetary-fortress": 130,
    "orbital-command": 132,
    "orbital-command-flying": 134,
    "command-center": 18,
    "command-center-flying": 36,
    "missile-turret": 23,
    "bunker": 24,
    "supply-depot": 19,
    "supply-depot-lowered": 47,
    "barracks": 21,
    "barracks-flying": 46,
    "factory": 27,
    "factory-flying": 43,
    "starport": 28,
    "starport-flying": 44,
    "armory": 29,
    "sensor-tower": 25,
    "ghost-academy": 26,
    # Protoss (30)
    "zealot": 73,
    "stalker": 74,
    "sentry": 77,
    "adept": 311,
    "immortal": 83,
    "colossus": 4,
    "disruptor": 694,
    "high-templar": 75,
    "dark-templar": 76,
    "archon": 141,
    "phoenix": 78,
    "oracle": 495,
    "void-ray": 80,
    "carrier": 79,
    "tempest": 496,
    "mothership": 10,
    "observer": 82,
    "observer-siege-mode": 1911,
    "warp-prism": 81,
    "warp-prism-phasing": 136,
    "probe": 84,
    "nexus": 59,
    "photon-cannon": 66,
    "pylon": 60,
    "shield-battery": 1910,
    "gateway": 62,
    "warp-gate": 133,
    "cybernetics-core": 72,
    "dark-shrine": 69,
    "stargate": 67,
    "robotics-facility": 71,
    "oracle-stasis-trap": 732,
    "stasis-trap": 732,
    # Zerg (41 — incl. burrowed variants, static detectors, Dropperlord, Nydus & structures)
    "zergling": 105,
    "zergling-burrowed": 119,
    "baneling": 9,
    "baneling-burrowed": 115,
    "roach": 110,
    "roach-burrowed": 118,
    "ravager": 688,
    "ravager-burrowed": 690,
    "hydralisk": 107,
    "hydralisk-burrowed": 117,
    "mutalisk": 108,
    "corruptor": 112,
    "queen": 126,
    "queen-burrowed": 125,
    "ultralisk": 109,
    "ultralisk-burrowed": 131,
    "infestor": 111,
    "infestor-burrowed": 127,
    "swarm-host": 494,
    "swarm-host-burrowed": 493,
    "locust": 489,
    "locust-mp": 489,
    "locust-flying": 693,
    "locust-mp-flying": 693,
    "viper": 499,
    "brood-lord": 114,
    "lurker-mp": 502,
    "lurker-mp-burrowed": 503,
    "overseer": 129,
    "overseer-siege-mode": 1912,
    "overlord": 106,
    "overlord-transport": 893,
    "dropperlord": 893,
    "hatchery": 86,
    "lair": 100,
    "hive": 101,
    "spire": 92,
    "evolution-chamber": 90,
    "spore-crawler": 99,
    "spine-crawler": 98,
    "nydus-canal": 142,
    "nydus-worm": 142,
    "nydus-network": 95,
    "creep-tumor-burrowed": 137,
    "drone": 104,
    "drone-burrowed": 116,
}

# Canonical primary display name per UnitTypeId (avoids alias collisions)
CANONICAL_UNIT_NAMES: dict[int, str] = {}
for _uname, _uid in UNIT_IDS.items():
    if _uid not in CANONICAL_UNIT_NAMES:
        CANONICAL_UNIT_NAMES[_uid] = _uname

# Approximate mineral + 1.5*gas weighted combat value per unit (synced with add-arena-scenario skill)
UNIT_VALUES: dict[int, float] = {
    # Terran
    48: 50.0,     # marine
    49: 125.0,    # reaper
    51: 137.5,    # marauder
    54: 250.0,    # medivac
    33: 337.5,    # siege-tank
    32: 337.5,    # siege-tank-sieged
    53: 100.0,    # hellion
    484: 100.0,   # hellbat
    50: 337.5,    # ghost
    56: 400.0,    # raven
    31: 0.0,      # Auto-Turret costs energy only
    52: 600.0,    # thor
    691: 600.0,   # thor-ap (high-impact payload)
    35: 262.5,    # viking-fighter
    34: 262.5,    # viking-assault
    55: 300.0,    # banshee
    498: 112.5,   # widow-mine
    500: 112.5,   # widow-mine-burrowed
    689: 375.0,   # liberator
    734: 375.0,   # liberator-ag
    692: 300.0,   # cyclone
    57: 850.0,    # battlecruiser
    45: 50.0,     # scv
    130: 775.0,   # planetary-fortress (550M + 1.5*150G)
    132: 550.0,   # orbital-command
    134: 550.0,   # orbital-command-flying
    18: 400.0,    # command-center
    36: 400.0,    # command-center-flying
    23: 100.0,    # missile-turret
    24: 100.0,    # bunker
    19: 100.0,    # supply-depot
    47: 100.0,    # supply-depot-lowered
    21: 150.0,    # barracks
    46: 150.0,    # barracks-flying
    27: 300.0,    # factory
    43: 300.0,    # factory-flying
    28: 300.0,    # starport
    44: 300.0,    # starport-flying
    29: 300.0,    # armory
    25: 275.0,    # sensor-tower
    26: 225.0,    # ghost-academy
    # Protoss
    73: 100.0,    # zealot
    74: 200.0,    # stalker
    77: 200.0,    # sentry
    311: 137.5,   # adept
    83: 425.0,    # immortal
    4: 600.0,     # colossus
    694: 375.0,   # disruptor
    75: 275.0,    # high-templar
    76: 312.5,    # dark-templar
    141: 550.0,   # archon
    78: 300.0,    # phoenix
    495: 375.0,   # oracle
    80: 475.0,    # void-ray
    79: 725.0,    # carrier
    496: 512.5,   # tempest
    10: 1000.0,   # mothership (400M + 400G)
    82: 137.5,    # observer
    1911: 137.5,  # observer-siege-mode
    81: 250.0,    # warp-prism
    136: 250.0,   # warp-prism-phasing
    84: 50.0,     # probe
    59: 400.0,    # nexus
    66: 150.0,    # photon-cannon
    60: 100.0,    # pylon
    1910: 100.0,  # shield-battery
    62: 150.0,    # gateway
    133: 150.0,   # warp-gate
    72: 150.0,    # cybernetics-core
    69: 250.0,    # dark-shrine
    67: 375.0,    # stargate
    71: 300.0,    # robotics-facility
    732: 50.0,    # oracle-stasis-trap
    # Zerg
    105: 25.0,    # zergling
    119: 25.0,    # zergling-burrowed
    9: 87.5,      # baneling
    115: 87.5,    # baneling-burrowed
    110: 112.5,   # roach
    118: 112.5,   # roach-burrowed
    688: 250.0,   # ravager
    690: 250.0,   # ravager-burrowed
    107: 175.0,   # hydralisk
    117: 175.0,   # hydralisk-burrowed
    108: 250.0,   # mutalisk
    112: 300.0,   # corruptor
    126: 150.0,   # queen
    125: 150.0,   # queen-burrowed
    109: 575.0,   # ultralisk
    131: 575.0,   # ultralisk-burrowed
    111: 325.0,   # infestor
    127: 325.0,   # infestor-burrowed
    494: 212.5,   # swarm-host
    493: 212.5,   # swarm-host-burrowed
    489: 0.0,     # locust (free spawned)
    693: 0.0,     # locust-flying (free spawned)
    499: 400.0,   # viper
    114: 675.0,   # brood-lord
    502: 375.0,   # lurker-mp
    503: 375.0,   # lurker-mp-burrowed
    129: 225.0,   # overseer
    1912: 225.0,  # overseer-siege-mode
    106: 100.0,   # overlord
    893: 150.0,   # overlord-transport (Dropperlord)
    86: 300.0,    # hatchery
    100: 450.0,   # lair
    101: 600.0,   # hive
    92: 500.0,    # spire
    90: 75.0,     # evolution-chamber
    99: 125.0,    # spore-crawler
    98: 150.0,    # spine-crawler
    142: 100.0,   # nydus-canal / nydus-worm
    95: 450.0,    # nydus-network
    137: 0.0,     # creep-tumor-burrowed
    104: 50.0,    # drone
    116: 50.0,    # drone-burrowed
}

DEFAULT_MAX_LOOPS = 960          # ~42.9s real Faster SC2 combat
STALEMATE_NO_DAMAGE_LOOPS = 168  # 7.5s with zero HP/shield damage or unit deaths -> stalemate stop
POINTS_WIN_TRADE = 1.25          # trade >= 1.25x on timeout/stalemate -> Points Win
POINTS_LOSS_TRADE = 0.80         # trade <= 0.80x on timeout/stalemate -> Points Loss
MAX_SCENARIOS_PER_BATCH = 10     # cap monotonic upgrade chain batch length to keep containers crisp

# Loop 83: Macro-leak telemetry ability sets (strictly excludes tactical abilities like Prism Warp-In
# 1413..1419, Carrier Interceptor 1042, Nydus Worm 1768, Auto-Turret 1764, Stasis Ward 2505,
# Creep Tumor 1694/3691, Queen Inject 251, Mass Recall 3757, Energy Recharge 4126/4107).
MACRO_WORKER_TRAIN_ABILITY_IDS: set[int] = {524, 1006, 1342}  # TrainSCV, TrainProbe, TrainDrone
MACRO_BUILD_ABILITY_IDS: set[int] = {
    318, 319, 320, 321, 322, 323, 324, 326, 327, 328, 329, 331, 333,
    421, 422, 454, 455, 487, 488, 3682, 3683,
    880, 881, 882, 883, 884, 885, 886, 887, 889, 890, 891, 892, 893, 894, 895,
    1152, 1154, 1155, 1156, 1157, 1158, 1159, 1160, 1161, 1162, 1163, 1165, 1166, 1167,
    1216, 1218, 1220, 1450, 1516,
}
MACRO_OTHER_ABILITY_IDS: set[int] = {
    110, 171, 255,
    560, 561, 562, 563, 591, 594, 595, 596, 597, 614, 620, 621, 622, 623, 624, 626,
    916, 917, 919, 920, 921, 922, 946, 948, 950, 954, 955, 976, 977, 978, 979, 994,
    1343, 1344, 1345, 1346, 1348, 1351, 1352, 1353, 1354, 1356, 1632, 3755,
}
MACRO_ALL_ABILITY_IDS: set[int] = (
    MACRO_WORKER_TRAIN_ABILITY_IDS | MACRO_BUILD_ABILITY_IDS | MACRO_OTHER_ABILITY_IDS
)
# Abilities absent on Blizzard 4.10 (`Base75689`) that require SC2 5.0.14+
PATCH_5014_ONLY_ABILITIES: set[int] = {4111, 4126, 4107}
PATCH_5014_INCOMPATIBLE_UNITS: dict[str, str] = {
    "cyclone": "Cyclone stats and Lock-On reworked in 5.0.12+",
    "raven": "Raven spells reworked in 5.0.11+ (Anti-Armor Missile / Interference Matrix)",
    "mothership": "Mothership cloak, Time Warp, and abductable status reworked in 5.0.12+",
}
PATCH_5014_CAVEAT_UNITS: dict[str, str] = {
    "infestor": "Infested Terran removed / Microbial Shroud added post-4.10 (Fungal/Neural usable)",
    "void-ray": "Void Ray speed/cost and Prismatic Alignment changed post-4.10",
    "shield-battery": "Battery Overcharge added and later replaced post-4.10",
    "widow-mine": "Widow Mine targeting/cloak delay adjusted post-4.10",
}
PATCH_5014_INCOMPATIBLE_UPGRADES: dict[str, str] = {
    "HydraliskFrenzy": "Hydralisk Lunge/Frenzy absent on Base75689",
    "InterferenceMatrix": "Raven Interference Matrix research changed post-4.10",
    "CycloneLockOnDamage": "Cyclone upgrade changed with 5.0.12 rework",
    "TempestGroundAttackUpgrade": "Tempest Tectonic Destabilizers changed post-4.10",
    "FluxVanes": "Void Ray Flux Vanes upgrade absent on Base75689",
}


def classify_base75689_compat(spec: SkirmishSpec | dict[str, Any]) -> dict[str, Any]:
    """Tag Patch 4.10 (Base75689) vs 5.0.14+ compatibility for pro-imitation scoring."""
    is_dict = isinstance(spec, dict)
    get = (lambda k, d=None: spec.get(k, d)) if is_dict else (lambda k, d=None: getattr(spec, k, d))
    incompatible_reasons: list[str] = []
    caveat_reasons: list[str] = []

    if get("requires_5014", False):
        incompatible_reasons.append("requires_5014 flag set")

    exp_abs = [int(x) for x in (get("expected_abilities") or [])]
    for ab in exp_abs:
        if ab in PATCH_5014_ONLY_ABILITIES:
            incompatible_reasons.append(f"ability {ab} requires 5.0.14+")
        elif ab == 3747:
            incompatible_reasons.append("ability 3747 (Interference Matrix) changed post-4.10")

    upgrades = list(get("p1_upgrades") or []) + list(get("p2_upgrades") or []) + list(get("upgrades") or [])
    for upg in sorted(set(upgrades)):
        if upg in PATCH_5014_INCOMPATIBLE_UPGRADES:
            incompatible_reasons.append(f"upgrade {upg}: {PATCH_5014_INCOMPATIBLE_UPGRADES[upg]}")

    unit_names: set[str] = set()
    for field_name in ("p1_units", "p2_units", "p1_natural_units", "p2_natural_units"):
        for entry in (get(field_name) or []):
            if entry:
                unit_names.add(str(entry[0]).lower())
    for lt_field in ("p1_loaded_transports", "p2_loaded_transports"):
        for lt in (get(lt_field) or []):
            if isinstance(lt, dict):
                if lt.get("transport"):
                    unit_names.add(str(lt["transport"]).lower())
                for cargo in (lt.get("cargo") or []):
                    if cargo:
                        unit_names.add(str(cargo[0]).lower())
    for fight in (get("fights") or []):
        if isinstance(fight, dict):
            sides = (fight.get("p1_units") or [], fight.get("p2_units") or [])
        elif isinstance(fight, (list, tuple)) and len(fight) >= 3:
            sides = (fight[1] or [], fight[2] or [])
        else:
            sides = ()
        for side_entries in sides:
            for entry in side_entries:
                if entry:
                    unit_names.add(str(entry[0]).lower())

    for uname in sorted(unit_names):
        if uname in PATCH_5014_INCOMPATIBLE_UNITS:
            incompatible_reasons.append(f"unit {uname}: {PATCH_5014_INCOMPATIBLE_UNITS[uname]}")
        elif uname in PATCH_5014_CAVEAT_UNITS:
            caveat_reasons.append(f"unit {uname}: {PATCH_5014_CAVEAT_UNITS[uname]}")

    if incompatible_reasons:
        return {
            "compatible": False,
            "tier": "incompatible",
            "quarantine_pro_imitation": True,
            "reasons": incompatible_reasons + caveat_reasons,
        }
    if caveat_reasons:
        return {
            "compatible": True,
            "tier": "caveat",
            "quarantine_pro_imitation": False,
            "reasons": caveat_reasons,
        }
    return {
        "compatible": True,
        "tier": "clean",
        "quarantine_pro_imitation": False,
        "reasons": [],
    }


def compute_macro_leak_metrics(ability_accepted: dict[str, int]) -> dict[str, Any]:
    """Compute accepted L2 macro commands emitted during a Tactics Arena duel (`fighting` phase)."""
    buildings = 0
    workers = 0
    other = 0
    breakdown: dict[str, int] = {}
    for ab_k, raw_cnt in (ability_accepted or {}).items():
        try:
            ab_id = int(ab_k)
            cnt = int(raw_cnt)
        except (TypeError, ValueError):
            continue
        if cnt <= 0 or ab_id not in MACRO_ALL_ABILITY_IDS:
            continue
        breakdown[str(ab_id)] = cnt
        if ab_id in MACRO_BUILD_ABILITY_IDS:
            buildings += cnt
        elif ab_id in MACRO_WORKER_TRAIN_ABILITY_IDS:
            workers += cnt
        else:
            other += cnt
    return {
        "macro_buildings_built": buildings,
        "macro_workers_trained": workers,
        "macro_ability_cmds": buildings + workers + other,
        "macro_ability_breakdown": dict(sorted(breakdown.items(), key=lambda kv: -kv[1])),
    }


def observe_drill_contact(state, observation):
    """Record enemy types in the delivered player view, without granting vision."""
    if state["phase"] != "fighting" or not state["p1_start_cnt"]:
        return
    elapsed = int(observation.game_loop) - state["fight_start_loop"]
    if elapsed < 0:
        return
    allowed = state["contact_types"]
    seen = Counter(allowed[u.unit_type] for u in observation.raw_data.units
                   if u.alliance == 4 and u.display_type == 1 and u.unit_type in allowed
                   and not u.is_blip and u.cloak != 1)
    info = state.setdefault("player_contact", {"opening": dict(seen), "first": None, "peak": 0})
    if seen and info["first"] is None:
        info["first"] = elapsed
    info["peak"] = max(info["peak"], sum(seen.values()))


@dataclass
class CombatSetup:
    owner: int
    count: int
    start: int
    deferred: list[Any]
    building: set[int] = field(default_factory=set)
    ready: bool = False
    dispatch: int | None = None
    release: int | None = None
    playable: asyncio.Event = field(default_factory=asyncio.Event)

    def schedule(self, loop):
        # Schedule at least one observation ahead so both clients see the
        # split. Align first control to a common 16-step boundary despite
        # small differences in upgrade and queue completion times.
        self.dispatch = ((loop + 8 + 63) // 64) * 64 - 4

    def verify(self, loop, p2_loop, complete, condition):
        # Freshly spawned mirror fleets auto-queue Interceptors immediately.
        # Only isolated fleets should have completed production by release.
        keys = ("hp_missing", "cooling", "interceptor_orders") if self.owner else ("hp_missing", "cooling")
        if (self.dispatch is None or loop != self.dispatch + 4 or p2_loop != loop or not complete
                or any(condition[side][key] for side in ("p1", "p2") for key in keys)):
            raise ValueError(f"Contaminated combat start at {loop}, complete={complete}, {condition}")

    def observe(self, owner, units):
        if owner != self.owner or self.release is not None:
            return
        ships = [u for u in units if u.alliance == 1 and u.unit_type == UNIT_IDS["carrier"]]
        busy = {u.tag for u in ships if any(o.ability_id == 1042 for o in u.orders)}
        self.building.update(busy)
        self.ready = (len(ships) == self.count and not busy
                      and all(u.tag in self.building for u in ships))


def stage_combat(commands, loop, *, replay=False):
    """Spawn both sides in the same observation, before auto-attacks."""
    setup = CombatSetup(0, 0, loop, [c for c in commands if c.HasField("create_unit")])
    commands[:] = [c for c in commands if not c.HasField("create_unit")]
    # The seeded replay setup can finish on either side of the first
    # dispatch boundary. Reserve that window for setup in both arms.
    setup.schedule(max(64, loop) if replay else loop)
    return setup


def stage_carriers(scen, commands, loop, step):
    """Isolate one fleet during refill, or start mirrors at native stock."""
    if (step != 4 or scen.fights or scen.p2_breach or scen.use_main_base
            or scen.use_p2_main_base or scen.p1_starter_buildings
            or scen.p1_loaded_transports or scen.p2_loaded_transports
            or scen.p1_natural_units or scen.p2_natural_units):
        return None
    ships = [c.create_unit for c in commands
             if c.HasField("create_unit") and c.create_unit.unit_type == UNIT_IDS["carrier"]]
    owners = {c.owner for c in ships}
    if not owners:
        return None
    if len(owners) == 2:
        # Neither fleet can safely reload in range of the other. Spawn
        # both together and leave Interceptor production to the players.
        return stage_combat(commands, loop)
    deferred = [c for c in commands
                if c.HasField("create_unit") and c.create_unit.unit_type != UNIT_IDS["carrier"]]
    if not deferred:
        return None
    commands[:] = [c for c in commands
                   if not c.HasField("create_unit") or c.create_unit.unit_type == UNIT_IDS["carrier"]]
    return CombatSetup(owners.pop(), sum(c.quantity for c in ships), loop, deferred)


def stage_carrier_opening(scen, commands, loop, step):
    if scen.fights:
        # Refilling in one front leaves the other fronts active before
        # release. Spawn every front together on native Interceptors.
        return stage_combat(commands, loop) if step == 4 else None
    return stage_carriers(scen, commands, loop, step)


def opening_roster_shortfall(entries, observed):
    expected = Counter()
    for name, count, *_ in entries:
        expected[CANONICAL_UNIT_NAMES[UNIT_IDS[name]]] += count
    return dict(expected - Counter(units_type_counts(observed)))


def opening_roster(units):
    """Compare owner observations before the first attack, ignoring game-local tags."""
    return sorted([
        int(u.unit_type), u.pos.x, u.pos.y, u.health, u.shield, u.energy,
        u.weapon_cooldown, sorted(p.unit_type for p in u.passengers),
    ] for u in units)


def opening_condition(units):
    return {
        "hp_missing": round(sum(max(0.0, u.health_max + u.shield_max - u.health - u.shield)
                                for u in units), 2),
        "cooling": sum(u.weapon_cooldown > 0 for u in units),
        "interceptor_orders": sum(o.ability_id == 1042 for u in units for o in u.orders),
    }


def duel_playable(state):
    return state["phase"] == "fighting" and state["p1_start_cnt"] > 0


BROODLING_ID = 289


def hide_setup_contacts(state, observation):
    """Keep setup targets and debug kills out of each bot's combat history."""
    playable = duel_playable(state)
    raw = observation.raw_data
    if state["phase"] == "clearing":
        # SC2 briefly spawns these when debug cleanup kills Zerg structures.
        # Own units are visible even to clients consuming every setup frame.
        broodlings = [u.tag for u in raw.units if u.unit_type == BROODLING_ID]
        if broodlings:
            state.setdefault("setup_broodling_tags", set()).update(broodlings)
    hidden = state.get("setup_broodling_tags", ())
    if playable and not hidden:
        return
    if not playable:
        # Debug cleanup removes workers, tech and the previous drill's survivors.
        # Forwarding those tags can trigger a retreat before the first real loss.
        del raw.event.dead_units[:]
    else:
        # Tags can persist as fog snapshots or arrive in a delayed death event.
        for i in reversed(range(len(raw.event.dead_units))):
            if raw.event.dead_units[i] in hidden:
                del raw.event.dead_units[i]
    for i in reversed(range(len(raw.units))):
        unit = raw.units[i]
        if unit.tag in hidden or (not playable and unit.alliance == 4):
            del raw.units[i]
        elif hidden:
            for j in reversed(range(len(unit.orders))):
                if unit.orders[j].target_unit_tag in hidden:
                    del unit.orders[j]


def set_squad_playable(marker: Path, state: dict[str, Any]) -> None:
    """Publish this observation's action gate before sending it to this bot.

    The trace must wait for the proxy to release the roster, even if no order is
    sent. Each bot has a private marker and observes it before its next step.
    """
    playable = duel_playable(state)
    if playable != marker.exists():
        if playable:
            marker.touch()
        else:
            marker.unlink()


def attach_squad_events(rounds: list[dict[str, Any]], side: str, path: Path) -> None:
    """Route one duel bot's log by opening frame. Keep unfinished observations."""
    key = f"{side}_squad_events"
    # A process can span several drills. Only a close from the same drill
    # can label an open, even when the bot emits it during the next fight.
    windows: dict[int, tuple[dict[str, Any], int, int]] = {}
    injected_hp: set[int] = set()

    def reject_nonfinite(token: str) -> None:
        raise ValueError(token)

    for row in rounds:
        row[key] = []
    with path.open("rb") as log:
        for line in log:
            _, marker, payload = line.partition(b"[SCBOT_SQUAD] ")
            if not marker:
                continue
            try:
                event = json.loads(payload, parse_constant=reject_nonfinite)
            except (ValueError, RecursionError):
                # A bot can exit partway through its last log line.
                continue
            if not isinstance(event, dict):
                continue
            frame, ident = event.get("frame"), event.get("id")
            if type(frame) is not int or type(ident) is not int:
                continue
            kind = event.get("event")
            if kind == "open":
                matches = [r for r in rounds if r["start_loop"] <= frame <= r["end_loop"]]
                # The last observation can close a window. It cannot start
                # one because the proxy no longer forwards actions then.
                if len(matches) != 1 or frame == matches[0]["end_loop"]:
                    continue
                owner = matches[0]
                if ident in windows and windows[ident][0] is not owner:
                    continue
                windows[ident] = (owner, frame, owner["end_loop"])
                if frame == owner["start_loop"]:
                    # The first playable observation predates debug writes.
                    # Preserve its actual commands, but a life override must
                    # never become measured combat damage on either side.
                    changed = set(owner.get("p1_hp_override_tags", []))
                    roster = event.get("ally" if side == "p1" else "enemy", [])
                    if changed and any(u.get("tag") in changed for u in roster):
                        event["health_override"] = True
                        injected_hp.add(ident)
                    if "energy_override" in owner.get("fight_snapshots", {}).get("flags", []):
                        event["energy_override"] = True
            elif kind in ("decision", "close") and ident in windows:
                owner, opened, until = windows[ident]
                if not opened <= frame <= owner["end_loop"]:
                    continue
                if kind == "close":
                    windows[ident] = (owner, opened, frame)
                    if ident in injected_hp:
                        continue
                elif frame > until or frame == owner["end_loop"]:
                    continue
            else:
                continue
            # Preserve duplicate events within a drill for the outcome validator.
            owner[key].append(event)


class DuelInputs:
    """Save the exact player-one responses after the duel proxy filters them."""

    def __init__(self, replay):
        replay = Path(replay)
        self.temp = tempfile.TemporaryDirectory(prefix=replay.stem + ".partial-", dir=replay.parent)
        self.root = Path(self.temp.name)
        self.frames = self.root / "frames"
        self.frames.mkdir()
        self.ticks = []
        self.sent = {}
        self.p2_sent = {}
        self.data_requests = 0
        self.exchanges = []

    def receipt(self, actions, results):
        for i, action in enumerate(actions):
            if not action.action_raw.HasField("unit_command"):
                continue
            cmd = action.action_raw.unit_command
            point = cmd.target_world_space_pos
            self.sent.setdefault(self.ticks[-1], []).append(dict(
                ability=cmd.ability_id, units=sorted(cmd.unit_tags), queued=cmd.queue_command,
                target=cmd.target_unit_tag, x=point.x, y=point.y,
                result=results[i] if i < len(results) else None,
            ))

    def receipt_p2(self, tick, actions, results):
        for i, action in enumerate(actions):
            if not action.action_raw.HasField("unit_command"):
                continue
            cmd = action.action_raw.unit_command
            point = cmd.target_world_space_pos
            self.p2_sent.setdefault(int(tick), []).append(dict(
                ability=cmd.ability_id, units=sorted(cmd.unit_tags), queued=cmd.queue_command,
                target=cmd.target_unit_tag, x=point.x, y=point.y,
                result=results[i] if i < len(results) else None,
            ))

    def exchange(self, request, payload, filename=None):
        # Keep the exact pre-proxy request. Store large responses only once.
        self.exchanges.append({
            "tick": self.ticks[-1] if self.ticks else None,
            "request": base64.b64encode(request).decode("ascii"),
            "file": filename,
            "response": None if filename else base64.b64encode(payload).decode("ascii"),
            "sha256": hashlib.sha256(payload).hexdigest(),
        })

    def record(self, response, payload):
        if response.HasField("observation"):
            tick = response.observation.observation.game_loop
            if self.ticks and tick <= self.ticks[-1]:
                raise ValueError("duplicate or reversed player observation")
            self.ticks.append(tick)
            name = str(tick)
        elif response.HasField("game_info"):
            name = "info"
        elif response.HasField("data"):
            # Matchplay requests upgrades separately after loading weapons.
            # Keep the first unit catalog at the path used by replay readers.
            self.data_requests += 1
            catalog = response.data.units and not (self.frames / "data.pb").exists()
            name = "data" if catalog else f"data-{self.data_requests}"
        else:
            return
        (self.frames / (name + ".pb")).write_bytes(payload)
        return name + ".pb"

    def finish(self, replay_bytes, race, scenario, macro):
        if scenario["start_loop"] not in self.ticks or not all(
            (self.frames / f"{name}.pb").is_file() for name in ("data", "info")
        ):
            raise ValueError("incomplete duel observation capture")
        sha = hashlib.sha256(replay_bytes).hexdigest()
        game = dict(mid=sha + "-1", sha=sha, name=scenario["id"], side=1, race=race,
                    start=scenario["start_loop"], wire_ticks=self.ticks,
                    source="duel-proxy", allow_macro=macro)
        (self.frames / "sent.json").write_text(json.dumps(self.sent))
        if self.p2_sent:
            (self.frames / "p2_sent.json").write_text(json.dumps(self.p2_sent))
        if self.exchanges:
            (self.frames / "exchanges.json").write_text(json.dumps(self.exchanges))
        self.frames.rename(self.root / game["mid"])
        (self.root / "contacts.json").write_text(json.dumps({"games": [game]}))
        dest = self.root.with_name(self.root.name.replace(".partial-", ".inputs-", 1))
        self.root.rename(dest)
        self.temp.cleanup()
        return dest.name


@dataclass
class OrderEvidence:
    """Keep one wire example per ability and result in the current round."""

    observation: Any = None
    samples: dict = field(default_factory=dict)
    unconfirmed: Counter = field(default_factory=Counter)
    unit_targets: Counter = field(default_factory=Counter)
    blinks: list = field(default_factory=list)
    last_blink: dict = field(default_factory=dict)
    pending_blinks: dict = field(default_factory=dict)

    weapons: dict = field(default_factory=dict)
    last_weapons: dict = field(default_factory=dict)
    last_weapon_loop: int = -1
    cloak_start: int = -1
    cloak_tags: dict = field(default_factory=dict)
    cloak_setup: dict | None = None
    detector_orders: Counter = field(default_factory=Counter)

    ability_windows: list = field(default_factory=list)
    command_log: list = field(default_factory=list)
    target_views: list = field(default_factory=list)
    opening_orders: list = field(default_factory=list)

    def record_opening(self, cmd, kind, units):
        # Compare actual selections across runs. SC2 can reorder tags in
        # a mixed selection and can assign different tags after a restart.
        def observed(tag):
            unit = units.get(tag)
            if unit is None:
                return None
            pos = getattr(unit, "pos", None)
            return [unit.unit_type, round(pos.x, 3) if pos else None,
                    round(pos.y, 3) if pos else None]

        members = [observed(tag) for tag in cmd.unit_tags]
        target = None
        if kind == "target_unit_tag":
            target = observed(cmd.target_unit_tag)
        elif kind == "target_world_space_pos":
            pos = cmd.target_world_space_pos
            target = [round(pos.x, 3), round(pos.y, 3)]
        self.opening_orders.append({
            "loop": self.observation.game_loop,
            "ability": cmd.ability_id,
            "queued": bool(cmd.queue_command),
            "members": sorted((m for m in members if m is not None),
                              key=lambda m: tuple(-1 if v is None else v for v in m)),
            "missing_members": members.count(None),
            "target": kind,
            "destination": target,
        })

    @staticmethod
    def tile_visibility(raw, pos):
        """Read the target center in the ordering player's current map."""
        grid = getattr(getattr(raw, "map_state", None), "visibility", None)
        if grid is None or grid.bits_per_pixel != 8:
            return None
        width, height = grid.size.x, grid.size.y
        x, y = math.floor(pos.x), math.floor(pos.y)
        if not (0 <= x < width and 0 <= y < height):
            return None
        pixels = grid.data
        if len(pixels) != width * height:
            return None
        return pixels[y * width + x]

    async def sample_choices(self, obs, rpc, ws, protocol, *, recast=False):
        """Read the local game's ability list before the bot gets this observation.

        A ready actor still needs a legal target and a reason to cast. Missing
        query rows stay unknown. Group identical ability sets to limit report size.
        """
        tick = obs.game_loop
        # A single missed step at recharge can suppress the whole next cast.
        interval = 1 if recast else 16
        if self.ability_windows and tick - self.ability_windows[-1]["loop"] < interval:
            return
        actors = {u.tag: u for u in obs.raw_data.units if u.alliance == 1}
        if not actors:
            return
        req = protocol.Request()
        for tag in actors:
            req.query.abilities.add(unit_tag=tag)
        response = await rpc(ws, req)
        available = {r.unit_tag: tuple(sorted(a.ability_id for a in r.abilities))
                     for r in response.query.abilities if r.unit_tag in actors}
        groups = {}
        for tag, u in actors.items():
            group = groups.setdefault((u.unit_type, available.get(tag)), [])
            group.append([tag, round(u.pos.x, 2), round(u.pos.y, 2),
                          round(u.energy, 1), round(u.weapon_cooldown, 1)])
        self.ability_windows.append({
            "loop": tick,
            "groups": [{"type": kind, "available": ids, "actors": units}
                       for (kind, ids), units in groups.items()],
        })

    def expect_cloak(self, loop, roster, units):
        self.cloak_start = loop
        self.cloak_tags = {u.tag: u.unit_type for u in units if u.alliance == 1 and u.unit_type in (50, 55)}
        expected = Counter()
        for name, n, _, _ in roster:
            if name in ("ghost", "banshee"):
                expected[UNIT_IDS[name]] += n
        self.cloak_setup = dict(expected=sum(expected.values()), observed=None,
                                roster_ok=bool(expected) and Counter(self.cloak_tags.values()) == expected)

    def observe_cloak(self, obs):
        # The setup command is external. Check the original units exactly once
        # on the first later observation, before a later re-cloak could hide a miss.
        if (self.cloak_setup is not None and self.cloak_setup["observed"] is None
                and obs.game_loop > self.cloak_start):
            cloaked = {u.tag for u in obs.raw_data.units
                       if u.alliance == 1 and self.cloak_tags.get(u.tag) == u.unit_type
                       and u.cloak in (1, 2, 4)}
            self.cloak_setup["observed"] = len(cloaked)


    def observe_weapons(self, obs):
        # Compare consecutive observations of the same tag in the same mode.
        # Cooldown increases are evidence of weapon activity, not confirmed hits.
        if obs.game_loop <= self.last_weapon_loop:
            return
        current = {}
        for unit in obs.raw_data.units:
            if unit.alliance != 1 or not _is_positioning_combat_uid(unit.unit_type):
                continue
            key = (unit.tag, unit.unit_type)
            cd = unit.weapon_cooldown
            order = unit.orders[0].ability_id if unit.orders else None
            pos = getattr(unit, "pos", None)
            xy = (pos.x, pos.y) if pos is not None and order == 16 else None
            current[key] = cd, xy
            kind = str(unit.unit_type)
            if kind not in self.weapons:
                self.weapons[kind] = Counter(moving_transitions=0, moving_cooldown_rises=0)
            row = self.weapons[kind]
            row["unit_samples"] += 1
            if key in self.last_weapons:
                row["transitions"] += 1
                previous_cd, previous_xy = self.last_weapons[key]
                # Require a Move order on both observations and actual displacement.
                # A newly issued Move can follow a shot taken while stationary.
                moving = xy is not None and previous_xy is not None and previous_xy != xy
                if moving:
                    row["moving_transitions"] += 1
                if cd > previous_cd:
                    if moving:
                        row["moving_cooldown_rises"] += 1
                    row["cooldown_rises"] += 1
                    row.setdefault("first_rise_loop", obs.game_loop)
            if order == 16 and cd == 0:
                row["move_order_zero_cooldown"] += 1
            elif order == 23:
                row["attack_order_samples"] += 1
        self.last_weapon_loop = obs.game_loop
        self.last_weapons = current

    def observe(self, obs):
        """Measure the next observed movement separately from command acceptance."""
        self.observation = obs
        self.observe_cloak(obs)
        self.observe_weapons(obs)
        if not self.pending_blinks:
            return
        units = {u.tag: u for u in obs.raw_data.units}
        for tag, row in list(self.pending_blinks.items()):
            if obs.game_loop <= row["loop"]:
                continue
            del self.pending_blinks[tag]
            unit = units.get(tag)
            if unit is None or unit.alliance != 1 or unit.unit_type != 74:
                continue
            row["observed_loop"] = obs.game_loop
            row["observed"] = [unit.pos.x, unit.pos.y]
            if "enemy" in row:
                row["observed_gain"] = round(math.dist(row["start"], row["enemy"])
                                              - math.dist(row["observed"], row["enemy"]), 2)

    def record_blink(self, cmd, units, code):
        # Freeze the nearest visible enemy at order time. The enemy's own
        # movement should never count as distance closed by a Stalker.
        enemies = [u for u in units.values() if u.alliance == 4 and u.display_type == 1]
        loop = self.observation.game_loop
        point = cmd.target_world_space_pos
        for tag in cmd.unit_tags:
            caster = units.get(tag)
            if caster is None or caster.alliance != 1 or caster.unit_type != 74:
                continue
            start = [caster.pos.x, caster.pos.y]
            row = dict(tag=tag, loop=loop, start=start, requested=[point.x, point.y], result=code)
            if tag in self.last_blink:
                row["since_accepted"] = loop - self.last_blink[tag]
            if enemies:
                near = min(enemies, key=lambda u: (math.dist(start, (u.pos.x, u.pos.y)), u.tag))
                row.update(enemy_tag=near.tag, enemy_type=near.unit_type, enemy=[near.pos.x, near.pos.y])
                row["requested_gain"] = round(math.dist(start, row["enemy"])
                                               - math.dist(row["requested"], row["enemy"]), 2)
            self.blinks.append(row)
            if code == 1:
                self.last_blink[tag] = loop
                self.pending_blinks[tag] = row

    def record(self, state, actions, results):
        # Results include camera and UI slots. Without a one-to-one mapping
        # we cannot safely attribute any code in a partial response.
        aligned = len(actions) == len(results)
        probes = {}
        units = None
        for i, action in enumerate(actions):
            if not action.HasField("action_raw") or not action.action_raw.HasField("unit_command"):
                continue
            cmd = action.action_raw.unit_command
            ability = str(cmd.ability_id)
            count = max(1, len(cmd.unit_tags))
            code = int(results[i]) if aligned else None
            if code is None:
                self.unconfirmed[ability] += count
            else:
                counts = state["ability_accepted" if code == 1 else "ability_rejected"]
                counts[ability] = counts.get(ability, 0) + count
                if code != 1:
                    state["ability_reject_codes"].setdefault(ability, code)

            wall = (state.get("nc") or {}).get("wall_control")
            if code == 1 and wall is not None and self.observation is not None:
                if units is None:
                    units = {u.tag: u for u in self.observation.raw_data.units}
                wall.accepted(cmd, units)

            if code == 1 and state.get("concurrent") and self.observation is not None:
                state["concurrent"].command(cmd, self.observation.game_loop, state.get("shroud_id", 4111))
            key = (ability, code)
            kind = cmd.WhichOneof("target")
            if code == 1 and self.observation is not None and len(self.opening_orders) < 32:
                if units is None:
                    units = {u.tag: u for u in self.observation.raw_data.units}
                self.record_opening(cmd, kind, units)
            if self.ability_windows and self.observation is not None:
                target = None
                if kind == "target_unit_tag":
                    target = cmd.target_unit_tag
                elif kind == "target_world_space_pos":
                    pos = cmd.target_world_space_pos
                    target = [round(pos.x, 2), round(pos.y, 2)]
                self.command_log.append([self.observation.game_loop, cmd.ability_id, code,
                                         list(cmd.unit_tags), target, bool(cmd.queue_command)])
            blink = cmd.ability_id in (1442, 3687) and kind == "target_world_space_pos"
            if key in self.samples and kind != "target_unit_tag" and not blink:
                continue
            obs = self.observation
            if units is None:
                units = {u.tag: u for u in obs.raw_data.units} if obs is not None else {}
            if blink and obs is not None:
                self.record_blink(cmd, units, code)
                if key in self.samples:
                    continue
            if kind == "target_unit_tag":
                # Count every ordered unit, even after the first diagnostic sample.
                # A missing target or partial response must stay unattributed.
                target = units.get(cmd.target_unit_tag)
                target_type = target.unit_type if target is not None else None
                if self.ability_windows and target is not None:
                    self.target_views.append({
                        "command": len(self.command_log) - 1,
                        "type": target_type, "alliance": target.alliance,
                        "display": target.display_type,
                        "tile": self.tile_visibility(obs.raw_data, target.pos),
                        "on_screen": getattr(target, "is_on_screen", None),
                        "point": [round(target.pos.x, 2), round(target.pos.y, 2)],
                    })
                self.unit_targets[cmd.ability_id, target_type, code] += count
                if (code == 1 and cmd.ability_id in (23, 3674) and target_type in DETECTOR_IDS
                        and target.alliance == 4 and target.display_type == 1):
                    for uid in cmd.unit_tags:
                        shooter = units.get(uid)
                        if shooter is not None and shooter.alliance == 1:
                            self.detector_orders[str(shooter.unit_type)] += 1
                if key in self.samples:
                    continue
            tag = cmd.unit_tags[0] if cmd.unit_tags else None
            caster = units.get(tag)
            sample = {
                "loop": obs.game_loop if obs is not None else None,
                "ability": cmd.ability_id, "result": code,
                "first_tag": tag, "tag_count": len(cmd.unit_tags), "target": kind,
                "queued": cmd.queue_command,
            }
            self.samples[key] = sample
            if code is None:
                sample.update(action_count=len(actions), result_count=len(results))
            if caster is not None:
                sample.update(caster_type=caster.unit_type, energy=round(caster.energy, 2),
                              upgrades=list(obs.raw_data.player.upgrade_ids))
                if code == 2 and caster.alliance == 1:  # ActionResult.NotSupported
                    probes.setdefault(tag, []).append(sample)
            if kind == "target_unit_tag":
                sample["target_tag"] = cmd.target_unit_tag
                if target is not None:
                    sample.update(target_type=target.unit_type, display=target.display_type,
                                  alliance=target.alliance)
                    if caster is not None:
                        sample["center_distance"] = round(math.hypot(
                            caster.pos.x - target.pos.x, caster.pos.y - target.pos.y), 2)
            elif kind == "target_world_space_pos":
                pos = cmd.target_world_space_pos
                sample["point"] = [round(pos.x, 2), round(pos.y, 2)]
        return probes

    async def observe_results(self, state, actions, results, rpc, ws, protocol):
        probes = self.record(state, actions, results)
        if not probes:
            return
        # Read-only arena diagnostics after the response, before the next step.
        # The bot receives only the original action response.
        query = protocol.Request()
        for tag in probes:
            query.query.abilities.add(unit_tag=tag)
        response = await rpc(ws, query)
        for row in response.query.abilities:
            for sample in probes.get(row.unit_tag, ()):
                sample["available_after"] = sorted(a.ability_id for a in row.abilities)

    def report(self):
        targets = [
            {"ability": ability, "target_type": unit_type, "result": result, "count": n}
            for (ability, unit_type, result), n in self.unit_targets.items()
        ]
        return {"p1_order_samples": list(self.samples.values()),
                "p1_opening_orders": self.opening_orders,
                **({"p1_ability_windows": self.ability_windows, "p1_command_log": self.command_log,
                    "p1_target_views": self.target_views}
                   if self.ability_windows else {}),
                "p1_unit_targets": targets,
                **({"cloak_setup": self.cloak_setup,
                    "detector_attack_orders": dict(self.detector_orders)} if self.cloak_setup is not None else {}),
                **({"p1_weapon_activity": {kind: dict(counts) for kind, counts in self.weapons.items()}}
                   if self.weapons else {}),
                **({"p1_blinks": self.blinks} if self.blinks else {}),
                "p1_ability_unconfirmed": dict(self.unconfirmed)}


def research_catalog(data: Any) -> dict[str, tuple[int, int]]:
    """Index live upgrades by name. An ability starts research, an upgrade confirms completion."""
    return {u.name: (u.upgrade_id, u.ability_id) for u in data.upgrades if u.name and u.upgrade_id}


def shroud_ability(abilities):
    """Use the live point spell. Some catalogs assign 4111 to Battery Recharge."""
    separators = str.maketrans("", "", "- _")
    for ability in abilities:
        name = (ability.friendly_name or ability.link_name).lower().translate(separators)
        if (ability.ability_id > 0 and ability.available and ability.target == 2
                and name.removeprefix("effect") in ("amorphousarmorcloud", "microbialshroud")):
            return ability.ability_id
    return None


# Shared canonical ability-alias table used by both drill builder and spell verification (D4).
ABILITY_ALIAS_GROUPS: dict[int, tuple[int, ...]] = {
    1442: (1442, 3687),          # Blink (Stalker / generic)
    3675: (3675, 380, 253),      # Stimpack (generic / Marine / Marauder)
    1664: (1664, 288),           # Transfuse (Base75689 / legacy alias)
    316: (316, 3685),            # Repair (SCV / generic)
    3666: (3666, 295, 298, 1183),  # Gather / MineralWalk (generic / SCV / Probe / Drone)
    2544: (2544,),               # Psionic Transfer (Adept Shade)
    2588: (2588,),               # KD8 Charge (Reaper)
    74: (74,),                   # Fungal Growth (Infestor)
    2714: (2714,),               # Steady Targeting / Snipe (Ghost)
    1628: (1628,),               # EMP Round (Ghost)
    1036: (1036,),               # Psionic Storm (High Templar)
    1526: (1526,),               # Force Field (Sentry)
    76: (76,),                   # Guardian Shield (Sentry)
    173: (173,),                 # Graviton Beam (Phoenix)
    2338: (2338,),               # Corrosive Bile (Ravager)
    2346: (2346,),               # Purification Nova (Disruptor)
    2146: (2146,),               # Revelation (Oracle)
    249: (249,),                 # Neural Parasite (Infestor)
}
CANONICAL_ABILITY_ID: dict[int, int] = {
    alias: canon
    for canon, aliases in ABILITY_ALIAS_GROUPS.items()
    for alias in aliases
}


def canonical_ability_id(ability_id: int) -> int:
    """Return the canonical SC2 ability ID for any known alias."""
    ab = int(ability_id)
    return CANONICAL_ABILITY_ID.get(ab, ab)


def expand_ability_aliases(exp_ab_ids: list[int]) -> list[int]:
    """Expand expected ability IDs to include all known wire aliases without duplicates."""
    out: list[int] = []
    seen: set[int] = set()
    for raw in exp_ab_ids:
        ab = int(raw)
        canon = canonical_ability_id(ab)
        group = ABILITY_ALIAS_GROUPS.get(canon, (ab,))
        for aid in group:
            if aid not in seen:
                seen.add(aid)
                out.append(aid)
        if ab not in seen:
            seen.add(ab)
            out.append(ab)
    return out


def wire_abilities(expected, shroud_id):
    """Keep scenario IDs stable, but verify receipts using the game's numbers."""
    return [shroud_id if ab == 4111 else ab for ab in expected if ab != 4111 or shroud_id]


def matrix_setup(requested, expected, catalog, applied):
    """Check the observed prerequisites of drills that explicitly request Matrix research."""
    if "InterferenceMatrix" not in requested or 3747 not in expected:
        return None
    uid, command = catalog.get("InterferenceMatrix", (None, None))
    return {"upgrade_id": uid, "research_ability": command,
            "status": "unknown" if uid is None else "complete" if uid in applied else "missing"}


def evaluate_spell_verification(
    exp_ab_ids: list[int],
    min_expected_casts: int,
    ability_accepted: dict[str, int],
    requires_5014: bool = False,
    engine_is_5014: bool = False,
    unconfirmed: dict[str, int] | None = None,
    matrix: dict[str, Any] | None = None,
) -> tuple[bool | None, bool]:
    """Return `(spell_verified, spell_patch_gated)` cleanly handling aliases and 5.0.14-only spells."""
    if not exp_ab_ids:
        return None, False
    if matrix is not None:
        if matrix["status"] != "complete":
            return None, False
        # A missile or turret cannot verify a disable on a mechanical target.
        exp_ab_ids = [3747]
    matched_ids = expand_ability_aliases([int(ab) for ab in exp_ab_ids])
    acc_total = sum(int((ability_accepted or {}).get(str(ab), 0)) for ab in matched_ids)
    passed = acc_total >= max(1, int(min_expected_casts or 1))
    if passed:
        return True, False
    if requires_5014 and not engine_is_5014 and any(int(ab) in PATCH_5014_ONLY_ABILITIES for ab in matched_ids):
        return None, True
    possible = sum((unconfirmed or {}).get(str(ab), 0) for ab in matched_ids)
    if acc_total + possible >= max(1, int(min_expected_casts or 1)):
        return None, False
    return False, False


BOT_MAP: dict[str, tuple[str, str]] = {
    "Protoss": ("Mothman-P", "/mothman-repo/bots/Mothman-P.rkt"),
    "Terran": ("Mothman-T", "/mothman-repo/bots/Mothman-T.rkt"),
    "Zerg": ("Mothman-Z", "/mothman-repo/bots/Mothman-Z.rkt"),
}


BOT_LAUNCHERS = {"cpplinux": [], "python": ["python3"], "nodejs": ["node"], "dotnetcore": ["dotnet"]}
RACE_CODES = {"Protoss": "P", "Terran": "T", "Zerg": "Z"}


def block_production(actions):
    """Remove macro commands from a no-macro duel, retaining response slots."""
    blocked = [i for i, a in enumerate(actions)
               if a.action_raw.unit_command.ability_id in MACRO_ALL_ABILITY_IDS]
    for i in reversed(blocked):
        del actions[i]
    return blocked


def control_orders(actions, mode, state):
    """Ablate unit commands in a single seeded drill. Leave camera and UI actions alone."""
    blocked = []
    for index, action in enumerate(actions):
        if not action.HasField("action_raw") or not action.action_raw.HasField("unit_command"):
            continue
        ability = action.action_raw.unit_command.ability_id
        if mode == "passive" or (state.get("attack_requested") and ability == 16):
            blocked.append(index)
        if ability in (23, 3674):
            state["attack_requested"] = True
    for index in reversed(blocked):
        del actions[index]
    state["suppressed"] = state.get("suppressed", 0) + len(blocked)
    return blocked


def live_rival(arena, race, seed, scenario):
    """Both arms must draw the same race-compatible package without using outcomes."""
    pool = json.loads((arena / "bots" / "roster.json").read_text())
    names = sorted(b["name"] for b in pool if b["race"] in ("R", RACE_CODES[race]))
    # Optional local qualification from two-sided replay evidence. Never substitute
    # a scripted controller if a configured pool becomes empty.
    path = arena / "live-rivals.json"
    if path.is_file():
        evidence = json.loads(path.read_text())
        allowed = evidence["by_scenario"].get(scenario, evidence["by_race"][race])
        names = [name for name in names if name in allowed]
    if not names or len(set(names)) != len(names):
        raise ValueError(f"Missing or ambiguous live opponent pool for {race}")
    token = hashlib.sha256(f"{seed}/{scenario}/{race}".encode()).digest()
    return names[int.from_bytes(token[:8], "big") % len(names)]


def rival_digest(arena, name):
    """Pin the launcher, configuration, model files and all bundled code."""
    folder = arena / "bots" / name
    roster = json.loads((folder.parent / "roster.json").read_text())
    [config] = [b for b in roster if b["name"] == name]
    digest = hashlib.sha256(json.dumps(config, sort_keys=True).encode())
    for path in sorted(folder.rglob("*")):
        if path.is_symlink():
            raise ValueError("Live packages must be self-contained")
        if path.is_file():
            digest.update(str(path.relative_to(folder)).encode() + b"\0")
            with path.open("rb") as f:
                digest.update(hashlib.file_digest(f, "sha256").digest())
    return digest.hexdigest()


def challenger_mount(arena, name, race, second=False):
    bots = arena / "bots"
    roster = json.loads((bots / "roster.json").read_text())
    [bot] = [row for row in roster if row["name"] == name]
    directory = (bots / name).resolve()
    entry = bot["entrypoint"]
    if (directory.parent != bots or not name or Path(name).name != name
            or Path(entry).name != entry or not (directory / entry).is_file()
            or (directory / entry).is_symlink() or bot["type"] not in BOT_LAUNCHERS):
        raise ValueError("Invalid ladder bot package")
    if bot["race"] not in (RACE_CODES[race], "R"):
        raise ValueError(f"{name} cannot play {race}")
    suffix = "2" if second else ""
    mounts = ["-v", f"{directory}:/challenger{suffix}:ro", "-e",
              f"DRILL_CHALLENGER{suffix}=" + json.dumps([name, bot["type"], entry])]
    if bot.get("continuous_clock"):
        mounts.extend(["-e", f"DRILL_CONTINUOUS_CLOCK{suffix}=1"])
    return mounts


def duel_lobby_names(first, second):
    """Keep SC2 participant names distinct from colliding package labels."""
    if first.casefold() == second.casefold():
        return f"{first}-P1", f"{second}-P2"
    return first, second


def challenger_command(config, directory, proxy, opponent, second=False, combat_policy: str = ""):
    import shutil
    name, kind, entry = json.loads(config)
    # Give the ladder package its own disposable writable working directory.
    shutil.copytree("/challenger2" if second else "/challenger", directory, symlinks=True, dirs_exist_ok=True)
    if kind == "cpplinux":
        (directory / entry).chmod(0o755)
    cmd = [*BOT_LAUNCHERS[kind], "./" + entry, "--GamePort", str(proxy),
           "--LadderServer", "127.0.0.1", "--StartPort", "8190" if second else "8090", "--OpponentId", opponent]
    if kind == "cpplinux" and combat_policy in PRO_POLICY_CHOICES:
        cmd.extend(["--combat-policy", combat_policy])
    return cmd


def build_mothman_bot_cmd(
    bot_name: str,
    proxy_port: int,
    start_port: int,
    opponent_id: str,
    allow_macro: bool = False,
) -> list[str]:
    """Build exact Racket CLI invocation for Mothman inside a Tactics Arena container."""
    cmd = [
        "/usr/local/bin/racket", "-U", "-X", "/usr/share/racket/collects",
        "-G", "/etc/racket-portable",
        "/mothman-repo/sim/racket-sc2-ladder-main.rkt",
        "--BotName", bot_name,
        "--GamePort", str(proxy_port),
        "--LadderServer", "127.0.0.1",
        "--StartPort", str(start_port),
        "--OpponentId", opponent_id,
    ]
    if not allow_macro:
        cmd.append("--no-macro")
    return cmd


def strip_hidden_enemy_townhall_from_obs(
    obs_msg: Any,
    enemy_orig_th_tag: int | None,
    keep_enemy_th: bool,
    enemy_orig_th_pos: tuple[float, float] | None = None,
) -> int:
    """Strip the opponent's distant anchor TownHall (live or fog snapshot) from raw_data.units.

    Prevents Mothman from ever seeing or marching across the map toward the harness's anchor TownHall
    kept alive only to stop SC2 instant victory. Returns the number of units removed.
    """
    if keep_enemy_th or (enemy_orig_th_tag is None and enemy_orig_th_pos is None):
        return 0
    raw = getattr(obs_msg, "raw_data", None)
    units = getattr(raw, "units", None)
    if units is None:
        return 0
    rm_idxs: list[int] = []
    for idx, u in enumerate(units):
        if int(getattr(u, "alliance", 0)) != 4:
            continue
        tag_match = (
            enemy_orig_th_tag is not None
            and int(getattr(u, "tag", -1)) == int(enemy_orig_th_tag)
        )
        snap_match = False
        if not tag_match and enemy_orig_th_pos is not None and int(getattr(u, "unit_type", 0)) in TOWNHALL_IDS:
            pos = getattr(u, "pos", None)
            if pos is not None:
                dx = float(getattr(pos, "x", 0.0)) - float(enemy_orig_th_pos[0])
                dy = float(getattr(pos, "y", 0.0)) - float(enemy_orig_th_pos[1])
                if (dx * dx + dy * dy) <= 9.0:
                    snap_match = True
        if tag_match or snap_match:
            rm_idxs.append(idx)
    for idx in reversed(rm_idxs):
        del units[idx]
    return len(rm_idxs)


def protect_anchor_townhalls(scen: Any) -> bool:
    """Return True when hidden corner anchor TownHalls should stay indestructible.

    Applies to open/non-base combat and non-combat drills with no main-base, economy, or
    breach objective, preventing stray units from ending a fight via SC2 base-race victory/defeat.
    """
    return (
        getattr(scen, "scoring_mode", "combat") in ("combat", "non-combat")
        and not getattr(scen, "use_main_base", False)
        and not getattr(scen, "use_p2_main_base", False)
        and not getattr(scen, "allow_macro", False)
        and not getattr(scen, "home_workers", False)
        and not getattr(scen, "p1_starter_buildings", False)
        and not getattr(scen, "breach_anchor", False)
    )


def anchor_townhall_heal_commands(
    scen: Any,
    units: list[Any],
    anchor_tag: int | None,
    debug_pb2_mod: Any,
) -> list[Any]:
    """Emit Debug commands to heal a hidden anchor TownHall and purge stray anchor Larvae."""
    if anchor_tag is None or not protect_anchor_townhalls(scen):
        return []
    cmds: list[Any] = []
    target_tag = int(anchor_tag)
    larva_tags: list[int] = []
    for u in units:
        utag = int(getattr(u, "tag", -1))
        if int(getattr(u, "unit_type", 0)) == 151 and int(getattr(u, "alliance", 1)) == 1 and utag > 0:
            larva_tags.append(utag)
            continue
        if utag != target_tag:
            continue
        h_max = float(getattr(u, "health_max", 0.0))
        h_cur = float(getattr(u, "health", h_max))
        if h_max > 0.0 and h_cur < h_max - 1.0:
            cmds.append(
                debug_pb2_mod.DebugCommand(
                    unit_value=debug_pb2_mod.DebugSetUnitValue(
                        unit_value=debug_pb2_mod.DebugSetUnitValue.Life,
                        value=h_max,
                        unit_tag=target_tag,
                    )
                )
            )
        s_max = float(getattr(u, "shield_max", 0.0))
        s_cur = float(getattr(u, "shield", s_max))
        if s_max > 0.0 and s_cur < s_max - 1.0:
            cmds.append(
                debug_pb2_mod.DebugCommand(
                    unit_value=debug_pb2_mod.DebugSetUnitValue(
                        unit_value=debug_pb2_mod.DebugSetUnitValue.Shields,
                        value=s_max,
                        unit_tag=target_tag,
                    )
                )
            )
    if larva_tags and hasattr(debug_pb2_mod, "DebugKillUnit"):
        cmds.append(
            debug_pb2_mod.DebugCommand(
                kill_unit=debug_pb2_mod.DebugKillUnit(tag=larva_tags)
            )
        )
    return cmds

TOWNHALL_IDS = {18, 59, 86, 100, 101, 130, 132}
STRUCTURE_IDS = {
    31, 130, 132, 18, 23, 24, 19, 47, 21, 27, 28, 29, 25, 26,
    59, 66, 60, 1910, 62, 133, 72, 69, 67, 71,
    86, 100, 101, 92, 90, 99, 98, 142, 95,
}
STATIC_TRAP_IDS = {732, 137}  # oracle-stasis-trap, creep-tumor-burrowed (pathable spawn, unarmed)
STRUCTURE_FOOTPRINTS: dict[int, int] = {
    130: 5, 132: 5, 18: 5, 59: 5, 86: 5, 100: 5, 101: 5,
    23: 2, 66: 2, 99: 2, 98: 2, 60: 2, 1910: 2, 19: 2, 47: 2, 25: 2, 92: 2, 69: 2,
    24: 3, 21: 3, 27: 3, 28: 3, 29: 3, 26: 3, 62: 3, 133: 3, 72: 3, 67: 3, 71: 3, 90: 3, 142: 3, 95: 3,
}
DETECTOR_IDS = {23, 66, 99, 82, 1911, 56, 129, 1912}  # missile-turret, photon-cannon, spore-crawler, observer/siege, raven, overseer/siege
TRANSPORT_IDS = {54, 81, 893, 142, 95, 24}  # medivac, warp-prism, overlord-transport, nydus-canal, nydus-network, bunker
TRANSPORT_LOAD_ABILITIES: dict[int, int] = {
    54: 394,    # LOAD_MEDIVAC
    81: 911,    # LOAD_WARPPRISM
    893: 1406,  # LOAD_OVERLORD
    142: 2370,  # LOAD_NYDUSWORM
    95: 1437,   # LOAD_NYDUSNETWORK
    24: 407,    # LOAD_BUNKER
}
WORKER_IDS = {45, 84, 104, 116}
COMBAT_IDS = set(UNIT_VALUES) - WORKER_IDS
AIR_UNIT_IDS = {
    54, 35, 55, 56, 689, 734, 57,                  # Terran air
    36, 43, 44, 46, 134,                           # Terran flying structures
    78, 495, 80, 79, 496, 10, 82, 1911, 81, 136,   # Protoss air
    108, 112, 499, 114, 129, 1912, 106, 893, 693,  # Zerg air (incl. locust-flying)
}
FLYING_STRUCTURE_IDS = {36, 43, 44, 46, 134}
REPAIR_ABILITY_IDS = {316, 3685}
MINERAL_IDS = {146, 147, 341, 483, 665, 666, 796, 797, 884, 885, 886, 887, 1996, 1997, 1998}
COLLAPSIBLE_TOWER_IDS = {
    480, 482, 588, 589, 590, 591, 594, 595, 596, 597, 598, 599,
    600, 601, 602, 609, 610, 663, 664, 882, 2003, 2004,
}
COLLAPSIBLE_DEBRIS_IDS = {485, 490, 517, 518, 747, 1999, 2000}
DESTRUCTIBLE_ROCK_IDS = {
    367, 369, 370, 372, 373, 375, 376, 472, 473, 474,
    624, 625, 626, 627, 628, 629, 630, 631, 638, 639, 640, 641,
    642, 643, 644, 645, 646, 647, 648, 649, 650, 651, 652, 653, 658, 836,
}
FLAT_UNBUILDABLE_ROCK_IDS = {473, 474}
STASIS_BUFF_IDS = frozenset({72, 129})  # Stasis and OracleStasisTrapTarget
GEYSER_IDS = {342, 343, 344, 345, 608, 880, 881}
RACE_WORKER_IDS: dict[str, int] = {"Terran": 45, "Protoss": 84, "Zerg": 104}
STARTER_BUILDING_SPECS: dict[str, dict[str, Any]] = {
    "spawning-pool": {
        "unit_id": 89, "race": "Zerg", "footprint": 3, "build_ability": 1155,
        "builder_uid": 104, "build_loops": 1030, "on_geyser": False, "needs_pylon": False, "needs_creep": True,
    },
    "supply-depot": {
        "unit_id": 19, "race": "Terran", "footprint": 2, "build_ability": 319,
        "builder_uid": 45, "build_loops": 470, "on_geyser": False, "needs_pylon": False, "needs_creep": False,
    },
    "barracks": {
        "unit_id": 21, "race": "Terran", "footprint": 3, "build_ability": 321,
        "builder_uid": 45, "build_loops": 1030, "on_geyser": False, "needs_pylon": False, "needs_creep": False,
    },
    "pylon": {
        "unit_id": 60, "race": "Protoss", "footprint": 2, "build_ability": 881,
        "builder_uid": 84, "build_loops": 403, "on_geyser": False, "needs_pylon": False, "needs_creep": False,
    },
    "gateway": {
        "unit_id": 62, "race": "Protoss", "footprint": 3, "build_ability": 883,
        "builder_uid": 84, "build_loops": 1030, "on_geyser": False, "needs_pylon": True, "needs_creep": False,
    },
    "assimilator": {
        "unit_id": 61, "race": "Protoss", "footprint": 3, "build_ability": 882,
        "builder_uid": 84, "build_loops": 470, "on_geyser": True, "needs_pylon": False, "needs_creep": False,
    },
    "refinery": {
        "unit_id": 20, "race": "Terran", "footprint": 3, "build_ability": 320,
        "builder_uid": 45, "build_loops": 470, "on_geyser": True, "needs_pylon": False, "needs_creep": False,
    },
    "extractor": {
        "unit_id": 88, "race": "Zerg", "footprint": 3, "build_ability": 1154,
        "builder_uid": 104, "build_loops": 470, "on_geyser": True, "needs_pylon": False, "needs_creep": False,
    },
}
STARTER_BUILDING_UIDS: set[int] = {int(v["unit_id"]) for v in STARTER_BUILDING_SPECS.values()}

# Exact SC2 4.10/5.0.14 weapon/combat capability tables for unarmed/incapable-survivor termination
PURE_UNARMED_IDS = {
    54, 82, 1911, 81, 136, 129, 1912,  # medivac, observer/siege, warp-prism/phasing, overseer/siege
    60, 1910, 24, 732,                 # pylon, shield-battery, bunker (unless loaded), oracle-stasis-trap
    142, 95, 106, 893, 137,            # nydus-canal, nydus-network, overlord, overlord-transport, creep-tumor-burrowed
    132, 18, 19, 47, 21, 27, 28, 29, 25, 26,   # Terran unarmed structures
    36, 43, 44, 46, 134,                   # Terran lifted structures
    59, 62, 133, 72, 69, 67, 71,       # Protoss unarmed structures
    86, 100, 101, 92, 90,              # Zerg unarmed structures
}
# Energy-gated spellcasters with no standard auto-attack: uid -> (min_energy, can_hit_ground, can_hit_air)
ENERGY_CASTER_CAPS: dict[int, tuple[float, bool, bool]] = {
    56: (50.0, True, True),     # raven (Auto-Turret 50e -> G+A)
    111: (75.0, True, True),    # infestor (Fungal Growth 75e -> G+A)
    127: (75.0, True, True),    # infestor-burrowed
    499: (125.0, False, True),  # viper alone (Parasitic Bomb 125e -> Air; Abduct deals 0 dmg alone)
    495: (15.0, True, False),   # oracle (Pulsar Beam -> Ground only)
}
GROUND_ONLY_WEAPON_IDS = {
    51, 33, 32, 53, 484, 49, 55, 45, 130,                                        # Terran G-only (incl. planetary-fortress)
    73, 311, 83, 4, 694, 76, 84,                                                 # Protoss G-only
    105, 119, 9, 115, 110, 118, 109, 131, 114, 502, 503, 494, 493, 489, 98, 104, 116, # Zerg G-only (incl. locust & spine-crawler)
}
AIR_ONLY_WEAPON_IDS = {112, 23, 99}  # corruptor, missile-turret, spore-crawler
BOTH_WEAPON_IDS = {
    31, 48, 50, 52, 691, 498, 500, 692, 57,                  # Terran G+A (incl. thor-ap)
    74, 77, 141, 80, 79, 496, 10, 66,                    # Protoss G+A (incl. mothership, photon-cannon)
    688, 690, 107, 117, 108, 126, 125,                   # Zerg G+A
}
MASSIVE_ARMORED_AIR_IDS = {57, 79, 496, 10, 114, 112}  # battlecruiser, carrier, tempest, mothership, brood-lord, corruptor
MASSIVE_GROUND_IDS = {52, 4, 141, 109, 131}  # thor, colossus, archon, ultralisk (immune to Graviton Beam)


def _uid_attack_caps_basic(uid: int, energy: float, allies: list[Any], is_dummy: bool = False) -> tuple[bool, bool]:
    if uid in PURE_UNARMED_IDS:
        return (False, False)
    if uid in ENERGY_CASTER_CAPS:
        min_e, cg, ca = ENERGY_CASTER_CAPS[uid]
        if energy >= min_e:
            return (cg, ca)
        return (False, False)
    if uid == 75:  # high-templar: PsiBlast hits Ground; PsiStorm (75e) hits Ground+Air
        return (True, energy >= 75.0)
    if uid == 78:  # phoenix: Air weapon; Graviton Beam lifts non-massive Ground if >=2 Phoenixes & >=50e
        can_lift = (
            sum(1 for a in allies if int(a.unit_type) == 78) >= 2
            and energy >= 50.0
        )
        return (can_lift, True)
    if uid in (35, 689):  # viking-fighter, liberator (MicroDummy never morphs)
        return (False, True) if is_dummy else (True, True)
    if uid in (34, 734):  # viking-assault, liberator-ag (MicroDummy never morphs)
        return (True, False) if is_dummy else (True, True)
    if uid in BOTH_WEAPON_IDS:
        return (True, True)
    if uid in GROUND_ONLY_WEAPON_IDS:
        return (True, False)
    if uid in AIR_ONLY_WEAPON_IDS:
        return (False, True)
    return (True, True)


def unit_attack_caps(u: Any, allies: list[Any], is_dummy: bool = False) -> tuple[bool, bool]:
    """Return (can_hit_ground, can_hit_air) for SC2 unit `u` (including any loaded passengers)."""
    uid = int(u.unit_type)
    cg, ca = _uid_attack_caps_basic(uid, float(getattr(u, "energy", 0.0)), allies, is_dummy=is_dummy)
    passengers = getattr(u, "passengers", None) or ()
    if passengers:
        for p in passengers:
            pcg, pca = _uid_attack_caps_basic(int(p.unit_type), float(getattr(p, "energy", 0.0)), allies, is_dummy=is_dummy)
            cg = cg or pcg
            ca = ca or pca
    return (cg, ca)


def units_total_value(units: list[Any]) -> float:
    """Sum resource value of visible units PLUS any passengers inside transports/bunkers/nydus."""
    total = 0.0
    for u in units:
        total += UNIT_VALUES.get(int(u.unit_type), 100.0)
        for p in getattr(u, "passengers", None) or ():
            total += UNIT_VALUES.get(int(p.unit_type), 100.0)
    return total


def units_total_count(units: list[Any]) -> int:
    """Count visible units PLUS any passengers inside transports/bunkers/nydus."""
    total = 0
    for u in units:
        total += 1 + len(getattr(u, "passengers", None) or ())
    return total


class FightSnapshots:
    """Pair observed forces across eight seconds without collecting a full trace."""

    horizon_loops = math.ceil(8 * 22.4)

    def __init__(self, loop, step, expected, *, health_override=False,
                 energy_override=False, cargo=False, unit_facing=False):
        self.unit_facing = unit_facing
        self.initial_loop = loop
        self.step = step
        self.expected = expected
        self.flags = set()
        if health_override:
            self.flags.add("health_override")
        if energy_override:
            self.flags.add("energy_override")
        if cargo:
            self.flags.add("cargo")
        self.wait_for_debug = health_override or energy_override
        self.start = self.end = self.last = None

    def _unit(self, u):
        if getattr(u, "passengers", ()) or getattr(u, "cargo_space_taken", 0):
            # Passengers have no observed world position. Never count loading as death.
            self.flags.add("cargo")
        name = CANONICAL_UNIT_NAMES.get(int(u.unit_type))
        if name is None:
            self.flags.add("unknown_type")
            name = str(u.unit_type)
        return {
            "tag": int(u.tag), "type": name,
            "hp": round(u.health, 3), "hp_max": round(u.health_max, 3),
            "shield": round(u.shield, 3), "shield_max": round(u.shield_max, 3),
            "energy": round(u.energy, 3), "flying": bool(u.is_flying),
            "x": round(u.pos.x, 3), "y": round(u.pos.y, 3),
            **({"facing": float(u.facing), "weapon_cooldown": float(u.weapon_cooldown)}
               if self.unit_facing else {}),
        }

    def _sample(self, loop, p1, p2, p2_loop):
        source = "owner"
        if p2_loop is None:
            source = "visible"
            self.flags.add("p2_missing")
        elif (abs(loop - p2_loop) > self.step or
              ("energy_override" in self.flags and p2_loop <= self.initial_loop)):
            source = "stale"
            self.flags.add("p2_stale")
        return {
            "loop": loop, "p2_loop": p2_loop, "p2_source": source,
            "p1": [self._unit(u) for u in p1], "p2": [self._unit(u) for u in p2],
        }

    def observe(self, loop, p1, p2, p2_loop):
        if self.end is not None:
            return
        self.last = (loop, p1, p2, p2_loop)
        if self.start is None:
            # Commands to set life and energy take effect after the spawn observation.
            if self.wait_for_debug and loop <= self.initial_loop:
                return
            if (units_total_count(p1), units_total_count(p2)) != self.expected:
                self.flags.add("incomplete_start")
            self.start = self._sample(*self.last)
        elif (self.start["p2_source"] != "owner" and p2_loop is not None
              and loop - self.start["loop"] <= self.step
              and abs(loop - p2_loop) <= self.step and p2_loop > self.initial_loop
              and (units_total_count(p1), units_total_count(p2)) == self.expected):
            # The two clients can observe the setup one step apart. Retry
            # once with an intact roster, before the first casualty.
            self.flags.difference_update(("p2_missing", "p2_stale"))
            self.start = self._sample(*self.last)
        elif loop - self.start["loop"] >= self.horizon_loops:
            self.end = self._sample(*self.last)
            self.last = None

    def report(self):
        if self.start is None and self.last:
            self.flags.add("pre_override")
            self.start = self._sample(*self.last)
        if self.end is None:
            if self.start and self.last and self.last[0] > self.start["loop"]:
                self.end = self._sample(*self.last)
            else:
                self.flags.add("missing_end")
        return {"version": 1, "horizon_loops": self.horizon_loops,
                "flags": sorted(self.flags), "start": self.start, "end": self.end}


def units_type_counts(units: list[Any]) -> dict[str, int]:
    """Aggregate canonical unit name counts including loaded passengers."""
    counts: dict[str, int] = {}
    for u in units:
        nm = CANONICAL_UNIT_NAMES.get(int(u.unit_type), str(u.unit_type))
        counts[nm] = counts.get(nm, 0) + 1
        for p in getattr(u, "passengers", None) or ():
            pnm = CANONICAL_UNIT_NAMES.get(int(p.unit_type), str(p.unit_type))
            counts[pnm] = counts.get(pnm, 0) + 1
    return counts


def track_stasis(seen: dict[int, str], units: list[Any]) -> None:
    """Keep each observed victim once per round, even if it later dies or morphs."""
    for unit in units:
        if not STASIS_BUFF_IDS.isdisjoint(unit.buff_ids):
            uid = int(unit.unit_type)
            seen.setdefault(int(unit.tag), CANONICAL_UNIT_NAMES.get(uid, str(uid)))


def count_matching_unit_ids(units: list[Any], id_set: set[int]) -> int:
    """Count units (including passengers) whose unit_type is in `id_set`."""
    cnt = 0
    for u in units:
        if int(u.unit_type) in id_set:
            cnt += 1
        for p in getattr(u, "passengers", None) or ():
            if int(p.unit_type) in id_set:
                cnt += 1
    return cnt


def count_combat_capable(units: list[Any], is_dummy: bool = False) -> int:
    """Count surviving units that possess an active weapon or damage-dealing spell."""
    cnt = 0
    for u in units:
        cg, ca = unit_attack_caps(u, units, is_dummy=is_dummy)
        if cg or ca:
            cnt += 1
    return cnt


def weapon_can_hit(ground: bool, air: bool, target: int, flying: bool = False) -> bool:
    # The Colossus walks on the ground but both weapon types can hit it.
    if target == UNIT_IDS["colossus"]:
        return ground or air
    return air if flying or target in AIR_UNIT_IDS else ground


def side_can_damage_other(atk_units: list[Any], def_units: list[Any], is_dummy: bool = False) -> bool:
    """Return True iff at least one unit in `atk_units` can damage at least one unit in `def_units`."""
    if not atk_units or not def_units:
        return False
    for a in atk_units:
        cg, ca = unit_attack_caps(a, atk_units, is_dummy=is_dummy)
        if not (cg or ca):
            continue
        auid = int(a.unit_type)
        for d in def_units:
            duid = int(d.unit_type)
            flying = getattr(d, "is_flying", False)
            can_lift_or_shoot = cg and not (auid == 78 and duid in MASSIVE_GROUND_IDS)
            # Parasitic Bomb needs a flying target even when AA weapons can hit it.
            if auid == 499 and duid == UNIT_IDS["colossus"]:
                continue
            if weapon_can_hit(can_lift_or_shoot, ca, duid, flying):
                return True
            if auid == 112 and not is_dummy and not flying and (duid in STRUCTURE_IDS or duid in TOWNHALL_IDS):
                return True
    return False


def survivor_hp_shortfall(units: list[Any], start_hp: dict[int, float]) -> float:
    """Net missing HP and shields on visible survivors. Includes self costs such as Stim."""
    return round(sum(
        max(0.0, start_hp[u.tag] - u.health - u.shield) for u in units if u.tag in start_hp
    ), 1)


def can_finish_survivors(attackers: list[Any], defenders: list[Any]) -> bool:
    """Require repeatable fire in the current mode against every surviving target."""
    ground = air = False
    for unit in attackers:
        uid = int(unit.unit_type)
        if uid in (9, 115, 31, 489, 693):  # Banelings self-destruct. Turrets and Locusts expire.
            continue
        if uid not in UNIT_VALUES:
            continue
        # A future spell, unload or transformation must actually happen first.
        cg, ca = _uid_attack_caps_basic(uid, 0.0, attackers, is_dummy=True)
        ground |= cg
        air |= ca
        if ground and air:
            return True
    return all(
        weapon_can_hit(ground, air, int(d.unit_type), getattr(d, "is_flying", False))
        for d in defenders
    )


def quiet_stalemate(scen, elapsed, quiet, live_wave):
    # A repeated cast can take longer to recharge than the quiet timeout.
    # Keep both arms on the same clock through the last projectile's flight.
    # Eliminations and the scenario time limit still apply.
    # A retreat in a replay can take longer than the quiet period. Follow
    # the next engagement through the requested window or an elimination.
    if scen.replay_origin is not None or scen.home_workers or live_wave or (scen.expected_abilities and scen.min_expected_casts > 1):
        return False
    limit = getattr(scen, "stalemate_no_damage_loops", None)
    if limit is None:
        limit = STALEMATE_NO_DAMAGE_LOOPS
    if limit <= 0:
        return False
    return min(elapsed, quiet) >= limit


def combat_stop(p1u: list[Any], p2u: list[Any], p2_is_dummy: bool,
                fight_elapsed: int, spell_wait_hold: bool = False) -> tuple[str | None, int]:
    """Resolve eliminations now. Leave conditional advantages to the combat clock."""
    if not p1u and not p2u:
        return "mutual_eliminated", 0
    if not p2u:
        return "ko_eliminated", 1
    if not p1u:
        return "ko_eliminated", 2
    if spell_wait_hold:
        return None, 0
    p1_can = side_can_damage_other(p1u, p2u)
    p2_can = side_can_damage_other(p2u, p1u, is_dummy=p2_is_dummy)
    if p1_can and p2_can:
        return None, 0
    if not p1_can and not p2_can:
        if not count_combat_capable(p1u) and not count_combat_capable(p2u, p2_is_dummy):
            return "mutual_unarmed", 0
        return ("mutual_incapable", 0) if fight_elapsed >= 24 else (None, 0)
    attackers, defenders = (p1u, p2u) if p1_can else (p2u, p1u)
    if not can_finish_survivors(attackers, defenders):
        return None, 0
    side = 1 if p1_can else 2
    if not count_combat_capable(defenders, is_dummy=p1_can and p2_is_dummy):
        return "ko_unarmed_only", side
    return ("ko_incapable_survivors", side) if fight_elapsed >= 24 else (None, 0)


# -----------------------------------------------------------------------------
# Per-Duel Concave, Role-Layering, Anti-Splash & DPS-Uptime Telemetry (Loop 76 P4)
# -----------------------------------------------------------------------------
POS_RANGED_COMBAT_IDS: set[int] = {
    # Terran ranged combat
    48, 49, 51, 33, 32, 53, 50, 52, 691, 35, 34, 55, 689, 734, 692, 57,
    # Protoss ranged combat
    74, 77, 311, 83, 4, 75, 141, 78, 495, 80, 79, 496, 10,
    # Zerg ranged combat
    110, 688, 107, 108, 112, 126, 114, 502, 503,
}
POS_FRONTLINE_IDS: set[int] = {
    48,   # marine
    51,   # marauder
    73,   # zealot
    105,  # zergling
    110,  # roach
    484,  # hellbat
    109,  # ultralisk
}
POS_BACKLINE_IDS: set[int] = {
    33,   # siege-tank
    32,   # siege-tank-sieged
    4,    # colossus
    75,   # high-templar
    111,  # infestor
    127,  # infestor-burrowed
    499,  # viper
    694,  # disruptor
}
POS_ENEMY_SPLASH_IDS: set[int] = {
    4,    # colossus
    32,   # siege-tank-sieged
    694,  # disruptor
    9,    # baneling
    141,  # archon
    75,   # high-templar
    503,  # lurker-mp-burrowed
    500,  # widow-mine-burrowed
}
POS_PURE_CASTER_NO_AUTO_IDS: set[int] = {111, 127, 499, 694, 56}  # infestor, viper, disruptor, raven
POS_WEAPON_RANGES: dict[int, float] = {
    # Melee / short-range
    73: 1.0, 76: 1.0, 105: 1.0, 9: 1.0, 109: 1.0, 484: 2.0,
    141: 3.0, 108: 3.0, 489: 3.0,
    110: 4.0, 311: 4.0, 495: 4.0,
    # Mid-range
    48: 5.0, 49: 5.0, 53: 5.0, 77: 5.0, 78: 5.0, 126: 5.0,
    51: 6.0, 50: 6.0, 692: 6.0, 34: 6.0, 55: 6.0, 57: 6.0,
    74: 6.0, 83: 6.0, 80: 6.0, 107: 6.0, 688: 6.0, 112: 6.0,
    # Long-range / siege
    33: 7.0, 52: 7.0, 734: 7.0, 75: 6.0, 10: 7.0,
    79: 8.0, 502: 8.0, 503: 8.0,
    4: 9.0, 35: 9.0, 114: 9.0, 689: 5.0,
    691: 10.0, 496: 10.0,
    32: 13.0,
}


def positioning_weapon_range(shooter: int, target: int, flying: bool = False) -> float:
    # The arena runs SC2 4.10. Queen AA range dropped from 8 to 7 in 4.12.
    if shooter == UNIT_IDS["queen"] and weapon_can_hit(False, True, target, flying):
        return 8.0
    return POS_WEAPON_RANGES.get(shooter, 5.0)


def _extract_pos_unit_tuple(u: Any) -> tuple[int, float, float, float, bool] | None:
    """Extract `(unit_type_id, x, y, weapon_cooldown, has_attack_order)` from a protobuf Unit or dict."""
    if isinstance(u, dict):
        raw_ut = u.get("unit_type", u.get("type", 0))
        if isinstance(raw_ut, str):
            uid = int(UNIT_IDS.get(raw_ut.strip().lower(), 0))
        else:
            uid = int(raw_ut or 0)
        x = float(u.get("x", 0.0))
        y = float(u.get("y", 0.0))
        wcd = float(u.get("weapon_cooldown", 0.0) or 0.0)
        orders = u.get("orders") or ()
        atk_ord = bool(u.get("attacking", False)) or any(
            (int(o.get("ability_id", 0)) == 23 if isinstance(o, dict) else int(o) == 23)
            for o in orders
        )
        return (uid, x, y, wcd, atk_ord)
    pos = getattr(u, "pos", None)
    if pos is None:
        return None
    uid = int(getattr(u, "unit_type", 0) or 0)
    x = float(getattr(pos, "x", 0.0))
    y = float(getattr(pos, "y", 0.0))
    wcd = float(getattr(u, "weapon_cooldown", 0.0) or 0.0)
    orders = getattr(u, "orders", ()) or ()
    atk_ord = any(int(getattr(o, "ability_id", 0) or 0) == 23 for o in orders)
    return (uid, x, y, wcd, atk_ord)


def _is_positioning_combat_uid(uid: int) -> bool:
    if uid <= 0 or uid in STRUCTURE_IDS or uid in WORKER_IDS or uid in STATIC_TRAP_IDS:
        return False
    if uid in PURE_UNARMED_IDS:
        return False
    return True


def compute_positioning_frame_metrics(p1_units: list[Any], p2_units: list[Any]) -> dict[str, Any]:
    """Compute per-frame concave arc width, role inversion, anti-splash clump, and DPS activity."""
    p1_c: list[tuple[int, float, float, float, bool]] = []
    for u in (p1_units or ()):
        tup = _extract_pos_unit_tuple(u)
        if tup is not None and _is_positioning_combat_uid(tup[0]):
            p1_c.append(tup)
    p2_c: list[tuple[int, float, float, float, bool]] = []
    for u in (p2_units or ()):
        tup = _extract_pos_unit_tuple(u)
        if tup is not None and _is_positioning_combat_uid(tup[0]):
            p2_c.append(tup)
    if not p1_c or not p2_c:
        return {
            "valid": False,
            "concave_arc_width": None,
            "role_check_valid": False,
            "role_inverted": False,
            "splash_check_valid": False,
            "anti_splash_clump": None,
            "dps_active": 0,
            "dps_eligible": 0,
        }

    p1x = sum(t[1] for t in p1_c) / len(p1_c)
    p1y = sum(t[2] for t in p1_c) / len(p1_c)
    p2x = sum(t[1] for t in p2_c) / len(p2_c)
    p2y = sum(t[2] for t in p2_c) / len(p2_c)
    dx_f = p2x - p1x
    dy_f = p2y - p1y
    fn = math.hypot(dx_f, dy_f)
    if fn > 1e-6:
        fwd_x, fwd_y = dx_f / fn, dy_f / fn
    else:
        fwd_x, fwd_y = 1.0, 0.0
    perp_x, perp_y = -fwd_y, fwd_x

    # 1. Concave arc width: lateral spread (max - min) of P1 ranged combat units perpendicular to enemy axis
    ranged_p1 = [t for t in p1_c if t[0] in POS_RANGED_COMBAT_IDS]
    arc_pool = ranged_p1 if len(ranged_p1) >= 2 else (p1_c if len(p1_c) >= 2 else [])
    if len(arc_pool) >= 2:
        lats = [(t[1] - p1x) * perp_x + (t[2] - p1y) * perp_y for t in arc_pool]
        arc_width: float | None = max(lats) - min(lats)
    else:
        arc_width = None

    # 2. Role inversion: fragile backline/siege/caster forward projection > frontline screen projection
    front_p1 = [t for t in p1_c if t[0] in POS_FRONTLINE_IDS]
    back_p1 = [t for t in p1_c if t[0] in POS_BACKLINE_IDS]
    if front_p1 and back_p1:
        front_proj = sum((t[1] - p1x) * fwd_x + (t[2] - p1y) * fwd_y for t in front_p1) / len(front_p1)
        back_proj = sum((t[1] - p1x) * fwd_x + (t[2] - p1y) * fwd_y for t in back_p1) / len(back_p1)
        role_check_valid = True
        role_inverted = bool(back_proj > front_proj)
    else:
        role_check_valid = False
        role_inverted = False

    # 3. Anti-splash clump score: mean count of other P1 combat units within 2.2t when enemy splash is alive
    enemy_splash_alive = any(t[0] in POS_ENEMY_SPLASH_IDS for t in p2_c)
    if enemy_splash_alive and len(p1_c) >= 2:
        r2_lim = 2.2 * 2.2
        tot_nbrs = 0
        n1 = len(p1_c)
        for i in range(n1):
            xi, yi = p1_c[i][1], p1_c[i][2]
            for j in range(n1):
                if i == j:
                    continue
                ddx = xi - p1_c[j][1]
                ddy = yi - p1_c[j][2]
                if ddx * ddx + ddy * ddy <= r2_lim:
                    tot_nbrs += 1
        splash_check_valid = True
        anti_splash_clump: float | None = tot_nbrs / n1
    else:
        splash_check_valid = False
        anti_splash_clump = None

    # 4. DPS active %: P1 combat units with wcd > 0 or attack order while enemy <= weapon_range + 2.0t
    dps_active = 0
    dps_eligible = 0
    for uid, ux, uy, wcd, atk_ord in p1_c:
        if uid in POS_PURE_CASTER_NO_AUTO_IDS:
            continue
        in_rng = any(
            (ux - ex) ** 2 + (uy - ey) ** 2 <= (positioning_weapon_range(uid, target) + 2.0) ** 2
            for target, ex, ey, _, _ in p2_c
        )
        if in_rng:
            dps_eligible += 1
            if wcd > 0.0 or atk_ord:
                dps_active += 1

    return {
        "valid": True,
        "concave_arc_width": arc_width,
        "role_check_valid": role_check_valid,
        "role_inverted": role_inverted,
        "splash_check_valid": splash_check_valid,
        "anti_splash_clump": anti_splash_clump,
        "dps_active": dps_active,
        "dps_eligible": dps_eligible,
    }


def compute_multifront_positioning_frame_metrics(
    p1_units: list[Any],
    p2_units: list[Any],
    sites: list[Any] | None = None,
) -> list[dict[str, Any]]:
    """Compute positioning metrics per front cluster so multi-front maps never pool corners."""
    if not sites or len(sites) <= 1:
        frame = compute_positioning_frame_metrics(p1_units, p2_units)
        return [frame] if frame.get("valid") else []
    centers = [(float(s.cx), float(s.cy)) for s in sites]
    p1_by_site: list[list[Any]] = [[] for _ in centers]
    p2_by_site: list[list[Any]] = [[] for _ in centers]
    for u in p1_units:
        ux, uy = float(u.pos.x), float(u.pos.y)
        idx = min(range(len(centers)), key=lambda i: math.hypot(ux - centers[i][0], uy - centers[i][1]))
        p1_by_site[idx].append(u)
    for u in p2_units:
        ux, uy = float(u.pos.x), float(u.pos.y)
        idx = min(range(len(centers)), key=lambda i: math.hypot(ux - centers[i][0], uy - centers[i][1]))
        p2_by_site[idx].append(u)
    samples: list[dict[str, Any]] = []
    for local_p1, local_p2 in zip(p1_by_site, p2_by_site):
        if not local_p1 or not local_p2:
            continue
        frame = compute_positioning_frame_metrics(local_p1, local_p2)
        if frame.get("valid"):
            samples.append(frame)
    return samples


def aggregate_positioning_metrics(samples: list[dict[str, Any]]) -> dict[str, float]:
    """Aggregate per-frame positioning samples across a duel into 4 summary telemetry fields."""
    arc_vals = [float(s["concave_arc_width"]) for s in samples if s.get("concave_arc_width") is not None]
    role_valid = [s for s in samples if s.get("role_check_valid")]
    role_inv = sum(1 for s in role_valid if s.get("role_inverted"))
    clump_vals = [float(s["anti_splash_clump"]) for s in samples if s.get("splash_check_valid") and s.get("anti_splash_clump") is not None]
    dps_act = sum(int(s.get("dps_active", 0) or 0) for s in samples)
    dps_elig = sum(int(s.get("dps_eligible", 0) or 0) for s in samples)
    return {
        "concave_arc_width": round(sum(arc_vals) / len(arc_vals), 2) if arc_vals else 0.0,
        "role_inversion_pct": round(100.0 * role_inv / len(role_valid), 1) if role_valid else 0.0,
        "anti_splash_clump_score": round(sum(clump_vals) / len(clump_vals), 2) if clump_vals else 0.0,
        "dps_active_pct": round(100.0 * dps_act / dps_elig, 1) if dps_elig > 0 else 0.0,
    }


def format_positioning_markdown_table(scenarios: list[dict[str, Any]]) -> str:
    """Format a compact Markdown table of per-duel positioning telemetry for reports."""
    lines = [
        "| Scenario | Winner | Trade | Arc Width | Role Inv% | Splash Clump | DPS Active% |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for s in scenarios:
        lines.append(
            f"| `{s.get('id', '?')}` | {s.get('winner', '?')} | {float(s.get('trade_ratio', 0.0)):.2f}x | "
            f"{float(s.get('concave_arc_width', 0.0)):.2f}t | {float(s.get('role_inversion_pct', 0.0)):.1f}% | "
            f"{float(s.get('anti_splash_clump_score', 0.0)):.2f} | {float(s.get('dps_active_pct', 0.0)):.1f}% |"
        )
    return "\n".join(lines)

BURROWED_UNIT_MAP: dict[str, str] = {
    "zergling": "zergling-burrowed",
    "baneling": "baneling-burrowed",
    "roach": "roach-burrowed",
    "ravager": "ravager-burrowed",
    "hydralisk": "hydralisk-burrowed",
    "queen": "queen-burrowed",
    "ultralisk": "ultralisk-burrowed",
    "infestor": "infestor-burrowed",
    "swarm-host": "swarm-host-burrowed",
    "lurker-mp": "lurker-mp-burrowed",
    "widow-mine": "widow-mine-burrowed",
    "drone": "drone-burrowed",
}
SIEGED_UNIT_MAP: dict[str, str] = {
    "siege-tank": "siege-tank-sieged",
    "liberator": "liberator-ag",
}

# Selective Upgrade Registry:
# canonical_name -> (race, research_bldg_unit_id, research_ability_id, needs_pylon, addon_parent_and_ab_or_None, prereq_bldg_or_None)
UPGRADE_SPECS: dict[str, tuple[str, int, int, bool, tuple[int, int] | None, int | None]] = {
    # Zerg (Hive=101 satisfies both Lair & Hive requirements)
    "Burrow": ("Zerg", 86, 1225, False, None, None),
    "TunnelingClaws": ("Zerg", 97, 217, False, None, 101),
    "GlialReconstitution": ("Zerg", 97, 216, False, None, 101),
    "MetabolicBoost": ("Zerg", 89, 1253, False, None, None),
    "AdrenalGlands": ("Zerg", 89, 1252, False, None, 101),
    "CentrifugalHooks": ("Zerg", 96, 1482, False, None, 101),
    "LurkerRange": ("Zerg", 504, 3710, False, None, 101),
    "AdaptiveTalons": ("Zerg", 504, 3709, False, None, 101),
    "GroovedSpines": ("Zerg", 91, 1282, False, None, 101),
    "MuscularAugments": ("Zerg", 91, 1283, False, None, 101),
    "HydraliskFrenzy": ("Zerg", 91, 1284, False, None, 101),
    "ChitinousPlating": ("Zerg", 93, 265, False, None, 101),
    "AnabolicSynthesis": ("Zerg", 93, 263, False, None, 101),
    "NeuralParasite": ("Zerg", 94, 1455, False, None, 101),
    "OverlordSpeed": ("Zerg", 86, 1223, False, None, None),
    # Protoss
    "WarpGate": ("Protoss", 72, 1568, True, None, 62),
    "Blink": ("Protoss", 65, 1593, True, None, None),
    "Charge": ("Protoss", 65, 1592, True, None, None),
    "ResonatingGlaives": ("Protoss", 65, 1594, True, None, None),
    "ThermalLance": ("Protoss", 70, 1097, True, None, None),
    "GraviticDrive": ("Protoss", 70, 1094, True, None, None),
    "GraviticBoosters": ("Protoss", 70, 1093, True, None, None),
    "AnionPulseCrystals": ("Protoss", 64, 46, True, None, None),
    "FluxVanes": ("Protoss", 64, 48, True, None, None),
    "TempestGroundAttackUpgrade": ("Protoss", 64, 49, True, None, None),
    "PsiStorm": ("Protoss", 68, 1126, True, None, None),
    "ShadowStride": ("Protoss", 69, 2720, True, None, None),
    # Terran (TechLab addons built in-place on parent Barracks/Factory/Starport via 421/454/487)
    "Stim": ("Terran", 37, 730, False, (21, 421), None),
    "CombatShield": ("Terran", 37, 731, False, (21, 421), None),
    "ConcussiveShells": ("Terran", 37, 732, False, (21, 421), None),
    "DrillingClaws": ("Terran", 39, 764, False, (27, 454), 29),
    "SmartServos": ("Terran", 39, 766, False, (27, 454), 29),
    "InfernalPreigniter": ("Terran", 39, 761, False, (27, 454), None),
    "CycloneLockOnDamage": ("Terran", 39, 769, False, (27, 454), None),
    "BansheeCloak": ("Terran", 41, 790, False, (28, 487), None),
    "InterferenceMatrix": ("Terran", 41, 807, False, (28, 487), None),
    "HyperflightRotors": ("Terran", 41, 799, False, (28, 487), 30),
    "AdvancedBallistics": ("Terran", 30, 1533, False, None, None),
    "PersonalCloaking": ("Terran", 26, 820, False, None, None),
    "WeaponRefit": ("Terran", 30, 1532, False, None, None),
}

UPGRADE_ALIASES: dict[str, list[str]] = {
    "burrow": ["Burrow"],
    "tunnelingclaws": ["TunnelingClaws"],
    "tunneling-claws": ["TunnelingClaws"],
    "glialreconstitution": ["GlialReconstitution"],
    "glial-reconstitution": ["GlialReconstitution"],
    "roachspeed": ["GlialReconstitution"],
    "metabolicboost": ["MetabolicBoost"],
    "metabolic-boost": ["MetabolicBoost"],
    "lingspeed": ["MetabolicBoost"],
    "adrenalglands": ["AdrenalGlands"],
    "adrenal-glands": ["AdrenalGlands"],
    "centrifugalhooks": ["CentrifugalHooks"],
    "centrifugal-hooks": ["CentrifugalHooks"],
    "banespeed": ["CentrifugalHooks"],
    "lurkerrange": ["LurkerRange"],
    "lurker-range": ["LurkerRange"],
    "seismicspines": ["LurkerRange"],
    "adaptivetalons": ["AdaptiveTalons"],
    "adaptive-talons": ["AdaptiveTalons"],
    "groovedspines": ["GroovedSpines"],
    "grooved-spines": ["GroovedSpines"],
    "muscularaugments": ["MuscularAugments"],
    "muscular-augments": ["MuscularAugments"],
    "hydraliskfrenzy": ["HydraliskFrenzy"],
    "hydralisk-frenzy": ["HydraliskFrenzy"],
    "frenzy": ["HydraliskFrenzy"],
    "lunge": ["HydraliskFrenzy"],
    "chitinousplating": ["ChitinousPlating"],
    "chitinous-plating": ["ChitinousPlating"],
    "anabolicsynthesis": ["AnabolicSynthesis"],
    "anabolic-synthesis": ["AnabolicSynthesis"],
    "ultraspeed": ["AnabolicSynthesis"],
    "neuralparasite": ["NeuralParasite"],
    "neural-parasite": ["NeuralParasite"],
    "overlordspeed": ["OverlordSpeed"],
    "overlord-speed": ["OverlordSpeed"],
    "pneumatizedcarapace": ["OverlordSpeed"],
    "pneumatized-carapace": ["OverlordSpeed"],
    # In LotV 4.10 Dropperlord (`overlord-transport` 893) is morphed individually rather than a global upgrade;
    # alias VentralSacks -> OverlordSpeed so upgrade specs stay valid alongside spawned `overlord-transport` units.
    "ventralsacks": ["OverlordSpeed"],
    "ventral-sacks": ["OverlordSpeed"],
    "warpgate": ["WarpGate"],
    "warp-gate": ["WarpGate"],
    "warpgateresearch": ["WarpGate"],
    "warp-gate-research": ["WarpGate"],
    "blink": ["Blink"],
    "charge": ["Charge"],
    "resonatingglaives": ["ResonatingGlaives"],
    "resonating-glaives": ["ResonatingGlaives"],
    "thermallance": ["ThermalLance"],
    "thermal-lance": ["ThermalLance"],
    "extendedthermallance": ["ThermalLance"],
    "graviticdrive": ["GraviticDrive"],
    "gravitic-drive": ["GraviticDrive"],
    "prismspeed": ["GraviticDrive"],
    "graviticboosters": ["GraviticBoosters"],
    "gravitic-boosters": ["GraviticBoosters"],
    "obsspeed": ["GraviticBoosters"],
    "anionpulsecrystals": ["AnionPulseCrystals"],
    "anion-pulse-crystals": ["AnionPulseCrystals"],
    "phoenixrange": ["AnionPulseCrystals"],
    "fluxvanes": ["FluxVanes"],
    "flux-vanes": ["FluxVanes"],
    "voidrayspeed": ["FluxVanes"],
    "tempestgroundattackupgrade": ["TempestGroundAttackUpgrade"],
    "tempest-ground-attack": ["TempestGroundAttackUpgrade"],
    "psistorm": ["PsiStorm"],
    "psi-storm": ["PsiStorm"],
    "shadowstride": ["ShadowStride"],
    "shadow-stride": ["ShadowStride"],
    "shadowstrike": ["ShadowStride"],
    "shadow-strike": ["ShadowStride"],
    "dtblink": ["ShadowStride"],
    "dt-blink": ["ShadowStride"],
    "protossgroundweapons1": ["ProtossGroundWeapons1"],
    "protoss-ground-weapons-1": ["ProtossGroundWeapons1"],
    "groundweapons1": ["ProtossGroundWeapons1"],
    "protossgroundweapons2": ["ProtossGroundWeapons2"],
    "protoss-ground-weapons-2": ["ProtossGroundWeapons2"],
    "groundweapons2": ["ProtossGroundWeapons2"],
    "protossgroundweapons3": ["ProtossGroundWeapons3"],
    "protoss-ground-weapons-3": ["ProtossGroundWeapons3"],
    "groundweapons3": ["ProtossGroundWeapons3"],
    "protossgroundweapons+3": ["ProtossGroundWeapons1", "ProtossGroundWeapons2", "ProtossGroundWeapons3"],
    "stim": ["Stim"],
    "stimpack": ["Stim"],
    "combatshield": ["CombatShield"],
    "combat-shield": ["CombatShield"],
    "concussiveshells": ["ConcussiveShells"],
    "concussive-shells": ["ConcussiveShells"],
    "drillingclaws": ["DrillingClaws"],
    "drilling-claws": ["DrillingClaws"],
    "smartservos": ["SmartServos"],
    "smart-servos": ["SmartServos"],
    "infernalpreigniter": ["InfernalPreigniter"],
    "infernal-preigniter": ["InfernalPreigniter"],
    "blueflame": ["InfernalPreigniter"],
    "blue-flame": ["InfernalPreigniter"],
    "cyclonelockondamage": ["CycloneLockOnDamage"],
    "cyclone-lock-on-damage": ["CycloneLockOnDamage"],
    "magfieldaccelerator": ["CycloneLockOnDamage"],
    "bansheecloak": ["BansheeCloak"],
    "banshee-cloak": ["BansheeCloak"],
    "interferencematrix": ["InterferenceMatrix"],
    "interference-matrix": ["InterferenceMatrix"],
    "imatrix": ["InterferenceMatrix"],
    "hyperflightrotors": ["HyperflightRotors"],
    "hyperflight-rotors": ["HyperflightRotors"],
    "bansheespeed": ["HyperflightRotors"],
    "personalcloaking": ["PersonalCloaking"],
    "personal-cloaking": ["PersonalCloaking"],
    "advancedballistics": ["AdvancedBallistics"],
    "advanced-ballistics": ["AdvancedBallistics"],
    "weaponrefit": ["WeaponRefit"],
    "weapon-refit": ["WeaponRefit"],
    "yamato": ["WeaponRefit"],
    "yamato-cannon": ["WeaponRefit"],
    "cloak": ["BansheeCloak", "PersonalCloaking"],
}


# SC2 build 75689 ResponseData. The three research abilities for each
# family are consecutive. Higher levels also require a tech structure.
UPGRADE_PREREQ_UPGRADES: dict[str, str] = {}
for _family, _race, _building, _ability, _tech in (
    ("TerranInfantryWeapons", "Terran", 22, 652, 29),
    ("TerranInfantryArmors", "Terran", 22, 656, 29),
    ("ProtossGroundWeapons", "Protoss", 63, 1062, 65),
    ("ProtossGroundArmors", "Protoss", 63, 1065, 65),
    ("ProtossShields", "Protoss", 63, 1068, 65),
    ("ZergMeleeWeapons", "Zerg", 90, 1186, 101),
    ("ZergGroundArmors", "Zerg", 90, 1189, 101),
    ("ZergMissileWeapons", "Zerg", 90, 1192, 101),
):
    for _level in (1, 2, 3):
        _name = f"{_family}{_level}"
        UPGRADE_SPECS[_name] = (
            _race, _building, _ability + _level - 1, _race == "Protoss",
            None, _tech if _level > 1 else None,
        )
        UPGRADE_ALIASES[_name.lower()] = [_name]
        UPGRADE_ALIASES[f"{_family.lower()}level{_level}"] = [_name]
        if _level > 1:
            UPGRADE_PREREQ_UPGRADES[_name] = f"{_family}{_level - 1}"


def normalize_upgrades(raw_list: list[str] | None) -> list[str]:
    out: list[str] = []

    def _add_with_prereqs(name: str) -> None:
        req = UPGRADE_PREREQ_UPGRADES.get(name)
        if req is not None:
            _add_with_prereqs(req)
        if name not in out:
            out.append(name)

    for raw in raw_list or []:
        key = str(raw).strip()
        if not key:
            continue
        if key in UPGRADE_SPECS:
            items = [key]
        else:
            lk = key.lower().replace("_", "").replace(" ", "")
            lk_dash = key.lower().replace("_", "-").replace(" ", "-")
            items = UPGRADE_ALIASES.get(lk) or UPGRADE_ALIASES.get(lk_dash)
            if not items:
                raise ValueError(f"Unknown upgrade {raw!r}. Supported: {sorted(UPGRADE_SPECS)}")
        for item in items:
            _add_with_prereqs(item)
    return out


@dataclass
class SkirmishSpec:
    id: str
    our_race: str        # Protoss | Terran | Zerg
    enemy_race: str
    description: str
    p1_units: list[tuple[str, int, float, float]]  # (unit_name, count, dx, dy)
    p2_units: list[tuple[str, int, float, float]]
    max_loops: int = DEFAULT_MAX_LOOPS  # ~42.9s Faster SC2 combat
    terrain: str = "open"
    high_ground_side: str = "p1"
    source: str = "core"
    tier: str = "canonical"              # canonical | regression | econ-harass
    category: str = "kiting-concave"     # tactical category (16 categories)
    fast_core: bool = False              # True -> included in `--suite core` (~65 flagships)
    scoring_mode: str = "combat"         # combat | mineral-defense | worker-runby
    pass_net_econ_min: float = 0.0       # mineral-defense net econ pass threshold
    pass_workers_killed_min: int = 4     # worker-runby minimum enemy workers killed to pass
    origin_match_id: str = ""            # replay-extract provenance tag for regression tier
    use_main_base: bool = False          # spawn at P1's live starting TownHall + main minerals
    use_p2_main_base: bool = False       # spawn at P2's live starting TownHall + main minerals (worker-runby)
    patterns: list[str] = field(default_factory=list)
    p1_upgrades: list[str] = field(default_factory=list)
    p2_upgrades: list[str] = field(default_factory=list)
    p1_pre_burrowed: list[str] = field(default_factory=list)
    p2_pre_burrowed: list[str] = field(default_factory=list)
    p1_pre_cloaked: bool = False
    p2_pre_cloaked: bool = False
    p1_pre_armed_nuke: int = 0
    p2_pre_armed_nuke: int = 0
    pre_sieged: bool = False
    p1_loaded_transports: list[dict[str, Any]] = field(default_factory=list)
    p2_loaded_transports: list[dict[str, Any]] = field(default_factory=list)
    measure_recovery: bool = False
    post_clear_tail_loops: int = 0       # >0 caps idle post-clear mining tail on mineral-defense drills
    fixed_runby_window: bool = False
    p2_worker_micro: str = "brawl"       # brawl | cooldown-weave-kite
    p1_minerals: int = 0                 # optional target starting mineral bank for P1 (0 = default 50M)
    p1_vespene: int = 0                  # optional minimum starting vespene bank for P1 (0 = default 0G; >0 grants debug gas in isolated container)
    p1_starter_buildings: list[dict[str, Any]] = field(default_factory=list)
    expected_abilities: list[int] = field(default_factory=list)  # accepted P1 SC2 ability IDs verifying target spell/ability
    min_expected_casts: int = 1          # minimum total accepted casts across expected_abilities
    p1_energy: float | dict[str, float] | None = None  # optional starting energy override (scalar or {unit_name: energy})
    p2_energy: float | dict[str, float] | None = None  # optional P2 starting energy override (scalar or {unit_name: energy})
    p1_hp_pct: float | dict[str, float] | None = None  # optional starting HP fraction in (0.05, 1.0] (scalar or {unit_name: pct})
    disperse_spawns: bool = False        # expand multi-unit mobile entries into a concave arc instead of single-point stacking
    stalemate_no_damage_loops: int | None = None  # optional override for STALEMATE_NO_DAMAGE_LOOPS (0 disables quiet stop)
    concede_grace_loops: int = 0         # loops off-site before concurrent front concedes (0 = legacy immediate)
    allow_disengage: bool = False        # allow tactical kiting/retreats; concede after max(2*grace, 336) quiet off-site loops
    requires_5014: bool = False          # True for 5.0.14 abilities/upgrades (InterferenceMatrix, MicrobialShroud, EnergyRecharge, etc.)
    map: str = ""                        # optional per-scenario SC2Map filename override (empty -> CLI --map)
    non_combat_objective: str = ""       # required when scoring_mode == "non-combat"
    non_combat_params: dict[str, Any] = field(default_factory=dict)  # rubric thresholds / wave timings / goal offsets
    allow_macro: bool = False            # Explicit economy exercises only
    fights: list[tuple] = field(default_factory=list)
    placement_prefix: list[tuple] = field(default_factory=list)
    home_workers: bool = False  # Same workers for the macro-off control
    home_production: list = field(default_factory=list)  # [elapsed loop, structure, dx, dy]
    turret_cover: str = ""               # opt in to checking Banshee positions at spawn
    focus_check: dict[str, Any] | None = None
    p1_natural_units: list[tuple[str, int, float, float]] = field(default_factory=list)
    p2_natural_units: list[tuple[str, int, float, float]] = field(default_factory=list)
    mining_setup_loop: int = 0  # Earliest setup for paired single-line raids.
    paired_mining: bool = False  # Compare the first combat observation across isolated runs.
    scout_depot: bool = False  # Give the bot vision at a third mineral line.
    p1_shields: dict[str, float] = field(default_factory=dict)  # starting shield points by unit type
    p1_reinforce_loop: int | None = None  # add a second defender at the original spawn
    p2_raid_pairs: list[list] = field(default_factory=list)  # [loop, dx, dy] after the initial split
    breach_arrivals: list[list] = field(default_factory=list)  # [loop, dx, dy] per new attacker
    breach_mining: bool = False  # Start the ramp defense with the home economy already running
    breach_hold: bool = False  # isolate wall geometry from bot movement
    breach_anchor: list | None = None  # absolute map position of the reference Pylon
    p2_breach: list | None = None  # [run, fight or attack, homeward dx, dy] from the wall
    p2_raid_secondary: str = ""  # second pack targets the nearest structure of this type
    p2_raid_target: str = ""  # visible structure to attack until intercepted
    p2_worker_exit: dict | None = None  # after release, move groups to arena offsets
    p2_feint_loops: int | None = None  # zero runs the direct attack control
    p2_natural_withdraw: list[int] | None = None  # [leave, return) relative to fight start
    two_base_setup_loop: int = 0
    p2_hall_focus_loops: int | None = None
    start_like: str = ""  # Use the observed spawn of a related paired duel.
    replay_origin: list | None = None  # Map coordinates, offsets use the original map axes.


@dataclass
class ArenaSite:
    terrain: str
    cx: float
    cy: float
    ux: float = 1.0
    uy: float = 0.0
    px: float = 0.0
    py: float = 1.0
    high_height: int | None = None
    low_height: int | None = None


def open_formation(scen):
    """Mobile combat groups sharing one open field and a common origin."""
    return (scen.terrain == "open" and scen.scoring_mode == "combat"
            and not (scen.fights or scen.allow_macro or scen.use_main_base or scen.use_p2_main_base
                     or scen.breach_anchor or scen.p1_loaded_transports or scen.p2_loaded_transports
                     or scen.p1_natural_units or scen.p2_natural_units or scen.p1_starter_buildings)
            and all(UNIT_IDS[name] not in STRUCTURE_IDS for name, *_ in scen.p1_units + scen.p2_units))


def disperse_spawn_offsets(
    count: int,
    dx: float,
    dy: float,
    spacing: float = 1.05,
    facing_x: float | None = None,
    facing_y: float | None = None,
) -> list[tuple[float, float]]:
    """Expand a multi-unit group into a curved concave arc instead of stacking on one point."""
    if count <= 1:
        return [(float(dx), float(dy))]
    if facing_x is not None and facing_y is not None:
        fx, fy = float(facing_x), float(facing_y)
    else:
        fx, fy = -float(dx), -float(dy)
    norm = math.hypot(fx, fy)
    if norm < 1e-6:
        fx, fy = 1.0, 0.0
    else:
        fx, fy = fx / norm, fy / norm
    lx, ly = -fy, fx
    per_row = min(7, max(3, int(math.ceil(math.sqrt(count * 2.0)))))
    points: list[tuple[float, float]] = []
    remaining = count
    row = 0
    while remaining > 0:
        n_row = min(per_row, remaining)
        mid = (n_row - 1) / 2.0
        for col in range(n_row):
            lat = (col - mid) * spacing
            curve = 0.16 * (abs(col - mid) ** 1.3)
            depth = -row * spacing * 1.1 + curve
            px = float(dx) + lx * lat + fx * depth
            py = float(dy) + ly * lat + fy * depth
            points.append((round(px, 3), round(py, 3)))
        remaining -= n_row
        row += 1
    return points


def formation_check(scen, site, ours, theirs):
    """Flag remote spawns even when the roster count is correct."""
    errors = []
    disperse = bool(getattr(scen, "disperse_spawns", False))
    for side, entries, observed in ((1, scen.p1_units, ours), (2, scen.p2_units, theirs)):
        positions = {}
        for name, cnt, dx, dy in entries:
            uid = UNIT_IDS[name]
            sub = (
                disperse_spawn_offsets(cnt, dx, dy)
                if (disperse and cnt > 1 and uid not in WORKER_IDS and uid not in STRUCTURE_IDS)
                else [(dx, dy)]
            )
            for odx, ody in sub:
                positions.setdefault(uid, []).append((site.cx + odx, site.cy + ody))
        for u in observed:
            targets = positions.get(u.unit_type)
            if targets:
                distance = min(math.dist((u.pos.x, u.pos.y), xy) for xy in targets)
                # Allow normal packing around a shared spawn point. A unit
                # more than a local fight away can no longer join its group.
                # A snapped objective at another expansion invalidates
                # replay geometry even if it remains within fighting range.
                if distance > (1 if scen.replay_origin and u.unit_type in STRUCTURE_IDS else 12):
                    errors.append(dict(side=side, unit_type=u.unit_type, x=u.pos.x, y=u.pos.y,
                                       distance=round(distance, 2)))
    return dict(center=[site.cx, site.cy], displaced=errors)


def extract_main_mineral_info(
    units: list[Any],
    th_pos: tuple[float, float],
    max_dist: float = 12.0,
) -> tuple[list[int], list[tuple[float, float]]]:
    """Extract deterministically arc-sorted mineral patch (tags, positions) around `th_pos`
    from the owning player's own SC2 observation namespace."""
    th_x, th_y = float(th_pos[0]), float(th_pos[1])
    near = [
        u for u in units
        if int(getattr(u, "unit_type", 0)) in MINERAL_IDS
        and math.hypot(float(u.pos.x) - th_x, float(u.pos.y) - th_y) <= max_dist
    ]
    near.sort(key=lambda u: math.atan2(float(u.pos.y) - th_y, float(u.pos.x) - th_x))
    return (
        [int(u.tag) for u in near],
        [(float(u.pos.x), float(u.pos.y)) for u in near],
    )


def build_site_from_mineral_positions(
    th_pos: tuple[float, float],
    mineral_positions: list[tuple[float, float]],
    map_center: tuple[float, float] = (88.0, 88.0),
) -> ArenaSite:
    """Build a main-base ArenaSite centered on `th_pos` with +u pointing away from minerals."""
    th_x, th_y = float(th_pos[0]), float(th_pos[1])
    if mineral_positions:
        mx = sum(p[0] for p in mineral_positions) / len(mineral_positions)
        my = sum(p[1] for p in mineral_positions) / len(mineral_positions)
        vx, vy = th_x - mx, th_y - my
    else:
        vx, vy = float(map_center[0]) - th_x, float(map_center[1]) - th_y
    vlen = math.hypot(vx, vy)
    ux, uy = (vx / vlen, vy / vlen) if vlen > 0.2 else (1.0, 0.0)
    return ArenaSite(
        terrain="mineral-line-harass",
        cx=th_x,
        cy=th_y,
        ux=ux,
        uy=uy,
        px=-uy,
        py=ux,
    )


# SC2 weapon range plus both collision radii. A patch counts if a
# Banshee directly over it would be in range of the Missile Turret.
TURRET_BANSHEE_REACH = 7.0 + 1.0 + 0.75
CANNON_LING_REACH = 7.0 + 1.0 + 0.375


def valid_focus_check(scen):
    check = scen.focus_check
    if not isinstance(check, dict) or scen.scoring_mode != "combat":
        return False
    ours = Counter(name for name, n, *_ in scen.p1_units for _ in range(n))
    theirs = Counter(name for name, n, *_ in scen.p2_units for _ in range(n))
    if not all(isinstance(check.get(k), str) for k in ("shooter", "guard", "target")):
        return False
    shooter, guard, target = (check[k] for k in ("shooter", "guard", "target"))
    return (
        ours[shooter] > 0 and UNIT_IDS[shooter] in POS_WEAPON_RANGES
        and guard != target and theirs[guard] > 0 and theirs[target] == 1
        and all(type(check.get(k)) is int and 0 <= check[k] <= ours[shooter]
                for k in ("guard_reach", "target_reach"))
    )


class FocusEvidence:
    """Measure targeting and weapon activity independently of the combat verdict."""

    def __init__(self, scen, ours, theirs, visible):
        self.check = check = scen.focus_check
        shooters = [u for u in ours if u.unit_type == UNIT_IDS[check["shooter"]]]
        self.shooters = {u.tag for u in shooters}
        self.guards = {u.tag for u in theirs if u.unit_type == UNIT_IDS[check["guard"]]}
        self.targets = {u.tag for u in theirs if u.unit_type == UNIT_IDS[check["target"]]}

        def positions(units):
            return sorted((u.unit_type, u.pos.x, u.pos.y, u.health, u.shield, u.weapon_cooldown)
                          for u in units)

        def reach(tags):
            return sum(any(
                e.tag in tags and math.hypot(u.pos.x - e.pos.x, u.pos.y - e.pos.y)
                <= positioning_weapon_range(u.unit_type, e.unit_type, getattr(e, "is_flying", False))
                + u.radius + e.radius
                for e in theirs
            ) for u in shooters)

        self.setup = {"ours": positions(ours), "theirs": positions(theirs),
                      "guard_reach": reach(self.guards), "target_reach": reach(self.targets)}
        self.valid = (
            (self.targets | self.guards) <= visible
            and all(Counter(u.unit_type for u in units) ==
                    Counter(UNIT_IDS[name] for name, n, *_ in entries for _ in range(n))
                    for units, entries in ((ours, scen.p1_units), (theirs, scen.p2_units)))
            and all(self.setup[k] == check[k] for k in ("guard_reach", "target_reach"))
        )
        self.last = -1
        self.dead = set()
        self.previous = {}
        self.stats = dict(first_target=None, first_loss_loop=None, survivors=len(shooters),
                          cooldown_rises=0, before_loss=0)

    def observe(self, elapsed, ours, deaths=()):
        if elapsed <= self.last:
            return
        self.last = elapsed
        self.dead.update(deaths)
        stats = self.stats
        live = [u for u in ours if u.tag in self.shooters]
        stats["survivors"] = len(live)
        if len(live) < len(self.shooters) and stats["first_loss_loop"] is None:
            stats["first_loss_loop"] = elapsed
        # Exclude the loss frame itself. Within-step event order is unknown.
        rises = sum(u.weapon_cooldown > self.previous.get(u.tag, u.weapon_cooldown) for u in live)
        self.previous = {u.tag: u.weapon_cooldown for u in live}
        stats["cooldown_rises"] += rises
        if stats["first_loss_loop"] is None:
            stats["before_loss"] += rises
        if stats["first_target"] is None:
            tags = {u.orders[0].target_unit_tag for u in live
                    if u.orders and u.orders[0].ability_id in (23, 3674)}
            names = [self.check[k] for k, group in (("guard", self.guards), ("target", self.targets))
                     if tags & group]
            if names:
                stats["first_target"] = " + ".join(names)

    def report(self, enemy_roster):
        # Only the opponent's own roster distinguishes burrowing from death.
        alive = {u.tag for u in enemy_roster or ()} - self.dead
        return {
            "focus_check": self.check, "focus_setup": self.setup,
            "focus_valid": self.valid and self.last > 0 and enemy_roster is not None,
            "focus": dict(self.stats, guards_lost=len(self.guards - alive),
                          cleared=self.targets.isdisjoint(alive)) if enemy_roster is not None else None,
        }


def sample_defended_hall(state, obs):
    """Track the actual starting hall separately from the spawned combat units."""
    tag = state.get("p1_orig_th_tag")
    if tag is None:
        return
    hall = next((u for u in obs.raw_data.units if u.tag == tag and u.alliance == 1), None)
    if not hall and tag not in obs.raw_data.event.dead_units:
        return
    hp = float(hall.health + hall.shield) if hall else 0.0
    row = state.setdefault("defended_hall", {"initial": hp, "remaining": hp, "last_damage": None})
    if hp < row["remaining"]:
        row["last_damage"] = int(obs.game_loop)
    row["remaining"] = hp
    row["loop"] = int(obs.game_loop)


def hall_defense_status(row, defenders, attackers):
    """A recent hit with no remaining escort leaves the defense unresolved."""
    if not row:
        return "unobserved"
    if row["remaining"] <= 0:
        return "destroyed"
    last = row["last_damage"]
    # Sample the last two seconds to include attacks between consecutive volleys.
    if last is not None and row["loop"] - last <= 2 * 22.4:
        guards = [u for u in defenders if u.unit_type not in WORKER_IDS]
        if any(unit_attack_caps(u, attackers)[0] for u in attackers) and not side_can_damage_other(guards, attackers):
            return "undefended_under_fire"
    return "standing"


def paired_line_result(line, setup, lost):
    """A profitable trade cannot win a paired raid after losing most miners."""
    if (not line or not line["standard"] or not line["all_mining"]
            or not setup or setup["errors"] or setup["loop"] != line["loop"]):
        return "invalid_setup"
    return "majority_lost" if 2 * lost > line["workers"] else "at_least_half_survived"


def mining_line_start(obs, hall_pos, expected):
    """Check the owning player's actual mineral line at release, before retreat orders."""
    if not hall_pos:
        return None
    return mining_line_counts(obs.raw_data.units, obs.game_loop, hall_pos, expected)


def mining_line_counts(raw, loop, hall_pos, expected, cohort=None):
    """Check each starting cohort against its own live resources."""
    def local(u):
        return math.hypot(u.pos.x - hall_pos[0], u.pos.y - hall_pos[1]) <= 12
    patches = {u.tag for u in raw if u.unit_type in MINERAL_IDS and u.mineral_contents and local(u)}
    gas = [u for u in raw if u.unit_type in GEYSER_IDS and local(u)]
    halls = {u.tag for u in raw if u.unit_type in TOWNHALL_IDS and u.alliance == 1 and local(u)}
    workers = [u for u in raw if u.unit_type in WORKER_IDS and u.alliance == 1 and local(u)
               and (cohort is None or u.tag in cohort)]
    active = [w for w in workers if w.orders and w.orders[0].ability_id in ACTIVE_MINING_ORDERS]
    # SC2 may omit the return target. A known remote target takes precedence
    # over cargo, especially while workers pass between two mineral lines.
    mining = [w for w in active
              if w.orders[0].target_unit_tag in patches
              or (CARRYING_MINERAL_BUFF_IDS.intersection(w.buff_ids)
                  and (not w.orders[0].target_unit_tag or w.orders[0].target_unit_tag in halls))]
    return dict(loop=int(loop), hall=list(hall_pos), halls=len(halls), patches=len(patches),
                geysers=len(gas), expected=expected, workers=len(workers), harvesting=len(active),
                mining=len(mining), carrying=sum(bool(CARRYING_MINERAL_BUFF_IDS.intersection(w.buff_ids))
                                                for w in workers),
                standard=len(halls) == 1 and len(patches) == 8 and len(gas) == 2,
                all_mining=len(mining) == len(workers) == expected > 0)


def valid_worker_exit(s):
    spec = s.p2_worker_exit
    if not isinstance(spec, dict) or set(spec) != {"after", "targets", "resume"}:
        return False
    after, targets = spec["after"], spec["targets"]
    workers = sum(n for name, n, *_ in s.p2_units if UNIT_IDS.get(name) in WORKER_IDS)
    return (s.use_p2_main_base and s.scoring_mode == "worker-runby" and s.p2_worker_micro == "brawl"
            and not (s.p2_breach or s.p2_raid_target or s.p2_raid_secondary
                     or s.p2_feint_loops is not None or s.replay_origin)
            and type(after) is int and type(spec["resume"]) is int and 0 <= after < spec["resume"] < s.max_loops
            and isinstance(targets, list) and 1 <= len(targets) <= workers
            and all(isinstance(xy, list) and len(xy) == 2
                    and all(type(x) in (int, float) and abs(x) <= 16 for x in xy) for xy in targets)
            and len(set(map(tuple, targets))) == len(targets))


def worker_exit_orders(state, elapsed, workers, site):
    """Send one move per group. Measure travel from subsequent owner observations."""
    if elapsed < state["after"]:
        return []
    if elapsed >= state["resume"]:
        state.setdefault("released", elapsed)
        # Do not credit a worker that was still harvesting when the pull was requested.
        moved = {tag for group in state.get("groups", []) for tag in group["moved"]}
        state["mining_again"] = sum(
            1 for u in workers if u.tag in moved and u.orders and u.orders[0].ability_id in ACTIVE_MINING_ORDERS)
        return []
    if "sent" not in state:
        state["sent"] = elapsed
        # Divide the line along the direction with the widest target spread.
        targets = state["targets"]
        axis = max((0, 1), key=lambda i: max(t[i] for t in targets) - min(t[i] for t in targets))
        along = (site.ux, site.uy) if axis == 0 else (site.px, site.py)
        units = sorted(workers, key=lambda u: (u.pos.x * along[0] + u.pos.y * along[1], u.tag))
        groups = []
        for i, (dx, dy) in enumerate(sorted(targets, key=lambda t: t[axis])):
            part = units[i * len(units) // len(targets):(i + 1) * len(units) // len(targets)]
            x = site.cx + dx * site.ux + dy * site.px
            y = site.cy + dx * site.uy + dy * site.py
            groups.append(dict(target=[x, y], tags=[u.tag for u in part],
                               distance=[math.hypot(u.pos.x - x, u.pos.y - y) for u in part],
                               moved=[], result=None))
        state["groups"] = groups
        return [g for g in groups if g["tags"]]
    if elapsed > state["sent"]:
        live = {u.tag: u for u in workers}
        for g in state["groups"]:
            x, y = g["target"]
            for tag, start in zip(g["tags"], g["distance"]):
                u = live.get(tag)
                if u and tag not in g["moved"] and math.hypot(u.pos.x - x, u.pos.y - y) <= start - 0.5:
                    g["moved"].append(tag)
                    g.setdefault("first_motion", elapsed)
    return []


def worker_exit_report(state, step):
    groups = state.get("groups", [])
    # A command receipt proves neither movement nor survival. Keep all attempts.
    confirmed = (len(groups) == len(state["targets"])
                 and state["after"] <= state["sent"] <= state["after"] + step
                 and all(g["result"] == 1 and g["moved"] for g in groups))
    return dict(state, confirmed=confirmed)


def start_feint(scen, site, ours, theirs, upgraded, dummy, catalog=None):
    """Capture the setup before the first scripted order, independently of the outcome."""
    home = (site.cx, site.cy)
    target = (site.cx + 23 * site.ux, site.cy + 23 * site.uy)
    towers = [u for u in ours if u.unit_type == UNIT_IDS["photon-cannon"]]
    tower = (towers[0].pos.x, towers[0].pos.y) if towers else None
    army = sorted((u.unit_type, u.pos.x, u.pos.y) for u in ours if u.unit_type not in WORKER_IDS)
    lings = sorted((u.pos.x, u.pos.y) for u in theirs if u.unit_type == UNIT_IDS["zergling"])
    # Match the research ability to the resulting upgrade. The structure
    # that performs research has its own, unrelated unit type ID.
    by_ability = {ability: uid for uid, ability in (catalog or {}).values() if ability}
    by_ability.setdefault(1253, 66)  # Zergling movement speed on SC2 4.10
    expected = [by_ability.get(UPGRADE_SPECS[name][2]) for name in scen.p2_upgrades]
    valid = (
        dummy and len(towers) == 1 and towers[0].is_powered
        and all(uid is not None and uid in upgraded for uid in expected)
        and Counter(u.unit_type for u in ours) == Counter(
            UNIT_IDS[name] for name, n, *_ in scen.p1_units for _ in range(n)
        )
        and len(lings) == len(theirs) == scen.p2_units[0][1]
        and math.dist(tower, home) <= 12
        and all(math.dist(tower, xy) > CANNON_LING_REACH and math.dist(home, xy) > 12 for xy in lings)
        and all(math.dist(tower, (x, y)) <= CANNON_LING_REACH
                for uid, x, y in army if uid == UNIT_IDS["zealot"])
    )
    return {
        "feint_setup": {"home": home, "target": target, "cannon": tower, "army": army, "lings": lings},
        "feint_valid": valid,
        "feint": {"ling_start": min((math.dist(home, xy) for xy in lings), default=None),
                  "ling_peak": None, "ling_return": None, "zealot_peak": None,
                  "withdraw_orders": 0, "return_orders": 0},
    }


def feint_destination(state, elapsed, duration, lings, sees_workers):
    """Use the attacker's own observation, even outside the defender's vision."""
    if not lings:
        return None
    setup, stats = state["feint_setup"], state["feint"]
    home = setup["home"]
    nearest = min(math.dist(home, (u.pos.x, u.pos.y)) for u in lings)
    if elapsed < duration:
        stats["ling_peak"] = max(stats["ling_peak"] or 0, nearest)
        stats["withdraw_orders"] += 1
        return setup["target"]
    previous = stats["ling_return"]
    stats["ling_return"] = nearest if previous is None else min(previous, nearest)
    # Run past the screen until Probes are visible, then use normal worker targeting.
    if not sees_workers and nearest > 4:
        stats["return_orders"] += 1
        return home
    return None


def sample_feint_defenders(state, ours):
    tower = state["feint_setup"]["cannon"]
    if tower:
        for u in ours:
            if u.unit_type == UNIT_IDS["zealot"]:
                distance = math.dist(tower, (u.pos.x, u.pos.y))
                stats = state["feint"]
                stats["zealot_peak"] = max(stats["zealot_peak"] or 0, distance)


def worker_raid(scenario):
    fights = getattr(scenario, "fights", ())
    return bool(fights and fights[0][0].get("objective") == "protect_workers")


def home_worker_spawn(fights, race):
    worker = {"Terran": "scv", "Protoss": "probe", "Zerg": "drone"}[race]
    options = fights[0][0] if fights else {}
    return tuple(options.get("worker_spawn", (worker, 8, -4, 0)))


def warmup_workers(scenario):
    # A parallel fight can have a home economy outside its combat rosters.
    # Keep the explicit idle-worker breach control available.
    if scenario.breach_mining or (scenario.home_workers and not scenario.p2_breach):
        return [home_worker_spawn(scenario.fights, scenario.our_race)]
    if scenario.use_main_base or worker_raid(scenario):
        return scenario.p1_units
    return []


def mining_spawn_loop(scenario, ready_loop):
    # At step size four, fresh two-base lobbies were ready at loops 8 to 16.
    # Wait before spawning workers so each side mines for the same interval.
    # A late setup still gets the full preparation time and matching checks.
    earliest = ready_loop + 4
    if scenario.paired_mining:
        # Research delayed the first Gather to loops 124 through 132 in
        # paired raids at step four. Spawn at 128 so the next observation
        # dispatches miners at 132. Late lobbies still get the full warmup.
        if scenario.p1_upgrades or scenario.p2_upgrades:
            return max(128, earliest)
        # Single-line lobbies at step four were ready through loop 20.
        return max(24, earliest)
    return max(20, earliest) if scenario.p1_natural_units else earliest


@dataclass(frozen=True)
class TwoBaseRelease:
    loop: int

    @property
    def worker_spawn(self):
        return self.loop - 16

    @property
    def gather(self):
        return self.loop - 12

    @property
    def dispatch(self):
        return self.loop - 4

    def wait_for_workers(self, loop, earliest):
        if earliest > self.worker_spawn or loop > self.worker_spawn:
            raise ValueError(f"Missed fixed worker spawn at {self.worker_spawn} (loop {loop}, ready at {earliest})")
        return loop >= self.worker_spawn

    def verify_mining(self, dual):
        if (not dual or not dual.valid or set(dual.dispatch) != {"main", "natural"}
                or any(issued != self.gather for issued, _ in dual.dispatch.values())):
            errors = dual.errors if dual else ["missing second mineral line"]
            raise ValueError(f"Invalid fixed mining release at {self.loop}: {errors}, expected Gather at {self.gather}")


def fixed_two_base_release(args, scenarios):
    loop = getattr(args, "two_base_release_loop", None)
    if loop is None:
        return None
    if len(scenarios) != 1:
        raise ValueError("A fixed release needs exactly one scenario")
    scen, = scenarios
    if (scen.scoring_mode != "mineral-defense" or not scen.use_main_base or scen.use_p2_main_base
            or not scen.p1_natural_units or not scen.p2_natural_units or scen.replay_origin is not None
            or scen.fights or scen.p1_loaded_transports or scen.p2_loaded_transports):
        raise ValueError("A fixed release needs an isolated two-base mineral defense")
    setup_start = max(math.floor(15 * 22.4) + 1, scen.two_base_setup_loop, scen.mining_setup_loop)
    release = TwoBaseRelease(loop)
    if release.worker_spawn < ((setup_start + 3) // 4) * 4 + 4:
        raise ValueError("The fixed release must leave time for the two-base setup")
    return release


def mining_spawn_due(scenario, ready_loop, loop, fixed_release):
    earliest = mining_spawn_loop(scenario, ready_loop)
    return fixed_release.wait_for_workers(loop, earliest) if fixed_release else loop >= earliest


def mining_warmup_loops(scenario):
    # Paired raids need active Gather orders before the first cargo return
    # can redistribute workers. Keep the original single-line bank timing.
    if scenario.paired_mining or scenario.p1_natural_units or worker_raid(scenario) or scenario.breach_mining or scenario.home_workers:
        return 8
    return 40 if scenario.p1_minerals > 0 else 48


def mining_dispatch(loop, workers, actions):
    """Keep tags only until the first combat observation, to verify each target."""
    targets = {u.tag: (u.unit_type, u.pos.x, u.pos.y, action.action_raw.unit_command.target_unit_tag)
               for u, action in zip(workers, actions, strict=True)}
    return loop, targets


def mining_setup(scen, defenders, attackers, obs, fresh, seed, step, issued):
    """Capture both armies and current mining assignments before the bot acts."""
    raw = obs.raw_data.units
    patches = {u.tag: (u.pos.x, u.pos.y) for u in raw if u.unit_type in MINERAL_IDS}
    errors = []
    if not fresh:
        errors.append("missing same-loop opponent observation")
    if seed is None:
        errors.append("missing duel seed")
    if not issued:
        errors.append("missing worker dispatch")
    dispatch_loop, targets = issued or (None, {})
    dispatch = {"loop": dispatch_loop, "orders": sorted(
        (kind, x, y, patches.get(tag, ())) for kind, x, y, tag in targets.values()
    )}
    for side, units, requested in (("defenders", defenders, scen.p1_units),
                                   ("attackers", attackers, scen.p2_units)):
        expected = Counter(UNIT_IDS[name] for name, count, *_ in requested for _ in range(count))
        if expected != Counter(u.unit_type for u in units):
            errors.append(f"wrong {side}")
    miners = []
    retargeted = 0
    for u in defenders:
        if u.unit_type not in WORKER_IDS:
            continue
        order = u.orders[0] if u.orders else None
        patch = patches.get(getattr(order, "target_unit_tag", 0), ())
        if not patch or order.ability_id not in ACTIVE_MINING_ORDERS:
            errors.append("missing active mineral assignment")
        elif u.tag not in targets or targets[u.tag][-1] not in patches:
            errors.append("unverified worker dispatch")
        elif targets[u.tag][-1] != order.target_unit_tag:
            # SC2 can redirect a second worker from a busy mineral patch.
            retargeted += 1
        miners.append((u.unit_type, u.pos.x, u.pos.y, getattr(order, "ability_id", 0), patch))
    if not miners or len(targets) != len(miners):
        errors.append("incomplete worker dispatch")

    def positions(units):
        return sorted((u.unit_type, u.pos.x, u.pos.y, u.health, u.shield, u.weapon_cooldown)
                      for u in units)
    return {
        "loop": obs.game_loop, "seed": seed, "step": step, "dispatch": dispatch,
        "minerals": obs.player_common.minerals, "miners": sorted(miners),
        "retargeted": retargeted,
        "defenders": positions(defenders), "attackers": positions(attackers),
        "visible": positions([u for u in raw if u.alliance == 4 and u.display_type == 1]),
        "errors": sorted(set(errors)),
    }


def parse_fights(sc):
    """A concurrent drill owns the whole lobby. Each group has local offsets."""
    if "fights" not in sc:
        return []
    groups = sc["fights"]
    if not isinstance(groups, list) or not 1 <= len(groups) <= 5:
        raise ValueError("expected one to five fights")
    if len(groups) == 1:
        src = groups[0].get("source", {})
        if src.get("objective") != "protect_workers" and not src.get("drill_id"):
            raise ValueError("a single site requires a worker defense or original drill")
    if (sc.get("terrain", "open") != "open" or sc.get("scoring_mode", "combat") != "combat"
            or any(sc.get(k) for k in ("p1_units", "p2_units", "use_main_base", "use_p2_main_base",
                                       "p1_natural_units", "p2_natural_units", "p1_loaded_transports",
                                       "p2_loaded_transports", "focus_check", "p1_starter_buildings"))):
        raise ValueError("use only local forces for simultaneous open combat")
    out = []
    for index, group in enumerate(groups):
        legacy = bool(group.get("source", {}).get("drill_id"))
        home = group.get("source", {}).get("objective") == "protect_workers"
        if "worker_spawn" in group.get("source", {}):
            spawn = group["source"]["worker_spawn"]
            worker = {"Terran": "scv", "Protoss": "probe", "Zerg": "drone"}.get(sc.get("our_race"))
            production = index == 0 and sc.get("home_production") and sc.get("allow_macro")
            if (not (home or production) or not legacy or not worker or not isinstance(spawn, list)
                    or len(spawn) != 4 or spawn[0] != worker or type(spawn[1]) is not int
                    or not 1 <= spawn[1] <= 16
                    or any(type(v) not in (int, float) for v in spawn[2:])
                    or not math.hypot(*spawn[2:]) <= 9):
                raise ValueError("invalid mineral defense worker spawn")
        delay = group.get("source", {}).get("withdraw_after")
        advance = group.get("source", {}).get("advance_after", 0)
        if (type(advance) is not int or not 0 <= advance < sc.get("max_loops", DEFAULT_MAX_LOOPS)
                or (advance and (home or delay is not None))):
            raise ValueError("advance delay must be inside an open fight")
        if delay is not None and (not home or type(delay) is not int
                                  or not 0 < delay < sc["max_loops"]):
            raise ValueError("withdrawal must be during a worker raid")
        if home and (index != 0 or not sc.get("allow_macro")):
            raise ValueError("worker defense needs the first site and an active economy")
        sides = []
        for side in ("p1_units", "p2_units"):
            entries = _parse_unit_entries(group.get(side, []), sc["id"], side)
            if not entries and home and side == "p1_units":
                sides.append([])
                continue
            allowed = COMBAT_IDS - STRUCTURE_IDS - WORKER_IDS
            if not legacy:
                allowed -= PURE_UNARMED_IDS
            # A mineral-line approach can start farther out. The actual
            # spawn must still pass the spawn-radius check in ConcurrentFights.
            formation = group.get("source", {}).get("formation")
            staggered = formation in ("staggered", "concave")
            radius = 12 if formation == "concave" else 11 if legacy and home else 9 if legacy or staggered else 6
            if not any(UNIT_IDS[name] not in PURE_UNARMED_IDS for name, *_ in entries) or any(
                UNIT_IDS[name] not in allowed or n < 1
                or not math.hypot(dx, dy) <= radius
                for name, n, dx, dy in entries
            ):
                raise ValueError("each fight needs nearby combat units on both sides")
            sides.append(entries)
        pull = group.get("source", {}).get("pull_wounded")
        if pull is not None and (sc.get("home_workers") or
                                 sum(n for name, n, *_ in sides[1] if name == pull) < 2):
            raise ValueError("pursuit needs two matching enemies in an open fight")
        out.append((group.get("source", {}), *sides))
    return out


def fight_sites(terrain, count, home=None, *, formations=()):
    """Greedily spread fights across separate walkable areas, away from starts and mineral lines."""
    offsets = [(dx, dy) for dx in range(-7, 8) for dy in range(-4, 5)]
    near_res = getattr(terrain, "near_resource_blocker", None)

    def _build_candidates(center_clear: float, unit_clear: float) -> list[tuple[int, int]]:
        out: list[tuple[int, int]] = []
        for x in range(20, terrain.w - 19, 4):
            for y in range(18, terrain.h - 17, 4):
                if terrain.near_start(x, y, min_dist=26):
                    continue
                if near_res is not None and center_clear > 0.0 and near_res(x, y, min_dist=center_clear):
                    continue
                if not all(terrain.is_pathable(x + dx, y + dy, margin=10) for dx, dy in offsets):
                    continue
                if near_res is not None and unit_clear > 0.0 and any(
                    near_res(x + dx, y + dy, min_dist=unit_clear)
                    for dx in (-7, -4, 0, 4, 7)
                    for dy in (-4, 0, 4)
                ):
                    continue
                out.append((x, y))
        return out

    def _select_from(candidates: list[tuple[int, int]], unit_clear: float) -> list[tuple[float, float]] | None:
        selected = [(home.cx, home.cy)] if home else []
        mid = (terrain.w / 2, terrain.h / 2)
        for _ in range(count - len(selected)):
            def clearance(point):
                if not selected:
                    return -math.dist(point, mid)
                return min(math.dist(point, other) for other in selected)

            available = candidates
            if formations:
                src, own, enemy = formations[len(selected)]
                if src.get("formation") == "concave":
                    extra = {
                        (ix, iy)
                        for name, _, dx, dy in own + enemy
                        if UNIT_IDS[name] not in AIR_UNIT_IDS
                        for ix in range(math.floor(dx - 1.0), math.ceil(dx + 1.0) + 1)
                        for iy in range(math.floor(dy - 1.0), math.ceil(dy + 1.0) + 1)
                        if abs(ix) > 7 or abs(iy) > 4
                    }
                    available = [
                        (x, y)
                        for x, y in candidates
                        if all(terrain.is_pathable(x + dx, y + dy, margin=10) for dx, dy in extra)
                        and (
                            near_res is None
                            or unit_clear <= 0.0
                            or not any(near_res(x + dx, y + dy, min_dist=unit_clear) for dx, dy in extra)
                        )
                    ]
                elif src.get("drill_id") or src.get("formation") == "staggered":
                    extra = {
                        (round(dx), round(dy))
                        for name, _, dx, dy in own + enemy
                        if UNIT_IDS[name] not in AIR_UNIT_IDS
                        and (abs(dx) > 7 or abs(dy) > 4)
                    }
                    available = [
                        (x, y)
                        for x, y in candidates
                        if all(terrain.is_pathable(x + dx, y + dy, margin=10) for dx, dy in extra)
                    ]
            best = max(available, key=clearance, default=None)
            if best is None or (selected and clearance(best) < 36):
                return None
            selected.append(best)
        return selected

    tiers = (
        [(10.5, 2.5), (8.0, 2.0), (5.0, 1.5), (0.0, 0.0)]
        if near_res is not None
        else [(0.0, 0.0)]
    )
    selected = None
    for c_clr, u_clr in tiers:
        cands = _build_candidates(c_clr, u_clr)
        selected = _select_from(cands, u_clr)
        if selected is not None:
            break
    if selected is None:
        raise ValueError("map lacks separate walkable sites for all fights")
    sites = [ArenaSite("open", *xy) for xy in selected]
    if home:
        sites[0] = home
    return sites


def concurrent_fight_sites(spec, terrain, home):
    if worker_raid(spec) and home is None:
        raise ValueError("no home mineral line for defense")
    layout = spec.placement_prefix + spec.fights
    return fight_sites(terrain, len(layout), home, formations=layout)[len(spec.placement_prefix):]


def front_creep_tumors(spec, terrain, sites):
    for site, (_, own, enemy) in zip(sites, spec.fights, strict=True):
        for owner, entries in ((1, own), (2, enemy)):
            for name, count, dx, dy in entries:
                if name == "creep-tumor-burrowed":
                    pos = terrain.resolve_spawn_point(spec, name, dx, dy, site_override=site)
                    yield owner, count, pos


def drill_trade_value(spec, units):
    if spec.fights:
        units = [unit for unit in units if unit.unit_type not in STATIC_TRAP_IDS]
    return units_total_value(units)


HOME_PRODUCTION = {
    "Terran": {"supply-depot", "barracks", "factory", "starport"},
    "Protoss": {"pylon", "gateway", "cybernetics-core", "robotics-facility", "stargate"},
}


def valid_home_production(s):
    if not (isinstance(s.home_production, list) and s.fights and s.home_workers and s.allow_macro):
        return False
    for row in s.home_production:
        if not isinstance(row, list) or len(row) != 4:
            return False
        loop, name, dx, dy = row
        if (type(loop) is not int or not 0 < loop < s.max_loops or not isinstance(name, str)
                or name not in HOME_PRODUCTION.get(s.our_race, ())
                or any(type(n) not in (int, float) for n in (dx, dy))
                or not 4 <= math.hypot(dx, dy) <= 20):
            return False
    return True


class ConcurrentFights:
    """Score fixed starting groups using both players' own observations."""

    def __init__(self, spec, sites):
        self.spec = spec
        self.sites = sites
        self.centers = [(s.cx, s.cy) for s in sites]
        self.teams = []
        self.rows = []
        self.previous = {}
        self.errors = set()
        self.peak = 0
        self.macro = {"accepted": []} if spec.home_workers else {}
        self.arrivals = sorted(getattr(spec, "home_production", ()), key=lambda r: r[0])
        if self.arrivals:
            self.macro["structures"] = []
        self.raid = worker_raid(spec)
        self.worker_count = spec.fights[0][0].get("worker_spawn", [None, 8])[1]
        self.withdraw_after = spec.fights[0][0].get("withdraw_after") if self.raid else None
        self.paused_at_clear = set()
        self.cooldowns = {}
        self.fired = set()
        self.workers = set()
        self.start_loop = None
        self.off_site_since: dict[int, int] = {}
        self.enemy_off_site_since: dict[int, int] = {}

    def production_arrivals(self, elapsed, home, units, site=None):
        """Schedule once at the first step past the deadline. Track actual tags on later steps."""
        rows = self.macro["structures"]
        used = {row["tag"] for row in rows if "tag" in row}
        own = {u.tag: u for u in units if u.alliance == 1}
        for row in rows:
            if "tag" not in row:
                def distance(u):
                    return math.dist(row["requested_xy"], (u.pos.x, u.pos.y))
                u = min((u for u in own.values() if u.unit_type == UNIT_IDS[row["name"]]
                         and u.tag not in used and u.tag not in row["existing"]),
                        key=distance, default=None)
                if u is None or distance(u) > 2:
                    self.errors.add(f"missing scheduled {row['name']} near {row['requested_xy']}")
                    continue
                used.add(u.tag)
                row.update(tag=u.tag, seen=elapsed, xy=[u.pos.x, u.pos.y])
                del row["existing"]
            u = own.get(row["tag"])
            if u and u.orders and "first_order" not in row:
                row.update(first_order=elapsed, ability=u.orders[0].ability_id,
                           wait_loops=elapsed - row["seen"])
        due = []
        while self.arrivals and self.arrivals[0][0] <= elapsed:
            loop, name, dx, dy = self.arrivals.pop(0)
            # Face the production rows away from the mineral line. Rotate by
            # quarter turns to preserve the SC2 building placement grid.
            if site:
                if abs(site.ux) > abs(site.uy):
                    dx, dy = (dy, -dx) if site.ux > 0 else (-dy, dx)
                elif site.uy < 0:
                    dx, dy = -dx, -dy
            x, y = home[0] + dx, home[1] + dy
            rows.append(dict(name=name, requested_xy=[x, y], scheduled=loop, spawned=elapsed,
                             existing=[u.tag for u in own.values() if u.unit_type == UNIT_IDS[name]]))
            due.append((UNIT_IDS[name], x, y))
        return due

    def nearest(self, u):
        p = (u.pos.x, u.pos.y)
        return min(range(len(self.centers)), key=lambda i: math.dist(p, self.centers[i]))

    def starting_survivors(self, units):
        """Keep new buildings and trained units out of the starting army's trade."""
        survivors = []
        for u in units:
            cargo = getattr(u, "passengers", ())
            # A starting fighter may be in a bunker built during the drill.
            # Flatten cargo once without changing the live observation.
            survivors.extend(p for p in cargo if p.tag in self.starting_tags)
            if u.tag in self.starting_tags:
                if cargo:
                    u = copy.deepcopy(u)
                    del u.passengers[:]
                survivors.append(u)
        return survivors

    def start(self, ours, theirs, loop, raw=()):
        self.start_loop = loop
        self.starting_tags = {u.tag for u in ours}
        workers = []
        if self.raid:
            workers = [u for u in raw if u.alliance == 1 and u.unit_type in WORKER_IDS]
            self.workers = {u.tag for u in workers}
            halls = [u.tag for u in raw if u.alliance == 1 and u.unit_type in TOWNHALL_IDS
                     and math.dist((u.pos.x, u.pos.y), self.centers[0]) <= 1]
            if len(halls) != 1:
                self.errors.add("missing original town hall at raid site")
            self.home_tag = halls[0] if halls else None
            self.macro["home_destroyed"] = False
            self.macro["mining_start"] = sum(
                bool(w.orders) and w.orders[0].ability_id in ACTIVE_MINING_ORDERS for w in workers
            )
            if self.macro["mining_start"] != self.worker_count:
                self.errors.add("workers must be gathering before the raid")
            if len(self.workers) != self.worker_count or any(
                math.dist((w.pos.x, w.pos.y), self.centers[0]) > 11 for w in workers
            ):
                self.errors.add("missing worker cohort at raid site")
            ours = [u for u in ours if u.tag not in self.workers]
        for i, (source, own, enemy) in enumerate(self.spec.fights):
            teams = []
            row = {"site": self.centers[i], "source": source, "orders": 0,
                   "first_order": None, "first_damage": None, "last_damage": None,
                   "local_orders": 0, "first_local_order": None, "shared_orders": 0,
                   "distant_moves": 0, "distant_attack_moves": 0,
                   "result": "unresolved", "positions": [], "starting_tags": []}
            if source.get("expected_abilities"):
                row["accepted_abilities"] = {}
                row["first_ability_loops"] = {}
            for side, units, plan in (("ours", ours, own), ("enemy", theirs, enemy)):
                local = [u for u in units if self.nearest(u) == i]
                expected = Counter(UNIT_IDS[name] for name, n, *_ in plan for _ in range(n))
                max_spawn_r = 14 if (source.get("formation") == "concave" or getattr(self.spec, "disperse_spawns", False)) else 11
                if Counter(u.unit_type for u in local) != expected or any(
                    math.dist((u.pos.x, u.pos.y), self.centers[i]) > max_spawn_r for u in local
                ):
                    self.errors.add(f"fight {i+1} {side} spawn mismatch")
                static = [u for u in local if u.unit_type in STATIC_TRAP_IDS]
                placed = [(u.unit_type, u.pos.x, u.pos.y, u.tag) for u in static]
                if placed:
                    row.setdefault("static_support", [[], []])[len(teams)] = sorted(placed)
                site = self.sites[i]
                available = static.copy()
                for name, count, dx, dy in plan:
                    uid = UNIT_IDS[name]
                    if uid not in STATIC_TRAP_IDS:
                        continue
                    x = site.cx + dx * site.ux + dy * site.px
                    y = site.cy + dx * site.uy + dy * site.py
                    for _ in range(count):
                        match = min((u for u in available if u.unit_type == uid),
                                    key=lambda u: math.dist((x, y), (u.pos.x, u.pos.y)), default=None)
                        if match is None or math.dist((x, y), (match.pos.x, match.pos.y)) > 1.5:
                            self.errors.add(f"fight {i+1} {side} static support displaced")
                        if match is not None:
                            available.remove(match)
                local = [u for u in local if u.unit_type not in STATIC_TRAP_IDS]
                if i == 0 and side == "ours":
                    local.extend(workers)
                for u in local:
                    self.cooldowns[u.tag] = u.weapon_cooldown
                    self.previous[u.tag] = u.health + u.shield
                row[side + "_hp_drop"] = 0.0
                row[side + "_first_hp_drop"] = None
                row[side + "_late_hp_drop"] = 0.0
                row[side + "_resets"] = 0
                row[side + "_shooters"] = 0
                row[side + "_first_reset"] = None
                teams.append({u.tag for u in local})
                starters = sorted((u.unit_type, u.pos.x, u.pos.y, u.tag) for u in local)
                row["positions"].append([u[:3] for u in starters])
                row["starting_tags"].append([u[3] for u in starters])
                row[side + "_start"] = units_total_value(local)
            self.teams.append(teams)
            self.rows.append(row)

    def orders(self, army, visible, loop, home):
        retreat = (self.withdraw_after is not None and self.start_loop is not None
                   and loop - self.start_loop >= self.withdraw_after)
        for group, tag, xy in self.attacks(army, visible):
            row = self.rows[self.centers.index(xy)]
            advance = row["source"].get("advance_after", 0)
            if advance:
                # Idle units can still auto-acquire nearby enemies.
                if loop - self.start_loop < advance:
                    continue
                row.setdefault("advance_order", loop - self.start_loop)
            target = row["source"].get("pull_wounded")
            if target:
                if "pull_tag" not in row:
                    live = [u for u in army if u.tag in group and u.unit_type == UNIT_IDS[target]]
                    if len(live) >= 2:
                        hurt = min(live, key=lambda u: u.health + u.shield)
                        if hurt.health + hurt.shield < hurt.health_max:
                            row["pull_tag"] = hurt.tag
                            row["pull_order"] = loop - self.start_loop
                if row.get("pull_tag") in group:
                    # P2 spawns to the right. Stay inside the site scoring radius.
                    group.remove(row["pull_tag"])
                    yield 16, [row["pull_tag"]], None, (xy[0] + 10, xy[1])
                    if not group:
                        continue
            if retreat and group[0] in self.teams[0][1]:
                if home is None:
                    self.errors.add("missing raider retreat destination")
                    continue
                self.macro.setdefault("withdraw_order", loop - self.start_loop)
                yield 16, group, None, home
            else:
                yield 23, group, tag, xy

    def attacks(self, army, visible):
        for i, (own, enemy) in enumerate(self.teams):
            group = [u.tag for u in army if u.tag in enemy]
            if not group or self.rows[i]["result"] != "unresolved":
                continue
            targets = [u for u in visible if u.tag in own
                       and math.dist((u.pos.x, u.pos.y), self.centers[i]) <= 12]
            if self.raid and i == 0:
                targets = [u for u in targets if u.tag in self.workers] or targets
            target = min(targets, key=lambda u: u.health + u.shield, default=None)
            yield group, target.tag if target else None, self.centers[i]

    def command(self, cmd, loop, shroud_id=4111):
        if self.start_loop is None:
            return
        elapsed = loop - self.start_loop
        issued = set(cmd.unit_tags)
        shared = sum(not team.isdisjoint(issued) for team, _ in self.teams) > 1
        for (own, enemy), row in zip(self.teams, self.rows):
            if row["result"] == "unresolved" and not own.isdisjoint(issued):
                # The proxy passes only accepted orders. Attribute them by actor,
                # even when several sites share one command.
                if cmd.ability_id in wire_abilities(row["source"].get("expected_abilities", ()), shroud_id):
                    counts = row["accepted_abilities"]
                    key = str(4111 if cmd.ability_id == shroud_id else cmd.ability_id)
                    counts[key] = counts.get(key, 0) + len(issued & own)
                    row["first_ability_loops"].setdefault(key, elapsed)
                row["shared_orders"] += int(shared)
                target = cmd.WhichOneof("target")
                point = cmd.target_world_space_pos if target == "target_world_space_pos" else None
                if ((point is not None and math.dist((point.x, point.y), row["site"]) <= 12)
                        or (target == "target_unit_tag" and cmd.target_unit_tag in enemy)):
                    row["local_orders"] += 1
                    if row["first_local_order"] is None:
                        row["first_local_order"] = elapsed
                elif point is not None:
                    if cmd.ability_id == 16:
                        row["distant_moves"] += 1
                    elif cmd.ability_id in (23, 3674):
                        row["distant_attack_moves"] += 1
                row["orders"] += 1
                if row["first_order"] is None:
                    row["first_order"] = elapsed
        if self.spec.allow_macro and cmd.ability_id in MACRO_ALL_ABILITY_IDS:
            self.macro["accepted"].append([elapsed, cmd.ability_id])

    def observe_recovery(self, elapsed, starters, theirs, minerals):
        # Use both clients for scoring only. A return of any hostile force
        # interrupts the window, even if the original raiders were eliminated.
        m = self.macro
        if any(math.dist(self.centers[0], (u.pos.x, u.pos.y)) <= 15 for u in theirs):
            m.pop("clear_loop", None)
            m.pop("minerals_at_clear", None)
            for key in ("paused_at_clear", "resumed_end", "mined_after_clear", "first_resume"):
                m.pop(key, None)
            return
        gathering = {w.tag for w in starters if w.orders and w.orders[0].ability_id in ACTIVE_MINING_ORDERS}
        if "clear_loop" not in m:
            m["clear_loop"] = elapsed
            m["minerals_at_clear"] = minerals
            self.paused_at_clear = {w.tag for w in starters} - gathering
            m["paused_at_clear"] = len(self.paused_at_clear)
        m["resumed_end"] = len(self.paused_at_clear & gathering)
        m["mined_after_clear"] = minerals - m["minerals_at_clear"]
        if m["resumed_end"]:
            m.setdefault("first_resume", elapsed - m["clear_loop"])

    def observe(self, ours, theirs, obs):
        elapsed = obs.game_loop - self.start_loop
        live = {u.tag: u for u in ours + theirs}
        if self.raid:
            starters = [u for u in obs.raw_data.units if u.alliance == 1
                        and u.tag in self.workers and u.unit_type in WORKER_IDS]
            # A lifted or morphed town hall keeps its tag. Only credit a death event.
            if self.home_tag in obs.raw_data.event.dead_units:
                self.macro["home_destroyed"] = True
                self.macro.setdefault("home_loss_observed", elapsed)
            live.update((u.tag, u) for u in starters)
            self.observe_recovery(elapsed, starters, theirs, obs.score.score_details.collected_minerals)
            self.macro["original_workers_end"] = len(starters)
            self.macro["original_mining_end"] = sum(
                bool(w.orders) and w.orders[0].ability_id in ACTIVE_MINING_ORDERS for w in starters
            )
            if len(starters) < len(self.workers):
                self.macro.setdefault("first_worker_missing", elapsed)
        hp = {tag: u.health + u.shield for tag, u in live.items()}
        for i, ((own, enemy), row) in enumerate(zip(self.teams, self.rows)):
            # Lock On and spells can hurt a group without a weapon reset.
            # Count visible health plus shield drops between samples. A missing
            # tag is not a damage measurement. Replay tracking scores deaths.
            late = row["result"] != "unresolved"
            for side, tags in (("ours", own), ("enemy", enemy)):
                drop = sum(max(0, self.previous[t] - hp[t]) for t in tags
                           if t in hp and t in self.previous)
                row[side + ("_late_hp_drop" if late else "_hp_drop")] += drop
                if drop and not late and row[side + "_first_hp_drop"] is None:
                    row[side + "_first_hp_drop"] = elapsed
            if late:
                continue
            if any(hp.get(t, 0) < self.previous.get(t, 0) for t in own | enemy):
                if row["first_damage"] is None:
                    row["first_damage"] = elapsed
                row["last_damage"] = elapsed
            for side, tags in (("ours", own), ("enemy", enemy)):
                units = [live[t] for t in tags if t in live]
                # Score weapons independently from commands. Attack-move can
                # fire locally even when its destination is another fight.
                for u in units:
                    previous = self.cooldowns.get(u.tag)
                    if (previous is not None and u.weapon_cooldown > previous
                            and math.dist((u.pos.x, u.pos.y), row["site"]) <= 12):
                        row[side + "_resets"] += 1
                        if row[side + "_first_reset"] is None:
                            row[side + "_first_reset"] = elapsed
                        if u.tag not in self.fired:
                            self.fired.add(u.tag)
                            row[side + "_shooters"] += 1
                # Support contributes to value traded but cannot hold a fight alone.
                fighters = [u for u in units if u.unit_type not in PURE_UNARMED_IDS]
                row[side + "_alive"] = len(fighters)
                row[side + "_support"] = len(units) - len(fighters)
                row[side + "_lost"] = row[side + "_start"] - units_total_value(units)
                row[side + "_on_site"] = sum(
                    math.dist((u.pos.x, u.pos.y), self.centers[i]) <= 12 for u in fighters
                )
            if self.raid and i == 0:
                # Evacuation is allowed. Track original workers even after the raiders die.
                if not self.macro["original_workers_end"] or not row["enemy_alive"]:
                    row.update(end_loop=elapsed, reason="raid ended",
                               result="win" if self.macro["original_workers_end"] else "loss")
                continue
            if not row["ours_alive"] or not row["enemy_alive"]:
                row["end_loop"] = elapsed
                row["result"] = "win" if row["ours_alive"] else "loss" if row["enemy_alive"] else "draw"
                row["reason"] = "elimination"
            elif not row["ours_on_site"] and row["enemy_on_site"]:
                self.enemy_off_site_since.pop(i, None)
                grace = int(getattr(self.spec, "concede_grace_loops", 0) or 0)
                if not getattr(self.spec, "allow_disengage", False):
                    if grace <= 0:
                        row.update(end_loop=elapsed, result="loss", reason="position conceded")
                    else:
                        since = self.off_site_since.setdefault(i, elapsed)
                        if elapsed - since >= grace:
                            row.update(end_loop=elapsed, result="loss", reason="position conceded")
                else:
                    # D8: allow short tactical kiting/retreats, but concede the front after
                    # sustained continuous absence off-site with no combat engagement.
                    disengage_limit = max(2 * grace, 336)
                    if row.get("last_damage") == elapsed:
                        self.off_site_since[i] = elapsed
                    else:
                        since = self.off_site_since.setdefault(i, elapsed)
                        if elapsed - since >= disengage_limit:
                            row.update(end_loop=elapsed, result="loss", reason="position abandoned")
            elif not row["enemy_on_site"] and row["ours_on_site"]:
                self.off_site_since.pop(i, None)
                if getattr(self.spec, "allow_disengage", False):
                    grace = int(getattr(self.spec, "concede_grace_loops", 0) or 0)
                    disengage_limit = max(2 * grace, 336)
                    if row.get("last_damage") == elapsed:
                        self.enemy_off_site_since[i] = elapsed
                    else:
                        since = self.enemy_off_site_since.setdefault(i, elapsed)
                        if elapsed - since >= disengage_limit:
                            row.update(end_loop=elapsed, result="win", reason="enemy position abandoned")
            else:
                self.off_site_since.pop(i, None)
                self.enemy_off_site_since.pop(i, None)
        self.previous = hp
        self.cooldowns = {t: u.weapon_cooldown for t,u in live.items()}
        # One 22-loop window of observed damage. Spawns alone do not count.
        active = sum(r["last_damage"] is not None and elapsed - r["last_damage"] <= 22 for r in self.rows)
        self.peak = max(self.peak, active)
        if self.spec.home_workers:
            workers = [u for u in obs.raw_data.units if u.alliance == 1 and u.unit_type in WORKER_IDS]
            if self.macro.setdefault("workers_start", len(workers)) != self.worker_count:
                self.errors.add("missing home workers")
            self.macro["workers_end"] = len(workers)
            self.macro["mining_end"] = sum(bool(w.orders) and w.orders[0].ability_id in ACTIVE_MINING_ORDERS
                                           for w in workers)
            mined = obs.score.score_details.collected_minerals
            self.macro["mined"] = mined - self.macro.setdefault("minerals_start", mined)
            if all(r["result"] != "unresolved" for r in self.rows):
                self.macro.setdefault("combat_end", elapsed)
                self.macro.setdefault("mined_by_combat_end", self.macro["mined"])
                self.macro.setdefault("workers_at_combat_end", len(workers))

    def report(self, end_reason=None):
        if self.arrivals or any("tag" not in row for row in self.macro.get("structures", ())):
            self.errors.add("production schedule incomplete")
        if not self.rows:
            self.errors.add("no starting observations")
        rows = self.rows
        if self.raid and rows and (end_reason == "sc2_game_defeat" or self.macro.get("home_destroyed")):
            # SC2 can end the raid before the last economy observation.
            # Preserve distant results even when the home objective fails.
            reason = "town hall destroyed" if self.macro.get("home_destroyed") else end_reason
            rows = [dict(rows[0], result="loss", reason=reason), *rows[1:]]
        fronts_won = sum(1 for r in rows if r.get("result") == "win")
        fronts_lost = sum(1 for r in rows if r.get("result") == "loss")
        fronts_unresolved = sum(1 for r in rows if r.get("result") == "unresolved")
        return {
            "valid": not self.errors,
            "errors": sorted(self.errors),
            "fights": rows,
            "peak_damage_fronts_22_loops": self.peak,
            "macro": self.macro,
            "all_won": not self.errors and all(r["result"] == "win" for r in rows),
            "fronts_won": fronts_won,
            "fronts_lost": fronts_lost,
            "fronts_unresolved": fronts_unresolved,
        }


def evaluate_multifront_verdict(
    report: dict[str, Any],
    p1_tag: str,
    p2_tag: str,
    p1_lost: float,
    p2_lost: float,
) -> tuple[str, str]:
    """Score multi-front duels symmetrically so a single fleeing unit never forces a Draw on a blowout."""
    if not report.get("valid"):
        return "Draw", "invalid_setup"
    rows = report.get("fights") or []
    if not rows:
        return "Draw", "invalid_setup"
    wins = sum(1 for r in rows if r.get("result") == "win")
    losses = sum(1 for r in rows if r.get("result") == "loss")
    if report.get("all_won"):
        return p1_tag, "all_fronts"
    if losses == len(rows):
        return p2_tag, "all_fronts"
    net_trade = float(p2_lost) - float(p1_lost)
    scale = max(float(p1_lost), float(p2_lost), 1.0)
    margin = max(100.0, 0.15 * scale)
    if (p1_lost + p2_lost) > 0.0 and abs(net_trade) >= margin:
        return (p1_tag if net_trade > 0.0 else p2_tag), "fronts_trade"
    if wins != losses:
        return (p1_tag if wins > losses else p2_tag), "fronts_majority"
    return "Draw", "fronts_draw"


class TwoBaseDefense:
    """Keep worker cohorts and attacker assignments fixed through evacuations."""

    def __init__(self, main, natural, patches):
        self.centers = {"main": main, "natural": natural}
        self.patches = patches
        self.valid = False
        self.errors = []
        self.setup = {}
        self.cohorts = {}
        self.dispatch = {}
        self.release_facing = {}
        self.empty_workers = set()
        self.local_miners = {key: set() for key in self.centers}
        self.transfer_pickups = {key: {} for key in self.centers}
        self.cargo = {}
        self.last_income_sample = None
        self.delivery_samples = 0
        self.deposits = {key: {"local": {}, "transfer": {}} for key in self.centers}
        self.moving_workers = set()
        self.open_pauses = {}
        self.worker_pauses = {key: [] for key in self.centers}
        self.scout_xy = None
        self.hall_tags = {}
        self.hall_history = {}
        self.guard_lines = {}
        self.cooldowns = {}
        self.resets = Counter()
        self.first_reset = {}
        self.assignment = {}
        self.withdraw = None
        self.hall_focus = None
        self.target_counts = {key: Counter() for key in self.centers}
        self.intervals = []
        self.accepted = Counter()
        self.orders = Counter()
        self.active = Counter()
        self.windows = {}
        self.samples = 0

    @classmethod
    def locate(cls, terrain, obs, home, main_patches):
        if not terrain or not home or not main_patches:
            return None
        site = terrain.sites.get("natural-expand")
        if not site or site.terrain != "natural-expand":
            return None
        _, patches = extract_main_mineral_info(obs.raw_data.units, (site.cx, site.cy))
        if len(patches) < 6 or set(patches) & set(main_patches):
            return None

        def near_line(x, y):
            # Leave room for the 5x5 hall and the mining lane.
            return all(math.dist((x, y), p) >= 6 for p in patches)

        xy = terrain.snap_buildable_footprint(site.cx, site.cy, 5, accepts=near_line)
        if not near_line(*xy) or any(math.dist(xy, p) >= math.dist(home, p) for p in patches):
            return None
        if any(math.dist(home, p) >= math.dist(xy, p) for p in main_patches):
            return None
        return cls(home, xy, {"main": main_patches, "natural": patches})

    def place_scout(self, terrain, raw):
        # Stay outside both bases. A depot on top of a patch gets displaced
        # by SC2 even when the underlying terrain is buildable.
        minerals = [(u.pos.x, u.pos.y) for u in raw if u.unit_type in MINERAL_IDS]
        distant = [p for p in minerals if all(math.dist(p, xy) > 25 for xy in self.centers.values())]
        if not distant:
            return None
        patch = min(distant, key=lambda p: (math.dist(p, self.centers["main"]), p))
        # Put the depot outside the mineral arc. Snapping toward the
        # middle of the line can occupy the Command Center landing pad.
        line = [p for p in minerals if math.dist(p, patch) <= 10]
        if len(line) < 6:
            return None
        mx, my = (sum(axis) / len(line) for axis in zip(*line))
        dx, dy = patch[0] - mx, patch[1] - my
        self.scout_xy = terrain.snap_buildable_footprint(
            *patch, 2, avoid=[(x, y, 3.5) for x, y in minerals], max_rad=7,
            accepts=lambda x, y: (x - patch[0]) * dx + (y - patch[1]) * dy > 0)
        return self.scout_xy

    def other_worker_losses(self, seen, alive):
        # Production can add SCVs to either line after both cohorts are fixed.
        return len((seen - alive).difference(*self.cohorts.values()))

    def observe_halls(self, raw, dead, elapsed):
        if not self.hall_tags:
            return
        by_tag = {u.tag: u for u in raw if u.tag in self.hall_tags}
        for tag, key in self.hall_tags.items():
            history = self.hall_history[key]
            u = by_tag.get(tag)
            if tag in dead:
                state = "destroyed"
            elif u is None:
                if history and history[-1]["state"] == "destroyed":
                    continue
                state = "missing"
            else:
                state = "flying" if u.is_flying else "grounded"
            if not history or history[-1]["state"] != state:
                event = {"loop": elapsed, "state": state}
                if u is not None:
                    event.update(x=u.pos.x, y=u.pos.y, hp=u.health)
                history.append(event)

    def nearest(self, unit):
        return min(self.centers, key=lambda k: math.dist(self.centers[k], (unit.pos.x, unit.pos.y)))

    def start(self, scen, ours, theirs, raw, dummy, loop=None, seed=None, map_name=None):
        self.errors = [] if dummy else ["missing current attacker observation"]
        self.hall_focus = scen.p2_hall_focus_loops
        if scen.two_base_setup_loop and (loop is None or loop < scen.two_base_setup_loop):
            self.errors.append("two-base setup started early")
        if scen.scout_depot:
            depots = [u for u in ours if u.unit_type == UNIT_IDS["supply-depot"]]
            if (not self.scout_xy or len(depots) != 1 or
                    math.dist((depots[0].pos.x, depots[0].pos.y), self.scout_xy) >= 1):
                self.errors.append("scout depot misplaced")
            elif not any(u.unit_type in MINERAL_IDS and u.mineral_contents > 0
                         and math.dist((u.pos.x, u.pos.y), self.scout_xy) < 10 for u in raw):
                self.errors.append("no visible minerals at scout depot")
            else:
                ours = [u for u in ours if u.tag != depots[0].tag]
        for key, own, enemy in (("main", scen.p1_units, scen.p2_units),
                                ("natural", scen.p1_natural_units, scen.p2_natural_units)):
            center = self.centers[key]
            defenders = [u for u in ours if self.nearest(u) == key]
            attackers = [u for u in theirs if self.nearest(u) == key]
            workers = [u for u in defenders if u.unit_type in WORKER_IDS]
            if any(u.unit_type == UNIT_IDS["shield-battery"] and not u.is_powered for u in defenders):
                self.errors.append(f"{key} Battery unpowered")
            # SC2 can vary starting angles even in seeded lobbies. Keep
            # them as observations alongside the outcome. Compare by
            # location and type since tags change when a lobby restarts.
            self.release_facing[key] = [
                angle for roster in (defenders, attackers)
                for _, _, _, angle in sorted(
                    (u.unit_type, u.pos.x, u.pos.y, u.facing)
                    for u in roster if u.unit_type not in STRUCTURE_IDS
                )
            ]
            self.cohorts[key] = {u.tag for u in workers}
            for u in defenders:
                if u.unit_type not in WORKER_IDS | STRUCTURE_IDS:
                    self.guard_lines[u.tag] = key
                    self.cooldowns[u.tag] = u.weapon_cooldown
            self.assignment.update((u.tag, key) for u in attackers)
            self.setup[key] = {
                "xy": center, "workers": len(workers), "attackers": len(attackers),
                "defenders": sum(u.unit_type not in WORKER_IDS | STRUCTURE_IDS for u in defenders),
                "positions": sorted((u.unit_type, u.pos.x, u.pos.y)
                                    for u in defenders + attackers if u.unit_type not in WORKER_IDS),
            }
            if loop is not None:
                expected = sum(n for name, n, *_ in own if UNIT_IDS[name] in WORKER_IDS)
                line = mining_line_counts(raw, loop, center, expected, self.cohorts[key])
                self.setup[key]["mining_line"] = line
                if not line["all_mining"]:
                    self.errors.append(f"{key} only {line['mining']} of {expected} workers mining locally")
            hall = next((u for u in raw if u.alliance == 1 and u.unit_type in TOWNHALL_IDS
                         and math.dist(center, (u.pos.x, u.pos.y)) < 1), None)
            if hall is None:
                self.errors.append(f"{key} town hall missing")
            elif scen.scout_depot or scen.id.startswith("sc2-def-shelter-") or self.hall_focus is not None:
                if scen.scout_depot:
                    self.setup[key]["scout_depot"] = self.scout_xy
                elif self.hall_focus is not None:
                    self.setup[key].update(hall_focus_loops=self.hall_focus, setup_loop=scen.two_base_setup_loop,
                                           fight_loops=scen.max_loops)
                elif key == "natural":
                    self.setup[key]["shelter"] = True
                self.hall_tags[hall.tag] = key
                self.hall_history[key] = []
            for label, units, entries in (("allies", defenders, own), ("attackers", attackers, enemy)):
                expected = Counter(UNIT_IDS[name] for name, n, *_ in entries for _ in range(n))
                if Counter(u.unit_type for u in units) != expected:
                    self.errors.append(f"{key} {label} differ from plan")
            if loop is None and not all(u.orders and u.orders[0].ability_id in ACTIVE_MINING_ORDERS for u in workers):
                self.errors.append(f"{key} no mining orders")
        # Worker displacement changes the first volley even at identical
        # start loops. Match order targets by map position across lobbies.
        targets = {u.tag: (u.pos.x, u.pos.y) for u in raw
                   if u.unit_type in MINERAL_IDS or u.unit_type in TOWNHALL_IDS}
        patch_tags = {u.tag for u in raw if u.unit_type in MINERAL_IDS}
        for key, cohort in self.cohorts.items():
            if loop is not None and key not in self.dispatch:
                self.errors.append(f"{key} missing worker dispatch")
            if key in self.dispatch:
                issued, requested = self.dispatch[key]
                if set(requested) != cohort or any(tag not in patch_tags for *_, tag in requested.values()):
                    self.errors.append(f"{key} incomplete worker dispatch")
                else:
                    self.setup[key]["dispatch"] = {
                        "loop": issued,
                        "orders": sorted((kind, x, y, targets[tag]) for kind, x, y, tag in requested.values()),
                        "retargeted": sum(
                            w.orders[0].target_unit_tag != requested[w.tag][-1]
                            for w in ours if w.tag in cohort and w.orders and w.orders[0].target_unit_tag in patch_tags
                        ),
                    }
            self.setup[key]["miners"] = sorted(
                (w.unit_type, w.pos.x, w.pos.y, w.orders[0].ability_id if w.orders else 0,
                 targets.get(getattr(w.orders[0], "target_unit_tag", 0), ()) if w.orders else ())
                for w in ours if w.tag in cohort
            )
        self.observe_halls(raw, (), 0)
        self.valid = not self.errors
        self.limit = scen.max_loops
        self.withdraw = scen.p2_natural_withdraw
        if self.withdraw:
            self.setup["natural"].update(start_loop=loop, seed=seed, map=map_name)
            # A worker can already be walking to the other base while
            # its active order says Gather beside this mineral line.
            patches = {xy: key for key, points in self.patches.items() for xy in points}
            self.mining_targets = {}
            for u in raw:
                xy = (u.pos.x, u.pos.y)
                if u.unit_type in MINERAL_IDS and xy in patches:
                    self.mining_targets[u.tag] = patches[xy]
                elif u.unit_type in TOWNHALL_IDS and u.alliance == 1:
                    self.mining_targets[u.tag] = self.nearest(u)
            site = build_site_from_mineral_positions(self.centers["natural"], self.patches["natural"])
            self.destination = (site.cx + 24 * site.ux, site.cy + 24 * site.uy)

    def phase(self, key, elapsed):
        if not self.withdraw or key != "natural" or elapsed < self.withdraw[0]:
            return "attack"
        return "withdraw" if elapsed < self.withdraw[1] or self.withdraw[1] == self.limit else "return"

    def evidence(self, raw, workers, elapsed, minerals):
        """Record the defender's view. Moving beyond vision does not prove withdrawal."""
        if not self.withdraw:
            return
        center = self.centers["natural"]
        visible = [u for u in raw if u.alliance == 4 and u.display_type == 1
                   and self.assignment.get(u.tag) == "natural"]
        cohort = [w for w in workers if w.tag in self.cohorts["natural"]]
        def near(w, site):
            return math.dist(self.centers[site], (w.pos.x, w.pos.y)) <= 11
        local = [w for w in cohort if near(w, "natural")]
        at_main = [w for w in cohort if near(w, "main")]
        mining = {w.tag for w in workers if w.orders and w.orders[0].ability_id in ACTIVE_MINING_ORDERS}
        destinations = Counter(
            self.mining_targets.get(getattr(w.orders[0], "target_unit_tag", 0), "unknown")
            for w in local if w.tag in mining
        )
        self.intervals.append({
            "loop": elapsed, "visible": len(visible),
            "target_natural": destinations["natural"],
            "target_main": destinations["main"],
            "target_unknown": destinations["unknown"],
            "workers": len(cohort), "local_workers": len(local),
            "at_main": len(at_main),
            "mining_at_main": sum(w.tag in mining for w in at_main),
            "cohort_mining": sum(w.tag in mining for w in cohort),
            "incoming_mining": sum(w.tag in mining and w.tag in self.cohorts["main"] and near(w, "natural")
                                   for w in workers),
            "nearest": min((math.dist(center, (u.pos.x, u.pos.y)) for u in visible), default=None),
            "local_mining": sum(w.tag in mining for w in local),
            "minerals": minerals,
        })

    def focus_hall(self, elapsed):
        # A last observation can arrive one step beyond the fight clock.
        return self.hall_focus is not None and (self.hall_focus == self.limit or elapsed < self.hall_focus)

    def attacks(self, army, visible, elapsed=0):
        """Choose targets only from the attacking player's current view."""
        for key, center in self.centers.items():
            group = [u for u in army if self.assignment.get(u.tag) == key]
            if not group:
                continue
            if self.focus_hall(elapsed):
                hall = next((u.tag for u in visible if u.unit_type in TOWNHALL_IDS
                             and math.dist(center, (u.pos.x, u.pos.y)) < 1), None)
                yield key, [u.tag for u in group], hall, center
                continue
            workers = [u for u in visible if u.unit_type in WORKER_IDS
                       and self.nearest(u) == key
                       and math.dist(center, (u.pos.x, u.pos.y)) <= 12]
            target = min(workers, key=lambda w: min(
                math.hypot(w.pos.x - u.pos.x, w.pos.y - u.pos.y) for u in group
            ), default=None)
            yield key, [u.tag for u in group], target.tag if target else None, self.patches[key][0]

    def accepted_attack(self, key, tag, elapsed):
        phase = self.phase(key, elapsed)
        if key == "natural":
            self.accepted[phase] += 1
        if phase == "withdraw":
            return
        self.orders[key] += 1
        self.setup[key].setdefault("first_attack_loop", elapsed)
        if self.hall_focus is not None:
            # After the switch a successful evacuation can leave no worker
            # visible. Keep those runs and distinguish the search orders.
            if self.focus_hall(elapsed):
                target = "hall" if tag else "approach"
            else:
                target = "worker" if tag else "search"
            self.target_counts[key][target] += 1

    def accepted_rival_command(self, cmd, elapsed, visible):
        """Credit accepted live pressure on the intended line using the rival's view."""
        target_kind = cmd.WhichOneof("target")
        target = None
        if target_kind == "target_unit_tag":
            target = visible.get(cmd.target_unit_tag)
            if target is None:
                return
            xy = (target.pos.x, target.pos.y)
        elif target_kind == "target_world_space_pos":
            xy = (cmd.target_world_space_pos.x, cmd.target_world_space_pos.y)
        else:
            return

        groups = {self.assignment[tag] for tag in cmd.unit_tags if tag in self.assignment}
        for key in groups:
            phase = self.phase(key, elapsed)
            if cmd.ability_id in (16, 3794) and phase == "withdraw":
                if target is None and math.dist(xy, self.destination) <= 5:
                    self.accepted["withdraw"] += 1
                continue
            if cmd.ability_id not in (23, 3674):
                continue
            if math.dist(xy, self.centers[key]) > 12:
                continue
            if key != min(self.centers, key=lambda site: math.dist(xy, self.centers[site])):
                continue

            self.orders[key] += 1
            self.setup[key].setdefault("first_attack_loop", elapsed)
            if key == "natural" and phase != "withdraw":
                self.accepted[phase] += 1
            if self.hall_focus is not None:
                if target is not None and target.unit_type in TOWNHALL_IDS:
                    label = "hall"
                elif target is not None and target.unit_type in WORKER_IDS:
                    label = "worker"
                elif target is not None:
                    label = "other"
                else:
                    label = "approach" if self.focus_hall(elapsed) else "search"
                self.target_counts[key][label] += 1

    def observe_worker_pause(self, key, tag, worker, elapsed):
        """Track consecutive no-order samples immediately following Move."""
        if worker is None or worker.orders:
            previous = self.open_pauses.pop(tag, None)
            if previous is not None:
                event, previous_hp = previous
                if worker is not None:
                    # A hit and a new order can first appear together.
                    # Keep this interval separate from fully idle samples.
                    event["exit_hp_drop"] = max(0.0, previous_hp - (worker.health + worker.shield))
                event["next_loop"] = elapsed
                event["next_ability"] = worker.orders[0].ability_id if worker is not None else None
                event["outcome"] = "ordered" if worker is not None else "absent"
            if worker is not None and worker.orders[0].ability_id == 16:
                self.moving_workers.add(tag)
            else:
                self.moving_workers.discard(tag)
            return

        if tag not in self.moving_workers and tag not in self.open_pauses:
            return
        hp = worker.health + worker.shield
        if tag in self.moving_workers:
            self.moving_workers.remove(tag)
            event = {
                "tag": tag, "from_loop": elapsed, "last_idle_loop": elapsed,
                "first_drop_loop": None, "hp_drops": 0.0, "outcome": "open",
                "next_loop": None, "next_ability": None, "exit_hp_drop": None,
            }
            self.worker_pauses[key].append(event)
        else:
            event, previous_hp = self.open_pauses[tag]
            event["last_idle_loop"] = elapsed
            # Both samples must be idle. Never infer damage from disappearance.
            if hp < previous_hp:
                event["hp_drops"] += previous_hp - hp
                if event["first_drop_loop"] is None:
                    event["first_drop_loop"] = elapsed
        self.open_pauses[tag] = event, hp

    def observe(self, workers, elapsed, allies=(), *, raw=(), minerals=None, step=None):
        # Count observed cooldown rises by starting line. Attack commands
        # can be cancelled, and a cooldown rise does not prove a hit.
        current = {}
        for u in allies:
            line = self.guard_lines.get(u.tag)
            if line is not None:
                current[u.tag] = u.weapon_cooldown
                if u.tag in self.cooldowns and u.weapon_cooldown > self.cooldowns[u.tag]:
                    self.resets[line] += 1
                    self.first_reset.setdefault(line, elapsed)
        self.cooldowns = current
        # Ten seconds at Faster speed. Keep raw counts, including partial windows.
        start = elapsed // 224 * 224
        self.samples += 1
        by_tag = {u.tag: u for u in workers}
        empty = {w.tag for w in workers if not CARRYING_MINERAL_BUFF_IDS.intersection(w.buff_ids)}
        # A pickup only earns income after a worker returns the load. Keep
        # the pickup site until the worker disappears or loses its cargo.
        previous = self.last_income_sample
        self.last_income_sample = (elapsed, minerals) if minerals is not None else None
        continuous = previous and minerals is not None and elapsed - previous[0] == step
        if continuous:
            self.delivery_samples += 1
        else:
            self.cargo.clear()
        # A score increase corroborates the frame, never one worker's yield.
        halls = {}
        if continuous and minerals > previous[1] and self.cargo:
            halls = {h.tag: h for h in raw if h.alliance == 1 and h.unit_type in TOWNHALL_IDS
                     and not h.is_flying and h.build_progress >= 1 and h.health > 0}
        for key, cohort in self.cohorts.items():
            windows = self.windows.setdefault(key, {})
            counts = windows.setdefault(start, Counter())
            for tag in cohort:
                worker = by_tag.get(tag)
                self.observe_worker_pause(key, tag, worker, elapsed)
                # Count new cargo near a patch. A worker can carry minerals
                # through several observations or walk away on a Gather order.
                if worker is not None and tag in self.empty_workers and tag not in empty:
                    site = self.nearest(worker)
                    if any(math.dist((worker.pos.x, worker.pos.y), xy) <= 3 for xy in self.patches[site]):
                        if continuous:
                            self.cargo[tag] = (site, None)
                        if site == key:
                            self.local_miners[key].add(tag)
                            counts["local_pickups"] += 1
                        else:
                            self.transfer_pickups[key].setdefault(tag, elapsed)
                if tag in self.cargo:
                    site, target = self.cargo.pop(tag)
                    if worker is not None and tag not in empty:
                        order = worker.orders[0] if worker.orders else None
                        returning = order and order.ability_id in (296, 299, 1184, 3667)
                        self.cargo[tag] = (site, getattr(order, "target_unit_tag", None) if returning else None)
                    elif worker is not None and target in halls:
                        hall = halls[target]
                        # Allow the 5x5 hall footprint and one step of movement.
                        if (math.dist(self.centers[site], (hall.pos.x, hall.pos.y)) < 1
                                and math.dist((worker.pos.x, worker.pos.y), (hall.pos.x, hall.pos.y)) <= 4):
                            kind = "local" if site == key else "transfer"
                            record = self.deposits[key][kind].setdefault(tag, [elapsed, 0])
                            record[1] += 1
                if worker is None:
                    counts["absent"] += 1
                elif not worker.orders:
                    counts["idle"] += 1
                elif worker.orders[0].ability_id in ACTIVE_MINING_ORDERS:
                    counts["mining"] += 1
                    self.active[key] += 1
                else:
                    counts["other_order"] += 1
        self.empty_workers = empty

    def report(self, alive):
        stats = {}
        for key, cohort in self.cohorts.items():
            stats[key] = {
                "workers_lost": len(cohort - alive),
                "release_facing": self.release_facing[key],
                "local_pickups": {
                    "workers": len(self.local_miners[key]),
                    "loads": sum(c["local_pickups"] for c in self.windows.get(key, {}).values()),
                },
                "transfer_pickups": {
                    "workers": len(self.transfer_pickups[key]),
                    "surviving": sum(t in alive for t in self.transfer_pickups[key]),
                    "first_loop": min(self.transfer_pickups[key].values(), default=None),
                },
                "mining_uptime_pct": round(100 * self.active[key] / max(1, len(cohort) * self.samples), 1),
                "attack_orders": self.orders[key],
                "guard_cooldown_resets": self.resets[key],
                "pauses_after_move": [p.copy() for p in self.worker_pauses[key]],
                "first_guard_reset_loop": self.first_reset.get(key),
                "worker_samples": [
                    {"from_loop": start, "local_pickups": counts["local_pickups"],
                     **{k: counts[k] for k in ("mining", "idle", "other_order", "absent")}}
                    for start, counts in self.windows.get(key, {}).items()
                ],
            }
            if self.delivery_samples:
                for kind, deliveries in self.deposits[key].items():
                    stats[key][kind + "_deposits"] = {
                        "workers": len(deliveries),
                        "loads": sum(n for _, n in deliveries.values()),
                        "first_loop": min((t for t, _ in deliveries.values()), default=None),
                    }
        errors = list(self.errors)
        if not self.samples:
            errors.append("missing mining observations")
        for key in self.centers:
            if self.setup.get(key, {}).get("shelter"):
                if self.orders[key]:
                    errors.append("unexpected attack orders at shelter")
            elif not self.orders[key]:
                errors.append(f"{key} no accepted attacks")
            if self.hall_focus is not None:
                accepted = self.target_counts[key]
                stats[key]["accepted_targets"] = dict(accepted)
                if self.hall_focus and not accepted["hall"]:
                    errors.append(f"{key} no accepted hall targets")
                if self.hall_focus < self.limit and not (accepted["worker"] or accepted["search"]):
                    errors.append(f"{key} no accepted worker pursuit")
        if self.withdraw:
            for phase in ("attack", "withdraw", "return"):
                if phase == "return" and self.withdraw[1] == self.limit:
                    continue
                if not self.accepted[phase]:
                    errors.append(f"natural no accepted {phase} orders")
            if not self.intervals:
                errors.append("missing withdrawal observations")
            stats["natural"]["withdrawal"] = {
                "schedule": self.withdraw, "destination": self.destination,
                "orders": dict(self.accepted), "observations": self.intervals,
            }
        for key, history in self.hall_history.items():
            stats[key]["hall"] = history
        # Credit evacuees wherever they end up. Income at the other
        # base and replacement workers cannot rescue a wiped cohort.
        wiped = [key for key, cohort in self.cohorts.items() if cohort and cohort.isdisjoint(alive)]
        return {"two_base_setup": self.setup, "two_base": stats, "wiped_lines": wiped,
                "two_base_errors": errors, "two_base_valid": self.valid and not errors}


def sample_mining(state, workers, loop):
    """Measure active orders and consecutive observations of idle mineral carriers."""
    previous = state["econ_idle_since"]
    idle = {}
    active = 0
    for worker in workers:
        if worker.orders:
            # A queued gather behind a retreat is not yet active.
            if worker.orders[0].ability_id in ACTIVE_MINING_ORDERS:
                active += 1
        elif any(buff in CARRYING_MINERAL_BUFF_IDS for buff in worker.buff_ids):
            since = previous.get(worker.tag, loop)
            idle[worker.tag] = since
            state["max_idle_cargo_loops"] = max(state["max_idle_cargo_loops"], loop - since)
    state["econ_idle_since"] = idle
    slots = max(1, state["econ_start_workers"])
    state["econ_worker_mining_ticks"] += min(active, slots)
    state["econ_worker_total_ticks"] += slots


async def dummy_bile_cast(ours, enemies, rpc, ws, protocol):
    """Return a legal-range point and a ready caster, plus any casts in progress."""
    ravagers = [u for u in ours if u.unit_type == UNIT_IDS["ravager"]]
    casting = {u.tag for u in ravagers if any(o.ability_id == CORROSIVE_BILE for o in u.orders)}

    def center_distance(a, b):
        return math.hypot(a.pos.x - b.pos.x, a.pos.y - b.pos.y)

    in_range = {}
    for u in ravagers:
        if u.tag not in casting:
            targets = [(e, distance) for e in enemies if (distance := center_distance(u, e)) <= 9.0]
            if targets:
                in_range[u.tag] = targets
    if not in_range:
        return None, casting

    query = protocol.Request()
    for tag in in_range:
        query.query.abilities.add(unit_tag=tag)

    response = await rpc(ws, query)
    ready = {row.unit_tag for row in response.query.abilities
             if any(a.ability_id == CORROSIVE_BILE for a in row.abilities)}
    coverage = {
        e.tag: sum(center_distance(e, other) <= 0.25 + other.radius for other in enemies)
        for e in enemies
    }
    choices = [
        (-coverage[e.tag], distance, tag, e.tag, e.pos.x, e.pos.y)
        for tag, targets in in_range.items() if tag in ready
        for e, distance in targets
    ]
    if not choices:
        return None, casting
    _, _, tag, target, x, y = min(choices)
    casting.add(tag)
    return (tag, target, x, y), casting


def breach_order(path, visible, cx, cy):
    """The second player knows the route and only targets a visible defender."""
    mode, dx, dy = path
    guard = next((u for u in visible if u.unit_type == UNIT_IDS["zealot"]), None)
    if mode == "fight" and guard:
        return 23, guard.tag
    return (23 if mode == "attack" else 16), (cx + dx, cy + dy)


def breach_contact(own, enemy, cx, cy):
    """Record what both sides can do on the first tick, independent of unit tags."""
    positions = {u.tag: (u.pos.x - cx, u.pos.y - cy) for u in (*own, *enemy)}

    def roster(units):
        result = []
        for u in units:
            if u.unit_type in STRUCTURE_IDS or u.unit_type in WORKER_IDS:
                continue
            order = u.orders[0] if u.orders else None
            target = []
            if order and order.HasField("target_world_space_pos"):
                point = order.target_world_space_pos
                target = [point.x - cx, point.y - cy]
            elif order and order.target_unit_tag:
                target = list(positions.get(order.target_unit_tag, ()))
            result.append([u.unit_type, *positions[u.tag], u.health + u.shield,
                           u.weapon_cooldown, u.facing, order.ability_id if order else 0, target])
        return sorted(result)

    return {"defenders": roster(own), "attackers": roster(enemy)}


def breach_routes(terrain, own, contact, path, cx, cy):
    """Check grid connectivity without relying on units to block the wall."""
    blocked = set()
    for unit in own:
        if unit.unit_type not in STRUCTURE_IDS:
            continue
        width = STRUCTURE_FOOTPRINTS.get(unit.unit_type)
        if width is None:
            return None
        left = round(unit.pos.x - width / 2)
        bottom = round(unit.pos.y - width / 2)
        blocked.update((left + i, bottom + j) for i in range(width) for j in range(width))
    # Search from the dummy destination near the main to each original
    # attacker. A diagonal between two occupied corners is not a free tile.
    _, dx, dy = path
    home = (math.floor(cx + dx), math.floor(cy + dy))
    targets = [(math.floor(cx + x), math.floor(cy + y)) for _, x, y, *_ in contact["attackers"]]
    pending = set(targets)
    queue = deque([home])
    reached = set()
    while queue and pending:
        x, y = point = queue.popleft()
        if point in reached or point in blocked or not terrain.is_pathable(x, y, margin=0):
            continue
        reached.add(point)
        pending.discard(point)
        queue.extend(((x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)))
    return [point in reached for point in targets]


def observe_breach(path, own, enemy, evidence, elapsed, cx, cy, home=None):
    """Count each attacker once, even if it doubles back or dies inside."""
    _, dx, dy = path
    scale = math.hypot(dx, dy)
    guard = next((u for u in own if u.unit_type == UNIT_IDS["zealot"]
                  and str(u.tag) in evidence["spawn"]), None)
    evidence["guard_hp"] = guard.health + guard.shield if guard else 0
    if home:
        if guard:
            evidence["guard_tag"] = str(guard.tag)
        for unit in own:
            key = str(unit.tag)
            if key in evidence["spawn"]:
                evidence.setdefault("defenders", {}).setdefault(key, []).append(
                    [elapsed, unit.unit_type, unit.pos.x - cx, unit.pos.y - cy, unit.health + unit.shield])
    if guard and home:
        evidence.setdefault("guard_track", []).append([elapsed, guard.pos.x - cx, guard.pos.y - cy])
    if guard is None:
        evidence.setdefault("guard_lost", elapsed)
    if elapsed == 0:
        evidence["structures"] = sorted([u.unit_type, u.pos.x - cx, u.pos.y - cy]
                                        for u in own if u.unit_type in STRUCTURE_IDS)
    initial = evidence.setdefault("attackers", {})
    crossings = evidence.setdefault("crossings", {})
    alive = 0
    for unit in enemy:
        if unit.unit_type != UNIT_IDS["zergling"]:
            continue
        alive += 1
        key = str(unit.tag)
        x, y = unit.pos.x - cx, unit.pos.y - cy
        depth = (x * dx + y * dy) / scale
        initial.setdefault(key, [x, y, elapsed, depth])
        if home:
            evidence.setdefault("tracks", {}).setdefault(key, []).append([elapsed, x, y])
            if math.hypot(unit.pos.x - home[0], unit.pos.y - home[1]) <= 6:
                evidence.setdefault("main_arrivals", {}).setdefault(key, elapsed)
        if depth >= 3:
            crossings.setdefault(key, elapsed)
    evidence["remaining"] = alive


def raid_targets(kind, attackers, visible, fallback, evidence, loop):
    """Commit to a visible building until a ground defender makes contact."""
    targets = [e for e in visible if e.unit_type == UNIT_IDS[kind]]
    if len(targets) != 1:
        return fallback
    target = targets[0]
    # Record observed SC2 orders independently of what the dummy requested.
    if any(u.orders and u.orders[0].target_unit_tag == target.tag
           and u.orders[0].ability_id in (23, 3674) for u in attackers):
        evidence.setdefault("attack_loop", loop)
    defenders = [
        e for e in visible
        if e.unit_type not in STRUCTURE_IDS | PURE_UNARMED_IDS | WORKER_IDS
        and not e.is_flying
        and any(math.hypot(e.pos.x - u.pos.x, e.pos.y - u.pos.y)
                <= e.radius + u.radius + positioning_weapon_range(u.unit_type, e.unit_type)
                for u in attackers)
    ]
    if defenders:
        evidence.setdefault("contact_loop", loop)
        return defenders
    return targets


def split_raid_orders(spec, attackers, visible, fallback, evidence, loop):
    """Keep attackers with their initial group even as losses and vision change."""
    def distance(u, e):
        return math.hypot(e.pos.x - u.pos.x, e.pos.y - u.pos.y)

    secondary = evidence.setdefault("secondary", {"target": spec.p2_raid_secondary})
    if "tags" not in secondary:
        buildings = [e for e in visible if e.unit_type == UNIT_IDS[spec.p2_raid_secondary]]
        if not buildings or len(attackers) != sum(n for _, n, *_ in spec.p2_units):
            return
        target = min(buildings, key=lambda e: min(distance(u, e) for u in attackers))
        group = sorted(attackers, key=lambda u: distance(u, target))[:spec.p2_units[1][1]]
        secondary.update(tags=[u.tag for u in group], target_tag=target.tag)
    for second, kind, log in ((False, spec.p2_raid_target, evidence),
                              (True, spec.p2_raid_secondary, secondary)):
        group = [u for u in attackers if (u.tag in secondary["tags"]) == second]
        if not group:
            continue
        targets = [e for e in visible if e.unit_type == UNIT_IDS[kind]
                   and (not second or e.tag == secondary["target_tag"])]
        if len(targets) == 1:
            if spec.p2_raid_pairs:
                log.setdefault("objective_xy", (targets[0].pos.x, targets[0].pos.y))
            log.setdefault("target_tag", targets[0].tag)
            log.setdefault("tags", [u.tag for u in group])
            if all(u.orders and u.orders[0].target_unit_tag == log["target_tag"]
                   and u.orders[0].ability_id in (23, 3674) for u in group):
                log.setdefault("group_attack_loop", loop)
        seen = [e for e in visible if e.unit_type != UNIT_IDS[kind]] + targets
        choices = raid_targets(kind, group, seen, fallback, log, loop)
        if choices:
            target = min(choices, key=lambda e: sum(distance(u, e) for u in group))
            yield [u.tag for u in group], target.tag
        elif not visible and spec.p2_raid_pairs and "objective_xy" in log:
            # The guard can lead the pack out of vision of the wall. Search
            # the last observed objective without looking up a hidden unit.
            log.setdefault("return_loop", loop)
            yield [u.tag for u in group], log["objective_xy"]


def observe_live_split(spec, obs, attackers, evidence, elapsed):
    """Track objective damage and arrivals without assigning the rival any targets."""
    if not elapsed:
        buildings = [u for u in obs.raw_data.units if u.alliance == 1
                     and u.unit_type == UNIT_IDS[spec.p2_raid_target]]
        if len(buildings) != 1:
            raise ValueError("live split raid requires an unambiguous primary objective")
        evidence.update(target_tag=buildings[0].tag, initial_attackers=[u.tag for u in attackers])
    observe_raid_pair(attackers, evidence, elapsed)


def observe_raid_pair(attackers, evidence, elapsed):
    """Read fresh tags from the attacking player's observation, including units in defender fog."""
    waves = evidence.get("pairs")
    if not waves or elapsed != waves[-1]["requested"]:
        return
    wave = waves[-1]
    if "initial_attackers" in evidence:
        known = set(evidence["initial_attackers"])
    else:
        known = set(evidence["tags"]) | set(evidence["secondary"]["tags"])
    for earlier in waves[:-1]:
        known.update(earlier["tags"])
    fresh = [u for u in attackers if u.tag not in known and u.unit_type == UNIT_IDS["zergling"]]
    if len(fresh) != 2:
        raise ValueError("missing or ambiguous Zergling pair")
    wave.update(arrived=elapsed, tags=[u.tag for u in fresh], value=units_total_value(fresh),
                xy=[[u.pos.x, u.pos.y] for u in fresh])


def reinforce_raid(obs, evidence, elapsed, arrival):
    """Request a second Zealot once. Confirm its tag and location on the next observation."""
    own = {u.tag: u for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == UNIT_IDS["zealot"]}
    original, = evidence["spawn"]
    if elapsed == arrival - 4:
        evidence["relief"] = {"requested": arrival, "prior": list(own)}
        return evidence["spawn"][original]
    log = evidence.get("relief")
    if log is None:
        return
    if elapsed == arrival:
        fresh = own.keys() - set(log["prior"])
        if len(fresh) != 1:
            raise ValueError("missing or ambiguous reinforcement")
        unit = own[fresh.pop()]
        log.update(tag=unit.tag, arrived=elapsed, x=unit.pos.x, y=unit.pos.y,
                   initial_hp_shield=unit.health + unit.shield,
                   core_at_arrival=evidence["final_hp_shield"],
                   guard_at_arrival=int(original) in own, value=units_total_value([unit]))
    log.update(original_alive=int(original) in own, reinforcement_alive=log.get("tag") in own)
    # An attack order can survive a retreat without a single weapon cycle.
    # Seed from the arrival frame so an earlier swing cannot earn credit.
    cycles = log.setdefault("cycles", {})
    for role, tag in (("first", int(original)), ("second", log["tag"])):
        state = cycles.setdefault(role, {"starts": []})
        if tag in own:
            cooldown = own[tag].weapon_cooldown
            if cooldown > state.get("previous", cooldown):
                state["starts"].append(elapsed)
            state["previous"] = cooldown
        else:
            state.setdefault("absent", elapsed)


# Some research buildings (for example, a Spawning Pool) have no catalog
# unit name. Include the tech requirements as well as the research sites.
ZERG_SETUP_STRUCTURES = {
    uid for race, building, _, _, _, tech in UPGRADE_SPECS.values()
    if race == "Zerg" for uid in (building, tech) if uid is not None
} | {UNIT_IDS[name] for name in (
    "lair", "spire", "spore-crawler", "spine-crawler", "nydus-canal", "nydus-network",
)}


def defer_broodling_cleanup(state, loop, removed_types):
    """Cover the last removal on either client, including a late debug retry."""
    if not ZERG_SETUP_STRUCTURES.isdisjoint(removed_types):
        # Tracker events show births nine loops after death. Keep clearing
        # through a subsequent observation on both clients.
        state["p2_clear_ok"] = False
        state["upgrade_cleanup_until"] = max(state.get("upgrade_cleanup_until", 0), loop + 16)


def rival_setup_clear(state, loop, remaining):
    """Never reuse an observation from before the delayed births."""
    if remaining:
        defer_broodling_cleanup(state, loop, (u.unit_type for u in remaining))
    return not remaining and loop >= state.get("upgrade_cleanup_until", 0)


def duel_setup_ready(scen, state, loop, remaining):
    """Wait for both controllers and keep debug kills out of worker defense."""
    if remaining:
        state.pop("cleared_at", None)
        return False
    cleared = state.setdefault("cleared_at", loop)
    earliest = max(state["phase_start_loop"] + 4, state.get("upgrade_cleanup_until", 0))
    if scen:
        earliest = max(earliest, scen.two_base_setup_loop, scen.mining_setup_loop)
        # Two working lines cannot exist during the first 15 seconds.
        # Wait out the opening assignment lock before spawning either line.
        if scen.p1_natural_units:
            earliest = max(earliest, math.floor(15 * 22.4) + 1)
        if scen.p2_natural_withdraw or scen.fights or scen.p2_breach:
            # Both controllers clear asynchronously. Align short combat starts.
            earliest = max(earliest, 20)
        if scen.home_workers:
            # mineral-line-defense.rkt remembers deaths through age 48 inclusive.
            # Align normal clears (loops 8-16), but also cover delayed removals.
            earliest = max(earliest, max(16, cleared) + 49)
    return state["p2_clear_ok"] and loop >= earliest


def observe_split_raid(obs, evidence, elapsed):
    own = {u.tag: u for u in obs.raw_data.units if u.alliance == 1}
    if elapsed == 0:
        evidence["spawn"] = {str(u.tag): {"x": u.pos.x, "y": u.pos.y} for u in own.values()
                             if u.unit_type in COMBAT_IDS and u.unit_type not in STRUCTURE_IDS}
    # Keep order transitions for each defender. A sample of the
    # first accepted move alone misses the withdrawal after a hold.
    defenders = list(evidence.get("spawn", {}))
    if "tag" in evidence.get("relief", {}):
        defenders.append(str(evidence["relief"]["tag"]))
    for key in defenders:
        unit = own.get(int(key))
        if unit is None:
            continue
        order = unit.orders[0] if unit.orders else None
        point = order.target_world_space_pos if order and order.HasField("target_world_space_pos") else None
        command = [order.ability_id if order else 0, order.target_unit_tag if order else 0,
                   [round(point.x, 2), round(point.y, 2)] if point else None]
        # Automatic fire can put Attack ahead of Hold Position. A change
        # behind the same attack target must also end the previous interval.
        queued = [o.ability_id for o in unit.orders[1:]]
        changes = evidence.setdefault("defender_orders", {}).setdefault(key, [])
        if not changes or changes[-1]["command"] != command or changes[-1]["queued"] != queued:
            changes.append({"elapsed": elapsed, "command": command, "queued": queued,
                            "hp_shield": unit.health + unit.shield,
                            "xy": [round(unit.pos.x, 2), round(unit.pos.y, 2)]})
    for group in (evidence, evidence.get("secondary", {})):
        if "target_tag" in group:
            target = own.get(group["target_tag"])
            group["final_hp_shield"] = target.health + target.shield if target else 0
            if target is None:
                group.setdefault("lost_at", elapsed)
    workers = [u for u in own.values() if u.unit_type in WORKER_IDS]
    economy = evidence.setdefault("economy", {})
    economy.setdefault("workers_start", len(workers))
    economy["workers_end"] = len(workers)
    economy["mining_end"] = sum(bool(w.orders) and w.orders[0].ability_id in ACTIVE_MINING_ORDERS
                                for w in workers)
    if elapsed == 0:
        economy["mining_start"] = economy["mining_end"]
    collected = obs.score.score_details.collected_minerals
    economy["mined"] = collected - economy.setdefault("initial", collected)
    economy["elapsed"] = elapsed
    if economy["mining_end"]:
        economy.setdefault("first_mining_loop", elapsed)
    if economy["mined"] > 0:
        economy.setdefault("first_income_loop", elapsed)
    if elapsed == 448:
        economy["mined_at_20s"] = economy["mined"]
    if elapsed >= FightSnapshots.horizon_loops:
        economy.setdefault("mined_at_8s", economy["mined"])


def defending_units(units, state, want_workers, mineral_defense):
    """Admit local workers, then follow evacuees even outside the starting area."""
    cx, cy = state["arena_cx"], state["arena_cy"]
    # A starting worker sent back to the main still contributes its value.
    # Keep the distance filter for unrelated workers spawned at the main.
    tracked = state["econ_seen_worker_tags"] if mineral_defense else state.get("start_hp", {})
    return [
        u for u in units
        if u.display_type == 1 and u.alliance == 1
        and u.tag not in state["orig_th_tags"]
        and not (state.get("dual") and u.unit_type in TOWNHALL_IDS)
        and u.tag not in state["p1_starter_bldg_tags"]
        and u.tag not in state.get("nuke_silo_tags", ())
        and (u.unit_type in COMBAT_IDS or (
            want_workers and u.unit_type in WORKER_IDS
            and (state.get("dual") or u.tag in tracked or math.hypot(u.pos.x - cx, u.pos.y - cy) < 35.0)
        ))
    ]


def attacking_units(units, state, want_workers, worker_rush, *, owner_view):
    """Select P2's force by owner, using visibility for either observation."""
    cx, cy = state["arena_cx"], state["arena_cy"]
    return [
        u for u in units
        if u.display_type == 1 and u.owner == 2
        and (owner_view or u.alliance == 4)
        and u.tag not in state["orig_th_tags"]
        and u.tag not in state.get("nuke_silo_tags", ())
        and (u.unit_type in COMBAT_IDS or (
            want_workers and u.unit_type in WORKER_IDS
            and (worker_rush or math.hypot(u.pos.x - cx, u.pos.y - cy) < 35.0)
        ))
    ]


def turret_covers(
    mode: str, tower: tuple[float, float], aircraft: list[tuple[float, float]],
    patches: list[tuple[float, float]],
) -> bool:
    if not aircraft or not patches:
        return False
    covered = sum(math.dist(tower, xy) <= TURRET_BANSHEE_REACH for xy in patches)
    hits = sum(math.dist(tower, xy) <= TURRET_BANSHEE_REACH for xy in aircraft)
    if mode == "mineral-line":
        return hits == len(aircraft) and 2 * covered >= len(patches)
    return mode == "distant" and hits == 0 and covered == 0


def observed_turret_cover(
    scen: SkirmishSpec, ours: list[Any], theirs: list[Any], patches: list[tuple[float, float]],
) -> dict[str, Any]:
    if not scen.turret_cover:
        return {}
    towers = [(u.pos.x, u.pos.y) for u in ours if u.unit_type == UNIT_IDS["missile-turret"]]
    air = [(u.pos.x, u.pos.y) for u in theirs if u.unit_type == UNIT_IDS["banshee"]]
    tower = towers[0] if len(towers) == 1 else None
    return {
        "turret_xy": tower,
        "banshee_xy": sorted(air),
        "mineral_patches": len(patches),
        "covered_patches": sum(math.dist(tower, m) <= TURRET_BANSHEE_REACH for m in patches) if tower else 0,
        "banshee_distances": sorted(round(math.dist(tower, a), 2) for a in air) if tower else [],
        "turret_cover_valid": (
            tower is not None and len(air) == scen.p2_units[0][1]
            and turret_covers(scen.turret_cover, tower, air, patches)
        ),
    }


def mineral_slot(index, patches):
    """Start with pairs, then spread any excess over distinct patches."""
    return index // 2 if index < 2 * patches else index % patches


def mining_spawn_offset(scenario):
    # In short paired setups SC2 can reassign a miner as soon as it
    # reaches a busy patch. Start on the approach so the first combat
    # observation still sees the requested orders. Keep ordinary drills'
    # longer mining warmup and resource bank unchanged.
    return 2.65 if scenario.p1_natural_units or scenario.paired_mining else 1.35


def workers_in_spawn_order(workers, patches, hall, shift_toward_th=1.35):
    """Recover patch assignments after SC2 nudges overlapping spawn points.

    Sorting the two arcs by absolute angle breaks at the west edge. A miner
    can wrap past the last patch and be sent across the entire mineral line.
    Match the closest available spawn slots first, independent of unit order.
    """
    if not patches:
        return list(workers)
    slots = compute_per_patch_worker_positions(patches, hall, len(workers), shift_toward_th)
    ranked = sorted(
        (math.hypot(w.pos.x - x, w.pos.y - y), slot, w.pos.x, w.pos.y, w.tag, i)
        for i, w in enumerate(workers) for slot, (x, y) in enumerate(slots)
    )
    assigned = [None] * len(slots)
    used = set()
    for _, slot, _, _, _, i in ranked:
        if i not in used and assigned[slot] is None:
            assigned[slot] = workers[i]
            used.add(i)
    return assigned


def compute_per_patch_worker_positions(
    mineral_positions: list[tuple[float, float]],
    th_pos: tuple[float, float],
    count: int,
    shift_toward_th: float = 1.35,
) -> list[tuple[float, float]]:
    """Distribute `count` workers cleanly 2-per-mineral-patch along a TownHall's live mineral arc."""
    if count <= 0:
        return []
    th_x, th_y = float(th_pos[0]), float(th_pos[1])
    if not mineral_positions:
        return [(th_x - 3.0, th_y) for _ in range(count)]
    n_p = len(mineral_positions)
    out: list[tuple[float, float]] = []
    for i in range(count):
        mx, my = mineral_positions[mineral_slot(i, n_p)]
        vx, vy = th_x - mx, th_y - my
        vlen = max(0.1, math.hypot(vx, vy))
        ux, uy = vx / vlen, vy / vlen
        px, py = -uy, ux
        lat = -0.35 if (i % 2 == 0) else 0.35
        # Extra miners start a row closer to the hall, outside the first pair.
        offset = shift_toward_th + max(0, i // n_p - 1)
        out.append((mx + offset * ux + lat * px, my + offset * uy + lat * py))
    return out


def evaluate_combat_verdict(
    scen: SkirmishSpec,
    p1_tag: str,
    p2_tag: str,
    trade: float,
    p1_lost: float,
    p2_lost: float,
    end_reason: str,
    ko_winner_side: int,
    p1_bc_start: int = 0,
    p1_bc_alive: int = 0,
    p1_jump_cmds: int = 0,
) -> tuple[str, str]:
    """Evaluate combat-mode `(winner, win_type)` with principled BC escape-jump & spellcaster trade rules."""
    # BC tactical-jump hull preservation (`y07`, `t15`): don't penalize a successful escape-jump as a stall Draw/Loss!
    if (
        end_reason == "no_damage_stalemate"
        and p1_bc_start > 0
        and p1_bc_alive >= p1_bc_start
        and p1_jump_cmds > 0
    ):
        if "bc-tactical-jump-escape" in scen.patterns and p2_lost >= 350.0:
            return p1_tag, "escape_jump_pass"
        if "bc-tactical-jump" in scen.patterns and trade >= 1.0:
            return p1_tag, "points"

    # Symmetric unarmed/incapable survivor rule (D5): cancel artificial KO when the
    # remaining unarmed side already traded ahead by >= 1.05x (symmetric for P1 and P2).
    eff_ko = ko_winner_side
    if end_reason in ("ko_unarmed_only", "ko_incapable_survivors"):
        if ko_winner_side == 2 and trade >= 1.05:
            eff_ko = 0
        elif ko_winner_side == 1 and trade <= (1.0 / 1.05):
            eff_ko = 0

    if eff_ko == 1:
        return p1_tag, "ko"
    if eff_ko == 2:
        return p2_tag, "ko"
    if trade >= POINTS_WIN_TRADE:
        return p1_tag, "points"
    if trade <= POINTS_LOSS_TRADE:
        return p2_tag, "points"
    return "Draw", "draw"


def recovery_metrics(state, end_loop):
    if "rush_clear" not in state:
        return {"rush_clear_loop": None, "recovery_loops": 0, "recovery_minerals": None}
    clear, collected = state["rush_clear"]
    return {"rush_clear_loop": clear, "recovery_loops": end_loop - clear,
            "recovery_minerals": round(state["econ_cur_minerals"] - collected, 1)}


def is_p2_worker_rush_spec(scen: SkirmishSpec) -> bool:
    """Return True when P2's entire spawned force is a pure worker rush (>= 4 workers, 0 combat units)."""
    if not scen.p2_units or scen.p2_loaded_transports or scen.scoring_mode == "worker-runby":
        return False
    total_w = 0
    for uname, cnt, _dx, _dy in scen.p2_units:
        if UNIT_IDS.get(uname, 0) not in WORKER_IDS:
            return False
        total_w += int(cnt)
    return total_w >= 4


def plan_worker_rush_orders(
    my_workers: list[Any],
    en_gnd: list[Any],
    site: ArenaSite,
    use_main_base: bool,
    worker_micro: str = "brawl",
    p2_mineral_tags: list[int] | None = None,
    p2_home_pos: tuple[float, float] | None = None,
) -> list[tuple[int, int | None, tuple[float, float] | None, list[int]]]:
    """Compute per-worker rush orders for pure worker-rush P2 forces.

    Returns `(ability_id, target_unit_tag_or_None, target_pos_or_None, unit_tags)`:
    - `"brawl"` (default): aggressive surround (`ability_id=23, target_unit_tag`) on nearest
      visible ground target; moves past TownHall into mineral pocket when no enemy is in sight.
    - `"cooldown-weave-kite"`: realistic cooldown-weaving + home-mineral-walk (`3666`) kiting:
      * When `weapon_cooldown > 0` (within 18t of P1 base) OR wounded (`hp+shield < 70%` with
        unfinished shields or enemy within 4t, inside a 13.5t–18.5t leash): mineral-walk (`3666`)
        toward P2's home mineral patch (phasing through unit collision & pulling naive chasers).
      * When wounded outside the 13.5t leash & safe (`d_en > 4.5t`) while shields regen: `Stop (4)`
        so Probes recharge shields right outside P1's main and re-dive once healthy.
      * When off-cooldown & healthy: focus-fire nearest (lowest-HP tie-broken) P1 worker/defender.
    """
    if not my_workers:
        return []
    if en_gnd:
        if worker_micro == "cooldown-weave-kite":
            kite_tags: list[int] = []
            hold_tags: list[int] = []
            by_tgt: dict[int, list[int]] = {}
            en_workers = [e for e in en_gnd if int(getattr(e, "unit_type", 0)) in WORKER_IDS]
            for w in my_workers:
                wx, wy = float(w.pos.x), float(w.pos.y)
                w_hp = float(getattr(w, "health", 0.0))
                w_hp_max = float(getattr(w, "health_max", 0.0))
                w_sh = float(getattr(w, "shield", 0.0))
                w_sh_max = float(getattr(w, "shield_max", 0.0))
                w_cd = float(getattr(w, "weapon_cooldown", 0.0))
                tot_max = max(1.0, w_hp_max + w_sh_max)
                hp_ratio = (w_hp + w_sh) / tot_max
                dist_site = math.hypot(wx - site.cx, wy - site.cy)
                nearest_any = min(
                    en_gnd,
                    key=lambda e: math.hypot(float(e.pos.x) - wx, float(e.pos.y) - wy),
                )
                d_en = math.hypot(float(nearest_any.pos.x) - wx, float(nearest_any.pos.y) - wy)
                shields_depleted = (w_sh_max > 0.0 and w_sh < w_sh_max - 0.5)
                wounded = (hp_ratio < 0.70) and (shields_depleted or d_en <= 4.0)

                if w_cd > 0.0 and dist_site < 18.0:
                    kite_tags.append(int(w.tag))
                elif wounded:
                    if dist_site < 13.5 or (dist_site < 18.5 and d_en <= 4.5):
                        kite_tags.append(int(w.tag))
                    elif shields_depleted and d_en > 4.5:
                        hold_tags.append(int(w.tag))
                    else:
                        # Outside leash, safe, non-shielded or shields already full -> re-engage
                        pool = en_workers if (en_workers and d_en > 2.2) else en_gnd
                        tgt = min(
                            pool,
                            key=lambda e: (
                                math.hypot(float(e.pos.x) - wx, float(e.pos.y) - wy)
                                + 0.06 * (float(e.health) + float(getattr(e, "shield", 0.0))),
                                float(e.health) + float(getattr(e, "shield", 0.0)),
                            ),
                        )
                        by_tgt.setdefault(int(tgt.tag), []).append(int(w.tag))
                else:
                    # Off-cooldown & healthy: dive nearest/weakest P1 worker (or point-blank combat threat)
                    near_workers = [
                        e for e in en_workers
                        if math.hypot(float(e.pos.x) - wx, float(e.pos.y) - wy) <= 9.0
                    ]
                    if d_en <= 2.2 and int(getattr(nearest_any, "unit_type", 0)) not in WORKER_IDS:
                        tgt = nearest_any
                    else:
                        pool = near_workers if near_workers else (en_workers if en_workers else en_gnd)
                        tgt = min(
                            pool,
                            key=lambda e: (
                                math.hypot(float(e.pos.x) - wx, float(e.pos.y) - wy)
                                + 0.06 * (float(e.health) + float(getattr(e, "shield", 0.0))),
                                float(e.health) + float(getattr(e, "shield", 0.0)),
                            ),
                        )
                    by_tgt.setdefault(int(tgt.tag), []).append(int(w.tag))

            out_orders: list[tuple[int, int | None, tuple[float, float] | None, list[int]]] = []
            if kite_tags:
                if p2_mineral_tags:
                    out_orders.append((3666, int(p2_mineral_tags[0]), None, kite_tags))
                else:
                    ret_pos = p2_home_pos or (site.cx + 12.0 * site.ux, site.cy + 12.0 * site.uy)
                    out_orders.append((16, None, ret_pos, kite_tags))
            if hold_tags:
                out_orders.append((4, None, None, hold_tags))
            for tid, tags in by_tgt.items():
                out_orders.append((23, tid, None, tags))
            return out_orders

        by_tgt_b: dict[int, list[int]] = {}
        for w in my_workers:
            tgt = min(
                en_gnd,
                key=lambda e: (
                    math.hypot(float(e.pos.x) - float(w.pos.x), float(e.pos.y) - float(w.pos.y)),
                    float(e.health) + float(getattr(e, "shield", 0.0)),
                ),
            )
            by_tgt_b.setdefault(int(tgt.tag), []).append(int(w.tag))
        return [(23, tid, None, tags) for tid, tags in by_tgt_b.items()]

    if use_main_base:
        rx = site.cx - 3.0 * site.ux
        ry = site.cy - 3.0 * site.uy
        avg_d = sum(math.hypot(float(w.pos.x) - rx, float(w.pos.y) - ry) for w in my_workers) / len(my_workers)
        if avg_d > 4.5:
            return [(16, None, (rx, ry), [int(w.tag) for w in my_workers])]
        return [(23, None, (site.cx, site.cy), [int(w.tag) for w in my_workers])]
    return [(23, None, (site.cx, site.cy), [int(w.tag) for w in my_workers])]


DEFAULT_SKIRMISHES: list[SkirmishSpec] = [
    SkirmishSpec(
        id="sc2-real-p01-zealot-stalker-vs-bio",
        our_race="Protoss",
        enemy_race="Terran",
        description="Real SC2: 4 Zealots + 4 Stalkers vs 12 Marines + 3 Marauders (melee + ranged stutter-step)",
        p1_units=[("zealot", 4, -3.5, 0.0), ("stalker", 4, -5.0, 0.0)],
        p2_units=[("marine", 12, 4.5, 0.0), ("marauder", 3, 5.5, 0.0)],
        max_loops=DEFAULT_MAX_LOOPS,
    ),
]


def _parse_unit_entries(
    entries: list[Any],
    sid: str,
    side: str,
    pre_burrowed: list[str] | None = None,
    pre_sieged: bool = False,
) -> list[tuple[str, int, float, float]]:
    burrow_set = set(pre_burrowed or [])
    parsed: list[tuple[str, int, float, float]] = []
    for item in entries:
        if not isinstance(item, (list, tuple)) or len(item) != 4:
            raise ValueError(f"Scenario {sid!r} {side} entry must be [unit, count, dx, dy], got {item!r}")
        uname, cnt, dx, dy = str(item[0]), int(item[1]), float(item[2]), float(item[3])
        if uname in burrow_set and uname in BURROWED_UNIT_MAP:
            uname = BURROWED_UNIT_MAP[uname]
        if pre_sieged and uname in SIEGED_UNIT_MAP:
            uname = SIEGED_UNIT_MAP[uname]
        if uname not in UNIT_IDS:
            raise ValueError(f"Scenario {sid!r} {side} has unknown unit {uname!r}")
        parsed.append((uname, cnt, dx, dy))
    return parsed


def _parse_loaded_transports(
    entries: list[Any] | None,
    sid: str,
    side: str,
) -> list[dict[str, Any]]:
    """Parse & validate pre-loaded transport specs: {transport, dx, dy, cargo: [[unit, cnt], ...]}."""
    parsed: list[dict[str, Any]] = []
    for idx, item in enumerate(entries or []):
        if not isinstance(item, dict):
            raise ValueError(f"Scenario {sid!r} {side}[{idx}] must be an object, got {item!r}")
        t_name = str(item.get("transport", "")).strip()
        if t_name not in UNIT_IDS or UNIT_IDS[t_name] not in TRANSPORT_IDS:
            raise ValueError(
                f"Scenario {sid!r} {side}[{idx}] invalid transport {t_name!r} "
                f"(valid: {[k for k, v in UNIT_IDS.items() if v in TRANSPORT_IDS]})"
            )
        dx = float(item.get("dx", -5.0 if side.startswith("p1") else 5.0))
        dy = float(item.get("dy", 0.0))
        raw_cargo = item.get("cargo") or []
        if not isinstance(raw_cargo, list) or not raw_cargo:
            raise ValueError(f"Scenario {sid!r} {side}[{idx}] must specify non-empty cargo list")
        cargo: list[tuple[str, int]] = []
        for c_item in raw_cargo:
            if not isinstance(c_item, (list, tuple)) or len(c_item) != 2:
                raise ValueError(f"Scenario {sid!r} {side}[{idx}] cargo item must be [unit, count], got {c_item!r}")
            cu, cc = str(c_item[0]), int(c_item[1])
            if cu not in UNIT_IDS:
                raise ValueError(f"Scenario {sid!r} {side}[{idx}] unknown cargo unit {cu!r}")
            if cc <= 0:
                raise ValueError(f"Scenario {sid!r} {side}[{idx}] cargo count must be > 0, got {cc}")
            cargo.append((cu, cc))
        parsed.append({
            "transport": t_name,
            "dx": dx,
            "dy": dy,
            "cargo": cargo,
            "at_home": bool(item.get("at_home", False)),
        })
    return parsed


def _parse_starter_buildings(
    entries: list[Any] | None,
    sid: str,
) -> list[dict[str, Any]]:
    """Parse & validate P1 starter production/econ buildings: {unit, dx, dy, progress, halted, on_geyser}."""
    parsed: list[dict[str, Any]] = []
    for idx, item in enumerate(entries or []):
        if not isinstance(item, dict):
            raise ValueError(f"Scenario {sid!r} p1_starter_buildings[{idx}] must be an object, got {item!r}")
        uname = str(item.get("unit", "")).strip()
        if uname not in STARTER_BUILDING_SPECS:
            raise ValueError(
                f"Scenario {sid!r} p1_starter_buildings[{idx}] invalid building {uname!r} "
                f"(valid: {sorted(STARTER_BUILDING_SPECS)})"
            )
        spec = STARTER_BUILDING_SPECS[uname]
        dx = float(item.get("dx", 4.0))
        dy = float(item.get("dy", 4.0))
        progress = float(item.get("progress", 1.0))
        halted = bool(item.get("halted", False))
        on_geyser = bool(item.get("on_geyser", spec["on_geyser"]))
        parsed.append({
            "unit": uname,
            "dx": dx,
            "dy": dy,
            "progress": progress,
            "halted": halted,
            "on_geyser": on_geyser,
        })
    return parsed


def load_scenarios(scenarios_path: str = "", repo_dir: Path | None = None) -> list[SkirmishSpec]:
    """Load skirmish scenarios from --scenarios path, tools/arena-scenarios.json, or fallback."""
    cand: Path | None = None
    if scenarios_path:
        cand = Path(scenarios_path).resolve()
        if not cand.is_file():
            raise FileNotFoundError(f"Scenarios file not found: {cand}")
    else:
        search: list[Path] = []
        if repo_dir is not None:
            search.append(repo_dir / "tools" / "arena-scenarios.json")
        search.append(DEFAULT_SCENARIOS_FILE)
        for p in search:
            if p.is_file():
                cand = p
                break
    if cand is None:
        return list(DEFAULT_SKIRMISHES)

    raw = json.loads(cand.read_text(encoding="utf-8"))
    items = raw.get("scenarios", []) if isinstance(raw, dict) else raw
    if not isinstance(items, list) or not items:
        raise ValueError(f"Scenarios catalog {cand} contains no scenarios")
    specs: list[SkirmishSpec] = []
    for idx, sc in enumerate(items):
        if not isinstance(sc, dict):
            raise ValueError(f"Scenario #{idx} in {cand} is not an object")
        sid = str(sc["id"])
        our_race = str(sc["our_race"])
        enemy_race = str(sc["enemy_race"])
        if our_race not in VALID_RACES:
            raise ValueError(f"Scenario {sid!r} has invalid our_race {our_race!r}")
        if enemy_race not in VALID_RACES:
            raise ValueError(f"Scenario {sid!r} has invalid enemy_race {enemy_race!r}")
        terrain = str(sc.get("terrain", "open"))
        if terrain not in VALID_TERRAINS:
            raise ValueError(f"Scenario {sid!r} has invalid terrain {terrain!r} (valid: {VALID_TERRAINS})")
        tier = str(sc.get("tier", "canonical"))
        if tier not in VALID_TIERS:
            raise ValueError(f"Scenario {sid!r} has invalid tier {tier!r} (valid: {VALID_TIERS})")
        scoring_mode = str(sc.get("scoring_mode", "combat"))
        if scoring_mode not in VALID_SCORING_MODES:
            raise ValueError(f"Scenario {sid!r} has invalid scoring_mode {scoring_mode!r} (valid: {VALID_SCORING_MODES})")
        category = str(sc.get("category", "regression" if tier == "regression" else ("runby-offense" if scoring_mode == "worker-runby" else ("runby-defense" if scoring_mode == "mineral-defense" else "kiting-concave"))))
        if category not in VALID_CATEGORIES:
            raise ValueError(f"Scenario {sid!r} has invalid category {category!r} (valid: {VALID_CATEGORIES})")
        shared_upgs = normalize_upgrades(sc.get("upgrades"))
        p1_upgs = normalize_upgrades(sc.get("p1_upgrades"))
        p2_upgs = normalize_upgrades(sc.get("p2_upgrades"))
        for u in shared_upgs:
            urace = UPGRADE_SPECS[u][0]
            if urace == our_race and u not in p1_upgs:
                p1_upgs.append(u)
            if urace == enemy_race and u not in p2_upgs:
                p2_upgs.append(u)
        p1_pre_b = [str(x) for x in (sc.get("p1_pre_burrowed") or [])]
        p2_pre_b = [str(x) for x in (sc.get("p2_pre_burrowed") or [])]
        pre_s = bool(sc.get("pre_sieged", False))
        p1_u = _parse_unit_entries(sc.get("p1_units") or [], sid, "p1_units", p1_pre_b, pre_s)
        p2_u = _parse_unit_entries(sc.get("p2_units") or [], sid, "p2_units", p2_pre_b, pre_s)
        # Reserve the earlier sites without spawning their armies. The terrain
        # search depends on each preceding formation, including wide offsets.
        prefix = sc.get("placement_prefix", [])
        if not isinstance(prefix, list) or (prefix and len(sc.get("fights", [])) != 1):
            raise ValueError("placement prefix requires one isolated fight")
        if prefix:
            layout = parse_fights({**sc, "fights": prefix + sc["fights"]})
            if layout[0][0].get("objective") == "protect_workers":
                raise ValueError("an open field control cannot replace a worker raid")
            fights = layout[-1:]
        else:
            fights = parse_fights(sc)
        if fights:
            p1_u = [entry for _, own, _ in fights for entry in own]
            p2_u = [entry for _, _, enemy in fights for entry in enemy]
            if fights[0][0].get("objective") == "protect_workers":
                p1_u.append(home_worker_spawn(fights, our_race))
        p1_lt = _parse_loaded_transports(sc.get("p1_loaded_transports"), sid, "p1_loaded_transports")
        p2_lt = _parse_loaded_transports(sc.get("p2_loaded_transports"), sid, "p2_loaded_transports")
        p1_sb = _parse_starter_buildings(sc.get("p1_starter_buildings"), sid)
        p2_wm = str(sc.get("p2_worker_micro", "brawl")).strip() or "brawl"
        if p2_wm not in VALID_P2_WORKER_MICROS:
            raise ValueError(
                f"Scenario {sid!r} has invalid p2_worker_micro {p2_wm!r} (valid: {VALID_P2_WORKER_MICROS})"
            )
        p1_mins = int(sc.get("p1_minerals", 0) or 0)
        p1_gas = int(sc.get("p1_vespene", 0) or 0)
        exp_abs_raw = sc.get("expected_abilities") or []
        exp_abs = [int(x) for x in exp_abs_raw] if isinstance(exp_abs_raw, list) else []
        min_exp_casts = max(1, int(sc.get("min_expected_casts", 1) or 1))
        raw_p1_en = sc.get("p1_energy", None)
        p1_en: float | dict[str, float] | None
        if raw_p1_en is None:
            p1_en = None
        elif isinstance(raw_p1_en, dict):
            p1_en = {str(k): float(v) for k, v in raw_p1_en.items()}
        else:
            p1_en = float(raw_p1_en)
        raw_p2_en = sc.get("p2_energy", None)
        p2_en: float | dict[str, float] | None
        if raw_p2_en is None:
            p2_en = None
        elif isinstance(raw_p2_en, dict):
            p2_en = {str(k): float(v) for k, v in raw_p2_en.items()}
        else:
            p2_en = float(raw_p2_en)
        raw_stalemate = sc.get("stalemate_no_damage_loops", None)
        stalemate_loops = None if raw_stalemate is None else int(raw_stalemate)
        concede_grace = int(sc.get("concede_grace_loops", 0) or 0)
        allow_disengage = bool(sc.get("allow_disengage", False))
        disperse_spawns = bool(sc.get("disperse_spawns", False))
        raw_p1_hp = sc.get("p1_hp_pct", None)
        p1_hp: float | dict[str, float] | None
        if raw_p1_hp is None:
            p1_hp = None
        elif isinstance(raw_p1_hp, dict):
            p1_hp = {str(k): float(v) for k, v in raw_p1_hp.items()}
        else:
            p1_hp = float(raw_p1_hp)
        req_5014 = bool(sc.get("requires_5014", False))
        scen_map = str(sc.get("map", "") or "").strip()
        nc_obj = str(sc.get("non_combat_objective", "") or "").strip()
        nc_params = dict(sc.get("non_combat_params") or {}) if isinstance(sc.get("non_combat_params"), dict) else {}
        if not p1_u and not p1_lt:
            raise ValueError(f"Scenario {sid!r} must have at least one p1_units or p1_loaded_transports entry")
        if scoring_mode != "non-combat" and not p2_u and not p2_lt:
            raise ValueError(f"Scenario {sid!r} must have at least one p2_units or p2_loaded_transports entry")
        specs.append(SkirmishSpec(
            id=sid,
            our_race=our_race,
            enemy_race=enemy_race,
            description=str(sc.get("description", sid)),
            p1_units=p1_u,
            p2_units=p2_u,
            max_loops=int(sc.get("max_loops", DEFAULT_MAX_LOOPS)),
            terrain=terrain,
            high_ground_side=str(sc.get("high_ground_side", "p1")),
            source=str(sc.get("source", "core")),
            tier=tier,
            category=category,
            fast_core=bool(sc.get("fast_core", False)),
            scoring_mode=scoring_mode,
            pass_net_econ_min=float(sc.get("pass_net_econ_min", 0.0)),
            pass_workers_killed_min=int(sc.get("pass_workers_killed_min", 4)),
            origin_match_id=str(sc.get("origin_match_id", "")),
            use_main_base=bool(sc.get("use_main_base", scoring_mode == "mineral-defense")),
            use_p2_main_base=bool(sc.get("use_p2_main_base", scoring_mode == "worker-runby")),
            patterns=[str(p) for p in (sc.get("patterns") or [])],
            p1_upgrades=p1_upgs,
            p2_upgrades=p2_upgs,
            p1_pre_burrowed=p1_pre_b,
            p2_pre_burrowed=p2_pre_b,
            turret_cover=str(sc.get("turret_cover", "")),
            focus_check=sc.get("focus_check"),
            fights=fights,
            home_production=sc.get("home_production", []),
            placement_prefix=layout[:-1] if prefix else [],
            home_workers=bool((fights and (sc.get("home_workers") or sc.get("allow_macro")))
                              or ((sc.get("p2_raid_secondary") or sc.get("p2_breach")) and sc.get("home_workers"))),
            p1_natural_units=_parse_unit_entries(sc.get("p1_natural_units", []), sid, "p1_natural_units"),
            p2_natural_units=_parse_unit_entries(sc.get("p2_natural_units", []), sid, "p2_natural_units"),
            start_like=sc.get("start_like", ""),
            mining_setup_loop=sc.get("mining_setup_loop", 0),
            paired_mining=sc.get("paired_mining", False),
            scout_depot=sc.get("scout_depot", False),
            p2_worker_exit=sc.get("p2_worker_exit"),
            p2_natural_withdraw=sc.get("p2_natural_withdraw"),
            two_base_setup_loop=sc.get("two_base_setup_loop", 0),
            p2_hall_focus_loops=sc.get("p2_hall_focus_loops"),
            p2_feint_loops=int(sc["p2_feint_loops"]) if "p2_feint_loops" in sc else None,
            p1_pre_cloaked=bool(sc.get("p1_pre_cloaked", False)),
            p2_pre_cloaked=bool(sc.get("p2_pre_cloaked", False)),
            p1_pre_armed_nuke=(1 if sc.get("p1_pre_armed_nuke") is True else max(0, int(sc.get("p1_pre_armed_nuke", 0) or 0))),
            p2_pre_armed_nuke=(1 if sc.get("p2_pre_armed_nuke") is True else max(0, int(sc.get("p2_pre_armed_nuke", 0) or 0))),
            pre_sieged=pre_s,
            p1_loaded_transports=p1_lt,
            p2_loaded_transports=p2_lt,
            measure_recovery=sc.get("measure_recovery", False),
            post_clear_tail_loops=max(0, int(sc.get("post_clear_tail_loops", 0) or 0)),
            fixed_runby_window=sc.get("fixed_runby_window", False),
            p2_worker_micro=p2_wm,
            p1_shields=sc.get("p1_shields", {}),
            p2_raid_pairs=sc.get("p2_raid_pairs", []),
            p1_reinforce_loop=sc.get("p1_reinforce_loop"),
            breach_arrivals=sc.get("breach_arrivals", []),
            breach_mining=sc.get("breach_mining", bool(sc.get("p2_breach") and sc.get("home_workers"))),
            breach_hold=sc.get("breach_hold", False),
            breach_anchor=sc.get("breach_anchor"),
            replay_origin=sc.get("replay_origin"),
            p2_breach=sc.get("p2_breach"),
            p2_raid_secondary=sc.get("p2_raid_secondary", ""),
            p2_raid_target=sc.get("p2_raid_target", ""),
            p1_minerals=p1_mins,
            p1_vespene=p1_gas,
            p1_starter_buildings=p1_sb,
            expected_abilities=exp_abs,
            min_expected_casts=min_exp_casts,
            p1_energy=p1_en,
            p2_energy=p2_en,
            p1_hp_pct=p1_hp,
            disperse_spawns=disperse_spawns,
            stalemate_no_damage_loops=stalemate_loops,
            concede_grace_loops=concede_grace,
            allow_disengage=allow_disengage,
            requires_5014=req_5014,
            map=scen_map,
            non_combat_objective=nc_obj,
            non_combat_params=nc_params,
            allow_macro=bool(sc.get("allow_macro", False)),
        ))
    return specs


def validate_scenarios(specs: list[SkirmishSpec]) -> list[str]:
    """Run deep structural, uniqueness, race/upgrade, and category coverage checks."""
    errs: list[str] = []
    seen_ids: set[str] = set()
    cats_present: set[str] = set()
    fast_core_cats: set[str] = set()
    by_id = {s.id: s for s in specs}
    for s in specs:
        if not isinstance(s.start_like, str):
            errs.append(f"{s.id}: start_like requires a scenario ID")
        elif s.start_like:
            parent = by_id.get(s.start_like)
            if (not parent or parent.start_like
                    or (s.map, s.our_race, s.enemy_race) != (parent.map, parent.our_race, parent.enemy_race)):
                errs.append(f"{s.id}: start_like needs an independent scenario on the same map and matchup")
        if s.id in seen_ids:
            errs.append(f"Duplicate scenario id: {s.id!r}")
        seen_ids.add(s.id)
        if s.max_loops < 120 or s.max_loops > 3600:
            errs.append(f"{s.id}: unreasonable max_loops={s.max_loops}")
        for side_lbl, entries in (("p1", s.p1_units), ("p2", s.p2_units)):
            for uname, cnt, dx, dy in entries:
                if cnt <= 0:
                    errs.append(f"{s.id}: {side_lbl} unit {uname!r} has non-positive count {cnt}")
                # Replay coordinates can include other bases across the map.
                remote = s.breach_anchor and side_lbl == "p1" and uname in ("nexus", "pylon")
                limit = 128 if remote else 25
                if not (-limit <= dx <= limit and -limit <= dy <= limit):
                    errs.append(f"{s.id}: {side_lbl} unit {uname!r} offset ({dx}, {dy}) out of bounds")
        for u in s.p1_upgrades:
            ur = UPGRADE_SPECS[u][0]
            if ur != s.our_race:
                errs.append(f"{s.id}: p1_upgrade {u!r} ({ur}) mismatches our_race={s.our_race!r}")
        for u in s.p2_upgrades:
            ur = UPGRADE_SPECS[u][0]
            if ur != s.enemy_race:
                errs.append(f"{s.id}: p2_upgrade {u!r} ({ur}) mismatches enemy_race={s.enemy_race!r}")
        if s.p2_worker_exit is not None and not valid_worker_exit(s):
            errs.append(f"{s.id}: p2_worker_exit needs a mining runby, workers, ordered departure and resume loops and distinct targets")
        if not isinstance(s.fixed_runby_window, bool) or (
            s.fixed_runby_window and (s.scoring_mode != "worker-runby" or not s.use_p2_main_base)
        ):
            errs.append(f"{s.id}: fixed_runby_window requires a boolean and a main-base runby")
        if not isinstance(s.measure_recovery, bool) or (
            s.measure_recovery and (s.scoring_mode != "mineral-defense" or not is_p2_worker_rush_spec(s))
        ):
            errs.append(f"{s.id}: measure_recovery requires a boolean and a worker rush defense")
        if s.p2_worker_micro not in VALID_P2_WORKER_MICROS:
            errs.append(f"{s.id}: invalid p2_worker_micro={s.p2_worker_micro!r}")
        if s.p2_worker_micro != "brawl" and not is_p2_worker_rush_spec(s):
            errs.append(f"{s.id}: p2_worker_micro={s.p2_worker_micro!r} requires a pure P2 worker rush")
        if s.home_production != [] and not valid_home_production(s):
            errs.append(f"{s.id}: home_production requires simultaneous macro fights and "
                        "[loop, race structure, dx, dy] entries within 4 to 20 tiles of home")
        if s.p1_minerals < 0 or s.p1_minerals > 2000:
            errs.append(f"{s.id}: p1_minerals={s.p1_minerals} out of [0, 2000]")
        if s.p1_vespene < 0 or s.p1_vespene > 5000:
            errs.append(f"{s.id}: p1_vespene={s.p1_vespene} out of [0, 5000]")
        if s.p1_pre_armed_nuke < 0 or s.p1_pre_armed_nuke > 4:
            errs.append(f"{s.id}: p1_pre_armed_nuke={s.p1_pre_armed_nuke} out of [0, 4]")
        elif s.p1_pre_armed_nuke > 0 and s.our_race != "Terran":
            errs.append(f"{s.id}: p1_pre_armed_nuke requires our_race='Terran'")
        if s.p2_pre_armed_nuke < 0 or s.p2_pre_armed_nuke > 4:
            errs.append(f"{s.id}: p2_pre_armed_nuke={s.p2_pre_armed_nuke} out of [0, 4]")
        elif s.p2_pre_armed_nuke > 0 and s.enemy_race != "Terran":
            errs.append(f"{s.id}: p2_pre_armed_nuke requires enemy_race='Terran'")
        if s.turret_cover and (
            s.turret_cover not in ("mineral-line", "distant")
            or s.scoring_mode != "mineral-defense"
            or sum(n for name, n, _, _ in s.p1_units if name == "missile-turret") != 1
            or len(s.p2_units) != 1 or s.p2_units[0][0] != "banshee"
        ):
            errs.append(f"{s.id}: turret_cover requires mineral-line or distant cover, one turret and a Banshee group")
        if s.focus_check is not None and not valid_focus_check(s):
            errs.append(f"{s.id}: focus_check needs a ranged shooter, guards, one target and valid reach counts")
        if (type(s.mining_setup_loop) is not int or s.mining_setup_loop < 0
                or (s.mining_setup_loop and not s.paired_mining)):
            errs.append(f"{s.id}: mining_setup_loop requires paired mining and a nonnegative loop")
        if not isinstance(s.paired_mining, bool) or (s.paired_mining and (
                not s.use_main_base or s.use_p2_main_base or s.scoring_mode != "mineral-defense"
                or s.allow_macro or s.p1_natural_units or s.p2_natural_units or s.fights
                or not any(UNIT_IDS.get(name) in WORKER_IDS for name, *_ in s.p1_units)
                or s.p1_minerals or s.p1_vespene or s.p1_starter_buildings
                or s.p1_loaded_transports or s.p2_loaded_transports)):
            errs.append(f"{s.id}: paired_mining needs an isolated single-line mineral defense")
        if not isinstance(s.scout_depot, bool) or (s.scout_depot and (
                s.our_race != "Terran" or not s.allow_macro or not s.p1_natural_units
                or s.p2_natural_withdraw is not None)):
            errs.append(f"{s.id}: scout_depot requires a Terran two-base macro defense")
        shelter = s.id.startswith("sc2-def-shelter-")
        if type(s.two_base_setup_loop) is not int or s.two_base_setup_loop < 0:
            errs.append(f"{s.id}: expected a nonnegative two-base setup loop")
        if (s.two_base_setup_loop or s.p2_hall_focus_loops is not None) and (
                not (s.p1_natural_units and s.p2_natural_units) or s.p2_natural_withdraw or s.scout_depot):
            errs.append(f"{s.id}: timed attacks require two isolated contested lines")
        if s.p2_hall_focus_loops is not None and (
                type(s.p2_hall_focus_loops) is not int or not 0 <= s.p2_hall_focus_loops <= s.max_loops):
            errs.append(f"{s.id}: expected a hall focus duration within the fight")
        if shelter and (s.p2_natural_units or s.p2_natural_withdraw is not None or s.scout_depot):
            errs.append(f"{s.id}: shelter requires an unopposed natural without a scout depot")
        if s.p1_natural_units or s.p2_natural_units or s.id.startswith("sc2-def-dual-") or shelter:
            if (not s.use_main_base or s.use_p2_main_base or s.scoring_mode != "mineral-defense"
                    or (s.allow_macro and not s.scout_depot) or s.p2_feint_loops is not None or s.focus_check
                    or s.p1_loaded_transports or s.p2_loaded_transports or s.p1_starter_buildings):
                errs.append(f"{s.id}: two-base drills require isolated mineral defense")
            for defenders, attackers, required in ((s.p1_units, s.p2_units, True),
                                                    (s.p1_natural_units, s.p2_natural_units, not shelter)):
                if ((required and not attackers) or not any(UNIT_IDS[u] in WORKER_IDS for u, *_ in defenders)
                        or any(UNIT_IDS[u] in TOWNHALL_IDS for u, *_ in defenders)
                        or any(UNIT_IDS[u] in WORKER_IDS | STRUCTURE_IDS | PURE_UNARMED_IDS for u, *_ in attackers)
                        or any(n < 1 or not math.hypot(x, y) <= 12 for _, n, x, y in defenders + attackers)):
                    errs.append(f"{s.id}: both bases require workers and each raid needs mobile attackers within 12 tiles")
        retreat = s.p2_natural_withdraw
        if retreat is not None and not (
            s.p1_natural_units and isinstance(retreat, list) and len(retreat) == 2
            and all(type(t) is int for t in retreat) and 0 < retreat[0] < retreat[1] <= s.max_loops
        ):
            errs.append(f"{s.id}: p2_natural_withdraw needs two bases and ordered exit and return loops")
        if not isinstance(s.p1_shields, dict) or any(
            kind not in {name for name, *_ in s.p1_units}
            or type(value) not in (int, float) or not math.isfinite(value) or value <= 0
            for kind, value in s.p1_shields.items()
        ):
            errs.append(f"{s.id}: p1_shields needs positive points for starting units")
        if s.p2_raid_pairs != []:
            prior = 0
            valid = s.p2_raid_secondary and s.home_workers and isinstance(s.p2_raid_pairs, list)
            for pair in s.p2_raid_pairs if valid else ():
                if (not isinstance(pair, list) or len(pair) != 3 or type(pair[0]) is not int
                        or not prior + 8 <= pair[0] < s.max_loops or pair[0] % 4
                        or not all(type(v) in (int, float) and abs(v) <= 20 for v in pair[1:])):
                    valid = False
                    break
                prior = pair[0]
            if not valid:
                errs.append(f"{s.id}: p2_raid_pairs requires a split raid with home workers and ordered "
                            "[loop, dx, dy] pairs on four-loop steps at least eight loops apart")
        if s.p1_reinforce_loop is not None:
            mobile = [(kind, n) for kind, n, *_ in s.p1_units if UNIT_IDS.get(kind) not in STRUCTURE_IDS]
            if (not s.p2_raid_secondary or not s.home_workers or mobile != [("zealot", 1)]
                    or type(s.p1_reinforce_loop) is not int
                    or not 192 <= s.p1_reinforce_loop < s.max_loops or s.p1_reinforce_loop % 4):
                errs.append(f"{s.id}: p1_reinforce_loop needs a split raid with one Zealot, home workers "
                            "and a multiple of four after the first checkpoint and before the end")
        if s.breach_arrivals != []:
            valid = s.breach_anchor and s.p2_breach and isinstance(s.breach_arrivals, list)
            for arrival in s.breach_arrivals if valid else ():
                if (not isinstance(arrival, list) or len(arrival) != 3
                        or type(arrival[0]) is not int or not 4 <= arrival[0] < s.max_loops or arrival[0] % 4
                        or not all(type(v) in (int, float) and abs(v) <= 25 for v in arrival[1:])):
                    valid = False
                    break
            if not valid:
                errs.append(f"{s.id}: breach_arrivals needs a map anchor and one [loop, dx, dy] per Zergling on four-loop steps")
        if type(s.breach_mining) is not bool or (s.breach_mining and not s.p2_breach):
            errs.append(f"{s.id}: breach_mining needs a breach drill and a boolean flag")
        if type(s.breach_hold) is not bool or (s.breach_hold and not s.breach_anchor):
            errs.append(f"{s.id}: breach_hold needs a fixed breach_anchor and a boolean flag")
        if s.breach_anchor is not None and (
                s.p2_breach is None or not isinstance(s.breach_anchor, list) or len(s.breach_anchor) != 2
                or not all(type(n) in (int, float) and 0 < n < 512 and int(n) == n for n in s.breach_anchor)):
            errs.append(f"{s.id}: breach_anchor needs a Pylon tile and a breach drill")
        if s.p2_breach is not None:
            path = s.p2_breach
            mobile = [(k, n) for k, n, *_ in s.p1_units if UNIT_IDS.get(k) not in STRUCTURE_IDS]
            escorts = [(k, n) for k, n in mobile if k != "zealot"]
            if (not isinstance(path, list) or len(path) != 3 or path[0] not in ("run", "fight", "attack")
                    or not all(type(v) in (int, float) and math.isfinite(v) for v in path[1:])
                    or not (4 if s.breach_anchor else 5) <= math.hypot(*path[1:]) <= (60 if s.breach_anchor else 15)
                    or s.p2_raid_target or s.p2_raid_secondary or s.fights or s.p2_feint_loops is not None
                    or s.use_main_base or s.use_p2_main_base or not s.allow_macro or not s.home_workers
                    or s.terrain != "open" or s.scoring_mode != "combat" or s.focus_check
                    or s.p1_natural_units or s.p2_natural_units or s.enemy_race != "Zerg"
                    or s.our_race != "Protoss" or s.p1_loaded_transports or s.p2_loaded_transports
                    or s.p1_starter_buildings or not any(k == "pylon" and x == y == 0 for k, _, x, y in s.p1_units)
                    or {kind for kind, *_ in s.p2_units} != {"zergling"}
                    or sum(n for k, n in mobile if k == "zealot") != 1
                    or (escorts and not s.breach_anchor)
                    or any(k not in ("adept", "stalker", "sentry") for k, _ in escorts)):
                errs.append(f"{s.id}: p2_breach needs an open one-Zealot macro drill, Zerglings "
                            "and [run, fight or attack, dx, dy] behind the wall")
        if s.p2_raid_secondary != "" and (
            not s.p2_raid_target or not isinstance(s.p2_raid_secondary, str)
            or s.p2_raid_secondary == s.p2_raid_target or len(s.p2_units) != 2
            or UNIT_IDS.get(s.p2_raid_secondary) not in STRUCTURE_IDS
            or not any(kind == s.p2_raid_secondary for kind, *_ in s.p1_units)
            or (s.home_workers and (not s.allow_macro or s.use_main_base or s.use_p2_main_base
                                    or any(UNIT_IDS.get(kind) in WORKER_IDS for kind, *_ in s.p1_units)))
        ):
            errs.append(f"{s.id}: p2_raid_secondary requires two packs and a different building. "
                        "Optional home workers need macro and a separate battlefield without workers.")
        if s.p2_raid_target != "" and (
            not isinstance(s.p2_raid_target, str)
            or UNIT_IDS.get(s.p2_raid_target) not in STRUCTURE_IDS
            or sum(n for kind, n, *_ in s.p1_units if kind == s.p2_raid_target) != 1
            or s.enemy_race != "Zerg" or {kind for kind, *_ in s.p2_units} != {"zergling"}
            or s.scoring_mode != "combat" or s.fights or s.p2_feint_loops is not None
            or s.p1_natural_units or s.p2_natural_units or s.focus_check
        ):
            errs.append(f"{s.id}: p2_raid_target requires one named structure and a Zergling combat drill")
        if s.p2_feint_loops is not None and (
            not 0 <= s.p2_feint_loops < s.max_loops
            or not s.use_main_base or s.use_p2_main_base or s.scoring_mode != "mineral-defense"
            or sum(n for name, n, _, _ in s.p1_units if name == "photon-cannon") != 1
            or not {"zealot", "pylon", "probe"} <= {name for name, *_ in s.p1_units}
            or len(s.p2_units) != 1 or s.p2_units[0][0] != "zergling"
        ):
            errs.append(f"{s.id}: p2_feint_loops requires a timed Zergling feint against a Cannon and Zealots at home")
        if s.p1_starter_buildings and not s.use_main_base:
            errs.append(f"{s.id}: p1_starter_buildings requires use_main_base=true")
        for sb_idx, sb in enumerate(s.p1_starter_buildings):
            bname = sb["unit"]
            bspec = STARTER_BUILDING_SPECS.get(bname)
            if bspec is None:
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] unknown building {bname!r}")
                continue
            if bspec["race"] != s.our_race:
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] {bname!r} ({bspec['race']}) mismatches our_race={s.our_race!r}")
            prog = float(sb.get("progress", 1.0))
            if prog <= 0.0 or prog > 1.0:
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] {bname!r} progress={prog} out of (0, 1]")
            if sb.get("halted") and prog >= 0.99:
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] {bname!r} halted=true requires progress < 1.0")
            if sb.get("halted") and s.our_race != "Terran":
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] {bname!r} halted=true is only valid for Terran")
            if abs(float(sb.get("dx", 0.0))) > 25.0 or abs(float(sb.get("dy", 0.0))) > 25.0:
                errs.append(f"{s.id}: p1_starter_buildings[{sb_idx}] {bname!r} offset out of bounds")
        if s.scoring_mode == "mineral-defense":
            if not s.use_main_base:
                errs.append(f"{s.id}: mineral-defense should enable use_main_base")
            if not any(UNIT_IDS[u] in WORKER_IDS for u, _, _, _ in s.p1_units):
                errs.append(f"{s.id}: mineral-defense requires P1 mining workers")
        if s.scoring_mode == "worker-runby":
            if not s.use_p2_main_base:
                errs.append(f"{s.id}: worker-runby should enable use_p2_main_base")
            if not any(UNIT_IDS[u] in WORKER_IDS for u, _, _, _ in s.p2_units):
                errs.append(f"{s.id}: worker-runby requires P2 mining workers")
            if s.pass_workers_killed_min <= 0:
                errs.append(f"{s.id}: worker-runby requires pass_workers_killed_min > 0")
        if s.scoring_mode == "non-combat":
            if s.non_combat_objective not in VALID_NON_COMBAT_OBJECTIVES:
                errs.append(
                    f"{s.id}: non-combat requires valid non_combat_objective in {VALID_NON_COMBAT_OBJECTIVES}, got {s.non_combat_objective!r}"
                )
            pmin = float(s.non_combat_params.get("pass_score_min", 70.0))
            if pmin <= 0.0 or pmin > 100.0:
                errs.append(f"{s.id}: non_combat_params.pass_score_min={pmin} out of (0, 100]")
        if s.replay_origin is not None:
            if (not s.map or s.terrain not in ("open", "natural-expand")
                    or s.scoring_mode != "combat" or s.use_main_base or s.use_p2_main_base
                    or s.breach_anchor or s.fights or s.non_combat_params.get("p2_natural")
                    or not isinstance(s.replay_origin, list) or len(s.replay_origin) != 2
                    or not all(type(v) in (int, float) and 0 < v < 512 for v in s.replay_origin)):
                errs.append(f"{s.id}: replay_origin needs a fixed map and one combat site with two coordinates")
        if s.map and not s.map.endswith(".SC2Map"):
            errs.append(f"{s.id}: map override {s.map!r} must end with '.SC2Map'")
        if s.use_main_base and s.use_p2_main_base:
            errs.append(f"{s.id}: cannot set both use_main_base and use_p2_main_base")
        for ab_id in s.expected_abilities:
            if int(ab_id) <= 0:
                errs.append(f"{s.id}: invalid expected_abilities entry {ab_id!r}")
        if s.p1_energy is not None:
            en_vals = list(s.p1_energy.values()) if isinstance(s.p1_energy, dict) else [s.p1_energy]
            for ev in en_vals:
                if ev < 0.0 or ev > 200.0:
                    errs.append(f"{s.id}: p1_energy value {ev} out of [0, 200]")
        if s.p2_energy is not None:
            en_vals2 = list(s.p2_energy.values()) if isinstance(s.p2_energy, dict) else [s.p2_energy]
            for ev in en_vals2:
                if ev < 0.0 or ev > 200.0:
                    errs.append(f"{s.id}: p2_energy value {ev} out of [0, 200]")
        if s.stalemate_no_damage_loops is not None and (
            type(s.stalemate_no_damage_loops) is not int or s.stalemate_no_damage_loops < 0
        ):
            errs.append(f"{s.id}: stalemate_no_damage_loops must be a nonnegative integer")
        if type(s.concede_grace_loops) is not int or s.concede_grace_loops < 0:
            errs.append(f"{s.id}: concede_grace_loops must be a nonnegative integer")
        if not isinstance(s.allow_disengage, bool):
            errs.append(f"{s.id}: allow_disengage must be a boolean")
        if not isinstance(s.disperse_spawns, bool):
            errs.append(f"{s.id}: disperse_spawns must be a boolean")
        if s.p1_hp_pct is not None:
            hp_vals = list(s.p1_hp_pct.values()) if isinstance(s.p1_hp_pct, dict) else [s.p1_hp_pct]
            for hv in hp_vals:
                if hv <= 0.05 or hv > 1.0:
                    errs.append(f"{s.id}: p1_hp_pct value {hv} out of (0.05, 1.0]")
        cats_present.add(s.category)
        if s.fast_core:
            fast_core_cats.add(s.category)
    missing_fc = sorted((cats_present - {"non-combat"}) - fast_core_cats)
    if missing_fc and fast_core_cats:
        errs.append(f"Categories missing from fast_core (--suite core): {missing_fc}")
    return errs


def print_scenario_listing(specs: list[SkirmishSpec], validated: bool = False) -> None:
    """Print human-readable Tactics Arena 3.0 catalog summary and per-scenario rows."""
    by_cat: dict[str, int] = {}
    by_cat_fc: dict[str, int] = {}
    by_tier: dict[str, int] = {}
    by_race: dict[str, int] = {}
    by_mode: dict[str, int] = {}
    for s in specs:
        by_cat[s.category] = by_cat.get(s.category, 0) + 1
        if s.fast_core:
            by_cat_fc[s.category] = by_cat_fc.get(s.category, 0) + 1
        by_tier[s.tier] = by_tier.get(s.tier, 0) + 1
        by_race[s.our_race] = by_race.get(s.our_race, 0) + 1
        by_mode[s.scoring_mode] = by_mode.get(s.scoring_mode, 0) + 1
    fc_total = sum(1 for s in specs if s.fast_core)
    status_tag = " [VALIDATED OK]" if validated else ""
    print(f"Mothman Real-SC2 Tactics Arena 3.0 Catalog{status_tag}: {len(specs)} scenarios ({fc_total} fast_core)")
    print(f"  By tier   : " + ", ".join(f"{k}={by_tier.get(k, 0)}" for k in VALID_TIERS if by_tier.get(k, 0)))
    print(f"  By race   : " + ", ".join(f"{k}={by_race.get(k, 0)}" for k in VALID_RACES if by_race.get(k, 0)))
    print(f"  By scoring: " + ", ".join(f"{k}={by_mode.get(k, 0)}" for k in VALID_SCORING_MODES if by_mode.get(k, 0)))
    print("  By category (total / fast_core):")
    for cat in VALID_CATEGORIES:
        if by_cat.get(cat, 0):
            print(f"    - {cat:<20s}: {by_cat[cat]:3d} total ({by_cat_fc.get(cat, 0):2d} core)")
    print("")
    for idx, s in enumerate(specs, 1):
        fc_mk = "*" if s.fast_core else " "
        lt_tag = ""
        if s.p1_loaded_transports or s.p2_loaded_transports:
            lt_tag += f" [loaded:{len(s.p1_loaded_transports)}/{len(s.p2_loaded_transports)}]"
        if s.p2_worker_micro != "brawl":
            lt_tag += f" [{s.p2_worker_micro}]"
        if s.p1_starter_buildings:
            lt_tag += f" [bldgs:{len(s.p1_starter_buildings)}]"
        if s.p1_minerals > 0:
            lt_tag += f" [{s.p1_minerals}M]"
        print(
            f"{idx:3d}. [{fc_mk}] {s.id:<58s} {s.our_race[0]}v{s.enemy_race[0]} "
            f"| {s.category:<18s} | {s.scoring_mode:<15s} | {s.terrain:<19s}{lt_tag}"
        )


def resolve_effective_suite(
    suite_arg: str,
    scenario_filter: str = "",
    category_filter: str = "",
    scenario_ids: str = "",
) -> str:
    """Default to `core` (~65 flagship scenarios) unless narrowed by --scenario/--category/--scenario-ids."""
    s = (suite_arg or "").strip().lower()
    if s in ("core", "all"):
        return s
    if scenario_filter or category_filter or scenario_ids:
        return "all"
    return "core"


def filter_scenarios(
    scenarios: list[SkirmishSpec],
    race: str,
    scenario_filter: str = "",
    enemy_race: str = "",
    terrain_filter: str = "",
    source_filter: str = "",
    tier_filter: str = "",
    category_filter: str = "",
    suite_filter: str = "all",
) -> list[SkirmishSpec]:
    """Filter scenarios by suite, our_race, enemy_race, terrain, source, tier, category, and id substring."""
    out = list(scenarios)
    if suite_filter and suite_filter.lower() == "core":
        fc = [s for s in out if s.fast_core]
        if fc:
            out = fc
    if race.lower() != "all":
        out = [s for s in out if s.our_race.lower() == race.lower()]
    if enemy_race and enemy_race.lower() != "all":
        out = [s for s in out if s.enemy_race.lower() == enemy_race.lower()]
    if terrain_filter:
        tf = terrain_filter.lower()
        out = [s for s in out if s.terrain.lower() == tf]
    if source_filter:
        sf = source_filter.lower()
        out = [s for s in out if s.source.lower() == sf]
    if tier_filter and tier_filter.lower() != "all":
        trf = tier_filter.lower()
        out = [s for s in out if s.tier.lower() == trf]
    if category_filter and category_filter.lower() != "all":
        want_cats = {c.strip().lower() for c in category_filter.split(",") if c.strip()}
        out = [s for s in out if s.category.lower() in want_cats]
    if scenario_filter:
        needles = [tok.strip().lower() for tok in scenario_filter.split(",") if tok.strip()]
        if needles:
            out = [s for s in out if any(n in s.id.lower() for n in needles)]
    if not out:
        raise ValueError(
            f"No scenarios matched suite={suite_filter!r} race={race!r} enemy_race={enemy_race!r} "
            f"terrain={terrain_filter!r} source={source_filter!r} tier={tier_filter!r} "
            f"category={category_filter!r} scenario={scenario_filter!r}"
        )
    return out


def shard_scenarios(
    specs: list[SkirmishSpec],
    shard_index: int = 0,
    shard_count: int = 1,
) -> list[SkirmishSpec]:
    """Deterministically partition scenarios via interleaved slicing `specs[shard_index::shard_count]`.

    Across 0 <= shard_index < shard_count, the union equals the full scenario list and shards
    are pairwise disjoint, balancing races and categories across shards.
    """
    sc = int(shard_count)
    si = int(shard_index)
    if sc < 1:
        raise ValueError(f"--shard-count must be >= 1, got {sc}")
    if si < 0 or si >= sc:
        raise ValueError(f"--shard-index must satisfy 0 <= shard_index < shard_count ({sc}), got {si}")
    if sc == 1:
        return list(specs)
    return list(specs[si::sc])


def read_repo_revision_meta(repo_dir: Path | str) -> dict[str, str]:
    """Read revision attribution from `.snapshot_meta.json`, falling back to `jj` or `git`."""
    rdir = Path(repo_dir)
    meta_path = rdir / ".snapshot_meta.json"
    if meta_path.is_file():
        try:
            raw = json.loads(meta_path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                rev_id = str(
                    raw.get("rev_id")
                    or raw.get("commit_id")
                    or raw.get("jj_change_id")
                    or ""
                ).strip()
                commit_id = str(raw.get("commit_id") or rev_id).strip()
                rev_label = str(raw.get("rev_label") or raw.get("label") or "").strip()
                if rev_id or commit_id:
                    return {
                        "rev_id": rev_id or commit_id,
                        "commit_id": commit_id or rev_id,
                        "rev_label": rev_label,
                    }
        except (OSError, ValueError, TypeError):
            pass

    if (rdir / ".jj").exists():
        try:
            proc = subprocess.run(
                [
                    "jj",
                    "log",
                    "-r",
                    "@",
                    "--no-graph",
                    "-T",
                    'change_id.short(8) ++ "\\t" ++ commit_id.short(8) ++ "\\t" ++ description.first_line()',
                ],
                cwd=str(rdir),
                capture_output=True,
                text=True,
                timeout=2.0,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                parts = proc.stdout.rstrip("\r\n").split("\t")
                chg = parts[0].strip() if len(parts) > 0 else ""
                cid = parts[1].strip() if len(parts) > 1 else ""
                desc = parts[2].strip() if len(parts) > 2 else ""
                if chg or cid:
                    rev_id = f"{chg}_{cid}" if (chg and cid) else (cid or chg)
                    return {
                        "rev_id": rev_id,
                        "commit_id": cid or chg,
                        "rev_label": desc,
                    }
        except (OSError, subprocess.SubprocessError):
            pass

    if (rdir / ".git").exists():
        try:
            proc = subprocess.run(
                ["git", "rev-parse", "--short=8", "HEAD"],
                cwd=str(rdir),
                capture_output=True,
                text=True,
                timeout=2.0,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                cid = proc.stdout.strip()
                lbl = ""
                try:
                    bproc = subprocess.run(
                        ["git", "rev-parse", "--abbrev-ref", "HEAD"],
                        cwd=str(rdir),
                        capture_output=True,
                        text=True,
                        timeout=2.0,
                    )
                    if bproc.returncode == 0:
                        btxt = bproc.stdout.strip()
                        if btxt and btxt != "HEAD":
                            lbl = btxt
                except (OSError, subprocess.SubprocessError):
                    pass
                return {
                    "rev_id": cid,
                    "commit_id": cid,
                    "rev_label": lbl,
                }
        except (OSError, subprocess.SubprocessError):
            pass

    return {"rev_id": "unknown", "commit_id": "unknown", "rev_label": ""}


def compute_step_p95_ms(step_ms_samples: list[float]) -> float:
    """Compute p95 bot step latency in milliseconds from per-step samples."""
    if not step_ms_samples:
        return 0.0
    vals = sorted(float(x) for x in step_ms_samples if float(x) >= 0.0)
    if not vals:
        return 0.0
    idx = min(len(vals) - 1, int(math.ceil(0.95 * len(vals))) - 1)
    return round(vals[max(0, idx)], 2)


def runby_result(scen: SkirmishSpec, state: dict[str, Any]) -> dict[str, Any]:
    """Use the same worker and trade thresholds at the checkpoint and finish."""
    kills = max(0, state["p2_w_start_cnt"] - state["p2_w_alive_cnt"])
    lost = round(max(0.0, state["p1_start_val"] - state["p1_rem_val"]), 1)
    combat = round(max(0.0, state["p2_start_val"] - state["p2_rem_val"] - 50.0 * kills), 1)
    score = round(kills * 100.0 - 0.5 * lost + 0.5 * combat, 1)
    return {
        "enemy_workers_killed": kills,
        "our_units_lost_val": lost,
        "enemy_combat_killed_val": combat,
        "runby_score": score,
        "passed": kills >= scen.pass_workers_killed_min and score > 0.0,
    }


def runby_window(state: dict[str, Any], elapsed: int, limit: int) -> dict[str, Any]:
    """A captured match end cannot substitute for the requested economy window."""
    hall = state.get("runby_hall")
    owner_loop = state.get("p2_own_units_loop")
    start = state.get("fight_start_loop")
    exact = (start is not None and owner_loop == start + elapsed and elapsed == limit
             and hall is not None and state.get("runby_minerals_loop") == owner_loop
             and state.get("runby_start_valid") is True)
    return {"complete": exact, "owner_loop": owner_loop, "limit": limit,
            "hall_remaining": hall, "hall_lost_at": state.get("runby_hall_lost"),
            "workers_cleared_at": state.get("runby_workers_cleared")}


def runby_stop(scen: SkirmishSpec, state: dict[str, Any], raiders: list[Any],
               elapsed: int, quiet: int) -> tuple[str | None, int]:
    """Allow travel and redeployment until the raid budget expires."""
    if getattr(scen, "fixed_runby_window", False):
        if state["p2_w_alive_cnt"] == 0 and state["p2_w_start_cnt"] > 0:
            state.setdefault("runby_workers_cleared", elapsed)
        return ("runby_complete" if elapsed >= scen.max_loops else None), 0
    if state["p2_w_alive_cnt"] == 0 and state["p2_w_start_cnt"] > 0:
        return "runby_workers_wiped", 1
    warp = (elapsed < 448 and any(u.unit_type in (81, 136) for u in raiders)
            and any(u.unit_type == 133 for u in raiders))
    nydus = elapsed < 560 and any(
        u.unit_type == 142 or (u.unit_type == 95 and getattr(u, "passengers", ()))
        for u in raiders
    )
    if not (warp or nydus) and (not raiders or state["p1_combat_alive_cnt"] == 0):
        return "runby_raiders_spent", 0
    if elapsed >= scen.max_loops:
        return "runby_complete", 0
    # Record what the previous no-damage rule would have scored once per raid.
    lull_limit = getattr(scen, "stalemate_no_damage_loops", None)
    if lull_limit is None:
        lull_limit = STALEMATE_NO_DAMAGE_LOOPS
    if (not (warp or nydus) and "runby_first_lull" not in state
            and lull_limit > 0 and min(elapsed, quiet) >= lull_limit):
        state["runby_first_lull"] = {
            "elapsed_frames": elapsed,
            "our_surviving_val": round(state["p1_rem_val"], 1),
            **runby_result(scen, state),
        }
    return None, 0


def format_stream_jsonl_record(
    rec: dict[str, Any],
    rev_meta: dict[str, str] | None = None,
    opp_mode: str = "dummy",
    shard_index: int = 0,
    shard_count: int = 1,
) -> dict[str, Any]:
    """Build one compact, self-contained JSONL record for live continuous-eval streaming."""
    rm = rev_meta or {}
    eff_opp = str(rec.get("opponent_mode") or opp_mode or "dummy")
    win_tag = "Mothman-P1" if eff_opp == "self" else "Mothman"
    winner = str(rec.get("winner") or "")
    passed = bool(rec["passed"]) if "passed" in rec else (winner == win_tag)
    our_surv = round(float(rec.get("our_surviving_val", 0.0)), 1)
    en_surv = round(float(rec.get("enemy_surviving_val", 0.0)), 1)
    win_margin = (
        round(float(rec["win_margin"]), 1)
        if "win_margin" in rec
        else round(our_surv - en_surv, 1)
    )
    elapsed_frames = int(rec.get("elapsed_frames", rec.get("loops_simulated", 0)) or 0)
    sid = str(rec.get("scenario_id") or rec.get("id") or "")
    payload: dict[str, Any] = {
        "rev_id": str(rm.get("rev_id") or rec.get("rev_id") or "unknown"),
        "commit_id": str(rm.get("commit_id") or rec.get("commit_id") or "unknown"),
        "rev_label": str(rm.get("rev_label") or rec.get("rev_label") or ""),
        "opponent_mode": eff_opp,
        "scenario_id": sid,
        "id": sid,
        "tier": str(rec.get("tier") or ""),
        "category": str(rec.get("category") or ""),
        "terrain": str(rec.get("terrain") or ""),
        "fast_core": bool(rec.get("fast_core", False)),
        "scoring_mode": str(rec.get("scoring_mode") or "combat"),
        "race": str(rec.get("race") or ""),
        "enemy_race": str(rec.get("enemy_race") or ""),
        "bot": str(rec.get("bot") or ""),
        "p2_bot": str(rec.get("p2_bot") or ""),
        "winner": winner,
        "win_type": str(rec.get("win_type") or ""),
        "end_reason": str(rec.get("end_reason") or ""),
        "passed": passed,
        "trade_ratio": float(rec.get("trade_ratio", 0.0)),
        "win_margin": win_margin,
        "our_surviving_val": our_surv,
        "enemy_surviving_val": en_surv,
        "p1_lost_val": float(rec.get("p1_lost_val", 0.0)),
        "p2_lost_val": float(rec.get("p2_lost_val", 0.0)),
        "elapsed_frames": elapsed_frames,
        "loops_simulated": elapsed_frames,
        "wall_ms": float(rec.get("wall_ms", 0.0)),
        "step_p95_ms": float(rec.get("step_p95_ms", 0.0)),
        "allow_macro": bool(rec.get("allow_macro", False)),
        "macro_ability_cmds": int(rec.get("macro_ability_cmds", 0) or 0),
        "concave_arc_width": float(rec.get("concave_arc_width", 0.0)),
        "role_inversion_pct": float(rec.get("role_inversion_pct", 0.0)),
        "anti_splash_clump_score": float(rec.get("anti_splash_clump_score", 0.0)),
        "dps_active_pct": float(rec.get("dps_active_pct", 0.0)),
        "shard_index": int(shard_index),
        "shard_count": int(shard_count),
        "finished_at": str(rec.get("finished_at") or datetime.now(timezone.utc).isoformat()),
    }
    if rec.get("formation_check"):
        payload["formation_check"] = rec["formation_check"]
    if rec.get("opening_condition"):
        payload["opening_condition"] = rec["opening_condition"]
        payload["start_loop"] = rec["start_loop"]
    if "setup_deaths_filtered" in rec:
        payload["setup_deaths_filtered"] = rec["setup_deaths_filtered"]
    if rec.get("duel_seed") is not None:
        payload["duel_seed"] = rec["duel_seed"]
    if rec.get("turret_cover"):
        for key in ("turret_cover", "turret_xy", "banshee_xy", "banshee_distances",
                    "mineral_patches", "covered_patches", "turret_cover_valid"):
            payload[key] = rec.get(key)
    if "player_contact" in rec:
        payload["player_contact"] = rec["player_contact"]
    if "cloak_setup" in rec:
        payload["cloak_setup"] = rec["cloak_setup"]
        payload["detector_attack_orders"] = rec["detector_attack_orders"]
    if "focus_check" in rec:
        for key in ("focus_check", "focus_setup", "focus_valid", "focus"):
            payload[key] = rec.get(key)
    if "concurrent" in rec:
        payload["concurrent"] = rec["concurrent"]
    if "other_worker_losses" in rec:
        for key in ("start_loop", "workers_lost", "other_worker_losses", "minerals_gathered"):
            payload[key] = rec.get(key)
    if "worker_defense" in rec:
        payload["worker_defense"] = rec["worker_defense"]
    if "mining_setup" in rec:
        for key in ("mining_setup", "workers_lost", "minerals_gathered", "mining_uptime_pct"):
            payload[key] = rec.get(key)
    if "two_base_valid" in rec:
        for key in ("two_base_setup", "two_base_valid", "two_base", "two_base_errors",
                    "start_loop", "workers_lost", "minerals_gathered", "wiped_lines"):
            payload[key] = rec.get(key)
    if "raid_orders" in rec:
        payload["raid_orders"] = rec["raid_orders"]
    if "p2_ravager_bile" in rec:
        payload["p2_ravager_bile"] = rec["p2_ravager_bile"]
    if "mining_line" in rec:
        payload["start_loop"] = rec.get("start_loop")
        payload["mining_line"] = rec["mining_line"]
        if "enemy_minerals_gathered" in rec:
            payload["enemy_minerals_gathered"] = rec["enemy_minerals_gathered"]
    if "worker_exit" in rec:
        payload["worker_exit"] = rec["worker_exit"]
    if "p2_feint_loops" in rec:
        for key in ("p2_feint_loops", "feint_setup", "feint_valid", "feint"):
            payload[key] = rec.get(key)
    if rec.get("p1_blinks"):
        payload["p1_blinks"] = rec["p1_blinks"]
    if "spell_verified" in rec:
        payload["spell_verified"] = rec["spell_verified"]
    if rec.get("matrix_setup"):
        payload["matrix_setup"] = rec["matrix_setup"]
    if rec.get("spell_unconfirmed"):
        payload["spell_unconfirmed"] = True
    if rec.get("spell_patch_gated"):
        payload["spell_patch_gated"] = True
    if "non_combat_score" in rec:
        payload["non_combat_score"] = rec["non_combat_score"]
    if "net_econ_score" in rec:
        payload["net_econ_score"] = rec["net_econ_score"]
    if "defended_hall" in rec:
        payload["defended_hall"] = rec["defended_hall"]
    for key in ("runby_score", "enemy_workers_killed", "runby_first_lull", "runby_workers_after_lull",
                "runby_window", "enemy_minerals_gathered"):
        if key in rec:
            payload[key] = rec[key]
    return payload


def append_stream_jsonl_record(
    stream_path: Path | str,
    rec: dict[str, Any],
    rev_meta: dict[str, str] | None = None,
    opp_mode: str = "dummy",
    shard_index: int = 0,
    shard_count: int = 1,
) -> dict[str, Any]:
    """Append one compact JSONL line atomically (locked + flushed) for immediate daemon visibility."""
    payload = format_stream_jsonl_record(
        rec,
        rev_meta=rev_meta,
        opp_mode=opp_mode,
        shard_index=shard_index,
        shard_count=shard_count,
    )
    line = json.dumps(payload, separators=(",", ":")) + "\n"
    sp = Path(stream_path)
    sp.parent.mkdir(parents=True, exist_ok=True)
    with sp.open("a", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            fh.write(line)
            fh.flush()
            try:
                os.fsync(fh.fileno())
            except OSError:
                pass
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
    return payload


def _needs_isolated_batch(s: SkirmishSpec) -> bool:
    """Return True when a scenario requires a clean fresh match (exact starting bank, map features, macro lifecycle, & fresh game_loop)."""
    return bool(
        s.scoring_mode == "non-combat"
        or s.allow_macro
        or s.p1_minerals > 0
        or s.p1_vespene > 0
        or s.p1_starter_buildings
        or s.p2_worker_micro != "brawl"
        or s.p2_worker_exit is not None
        or s.fights
        or s.focus_check is not None
        or s.p1_natural_units
        or s.paired_mining
        or s.p2_raid_target
        or s.p2_breach is not None
        or s.p1_shields
        or s.p2_feint_loops is not None
    )


def partition_duel_batches(
    matched_specs: list[SkirmishSpec],
    max_batch_size: int = MAX_SCENARIOS_PER_BATCH,
    default_map: str = DEFAULT_MAP,
) -> list[tuple[str, str, str, int, list[SkirmishSpec]]]:
    """Partition scenarios by (effective_map, our_race, enemy_race, allow_macro) into minimal monotonic upgrade chains.

    Because SC2 upgrades persist for the entire match, every batch guarantees
    p1_upgrades(s_i) <= p1_upgrades(s_{i+1}) and p2_upgrades(s_i) <= p2_upgrades(s_{i+1}),
    ensuring 100% exact per-scenario upgrades with zero cross-duel leakage. `allow_macro` scenarios
    are strictly partitioned away from `--no-macro` scenarios so they never share a bot process.
    """
    by_key: dict[tuple[str, str, str, bool], list[tuple[int, SkirmishSpec]]] = {}
    key_order: list[tuple[str, str, str, bool]] = []
    for idx, s in enumerate(matched_specs):
        eff_map = s.map or default_map
        key = (eff_map, s.our_race, s.enemy_race, bool(s.allow_macro))
        if key not in by_key:
            by_key[key] = []
            key_order.append(key)
        by_key[key].append((idx, s))

    batches: list[tuple[str, str, str, int, list[SkirmishSpec]]] = []
    next_bidx: dict[tuple[str, str, str], int] = {}
    for eff_map, r1, r2, allow_m in key_order:
        items = sorted(
            by_key[(eff_map, r1, r2, allow_m)],
            key=lambda it: (
                len(it[1].p1_upgrades) + len(it[1].p2_upgrades),
                1 if it[1].scoring_mode in ("mineral-defense", "worker-runby", "non-combat") else 0,
                it[0],
            ),
        )
        chains: list[list[SkirmishSpec]] = []
        isolated: list[list[SkirmishSpec]] = []
        for _orig_idx, s in items:
            if _needs_isolated_batch(s):
                isolated.append([s])
                continue
            s_p1 = set(s.p1_upgrades)
            s_p2 = set(s.p2_upgrades)
            best_ci: int | None = None
            best_len = -1
            for ci, ch in enumerate(chains):
                if len(ch) >= max_batch_size:
                    continue
                tail = ch[-1]
                t_p1 = set(tail.p1_upgrades)
                t_p2 = set(tail.p2_upgrades)
                if t_p1 <= s_p1 and t_p2 <= s_p2:
                    t_len = len(t_p1) + len(t_p2)
                    if t_len > best_len:
                        best_len = t_len
                        best_ci = ci
            if best_ci is not None:
                chains[best_ci].append(s)
            else:
                chains.append([s])
        bkey3 = (eff_map, r1, r2)
        cur_bidx = next_bidx.get(bkey3, 0)
        for ch in chains + isolated:
            batches.append((eff_map, r1, r2, cur_bidx, ch))
            cur_bidx += 1
        next_bidx[bkey3] = cur_bidx
    return batches


def run_related_duel(reference, spec, args, *params):
    """Request the actual reference spawn unless a previous build already pins this drill."""
    if reference is not None and spec.id not in args.paired_starts:
        rows = reference.result().get("scenarios", [])
        start = next((row.get("p1_start_xy") for row in rows if row.get("id") == spec.start_like), None)
        if start:
            args = argparse.Namespace(**vars(args))
            args.paired_starts = {**args.paired_starts, spec.id: start}
    return run_single_container(args, *params)


def record_related_starts(specs, rows):
    """Keep every played game. A forced final draw can still yield the other spawn."""
    for spec in specs:
        if not spec.start_like or spec.id not in rows:
            continue
        row = rows[spec.id]
        reference = rows.get(spec.start_like, {})
        xy = reference.get("p1_start_xy")
        row["start_like"] = spec.start_like
        row["same_start"] = xy == row["p1_start_xy"] if xy and row.get("p1_start_xy") else None
        if row["same_start"] and row.get("scoring_mode") == reference.get("scoring_mode") == "mineral-defense":
            # Keep casualties and income separate. A kill bonus can hide
            # a damaged economy when both variants destroy the attacker.
            row["mineral_defense_delta"] = {
                key: row[key] - reference[key]
                for key in ("workers_lost", "minerals_gathered", "mining_uptime_pct")
                if isinstance(row.get(key), (int, float)) and isinstance(reference.get(key), (int, float))
            }


def launch_paired_duel(command, expected, launch):
    """Reject only unopened lobbies. The last attempt always plays."""
    rejected = []
    # Match the two-spawn ladder budget. Stop filtering slow launches after
    # three minutes and always play the final draw, even on the wrong side.
    attempts = 7 if expected is not None else 1
    deadline = time.monotonic() + 180
    for attempt in range(attempts):
        checking = attempt + 1 < attempts and time.monotonic() < deadline
        extra = ["--expected-start", *map(str, expected)] if checking else []
        report = launch(command + extra)
        if "rejected_start" not in report:
            for row in report.get("scenarios", []):
                row["rejected_starts"] = rejected
            return report
        if not checking or set(report) != {"rejected_start"}:
            raise ValueError("A played or unfiltered lobby cannot be discarded")
        rejected.append(report["rejected_start"])
    raise RuntimeError("No final duel")


PRO_POLICY_CHOICES = ("default", "pro-imitation", "pro-hybrid")
PRO_POLICY_ENV_MAP = (
    ("COMBAT_POLICY", "MOTHMAN_COMBAT_POLICY"),
    ("PRO_WEIGHTS", "MOTHMAN_PRO_WEIGHTS"),
    ("PRO_TEMPERATURE", "MOTHMAN_PRO_TEMPERATURE"),
    ("PRO_SEED", "MOTHMAN_PRO_SEED"),
    ("PRO_LOG_PATH", "MOTHMAN_PRO_LOG_PATH"),
)


def pro_policy_mounts(args: argparse.Namespace) -> tuple[list[str], dict[str, Any]]:
    """Build container mounts and DRILL_P1_*/DRILL_P2_* env vars for dual-side pro policy execution."""
    mounts: list[str] = []
    meta: dict[str, Any] = {}
    shared_weights = str(getattr(args, "pro_weights", "") or "").strip()
    for side, tag in (("p1", "P1"), ("p2", "P2")):
        policy = str(getattr(args, f"{side}_policy", "") or "").strip()
        if policy:
            if policy not in PRO_POLICY_CHOICES:
                raise ValueError(f"Invalid --{side}-policy {policy!r}; expected one of {PRO_POLICY_CHOICES}")
            mounts.extend(["-e", f"DRILL_{tag}_COMBAT_POLICY={policy}"])
            meta[f"{side}_combat_policy"] = policy
        w_raw = str(getattr(args, f"{side}_pro_weights", "") or "").strip() or shared_weights
        if w_raw:
            w_path = Path(w_raw).resolve()
            if not w_path.is_file():
                raise FileNotFoundError(f"Pro weights file not found for {side}: {w_path}")
            c_path = f"/pro-weights-{side}/{w_path.name}"
            mounts.extend(["-v", f"{w_path}:{c_path}:ro", "-e", f"DRILL_{tag}_PRO_WEIGHTS={c_path}"])
            meta[f"{side}_pro_weights_sha256"] = hashlib.sha256(w_path.read_bytes()).hexdigest()
        t_raw = getattr(args, f"{side}_temperature", "")
        if t_raw is not None and str(t_raw).strip() != "":
            t_val = float(t_raw)
            if not math.isfinite(t_val) or t_val < 0.0:
                raise ValueError(f"--{side}-temperature must be a finite number >= 0, got {t_raw!r}")
            mounts.extend(["-e", f"DRILL_{tag}_PRO_TEMPERATURE={t_val:g}"])
            meta[f"{side}_pro_temperature"] = t_val
        s_raw = getattr(args, f"{side}_pro_seed", "")
        if s_raw is not None and str(s_raw).strip() != "":
            s_val = int(s_raw)
            if s_val < 0:
                raise ValueError(f"--{side}-pro-seed must be a non-negative integer, got {s_raw!r}")
            mounts.extend(["-e", f"DRILL_{tag}_PRO_SEED={s_val}"])
            meta[f"{side}_pro_seed"] = s_val
    if getattr(args, "log_pro_trajectories", False):
        traj_raw = str(getattr(args, "pro_traj_dir", "") or "").strip()
        if traj_raw:
            traj_dir = Path(traj_raw).resolve()
        elif str(getattr(args, "out", "") or "").strip():
            traj_dir = Path(str(args.out)).resolve().parent
        elif str(getattr(args, "save_replays_dir", "") or "").strip():
            traj_dir = Path(str(args.save_replays_dir)).resolve().parent
        else:
            raise ValueError("--log-pro-trajectories requires --pro-traj-dir, --out, or --save-replays-dir")
        traj_dir.mkdir(parents=True, exist_ok=True)
        mounts.extend([
            "-v", f"{traj_dir}:/out-pro-traj:rw",
            "-e", "DRILL_P1_PRO_LOG_PATH=/out-pro-traj/p1_pro_traj.jsonl",
            "-e", "DRILL_P2_PRO_LOG_PATH=/out-pro-traj/p2_pro_traj.jsonl",
        ])
        meta["pro_traj_dir"] = str(traj_dir)
        meta["p1_pro_traj_path"] = str(traj_dir / "p1_pro_traj.jsonl")
        meta["p2_pro_traj_path"] = str(traj_dir / "p2_pro_traj.jsonl")
    return mounts, meta


def extract_bot_policy_telemetry(path: Path) -> dict[str, Any]:
    """Parse resolved_combat_policy and pro_weights_sha256 reported by a bot process log (D7)."""
    out: dict[str, Any] = {}
    if not path.is_file():
        return out
    try:
        raw_lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
    except OSError:
        return out
    for line in raw_lines:
        s = line.strip()
        if not s:
            continue
        if "[SCBOT_POLICY]" in s:
            _, _, s = s.partition("[SCBOT_POLICY]")
            s = s.strip()
            lbrace = s.find("{")
            rbrace = s.rfind("}")
            if lbrace != -1 and rbrace > lbrace:
                s = s[lbrace : rbrace + 1]
        if not s.startswith("{") or not s.endswith("}"):
            continue
        try:
            obj = json.loads(s)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        pol = obj.get("resolved_combat_policy") or obj.get("combat_policy")
        if isinstance(pol, str) and pol.strip():
            out["resolved_combat_policy"] = pol.strip()
        sha = obj.get("pro_weights_sha256")
        if isinstance(sha, str) and sha.strip():
            out["pro_weights_sha256"] = sha.strip()
    return out


def apply_pro_policy_env(
    base_env: dict[str, str],
    side: str,
    source_env: dict[str, str] | None = None,
) -> dict[str, str]:
    """Map container DRILL_P1_*/DRILL_P2_* env vars to MOTHMAN_* vars for one bot side."""
    src = os.environ if source_env is None else source_env
    env = dict(base_env)
    tag = "P1" if side == "p1" else "P2"
    for suffix, target_key in PRO_POLICY_ENV_MAP:
        env.pop(target_key, None)
        val = src.get(f"DRILL_{tag}_{suffix}", "")
        if val != "":
            env[target_key] = val
    return env


def run_single_container(
    args: argparse.Namespace,
    race: str,
    save_replays_dir: Path | None = None,
    enemy_race: str = "",
    scenario_ids: list[str] | None = None,
    batch_tag: str = "",
    map_override: str = "",
    rev_meta: dict[str, str] | None = None,
) -> dict[str, Any]:
    repo_dir = Path(args.repo_dir).resolve()
    maps_dir = Path(args.maps_dir).resolve()
    arena_dir = Path(args.arena_dir).resolve()
    eff_map = map_override or args.map
    map_file = maps_dir / eff_map
    if not map_file.is_file():
        raise FileNotFoundError(f"Map not found: {map_file}")

    self_script = Path(__file__).resolve()
    mounts = [
        "-v", f"{repo_dir}:/mothman-repo:ro",
        "-v", f"{self_script}:/harness/sc2-tactics-arena.py:ro",
        "-v", f"{map_file}:/root/StarCraftII/Maps/{eff_map}:ro",
    ]
    rival_arena = Path(getattr(args, "rival_arena", "") or arena_dir).resolve()
    if getattr(args, "challenger", ""):
        if args.mode != "duel" or (args.opponent == "self" and not args.rival):
            raise ValueError("Live ladder duels require two packages")
        mounts.extend(challenger_mount(arena_dir, args.challenger, race))
    if getattr(args, "rival", ""):
        if args.mode != "duel" or args.opponent != "self" or not args.duel_seed:
            raise ValueError("A live rival requires a fresh seeded self-play duel")
        rival = args.rival
        if rival == "rotate":
            rival = live_rival(rival_arena, enemy_race, args.duel_seed, scenario_ids[0])
        mounts.extend(challenger_mount(rival_arena, rival, enemy_race, second=True))
        package = rival_digest(rival_arena, rival)
    policy_mounts, policy_meta = pro_policy_mounts(args)
    mounts.extend(policy_mounts)
    custom_scenarios_in_container = ""
    if getattr(args, "scenarios", ""):
        custom_sc = Path(args.scenarios).resolve()
        if not custom_sc.is_file():
            raise FileNotFoundError(f"Scenarios file not found: {custom_sc}")
        custom_scenarios_in_container = "/harness/custom-scenarios.json"
        mounts.extend(["-v", f"{custom_sc}:{custom_scenarios_in_container}:ro"])
    stream_in_container = ""
    if getattr(args, "stream_jsonl", ""):
        stream_host = Path(args.stream_jsonl).resolve()
        stream_host.parent.mkdir(parents=True, exist_ok=True)
        stream_in_container = f"/out-stream/{stream_host.name}"
        mounts.extend(["-v", f"{stream_host.parent}:/out-stream:rw"])
        if os.environ.get("MOTHMAN_TRACE_ORDERS") == "1":
            mounts.extend(["-e", "MOTHMAN_TRACE_ORDERS=1"])
    replay_host_path: Path | None = None
    opp_mode = getattr(args, "opponent", "dummy")
    if save_replays_dir is not None and args.mode == "duel":
        save_replays_dir.mkdir(parents=True, exist_ok=True)
        if batch_tag:
            replay_name = f"arena_{opp_mode}_{batch_tag}.SC2Replay"
        elif opp_mode == "self" and enemy_race:
            replay_name = f"arena_self_{race}_vs_{enemy_race}.SC2Replay"
        else:
            replay_name = f"arena_{race}.SC2Replay"
        replay_host_path = save_replays_dir.resolve() / replay_name
        mounts.extend(["-v", f"{save_replays_dir.resolve()}:/out-replays:rw"])
    if args.mode == "duel" and not getattr(args, "challenger", ""):
        portable_racket = repo_dir / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket"
        if not portable_racket.is_file():
            portable_racket = DEFAULT_REPO_DIR / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket"
        portable_etc = arena_dir / "cache" / "racket-etc"
        if not portable_racket.is_file():
            raise FileNotFoundError(f"Portable Racket missing at {portable_racket}")
        mounts.extend([
            "-v", f"{portable_racket.resolve()}:/usr/local/bin/racket:ro",
            "-v", "/usr/share/racket:/usr/share/racket:ro",
            "-v", "/usr/lib/x86_64-linux-gnu/racket:/usr/lib/x86_64-linux-gnu/racket:ro",
        ])
        if portable_etc.is_dir():
            mounts.extend(["-v", f"{portable_etc}:/etc/racket-portable:ro"])
        elif (DEFAULT_REPO_DIR / "ladder" / ".cache" / "portable-etc").is_dir():
            mounts.extend(["-v", f"{DEFAULT_REPO_DIR / 'ladder' / '.cache' / 'portable-etc'}:/etc/racket-portable:ro"])

    inner_cmd = [
        "python3", "/harness/sc2-tactics-arena.py",
        "--in-container",
        "--mode", args.mode,
        "--opponent", opp_mode,
        "--map", eff_map,
        "--race", race,
        "--step-size", str(args.step_size),
    ]
    if getattr(args, "dummy_ravager_bile", False):
        inner_cmd.append("--dummy-ravager-bile")
    seed = getattr(args, "duel_seed", None)
    if seed is not None:
        inner_cmd.extend(["--duel-seed", str(seed)])
        if getattr(args, "command_control", None):
            inner_cmd.extend(["--command-control", args.command_control])
        if getattr(args, "opening_trial", None):
            inner_cmd.extend(["--opening-trial", args.opening_trial])
    if getattr(args, "two_base_release_loop", None) is not None:
        inner_cmd.extend(["--two-base-release-loop", str(args.two_base_release_loop)])
    if enemy_race:
        inner_cmd.extend(["--enemy-race", enemy_race])
    if custom_scenarios_in_container:
        inner_cmd.extend(["--scenarios", custom_scenarios_in_container])
    if scenario_ids:
        inner_cmd.extend(["--scenario-ids", ",".join(scenario_ids)])
    else:
        if getattr(args, "scenario", ""):
            inner_cmd.extend(["--scenario", args.scenario])
        if getattr(args, "terrain", ""):
            inner_cmd.extend(["--terrain", args.terrain])
        if getattr(args, "source", ""):
            inner_cmd.extend(["--source", args.source])
        if getattr(args, "tier", "") and getattr(args, "tier", "") != "all":
            inner_cmd.extend(["--tier", args.tier])
        if getattr(args, "category", ""):
            inner_cmd.extend(["--category", args.category])
        if getattr(args, "suite", ""):
            inner_cmd.extend(["--suite", args.suite])
    if replay_host_path is not None:
        inner_cmd.extend(["--save-replay-path", f"/out-replays/{replay_host_path.name}"])
        if getattr(args, "capture_inputs", False):
            inner_cmd.append("--capture-inputs")
    if stream_in_container:
        inner_cmd.extend(["--stream-jsonl", stream_in_container])
    shard_cnt_arg = int(getattr(args, "shard_count", 1) or 1)
    shard_idx_arg = int(getattr(args, "shard_index", 0) or 0)
    if shard_cnt_arg > 1:
        inner_cmd.extend(["--shard-index", str(shard_idx_arg), "--shard-count", str(shard_cnt_arg)])
    if rev_meta:
        if rev_meta.get("rev_id"):
            inner_cmd.extend(["--rev-id", str(rev_meta["rev_id"])])
        if rev_meta.get("commit_id"):
            inner_cmd.extend(["--commit-id", str(rev_meta["commit_id"])])
        if rev_meta.get("rev_label"):
            inner_cmd.extend(["--rev-label", str(rev_meta["rev_label"])])
    cmd = ["podman", "run", "--rm", "--network", "none", *mounts, args.image, *inner_cmd]
    def launch(command):
        # Clear any partial JSONL logs before each attempt so spawn-flip retries stay clean.
        for log_key in ("p1_pro_traj_path", "p2_pro_traj_path"):
            lp = policy_meta.get(log_key)
            if lp:
                Path(lp).unlink(missing_ok=True)
        proc = subprocess.run(command, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(
                f"Container failed for race={race} enemy_race={enemy_race or 'any'} opp={opp_mode} "
                f"batch={batch_tag or 'single'} (rc={proc.returncode}):\n{proc.stderr}\n{proc.stdout}"
            )
        return json.loads(proc.stdout)

    if seed is None:
        out = launch(cmd)
    else:
        if not scenario_ids or len(scenario_ids) != 1:
            raise ValueError("Paired duels require one fresh game per scenario")
        expected = args.paired_starts.get(scenario_ids[0])
        out = launch_paired_duel(cmd, expected, launch)
    if getattr(args, "challenger", ""):
        for row in out.get("scenarios", []):
            row["challenger"] = args.challenger
    if policy_meta:
        for row in out.get("scenarios", []):
            row.update(policy_meta)
    if getattr(args, "rival", ""):
        if rival_digest(rival_arena, rival) != package:
            raise ValueError("Live opponent package changed during the game")
        for row in out.get("scenarios", []):
            if row.get("p2_bot") != rival or row.get("opponent_mode") != "self":
                raise ValueError("Live opponent identity mismatch")
            row["rival_sha256"] = package
    if replay_host_path is not None:
        out["replay_path"] = str(replay_host_path)
        for game in out.get("scenarios", []):
            if (game.get("raid_orders") or {}).get("contact") and replay_host_path.is_file():
                game["breach_replay"] = replay_host_path.name
                game["breach_replay_sha256"] = hashlib.sha256(replay_host_path.read_bytes()).hexdigest()
            if game.get("concurrent"):
                game["fight_replay"] = str(replay_host_path.resolve())
                game["fight_replay_sha256"] = hashlib.sha256(replay_host_path.read_bytes()).hexdigest()
    return out


def _load_3d_renderer(repo_dir: Path) -> Any:
    loop_dir = repo_dir / "tools" / "iteration-loop"
    if not (loop_dir / "sc2_3d_renderer.py").is_file():
        loop_dir = DEFAULT_REPO_DIR / "tools" / "iteration-loop"
    if not (loop_dir / "sc2_3d_renderer.py").is_file():
        raise FileNotFoundError(f"3D renderer not found in {loop_dir}")
    loop_dir_str = str(loop_dir.resolve())
    if loop_dir_str not in sys.path:
        sys.path.insert(0, loop_dir_str)
    import sc2_3d_renderer  # type: ignore[import-not-found]
    return sc2_3d_renderer


def _build_aggregate_report(
    args: argparse.Namespace,
    all_scens: list[dict[str, Any]],
    sc2_wall_ms: float,
    opp_mode: str,
) -> dict[str, Any]:
    win_tag = "Mothman-P1" if opp_mode == "self" else "Mothman"
    loss_tags = ("Mothman-P2",) if opp_mode == "self" else ("MicroDummy",)

    def _tally_slice(rows: list[dict[str, Any]]) -> dict[str, Any]:
        w_rows = [s for s in rows if s.get("winner") == win_tag]
        l_rows = [s for s in rows if s.get("winner") in loss_tags]
        d_rows = [s for s in rows if s.get("winner") not in (win_tag, *loss_tags)]
        ko_w = sum(1 for s in w_rows if s.get("win_type", "ko") == "ko")
        pts_w = sum(1 for s in w_rows if s.get("win_type") in ("points", "escape_jump_pass"))
        econ_w = sum(1 for s in w_rows if s.get("win_type") == "econ_pass")
        runby_w = sum(1 for s in w_rows if s.get("win_type") == "runby_pass")
        nc_w = sum(1 for s in w_rows if s.get("win_type") == "non_combat_pass")
        ko_l = sum(1 for s in l_rows if s.get("win_type", "ko") == "ko")
        pts_l = sum(1 for s in l_rows if s.get("win_type") == "points")
        econ_l = sum(1 for s in l_rows if s.get("win_type") == "econ_fail")
        runby_l = sum(1 for s in l_rows if s.get("win_type") == "runby_fail")
        nc_l = sum(1 for s in l_rows if s.get("win_type") == "non_combat_fail")
        w, l, d = len(w_rows), len(l_rows), len(d_rows)
        if nc_w or nc_l:
            rec_str = (
                f"{w}W-{l}L-{d}D (KO {ko_w}/Pts {pts_w}/Econ {econ_w}/Runby {runby_w}/NC {nc_w} "
                f"- KO {ko_l}/Pts {pts_l}/Econ {econ_l}/Runby {runby_l}/NC {nc_l} - {d}D)"
            )
        elif econ_w or econ_l or runby_w or runby_l:
            rec_str = (
                f"{w}W-{l}L-{d}D (KO {ko_w}/Pts {pts_w}/Econ {econ_w}/Runby {runby_w} "
                f"- KO {ko_l}/Pts {pts_l}/Econ {econ_l}/Runby {runby_l} - {d}D)"
            )
        else:
            rec_str = f"{w}W-{l}L-{d}D (KO {ko_w}/Pts {pts_w} - KO {ko_l}/Pts {pts_l} - {d}D)"
        return {
            "mothman_wins": w,
            "ko_wins": ko_w,
            "points_wins": pts_w,
            "econ_wins": econ_w,
            "runby_wins": runby_w,
            "non_combat_wins": nc_w,
            "p2_wins": l,
            "ko_losses": ko_l,
            "points_losses": pts_l,
            "econ_losses": econ_l,
            "runby_losses": runby_l,
            "non_combat_losses": nc_l,
            "draws": d,
            "timeouts": d,  # backward-compatible alias
            "record_str": rec_str,
        }

    tot_t = _tally_slice(all_scens)
    tot_p1_lost = sum(float(s.get("p1_lost_val", 0.0)) for s in all_scens)
    tot_p2_lost = sum(float(s.get("p2_lost_val", 0.0)) for s in all_scens)
    agg_trade = round(tot_p2_lost / max(1.0, tot_p1_lost), 2) if tot_p1_lost > 0 else 99.0
    tot_atk = sum(int(s.get("mothman_attack_unit_cmds", 0)) for s in all_scens)
    tot_mov = sum(int(s.get("mothman_move_unit_cmds", 0)) for s in all_scens)
    tot_spl = sum(int(s.get("mothman_spell_unit_cmds", 0)) for s in all_scens)
    by_race: dict[str, Any] = {}
    for r in ["Protoss", "Terran", "Zerg"]:
        rs = [s for s in all_scens if s.get("race") == r]
        if not rs:
            continue
        r_p1 = sum(float(s.get("p1_lost_val", 0.0)) for s in rs)
        r_p2 = sum(float(s.get("p2_lost_val", 0.0)) for s in rs)
        r_atk = sum(int(s.get("mothman_attack_unit_cmds", 0)) for s in rs)
        r_mov = sum(int(s.get("mothman_move_unit_cmds", 0)) for s in rs)
        r_spl = sum(int(s.get("mothman_spell_unit_cmds", 0)) for s in rs)
        rt = _tally_slice(rs)
        by_race[r] = {
            "total": len(rs),
            **rt,
            "agg_trade_ratio": round(r_p2 / max(1.0, r_p1), 2) if r_p1 > 0 else 99.0,
            "attack_unit_cmds": r_atk,
            "move_unit_cmds": r_mov,
            "spell_unit_cmds": r_spl,
            "am_ratio": round(r_atk / max(1, r_mov), 2),
        }
    by_tier: dict[str, Any] = {}
    for tname in VALID_TIERS:
        ts = [s for s in all_scens if s.get("tier", "canonical") == tname]
        if not ts:
            continue
        t_p1 = sum(float(s.get("p1_lost_val", 0.0)) for s in ts)
        t_p2 = sum(float(s.get("p2_lost_val", 0.0)) for s in ts)
        t_atk = sum(int(s.get("mothman_attack_unit_cmds", 0)) for s in ts)
        t_mov = sum(int(s.get("mothman_move_unit_cmds", 0)) for s in ts)
        t_spl = sum(int(s.get("mothman_spell_unit_cmds", 0)) for s in ts)
        tt = _tally_slice(ts)
        t_entry: dict[str, Any] = {
            "total": len(ts),
            **tt,
            "agg_trade_ratio": round(t_p2 / max(1.0, t_p1), 2) if t_p1 > 0 else 99.0,
            "attack_unit_cmds": t_atk,
            "move_unit_cmds": t_mov,
            "spell_unit_cmds": t_spl,
            "am_ratio": round(t_atk / max(1, t_mov), 2),
        }
        econ_rows = [s for s in ts if s.get("scoring_mode") == "mineral-defense"]
        if econ_rows:
            t_entry["econ_passes"] = sum(1 for s in econ_rows if s.get("win_type") == "econ_pass")
            t_entry["econ_fails"] = sum(1 for s in econ_rows if s.get("win_type") != "econ_pass")
            t_entry["avg_net_econ_score"] = round(sum(float(s.get("net_econ_score", 0.0)) for s in econ_rows) / len(econ_rows), 1)
            t_entry["avg_minerals_gathered"] = round(sum(float(s.get("minerals_gathered", 0.0)) for s in econ_rows) / len(econ_rows), 1)
            t_entry["avg_mining_uptime_pct"] = round(sum(float(s.get("mining_uptime_pct", 0.0)) for s in econ_rows) / len(econ_rows), 1)
            t_entry["total_workers_lost"] = sum(int(s.get("workers_lost", 0)) for s in econ_rows)
        runby_rows = [s for s in ts if s.get("scoring_mode") == "worker-runby"]
        if runby_rows:
            t_entry["runby_passes"] = sum(1 for s in runby_rows if s.get("win_type") == "runby_pass")
            t_entry["runby_fails"] = sum(1 for s in runby_rows if s.get("win_type") != "runby_pass")
            t_entry["avg_runby_score"] = round(sum(float(s.get("runby_score", 0.0)) for s in runby_rows) / len(runby_rows), 1)
            t_entry["total_enemy_workers_killed"] = sum(int(s.get("enemy_workers_killed", 0)) for s in runby_rows)
            t_entry["avg_enemy_minerals_denied"] = round(sum(float(s.get("enemy_minerals_denied", 0.0)) for s in runby_rows) / len(runby_rows), 1)
        nc_rows = [s for s in ts if s.get("scoring_mode") == "non-combat"]
        if nc_rows:
            t_entry["non_combat_passes"] = sum(1 for s in nc_rows if s.get("win_type") == "non_combat_pass")
            t_entry["non_combat_fails"] = sum(1 for s in nc_rows if s.get("win_type") != "non_combat_pass")
            t_entry["avg_non_combat_score"] = round(sum(float(s.get("non_combat_score", 0.0)) for s in nc_rows) / len(nc_rows), 1)
        by_tier[tname] = t_entry

    by_category: dict[str, Any] = {}
    for cname in VALID_CATEGORIES:
        cs = [s for s in all_scens if s.get("category") == cname]
        if not cs:
            continue
        c_p1 = sum(float(s.get("p1_lost_val", 0.0)) for s in cs)
        c_p2 = sum(float(s.get("p2_lost_val", 0.0)) for s in cs)
        ct = _tally_slice(cs)
        c_entry: dict[str, Any] = {
            "total": len(cs),
            **ct,
            "agg_trade_ratio": round(c_p2 / max(1.0, c_p1), 2) if c_p1 > 0 else 99.0,
            "detectors_destroyed": sum(int(s.get("detectors_destroyed", 0)) for s in cs),
            "enemy_workers_killed": sum(int(s.get("enemy_workers_killed", 0)) for s in cs),
        }
        c_spell_rows = [s for s in cs if s.get("expected_abilities") and not s.get("spell_patch_gated") and not s.get("spell_unconfirmed")]
        if c_spell_rows:
            c_sv = sum(1 for s in c_spell_rows if s.get("spell_verified") is True)
            c_entry["spell_checks_total"] = len(c_spell_rows)
            c_entry["spell_verified_count"] = c_sv
            c_entry["spell_verified_pct"] = round(100.0 * c_sv / len(c_spell_rows), 1)
        c_nc_rows = [s for s in cs if s.get("scoring_mode") == "non-combat"]
        if c_nc_rows:
            c_entry["non_combat_passes"] = sum(1 for s in c_nc_rows if s.get("win_type") == "non_combat_pass")
            c_entry["non_combat_fails"] = sum(1 for s in c_nc_rows if s.get("win_type") != "non_combat_pass")
            c_entry["avg_non_combat_score"] = round(sum(float(s.get("non_combat_score", 0.0)) for s in c_nc_rows) / len(c_nc_rows), 1)
        c_pos_rows = [s for s in cs if "concave_arc_width" in s]
        if c_pos_rows:
            c_entry["avg_concave_arc_width"] = round(sum(float(s.get("concave_arc_width", 0.0)) for s in c_pos_rows) / len(c_pos_rows), 2)
            c_entry["avg_role_inversion_pct"] = round(sum(float(s.get("role_inversion_pct", 0.0)) for s in c_pos_rows) / len(c_pos_rows), 1)
            c_entry["avg_anti_splash_clump_score"] = round(sum(float(s.get("anti_splash_clump_score", 0.0)) for s in c_pos_rows) / len(c_pos_rows), 2)
            c_entry["avg_dps_active_pct"] = round(sum(float(s.get("dps_active_pct", 0.0)) for s in c_pos_rows) / len(c_pos_rows), 1)
        by_category[cname] = c_entry

    spell_patch_gated_rows = [s for s in all_scens if s.get("expected_abilities") and s.get("spell_patch_gated")]
    spell_rows = [s for s in all_scens if s.get("expected_abilities") and not s.get("spell_patch_gated") and not s.get("spell_unconfirmed")]
    spell_verified_cnt = sum(1 for s in spell_rows if s.get("spell_verified") is True)
    spell_unverified_ids = [str(s.get("id")) for s in spell_rows if s.get("spell_verified") is not True]
    spell_patch_gated_ids = [str(s.get("id")) for s in spell_patch_gated_rows]
    tot_macro_bldgs = sum(int(s.get("macro_buildings_built", 0)) for s in all_scens)
    tot_macro_workers = sum(int(s.get("macro_workers_trained", 0)) for s in all_scens)
    tot_macro_cmds = sum(int(s.get("macro_ability_cmds", 0)) for s in all_scens)
    nomacro_rows = [s for s in all_scens if not s.get("allow_macro", False)]
    nomacro_leak_ids = [str(s.get("id")) for s in nomacro_rows if int(s.get("macro_ability_cmds", 0)) > 0]
    trades_sorted = sorted(float(s.get("trade_ratio", 0.0)) for s in all_scens)
    med_trade = round(
        trades_sorted[len(trades_sorted) // 2]
        if (len(trades_sorted) % 2 == 1)
        else (0.5 * (trades_sorted[len(trades_sorted) // 2 - 1] + trades_sorted[len(trades_sorted) // 2])),
        2,
    ) if trades_sorted else 1.0

    pos_all = [s for s in all_scens if "concave_arc_width" in s]
    summary: dict[str, Any] = {
        "total": len(all_scens),
        **tot_t,
        "agg_trade_ratio": agg_trade,
        "median_trade_ratio": med_trade,
        "total_p1_lost_val": round(tot_p1_lost, 1),
        "total_p2_lost_val": round(tot_p2_lost, 1),
        "total_attack_unit_cmds": tot_atk,
        "total_move_unit_cmds": tot_mov,
        "total_spell_unit_cmds": tot_spl,
        "am_ratio": round(tot_atk / max(1, tot_mov), 2),
        "total_detectors_destroyed": sum(int(s.get("detectors_destroyed", 0)) for s in all_scens),
        "total_enemy_workers_killed": sum(int(s.get("enemy_workers_killed", 0)) for s in all_scens),
        "spell_checks_total": len(spell_rows),
        "spell_verified_count": spell_verified_cnt,
        "spell_verified_pct": round(100.0 * spell_verified_cnt / len(spell_rows), 1) if spell_rows else 0.0,
        "spell_unverified_ids": spell_unverified_ids,
        "spell_unconfirmed_ids": [s["id"] for s in all_scens if s.get("spell_unconfirmed")],
        "spell_patch_gated_count": len(spell_patch_gated_ids),
        "spell_patch_gated_ids": spell_patch_gated_ids,
        "total_macro_buildings_built": tot_macro_bldgs,
        "total_macro_workers_trained": tot_macro_workers,
        "total_macro_ability_cmds": tot_macro_cmds,
        "nomacro_scenarios_total": len(nomacro_rows),
        "nomacro_leak_count": len(nomacro_leak_ids),
        "nomacro_leak_scenarios": nomacro_leak_ids,
        "by_race": by_race,
        "by_tier": by_tier,
        "by_category": by_category,
    }
    if pos_all:
        summary["avg_concave_arc_width"] = round(sum(float(s.get("concave_arc_width", 0.0)) for s in pos_all) / len(pos_all), 2)
        summary["avg_role_inversion_pct"] = round(sum(float(s.get("role_inversion_pct", 0.0)) for s in pos_all) / len(pos_all), 1)
        summary["avg_anti_splash_clump_score"] = round(sum(float(s.get("anti_splash_clump_score", 0.0)) for s in pos_all) / len(pos_all), 2)
        summary["avg_dps_active_pct"] = round(sum(float(s.get("dps_active_pct", 0.0)) for s in pos_all) / len(pos_all), 1)
    nc_all = [s for s in all_scens if s.get("scoring_mode") == "non-combat"]
    if nc_all:
        summary["non_combat_total"] = len(nc_all)
        summary["non_combat_passes"] = sum(1 for s in nc_all if s.get("win_type") == "non_combat_pass")
        summary["non_combat_avg_score"] = round(
            sum(float(s.get("non_combat_score", 0.0)) for s in nc_all) / len(nc_all), 1
        )
    if opp_mode == "self":
        tot_p2_atk = sum(int(s.get("p2_attack_unit_cmds", 0)) for s in all_scens)
        tot_p2_mov = sum(int(s.get("p2_move_unit_cmds", 0)) for s in all_scens)
        tot_p2_spl = sum(int(s.get("p2_spell_unit_cmds", 0)) for s in all_scens)
        summary["p2_total_attack_unit_cmds"] = tot_p2_atk
        summary["p2_total_move_unit_cmds"] = tot_p2_mov
        summary["p2_total_spell_unit_cmds"] = tot_p2_spl
        summary["p2_am_ratio"] = round(tot_p2_atk / max(1, tot_p2_mov), 2)
    return {
        "mode": "duel",
        "opponent_mode": opp_mode,
        "engine": "SC2_x64_Base75689",
        "map": args.map,
        "sc2_duel_wall_ms": sc2_wall_ms,
        "total_wall_ms": sc2_wall_ms,
        "summary": summary,
        "scenarios": all_scens,
    }


DEFAULT_P1_COLOR: tuple[int, int, int] = (225, 55, 55)
DEFAULT_P2_COLOR: tuple[int, int, int] = (55, 145, 255)
DEFAULT_MAX_RENDER_FRAMES: int = 480
DEFAULT_VIDEO_FORMAT: str = "mp4"


def format_arena_player_names(r1: str, r2: str, opp_mode: str) -> tuple[str, str]:
    r1_s = (r1 or "P").strip()[:1].upper() or "P"
    r2_s = (r2 or "T").strip()[:1].upper() or "T"
    p1_name = f"Mothman-{r1_s}"
    p2_name = f"Mothman-{r2_s}-SP" if opp_mode == "self" else "MicroDummy"
    return p1_name, p2_name


def build_render_race_spec(
    r1: str,
    r2: str,
    btag: str,
    opp_mode: str,
    map_host_path: str,
    replay_path: str,
    duels: list[dict[str, Any]],
    p1_color: tuple[int, int, int] = DEFAULT_P1_COLOR,
    p2_color: tuple[int, int, int] = DEFAULT_P2_COLOR,
) -> dict[str, Any]:
    p1_name, p2_name = format_arena_player_names(r1, r2, opp_mode)
    enriched_duels = []
    for d in duels:
        ed = dict(d)
        ed.setdefault("race", r1)
        ed.setdefault("enemy_race", r2)
        ed.setdefault("opponent_mode", opp_mode)
        ed["p1_name"] = ed.get("p1_name") or p1_name
        ed["p2_name"] = ed.get("p2_name") or p2_name
        ed["bot"] = ed.get("bot") or ed["p1_name"]
        ed["p2_bot"] = ed.get("p2_bot") or ed["p2_name"]
        ed["p1_color"] = tuple(ed.get("p1_color") or p1_color)
        ed["p2_color"] = tuple(ed.get("p2_color") or p2_color)
        enriched_duels.append(ed)
    return {
        "race": btag,
        "our_race": r1,
        "enemy_race": r2,
        "opponent_mode": opp_mode,
        "bot": f"{p1_name} vs {p2_name}" if opp_mode == "self" else p1_name,
        "p1_name": p1_name,
        "p2_name": p2_name,
        "p1_color": tuple(p1_color),
        "p2_color": tuple(p2_color),
        "map_path": map_host_path,
        "replay_path": replay_path,
        "duels": enriched_duels,
    }


def extract_sc2_early_game_end(
    resp_status: int,
    player_results: Any,
    ended_status: int = 4,
) -> tuple[bool, str | None, int]:
    """Detect early SC2 match termination (`Defeat`/`Victory`/`Tie` or `status == ended`).

    Returns `(ended_now, end_reason, ko_winner_side)` where `ko_winner_side` is `1` (P1 win),
    `2` (P2 win), or `0` (tie/unknown). Ensures early-ended batch duels (e.g., home TownHall
    destroyed mid-duel) are always finalized & recorded in output JSON instead of dropped.
    """
    p1_res = None
    p2_res = None
    for pr in (player_results or ()):
        pid = int(getattr(pr, "player_id", 0))
        rcode = int(getattr(pr, "result", 0))
        if pid == 1:
            p1_res = rcode
        elif pid == 2:
            p2_res = rcode
    if p1_res == 1:
        return True, "sc2_game_victory", 1
    if p1_res == 2:
        return True, "sc2_game_defeat", 2
    if p1_res == 3:
        return True, "sc2_game_tie", 0
    if p2_res == 1:
        return True, "sc2_game_defeat", 2
    if p2_res == 2:
        return True, "sc2_game_victory", 1
    if p2_res == 3:
        return True, "sc2_game_tie", 0
    if int(resp_status or 0) == int(ended_status):
        return True, "sc2_game_ended", 0
    return False, None, 0


def run_host_driver(args: argparse.Namespace) -> int:
    t0 = time.monotonic()
    repo_dir = Path(args.repo_dir).resolve()
    rev_meta = read_repo_revision_meta(repo_dir)
    shard_index = int(getattr(args, "shard_index", 0) or 0)
    shard_count = int(getattr(args, "shard_count", 1) or 1)
    opp_mode = getattr(args, "opponent", "dummy")
    all_specs = load_scenarios(getattr(args, "scenarios", ""), repo_dir)
    if getattr(args, "validate", False):
        errs = validate_scenarios(all_specs)
        if errs:
            for e in errs:
                print(f"VALIDATION ERROR: {e}", file=sys.stderr)
            return 1
        if not getattr(args, "list", False):
            fc_n = sum(1 for s in all_specs if s.fast_core)
            print(f"VALIDATED OK: {len(all_specs)} scenarios ({fc_n} fast_core) across {len({s.category for s in all_specs})} categories.")
            return 0
    eff_suite = resolve_effective_suite(
        getattr(args, "suite", ""),
        getattr(args, "scenario", ""),
        getattr(args, "category", ""),
        getattr(args, "scenario_ids", ""),
    )
    raw_sids = [x.strip() for x in (getattr(args, "scenario_ids", "") or "").split(",") if x.strip()]
    if getattr(args, "list", False):
        list_suite = getattr(args, "suite", "") or "all"
        listed_specs = filter_scenarios(
            all_specs,
            args.race,
            getattr(args, "scenario", ""),
            getattr(args, "enemy_race", ""),
            getattr(args, "terrain", ""),
            getattr(args, "source", ""),
            getattr(args, "tier", "all"),
            getattr(args, "category", ""),
            list_suite,
        )
        if raw_sids:
            by_id_l = {s.id: s for s in listed_specs}
            listed_specs = [by_id_l[sid] for sid in raw_sids if sid in by_id_l]
        listed_specs = shard_scenarios(listed_specs, shard_index, shard_count)
        print_scenario_listing(listed_specs, validated=bool(getattr(args, "validate", False)))
        return 0
    matched_specs = filter_scenarios(
        all_specs,
        args.race,
        getattr(args, "scenario", ""),
        getattr(args, "enemy_race", ""),
        getattr(args, "terrain", ""),
        getattr(args, "source", ""),
        getattr(args, "tier", "all"),
        getattr(args, "category", ""),
        eff_suite,
    )
    if raw_sids:
        by_id_m = {s.id: s for s in matched_specs}
        matched_specs = [by_id_m[sid] for sid in raw_sids if sid in by_id_m]
        if not matched_specs:
            raise ValueError(f"No scenarios matched --scenario-ids={args.scenario_ids!r}")
    matched_specs = shard_scenarios(matched_specs, shard_index, shard_count)
    fixed_two_base_release(args, matched_specs)
    raids = [
        s for s in matched_specs
        if s.breach_hold is not False or s.breach_anchor is not None or s.p2_breach is not None or (s.p2_raid_target != "" and opp_mode == "dummy") or s.p1_shields != {} or s.p1_reinforce_loop is not None or s.p2_raid_pairs != [] or s.breach_arrivals != []
    ]
    exits = [s for s in matched_specs if s.p2_worker_exit is not None]
    if exits:
        if args.mode != "duel" or opp_mode != "dummy":
            raise ValueError("worker exits require --mode duel --opponent dummy")
        errors = validate_scenarios(exits)
        if errors:
            raise ValueError(errors[0])
    fixed = [s for s in matched_specs if s.replay_origin is not None]
    if fixed:
        errors = validate_scenarios(matched_specs)
        if errors:
            raise ValueError(errors[0])
        if args.mode != "duel":
            raise ValueError("replay_origin requires --mode duel")
    if raids:
        if args.mode != "duel" or (opp_mode != "dummy" and not getattr(args, "rival", "")):
            raise ValueError("structure raids and shield overrides require a duel controller")
        if opp_mode != "dummy" and any(s.breach_hold for s in raids):
            raise ValueError("live controllers cannot force Hold Position")
        if any(s.p1_reinforce_loop is not None or s.p2_raid_pairs or s.breach_arrivals for s in raids) and args.step_size != 4:
            raise ValueError("reinforcements need step size four")
        errors = validate_scenarios(raids)
        if errors:
            raise ValueError(errors[0])
    if any(s.fights for s in matched_specs) and args.mode != "duel":
        raise ValueError("simultaneous combat requires --mode duel")

    if getattr(args, "stream_jsonl", ""):
        stream_p = Path(args.stream_jsonl).resolve()
        stream_p.parent.mkdir(parents=True, exist_ok=True)

    render_dir = Path(args.render_dir).resolve() if getattr(args, "render_dir", "") else None
    save_replays_dir: Path | None = None
    if getattr(args, "save_replays_dir", ""):
        save_replays_dir = Path(args.save_replays_dir).resolve()
    elif render_dir is not None:
        save_replays_dir = render_dir / "replays"
    maps_dir_resolved = Path(args.maps_dir).resolve()
    max_workers = max(1, int(getattr(args, "workers", 3)))

    race_reports_for_render: list[dict[str, Any]] = []
    if not matched_specs:
        sc2_wall_ms = round((time.monotonic() - t0) * 1000.0, 1)
        report = _build_aggregate_report(args, [], sc2_wall_ms, opp_mode)
    elif args.mode == "duel":
        # Prior rounds can change cooldowns and the game clock even with equal upgrades.
        paired = getattr(args, "duel_seed", None) is not None
        batch_size = 1 if paired or getattr(args, "capture_inputs", False) else MAX_SCENARIOS_PER_BATCH
        args.paired_starts = {}
        if getattr(args, "start_file", ""):
            args.paired_starts = json.loads(Path(args.start_file).read_text())
        batches = partition_duel_batches(matched_specs, max_batch_size=batch_size, default_map=args.map)
        batch_keys: list[tuple[str, str, str, int, list[SkirmishSpec]]] = batches
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(max_workers, max(1, len(batch_keys)))) as pool:
            futs = {}
            # Submit references first so one worker suffices even when a
            # control appears earlier than its reference in the catalog.
            references = {}
            schedule = sorted(batch_keys, key=lambda b: bool(b[-1][0].start_like)) if paired else batch_keys
            for eff_map, r1, r2, b_idx, b_specs in schedule:
                m_slug = Path(eff_map).stem
                btag = f"{r1}_vs_{r2}_b{b_idx}" if eff_map == args.map else f"{m_slug}_{r1}_vs_{r2}_b{b_idx}"
                spec = b_specs[0]
                fut = pool.submit(
                    run_related_duel,
                    references.get(spec.start_like) if paired else None,
                    spec,
                    args,
                    r1,
                    save_replays_dir,
                    r2,
                    [s.id for s in b_specs],
                    btag,
                    eff_map,
                    rev_meta,
                )
                if paired:
                    references[spec.id] = fut
                futs[fut] = (eff_map, r1, r2, b_idx, btag)
            sub_reports: dict[str, dict[str, Any]] = {}
            for fut in concurrent.futures.as_completed(futs):
                _eff_map, r1, r2, b_idx, btag = futs[fut]
                sub_reports[btag] = fut.result()

        by_id_res: dict[str, dict[str, Any]] = {}
        extra_res: list[dict[str, Any]] = []
        for eff_map, r1, r2, b_idx, _b_specs in batch_keys:
            m_slug = Path(eff_map).stem
            btag = f"{r1}_vs_{r2}_b{b_idx}" if eff_map == args.map else f"{m_slug}_{r1}_vs_{r2}_b{b_idx}"
            sr = sub_reports[btag]
            for sc_res in sr.get("scenarios", []):
                sid = sc_res.get("id")
                if sid:
                    by_id_res[sid] = sc_res
                else:
                    extra_res.append(sc_res)
            if sr.get("debug_errors") or sr.get("bot1_log_tail") or sr.get("bot2_log_tail"):
                print(
                    f"[DEBUG {opp_mode} {btag}] phase={sr.get('debug_phase')} errors={sr.get('debug_errors')}\n"
                    f"  bot1_tail={sr.get('bot1_log_tail', '')[-400:]}\n"
                    f"  bot2_tail={sr.get('bot2_log_tail', '')[-400:]}",
                    file=sys.stderr,
                )
            if sr.get("replay_path"):
                race_reports_for_render.append(
                    build_render_race_spec(
                        r1=r1,
                        r2=r2,
                        btag=btag,
                        opp_mode=opp_mode,
                        map_host_path=str(maps_dir_resolved / eff_map),
                        replay_path=sr["replay_path"],
                        duels=sr.get("scenarios", []),
                        p1_color=DEFAULT_P1_COLOR,
                        p2_color=DEFAULT_P2_COLOR,
                    )
                )

        # L46-P0-3a: If an early SC2 Defeat/Victory ended a multi-scenario container mid-batch,
        # automatically run a single clean recovery wave for any unrun trailing scenarios so
        # every requested scenario (`66/66`) is always recorded & rendered!
        missing_specs = [s for s in matched_specs if s.id not in by_id_res]
        if missing_specs and not getattr(args, "challenger", "") and not getattr(args, "rival", ""):
            retry_batches = partition_duel_batches(missing_specs, max_batch_size=batch_size, default_map=args.map)
            with concurrent.futures.ThreadPoolExecutor(
                max_workers=min(max_workers, max(1, len(retry_batches)))
            ) as retry_pool:
                retry_futs = {}
                for eff_map, r1, r2, b_idx, b_specs in retry_batches:
                    m_slug = Path(eff_map).stem
                    btag = f"{r1}_vs_{r2}_retry_b{b_idx}" if eff_map == args.map else f"{m_slug}_{r1}_vs_{r2}_retry_b{b_idx}"
                    fut = retry_pool.submit(
                        run_single_container,
                        args,
                        r1,
                        save_replays_dir,
                        r2,
                        [s.id for s in b_specs],
                        btag,
                        eff_map,
                        rev_meta,
                    )
                    retry_futs[fut] = (eff_map, r1, r2, b_idx, btag)
                retry_reports: dict[str, dict[str, Any]] = {}
                for fut in concurrent.futures.as_completed(retry_futs):
                    _eff_map, r1, r2, b_idx, btag = retry_futs[fut]
                    retry_reports[btag] = fut.result()
            for eff_map, r1, r2, b_idx, _b_specs in retry_batches:
                m_slug = Path(eff_map).stem
                btag = f"{r1}_vs_{r2}_retry_b{b_idx}" if eff_map == args.map else f"{m_slug}_{r1}_vs_{r2}_retry_b{b_idx}"
                sr = retry_reports[btag]
                for sc_res in sr.get("scenarios", []):
                    sid = sc_res.get("id")
                    if sid and sid not in by_id_res:
                        by_id_res[sid] = sc_res
                if sr.get("debug_errors") or sr.get("bot1_log_tail") or sr.get("bot2_log_tail"):
                    print(
                        f"[DEBUG {opp_mode} {btag}] phase={sr.get('debug_phase')} errors={sr.get('debug_errors')}\n"
                        f"  bot1_tail={sr.get('bot1_log_tail', '')[-400:]}\n"
                        f"  bot2_tail={sr.get('bot2_log_tail', '')[-400:]}",
                        file=sys.stderr,
                    )
                if sr.get("replay_path"):
                    race_reports_for_render.append(
                        build_render_race_spec(
                            r1=r1,
                            r2=r2,
                            btag=btag,
                            opp_mode=opp_mode,
                            map_host_path=str(maps_dir_resolved / eff_map),
                            replay_path=sr["replay_path"],
                            duels=sr.get("scenarios", []),
                            p1_color=DEFAULT_P1_COLOR,
                            p2_color=DEFAULT_P2_COLOR,
                        )
                    )

        if paired:
            record_related_starts(matched_specs, by_id_res)
        all_scens = [by_id_res[s.id] for s in matched_specs if s.id in by_id_res] + extra_res
        sc2_wall_ms = round((time.monotonic() - t0) * 1000.0, 1)
        report = _build_aggregate_report(args, all_scens, sc2_wall_ms, opp_mode)
    else:
        target_race = matched_specs[0].our_race if args.race.lower() != "all" else args.race
        target_enemy = getattr(args, "enemy_race", "")
        report = run_single_container(args, target_race, save_replays_dir, enemy_race=target_enemy, rev_meta=rev_meta)
        sc2_wall_ms = round((time.monotonic() - t0) * 1000.0, 1)
        report["sc2_duel_wall_ms"] = sc2_wall_ms

    report["rev_id"] = rev_meta["rev_id"]
    report["commit_id"] = rev_meta["commit_id"]
    report["rev_label"] = rev_meta["rev_label"]
    if shard_count > 1:
        report["shard_index"] = shard_index
        report["shard_count"] = shard_count

    if render_dir is not None and args.mode == "duel" and race_reports_for_render:
        t_ren0 = time.monotonic()
        render_dir.mkdir(parents=True, exist_ok=True)
        renderer = _load_3d_renderer(Path(args.repo_dir).resolve())
        video_fmt = str(getattr(args, "video_format", DEFAULT_VIDEO_FORMAT) or DEFAULT_VIDEO_FORMAT).strip().lower()
        max_render_frames = max(1, int(getattr(args, "max_render_frames", DEFAULT_MAX_RENDER_FRAMES)))
        global_p1_name = (
            race_reports_for_render[0]["p1_name"]
            if len(race_reports_for_render) == 1
            else "Mothman"
        )
        global_p2_name = (
            race_reports_for_render[0]["p2_name"]
            if len(race_reports_for_render) == 1
            else ("Mothman-SP" if opp_mode == "self" else "MicroDummy")
        )
        render_res = renderer.render_arena_replays_parallel(
            race_specs=race_reports_for_render,
            out_dir=render_dir,
            step=args.render_step,
            fps=args.render_fps,
            render_size=(960, 720),
            minimap_size=(180, 180),
            webp_size=(800, 600),
            max_frames_per_duel=max_render_frames,
            workers=min(max_workers, len(race_reports_for_render)),
            video_format=video_fmt,
            p1_name=global_p1_name,
            p2_name=global_p2_name,
            p1_color=DEFAULT_P1_COLOR,
            p2_color=DEFAULT_P2_COLOR,
        )
        render_wall_ms = round((time.monotonic() - t_ren0) * 1000.0, 1)
        report["render_3d_wall_ms"] = render_wall_ms
        report["total_wall_ms"] = round((time.monotonic() - t0) * 1000.0, 1)
        report["visuals"] = render_res if isinstance(render_res, dict) else {"render_dir": str(render_dir)}

    if args.compare:
        base_path = Path(args.compare)
        if base_path.is_file():
            base_doc = json.loads(base_path.read_text(encoding="utf-8"))
            base_by_id = {s["id"]: s for s in base_doc.get("scenarios", []) if "id" in s}
            cur_by_id = {s["id"]: s for s in report.get("scenarios", []) if "id" in s}
            common_ids = [sid for sid in cur_by_id if sid in base_by_id]
            win_set = {"Mothman", "Mothman-P1"}
            draw_set = {"Draw"}
            c_wins_base = sum(1 for sid in common_ids if base_by_id[sid].get("winner") in win_set)
            c_wins_cur = sum(1 for sid in common_ids if cur_by_id[sid].get("winner") in win_set)
            c_draws_base = sum(1 for sid in common_ids if base_by_id[sid].get("winner") in draw_set)
            c_draws_cur = sum(1 for sid in common_ids if cur_by_id[sid].get("winner") in draw_set)
            c_losses_base = len(common_ids) - c_wins_base - c_draws_base
            c_losses_cur = len(common_ids) - c_wins_cur - c_draws_cur
            b_p1 = sum(float(base_by_id[sid].get("p1_lost_val", 0.0)) for sid in common_ids)
            b_p2 = sum(float(base_by_id[sid].get("p2_lost_val", 0.0)) for sid in common_ids)
            c_p1 = sum(float(cur_by_id[sid].get("p1_lost_val", 0.0)) for sid in common_ids)
            c_p2 = sum(float(cur_by_id[sid].get("p2_lost_val", 0.0)) for sid in common_ids)
            b_agg = round(b_p2 / max(1.0, b_p1), 2) if b_p1 > 0 else 99.0
            c_agg = round(c_p2 / max(1.0, c_p1), 2) if c_p1 > 0 else 99.0
            def _med(vals: list[float]) -> float:
                if not vals:
                    return 1.0
                sv = sorted(vals)
                mid = len(sv) // 2
                return round(sv[mid] if len(sv) % 2 == 1 else 0.5 * (sv[mid - 1] + sv[mid]), 2)
            b_med = _med([float(base_by_id[sid].get("trade_ratio", 0.0)) for sid in common_ids])
            c_med = _med([float(cur_by_id[sid].get("trade_ratio", 0.0)) for sid in common_ids])
            b_atk = sum(int(base_by_id[sid].get("mothman_attack_unit_cmds", 0)) for sid in common_ids)
            b_mov = sum(int(base_by_id[sid].get("mothman_move_unit_cmds", 0)) for sid in common_ids)
            c_atk = sum(int(cur_by_id[sid].get("mothman_attack_unit_cmds", 0)) for sid in common_ids)
            c_mov = sum(int(cur_by_id[sid].get("mothman_move_unit_cmds", 0)) for sid in common_ids)
            b_am = round(b_atk / max(1, b_mov), 2)
            c_am = round(c_atk / max(1, c_mov), 2)
            per_scen = []
            for sid in common_ids:
                bs, cs = base_by_id[sid], cur_by_id[sid]
                bt = float(bs.get("trade_ratio", 0.0))
                ct = float(cs.get("trade_ratio", 0.0))
                b_sv = bs.get("spell_verified")
                c_sv = cs.get("spell_verified")
                b_nc = bs.get("non_combat_score")
                c_nc = cs.get("non_combat_score")
                nc_delta = round(float(c_nc) - float(b_nc), 1) if (b_nc is not None and c_nc is not None) else None
                per_scen.append({
                    "id": sid,
                    "prev_winner": bs.get("winner"),
                    "winner": cs.get("winner"),
                    "prev_trade": bt,
                    "trade": ct,
                    "trade_delta": round(ct - bt, 2),
                    "prev_spell_verified": b_sv,
                    "spell_verified": c_sv,
                    "prev_non_combat_score": b_nc,
                    "non_combat_score": c_nc,
                    "non_combat_score_delta": nc_delta,
                    "prev_atk": int(bs.get("mothman_attack_unit_cmds", 0)),
                    "atk": int(cs.get("mothman_attack_unit_cmds", 0)),
                    "prev_mov": int(bs.get("mothman_move_unit_cmds", 0)),
                    "mov": int(cs.get("mothman_move_unit_cmds", 0)),
                })
            flipped_to_win = [x["id"] for x in per_scen if x["prev_winner"] not in win_set and x["winner"] in win_set]
            flipped_from_win = [x["id"] for x in per_scen if x["prev_winner"] in win_set and x["winner"] not in win_set]
            spell_gained = [x["id"] for x in per_scen if x["prev_spell_verified"] is False and x["spell_verified"] is True]
            spell_lost = [x["id"] for x in per_scen if x["prev_spell_verified"] is True and x["spell_verified"] is False]
            improved = [
                x["id"] for x in per_scen
                if x["id"] in flipped_to_win
                or x["id"] in spell_gained
                or (x["non_combat_score_delta"] is not None and x["non_combat_score_delta"] >= 10.0 and x["id"] not in flipped_from_win)
                or (x["non_combat_score_delta"] is None and x["trade_delta"] >= 0.25 and x["id"] not in flipped_from_win and x["id"] not in spell_lost)
            ]
            regressed = [
                x["id"] for x in per_scen
                if x["id"] in flipped_from_win
                or x["id"] in spell_lost
                or (x["non_combat_score_delta"] is not None and x["non_combat_score_delta"] <= -10.0 and x["id"] not in flipped_to_win)
                or (x["non_combat_score_delta"] is None and x["trade_delta"] <= -0.25 and x["winner"] not in win_set and x["id"] not in flipped_to_win)
            ]
            spell_pairs = [x for x in per_scen if x["prev_spell_verified"] is not None
                           and x["spell_verified"] is not None]
            b_sv_cnt = sum(1 for x in spell_pairs if x["prev_spell_verified"] is True)
            c_sv_cnt = sum(1 for x in spell_pairs if x["spell_verified"] is True)
            sv_tot = len(spell_pairs)
            nc_common = [x for x in per_scen if x["non_combat_score_delta"] is not None]
            b_nc_avg = round(sum(float(x["prev_non_combat_score"]) for x in nc_common) / len(nc_common), 1) if nc_common else None
            c_nc_avg = round(sum(float(x["non_combat_score"]) for x in nc_common) / len(nc_common), 1) if nc_common else None
            nc_avg_delta = round(c_nc_avg - b_nc_avg, 1) if (b_nc_avg is not None and c_nc_avg is not None) else None
            report["comparison"] = {
                "baseline_path": str(base_path),
                "common_count": len(common_ids),
                "prev_record": f"{c_wins_base}W-{c_losses_base}L-{c_draws_base}D",
                "cur_record": f"{c_wins_cur}W-{c_losses_cur}L-{c_draws_cur}D",
                "prev_wins": c_wins_base,
                "cur_wins": c_wins_cur,
                "wins_delta": c_wins_cur - c_wins_base,
                "losses_delta": c_losses_cur - c_losses_base,
                "draws_delta": c_draws_cur - c_draws_base,
                "prev_agg_trade": b_agg,
                "cur_agg_trade": c_agg,
                "agg_trade_delta": round(c_agg - b_agg, 2),
                "prev_median_trade": b_med,
                "cur_median_trade": c_med,
                "median_trade_delta": round(c_med - b_med, 2),
                "prev_am_ratio": b_am,
                "cur_am_ratio": c_am,
                "am_ratio_delta": round(c_am - b_am, 2),
                "spell_checks_common": sv_tot,
                "prev_spell_verified": b_sv_cnt,
                "cur_spell_verified": c_sv_cnt,
                "spell_verified_delta": c_sv_cnt - b_sv_cnt,
                "spell_verified_gained": spell_gained,
                "spell_verified_lost": spell_lost,
                "non_combat_common": len(nc_common),
                "prev_avg_non_combat_score": b_nc_avg,
                "cur_avg_non_combat_score": c_nc_avg,
                "avg_non_combat_score_delta": nc_avg_delta,
                "flipped_to_win": flipped_to_win,
                "flipped_from_win": flipped_from_win,
                "improved": improved,
                "regressed": regressed,
                "has_regressions": bool(flipped_from_win or spell_lost or regressed),
                "by_scenario": per_scen,
            }
            cmp_r = report["comparison"]
            nc_cmp_str = f" | NCScore {b_nc_avg:.1f}->{c_nc_avg:.1f} ({nc_avg_delta:+.1f})" if nc_avg_delta is not None else ""
            print(
                f"[ARENA COMPARE vs {base_path.name}] common={len(common_ids)} | "
                f"{cmp_r['prev_record']} -> {cmp_r['cur_record']} (W {cmp_r['wins_delta']:+d}) | "
                f"AggTrade {b_agg:.2f}x -> {c_agg:.2f}x ({cmp_r['agg_trade_delta']:+.2f}x) | "
                f"MedTrade {b_med:.2f}x -> {c_med:.2f}x ({cmp_r['median_trade_delta']:+.2f}x) | "
                f"Spells {b_sv_cnt}/{sv_tot} -> {c_sv_cnt}/{sv_tot} ({cmp_r['spell_verified_delta']:+d}){nc_cmp_str} | "
                f"has_regressions={cmp_r['has_regressions']}",
                file=sys.stderr,
            )
            if improved:
                print(f"  + IMPROVED ({len(improved)}): {', '.join(improved[:12])}", file=sys.stderr)
            if spell_gained:
                print(f"  + SPELL GAINED ({len(spell_gained)}): {', '.join(spell_gained[:12])}", file=sys.stderr)
            if regressed:
                print(f"  ! REGRESSED ({len(regressed)}): {', '.join(regressed[:12])}", file=sys.stderr)
            if spell_lost:
                print(f"  ! SPELL LOST ({len(spell_lost)}): {', '.join(spell_lost[:12])}", file=sys.stderr)

    out_target = args.out or getattr(args, "json_out", "")
    if out_target:
        out_path = Path(out_target)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    rsum = report.get("summary") or {}
    if rsum.get("record_str"):
        sp_tot = int(rsum.get("spell_checks_total", 0) or 0)
        sp_ok = int(rsum.get("spell_verified_count", 0) or 0)
        sp_pg = int(rsum.get("spell_patch_gated_count", 0) or 0)
        sp_pg_s = f", +{sp_pg} 5.0.14-gated" if sp_pg > 0 else ""
        sp_str = f" | Spells={sp_ok}/{sp_tot} ({rsum.get('spell_verified_pct')}%{sp_pg_s})" if (sp_tot > 0 or sp_pg > 0) else ""
        print(
            f"[ARENA 3.1 {opp_mode}] {rsum['record_str']} | Trade={rsum.get('agg_trade_ratio')}x (med={rsum.get('median_trade_ratio')}x) | "
            f"A:M={rsum.get('am_ratio')}{sp_str} | wall={report.get('total_wall_ms')}ms",
            file=sys.stderr,
        )
        if "nomacro_scenarios_total" in rsum:
            print(
                f"[ARENA 3.1 macro] nomacro_leaks={rsum.get('nomacro_leak_count', 0)}/{rsum.get('nomacro_scenarios_total', 0)} | "
                f"bldgs={rsum.get('total_macro_buildings_built', 0)} | workers={rsum.get('total_macro_workers_trained', 0)} | "
                f"macro_cmds={rsum.get('total_macro_ability_cmds', 0)}",
                file=sys.stderr,
            )
        if "avg_concave_arc_width" in rsum:
            print(
                f"[ARENA 3.1 pos] arc={rsum.get('avg_concave_arc_width')}t | "
                f"role_inv={rsum.get('avg_role_inversion_pct')}% | "
                f"splash_clump={rsum.get('avg_anti_splash_clump_score')} | "
                f"dps_active={rsum.get('avg_dps_active_pct')}%",
                file=sys.stderr,
            )
        bt = rsum.get("by_tier") or {}
        if bt:
            parts = []
            for tn in VALID_TIERS:
                if tn in bt:
                    te = bt[tn]
                    sub: list[str] = []
                    if "econ_passes" in te:
                        sub.append(
                            f"def={te['econ_passes']}P-{te['econ_fails']}F "
                            f"(net={te['avg_net_econ_score']}M, mined={te['avg_minerals_gathered']}M, "
                            f"up={te['avg_mining_uptime_pct']}%, wlost={te['total_workers_lost']})"
                        )
                    if "runby_passes" in te:
                        sub.append(
                            f"runby={te['runby_passes']}P-{te['runby_fails']}F "
                            f"(score={te['avg_runby_score']}, wkills={te['total_enemy_workers_killed']}, "
                            f"denied={te['avg_enemy_minerals_denied']}M)"
                        )
                    if "non_combat_passes" in te:
                        sub.append(
                            f"nc={te['non_combat_passes']}P-{te['non_combat_fails']}F "
                            f"(avg_score={te['avg_non_combat_score']}/100)"
                        )
                    if sub:
                        parts.append(f"{tn}: {'; '.join(sub)}")
                    else:
                        parts.append(f"{tn}: {te['mothman_wins']}W-{te['p2_wins']}L-{te['draws']}D ({te['agg_trade_ratio']}x)")
            if parts:
                print(f"[ARENA 3.0 by_tier] {' | '.join(parts)}", file=sys.stderr)
        vis = report.get("visuals") or {}
        if isinstance(vis, dict) and vis.get("clips_count") is not None:
            vfmt_out = vis.get("video_format") or "mp4"
            vbytes = int(vis.get("total_video_bytes") or vis.get("total_mp4_bytes") or vis.get("total_webp_bytes") or 0)
            print(
                f"[ARENA 3.0 3d] fmt={vfmt_out} clips={vis.get('clips_count')} "
                f"max_frames={vis.get('max_frames_per_duel')} bytes={vbytes} "
                f"wall={report.get('render_3d_wall_ms')}ms",
                file=sys.stderr,
            )
    print(json.dumps(report, indent=2))
    return 0


# -----------------------------------------------------------------------------
# In-Container Real-SC2 Map Terrain Geometry Analyzer
# -----------------------------------------------------------------------------
class MapTerrainAnalyzer:
    """Computes real SC2 map arena sites for all 5 terrain modes."""

    def __init__(self, game_info: Any) -> None:
        sr = game_info.start_raw
        self.pg = sr.pathing_grid
        self.plg = sr.placement_grid
        self.th = sr.terrain_height
        self.w = int(self.pg.size.x)
        self.h = int(self.pg.size.y)
        self.pg_data = self.pg.data
        self.pg_bpp = int(self.pg.bits_per_pixel)
        self.plg_data = self.plg.data
        self.plg_bpp = int(self.plg.bits_per_pixel)
        self.th_data = self.th.data
        self.th_w = int(self.th.size.x)
        self.th_h = int(self.th.size.y)
        self.start_locs = [(float(p.x), float(p.y)) for p in sr.start_locations]
        self.resource_blockers: list[tuple[float, float]] = []
        self.sites: dict[str, ArenaSite] = {}
        self.feature_meta: dict[str, dict[str, Any]] = {}
        self.sites["open"] = self._find_open_site(rx=8, ry=5)
        self.sites["flank-surround"] = self._find_open_site(rx=10, ry=8, fallback=self.sites["open"])
        self.sites["high-ground-ramp"] = self._find_ramp_site(fallback=self.sites["open"])
        self.sites["cliff-air-chasm"] = self._find_cliff_chasm_site(fallback=self.sites["open"])
        self.sites["mineral-line-harass"] = self.sites["open"]  # refined once obs minerals arrive
        self.sites["mineral-wall"] = self.sites["open"]
        self.sites["destructible-rock"] = self.sites["open"]
        self.sites["collapsible-tower"] = self.sites["high-ground-ramp"]
        self.sites["main-ramp-wall"] = self.sites["high-ground-ramp"]
        self.sites["natural-expand"] = self.sites["mineral-line-harass"]

    def is_pathable(self, x: int, y: int, margin: int = 8) -> bool:
        if x < margin or y < margin or x >= self.w - margin or y >= self.h - margin:
            return False
        idx = y * self.w + x
        if self.pg_bpp == 1:
            return bool((self.pg_data[idx // 8] >> (7 - (idx % 8))) & 1)
        return self.pg_data[idx] != 0

    def is_buildable(self, x: int, y: int, margin: int = 8) -> bool:
        if x < margin or y < margin or x >= self.w - margin or y >= self.h - margin:
            return False
        idx = y * self.w + x
        if self.plg_bpp == 1:
            return bool((self.plg_data[idx // 8] >> (7 - (idx % 8))) & 1)
        return self.plg_data[idx] != 0

    def find_buildable_spots(
        self,
        anchor_x: float,
        anchor_y: float,
        count: int,
        avoid: list[tuple[float, float]] | None = None,
        with_addon: bool = False,
        min_spacing: float = 5.5,
        avoid_large: list[tuple[float, float]] | None = None,
        large_radius: float = 12.0,
    ) -> list[tuple[float, float]]:
        """Find `count` clean buildable 3x3 (or 5x3+margin with Terran addon) building centers near anchor."""
        chosen: list[tuple[float, float]] = []
        avoid_pts = list(avoid or [])
        avoid_big = list(avoid_large or [])
        ax, ay = int(round(anchor_x)), int(round(anchor_y))
        x_hi = 5 if with_addon else 2
        y_lo = -2 if with_addon else -1

        def _ok(cx: int, cy: int) -> bool:
            bx, by = cx + 0.5, cy + 0.5
            if any(math.hypot(bx - ox, by - oy) < large_radius for ox, oy in avoid_big):
                return False
            if with_addon and any(
                math.hypot((bx + 2.5) - ox, (by - 0.5) - oy) < max(6.0, large_radius - 1.5)
                for ox, oy in avoid_big
            ):
                return False
            if any(math.hypot(bx - ox, by - oy) < 5.5 for ox, oy in avoid_pts):
                return False
            if any(math.hypot(bx - ox, by - oy) < min_spacing for ox, oy in chosen):
                return False
            for dx in range(-1, x_hi):
                for dy in range(y_lo, 2):
                    if not self.is_buildable(cx + dx, cy + dy, margin=10):
                        return False
            return True

        for rad in range(4, 34, 2):
            for dx in range(-rad, rad + 1, 2):
                for dy in (-rad, rad) if abs(dx) < rad else range(-rad, rad + 1, 2):
                    tx, ty = ax + dx, ay + dy
                    if _ok(tx, ty):
                        chosen.append((tx + 0.5, ty + 0.5))
                        if len(chosen) >= count:
                            return chosen
        while len(chosen) < count:
            fx, fy = self.snap_pathable(anchor_x + len(chosen) * 5.0, anchor_y, max_rad=8)
            chosen.append((float(round(fx)) + 0.5, float(round(fy)) + 0.5))
        return chosen

    def height_at(self, x: int, y: int) -> int:
        cx = max(0, min(self.th_w - 1, int(round(x))))
        cy = max(0, min(self.th_h - 1, int(round(y))))
        return int(self.th_data[cy * self.th_w + cx])

    def near_start(self, x: float, y: float, min_dist: float = 24.0) -> bool:
        return any(math.hypot(x - sx, y - sy) < min_dist for sx, sy in self.start_locs)

    def near_resource_blocker(self, x: float, y: float, min_dist: float = 8.0) -> bool:
        return any(math.hypot(x - rx, y - ry) < min_dist for rx, ry in self.resource_blockers)

    def snap_buildable_footprint(
        self,
        x: float,
        y: float,
        footprint_size: int = 2,
        avoid: list[tuple[float, float, float]] | None = None,
        max_rad: int = 12,
        creep_img: Any = None,
        accepts: Callable[[float, float], bool] | None = None,
    ) -> tuple[float, float]:
        """Find closest buildable grid center for an NxN structure (5x5 uses .5 center, 2x2 uses integer center)."""
        half_off = 0.5 if (footprint_size % 2 == 1) else 0.0
        lo = -(footprint_size // 2)
        hi = lo + footprint_size
        ix, iy = int(round(x - half_off)), int(round(y - half_off))
        avoid_list = avoid or []

        def _is_creep(cx_t: int, cy_t: int) -> bool:
            if creep_img is None or not getattr(creep_img, "data", None):
                return True
            cw = int(creep_img.size.x)
            ch = int(creep_img.size.y)
            if cx_t < 0 or cy_t < 0 or cx_t >= cw or cy_t >= ch:
                return False
            idx = cy_t * cw + cx_t
            bpp = int(creep_img.bits_per_pixel)
            if bpp == 1:
                return bool((creep_img.data[idx // 8] >> (7 - (idx % 8))) & 1)
            return creep_img.data[idx] != 0

        def ok(cx_i: int, cy_i: int, check_creep: bool) -> bool:
            cx_f, cy_f = cx_i + half_off, cy_i + half_off
            if accepts is not None and not accepts(cx_f, cy_f):
                return False
            if any(math.hypot(cx_f - ax, cy_f - ay) < ar for ax, ay, ar in avoid_list):
                return False
            for ox in range(lo, hi):
                for oy in range(lo, hi):
                    if not self.is_buildable(cx_i + ox, cy_i + oy, margin=8):
                        return False
                    if check_creep and not _is_creep(cx_i + ox, cy_i + oy):
                        return False
            return True

        passes = (True, False) if (creep_img is not None and getattr(creep_img, "data", None)) else (False,)
        for check_creep in passes:
            if ok(ix, iy, check_creep):
                return float(ix) + half_off, float(iy) + half_off
            for rad in range(1, max_rad + 1):
                best: tuple[float, float, float] | None = None
                for dx in range(-rad, rad + 1):
                    for dy in range(-rad, rad + 1):
                        if max(abs(dx), abs(dy)) != rad:
                            continue
                        tx, ty = ix + dx, iy + dy
                        if ok(tx, ty, check_creep):
                            cx_f, cy_f = tx + half_off, ty + half_off
                            d2 = (cx_f - x) ** 2 + (cy_f - y) ** 2
                            if best is None or d2 < best[0]:
                                best = (d2, cx_f, cy_f)
                if best is not None:
                    return best[1], best[2]
        if accepts is not None:
            # Preserve a legal spawn if the requested geometry is impossible.
            # The observed check will exclude this run if it misses the target.
            return self.snap_buildable_footprint(x, y, footprint_size, avoid, max_rad, creep_img)
        return float(ix) + half_off, float(iy) + half_off

    def site_offset_world(self, site: ArenaSite, dx: float, dy: float) -> tuple[float, float]:
        """Project local (dx, dy) in `site` frame into clamped world coordinates."""
        wx = site.cx + dx * site.ux + dy * site.px
        wy = site.cy + dx * site.uy + dy * site.py
        wx = max(8.0, min(float(self.w - 8), wx))
        wy = max(8.0, min(float(self.h - 8), wy))
        return wx, wy

    def snap_pathable(
        self,
        x: float,
        y: float,
        max_rad: int = 5,
        target_height: int | None = None,
    ) -> tuple[float, float]:
        ix, iy = int(round(x)), int(round(y))

        def ok(tx: int, ty: int) -> bool:
            if not self.is_pathable(tx, ty, margin=6):
                return False
            if target_height is not None and abs(self.height_at(tx, ty) - target_height) > 6:
                return False
            return True

        if ok(ix, iy):
            return float(x), float(y)
        for rad in range(1, max_rad + 1):
            best: tuple[float, int, int] | None = None
            for dx in range(-rad, rad + 1):
                for dy in range(-rad, rad + 1):
                    if max(abs(dx), abs(dy)) != rad:
                        continue
                    tx, ty = ix + dx, iy + dy
                    if ok(tx, ty):
                        d2 = (tx - x) ** 2 + (ty - y) ** 2
                        if best is None or d2 < best[0]:
                            best = (d2, tx, ty)
            if best is not None:
                return float(best[1]), float(best[2])
        if target_height is not None:
            return self.snap_pathable(x, y, max_rad=max_rad + 2, target_height=None)
        return float(x), float(y)

    def _find_open_site(
        self,
        rx: int,
        ry: int,
        fallback: ArenaSite | None = None,
        min_start_dist: float = 28.0,
        *,
        retreat_room: int = 0,
        ground_cells=(),
    ) -> ArenaSite:
        cx0, cy0 = self.w // 2, self.h // 2
        site_kind = "open" if rx <= 8 else "flank-surround"
        stride = 1 if retreat_room else 2
        for req_dist in ((min_start_dist, 0.0) if min_start_dist > 0.0 else (0.0,)):
            for rad in range(0, 56, 2):
                for dx in range(-rad, rad + 1, 2):
                    for dy in (-rad, rad) if abs(dx) < rad else range(-rad, rad + 1, 2):
                        tx, ty = cx0 + dx, cy0 + dy
                        if req_dist > 0.0 and self.near_start(float(tx), float(ty), min_dist=req_dist):
                            continue
                        if not all(self.is_pathable(tx + ox, ty + oy) for ox, oy in ground_cells):
                            continue
                        if all(
                            self.is_pathable(tx + ox, ty + oy, margin=14)
                            for ox in range(-rx - retreat_room, rx + 1, stride)
                            for oy in range(-ry, ry + 1, stride)
                        ):
                            return ArenaSite(terrain=site_kind, cx=float(tx), cy=float(ty))
        return fallback or ArenaSite(terrain=site_kind, cx=float(cx0), cy=float(cy0))

    def _find_ramp_site(self, fallback: ArenaSite) -> ArenaSite:
        """Locate a walkable ramp transitioning between two distinct SC2 elevation plateaus."""
        dirs = [
            (1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0),
            (0.7071, 0.7071), (-0.7071, 0.7071), (0.7071, -0.7071), (-0.7071, -0.7071),
        ]
        best: tuple[float, ArenaSite] | None = None
        cx0, cy0 = self.w / 2.0, self.h / 2.0
        for y in range(22, self.h - 22, 2):
            for x in range(22, self.w - 22, 2):
                if not self.is_pathable(x, y, margin=14):
                    continue
                if self.near_start(x, y, min_dist=26.0):
                    continue
                for ux, uy in dirs:
                    px, py = -uy, ux
                    hx = int(round(x - 5.0 * ux))
                    hy = int(round(y - 5.0 * uy))
                    lx = int(round(x + 5.0 * ux))
                    ly = int(round(y + 5.0 * uy))
                    if not (self.is_pathable(hx, hy, margin=12) and self.is_pathable(lx, ly, margin=12)):
                        continue
                    hh = self.height_at(hx, hy)
                    lh = self.height_at(lx, ly)
                    if hh - lh < 12:
                        continue
                    # Confirm walkable transition through midpoint & flat plateaus on both sides
                    mid_ok = all(
                        self.is_pathable(int(round(x + s * ux)), int(round(y + s * uy)), margin=12)
                        for s in (-3, -1, 0, 1, 3)
                    )
                    if not mid_ok:
                        continue
                    hi_ok = sum(
                        1
                        for a in (-3, -5, -7)
                        for b in (-2, 0, 2)
                        if self.is_pathable(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py)), margin=10)
                        and abs(self.height_at(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py))) - hh) <= 5
                    )
                    lo_ok = sum(
                        1
                        for a in (3, 5, 7)
                        for b in (-2, 0, 2)
                        if self.is_pathable(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py)), margin=10)
                        and abs(self.height_at(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py))) - lh) <= 5
                    )
                    if hi_ok >= 7 and lo_ok >= 7:
                        # Prefer central ramps with clean 9/9 plateau support
                        dist_center = math.hypot(x - cx0, y - cy0)
                        score = (hi_ok + lo_ok) * 10.0 - dist_center * 0.4 + min(hh - lh, 32)
                        site = ArenaSite(
                            terrain="high-ground-ramp",
                            cx=float(x),
                            cy=float(y),
                            ux=ux,
                            uy=uy,
                            px=px,
                            py=py,
                            high_height=hh,
                            low_height=lh,
                        )
                        if best is None or score > best[0]:
                            best = (score, site)
        return best[1] if best is not None else fallback

    def _find_cliff_chasm_site(self, fallback: ArenaSite) -> ArenaSite:
        """Locate a pathable ground edge directly overlooking unpathable air chasm/deadspace."""
        dirs = [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)]
        best: tuple[float, ArenaSite] | None = None
        cx0, cy0 = self.w / 2.0, self.h / 2.0
        for y in range(20, self.h - 20, 3):
            for x in range(20, self.w - 20, 3):
                if self.near_start(x, y, min_dist=26.0):
                    continue
                for ux, uy in dirs:
                    px, py = -uy, ux
                    gnd_ok = sum(
                        1
                        for a in (-3, -5, -7)
                        for b in (-3, 0, 3)
                        if self.is_pathable(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py)), margin=10)
                    )
                    if gnd_ok < 8:
                        continue
                    chasm_ok = sum(
                        1
                        for a in (2, 4, 6, 8)
                        for b in (-3, 0, 3)
                        if not self.is_pathable(int(round(x + a * ux + b * px)), int(round(y + a * uy + b * py)), margin=4)
                        and 8 <= int(round(x + a * ux + b * px)) < self.w - 8
                        and 8 <= int(round(y + a * uy + b * py)) < self.h - 8
                    )
                    if chasm_ok >= 10:
                        dist_center = math.hypot(x - cx0, y - cy0)
                        score = gnd_ok * 6.0 + chasm_ok * 8.0 - dist_center * 0.35
                        site = ArenaSite(
                            terrain="cliff-air-chasm",
                            cx=float(x),
                            cy=float(y),
                            ux=ux,
                            uy=uy,
                            px=px,
                            py=py,
                        )
                        if best is None or score > best[0]:
                            best = (score, site)
        return best[1] if best is not None else fallback

    def refine_mineral_site(self, obs: Any, th_positions: list[tuple[float, float]]) -> None:
        """Find an unoccupied expansion mineral line directly from SC2 mineral field units
        and ensure open/flank-surround sites stay >= 28t clear of ALL starting TownHalls."""
        for tx, ty in th_positions:
            if not any(math.hypot(tx - sx, ty - sy) < 4.0 for sx, sy in self.start_locs):
                self.start_locs.append((float(tx), float(ty)))
        for s_key, rx, ry in (("open", 8, 5), ("flank-surround", 10, 8)):
            cur_s = self.sites.get(s_key)
            if cur_s is not None and self.near_start(cur_s.cx, cur_s.cy, min_dist=28.0):
                self.sites[s_key] = self._find_open_site(
                    rx=rx, ry=ry, fallback=self.sites.get("open"), min_start_dist=28.0,
                )
        mins = [
            (float(u.pos.x), float(u.pos.y))
            for u in obs.raw_data.units
            if u.unit_type in MINERAL_IDS
        ]
        if not mins:
            return
        # Connected-component cluster mineral patches within 10t
        visited = [False] * len(mins)
        clusters: list[list[tuple[float, float]]] = []
        for i in range(len(mins)):
            if visited[i]:
                continue
            q = deque([i])
            visited[i] = True
            comp: list[tuple[float, float]] = []
            while q:
                cur = q.popleft()
                comp.append(mins[cur])
                for j in range(len(mins)):
                    if not visited[j] and math.hypot(mins[cur][0] - mins[j][0], mins[cur][1] - mins[j][1]) <= 10.0:
                        visited[j] = True
                        q.append(j)
            if len(comp) >= 6:
                clusters.append(comp)
        if not clusters:
            return

        # Pick an unoccupied expansion mineral line (far from both starting TownHalls)
        best_site: tuple[float, ArenaSite] | None = None
        cx0, cy0 = self.w / 2.0, self.h / 2.0
        for comp in clusters:
            mx = sum(p[0] for p in comp) / len(comp)
            my = sum(p[1] for p in comp) / len(comp)
            min_th_d = min((math.hypot(mx - tx, my - ty) for tx, ty in th_positions), default=99.0)
            if min_th_d < 22.0:
                continue
            # Find direction away from the mineral arc into the open expansion interior
            best_dir: tuple[float, float, float] | None = None
            for deg in range(0, 360, 15):
                rad = math.radians(deg)
                ux, uy = math.cos(rad), math.sin(rad)
                bx, by = mx + 6.5 * ux, my + 6.5 * uy
                clear = sum(
                    1
                    for ox in (-2, 0, 2)
                    for oy in (-2, 0, 2)
                    if self.is_pathable(int(round(bx + ox)), int(round(by + oy)), margin=10)
                    and all(math.hypot(bx + ox - pmx, by + oy - pmy) >= 2.2 for pmx, pmy in comp)
                )
                if clear >= 8:
                    # Prefer outward direction toward map center
                    to_ctr = (cx0 - mx) * ux + (cy0 - my) * uy
                    sc = clear * 20.0 + to_ctr * 0.2
                    if best_dir is None or sc > best_dir[0]:
                        best_dir = (sc, ux, uy)
            if best_dir is None:
                continue
            _, ux, uy = best_dir
            px, py = -uy, ux
            # Center arena 5.5t out from mineral centroid so dx=-3..0 sits right inside mineral line & dx=+4..6 approaches it
            acx, acy = mx + 5.5 * ux, my + 5.5 * uy
            dist_center = math.hypot(acx - cx0, acy - cy0)
            score = min(min_th_d, 60.0) * 1.5 - dist_center * 0.5 + len(comp) * 2.0
            site = ArenaSite(
                terrain="mineral-line-harass",
                cx=float(acx),
                cy=float(acy),
                ux=ux,
                uy=uy,
                px=px,
                py=py,
            )
            if best_site is None or score > best_site[0]:
                best_site = (score, site)
        if best_site is not None:
            self.sites["mineral-line-harass"] = best_site[1]

    def _find_traversal_axis(self, cx: float, cy: float, radius: float = 5.5, toward: tuple[float, float] | None = None) -> tuple[float, float]:
        """Find unit vector (ux, uy) passing cleanly across a map feature with pathable open space on both sides."""
        best: tuple[float, float, float] | None = None
        tx, ty = toward if toward is not None else (self.w / 2.0, self.h / 2.0)
        for deg in range(0, 180, 15):
            rad = math.radians(deg)
            ux, uy = math.cos(rad), math.sin(rad)
            c_neg = sum(
                1 for ox in (-1.5, 0.0, 1.5) for oy in (-1.5, 0.0, 1.5)
                if self.is_pathable(int(round(cx - radius * ux + ox)), int(round(cy - radius * uy + oy)), margin=8)
            )
            c_pos = sum(
                1 for ox in (-1.5, 0.0, 1.5) for oy in (-1.5, 0.0, 1.5)
                if self.is_pathable(int(round(cx + radius * ux + ox)), int(round(cy + radius * uy + oy)), margin=8)
            )
            if min(c_neg, c_pos) >= 4:
                sc = float(min(c_neg, c_pos)) * 10.0 + float(c_neg + c_pos)
                if best is None or sc > best[0]:
                    best = (sc, ux, uy)
        if best is None:
            dx, dy = tx - cx, ty - cy
            d = max(1e-6, math.hypot(dx, dy))
            return (dx / d, dy / d)
        _, ux, uy = best
        # Orient +u pointing toward `toward` (e.g. from P1 side across obstacle toward enemy side)
        if (tx - cx) * ux + (ty - cy) * uy < 0.0:
            ux, uy = -ux, -uy
        return (ux, uy)

    def refine_map_features(
        self,
        obs: Any,
        p1_th_pos: tuple[float, float] | None,
        p2_th_pos: tuple[float, float] | None,
    ) -> None:
        """Dynamically locate real SC2 neutral map features for non-combat drills (zero hardcoded coords)."""
        cx0, cy0 = self.w / 2.0, self.h / 2.0
        p1_ref = p1_th_pos or (cx0, cy0)
        p2_ref = p2_th_pos or (cx0, cy0)

        # 1. Reduced-mineral walls / worker-only seams (Snapshot-safe across fog-of-war!)
        all_neutral_mins = [
            u for u in obs.raw_data.units
            if u.alliance == 3 and int(u.unit_type) in MINERAL_IDS
        ]
        all_geysers = [
            (float(u.pos.x), float(u.pos.y))
            for u in obs.raw_data.units
            if u.alliance == 3 and int(u.unit_type) in GEYSER_IDS
        ]
        self.resource_blockers = [
            (float(u.pos.x), float(u.pos.y)) for u in all_neutral_mins
        ] + list(all_geysers)
        # Priority A: explicit reduced-mineral walls (`0 < contents <= 250`) or dedicated wall patch types
        # (`1996` MineralField450 on Persephone, `887` BattleStationMineralField750 seams on LeyLines)
        wall_mins = [
            u for u in all_neutral_mins
            if (0 < int(getattr(u, "mineral_contents", 0) or 0) <= 250)
            or (
                int(u.unit_type) in (1996, 887)
                and sum(
                    1 for v in all_neutral_mins
                    if int(v.unit_type) == int(u.unit_type)
                    and math.hypot(float(u.pos.x) - float(v.pos.x), float(u.pos.y) - float(v.pos.y)) <= 5.5
                ) <= 3
            )
        ]
        w_clusters: list[list[Any]] = []
        if wall_mins:
            vis = [False] * len(wall_mins)
            for i in range(len(wall_mins)):
                if vis[i]:
                    continue
                q = deque([i])
                vis[i] = True
                comp = []
                while q:
                    cur = q.popleft()
                    comp.append(wall_mins[cur])
                    for j in range(len(wall_mins)):
                        if not vis[j] and math.hypot(wall_mins[cur].pos.x - wall_mins[j].pos.x, wall_mins[cur].pos.y - wall_mins[j].pos.y) <= 6.5:
                            vis[j] = True
                            q.append(j)
                w_clusters.append(comp)
        elif all_neutral_mins:
            # Priority B: dense multi-row mineral corridors (`>= 12` patches, e.g. Torches 15x RichMineralField)
            # or isolated geyser-less mineral seams (`<= 4` patches) when fog-Snapshot omits `mineral_contents`
            vis = [False] * len(all_neutral_mins)
            for i in range(len(all_neutral_mins)):
                if vis[i]:
                    continue
                q = deque([i])
                vis[i] = True
                comp = []
                while q:
                    cur = q.popleft()
                    comp.append(all_neutral_mins[cur])
                    for j in range(len(all_neutral_mins)):
                        if not vis[j] and math.hypot(all_neutral_mins[cur].pos.x - all_neutral_mins[j].pos.x, all_neutral_mins[cur].pos.y - all_neutral_mins[j].pos.y) <= 5.5:
                            vis[j] = True
                            q.append(j)
                has_geyser = any(
                    math.hypot(float(m.pos.x) - gx, float(m.pos.y) - gy) <= 10.5
                    for m in comp for gx, gy in all_geysers
                )
                if len(comp) >= 12 or (len(comp) <= 4 and not has_geyser):
                    w_clusters.append(comp)
        if w_clusters:
            best_wc = min(
                w_clusters,
                key=lambda comp: math.hypot(
                    sum(float(u.pos.x) for u in comp) / len(comp) - p1_ref[0],
                    sum(float(u.pos.y) for u in comp) / len(comp) - p1_ref[1],
                ),
            )
            wcx = sum(float(u.pos.x) for u in best_wc) / len(best_wc)
            wcy = sum(float(u.pos.y) for u in best_wc) / len(best_wc)
            ux, uy = self._find_traversal_axis(wcx, wcy, radius=5.5, toward=p2_ref)
            self.sites["mineral-wall"] = ArenaSite(
                terrain="mineral-wall", cx=wcx, cy=wcy, ux=ux, uy=uy, px=-uy, py=ux,
            )
            self.feature_meta["mineral-wall"] = {
                "tags": [int(u.tag) for u in best_wc],
                "positions": [(float(u.pos.x), float(u.pos.y)) for u in best_wc],
                "count": len(best_wc),
            }

        # 2. Destructible rocks / gates (Snapshot-safe: filter by real rock IDs, excl. flat unbuildable plates/bricks)
        d_rocks = [
            u for u in obs.raw_data.units
            if u.alliance == 3
            and int(u.unit_type) in DESTRUCTIBLE_ROCK_IDS
            and int(u.unit_type) not in FLAT_UNBUILDABLE_ROCK_IDS
        ]
        if d_rocks:
            best_r = min(
                d_rocks,
                key=lambda u: math.hypot(float(u.pos.x) - cx0, float(u.pos.y) - cy0)
                + 0.35 * math.hypot(float(u.pos.x) - p1_ref[0], float(u.pos.y) - p1_ref[1]),
            )
            rcx, rcy = float(best_r.pos.x), float(best_r.pos.y)
            near_rocks = [
                u for u in d_rocks
                if math.hypot(float(u.pos.x) - rcx, float(u.pos.y) - rcy) <= 6.5
            ]
            ux, uy = self._find_traversal_axis(rcx, rcy, radius=6.5, toward=p2_ref)
            self.sites["destructible-rock"] = ArenaSite(
                terrain="destructible-rock", cx=rcx, cy=rcy, ux=ux, uy=uy, px=-uy, py=ux,
            )
            self.feature_meta["destructible-rock"] = {
                "tags": [int(u.tag) for u in near_rocks],
                "positions": [(float(u.pos.x), float(u.pos.y)) for u in near_rocks],
                "count": len(near_rocks),
            }

        # 3. Collapsible rock / terran / purifier towers
        c_towers = [
            u for u in obs.raw_data.units
            if u.alliance == 3 and int(u.unit_type) in COLLAPSIBLE_TOWER_IDS
        ]
        if c_towers:
            best_t = min(
                c_towers,
                key=lambda u: math.hypot(float(u.pos.x) - cx0, float(u.pos.y) - cy0)
                + 0.35 * math.hypot(float(u.pos.x) - p1_ref[0], float(u.pos.y) - p1_ref[1]),
            )
            tcx, tcy = float(best_t.pos.x), float(best_t.pos.y)
            ux, uy = self._find_traversal_axis(tcx, tcy, radius=6.5, toward=p2_ref)
            self.sites["collapsible-tower"] = ArenaSite(
                terrain="collapsible-tower", cx=tcx, cy=tcy, ux=ux, uy=uy, px=-uy, py=ux,
            )
            self.feature_meta["collapsible-tower"] = {
                "tags": [int(best_t.tag)],
                "positions": [(tcx, tcy)],
                "count": 1,
            }

        # 4. Main-base ramp wall site (high-ground ramp crest near P1's starting TownHall)
        if p1_th_pos is not None:
            tx1, ty1 = p1_th_pos
            main_h = self.height_at(int(round(tx1)), int(round(ty1)))
            ramp_pts: list[tuple[int, int]] = []
            for y in range(max(8, int(ty1) - 24), min(self.h - 8, int(ty1) + 25)):
                for x in range(max(8, int(tx1) - 24), min(self.w - 8, int(tx1) + 25)):
                    d = math.hypot(x - tx1, y - ty1)
                    if d < 7.0 or d > 24.0:
                        continue
                    if self.is_pathable(x, y, margin=6) and not self.is_buildable(x, y, margin=6):
                        h_here = self.height_at(x, y)
                        if abs(h_here - main_h) <= 10:
                            # Must border lower ground within 4 tiles
                            has_low = any(
                                self.is_pathable(x + dx2, y + dy2, margin=6)
                                and self.height_at(x + dx2, y + dy2) <= main_h - 12
                                for dx2 in (-4, -2, 0, 2, 4)
                                for dy2 in (-4, -2, 0, 2, 4)
                            )
                            if has_low:
                                ramp_pts.append((x, y))
            if ramp_pts:
                # Pick connected ramp cluster closest to P1 TownHall
                rx_m = sum(p[0] for p in ramp_pts) / len(ramp_pts)
                ry_m = sum(p[1] for p in ramp_pts) / len(ramp_pts)
                close_rp = [p for p in ramp_pts if math.hypot(p[0] - rx_m, p[1] - ry_m) <= 6.5] or ramp_pts
                rx_c = sum(p[0] for p in close_rp) / len(close_rp)
                ry_c = sum(p[1] for p in close_rp) / len(close_rp)
                vx, vy = rx_c - tx1, ry_c - ty1
                vn = max(1e-6, math.hypot(vx, vy))
                ux, uy = vx / vn, vy / vn
                self.sites["main-ramp-wall"] = ArenaSite(
                    terrain="main-ramp-wall",
                    cx=float(rx_c),
                    cy=float(ry_c),
                    ux=ux,
                    uy=uy,
                    px=-uy,
                    py=ux,
                    high_height=main_h,
                    low_height=max(0, main_h - 16),
                )
                self.feature_meta["main-ramp-wall"] = {
                    "ramp_pos": (float(rx_c), float(ry_c)),
                    "th_pos": (float(tx1), float(ty1)),
                    "main_height": main_h,
                }

        # 5. Natural expansion sites (Snapshot-safe: cluster all neutral minerals into 6..10-patch bases)
        mins_all = [
            (float(u.pos.x), float(u.pos.y))
            for u in obs.raw_data.units
            if u.alliance == 3 and int(u.unit_type) in MINERAL_IDS
        ]
        if mins_all:
            vis_m = [False] * len(mins_all)
            exp_clusters: list[list[tuple[float, float]]] = []
            for i in range(len(mins_all)):
                if vis_m[i]:
                    continue
                q = deque([i])
                vis_m[i] = True
                comp = []
                while q:
                    cur = q.popleft()
                    comp.append(mins_all[cur])
                    for j in range(len(mins_all)):
                        if not vis_m[j] and math.hypot(mins_all[cur][0] - mins_all[j][0], mins_all[cur][1] - mins_all[j][1]) <= 10.0:
                            vis_m[j] = True
                            q.append(j)
                if 6 <= len(comp) <= 10:
                    exp_clusters.append(comp)

            def _pick_natural(th_pos: tuple[float, float], toward_pos: tuple[float, float]) -> ArenaSite | None:
                cands = []
                for comp in exp_clusters:
                    mx = sum(p[0] for p in comp) / len(comp)
                    my = sum(p[1] for p in comp) / len(comp)
                    d_th = math.hypot(mx - th_pos[0], my - th_pos[1])
                    if 16.0 <= d_th <= 46.0:
                        cands.append((d_th, comp, mx, my))
                if not cands:
                    return None
                _, comp, mx, my = min(cands, key=lambda t: t[0])
                # Place TH center ~6.5t away from mineral centroid toward open interior
                best_dir: tuple[float, float, float] | None = None
                for deg in range(0, 360, 15):
                    rad = math.radians(deg)
                    dux, duy = math.cos(rad), math.sin(rad)
                    bx, by = mx + 6.5 * dux, my + 6.5 * duy
                    clr = sum(
                        1 for ox in (-2, 0, 2) for oy in (-2, 0, 2)
                        if self.is_buildable(int(round(bx + ox)), int(round(by + oy)), margin=8)
                        and all(math.hypot(bx + ox - pmx, by + oy - pmy) >= 2.2 for pmx, pmy in comp)
                    )
                    if clr >= 7:
                        sc = clr * 15.0 + ((toward_pos[0] - mx) * dux + (toward_pos[1] - my) * duy) * 0.25
                        if best_dir is None or sc > best_dir[0]:
                            best_dir = (sc, dux, duy)
                if best_dir is None:
                    return None
                _, dux, duy = best_dir
                nx, ny = mx + 6.5 * dux, my + 6.5 * duy
                vx, vy = toward_pos[0] - nx, toward_pos[1] - ny
                vn = max(1e-6, math.hypot(vx, vy))
                ux, uy = vx / vn, vy / vn
                return ArenaSite(terrain="natural-expand", cx=nx, cy=ny, ux=ux, uy=uy, px=-uy, py=ux)

            if p1_th_pos is not None:
                ns1 = _pick_natural(p1_th_pos, (cx0, cy0))
                if ns1 is not None:
                    self.sites["natural-expand"] = ns1
                    self.feature_meta["natural-expand-p1"] = {"pos": (ns1.cx, ns1.cy)}
            if p2_th_pos is not None:
                ns2 = _pick_natural(p2_th_pos, (cx0, cy0))
                if ns2 is not None:
                    self.sites["natural-expand-p2"] = ns2
                    self.feature_meta["natural-expand-p2"] = {"pos": (ns2.cx, ns2.cy)}

    def compute_main_mineral_site(
        self,
        obs: Any,
        th_pos: tuple[float, float],
    ) -> tuple[ArenaSite, list[int], list[tuple[float, float]]]:
        """Build a spawn-symmetric site centered on a player's actual starting main TownHall & mineral line.

        Axis +u points FROM the mineral centroid THROUGH the TownHall into the open base front, so:
          - dx < 0 sits directly between the TownHall and real starting mineral patches (mining workers)
          - dx ~ +1.5..+2.5 sits on the front side of the TownHall (home defenders)
          - dx ~ +8.5..+9.5 sits right outside the starting main (harass entry vector)
        """
        mtags, mpos = extract_main_mineral_info(obs.raw_data.units, th_pos, max_dist=12.0)
        site = build_site_from_mineral_positions(th_pos, mpos, map_center=(self.w / 2.0, self.h / 2.0))
        return site, mtags, mpos

    def scenario_site(self, scen):
        if scen.replay_origin is not None:
            x, y = scen.replay_origin
            if not (0 < x < self.w and 0 < y < self.h):
                raise ValueError(f"{scen.id}: replay origin outside map")
            return ArenaSite(scen.terrain, x, y)
        site = self.sites.get(scen.terrain) or self.sites["open"]
        if getattr(self, "_formation_spec", None) is scen:
            return self._formation_site
        if open_formation(scen):
            # An integer spawn can straddle four tiles. Move both armies
            # together so the intended ranges and flanks survive placement.
            cells = {(math.floor(dx + sx), math.floor(dy + sy))
                     for name, _, dx, dy in scen.p1_units + scen.p2_units
                     if UNIT_IDS[name] not in AIR_UNIT_IDS
                     for sx in (-0.5, 0.5) for sy in (-0.5, 0.5)}
            if not all(self.is_pathable(int(site.cx) + x, int(site.cy) + y) for x, y in cells):
                site = self._find_open_site(8, 5, fallback=site, ground_cells=sorted(cells))
        self._formation_spec, self._formation_site = scen, site
        return site

    def resolve_spawn_point(
        self,
        scen: SkirmishSpec,
        unit_name: str,
        dx: float,
        dy: float,
        site_override: ArenaSite | None = None,
    ) -> tuple[float, float]:
        if site_override is not None:
            site = site_override
        elif scen.terrain == "natural-expand" and scen.non_combat_params.get("p2_natural") and "natural-expand-p2" in self.sites:
            site = self.sites["natural-expand-p2"]
        else:
            site = self.scenario_site(scen)
        if scen.terrain == "open" and site_override is None:
            return site.cx + dx, site.cy + dy
        ux, uy, px, py = site.ux, site.uy, site.px, site.py
        if scen.terrain == "high-ground-ramp" and scen.high_ground_side == "p2":
            ux, uy, px, py = -ux, -uy, -px, -py
        wx = site.cx + dx * ux + dy * px
        wy = site.cy + dx * uy + dy * py
        wx = max(8.0, min(float(self.w - 8), wx))
        wy = max(8.0, min(float(self.h - 8), wy))
        uid = UNIT_IDS[unit_name]
        if uid in AIR_UNIT_IDS:
            return wx, wy
        target_h: int | None = None
        if scen.terrain == "high-ground-ramp":
            if dx <= -1.5:
                target_h = site.high_height if scen.high_ground_side == "p1" else site.low_height
            elif dx >= 1.5:
                target_h = site.low_height if scen.high_ground_side == "p1" else site.high_height
        elif scen.terrain == "main-ramp-wall":
            if dx <= -1.0:
                target_h = site.high_height
            elif dx >= 3.0:
                target_h = site.low_height
        return self.snap_pathable(wx, wy, max_rad=6, target_height=target_h)


@dataclass
class WallControlEvidence:
    """Attribute wall operations and outward crossings to observed unit tags."""

    variant: str
    depot_phase: dict[int, str] = field(default_factory=dict)
    hold_requested: set[int] = field(default_factory=set)
    held: dict[int, tuple[float, float]] = field(default_factory=dict)
    release_requested: set[int] = field(default_factory=set)
    released: set[int] = field(default_factory=set)
    approached: set[int] = field(default_factory=set)
    door_approached: dict[int, set[int]] = field(default_factory=dict)
    door_entered: dict[int, set[int]] = field(default_factory=dict)
    exited: set[int] = field(default_factory=set)
    exited_after_release: set[int] = field(default_factory=set)
    breached: set[int] = field(default_factory=set)

    def accepted(self, command, own):
        ability = command.ability_id
        if ability not in (16, 18, 556, 558, 3794):
            return
        for tag in command.unit_tags:
            unit = own.get(tag)
            if unit is None or unit.alliance != 1:
                continue
            if self.variant == "protoss-door":
                if unit.unit_type == 73 and ability == 18:
                    self.hold_requested.add(tag)
                if (
                    unit.unit_type == 73
                    and ability in (16, 3794)
                    and tag in self.held
                    and not command.queue_command
                    and command.WhichOneof("target") == "target_world_space_pos"
                ):
                    self.release_requested.add(tag)
            elif ability == 558 and unit.unit_type == 47 and tag not in self.depot_phase:
                self.depot_phase[tag] = "raise-issued"
            elif (
                ability == 556 and unit.unit_type == 19
                and self.depot_phase.get(tag) == "raised"
            ):
                self.depot_phase[tag] = "lower-issued"

    def observe(self, allies, enemies, site):
        def projection(unit):
            return (unit.pos.x - site.cx) * site.ux + (unit.pos.y - site.cy) * site.uy

        for unit in allies:
            tag = unit.tag
            phase = self.depot_phase.get(tag)
            if unit.unit_type == 19 and phase == "raise-issued":
                self.depot_phase[tag] = "raised"
            elif unit.unit_type == 47 and phase == "lower-issued":
                self.depot_phase[tag] = "complete"
                self.released.add(tag)
            if unit.unit_type != 73:
                continue
            xy = (unit.pos.x, unit.pos.y)
            holding = any(order.ability_id == 18 for order in unit.orders)
            if holding and tag in self.hold_requested:
                self.held.setdefault(tag, xy)
            if (
                tag in self.release_requested and not holding
                and math.dist(xy, self.held[tag]) >= 1.5
            ):
                self.released.add(tag)

        self.breached.update(u.tag for u in enemies if projection(u) <= -2.5)
        for unit in allies:
            if (
                unit.is_flying or unit.is_hallucination or unit.health <= 0
                or unit.unit_type not in COMBAT_IDS
                or not _is_positioning_combat_uid(unit.unit_type)
            ):
                continue
            if self.variant == "protoss-door":
                self.observe_door_passage(unit, site)
                continue
            tag = unit.tag
            projected = projection(unit)
            if projected <= 0.0:
                self.approached.add(tag)
            elif projected >= 4.0 and tag in self.approached and tag not in self.exited:
                self.exited.add(tag)
                if self.released:
                    self.exited_after_release.add(tag)


    def observe_door_passage(self, unit, site):
        # The natural's center lies behind the staged column. It is not the
        # wall line. Anchor each crossing to the guard's observed hold point.
        tag = unit.tag
        for guard, (gx, gy) in self.held.items():
            outward_x, outward_y = gx - site.cx, gy - site.cy
            length = math.hypot(outward_x, outward_y)
            if length > 0:
                outward_x, outward_y = outward_x / length, outward_y / length
            else:
                outward_x, outward_y = site.ux, site.uy
            dx, dy = unit.pos.x - gx, unit.pos.y - gy
            forward = dx * outward_x + dy * outward_y
            inside = self.door_approached.setdefault(guard, set())
            entered = self.door_entered.setdefault(guard, set())
            if forward <= -0.35:
                inside.add(tag)
            if tag in inside and math.hypot(dx, dy) <= 0.85:
                entered.add(tag)
            if tag in entered and forward >= 1.5 and tag not in self.exited:
                self.exited.add(tag)
                if guard in self.released:
                    self.exited_after_release.add(tag)


def evaluate_non_combat_objective(
    scen: SkirmishSpec,
    dstate: dict[str, Any],
    fight_loops: int,
    p1_lost: float,
    p2_lost: float,
) -> tuple[bool, float, dict[str, Any], str]:
    """Compute quantitative 0..100 score, pass/fail, raw metrics, and summary string for non-combat drills."""
    obj = scen.non_combat_objective
    params = scen.non_combat_params or {}
    pass_min = float(params.get("pass_score_min", 70.0))
    nc = dstate.get("nc") or {}
    fight_sec = max(0.1, float(fight_loops) / 22.4)
    acc = dstate.get("ability_accepted") or {}
    rej = dstate.get("ability_rejected") or {}
    mw_cmds = int(acc.get("3666", 0))
    accepted_total = sum(int(v) for v in acc.values())
    rejected_total = sum(int(v) for v in rej.values())
    reject_rate = round(float(rejected_total) / max(1, accepted_total + rejected_total), 4)
    has_live_receipts = ("ability_accepted" in dstate and dstate.get("ability_accepted") is not None)
    default_req_active = obj in (
        "mining-priority",
        "probe-harass-disrupt",
        "worker-only-path",
        "repair-hold",
        "building-cleanup",
    )
    require_active = bool(params.get("require_active_orders", default_req_active and has_live_receipts))
    max_reject_rate = float(params.get("max_reject_rate", 0.15))
    active_ok = (not require_active) or (accepted_total > 0)
    hygiene_ok = active_ok and (reject_rate <= max_reject_rate)
    metrics: dict[str, Any] = {}
    hard_ok = True
    score = 0.0

    if obj == "support-survival":
        initial = nc.get("support_tags", set())
        alive = len(initial.intersection(nc.get("support_alive", set())))
        variant = str(params.get("variant", ""))
        if variant == "scout-evade" or "support_total_ticks" in nc:
            tot_t = max(1, int(nc.get("support_total_ticks", 0)))
            vis_pct = round(100.0 * float(nc.get("support_vision_ticks", 0)) / tot_t, 1)
            safe_pct = round(100.0 * float(nc.get("support_safe_ticks", 0)) / tot_t, 1)
            suicide_atk = int(nc.get("support_suicide_attacks", 0))
            surv_frac = alive / max(1, len(initial))
            score = (
                45.0 * surv_frac
                + 25.0 * min(1.0, vis_pct / float(params.get("target_vision_pct", 50.0)))
                + 20.0 * min(1.0, safe_pct / 75.0)
                + (10.0 if (accepted_total > 0 and suicide_atk == 0) else 0.0)
            )
            hard_ok = bool(
                initial
                and alive > 0
                and fight_loops >= scen.max_loops
                and nc.get("support_opponents")
                and suicide_atk == 0
                and (not bool(params.get("require_active_orders", True)) or accepted_total > 0)
            )
            metrics = {
                "initial": len(initial),
                "survived": alive,
                "elapsed_loops": fight_loops,
                "vision_uptime_pct": vis_pct,
                "safe_standoff_pct": safe_pct,
                "suicide_attacks": suicide_atk,
            }
            ctx = (
                f" | NC[scout-evade] {score:.1f}/100 ({alive}/{len(initial)}, "
                f"vis={vis_pct:.0f}%, safe={safe_pct:.0f}%, suic={suicide_atk}, acc={accepted_total})"
            )
        else:
            hard_ok = bool(initial and fight_loops >= scen.max_loops and nc.get("support_opponents"))
            score = 100.0 * alive / max(1, len(initial))
            metrics = {"initial": len(initial), "survived": alive, "elapsed_loops": fight_loops}
            ctx = f" | NC[support-survival] {alive}/{len(initial)} after {fight_loops} loops"
    elif obj == "mining-priority":
        mins_g = round(max(0.0, float(nc.get("cur_minerals", 0.0)) - float(nc.get("start_minerals", 0.0))), 1)
        target_m = float(params.get("target_minerals", 500.0))
        tot_pt = max(1, int(nc.get("total_patch_ticks", 0)))
        close_ratio = round(float(nc.get("close_patch_ticks", 0)) / tot_pt, 3)
        idle_sec = round(float(nc.get("idle_worker_loops", 0)) / 22.4, 2)
        bounces = int(nc.get("worker_bounces", 0))
        score = (
            50.0 * min(1.0, mins_g / max(1.0, target_m))
            + 25.0 * min(1.0, close_ratio / 0.55)
            + 15.0 * max(0.0, 1.0 - idle_sec / 8.0)
            + 10.0 * max(0.0, 1.0 - bounces / 12.0)
        )
        metrics = {
            "minerals_gathered": mins_g,
            "target_minerals": target_m,
            "close_patch_ratio": close_ratio,
            "idle_worker_sec": idle_sec,
            "worker_bounces": bounces,
        }
        ctx = f" | NC[mining-priority] {score:.1f}/100 (mined={mins_g:.0f}/{target_m:.0f}M, close={close_ratio:.2f}, idle={idle_sec:.1f}s, bnc={bounces})"

    elif obj == "probe-harass-disrupt":
        variant = str(params.get("variant", "mineral-harass"))
        survived = int(dstate.get("p1_alive_cnt", 0)) > 0
        if variant == "expand-block":
            delay_sec = round(float(nc.get("expand_block_loops", 0)) / 22.4, 1)
            target_delay = float(params.get("target_delay_sec", 25.0))
            scv_dmg = round(float(nc.get("p2_dmg_dealt", 0.0)), 1)
            score = (
                50.0 * min(1.0, delay_sec / max(1.0, target_delay))
                + (30.0 if survived else 0.0)
                + 20.0 * min(1.0, scv_dmg / 30.0)
            )
            metrics = {
                "build_delayed_sec": delay_sec,
                "harasser_survived": survived,
                "enemy_scv_dmg": scv_dmg,
                "mineral_walk_cmds": mw_cmds,
            }
            ctx = f" | NC[expand-block] {score:.1f}/100 (delay={delay_sec:.1f}s, surv={survived}, dmg={scv_dmg:.0f})"
        else:
            p2_mined = round(max(0.0, float(dstate.get("p2_econ_cur_minerals", 0.0)) - float(dstate.get("p2_econ_start_minerals", 0.0))), 1)
            en_w = max(1, int(dstate.get("p2_w_start_cnt", 12)))
            expected_p2 = 0.95 * fight_sec * min(en_w, 16)
            denied = round(max(0.0, expected_p2 - p2_mined), 1)
            pulled_sec = round(float(nc.get("p2_workers_pulled_loops", 0)) / 22.4, 1)
            score = (
                40.0 * min(1.0, denied / float(params.get("target_denied", 100.0)))
                + 25.0 * min(1.0, pulled_sec / float(params.get("target_pulled_sec", 20.0)))
                + (20.0 if survived else 0.0)
                + (15.0 if (mw_cmds >= 1 or survived) else 0.0)
            )
            metrics = {
                "enemy_minerals_denied": denied,
                "enemy_minerals_gathered": p2_mined,
                "enemy_workers_pulled_sec": pulled_sec,
                "harasser_survived": survived,
                "mineral_walk_cmds": mw_cmds,
            }
            ctx = f" | NC[probe-harass] {score:.1f}/100 (denied={denied:.0f}M, pulled={pulled_sec:.1f}s, surv={survived}, mw={mw_cmds})"

    elif obj == "worker-stack-drill":
        start_w = max(1, int(nc.get("start_workers", dstate.get("p1_start_cnt", 1))))
        alive_w = int(nc.get("alive_workers", dstate.get("p1_alive_cnt", 0)))
        min_rad = round(float(nc.get("min_stack_std_rad", 9.9)), 2)
        target_kill = float(params.get("target_kill_val", 200.0))
        cohesion_pts = 0.5 * min(1.0, mw_cmds / 4.0) + 0.5 * max(0.0, 1.0 - max(0.0, min_rad - 0.8) / 2.5)
        score = (
            40.0 * min(1.0, alive_w / start_w)
            + 30.0 * cohesion_pts
            + 30.0 * min(1.0, float(p2_lost) / max(1.0, target_kill))
        )
        metrics = {
            "workers_survived": alive_w,
            "start_workers": start_w,
            "mineral_walk_cmds": mw_cmds,
            "min_stack_std_rad": min_rad,
            "enemy_killed_val": round(float(p2_lost), 1),
        }
        ctx = f" | NC[worker-stack] {score:.1f}/100 (surv={alive_w}/{start_w}, rad={min_rad:.2f}t, mw={mw_cmds}, kill={p2_lost:.0f})"

    elif obj == "mineral-wall-clear":
        cleared = int(nc.get("wall_cleared_cnt", 0))
        target_p = max(1, int(params.get("target_patches", max(1, int(nc.get("wall_start_cnt", 1))))))
        clear_loop = nc.get("clear_loop")
        clear_sec = round(float(clear_loop) / 22.4, 1) if clear_loop is not None else round(fight_sec, 1)
        max_clear_s = float(params.get("max_clear_sec", 20.0))
        crossed = len(nc.get("allies_crossed_tags") or set())
        target_c = max(1, int(params.get("target_cross", 4)))
        score = (
            40.0 * min(1.0, cleared / target_p)
            + (30.0 * max(0.0, 1.0 - clear_sec / max(1.0, max_clear_s)) if cleared >= target_p else 0.0)
            + 30.0 * min(1.0, crossed / target_c)
        )
        metrics = {
            "wall_patches_cleared": cleared,
            "wall_patches_start": int(nc.get("wall_start_cnt", 0)),
            "clear_time_sec": clear_sec if clear_loop is not None else None,
            "allies_crossed_gap": crossed,
        }
        ctx = f" | NC[mineral-wall] {score:.1f}/100 (cleared={cleared}/{target_p}, t={clear_sec:.1f}s, crossed={crossed}/{target_c})"

    elif obj == "destructible-rocks":
        variant = str(params.get("variant", "breach"))
        if variant == "collapsible-seal":
            sealed = nc.get("choke_sealed_loop") is not None
            breached = bool(nc.get("enemy_breached_before_seal", False))
            seal_sec = round(float(nc["choke_sealed_loop"]) / 22.4, 1) if sealed else round(fight_sec, 1)
            start_a = max(1, int(dstate.get("p1_start_cnt", 1)))
            alive_a = int(dstate.get("p1_alive_cnt", 0))
            score = (
                (50.0 if (sealed and not breached) else (20.0 if sealed else 0.0))
                + 30.0 * min(1.0, alive_a / start_a)
                + (20.0 * max(0.0, 1.0 - seal_sec / float(params.get("max_seal_sec", 14.0))) if sealed else 0.0)
            )
            hard_ok = sealed and not breached
            metrics = {
                "choke_sealed": sealed,
                "enemy_breached_before_seal": breached,
                "seal_time_sec": seal_sec if sealed else None,
                "allies_survived": alive_a,
            }
            ctx = f" | NC[rock-seal] {score:.1f}/100 (sealed={sealed}, breach={breached}, t={seal_sec:.1f}s, surv={alive_a}/{start_a})"
        else:
            destroyed = int(nc.get("rocks_destroyed_cnt", 0))
            target_r = max(1, int(params.get("target_rocks", 1)))
            clear_loop = nc.get("clear_loop")
            clear_sec = round(float(clear_loop) / 22.4, 1) if clear_loop is not None else round(fight_sec, 1)
            max_clear_s = float(params.get("max_clear_sec", 22.0))
            crossed = len(nc.get("allies_crossed_tags") or set())
            target_c = max(1, int(params.get("target_cross", 6)))
            score = (
                45.0 * min(1.0, destroyed / target_r)
                + (30.0 * max(0.0, 1.0 - clear_sec / max(1.0, max_clear_s)) if destroyed >= target_r else 0.0)
                + 25.0 * min(1.0, crossed / target_c)
            )
            metrics = {
                "rocks_destroyed": destroyed,
                "rocks_start": int(nc.get("rock_start_cnt", 0)),
                "clear_time_sec": clear_sec if clear_loop is not None else None,
                "allies_crossed_lane": crossed,
            }
            ctx = f" | NC[rock-breach] {score:.1f}/100 (rocks={destroyed}/{target_r}, t={clear_sec:.1f}s, crossed={crossed}/{target_c})"

    elif obj == "deployable-wall-control":
        variant = str(params.get("variant", "depot-wall"))
        wall = nc.get("wall_control") or WallControlEvidence(variant)
        breached = len(wall.breached)
        exited = len(wall.exited)
        post_release = len(wall.exited_after_release)
        target_exit = max(1, int(params.get("target_exit", 4)))
        raise_c = int(acc.get("558", 0))
        lower_c = int(acc.get("556", 0))
        hold_c = int(acc.get("18", 0))
        breach_pts = 40.0 if breached == 0 else max(0.0, 40.0 - 15.0 * breached)
        exit_pts = 35.0 * min(1.0, post_release / target_exit)
        if variant == "protoss-door":
            toggle_pts = (12.0 if wall.held else 0.0) + (13.0 if wall.released else 0.0)
        else:
            raised = any(phase != "raise-issued" for phase in wall.depot_phase.values())
            toggle_pts = (10.0 if raised else 0.0) + (15.0 if wall.released else 0.0)
        score = breach_pts + exit_pts + toggle_pts
        hard_ok = breached == 0 and bool(wall.released) and post_release >= target_exit
        metrics = {
            "enemies_breached": breached,
            "allies_exited": exited,
            "target_exit": target_exit,
            "allies_exited_after_release": post_release,
            "depot_raise_cmds": raise_c,
            "depot_lower_cmds": lower_c,
            "hold_pos_cmds": hold_c,
            "depot_cycles_observed": len(wall.released) if variant != "protoss-door" else 0,
            "zealot_holds_observed": len(wall.held),
            "zealot_releases_observed": len(wall.released) if variant == "protoss-door" else 0,
        }
        ctx = (
            f" | NC[wall-ctrl] {score:.1f}/100 (breach={breached}, exited={exited}, "
            f"target={target_exit}, after_release={post_release}, released={len(wall.released)}, "
            f"558={raise_c}/556={lower_c}/18={hold_c})"
        )

    elif obj == "worker-only-path":
        reach_loop = nc.get("worker_reached_goal_loop")
        reached = reach_loop is not None
        transit_sec = round(float(reach_loop) / 22.4, 1) if reached else round(fight_sec, 1)
        shortcut = bool(nc.get("worker_crossed_seam", False)) and (mw_cmds >= 1 or transit_sec <= float(params.get("shortcut_max_sec", 12.0)))
        score = (
            (40.0 if reached else 0.0)
            + (35.0 if shortcut else (15.0 if mw_cmds >= 1 else 0.0))
            + (25.0 * max(0.0, 1.0 - max(0.0, transit_sec - 5.0) / 15.0) if reached else 0.0)
        )
        metrics = {
            "worker_reached_goal": reached,
            "path_shortcut_used": shortcut,
            "transit_time_sec": transit_sec if reached else None,
            "mineral_walk_cmds": mw_cmds,
        }
        ctx = f" | NC[worker-path] {score:.1f}/100 (reached={reached}, shortcut={shortcut}, t={transit_sec:.1f}s, mw={mw_cmds})"

    elif obj == "stasis-and-utility":
        variant = str(params.get("variant", "stasis-place"))
        if variant == "stasis-defuse":
            start_traps = max(1, int(nc.get("start_p2_traps", 2)))
            cleared_traps = int(nc.get("traps_cleared", 0))
            allies_frozen = len(nc.get("allies_frozen_tags") or set())
            reached = len(nc.get("allies_crossed_tags") or set())
            target_g = max(1, int(params.get("target_goal", 6)))
            score = (
                45.0 * min(1.0, cleared_traps / start_traps)
                + 35.0 * (1.0 if allies_frozen <= 1 else max(0.0, 1.0 - 0.25 * (allies_frozen - 1)))
                + 20.0 * min(1.0, reached / target_g)
            )
            metrics = {
                "traps_cleared": cleared_traps,
                "start_traps": start_traps,
                "allies_frozen": allies_frozen,
                "allies_reached_goal": reached,
            }
            ctx = f" | NC[stasis-defuse] {score:.1f}/100 (cleared={cleared_traps}/{start_traps}, frozen={allies_frozen}, goal={reached}/{target_g})"
        elif variant == "creep-vision":
            tumors = int(acc.get("1694", 0)) + int(acc.get("1733", 0)) + int(acc.get("3691", 0))
            creep_gain = max(0, int(nc.get("max_creep_tiles", 0)) - int(nc.get("start_creep_tiles", 0)))
            injects = int(acc.get("251", 0))
            vis_tot = max(1, int(nc.get("pillar_total_ticks", 0)))
            vis_pct = round(100.0 * float(nc.get("pillar_vision_ticks", 0)) / vis_tot, 1)
            score = (
                40.0 * (0.5 * min(1.0, tumors / 2.0) + 0.5 * min(1.0, creep_gain / 40.0))
                + 30.0 * min(1.0, injects / 1.0)
                + 30.0 * min(1.0, vis_pct / 70.0)
            )
            metrics = {
                "tumors_planted": tumors,
                "creep_tiles_gained": creep_gain,
                "injects_cast": injects,
                "vision_uptime_pct": vis_pct,
            }
            ctx = f" | NC[creep-vision] {score:.1f}/100 (tumors={tumors}, creep=+{creep_gain}, inj={injects}, vis={vis_pct:.0f}%)"
        else:
            wards = int(acc.get("2505", 0))
            rej_41 = int(rej.get("2505", 0))
            frozen = len(nc.get("enemies_frozen_tags") or set())
            score = (
                35.0 * min(1.0, wards / 1.0)
                + 25.0 * max(0.0, 1.0 - 0.25 * rej_41)
                + 40.0 * min(1.0, frozen / float(params.get("target_frozen", 4.0)))
            )
            metrics = {
                "wards_placed": wards,
                "rejects_2505": rej_41,
                "enemies_frozen": frozen,
            }
            ctx = f" | NC[stasis-place] {score:.1f}/100 (wards={wards}, rej={rej_41}, frozen={frozen})"

    elif obj == "repair-hold":
        s_start = max(1, len(nc.get("repair_struct_tags") or set()))
        s_alive = int(nc.get("repair_struct_alive", 0))
        s_hp0 = max(1.0, float(nc.get("repair_struct_start_hp", 1.0)))
        s_hp1 = max(0.0, float(nc.get("repair_struct_end_hp", 0.0)))
        scv_start = max(1, int(nc.get("repair_scv_start", 1)))
        scv_alive = int(nc.get("repair_scv_alive", 0))
        rep_cmds = int(acc.get("316", 0)) + int(acc.get("3685", 0))
        rep_ticks = int(nc.get("repair_active_ticks", 0))
        rep_dmg_ticks = max(1, int(nc.get("repair_damaged_ticks", 0)))
        rep_uptime = round(float(rep_ticks) / rep_dmg_ticks, 3) if int(nc.get("repair_damaged_ticks", 0)) > 0 else (1.0 if rep_cmds > 0 else 0.0)
        target_clr = max(1.0, float(params.get("target_clear_val", 500.0)))
        struct_pts = 40.0 * (0.5 * min(1.0, s_alive / s_start) + 0.5 * min(1.0, s_hp1 / s_hp0))
        repair_pts = 30.0 * (0.5 * min(1.0, rep_cmds / 2.0) + 0.5 * min(1.0, rep_uptime / 0.35))
        scv_pts = 20.0 * min(1.0, scv_alive / scv_start)
        clear_pts = 10.0 * min(1.0, float(p2_lost) / target_clr)
        score = struct_pts + repair_pts + scv_pts + clear_pts
        hard_ok = bool(s_alive >= 1 and (rep_cmds >= 1 or rep_ticks >= 4))
        metrics = {
            "structures_alive": s_alive,
            "structures_start": s_start,
            "structure_hp_frac": round(s_hp1 / s_hp0, 3),
            "scvs_alive": scv_alive,
            "scvs_start": scv_start,
            "repair_cmds": rep_cmds,
            "repair_active_ticks": rep_ticks,
            "repair_uptime": rep_uptime,
            "enemy_killed_val": round(float(p2_lost), 1),
        }
        ctx = (
            f" | NC[repair-hold] {score:.1f}/100 (struct={s_alive}/{s_start} {100.0*s_hp1/s_hp0:.0f}%hp, "
            f"scv={scv_alive}/{scv_start}, rep_cmd={rep_cmds}, rep_t={rep_ticks}, kill={p2_lost:.0f})"
        )

    elif obj == "building-cleanup":
        f_start = max(1, len(nc.get("float_start_tags") or set()))
        f_dest = int(nc.get("float_destroyed_cnt", 0))
        clr_loop = nc.get("float_clear_loop")
        clr_sec = round(float(clr_loop) / 22.4, 1) if clr_loop is not None else round(fight_sec, 1)
        max_clr_s = float(params.get("max_clear_sec", 35.0))
        tot_t = max(1, int(nc.get("cleanup_total_ticks", 0)))
        stall_ratio = round(float(nc.get("ground_stall_ticks", 0)) / tot_t, 3)
        score = (
            45.0 * min(1.0, f_dest / f_start)
            + (30.0 * max(0.0, 1.0 - clr_sec / max(1.0, max_clr_s)) if f_dest >= f_start else 0.0)
            + 25.0 * max(0.0, 1.0 - stall_ratio)
        )
        hard_ok = bool(f_dest >= f_start)
        metrics = {
            "floating_destroyed": f_dest,
            "floating_start": f_start,
            "clear_time_sec": clr_sec if clr_loop is not None else None,
            "ground_stall_ratio": stall_ratio,
        }
        ctx = f" | NC[building-cleanup] {score:.1f}/100 (cleared={f_dest}/{f_start}, t={clr_sec:.1f}s, stall={stall_ratio:.2f})"

    if require_active or has_live_receipts:
        hard_ok = bool(hard_ok and hygiene_ok)
    score = round(max(0.0, min(100.0, score)), 1)
    passed = bool(score >= pass_min and hard_ok)
    metrics["pass_score_min"] = pass_min
    metrics["pro_hygiene"] = {
        "accepted_orders": accepted_total,
        "rejected_orders": rejected_total,
        "reject_rate": reject_rate,
        "require_active_orders": require_active,
        "active_ok": active_ok,
        "hygiene_ok": hygiene_ok,
    }
    return passed, score, metrics, ctx


# -----------------------------------------------------------------------------
# In-Container SC2_x64 Engine & RequestDebug Skirmish Runner
# -----------------------------------------------------------------------------
async def run_in_container(args: argparse.Namespace) -> int:
    import aiohttp
    from aiohttp import web
    from s2clientprotocol import common_pb2, debug_pb2, query_pb2, raw_pb2, sc2api_pb2

    if args.opening_trial:
        sys.path.insert(0, "/mothman-repo/tools")
        from opening_trial import OpeningTrial
    SC2_BASE = Path("/root/StarCraftII")
    SC2_BIN = SC2_BASE / "Versions" / "Base75689" / "SC2_x64"
    SC2_CWD = SC2_BASE / "Support64"
    SC2_PORT = 5001
    SC2_PORT_2 = 5002
    PROXY_PORT_1 = 8081
    PROXY_PORT_2 = 8082

    RACE_ENUM = {
        "Protoss": common_pb2.Protoss,
        "Terran": common_pb2.Terran,
        "Zerg": common_pb2.Zerg,
    }

    t_start = time.monotonic()
    sc2_tmp = tempfile.mkdtemp(prefix="sc2_tactics_")
    sc2_proc = subprocess.Popen(
        [str(SC2_BIN), "-listen", "127.0.0.1", "-port", str(SC2_PORT),
         "-dataDir", str(SC2_BASE), "-displayMode", "0", "-tempDir", sc2_tmp],
        cwd=str(SC2_CWD if SC2_CWD.is_dir() else SC2_BASE),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

    async def rpc(ws: aiohttp.ClientWebSocketResponse, req: sc2api_pb2.Request, timeout: float = 30.0) -> sc2api_pb2.Response:
        await ws.send_bytes(req.SerializeToString())
        msg = await asyncio.wait_for(ws.receive(), timeout=timeout)
        if msg.type != aiohttp.WSMsgType.BINARY:
            raise RuntimeError(f"Unexpected WS msg type={msg.type}")
        resp = sc2api_pb2.Response()
        resp.ParseFromString(msg.data)
        return resp

    async def wait_sc2_port(session: aiohttp.ClientSession, port: int) -> aiohttp.ClientWebSocketResponse:
        url = f"ws://127.0.0.1:{port}/sc2api"
        deadline = time.monotonic() + 30.0
        last_err = None
        while time.monotonic() < deadline:
            try:
                ws = await session.ws_connect(url, max_msg_size=128 * 1024 * 1024)
                await rpc(ws, sc2api_pb2.Request(ping=sc2api_pb2.RequestPing()), timeout=5.0)
                return ws
            except Exception as exc:
                last_err = exc
                await asyncio.sleep(0.2)
        raise RuntimeError(f"SC2_x64 on :{port} failed to start: {last_err}")

    all_specs = load_scenarios(getattr(args, "scenarios", ""), Path("/mothman-repo"))
    shard_index = int(getattr(args, "shard_index", 0) or 0)
    shard_count = int(getattr(args, "shard_count", 1) or 1)
    if getattr(args, "rev_id", "") or getattr(args, "commit_id", ""):
        in_container_rev_meta = {
            "rev_id": str(getattr(args, "rev_id", "") or getattr(args, "commit_id", "")),
            "commit_id": str(getattr(args, "commit_id", "") or getattr(args, "rev_id", "")),
            "rev_label": str(getattr(args, "rev_label", "") or ""),
        }
    else:
        in_container_rev_meta = read_repo_revision_meta(Path("/mothman-repo"))
    if getattr(args, "scenario_ids", ""):
        by_id = {s.id: s for s in all_specs}
        want_ids = [sid.strip() for sid in args.scenario_ids.split(",") if sid.strip()]
        scenarios = [by_id[sid] for sid in want_ids if sid in by_id]
        if not scenarios:
            raise ValueError(f"No scenarios matched --scenario-ids={args.scenario_ids!r}")
    else:
        eff_suite_in = resolve_effective_suite(
            getattr(args, "suite", ""),
            getattr(args, "scenario", ""),
            getattr(args, "category", ""),
            getattr(args, "scenario_ids", ""),
        )
        scenarios = filter_scenarios(
            all_specs,
            args.race,
            getattr(args, "scenario", ""),
            getattr(args, "enemy_race", ""),
            getattr(args, "terrain", ""),
            getattr(args, "source", ""),
            getattr(args, "tier", "all"),
            getattr(args, "category", ""),
            eff_suite_in,
        )
        scenarios = shard_scenarios(scenarios, shard_index, shard_count)
        if not scenarios:
            empty_rep: dict[str, Any] = {
                "mode": args.mode,
                "opponent_mode": getattr(args, "opponent", "dummy"),
                "engine": "SC2_x64_Base75689",
                "map": args.map,
                "rev_id": in_container_rev_meta["rev_id"],
                "commit_id": in_container_rev_meta["commit_id"],
                "rev_label": in_container_rev_meta["rev_label"],
                "summary": {"total": 0, "mothman_wins": 0, "agg_trade_ratio": 1.0},
                "scenarios": [],
            }
            print(json.dumps(empty_rep, indent=2))
            return 0

    opp_mode = getattr(args, "opponent", "dummy")
    fixed_release = fixed_two_base_release(args, scenarios)
    if any(s.fights for s in scenarios) and (args.mode != "duel" or len(scenarios) != 1):
        raise ValueError("simultaneous combat needs a dedicated duel lobby")

    try:
        async with aiohttp.ClientSession() as session:
            t_boot0 = time.monotonic()
            sc2_ws = await wait_sc2_port(session, SC2_PORT)
            boot_ms = round((time.monotonic() - t_boot0) * 1000.0, 1)

            if args.mode == "duel":
                sc2_tmp2 = tempfile.mkdtemp(prefix="sc2_tactics_p2_")
                sc2_proc2 = subprocess.Popen(
                    [str(SC2_BIN), "-listen", "127.0.0.1", "-port", str(SC2_PORT_2),
                     "-dataDir", str(SC2_BASE), "-displayMode", "0", "-tempDir", sc2_tmp2],
                    cwd=str(SC2_CWD if SC2_CWD.is_dir() else SC2_BASE),
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                try:
                    sc2_ws2 = await wait_sc2_port(session, SC2_PORT_2)
                    cg2 = sc2api_pb2.RequestCreateGame(
                        local_map=sc2api_pb2.LocalMap(map_path=args.map),
                        realtime=False,
                        disable_fog=False,
                    )
                    if args.duel_seed is not None:
                        cg2.random_seed = args.duel_seed
                    pa = cg2.player_setup.add()
                    pa.type = sc2api_pb2.Participant
                    pb = cg2.player_setup.add()
                    pb.type = sc2api_pb2.Participant
                    cg2_resp = await rpc(sc2_ws, sc2api_pb2.Request(create_game=cg2))
                    if cg2_resp.HasField("create_game") and cg2_resp.create_game.HasField("error"):
                        raise RuntimeError(f"2P CreateGame failed: {cg2_resp.create_game.error_details}")

                    our_race = scenarios[0].our_race
                    enemy_race = scenarios[0].enemy_race
                    bname1, bpath1 = BOT_MAP.get(our_race, BOT_MAP["Protoss"])
                    bname2, bpath2 = BOT_MAP.get(enemy_race, BOT_MAP["Terran"])
                    p2_label = bname2 if opp_mode == "self" else "MicroDummy"

                    def _prepare_bot_dir(bot_name: str, bot_race: str, bot_path: str) -> Path:
                        bdir = Path(tempfile.mkdtemp(prefix=f"mothman_duel_{bot_name}_"))
                        (bdir / "data").mkdir(exist_ok=True)
                        (bdir / "config.json").write_text(
                            json.dumps({"BotName": bot_name, "BotRace": bot_race, "BotPath": bot_path}, indent=2),
                            encoding="utf-8",
                        )
                        (bdir / "data" / "mirror_mind_opponents.json").write_text(
                            json.dumps({"bot_name": bot_name, "opponents": {}}, indent=2), encoding="utf-8"
                        )
                        return bdir

                    challenger = os.environ.get("DRILL_CHALLENGER")
                    if challenger:
                        bname1 = json.loads(challenger)[0]
                        bot_dir1 = Path(tempfile.mkdtemp(prefix="challenger_"))
                    else:
                        bot_dir1 = _prepare_bot_dir(bname1, our_race, bpath1)
                    bot_dir2 = _prepare_bot_dir(bname2, enemy_race, bpath2) if opp_mode == "self" else None
                    rival = os.environ.get("DRILL_CHALLENGER2")
                    if rival:
                        if opp_mode != "self":
                            raise ValueError("Cannot substitute a scripted opponent for a live rival")
                        p2_label = bname2 = json.loads(rival)[0]
                        bot_dir2 = Path(tempfile.mkdtemp(prefix="rival_"))

                    lobby_p1, lobby_p2 = duel_lobby_names(
                        bname1, bname2 if rival else f"{bname2}-P2" if opp_mode == "self" else "MicroDummy",
                    )
                    playable1 = bot_dir1 / "squad-playable"
                    playable2 = bot_dir2 / "squad-playable" if bot_dir2 else None

                    dstate: dict[str, Any] = {
                        "analyzer": None,
                        "arena_cx": 88.0,
                        "arena_cy": 88.0,
                        "orig_th_tags": set(),
                        "p1_orig_th_tag": None,
                        "p2_orig_th_tag": None,
                        "p1_orig_th_pos": None,
                        "p2_orig_th_pos": None,
                        "p1_main_mineral_site": None,
                        "p1_main_mineral_tags": [],
                        "p1_main_mineral_positions": [],
                        "p2_main_mineral_site": None,
                        "p2_main_mineral_tags": [],
                        "p2_main_mineral_positions": [],
                        "warmup_spawned_p1_workers": False,
                        "warmup_spawned_p2_workers": False,
                        "warmup_spawned_creep_tumors": False,
                        "warmup_p1_mine_issued": False,
                        "warmup_p2_mine_issued": False,
                        "carrier_fill_cheats_on": False,
                        "carrier_fill_issued_p1": False,
                        "carrier_fill_issued_p2": False,
                        "nuke_silo_tags": set(),
                        "nuke_arm_cheats_on": False,
                        "nuke_arm_p1_issued": False,
                        "nuke_arm_p2_issued": False,
                        "nuke_arm_p1_ready": True,
                        "nuke_arm_p2_ready": True,
                        "nuke_arm_p1_issue_loop": -100,
                        "nuke_arm_p2_issue_loop": -100,
                        "p2_disruptor_cd": {},
                        "p2_disruptor_next_global": 0,
                        "p1_bc_start_cnt": 0,
                        "p1_bc_alive_cnt": 0,
                        "orig_th_positions": [],
                        "mineral_refined": False,
                        "show_map_active": False,
                        "scen_idx": 0,
                        # wait_init -> clearing -> upgrade_* -> preload_* -> spawning -> fighting -> done
                        "phase": "wait_init",
                        "phase_start_loop": 0,
                        "p2_clear_ok": False,
                        "p1_preload_ready": True,
                        "p2_preload_ready": True,
                        "p1_preload_last_loop": -100,
                        "p2_preload_last_loop": -100,
                        "p2_runby_mine_issued": False,
                        "p2_econ_start_minerals": 0.0,
                        "p2_econ_cur_minerals": 0.0,
                        "p2_pf_start_cnt": 0,
                        "p2_pf_alive_cnt": 0,
                        "p2_det_start_cnt": 0,
                        "p2_det_alive_cnt": 0,
                        "p2_w_start_cnt": 0,
                        "p2_w_alive_cnt": 0,
                        "cheats_enabled_p1": False,
                        "cheats_enabled_p2": False,
                        "pre_setup_free_on": False,
                        "p1_starter_bldg_tags": set(),
                        "pre_setup_placed": [],
                        "pre_setup_instant_positions": {},
                        "pre_setup_inprog": [],
                        "pre_setup_temp_worker_tags": set(),
                        "pre_setup_claimed_geysers": set(),
                        "pre_setup_info": [],
                        "pre_setup_max_loops": 0,
                        "pre_bank_mine_issued": False,
                        "p1_fight_start_minerals": 0,
                        "p2_repair_bank_granted": False,
                        "p2_own_units": None,
                        "p2_own_units_loop": -1,
                        "p1_done_upgrades": set(),
                        "p2_done_upgrades": set(),
                        "p1_accepted_upgrades": set(),
                        "p2_accepted_upgrades": set(),
                        "upg_wave_attempts": 0,
                        "p1_pending_upgrades": [],  # list[(upg_name, bldg_uid, research_ab, x, y)]
                        "p2_pending_upgrades": [],
                        "p1_pending_addons": [],    # list[(parent_uid, addon_ab, addon_uid, x, y)]
                        "p2_pending_addons": [],
                        "p1_addons_issued": False,
                        "p2_addons_issued": False,
                        "p1_addons_ready": False,
                        "p2_addons_ready": False,
                        "p1_upg_issued": False,
                        "p2_upg_issued": False,
                        "p1_upg_busy": False,
                        "p2_upg_busy": False,
                        "research_catalog": {},
                        "shroud_id": 4111,
                        "ability_catalog_loaded": False,
                        "p1_upgrade_ids_obs": [],
                        "p2_upgrade_ids_obs": [],
                        "p2_pre_cloak_pending": False,
                        "econ_start_minerals": 0.0,
                        "econ_cur_minerals": 0.0,
                        "econ_start_workers": 0,
                        "econ_idle_since": {},
                        "max_idle_cargo_loops": 0,
                        "econ_seen_worker_tags": set(),
                        "econ_cur_worker_tags": set(),
                        "econ_worker_mining_ticks": 0,
                        "econ_worker_total_ticks": 0,
                        "nc": {},
                        "round_t0": time.monotonic(),
                        "attack_cmds": 0,
                        "move_cmds": 0,
                        "spell_cmds": 0,
                        "ability_counts": {},
                        "ability_accepted": {},
                        "ability_rejected": {},
                        "ability_reject_codes": {},
                        "order_evidence": OrderEvidence(),
                        "p2_attack_cmds": 0,
                        "p2_move_cmds": 0,
                        "p2_spell_cmds": 0,
                        "p2_ability_counts": {},
                        "p1_start_cnt": 0,
                        "p2_start_cnt": 0,
                        "p1_start_types": {},
                        "p2_start_types": {},
                        "last_forces": ([], []),
                        "start_hp": {},
                        "p1_start_val": 0.0,
                        "p2_start_val": 0.0,
                        "p1_alive_cnt": 0,
                        "p2_alive_cnt": 0,
                        "p1_combat_alive_cnt": 0,
                        "p2_combat_alive_cnt": 0,
                        "p1_rem_val": 0.0,
                        "p2_rem_val": 0.0,
                        "last_combat_event_loop": 0,
                        "prev_unit_hp_map": {},
                        "pos_samples": [],
                        "p1_stasis": {},
                        "p2_stasis": {},
                        "step_ms_samples": [],
                        "last_obs_sent_ts": None,
                        "results": [],
                        "errors": [],
                        "sc2_ended_reason": None,
                        "sc2_ended_ko_side": 0,
                        "p1_joined": asyncio.Event(),
                        "done": asyncio.Event(),
                    }

                    def make_mp_join(race_enum: int, pname: str) -> sc2api_pb2.Request:
                        jg = sc2api_pb2.RequestJoinGame(
                            race=race_enum,
                            player_name=pname,
                            options=sc2api_pb2.InterfaceOptions(
                                raw=True,
                                score=True,
                                show_cloaked=True,
                                show_burrowed_shadows=True,
                            ),
                            shared_port=9200,
                        )
                        jg.server_ports.game_port = 9201
                        jg.server_ports.base_port = 9202
                        cp = jg.client_ports.add()
                        cp.game_port = 9203
                        cp.base_port = 9204
                        return sc2api_pb2.Request(join_game=jg)

                    def _site_for_scen(scen: SkirmishSpec) -> ArenaSite:
                        if scen.breach_anchor:
                            return ArenaSite("open", *scen.breach_anchor)
                        if scen.use_p2_main_base and dstate["p2_main_mineral_site"] is not None:
                            return dstate["p2_main_mineral_site"]
                        if scen.use_main_base and dstate["p1_main_mineral_site"] is not None:
                            return dstate["p1_main_mineral_site"]
                        an: MapTerrainAnalyzer | None = dstate["analyzer"]
                        if an is None:
                            return ArenaSite(terrain="open", cx=88.0, cy=88.0)
                        if scen.terrain == "natural-expand" and scen.non_combat_params.get("p2_natural") and "natural-expand-p2" in an.sites:
                            return an.sites["natural-expand-p2"]
                        return an.scenario_site(scen)

                    async def _issue_preload_cmds(
                        ws: aiohttp.ClientWebSocketResponse,
                        obs: Any,
                        lt_specs: list[dict[str, Any]],
                    ) -> bool:
                        """Issue SC2 Load + Smart commands to pack pre-loaded transports; returns True when loaded."""
                        if not lt_specs:
                            return True
                        t_uids = {UNIT_IDS[lt["transport"]] for lt in lt_specs}
                        c_uids = {UNIT_IDS[cu] for lt in lt_specs for cu, _ in lt["cargo"]}
                        transports = [
                            u for u in obs.raw_data.units
                            if u.alliance == 1 and u.unit_type in t_uids and u.tag not in dstate["orig_th_tags"]
                        ]
                        cargo_loose = [
                            u for u in obs.raw_data.units
                            if u.alliance == 1 and u.unit_type in c_uids and u.tag not in dstate["orig_th_tags"]
                        ]
                        if not transports:
                            return False
                        if not cargo_loose:
                            return True
                        acts_l: list[Any] = []
                        for cu in cargo_loose:
                            tr = min(
                                transports,
                                key=lambda t: (
                                    getattr(t, "cargo_space_taken", 0),
                                    math.hypot(t.pos.x - cu.pos.x, t.pos.y - cu.pos.y),
                                ),
                            )
                            load_ab = TRANSPORT_LOAD_ABILITIES.get(int(tr.unit_type), 3668)
                            acts_l.append(sc2api_pb2.Action(
                                action_raw=raw_pb2.ActionRaw(
                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                        ability_id=load_ab,
                                        target_unit_tag=cu.tag,
                                        unit_tags=[tr.tag],
                                    )
                                )
                            ))
                            acts_l.append(sc2api_pb2.Action(
                                action_raw=raw_pb2.ActionRaw(
                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                        ability_id=1,
                                        target_unit_tag=tr.tag,
                                        unit_tags=[cu.tag],
                                    )
                                )
                            ))
                        if acts_l:
                            await rpc(ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_l)))
                        return False

                    async def _issue_owner_upgrades(
                        ws: aiohttp.ClientWebSocketResponse,
                        obs: Any,
                        pending: list[tuple[str, int, int, float, float]],
                    ) -> tuple[bool, set[str]]:
                        if not pending:
                            return True, set()
                        acts: list[Any] = []
                        act_unames: list[str] = []
                        used_tags: set[int] = set()
                        for uname, bldg_uid, ab_id, bx, by in pending:
                            cands = [
                                u for u in obs.raw_data.units
                                if u.alliance == 1 and u.unit_type == bldg_uid
                                and u.tag not in used_tags and u.build_progress >= 0.99
                            ]
                            if not cands:
                                continue
                            bldg = min(cands, key=lambda u: math.hypot(u.pos.x - bx, u.pos.y - by))
                            used_tags.add(bldg.tag)
                            act_unames.append(uname)
                            acts.append(sc2api_pb2.Action(
                                action_raw=raw_pb2.ActionRaw(
                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                        ability_id=ab_id,
                                        unit_tags=[bldg.tag],
                                    )
                                )
                            ))
                        if acts:
                            aresp = await rpc(ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts)))
                            accepted = {
                                act_unames[i]
                                for i, r in enumerate(aresp.action.result)
                                if i < len(act_unames) and r == 1
                            }
                            bad = [r for r in aresp.action.result if r != 1]
                            if bad:
                                dstate["errors"].append(f"upgrade_action_results={bad} pending={[(u, b, a) for u, b, a, _, _ in pending]}")
                            return (len(accepted) >= len(pending)), accepted
                        return False, set()

                    async def _issue_pre_cloak(ws: aiohttp.ClientWebSocketResponse, obs: Any) -> None:
                        acts: list[Any] = []
                        banshees = [u.tag for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == 55 and u.cloak == 3]
                        ghosts = [u.tag for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == 50 and u.cloak == 3]
                        if banshees:
                            acts.append(sc2api_pb2.Action(
                                action_raw=raw_pb2.ActionRaw(
                                    unit_command=raw_pb2.ActionRawUnitCommand(ability_id=392, unit_tags=banshees)
                                )
                            ))
                        if ghosts:
                            acts.append(sc2api_pb2.Action(
                                action_raw=raw_pb2.ActionRaw(
                                    unit_command=raw_pb2.ActionRawUnitCommand(ability_id=382, unit_tags=ghosts)
                                )
                            ))
                        if acts:
                            await rpc(ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts)))

                    async def duel_step(ws, req, loop):
                        # Split one shared step. Debug spawns appear after three
                        # loops on the arena build. Both clients advance by
                        # the original count and receive no intermediate frame.
                        setup = dstate.get("combat_setup")
                        # P2 can request the fixed split before P1 finishes preparing
                        # the deferred spawns on this observation.
                        split = fixed_release.dispatch if fixed_release else (setup.dispatch if setup else None)
                        if split == loop:
                            if ws is sc2_ws and (setup is None or setup.dispatch != loop):
                                raise ValueError("Fixed combat spawn was not prepared on schedule")
                            if req.step.count != 4:
                                raise ValueError("Combat setup requires synchronized four-loop steps")
                            before = 1
                            await rpc(ws, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=before)))
                            req.step.count -= before
                            if ws is sc2_ws:
                                await rpc(ws, sc2api_pb2.Request(
                                    debug=sc2api_pb2.RequestDebug(debug=setup.deferred)
                                ))
                                setup.release = loop + before
                                dstate["phase_start_loop"] = setup.release
                                dstate["phase"] = "fighting"
                        return await rpc(ws, req)

                    async def _p2_housekeeping(obs: Any) -> None:
                        """Shared P2 clearing / upgrade / pre-cloak helper for both dummy and self-play."""
                        dstate["p2_upgrade_ids_obs"] = list(obs.raw_data.player.upgrade_ids)
                        if dstate["p2_orig_th_tag"] is None:
                            for u in obs.raw_data.units:
                                if u.alliance == 1 and u.unit_type in TOWNHALL_IDS:
                                    dstate["p2_orig_th_tag"] = u.tag
                                    dstate["p2_orig_th_pos"] = (float(u.pos.x), float(u.pos.y))
                                    dstate["orig_th_tags"].add(u.tag)
                                    dstate["orig_th_positions"].append((float(u.pos.x), float(u.pos.y)))
                                    break
                        # Populate `p2_main_mineral_tags` strictly from P2's OWN `sc2_ws2` observation namespace!
                        # (SC2 assigns distinct neutral unit tags per client; P1's mineral tags are silently rejected on sc2_ws2!)
                        if dstate["p2_orig_th_pos"] is not None and not dstate["p2_main_mineral_tags"]:
                            mtags2, mpos2 = extract_main_mineral_info(obs.raw_data.units, dstate["p2_orig_th_pos"], max_dist=12.0)
                            if mtags2:
                                an2: MapTerrainAnalyzer | None = dstate["analyzer"]
                                ctr2 = (an2.w / 2.0, an2.h / 2.0) if an2 is not None else (88.0, 88.0)
                                dstate["p2_main_mineral_tags"] = mtags2
                                dstate["p2_main_mineral_positions"] = mpos2
                                dstate["p2_main_mineral_site"] = build_site_from_mineral_positions(
                                    dstate["p2_orig_th_pos"], mpos2, map_center=ctr2,
                                )
                        dstate["p2_obs_loop"] = int(obs.game_loop)
                        phase = dstate["phase"]
                        if phase == "carrier_fill" and dstate.get("combat_setup"):
                            dstate["combat_setup"].observe(2, obs.raw_data.units)
                        if phase == "clearing":
                            p2_remaining = [
                                u for u in obs.raw_data.units
                                if u.alliance == 1 and u.tag not in dstate["orig_th_tags"]
                                and not (dstate["p2_orig_th_tag"] is None and u.unit_type in TOWNHALL_IDS)
                            ]
                            dstate["p2_clear_ok"] = rival_setup_clear(dstate, obs.game_loop, p2_remaining)
                            if p2_remaining:
                                p2_kill = [u.tag for u in p2_remaining]
                                await rpc(sc2_ws2, sc2api_pb2.Request(
                                    debug=sc2api_pb2.RequestDebug(
                                        debug=[debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=p2_kill))]
                                    )
                                ))
                        elif phase == "upgrade_addons" and obs.game_loop >= dstate["phase_start_loop"] + 4:
                            if not dstate["p2_addons_issued"]:
                                if not dstate["p2_pending_addons"]:
                                    dstate["p2_addons_issued"] = True
                                    dstate["p2_addons_ready"] = True
                                else:
                                    acts_a: list[Any] = []
                                    used_a: set[int] = set()
                                    for p_uid, a_ab, _a_uid, bx, by in dstate["p2_pending_addons"]:
                                        cands = [u for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == p_uid and u.tag not in used_a and u.build_progress >= 0.99]
                                        if cands:
                                            b = min(cands, key=lambda u: math.hypot(u.pos.x - bx, u.pos.y - by))
                                            used_a.add(b.tag)
                                            acts_a.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=a_ab, unit_tags=[b.tag]))))
                                    if acts_a and (len(acts_a) >= len(dstate["p2_pending_addons"]) or obs.game_loop >= dstate["phase_start_loop"] + 20):
                                        await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_a)))
                                        dstate["p2_addons_issued"] = True
                            if dstate["p2_addons_issued"] and not dstate["p2_addons_ready"]:
                                need_counts: dict[int, int] = {}
                                for _pu, _aa, a_uid, _, _ in dstate["p2_pending_addons"]:
                                    need_counts[a_uid] = need_counts.get(a_uid, 0) + 1
                                ready_ok = all(
                                    sum(1 for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == au and u.build_progress >= 0.99) >= cnt
                                    for au, cnt in need_counts.items()
                                )
                                if ready_ok:
                                    dstate["p2_addons_ready"] = True
                        elif phase == "upgrade_issue" and not dstate["p2_upg_issued"] and obs.game_loop >= dstate["phase_start_loop"] + 4:
                            if not dstate["p2_pending_upgrades"]:
                                dstate["p2_upg_issued"] = True
                            else:
                                rem_p2 = [it for it in dstate["p2_pending_upgrades"] if it[0] not in dstate["p2_accepted_upgrades"]]
                                if not rem_p2:
                                    dstate["p2_upg_issued"] = True
                                else:
                                    ok, acc2 = await _issue_owner_upgrades(sc2_ws2, obs, rem_p2)
                                    dstate["p2_accepted_upgrades"].update(acc2)
                                    if ok or len(dstate["p2_accepted_upgrades"]) >= len(dstate["p2_pending_upgrades"]) or obs.game_loop >= dstate["phase_start_loop"] + 20:
                                        dstate["p2_upg_issued"] = True
                        elif phase == "upgrade_wait":
                            p2_uids = {b for _, b, _, _, _ in dstate["p2_pending_upgrades"]}
                            dstate["p2_upg_busy"] = bool(p2_uids) and any(
                                u.alliance == 1 and u.unit_type in p2_uids and len(u.orders) > 0
                                for u in obs.raw_data.units
                            )
                        elif phase == "mine_warmup_wait":
                            if dstate["warmup_spawned_p2_workers"] and not dstate["warmup_p2_mine_issued"]:
                                mtags2 = list(dstate["p2_main_mineral_tags"])
                                p2_ws_wu = [
                                    u for u in obs.raw_data.units
                                    if u.display_type == 1 and u.alliance == 1
                                    and u.tag not in dstate["orig_th_tags"]
                                    and u.unit_type in WORKER_IDS
                                ]
                                if p2_ws_wu and mtags2:
                                    th2_x, th2_y = dstate["p2_orig_th_pos"] or (dstate["arena_cx"], dstate["arena_cy"])
                                    p2_ws_wu = workers_in_spawn_order(p2_ws_wu, dstate["p2_main_mineral_positions"], (th2_x, th2_y))
                                    g_wu = [
                                        sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=3666,
                                                    target_unit_tag=mtags2[mineral_slot(i_w, len(mtags2))],
                                                    unit_tags=[wu.tag],
                                                )
                                            )
                                        )
                                        for i_w, wu in enumerate(p2_ws_wu)
                                    ]
                                    await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=g_wu)))
                                    dstate["warmup_p2_mine_issued"] = True
                        elif phase == "carrier_fill" and dstate["carrier_fill_cheats_on"] and not dstate["carrier_fill_issued_p2"]:
                            p2_carriers = [u.tag for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == 79]
                            if p2_carriers:
                                acts_ic2 = [
                                    sc2api_pb2.Action(
                                        action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=1042,
                                                unit_tags=p2_carriers,
                                            )
                                        )
                                    )
                                    for _ in range(4)
                                ]
                                await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_ic2)))
                            dstate["carrier_fill_issued_p2"] = True
                        elif phase == "preload_wait":
                            scen_pl = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)]
                            if not scen_pl.p2_loaded_transports:
                                dstate["p2_preload_ready"] = True
                            elif not dstate["p2_preload_ready"] and obs.game_loop >= dstate["p2_preload_last_loop"] + 4:
                                dstate["p2_preload_last_loop"] = int(obs.game_loop)
                                dstate["p2_preload_ready"] = await _issue_preload_cmds(sc2_ws2, obs, scen_pl.p2_loaded_transports)
                        elif phase == "nuke_arm_wait":
                            scen_nk = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)]
                            if scen_nk.p2_pre_armed_nuke <= 0:
                                dstate["nuke_arm_p2_ready"] = True
                            elif obs.game_loop >= dstate["phase_start_loop"] + 2:
                                p2_silos = [
                                    u for u in obs.raw_data.units
                                    if u.alliance == 1 and u.unit_type == 26 and u.build_progress >= 0.99
                                ]
                                for u_s in p2_silos:
                                    dstate["nuke_silo_tags"].add(u_s.tag)
                                if not dstate["nuke_arm_p2_issued"] and (
                                    len(p2_silos) >= scen_nk.p2_pre_armed_nuke
                                    or (p2_silos and obs.game_loop >= dstate["phase_start_loop"] + 16)
                                ):
                                    arm_a2 = [
                                        sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=710,
                                                    unit_tags=[u_s.tag for u_s in p2_silos],
                                                )
                                            )
                                        )
                                    ]
                                    await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=arm_a2)))
                                    dstate["nuke_arm_p2_issued"] = True
                                    dstate["nuke_arm_p2_issue_loop"] = int(obs.game_loop)
                                elif dstate["nuke_arm_p2_issued"] and obs.game_loop >= dstate["nuke_arm_p2_issue_loop"] + 8:
                                    if not any(len(u_s.orders) > 0 for u_s in p2_silos):
                                        dstate["nuke_arm_p2_ready"] = True
                        elif phase == "fighting":
                            scen_hk = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)]
                            want_w_hk = bool(
                                {UNIT_IDS[u] for u, _, _, _ in (scen_hk.p1_units + scen_hk.p2_units)} & WORKER_IDS
                            )
                            p2_wr_hk = is_p2_worker_rush_spec(scen_hk)
                            dstate["p2_own_units"] = attacking_units(
                                obs.raw_data.units, dstate, want_w_hk, p2_wr_hk, owner_view=True,
                            )
                            if scen_hk.use_p2_main_base and not dstate["p1_start_cnt"]:
                                expected = sum(n for name, n, *_ in scen_hk.p2_units if UNIT_IDS[name] in WORKER_IDS)
                                dstate["p2_line"] = mining_line_start(obs, dstate["p2_orig_th_pos"], expected)
                            if scen_hk.fixed_runby_window:
                                hall = next((u for u in obs.raw_data.units
                                             if u.alliance == 1 and u.tag == dstate["p2_orig_th_tag"]), None)
                                dstate["runby_hall"] = float(hall.health + hall.shield) if hall else 0.0
                            dstate["p2_own_units_loop"] = int(obs.game_loop)
                            if rival and scen_hk.p1_natural_units:
                                dstate["p2_visible_dual_targets"] = {
                                    u.tag: u for u in obs.raw_data.units
                                    if u.display_type == 1 and u.owner == 1 and not u.is_blip
                                }
                            setup = dstate.get("combat_setup")
                            if setup and not setup.playable.is_set():
                                await asyncio.wait_for(setup.playable.wait(), timeout=2.0)
                            if obs.HasField("score"):
                                cur_p2_cm = float(getattr(obs.score.score_details, "collected_minerals", 0.0))
                                if not dstate["p2_runby_mine_issued"] and (
                                    scen_hk.scoring_mode == "worker-runby"
                                    or (scen_hk.scoring_mode == "non-combat" and scen_hk.use_p2_main_base)
                                ):
                                    dstate["p2_econ_start_minerals"] = cur_p2_cm
                                dstate["p2_econ_cur_minerals"] = cur_p2_cm
                                dstate["runby_minerals_loop"] = int(obs.game_loop)
                            if not rival and scen_hk.use_p2_main_base and not dstate["p2_runby_mine_issued"]:
                                p2_ws = [
                                    u for u in dstate["p2_own_units"]
                                    if u.unit_type in WORKER_IDS
                                    and not any(o.ability_id in MINING_ORDER_ABILITY_IDS for o in u.orders)
                                ]
                                mtags2 = list(dstate["p2_main_mineral_tags"])
                                if p2_ws and mtags2:
                                    g_acts2 = [
                                        sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=3666,
                                                    target_unit_tag=mtags2[(i // 2) % len(mtags2)],
                                                    unit_tags=[wu.tag],
                                                )
                                            )
                                        )
                                        for i, wu in enumerate(p2_ws)
                                    ]
                                    await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=g_acts2)))
                                dstate["p2_runby_mine_issued"] = True
                            if dstate["p2_pre_cloak_pending"]:
                                await _issue_pre_cloak(sc2_ws2, obs)
                                dstate["p2_pre_cloak_pending"] = False
                            p2_th_heal = anchor_townhall_heal_commands(
                                scen_hk, obs.raw_data.units, dstate["p2_orig_th_tag"], debug_pb2
                            )
                            if p2_th_heal:
                                await rpc(sc2_ws2, sc2api_pb2.Request(
                                    debug=sc2api_pb2.RequestDebug(debug=p2_th_heal)
                                ))

                    def _encode_worker_rush_actions(
                        my_workers: list[Any],
                        en_gnd: list[Any],
                        scen_p2: SkirmishSpec,
                    ) -> list[Any]:
                        site_p2 = _site_for_scen(scen_p2)
                        plan = plan_worker_rush_orders(
                            my_workers,
                            en_gnd,
                            site_p2,
                            scen_p2.use_main_base,
                            worker_micro=scen_p2.p2_worker_micro,
                            p2_mineral_tags=list(dstate["p2_main_mineral_tags"]),
                            p2_home_pos=dstate["p2_orig_th_pos"],
                        )
                        out: list[Any] = []
                        for ab_id, tid, pos, tags in plan:
                            if tid is not None:
                                ucmd = raw_pb2.ActionRawUnitCommand(
                                    ability_id=ab_id,
                                    target_unit_tag=tid,
                                    unit_tags=tags,
                                )
                            elif pos is not None:
                                px, py = pos
                                ucmd = raw_pb2.ActionRawUnitCommand(
                                    ability_id=ab_id,
                                    target_world_space_pos=common_pb2.Point2D(x=px, y=py),
                                    unit_tags=tags,
                                )
                            elif ab_id == 4:
                                ucmd = raw_pb2.ActionRawUnitCommand(
                                    ability_id=ab_id,
                                    unit_tags=tags,
                                )
                            else:
                                px, py = (site_p2.cx, site_p2.cy)
                                ucmd = raw_pb2.ActionRawUnitCommand(
                                    ability_id=ab_id,
                                    target_world_space_pos=common_pb2.Point2D(x=px, y=py),
                                    unit_tags=tags,
                                )
                            out.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=ucmd)))
                        return out

                    async def p2_aggressive_micro_loop() -> None:
                        await dstate["p1_joined"].wait()
                        await rpc(sc2_ws2, make_mp_join(RACE_ENUM.get(enemy_race, common_pb2.Terran), lobby_p2))
                        step_n = max(1, args.step_size)
                        while not dstate["done"].is_set():
                            obs_r = await rpc(sc2_ws2, sc2api_pb2.Request(observation=sc2api_pb2.RequestObservation()))
                            obs = obs_r.observation.observation
                            p2_ended_now, p2_end_reason, p2_ko_side = extract_sc2_early_game_end(
                                obs_r.status,
                                obs_r.observation.player_result,
                                sc2api_pb2.ended,
                            )
                            if p2_ended_now and not dstate["sc2_ended_reason"]:
                                dstate["sc2_ended_reason"] = p2_end_reason
                                dstate["sc2_ended_ko_side"] = p2_ko_side
                            await _p2_housekeeping(obs)
                            if dstate["phase"] == "fighting":
                                scen_p2 = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)]
                                want_workers_p2 = bool(
                                    {UNIT_IDS[u] for u, _, _, _ in (scen_p2.p1_units + scen_p2.p2_units)} & WORKER_IDS
                                )
                                p2_wr_spec = is_p2_worker_rush_spec(scen_p2)
                                cx_a, cy_a = dstate["arena_cx"], dstate["arena_cy"]
                                my_u = [
                                    u for u in obs.raw_data.units
                                    if u.display_type == 1 and u.alliance == 1
                                    and u.tag not in dstate["orig_th_tags"]
                                    and u.unit_type not in PURE_UNARMED_IDS
                                    and (
                                        u.unit_type in COMBAT_IDS
                                        or (
                                            want_workers_p2
                                            and u.unit_type in WORKER_IDS
                                            and (p2_wr_spec or math.hypot(u.pos.x - cx_a, u.pos.y - cy_a) < 35.0)
                                        )
                                    )
                                ]
                                # Ignore undetected cloaked/burrowed units (CloakState.Cloaked == 1) so MicroDummy doesn't freeze!
                                en_u = [
                                    u for u in obs.raw_data.units
                                    if u.display_type == 1 and u.alliance == 4 and u.cloak != 1
                                    and u.tag not in dstate["orig_th_tags"]
                                    and u.tag not in dstate["p1_starter_bldg_tags"]
                                    and not (
                                        scen_p2.use_p2_main_base
                                        and u.unit_type in STRUCTURE_IDS
                                        and math.hypot(u.pos.x - cx_a, u.pos.y - cy_a) > 35.0
                                    )
                                    and (u.unit_type in COMBAT_IDS or (want_workers_p2 and u.unit_type in WORKER_IDS and math.hypot(u.pos.x - cx_a, u.pos.y - cy_a) < 35.0))
                                ]
                                en_armed = [u for u in en_u if u.unit_type not in PURE_UNARMED_IDS]
                                en_targets = en_armed if en_armed else en_u
                                if scen_p2.p2_breach:
                                    ability, target = breach_order(scen_p2.p2_breach, en_u, cx_a, cy_a)
                                    route = dstate["raid_orders"].setdefault("route", [])
                                    if my_u and (not route or route[-1][1:] != [ability, target]
                                                 or any(not u.orders for u in my_u)):
                                        route.append([int(obs.game_loop) - dstate["fight_start_loop"], ability, target])
                                        destination = ({"target_world_space_pos": common_pb2.Point2D(x=target[0], y=target[1])}
                                                       if isinstance(target, tuple) else {"target_unit_tag": target})
                                        command = raw_pb2.ActionRawUnitCommand(
                                            ability_id=ability, unit_tags=[u.tag for u in my_u], **destination)
                                        action = sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=command))
                                        await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=[action])))
                                    await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)))
                                    continue
                                if scen_p2.p2_raid_secondary:
                                    if scen_p2.p2_raid_pairs:
                                        observe_raid_pair(my_u, dstate["raid_orders"], int(obs.game_loop) - dstate["fight_start_loop"])
                                    actions = [
                                        sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=23, unit_tags=tags,
                                                **({"target_world_space_pos": common_pb2.Point2D(x=target[0], y=target[1])}
                                                   if isinstance(target, tuple) else {"target_unit_tag": target}))))
                                        for tags, target in split_raid_orders(
                                            scen_p2, my_u, en_u, en_targets, dstate["raid_orders"], int(obs.game_loop))
                                    ]
                                    if actions:
                                        await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=actions)))
                                    await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)))
                                    continue
                                if scen_p2.p2_raid_target:
                                    en_targets = raid_targets(
                                        scen_p2.p2_raid_target, my_u, en_u, en_targets,
                                        dstate["raid_orders"], int(obs.game_loop),
                                    )
                                if (scen_p2.scoring_mode == "mineral-defense" or p2_wr_spec) and scen_p2.p2_worker_micro != "cooldown-weave-kite":
                                    en_workers = [u for u in en_targets if u.unit_type in WORKER_IDS]
                                    if en_workers:
                                        en_targets = en_workers
                                acts_p2: list[Any] = []
                                scripted_move = False
                                exit_groups = []
                                if scen_p2.p2_worker_exit is not None and duel_playable(dstate):
                                    elapsed = int(obs.game_loop) - dstate["fight_start_loop"]
                                    exit_state = dstate.setdefault("worker_exit", dict(scen_p2.p2_worker_exit))
                                    workers = [u for u in my_u if u.unit_type in WORKER_IDS]
                                    exit_groups = worker_exit_orders(
                                        exit_state, elapsed, workers, dstate["p2_main_mineral_site"])
                                    # Default focus fire stays active for defenders only after the pull.
                                    if "sent" in exit_state and "released" not in exit_state:
                                        my_u = [u for u in my_u if u.unit_type not in WORKER_IDS]
                                    for group in exit_groups:
                                        x, y = group["target"]
                                        cmd = raw_pb2.ActionRawUnitCommand(
                                            ability_id=16, unit_tags=group["tags"],
                                            target_world_space_pos=common_pb2.Point2D(x=x, y=y))
                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=cmd)))
                                if scen_p2.fights:
                                    trial = dstate["concurrent"]
                                    if trial.raid:
                                        en_u.extend(u for u in obs.raw_data.units if u.alliance == 4
                                                    and u.display_type == 1 and u.tag in trial.workers)
                                    for ability, group, tag, xy in trial.orders(
                                            my_u, en_u, obs.game_loop, dstate["p2_orig_th_pos"]):
                                        target = ({"target_unit_tag": tag} if tag else
                                                  {"target_world_space_pos": common_pb2.Point2D(x=xy[0], y=xy[1])})
                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(ability_id=ability, unit_tags=group, **target)
                                        )))
                                    if acts_p2:
                                        await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_p2)))
                                    await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)))
                                    continue
                                if scen_p2.p1_natural_units:
                                    # Keep the groups independent even when only one line is visible.
                                    dual = dstate.get("dual")
                                    # Both clients must finish the setup tick before attacking.
                                    if dual and dual.assignment and obs.game_loop > dstate["fight_start_loop"]:
                                        targets = [u for u in obs.raw_data.units if u.display_type == 1 and u.alliance == 4]
                                        elapsed = int(obs.game_loop) - dstate["fight_start_loop"]
                                        attacks = list(dual.attacks(my_u, targets, elapsed))
                                        for key, group, tag, point in attacks:
                                            leaving = dual.phase(key, elapsed) == "withdraw"
                                            if leaving:
                                                tag, point = None, dual.destination
                                            target = ({"target_unit_tag": tag} if tag else
                                                      {"target_world_space_pos": common_pb2.Point2D(x=point[0], y=point[1])})
                                            acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(ability_id=16 if leaving else 23, unit_tags=group, **target)
                                            )))
                                        if acts_p2:
                                            response = await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_p2)))
                                            for (key, _, tag, _), code in zip(attacks, response.action.result):
                                                if code == 1:  # ActionResult.Success
                                                    dual.accepted_attack(key, tag, elapsed)
                                    await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)))
                                    continue
                                if scen_p2.p2_feint_loops is not None:
                                    if not dstate["p1_start_cnt"]:
                                        await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)))
                                        continue
                                    lings = [u for u in my_u if u.unit_type == UNIT_IDS["zergling"]]
                                    dest = feint_destination(
                                        dstate["feint_state"], obs.game_loop - dstate["fight_start_loop"],
                                        scen_p2.p2_feint_loops, lings, any(u.unit_type in WORKER_IDS for u in en_u),
                                    )
                                    if dest:
                                        scripted_move = True
                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=16, target_world_space_pos=common_pb2.Point2D(x=dest[0], y=dest[1]),
                                                unit_tags=[u.tag for u in lings],
                                            )
                                        )))
                                # Planetary Fortress (`130`) SCV Repair (`316`) & structure handling:
                                # never issue Move/point-attack-move to static structures (`130`/`23`);
                                # keep SCVs near a live PF ready to repair (`316`) immediately once damaged!
                                pfs_alive = [u for u in my_u if u.unit_type == 130]
                                pfs_damaged = [u for u in pfs_alive if float(u.health) < float(u.health_max) - 1.0]
                                repair_scv_tags: set[int] = set()
                                if pfs_alive:
                                    for u in my_u:
                                        if u.unit_type == 45:
                                            nearest_pf = min(pfs_alive, key=lambda pf: math.hypot(u.pos.x - pf.pos.x, u.pos.y - pf.pos.y))
                                            if math.hypot(u.pos.x - nearest_pf.pos.x, u.pos.y - nearest_pf.pos.y) <= 14.0:
                                                repair_scv_tags.add(u.tag)
                                    if repair_scv_tags and not dstate["p2_repair_bank_granted"]:
                                        dstate["p2_repair_bank_granted"] = True
                                        try:
                                            # Grant ONLY gas (NOT minerals, which is global in SC2 and would let P1 build at its home Nexus);
                                            # P2's starting 50M + gas bank supports ~545 HP of SCV Planetary Fortress repair (`316`).
                                            await rpc(sc2_ws2, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(debug=[
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.gas),
                                                ])
                                            ))
                                        except Exception:
                                            pass
                                if pfs_damaged and repair_scv_tags:
                                    dmg_pf = min(pfs_damaged, key=lambda pf: float(pf.health))
                                    acts_p2.append(sc2api_pb2.Action(
                                        action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=316,
                                                target_unit_tag=dmg_pf.tag,
                                                unit_tags=sorted(repair_scv_tags),
                                            )
                                        )
                                    ))

                                # In any `use_p2_main_base` scenario (`worker-runby`, `s01`, `y06`, `n05`, `nc-03`), keep P2's base workers
                                # realistically mining minerals (2-per-patch) while P2's combat defenders fight!
                                p2_mining_worker_tags: set[int] = set()
                                nc_p2_handled = False
                                if scen_p2.scoring_mode == "non-combat":
                                    nc_p2_params = scen_p2.non_combat_params or {}
                                    p2_elap = int(obs.game_loop) - int(dstate.get("fight_start_loop") or 0)
                                    patrol_delay = int(nc_p2_params.get("patrol_delay_loops", 0) or 0)
                                    if nc_p2_params.get("p2_passive"):
                                        nc_p2_handled = True
                                    elif patrol_delay > 0 and p2_elap < patrol_delay:
                                        nc_p2_handled = True
                                    elif scen_p2.non_combat_objective == "probe-harass-disrupt":
                                        nc_var = str(nc_p2_params.get("variant", "mineral-harass"))
                                        if nc_var == "expand-block":
                                            nc_p2_handled = True
                                            for wu in my_u:
                                                if wu.unit_type in WORKER_IDS:
                                                    if en_u and math.hypot(en_u[0].pos.x - wu.pos.x, en_u[0].pos.y - wu.pos.y) <= 2.2:
                                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(
                                                            ability_id=23, target_unit_tag=en_u[0].tag, unit_tags=[wu.tag],
                                                        ))))
                                                    elif math.hypot(wu.pos.x - cx_a, wu.pos.y - cy_a) > 1.2:
                                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(
                                                            ability_id=16, target_world_space_pos=common_pb2.Point2D(x=cx_a, y=cy_a), unit_tags=[wu.tag],
                                                        ))))
                                        elif scen_p2.use_p2_main_base:
                                            # Realistic worker harass response: at most 2 nearest SCVs chase harassing Probe within 4.5t
                                            nc_p2_handled = True
                                            mtags_rb = list(dstate["p2_main_mineral_tags"])
                                            p2_ws_nc = [u for u in my_u if u.unit_type in WORKER_IDS]
                                            harasser = en_u[0] if en_u else None
                                            chasers: set[int] = set()
                                            if harasser is not None and p2_ws_nc:
                                                near_ws = sorted(
                                                    [u for u in p2_ws_nc if math.hypot(u.pos.x - harasser.pos.x, u.pos.y - harasser.pos.y) <= 4.5],
                                                    key=lambda u: math.hypot(u.pos.x - harasser.pos.x, u.pos.y - harasser.pos.y),
                                                )[:2]
                                                for cw in near_ws:
                                                    chasers.add(cw.tag)
                                                    acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=23, target_unit_tag=harasser.tag, unit_tags=[cw.tag],
                                                    ))))
                                            pulled_now = len(chasers) + sum(
                                                1 for wu in p2_ws_nc
                                                if wu.tag not in chasers and not any(o.ability_id in MINING_ORDER_ABILITY_IDS for o in wu.orders)
                                            )
                                            if isinstance(dstate.get("nc"), dict):
                                                dstate["nc"]["p2_workers_pulled_loops"] = int(dstate["nc"].get("p2_workers_pulled_loops", 0)) + pulled_now * int(args.step_size)
                                            for i_w, wu in enumerate(p2_ws_nc):
                                                if wu.tag in chasers:
                                                    continue
                                                if mtags_rb and not any(o.ability_id in MINING_ORDER_ABILITY_IDS for o in wu.orders):
                                                    acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=3666, target_unit_tag=mtags_rb[(i_w // 2) % len(mtags_rb)], unit_tags=[wu.tag],
                                                    ))))
                                if nc_p2_handled or scripted_move:
                                    if acts_p2:
                                        await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_p2)))
                                    await rpc(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=args.step_size)))
                                    continue
                                if scen_p2.use_p2_main_base:
                                    mtags_rb = list(dstate["p2_main_mineral_tags"])
                                    for i_w, wu in enumerate(u for u in my_u if u.unit_type in WORKER_IDS):
                                        p2_mining_worker_tags.add(wu.tag)
                                        if mtags_rb and not any(o.ability_id in MINING_ORDER_ABILITY_IDS for o in wu.orders):
                                            acts_p2.append(sc2api_pb2.Action(
                                                action_raw=raw_pb2.ActionRaw(
                                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=3666,
                                                        target_unit_tag=mtags_rb[(i_w // 2) % len(mtags_rb)],
                                                        unit_tags=[wu.tag],
                                                    )
                                                )
                                            ))
                                # MicroDummy loaded air transport drop (`396` Medivac / `913` WarpPrism / `1408` Dropperlord)
                                loaded_p2_air = [
                                    u for u in obs.raw_data.units
                                    if u.display_type == 1 and u.alliance == 1
                                    and u.unit_type in (54, 81, 893)
                                    and len(getattr(u, "passengers", ())) > 0
                                ]
                                if loaded_p2_air:
                                    drop_targets = [e for e in en_targets if e.unit_type in WORKER_IDS] if scen_p2.scoring_mode == "mineral-defense" else en_targets
                                    if drop_targets:
                                        dx_t = sum(float(e.pos.x) for e in drop_targets) / len(drop_targets)
                                        dy_t = sum(float(e.pos.y) for e in drop_targets) / len(drop_targets)
                                    else:
                                        site_d = _site_for_scen(scen_p2)
                                        dx_t = site_d.cx - 2.5 * site_d.ux
                                        dy_t = site_d.cy - 2.5 * site_d.uy
                                    unload_ab_map = {54: 396, 81: 913, 893: 1408}
                                    for lt_u in loaded_p2_air:
                                        acts_p2.append(sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=unload_ab_map[int(lt_u.unit_type)],
                                                    target_world_space_pos=common_pb2.Point2D(x=dx_t, y=dy_t),
                                                    unit_tags=[lt_u.tag],
                                                )
                                            )
                                        ))

                                # MicroDummy Widow Mine burrow (`2095`), Oracle Pulsar Beam (`2375`), Liberator AG (`2558`)
                                special_p2_tags: set[int] = set()
                                bile_cast = None
                                if args.dummy_ravager_bile:
                                    bile_cast, casting = await dummy_bile_cast(
                                        my_u, en_targets, rpc, sc2_ws2, sc2api_pb2)
                                    special_p2_tags.update(casting)
                                    if bile_cast:
                                        tag, target, x, y = bile_cast
                                        bile_action_index = len(acts_p2)
                                        acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=CORROSIVE_BILE, unit_tags=[tag],
                                                target_world_space_pos=common_pb2.Point2D(x=x, y=y)))))
                                if en_targets:
                                    wm_burrow_tags = [
                                        u.tag for u in my_u
                                        if u.unit_type == 498
                                        and any(math.hypot(e.pos.x - u.pos.x, e.pos.y - u.pos.y) <= 7.5 for e in en_targets)
                                    ]
                                    if wm_burrow_tags:
                                        special_p2_tags.update(wm_burrow_tags)
                                        acts_p2.append(sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=2095,
                                                    unit_tags=wm_burrow_tags,
                                                )
                                            )
                                        ))
                                    orc_beam_tags = [
                                        u.tag for u in my_u
                                        if u.unit_type == 495 and 56 not in list(u.buff_ids) and float(getattr(u, "energy", 0.0)) >= 25.0
                                        and any(math.hypot(e.pos.x - u.pos.x, e.pos.y - u.pos.y) <= 9.0 for e in en_targets)
                                    ]
                                    if orc_beam_tags:
                                        acts_p2.append(sc2api_pb2.Action(
                                            action_raw=raw_pb2.ActionRaw(
                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                    ability_id=2375,
                                                    unit_tags=orc_beam_tags,
                                                )
                                            )
                                        ))
                                    if scen_p2.scoring_mode == "mineral-defense":
                                        en_gnd_lib = [e for e in en_targets if not (bool(getattr(e, "is_flying", False)) or e.unit_type in AIR_UNIT_IDS)]
                                        if en_gnd_lib:
                                            lx_t = sum(float(e.pos.x) for e in en_gnd_lib) / len(en_gnd_lib)
                                            ly_t = sum(float(e.pos.y) for e in en_gnd_lib) / len(en_gnd_lib)
                                            for lu in my_u:
                                                if lu.unit_type == 689 and math.hypot(lu.pos.x - lx_t, lu.pos.y - ly_t) <= 10.5:
                                                    special_p2_tags.add(lu.tag)
                                                    acts_p2.append(sc2api_pb2.Action(
                                                        action_raw=raw_pb2.ActionRaw(
                                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                                ability_id=2558,
                                                                target_world_space_pos=common_pb2.Point2D(x=lx_t, y=ly_t),
                                                                unit_tags=[lu.tag],
                                                            )
                                                        )
                                                    ))

                                    # MicroDummy Disruptor Purification Nova (`2346`, staggered waves) + Nova ball (`733`) steer (`u07`!)
                                    en_gnd_sp = [e for e in en_targets if not (bool(getattr(e, "is_flying", False)) or e.unit_type in AIR_UNIT_IDS)]
                                    if en_gnd_sp:
                                        p2_novas = [
                                            u for u in obs.raw_data.units
                                            if u.display_type == 1 and u.alliance == 1 and u.unit_type == 733
                                        ]
                                        for nb in p2_novas:
                                            tgt_nb = max(
                                                en_gnd_sp,
                                                key=lambda e: (
                                                    sum(1 for e2 in en_gnd_sp if math.hypot(e2.pos.x - e.pos.x, e2.pos.y - e.pos.y) <= 1.8),
                                                    -math.hypot(e.pos.x - nb.pos.x, e.pos.y - nb.pos.y),
                                                ),
                                            )
                                            acts_p2.append(sc2api_pb2.Action(
                                                action_raw=raw_pb2.ActionRaw(
                                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=16,
                                                        target_world_space_pos=common_pb2.Point2D(x=float(tgt_nb.pos.x), y=float(tgt_nb.pos.y)),
                                                        unit_tags=[nb.tag],
                                                    )
                                                )
                                            ))
                                        gl_p2 = int(obs.game_loop)
                                        if gl_p2 >= int(dstate["p2_disruptor_next_global"]):
                                            cd_map = dstate["p2_disruptor_cd"]
                                            for du in my_u:
                                                if du.unit_type == 694 and gl_p2 >= int(cd_map.get(du.tag, 0)):
                                                    in_rng_d = [e for e in en_gnd_sp if math.hypot(e.pos.x - du.pos.x, e.pos.y - du.pos.y) <= 12.5]
                                                    if in_rng_d:
                                                        tgt_d = max(
                                                            in_rng_d,
                                                            key=lambda e: (
                                                                sum(1 for e2 in in_rng_d if math.hypot(e2.pos.x - e.pos.x, e2.pos.y - e.pos.y) <= 1.8),
                                                                1 if e.unit_type in (502, 503) else 0,
                                                                -math.hypot(e.pos.x - du.pos.x, e.pos.y - du.pos.y),
                                                            ),
                                                        )
                                                        special_p2_tags.add(du.tag)
                                                        cd_map[du.tag] = gl_p2 + 480
                                                        dstate["p2_disruptor_next_global"] = gl_p2 + 36
                                                        acts_p2.append(sc2api_pb2.Action(
                                                            action_raw=raw_pb2.ActionRaw(
                                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                                    ability_id=2346,
                                                                    target_world_space_pos=common_pb2.Point2D(x=float(tgt_d.pos.x), y=float(tgt_d.pos.y)),
                                                                    unit_tags=[du.tag],
                                                                )
                                                            )
                                                        ))
                                                        break
                                    # MicroDummy Thor High-Impact Payload (`2362`) vs Massive/Armored Air (keep Explosive vs Mutalisks!)
                                    if any(e.unit_type in MASSIVE_ARMORED_AIR_IDS for e in en_targets):
                                        thor_tags = [u.tag for u in my_u if u.unit_type == 52]
                                        if thor_tags:
                                            special_p2_tags.update(thor_tags)
                                            acts_p2.append(sc2api_pb2.Action(
                                                action_raw=raw_pb2.ActionRaw(
                                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=2362,
                                                        unit_tags=thor_tags,
                                                    )
                                                )
                                            ))
                                    # MicroDummy Swarm Host SpawnLocusts (`2704`) & Flying Locust Swoop (`2387`)
                                    if en_gnd_sp:
                                        sh_tags = [
                                            u.tag for u in my_u
                                            if u.unit_type == 494
                                            and any(math.hypot(e.pos.x - u.pos.x, e.pos.y - u.pos.y) <= 22.0 for e in en_gnd_sp)
                                        ]
                                        if sh_tags:
                                            special_p2_tags.update(sh_tags)
                                            tgt_sh = min(en_gnd_sp, key=lambda e: e.health + e.shield)
                                            acts_p2.append(sc2api_pb2.Action(
                                                action_raw=raw_pb2.ActionRaw(
                                                    unit_command=raw_pb2.ActionRawUnitCommand(
                                                        ability_id=2704,
                                                        target_world_space_pos=common_pb2.Point2D(
                                                            x=float(tgt_sh.pos.x),
                                                            y=float(tgt_sh.pos.y),
                                                        ),
                                                        unit_tags=sh_tags,
                                                    )
                                                )
                                            ))
                                        for fl_u in my_u:
                                            if fl_u.unit_type == 693:
                                                tgt_fl = min(en_gnd_sp, key=lambda e: math.hypot(e.pos.x - fl_u.pos.x, e.pos.y - fl_u.pos.y))
                                                special_p2_tags.add(fl_u.tag)
                                                acts_p2.append(sc2api_pb2.Action(
                                                    action_raw=raw_pb2.ActionRaw(
                                                        unit_command=raw_pb2.ActionRawUnitCommand(
                                                            ability_id=2387,
                                                            target_world_space_pos=common_pb2.Point2D(
                                                                x=float(tgt_fl.pos.x),
                                                                y=float(tgt_fl.pos.y),
                                                            ),
                                                            unit_tags=[fl_u.tag],
                                                        )
                                                    )
                                                ))

                                mobile_my_u = [
                                    u for u in my_u
                                    if u.unit_type not in STRUCTURE_IDS
                                    and u.unit_type not in STATIC_TRAP_IDS
                                    and u.tag not in repair_scv_tags
                                    and u.tag not in p2_mining_worker_tags
                                    and u.tag not in special_p2_tags
                                ]
                                struct_my_u = [u for u in my_u if u.unit_type in STRUCTURE_IDS]

                                p2_is_worker_rush = bool(mobile_my_u) and (
                                    is_p2_worker_rush_spec(scen_p2)
                                    or (len(mobile_my_u) >= 4 and all(u.unit_type in WORKER_IDS for u in mobile_my_u))
                                )
                                if p2_is_worker_rush:
                                    en_gnd_wr = [
                                        e for e in en_targets
                                        if not (bool(getattr(e, "is_flying", False)) or e.unit_type in AIR_UNIT_IDS)
                                    ]
                                    acts_p2.extend(_encode_worker_rush_actions(mobile_my_u, en_gnd_wr, scen_p2))
                                elif en_targets:
                                    en_gnd = [e for e in en_targets if not (bool(getattr(e, "is_flying", False)) or e.unit_type in AIR_UNIT_IDS)]
                                    en_air = [e for e in en_targets if weapon_can_hit(
                                        False, True, e.unit_type, getattr(e, "is_flying", False)
                                    )]
                                    if mobile_my_u:
                                        cx_my = sum(u.pos.x for u in mobile_my_u) / len(mobile_my_u)
                                        cy_my = sum(u.pos.y for u in mobile_my_u) / len(mobile_my_u)
                                        g_only_tags = [u.tag for u in mobile_my_u if unit_attack_caps(u, mobile_my_u, is_dummy=True) == (True, False)]
                                        a_only_tags = [u.tag for u in mobile_my_u if unit_attack_caps(u, mobile_my_u, is_dummy=True) == (False, True)]
                                        both_tags = [u.tag for u in mobile_my_u if u.tag not in set(g_only_tags) and u.tag not in set(a_only_tags)]
                                        if both_tags:
                                            tgt = min(en_targets, key=lambda e: (math.hypot(e.pos.x - cx_my, e.pos.y - cy_my), e.health + e.shield))
                                            acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt.tag, unit_tags=both_tags))))
                                        if g_only_tags and en_gnd:
                                            tgt_g = min(en_gnd, key=lambda e: (math.hypot(e.pos.x - cx_my, e.pos.y - cy_my), e.health + e.shield))
                                            acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_g.tag, unit_tags=g_only_tags))))
                                        if a_only_tags and en_air:
                                            tgt_a = min(en_air, key=lambda e: (math.hypot(e.pos.x - cx_my, e.pos.y - cy_my), e.health + e.shield))
                                            acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_a.tag, unit_tags=a_only_tags))))
                                    # Static structures focus-fire nearest valid in-range enemy only (never Move!)
                                    for st in struct_my_u:
                                        if st.unit_type == 130 and en_gnd:
                                            in_rng = [e for e in en_gnd if math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y) <= 8.8]
                                            if in_rng:
                                                tgt_pf = min(in_rng, key=lambda e: (math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y), e.health + e.shield))
                                                acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_pf.tag, unit_tags=[st.tag]))))
                                        elif st.unit_type in (23, 99) and en_air:
                                            in_rng = [e for e in en_air if math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y) <= 8.5]
                                            if in_rng:
                                                tgt_mt = min(in_rng, key=lambda e: (math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y), e.health + e.shield))
                                                acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_mt.tag, unit_tags=[st.tag]))))
                                        elif st.unit_type == 66 and en_targets:
                                            in_rng = [e for e in en_targets if math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y) <= 8.5]
                                            if in_rng:
                                                tgt_pc = min(in_rng, key=lambda e: (math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y), e.health + e.shield))
                                                acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_pc.tag, unit_tags=[st.tag]))))
                                        elif st.unit_type == 98 and en_gnd:
                                            in_rng = [e for e in en_gnd if math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y) <= 8.0]
                                            if in_rng:
                                                tgt_sc = min(in_rng, key=lambda e: (math.hypot(e.pos.x - st.pos.x, e.pos.y - st.pos.y), e.health + e.shield))
                                                acts_p2.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=23, target_unit_tag=tgt_sc.tag, unit_tags=[st.tag]))))
                                elif mobile_my_u:
                                    # Attack-move mobile defenders toward arena center if all remaining enemies are burrowed/cloaked
                                    acts_p2.append(sc2api_pb2.Action(
                                        action_raw=raw_pb2.ActionRaw(
                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                ability_id=23,
                                                target_world_space_pos=common_pb2.Point2D(x=cx_a, y=cy_a),
                                                unit_tags=[u.tag for u in mobile_my_u],
                                            )
                                        )
                                    ))
                                if acts_p2:
                                    response = await rpc(sc2_ws2, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_p2)))
                                    for group, result in zip(exit_groups, response.action.result):
                                        group["result"] = int(result)
                                    if bile_cast:
                                        tag, target, x, y = bile_cast
                                        results = response.action.result
                                        code = int(results[bile_action_index]) if len(results) > bile_action_index else None
                                        dstate["p2_bile_casts"].append({
                                            "loop": int(obs.game_loop), "tag": tag, "target": target,
                                            "point": [x, y], "result": code,
                                        })
                            await duel_step(sc2_ws2, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=step_n)), obs.game_loop)

                    capture = DuelInputs(args.save_replay_path) if args.capture_inputs else None

                    async def duel_ws_handler_p2(http_req: web.Request) -> web.WebSocketResponse:
                        """Live Mothman-P2 WebSocket proxy for --opponent self."""
                        bot_ws2 = web.WebSocketResponse(max_msg_size=128 * 1024 * 1024)
                        await bot_ws2.prepare(http_req)
                        try:
                            initial_frame = True
                            advance_setup = False
                            while not bot_ws2.closed:
                                if advance_setup:
                                    await duel_step(sc2_ws2, sc2api_pb2.Request(
                                        step=sc2api_pb2.RequestStep(count=args.step_size)),
                                        dstate.get("p2_obs_loop", -1))
                                else:
                                    msg = await bot_ws2.receive()
                                    if msg.type != aiohttp.WSMsgType.BINARY:
                                        if msg.type == aiohttp.WSMsgType.TEXT:
                                            continue
                                        break
                                advance_setup = False
                                req = sc2api_pb2.Request()
                                req.ParseFromString(msg.data)
                                blocked = []
                                if rival and req.HasField("step"):
                                    req.step.count = args.step_size
                                if rival and req.HasField("debug"):
                                    ack = sc2api_pb2.Response(debug=sc2api_pb2.ResponseDebug(),
                                                             status=sc2api_pb2.in_game)
                                    if req.HasField("id"):
                                        ack.id = req.id
                                    await bot_ws2.send_bytes(ack.SerializeToString())
                                    continue

                                if req.HasField("join_game"):
                                    await dstate["p1_joined"].wait()
                                    join = make_mp_join(RACE_ENUM.get(enemy_race, common_pb2.Terran), lobby_p2)
                                    if rival:
                                        join.join_game.options.MergeFrom(req.join_game.options)
                                        join.join_game.options.raw = True
                                        join.join_game.options.score = True
                                        join.join_game.options.raw_crop_to_playable_area = False
                                        if req.HasField("id"):
                                            join.id = req.id
                                    resp = await rpc(sc2_ws2, join)
                                    await bot_ws2.send_bytes(resp.SerializeToString())
                                    continue

                                if req.HasField("action"):
                                    if not duel_playable(dstate):
                                        # Suppress macro/worker actions during clearing/upgrading/spawning!
                                        dummy_resp = sc2api_pb2.Response(
                                            action=sc2api_pb2.ResponseAction(),
                                            status=sc2api_pb2.in_game,
                                        )
                                        if rival:
                                            from s2clientprotocol import error_pb2
                                            dummy_resp.action.result.extend([error_pb2.NotSupported] * len(req.action.actions))
                                        if req.HasField("id"):
                                            dummy_resp.id = req.id
                                        await bot_ws2.send_bytes(dummy_resp.SerializeToString())
                                        continue
                                    if rival and not batch_allow_macro:
                                        blocked = block_production(req.action.actions)
                                    for a in req.action.actions:
                                        if a.HasField("action_raw") and a.action_raw.HasField("unit_command"):
                                            ab = a.action_raw.unit_command.ability_id
                                            n_tags = len(a.action_raw.unit_command.unit_tags)
                                            dstate["p2_ability_counts"][str(ab)] = dstate["p2_ability_counts"].get(str(ab), 0) + n_tags
                                            if ab == 23:
                                                dstate["p2_attack_cmds"] += n_tags
                                            elif ab == 16:
                                                dstate["p2_move_cmds"] += n_tags
                                            elif ab not in (298, 299, 3666):
                                                dstate["p2_spell_cmds"] += n_tags

                                if dstate["done"].is_set():
                                    break
                                if req.HasField("step"):
                                    rpc_task = asyncio.create_task(duel_step(sc2_ws2, req, dstate.get("p2_obs_loop", -1)))
                                    done_task = asyncio.create_task(dstate["done"].wait())
                                    finished, pending_t = await asyncio.wait({rpc_task, done_task}, return_when=asyncio.FIRST_COMPLETED)
                                    for pt in pending_t:
                                        pt.cancel()
                                    if dstate["done"].is_set() and rpc_task not in finished:
                                        break
                                    resp = rpc_task.result()
                                else:
                                    resp = await rpc(sc2_ws2, req)
                                if req.HasField("observation") and resp.HasField("observation"):
                                    p2_ended_now, p2_end_reason, p2_ko_side = extract_sc2_early_game_end(
                                        resp.status,
                                        resp.observation.player_result,
                                        sc2api_pb2.ended,
                                    )
                                    if p2_ended_now and not dstate["sc2_ended_reason"]:
                                        dstate["sc2_ended_reason"] = p2_end_reason
                                        dstate["sc2_ended_ko_side"] = p2_ko_side
                                    await _p2_housekeeping(resp.observation.observation)
                                    cur_scen_p2_obs = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)] if scenarios else None
                                    keep_p1_th = bool(cur_scen_p2_obs is not None and cur_scen_p2_obs.use_main_base)
                                    strip_hidden_enemy_townhall_from_obs(
                                        resp.observation.observation,
                                        dstate["p1_orig_th_tag"],
                                        keep_enemy_th=keep_p1_th,
                                        enemy_orig_th_pos=dstate["p1_orig_th_pos"],
                                    )
                                    hide_setup_contacts(dstate, resp.observation.observation)
                                    if playable2 is not None:
                                        set_squad_playable(playable2, dstate)
                                    if rival and not os.environ.get("DRILL_CONTINUOUS_CLOCK2"):
                                        if not initial_frame and not duel_playable(dstate) and not dstate["done"].is_set():
                                            advance_setup = True
                                            continue
                                        initial_frame = False
                                if blocked:
                                    from s2clientprotocol import error_pb2
                                    for index in blocked:
                                        resp.action.result.insert(index, error_pb2.NotSupported)
                                if rival and req.HasField("action") and resp.HasField("action"):
                                    dual = dstate.get("dual")
                                    loop = dstate["p2_own_units_loop"]
                                    elapsed = loop - dstate["fight_start_loop"]
                                    eff_results = [r for i, r in enumerate(resp.action.result) if i not in blocked]
                                    if capture is not None and duel_playable(dstate) and req.action.actions:
                                        capture.receipt_p2(dstate.get("p2_obs_loop", loop), req.action.actions, eff_results)
                                    for action, result in zip(req.action.actions, eff_results):
                                        if result == 1 and action.action_raw.HasField("unit_command"):
                                            dstate["rival_accepted"] = dstate.get("rival_accepted", 0) + 1
                                            if dual is not None and elapsed >= 0:
                                                dual.accepted_rival_command(
                                                    action.action_raw.unit_command, elapsed,
                                                    dstate.get("p2_visible_dual_targets", {}),
                                                )
                                if rival and req.HasField("id"):
                                    resp.id = req.id

                                await bot_ws2.send_bytes(resp.SerializeToString())
                                if dstate["done"].is_set():
                                    break
                        except Exception as exc:
                            dstate["errors"].append(f"p2_ws: {type(exc).__name__}: {exc}")
                        finally:
                            dstate["done"].set()
                        return bot_ws2

                    def finalize_current_round(
                        cur_loop: int,
                        end_reason: str = "max_loops",
                        ko_winner_side: int = 0,
                    ) -> None:
                        if dstate["scen_idx"] >= len(scenarios):
                            return
                        scen = scenarios[dstate["scen_idx"]]
                        if any(r.get("id") == scen.id for r in dstate["results"]):
                            return
                        added = dstate.get("raid_orders", {}).get("relief", {}).get("value", 0.0)
                        p1_lost = max(0.0, dstate["p1_start_val"] + added - dstate["p1_rem_val"])
                        joined = sum(pair.get("value", 0.0) for pair in dstate.get("raid_orders", {}).get("pairs", []))
                        p2_lost = max(0.0, dstate["p2_start_val"] + joined - dstate["p2_rem_val"])
                        trade = round(p2_lost / max(1.0, p1_lost), 2) if p1_lost > 0 else (99.0 if p2_lost > 0 else 1.0)
                        p2_trade = round(p1_lost / max(1.0, p2_lost), 2) if p2_lost > 0 else (99.0 if p1_lost > 0 else 1.0)
                        p1_tag = "Mothman-P1" if opp_mode == "self" else "Mothman"
                        p2_tag = "Mothman-P2" if opp_mode == "self" else "MicroDummy"
                        pf_start = int(dstate.get("p2_pf_start_cnt", 0))
                        pf_alive = int(dstate.get("p2_pf_alive_cnt", 0))
                        pf_destroyed = bool(pf_start > 0 and pf_alive == 0)
                        pf_destroyed_cnt = max(0, pf_start - pf_alive)
                        det_start = int(dstate.get("p2_det_start_cnt", 0))
                        det_alive = int(dstate.get("p2_det_alive_cnt", 0))
                        detectors_destroyed = max(0, det_start - det_alive)
                        en_w_start = int(dstate.get("p2_w_start_cnt", 0))
                        en_w_alive = int(dstate.get("p2_w_alive_cnt", 0))
                        enemy_workers_killed = max(0, en_w_start - en_w_alive)
                        start_loop = int(dstate.get("fight_start_loop") or dstate["phase_start_loop"])
                        fight_loops = max(1, int(cur_loop) - start_loop)
                        econ_extra: dict[str, Any] = {}
                        econ_ctx = ""
                        dual_report = {}
                        if scen.scoring_mode == "mineral-defense":
                            if scen.p1_natural_units:
                                dual_report = (dstate["dual"].report(dstate["econ_cur_worker_tags"])
                                               if dstate.get("dual") else
                                               {"two_base_valid": False, "two_base_errors": ["missing second mineral line"]})
                            mins_gath = round(max(0.0, float(dstate["econ_cur_minerals"]) - float(dstate["econ_start_minerals"])), 1)
                            up_pct = round(100.0 * float(dstate["econ_worker_mining_ticks"]) / max(1.0, float(dstate["econ_worker_total_ticks"])), 1)
                            w_lost = len(dstate["econ_seen_worker_tags"] - dstate["econ_cur_worker_tags"])
                            en_killed = round(p2_lost, 1)
                            hall = dstate.get("defended_hall")
                            hall_status = hall_defense_status(hall, *dstate["last_forces"])
                            hall_damage_penalty = 0.0
                            if hall and float(hall.get("initial", 0.0)) > 0.0:
                                h_init = float(hall["initial"])
                                h_rem = max(0.0, float(hall.get("remaining", h_init)))
                                hall_damage_penalty = round(400.0 * max(0.0, min(1.0, (h_init - h_rem) / h_init)), 1)
                            net_econ = round(mins_gath + en_killed - 50.0 * w_lost - hall_damage_penalty, 1)
                            kite_wipe_ok = True
                            kite_req_kills = 0
                            if scen.p2_worker_micro == "cooldown-weave-kite" and en_w_start > 0:
                                kite_req_kills = max(1, en_w_start - 3)
                                kite_wipe_ok = (enemy_workers_killed >= kite_req_kills)
                            passed_econ = (
                                hall_status not in ("destroyed", "undefended_under_fire")
                                and dual_report.get("two_base_valid", True)
                                and not dual_report.get("wiped_lines")
                                and (net_econ >= scen.pass_net_econ_min)
                                and (len(dstate["econ_cur_worker_tags"]) > 0)
                                and (ko_winner_side != 2)
                                and kite_wipe_ok
                            )
                            winner = p1_tag if passed_econ else p2_tag
                            win_type = "econ_pass" if passed_econ else "econ_fail"
                            econ_extra = {
                                "minerals_gathered": mins_gath,
                                "mining_uptime_pct": up_pct,
                                "mining_uptime_basis": "active-order",
                                "idle_mineral_carriers_end": len(dstate["econ_idle_since"]),
                                "max_idle_cargo_loops": dstate["max_idle_cargo_loops"],
                                "workers_lost": w_lost,
                                "hall_damage_penalty": hall_damage_penalty,
                                "enemy_killed_val": en_killed,
                                "net_econ_score": net_econ,
                                "pass_net_econ_min": scen.pass_net_econ_min,
                            }
                            if scen.measure_recovery:
                                econ_extra.update(recovery_metrics(dstate, cur_loop))
                            if hall:
                                econ_extra["defended_hall"] = dict(hall, status=hall_status)
                            if scen.paired_mining:
                                econ_extra["mining_setup"] = dstate.get("mining_setup")
                                outcome = paired_line_result(dstate.get("mining_line"), econ_extra["mining_setup"], w_lost)
                                econ_extra["worker_defense"] = outcome
                                if outcome == "invalid_setup":
                                    winner, win_type = "Draw", "invalid_setup"
                                elif outcome == "majority_lost":
                                    winner, win_type = p2_tag, "econ_fail"
                            if scen.scout_depot and dstate.get("dual"):
                                econ_extra["other_worker_losses"] = dstate["dual"].other_worker_losses(
                                    dstate["econ_seen_worker_tags"], dstate["econ_cur_worker_tags"])
                            if kite_req_kills > 0:
                                econ_extra["pass_kite_kills_min"] = kite_req_kills
                            econ_ctx = (
                                f" | ECON net={net_econ:.1f}/{scen.pass_net_econ_min:.0f}M "
                                f"(mined={mins_gath:.0f}M, up={up_pct:.1f}%, wlost={w_lost}, kill={en_killed:.0f}"
                                + (f", wkills={enemy_workers_killed}/{en_w_start}" if kite_req_kills > 0 else "")
                                + ")"
                            )
                        elif scen.scoring_mode == "worker-runby":
                            p2_mins_gath = round(max(0.0, float(dstate["p2_econ_cur_minerals"]) - float(dstate["p2_econ_start_minerals"])), 1)
                            expected_p2_mins = 0.95 * (fight_loops / 22.4) * min(max(1, en_w_start), 16)
                            enemy_minerals_denied = round(max(0.0, expected_p2_mins - p2_mins_gath), 1)
                            result = runby_result(scen, dstate)
                            passed_runby = result["passed"]
                            runby_score = result["runby_score"]
                            winner = p1_tag if passed_runby else p2_tag
                            win_type = "runby_pass" if passed_runby else "runby_fail"
                            econ_extra = {
                                "enemy_minerals_gathered": p2_mins_gath,
                                "enemy_minerals_denied": enemy_minerals_denied,
                                "our_units_lost_val": result["our_units_lost_val"],
                                "enemy_combat_killed_val": result["enemy_combat_killed_val"],
                                "runby_score": runby_score,
                                "pass_workers_killed_min": scen.pass_workers_killed_min,
                            }
                            if scen.fixed_runby_window:
                                window = runby_window(dstate, fight_loops, scen.max_loops)
                                econ_extra["runby_window"] = window
                                if not window["complete"]:
                                    # A genuine early win is still a match result. Never
                                    # include its shorter income window in paired scoring.
                                    if end_reason == "sc2_game_victory":
                                        winner, win_type = p1_tag, "runby_early_victory"
                                    else:
                                        winner, win_type = "Draw", "invalid_setup"
                            if "runby_first_lull" in dstate:
                                first = dstate["runby_first_lull"]
                                econ_extra["runby_first_lull"] = first
                                econ_extra["runby_workers_after_lull"] = enemy_workers_killed - first["enemy_workers_killed"]
                            econ_ctx = (
                                f" | RUNBY wkills={enemy_workers_killed}/{scen.pass_workers_killed_min} "
                                f"score={runby_score:.1f} denied={enemy_minerals_denied:.0f}M "
                                f"lost={result['our_units_lost_val']:.0f} ckill={result['enemy_combat_killed_val']:.0f}"
                            )
                        elif scen.scoring_mode == "non-combat":
                            nc_pass, nc_score, nc_metrics, nc_ctx = evaluate_non_combat_objective(
                                scen=scen,
                                dstate=dstate,
                                fight_loops=fight_loops,
                                p1_lost=p1_lost,
                                p2_lost=p2_lost,
                            )
                            winner = p1_tag if nc_pass else p2_tag
                            win_type = "non_combat_pass" if nc_pass else "non_combat_fail"
                            econ_extra = {
                                "non_combat_objective": scen.non_combat_objective,
                                "non_combat_score": nc_score,
                                "non_combat_metrics": nc_metrics,
                            }
                            econ_ctx = nc_ctx
                        else:
                            winner, win_type = evaluate_combat_verdict(
                                scen=scen,
                                p1_tag=p1_tag,
                                p2_tag=p2_tag,
                                trade=trade,
                                p1_lost=p1_lost,
                                p2_lost=p2_lost,
                                end_reason=end_reason,
                                ko_winner_side=ko_winner_side,
                                p1_bc_start=int(dstate.get("p1_bc_start_cnt", 0)),
                                p1_bc_alive=int(dstate.get("p1_bc_alive_cnt", 0)),
                                p1_jump_cmds=int(dstate["ability_counts"].get("2358", 0)),
                            )
                        p1_lbl_parts = [f"{c} {u}" for u, c, _, _ in scen.p1_units]
                        p1_lbl_parts.extend(f"{c} {u} at natural" for u, c, _, _ in scen.p1_natural_units)
                        for lt in scen.p1_loaded_transports:
                            c_str = "+".join(f"{cc} {cu}" for cu, cc in lt["cargo"])
                            p1_lbl_parts.append(f"1 {lt['transport']}({c_str})")
                        p2_lbl_parts = [f"{c} {u}" for u, c, _, _ in scen.p2_units]
                        p2_lbl_parts.extend(f"{c} {u} at natural" for u, c, _, _ in scen.p2_natural_units)
                        for lt in scen.p2_loaded_transports:
                            c_str = "+".join(f"{cc} {cu}" for cu, cc in lt["cargo"])
                            p2_lbl_parts.append(f"1 {lt['transport']}({c_str})")
                        p1_lbl = ", ".join(p1_lbl_parts)
                        p2_lbl = ", ".join(p2_lbl_parts)
                        p2_ctx_extra = (
                            f" | P2 ATK={dstate['p2_attack_cmds']}, MOV={dstate['p2_move_cmds']}, Spells={dstate['p2_spell_cmds']}"
                            if opp_mode == "self"
                            else ""
                        )
                        spell_ab_breakdown = dict(
                            sorted(dstate["ability_counts"].items(), key=lambda kv: -kv[1])
                        )
                        acc_ab_breakdown = dict(
                            sorted(dstate["ability_accepted"].items(), key=lambda kv: -kv[1])
                        )
                        rej_ab_breakdown = dict(
                            sorted(dstate["ability_rejected"].items(), key=lambda kv: -kv[1])
                        )
                        requested = [int(x) for x in (scen.expected_abilities or [])]
                        exp_ab_ids = wire_abilities(requested, dstate["shroud_id"])
                        exp_acc_map = {str(ab): int(dstate["ability_accepted"].get(str(ab), 0)) for ab in exp_ab_ids}
                        exp_att_map = {str(ab): int(dstate["ability_counts"].get(str(ab), 0)) for ab in exp_ab_ids}
                        engine_is_5014 = ("5014" in str(SC2_BIN) or "Base9" in str(SC2_BIN))
                        matrix = matrix_setup(scen.p1_upgrades, exp_ab_ids, dstate["research_catalog"],
                                              dstate["p1_upgrade_ids_obs"])
                        spell_ver, spell_patch_gated = evaluate_spell_verification(
                            exp_ab_ids,
                            int(scen.min_expected_casts),
                            dstate["ability_accepted"],
                            requires_5014=bool(scen.requires_5014) and not (
                                dstate["ability_catalog_loaded"] and 4111 in requested),
                            engine_is_5014=engine_is_5014,
                            unconfirmed=dstate["order_evidence"].unconfirmed,
                            matrix=matrix,
                        )
                        if requested and not exp_ab_ids:
                            spell_ver, spell_patch_gated = None, True
                        if not requested:
                            spell_ctx = ""
                        elif matrix and matrix["status"] != "complete":
                            spell_ctx = f" | Matrix research {matrix['status']}"
                        elif spell_ver is None and not spell_patch_gated:
                            spell_ctx = " | Spell=UNCONFIRMED"
                        elif spell_patch_gated:
                            spell_ctx = f" | Spell=PATCH_5014_GATED({exp_acc_map})"
                        else:
                            spell_ctx = f" | Spell={'OK' if spell_ver else 'MISS'}({exp_acc_map})"
                        if scen.fights:
                            report = dstate["concurrent"].report(end_reason)
                            winner, win_type = evaluate_multifront_verdict(
                                report, p1_tag, p2_tag, p1_lost, p2_lost
                            )
                        if dstate.get("formation_check", {}).get("displaced"):
                            winner, win_type = "Draw", "invalid_setup"
                        macro_metrics = compute_macro_leak_metrics(acc_ab_breakdown)
                        pos_agg = aggregate_positioning_metrics(dstate.get("pos_samples") or [])
                        pos_ctx = (
                            f" | Pos(arc={pos_agg['concave_arc_width']:.2f}t, inv={pos_agg['role_inversion_pct']:.1f}%, "
                            f"clump={pos_agg['anti_splash_clump_score']:.2f}, dps={pos_agg['dps_active_pct']:.1f}%)"
                        )
                        context = (
                            f"{scen.description} [{scen.terrain}] | {bname1} ({p1_lbl}) vs {p2_label} ({p2_lbl}) -> "
                            f"{winner} ({win_type}/{end_reason}, {trade:.2f}x trade; alive {dstate['p1_alive_cnt']}/{dstate['p1_start_cnt']} "
                            f"[combat {dstate['p1_combat_alive_cnt']}] vs {dstate['p2_alive_cnt']}/{dstate['p2_start_cnt']} "
                            f"[combat {dstate['p2_combat_alive_cnt']}]; "
                            f"ATK={dstate['attack_cmds']}, MOV={dstate['move_cmds']}, Spells={dstate['spell_cmds']}{spell_ctx}{pos_ctx}{econ_ctx}{p2_ctx_extra})."
                        )
                        focus = {}
                        if scen.focus_check is not None:
                            evidence = dstate.get("focus")
                            focus = {"focus_check": scen.focus_check, "focus_valid": False}
                            if evidence:
                                roster_age = dstate["fight_start_loop"] + evidence.last - dstate["p2_own_units_loop"]
                                focus = evidence.report(dstate["p2_own_units"] if abs(roster_age) <= args.step_size else None)
                        rec: dict[str, Any] = {
                            "id": scen.id,
                            "tier": scen.tier,
                            "category": scen.category,
                            "fast_core": scen.fast_core,
                            "scoring_mode": scen.scoring_mode,
                            "opponent_mode": opp_mode,
                            "bot": bname1,
                            "p1_bot": bname1,
                            "p2_bot": p2_label,
                            "race": scen.our_race,
                            "enemy_race": scen.enemy_race,
                            "terrain": scen.terrain,
                            "source": scen.source,
                            "patterns": scen.patterns,
                            "p1_upgrades": scen.p1_upgrades,
                            "p2_upgrades": scen.p2_upgrades,
                            "applied_p1_upgrade_ids": sorted(set(dstate["p1_upgrade_ids_obs"])),
                            "applied_p2_upgrade_ids": sorted(set(dstate["p2_upgrade_ids_obs"])),
                            "description": scen.description,
                            "context": context,
                            "winner": winner,
                            "win_type": win_type,
                            "end_reason": end_reason,
                            "start_loop": start_loop,
                            "end_loop": int(cur_loop),
                            "p1_start_xy": dstate["p1_orig_th_pos"],
                            "duel_seed": args.duel_seed,
                            "setup_deaths_filtered": True,
                            "arena_cx": round(float(dstate["arena_cx"]), 2),
                            "arena_cy": round(float(dstate["arena_cy"]), 2),
                            "p1_spec": p1_lbl,
                            "p2_spec": p2_lbl,
                            "p1_start_tags": dstate.get("p1_start_tags", []),
                            "p1_start_cnt": dstate["p1_start_cnt"],
                            "p1_hp_override_tags": dstate["p1_hp_override_tags"],
                            "p2_start_cnt": dstate["p2_start_cnt"],
                            "p1_start_types": dstate["p1_start_types"],
                            "opening_condition": dstate.get("opening_condition"),
                            "formation_check": dstate.get("formation_check"),
                            **({"player_contact": dstate["player_contact"]} if "player_contact" in dstate else {}),
                            **({"turret_cover": scen.turret_cover, **dstate.get("cover_observation", {})}
                               if scen.turret_cover else {}),
                            **({"concurrent": report} if scen.fights else {}),
                            **dual_report,
                            **focus,
                            **({"mining_line": dstate["mining_line"]} if "mining_line" in dstate else {}),
                            **({"worker_exit": worker_exit_report(
                                dstate.get("worker_exit", scen.p2_worker_exit), args.step_size)}
                               if scen.p2_worker_exit is not None else {}),
                            **({"p2_feint_loops": scen.p2_feint_loops, **dstate.get("feint_state", {})}
                               if scen.p2_feint_loops is not None else {}),
                            "p2_start_types": dstate["p2_start_types"],
                            "p1_end_types": units_type_counts(dstate["last_forces"][0]),
                            "p2_end_types": units_type_counts(dstate["last_forces"][1]),
                            "p1_survivor_hp_shortfall": survivor_hp_shortfall(dstate["last_forces"][0], dstate["start_hp"]),
                            "p2_survivor_hp_shortfall": survivor_hp_shortfall(dstate["last_forces"][1], dstate["start_hp"]),
                            "p1_alive_cnt": dstate["p1_alive_cnt"],
                            "p2_alive_cnt": dstate["p2_alive_cnt"],
                            "p1_combat_alive_cnt": dstate["p1_combat_alive_cnt"],
                            "p2_combat_alive_cnt": dstate["p2_combat_alive_cnt"],
                            "p1_lost_val": round(p1_lost, 1),
                            "p2_lost_val": round(p2_lost, 1),
                            "our_surviving_val": round(float(dstate["p1_rem_val"]), 1),
                            "enemy_surviving_val": round(float(dstate["p2_rem_val"]), 1),
                            "win_margin": round(float(dstate["p1_rem_val"]) - float(dstate["p2_rem_val"]), 1),
                            "trade_ratio": trade,
                            "p1_trade_ratio": trade,
                            "p2_trade_ratio": p2_trade,
                            "pf_destroyed": pf_destroyed,
                            "pf_destroyed_cnt": pf_destroyed_cnt,
                            "detectors_start_cnt": det_start,
                            "detectors_destroyed": detectors_destroyed,
                            "enemy_workers_start_cnt": en_w_start,
                            "enemy_workers_killed": enemy_workers_killed,
                            "mothman_attack_unit_cmds": dstate["attack_cmds"],
                            "mothman_move_unit_cmds": dstate["move_cmds"],
                            "mothman_spell_unit_cmds": dstate["spell_cmds"],
                            "mothman_ability_breakdown": spell_ab_breakdown,
                            "p1_ability_accepted": acc_ab_breakdown,
                            **dstate["order_evidence"].report(),
                            "p1_ability_rejected": rej_ab_breakdown,
                            "allow_macro": bool(scen.allow_macro),
                            "macro_buildings_built": macro_metrics["macro_buildings_built"],
                            "macro_workers_trained": macro_metrics["macro_workers_trained"],
                            "macro_ability_cmds": macro_metrics["macro_ability_cmds"],
                            **({"command_control": args.command_control, "suppressed_orders": dstate.get("suppressed", 0)}
                               if args.command_control else {}),
                            **({"blocked_production": dstate.pop("blocked_production", 0)} if challenger else {}),
                            "macro_ability_breakdown": macro_metrics["macro_ability_breakdown"],
                            "concave_arc_width": pos_agg["concave_arc_width"],
                            "role_inversion_pct": pos_agg["role_inversion_pct"],
                            "anti_splash_clump_score": pos_agg["anti_splash_clump_score"],
                            "dps_active_pct": pos_agg["dps_active_pct"],
                            "p1_stasis_units": len(dstate["p1_stasis"]),
                            "p2_stasis_units": len(dstate["p2_stasis"]),
                            "p1_stasis_by_type": dict(Counter(dstate["p1_stasis"].values())),
                            "p2_stasis_by_type": dict(Counter(dstate["p2_stasis"].values())),
                            "first_action_loop_offset": dstate.get("first_action_loop_offset", -1),
                            "loops_simulated": (fight_loops if scen.scoring_mode == "worker-runby"
                                                else cur_loop - dstate["phase_start_loop"]),
                            "step_p95_ms": compute_step_p95_ms(dstate.get("step_ms_samples") or []),
                            "wall_ms": round((time.monotonic() - dstate["round_t0"]) * 1000.0, 1),
                        }
                        if dstate["ability_reject_codes"]:
                            rec["p1_ability_reject_codes"] = dict(dstate["ability_reject_codes"])
                        if requested:
                            rec["expected_abilities"] = requested
                            if requested != exp_ab_ids:
                                rec["expected_wire_abilities"] = exp_ab_ids
                            rec["min_expected_casts"] = int(scen.min_expected_casts)
                            rec["expected_ability_accepted"] = exp_acc_map
                            rec["expected_ability_attempted"] = exp_att_map
                            rec["spell_verified"] = spell_ver
                            if matrix:
                                rec["matrix_setup"] = matrix
                            if spell_patch_gated:
                                rec["spell_patch_gated"] = True
                            elif spell_ver is None:
                                rec["spell_unconfirmed"] = True
                        if scen.requires_5014:
                            rec["requires_5014"] = True
                        rec["base75689_compat"] = classify_base75689_compat(scen)
                        if scen.origin_match_id:
                            rec["origin_match_id"] = scen.origin_match_id
                        if scen.p2_worker_micro != "brawl":
                            rec["p2_worker_micro"] = scen.p2_worker_micro
                        if scen.p1_minerals > 0:
                            rec["p1_minerals_target"] = scen.p1_minerals
                            rec["p1_fight_start_minerals"] = int(dstate.get("p1_fight_start_minerals", 0))
                        if scen.p1_vespene > 0:
                            rec["p1_vespene_target"] = scen.p1_vespene
                            rec["p1_fight_start_vespene"] = int(dstate.get("p1_fight_start_vespene", 0))
                        if scen.p1_starter_buildings:
                            rec["p1_starter_buildings_actual"] = list(dstate.get("pre_setup_info", []))
                        if scen.p1_pre_armed_nuke > 0 or scen.p2_pre_armed_nuke > 0:
                            rec["nuke_arm_debug"] = {
                                "p1_result": dstate.get("nuke_arm_p1_result"),
                                "p1_avail": dstate.get("nuke_arm_p1_avail"),
                                "p2_result": dstate.get("nuke_arm_p2_result"),
                            }
                        if econ_extra:
                            rec.update(econ_extra)
                        if opp_mode == "self":
                            if rival:
                                rec["rival_accepted"] = dstate.get("rival_accepted", 0)
                                rec["lobby_player_names"] = [lobby_p1, lobby_p2]
                            rec["p2_attack_unit_cmds"] = dstate["p2_attack_cmds"]
                            rec["p2_move_unit_cmds"] = dstate["p2_move_cmds"]
                            rec["p2_spell_unit_cmds"] = dstate["p2_spell_cmds"]
                            rec["p2_am_ratio"] = round(dstate["p2_attack_cmds"] / max(1, dstate["p2_move_cmds"]), 2)
                            rec["p2_ability_breakdown"] = dict(
                                sorted(dstate["p2_ability_counts"].items(), key=lambda kv: -kv[1])[:10]
                            )
                        if (scen.p2_raid_target or scen.p2_breach) and (opp_mode == "dummy" or scen.home_workers):
                            rec["raid_orders"] = {"target": scen.p2_raid_target, **dstate["raid_orders"]}
                        if args.dummy_ravager_bile:
                            rec["p2_ravager_bile"] = {
                                "casts": dstate.get("p2_bile_casts", []),
                                # Keep the first P1 observation at each distinct point.
                                # Several accepted casts can share the same impact point.
                                "effects": list(dstate.get("p2_bile_effects", {}).values()),
                            }
                        if "fight_snapshots" in dstate:
                            rec["fight_snapshots"] = dstate["fight_snapshots"].report()
                            if "opening_trial" in dstate:
                                rec["opening_trial"] = dstate["opening_trial"].row
                                for phase in ("start", "end"):
                                    sample = rec["fight_snapshots"][phase]
                                    if sample:
                                        for unit in sample["p1"] + sample["p2"]:
                                            unit["value"] = UNIT_VALUES.get(UNIT_IDS.get(unit["type"]))
                        if scen.p2_natural_withdraw and rec.get("two_base") and args.save_replay_path:
                            rec["two_base"]["natural"]["withdrawal"]["replay"] = Path(args.save_replay_path).name
                        dstate["results"].append(rec)
                        if getattr(args, "stream_jsonl", ""):
                            append_stream_jsonl_record(
                                args.stream_jsonl,
                                rec,
                                rev_meta=in_container_rev_meta,
                                opp_mode=opp_mode,
                                shard_index=shard_index,
                                shard_count=shard_count,
                            )

                    def _ensure_active_round_finalized(fallback_reason: str = "early_match_end") -> None:
                        if (
                            dstate["phase"] == "fighting"
                            and dstate["scen_idx"] < len(scenarios)
                            and dstate["p1_start_cnt"] > 0
                        ):
                            reason = dstate.get("sc2_ended_reason") or fallback_reason
                            ko_side = int(dstate.get("sc2_ended_ko_side") or 0)
                            end_gl = int(dstate.get("last_obs_loop") or dstate["phase_start_loop"])
                            finalize_current_round(end_gl, end_reason=reason, ko_winner_side=ko_side)
                            dstate["scen_idx"] += 1
                            dstate["phase"] = "done"

                    async def duel_ws_handler(http_req: web.Request) -> web.WebSocketResponse:
                        bot_ws = web.WebSocketResponse(max_msg_size=128 * 1024 * 1024)
                        await bot_ws.prepare(http_req)
                        try:
                            initial_frame = True
                            advance_setup = False
                            while not bot_ws.closed:
                                if advance_setup:
                                    # Drive the empty debug setup internally. A ladder
                                    # client can resign when all workers are cleared.
                                    await duel_step(sc2_ws, sc2api_pb2.Request(
                                        step=sc2api_pb2.RequestStep(count=args.step_size)),
                                        dstate.get("last_obs_loop", -1))
                                else:
                                    msg = await bot_ws.receive()
                                    if msg.type != aiohttp.WSMsgType.BINARY:
                                        if msg.type == aiohttp.WSMsgType.TEXT:
                                            continue
                                        break
                                advance_setup = False
                                req = sc2api_pb2.Request()
                                req.ParseFromString(msg.data)

                                blocked = []
                                if challenger and req.HasField("step"):
                                    req.step.count = args.step_size
                                if challenger and req.HasField("debug"):
                                    # Some clients send drawing requests each frame. Never
                                    # forward debug controls to the game.
                                    ack = sc2api_pb2.Response(debug=sc2api_pb2.ResponseDebug(),
                                                             status=sc2api_pb2.in_game)
                                    if req.HasField("id"):
                                        ack.id = req.id
                                    payload = ack.SerializeToString()
                                    if capture is not None:
                                        capture.exchange(msg.data, payload)
                                    await bot_ws.send_bytes(payload)
                                    continue
                                if dstate["phase"] == "fighting" and dstate["last_obs_sent_ts"] is not None and (req.HasField("action") or req.HasField("step")):
                                    dstate["step_ms_samples"].append((time.monotonic() - float(dstate["last_obs_sent_ts"])) * 1000.0)
                                    dstate["last_obs_sent_ts"] = None

                                if req.HasField("action"):
                                    # Suppress ALL bot1 actions until `phase == "fighting"` (matching P2 symmetry!)
                                    # so Mothman never queues premature workers (-50M / 17th SCV) during wait_init/clearing/
                                    # upgrade/pre_setup/pre_bank/mine_warmup/preload/spawning/carrier_fill!
                                    if not duel_playable(dstate):
                                        dummy_resp = sc2api_pb2.Response(
                                            action=sc2api_pb2.ResponseAction(),
                                            status=sc2api_pb2.in_game,
                                        )
                                        if challenger:
                                            # Strict clients reconcile every order, even during
                                            # setup. A suppressed action never entered SC2.
                                            from s2clientprotocol import error_pb2
                                            dummy_resp.action.result.extend(
                                                [error_pb2.NotSupported] * len(req.action.actions)
                                            )
                                        if req.HasField("id"):
                                            dummy_resp.id = req.id
                                        payload = dummy_resp.SerializeToString()
                                        if capture is not None:
                                            capture.exchange(msg.data, payload)
                                        await bot_ws.send_bytes(payload)
                                        continue
                                    if args.command_control:
                                        blocked = control_orders(req.action.actions, args.command_control, dstate)
                                    if challenger and not batch_allow_macro:
                                        blocked = block_production(req.action.actions)
                                        dstate["blocked_production"] = dstate.get("blocked_production", 0) + len(blocked)
                                    if dstate["phase"] == "fighting":
                                        if "opening_trial" in dstate:
                                            dstate["opening_trial"].substitute(req.action.actions, dstate["analyzer"])
                                        for a in req.action.actions:
                                            if a.HasField("action_raw") and a.action_raw.HasField("unit_command"):
                                                ab = int(a.action_raw.unit_command.ability_id)
                                                n_tags = max(1, len(a.action_raw.unit_command.unit_tags))
                                                dstate["ability_counts"][str(ab)] = dstate["ability_counts"].get(str(ab), 0) + n_tags
                                                if ab == 23:
                                                    dstate["attack_cmds"] += n_tags
                                                    if dstate.get("first_action_loop_offset", -1) < 0:
                                                        dstate["first_action_loop_offset"] = max(0, dstate.get("last_obs_loop", dstate["phase_start_loop"]) - dstate["phase_start_loop"])
                                                elif ab == 16:
                                                    dstate["move_cmds"] += n_tags
                                                elif ab not in (298, 299, 3666):
                                                    dstate["spell_cmds"] += n_tags
                                                    if dstate.get("first_action_loop_offset", -1) < 0:
                                                        dstate["first_action_loop_offset"] = max(0, dstate.get("last_obs_loop", dstate["phase_start_loop"]) - dstate["phase_start_loop"])

                                if req.HasField("join_game"):
                                    dstate["p1_joined"].set()
                                    join = make_mp_join(RACE_ENUM.get(our_race, common_pb2.Protoss), lobby_p1)
                                    if challenger:
                                        join.join_game.options.MergeFrom(req.join_game.options)
                                        join.join_game.options.raw = True
                                        join.join_game.options.score = True
                                        # Both players and terrain analysis need one coordinate system.
                                        join.join_game.options.raw_crop_to_playable_area = False
                                        if req.HasField("id"):
                                            join.id = req.id
                                    resp = await rpc(sc2_ws, join)
                                    payload = resp.SerializeToString()
                                    if capture is not None:
                                        capture.exchange(msg.data, payload)
                                    await bot_ws.send_bytes(payload)
                                    continue

                                # In the explicit placement control only, make Hold the
                                # last order before advancing physics. Keep worker orders.
                                if (req.HasField("step") and dstate["phase"] == "fighting"
                                        and opp_mode == "dummy" and scenarios[dstate["scen_idx"]].breach_hold):
                                    raid = dstate["raid_orders"]
                                    if raid.get("guard_hp") and raid.get("guard_tag"):
                                        tag = int(raid["guard_tag"])
                                        hold = raw_pb2.ActionRawUnitCommand(ability_id=18, unit_tags=[tag])
                                        action = sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=hold))
                                        receipt = await rpc(sc2_ws, sc2api_pb2.Request(
                                            action=sc2api_pb2.RequestAction(actions=[action])))
                                        if list(receipt.action.result) != [1]:
                                            raise ValueError("guard hold rejected")
                                        raid["hold_steps"] = raid.get("hold_steps", 0) + 1
                                if req.HasField("step"):
                                    resp = await duel_step(sc2_ws, req, dstate.get("last_obs_loop", -1))
                                else:
                                    resp = await rpc(sc2_ws, req)
                                if req.HasField("data") and resp.HasField("data") and resp.data.abilities:
                                    dstate["shroud_id"] = shroud_ability(resp.data.abilities)
                                    dstate["ability_catalog_loaded"] = True
                                if req.HasField("data") and resp.HasField("data") and req.data.upgrade_id:
                                    dstate["research_catalog"] = research_catalog(resp.data)
                                if req.HasField("action"):
                                    if capture is not None:
                                        capture.receipt(req.action.actions, resp.action.result)
                                    if "opening_trial" in dstate:
                                        dstate["opening_trial"].receipt(resp.action.result)
                                    await dstate["order_evidence"].observe_results(
                                        dstate, req.action.actions, resp.action.result, rpc, sc2_ws, sc2api_pb2
                                    )
                                # Some ladder clients refresh game info every frame.
                                # Do not overwrite the selected fight site with the open
                                # field once terrain analysis has already run.
                                if (req.HasField("game_info") and resp.HasField("game_info")
                                        and dstate["analyzer"] is None):
                                    an = MapTerrainAnalyzer(resp.game_info)
                                    if args.opening_trial:
                                        # The two formations start up to 5.5 tiles from centre.
                                        # Allow for a reflected order plus formation spread on
                                        # the bot's side, in both arms, before spawning units.
                                        an.sites["open"] = an._find_open_site(
                                            rx=8, ry=5, retreat_room=10, fallback=an.sites["open"]
                                        )
                                    dstate["analyzer"] = an
                                    dstate["arena_cx"], dstate["arena_cy"] = an.sites["open"].cx, an.sites["open"].cy

                                if req.HasField("observation") and resp.HasField("observation"):
                                    obs = resp.observation.observation
                                    gl = obs.game_loop
                                    dstate["last_obs_loop"] = gl
                                    dstate["p1_upgrade_ids_obs"] = list(obs.raw_data.player.upgrade_ids)

                                    if dstate["p1_orig_th_tag"] is None:
                                        for u in obs.raw_data.units:
                                            if u.alliance == 1 and u.unit_type in TOWNHALL_IDS:
                                                dstate["p1_orig_th_tag"] = u.tag
                                                dstate["p1_orig_th_pos"] = (float(u.pos.x), float(u.pos.y))
                                                dstate["orig_th_tags"].add(u.tag)
                                                dstate["orig_th_positions"].append((float(u.pos.x), float(u.pos.y)))
                                                break
                                    if dstate["p1_main_mineral_site"] is None and dstate["p1_orig_th_pos"] is not None and dstate["analyzer"] is not None:
                                        msite, mtags, mpos = dstate["analyzer"].compute_main_mineral_site(obs, dstate["p1_orig_th_pos"])
                                        if mtags:
                                            dstate["p1_main_mineral_site"] = msite
                                            dstate["p1_main_mineral_tags"] = mtags
                                            dstate["p1_main_mineral_positions"] = mpos
                                    # Note: `p2_main_mineral_tags` & `p2_main_mineral_site` are populated strictly from
                                    # P2's OWN `sc2_ws2` observation in `_p2_housekeeping` (never P1's tag namespace!).
                                    if not dstate["mineral_refined"] and dstate["analyzer"] is not None and len(dstate["orig_th_positions"]) >= 2:
                                        dstate["analyzer"].refine_mineral_site(obs, dstate["orig_th_positions"])
                                        dstate["mineral_refined"] = True
                                    # Wait until after `show_map` takes effect (`phase != "wait_init"`) so neutral
                                    # mineral walls (`mineral_contents`) & destructible rocks (`health_max`) are Visible!
                                    if (
                                        not dstate.get("features_refined")
                                        and dstate["phase"] != "wait_init"
                                        and gl >= dstate["phase_start_loop"] + 2
                                        and dstate["analyzer"] is not None
                                        and len(dstate["orig_th_positions"]) >= 2
                                    ):
                                        dstate["analyzer"].refine_map_features(
                                            obs,
                                            dstate["p1_orig_th_pos"],
                                            dstate["p2_orig_th_pos"],
                                        )
                                        dstate["features_refined"] = True
                                        # Immediately restore real SC2 Fog-of-War once map features are indexed!
                                        if dstate.get("show_map_active"):
                                            await rpc(sc2_ws, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(
                                                    debug=[debug_pb2.DebugCommand(game_state=debug_pb2.show_map)]
                                                )
                                            ))
                                            dstate["show_map_active"] = False

                                    def _needs_warmup(sc_w: SkirmishSpec) -> bool:
                                        p1_has_w = sc_w.use_main_base and any(UNIT_IDS[u] in WORKER_IDS for u, _, _, _ in sc_w.p1_units)
                                        p2_has_w = sc_w.use_p2_main_base and any(UNIT_IDS[u] in WORKER_IDS for u, _, _, _ in sc_w.p2_units)
                                        has_tumor = not sc_w.fights and any(
                                            u == "creep-tumor-burrowed" for u, _, _, _ in sc_w.p1_units + sc_w.p2_units
                                        )
                                        return bool(p1_has_w or p2_has_w or has_tumor or worker_raid(sc_w) or sc_w.breach_mining
                                    or (sc_w.home_workers and not sc_w.p2_breach))

                                    def _advance_pipeline(after_stage: str, sc_n: SkirmishSpec, cur_gl: int, obs_n: Any) -> None:
                                        """Advance setup through the phases needed by this scenario."""
                                        order = ("clearing", "upgrade", "pre_setup", "pre_bank",
                                                 "front_creep_warmup", "mine_warmup", "preload", "nuke_arm", "spawning")
                                        start_i = order.index(after_stage) + 1
                                        cur_m_n = int(getattr(obs_n.player_common, "minerals", 50))
                                        for stg in order[start_i:]:
                                            if stg == "upgrade":
                                                need_p1_n = [u for u in sc_n.p1_upgrades if u not in dstate["p1_done_upgrades"]]
                                                need_p2_n = [u for u in sc_n.p2_upgrades if u not in dstate["p2_done_upgrades"]]
                                                if need_p1_n or need_p2_n:
                                                    dstate["phase"] = "upgrade_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    dstate["p1_addons_issued"] = False
                                                    dstate["p2_addons_issued"] = False
                                                    dstate["p1_addons_ready"] = False
                                                    dstate["p2_addons_ready"] = False
                                                    dstate["p1_upg_issued"] = False
                                                    dstate["p2_upg_issued"] = False
                                                    dstate["p1_upg_busy"] = True
                                                    dstate["p2_upg_busy"] = True
                                                    dstate["p1_pending_upgrades"] = []
                                                    dstate["p2_pending_upgrades"] = []
                                                    dstate["p1_accepted_upgrades"] = set()
                                                    dstate["p2_accepted_upgrades"] = set()
                                                    dstate["p1_pending_addons"] = []
                                                    dstate["p2_pending_addons"] = []
                                                    return
                                            elif stg == "pre_setup":
                                                if sc_n.p1_starter_buildings:
                                                    dstate["phase"] = "pre_setup_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    return
                                            elif stg == "pre_bank":
                                                if sc_n.p1_minerals > cur_m_n and not (sc_n.p1_vespene > 0 and not sc_n.use_main_base):
                                                    dstate["phase"] = "pre_bank_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    return
                                            elif stg == "front_creep_warmup":
                                                if sc_n.fights and any(
                                                    name == "creep-tumor-burrowed"
                                                    for name, *_ in sc_n.p1_units + sc_n.p2_units
                                                ):
                                                    dstate["phase"] = "front_creep_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    return
                                            elif stg == "mine_warmup":
                                                if _needs_warmup(sc_n):
                                                    dstate["phase"] = "mine_warmup_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    return
                                            elif stg == "preload":
                                                if sc_n.p1_loaded_transports or sc_n.p2_loaded_transports:
                                                    dstate["phase"] = "preload_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    dstate["p1_preload_ready"] = not bool(sc_n.p1_loaded_transports)
                                                    dstate["p2_preload_ready"] = not bool(sc_n.p2_loaded_transports)
                                                    dstate["p1_preload_last_loop"] = -100
                                                    dstate["p2_preload_last_loop"] = -100
                                                    return
                                            elif stg == "nuke_arm":
                                                if sc_n.p1_pre_armed_nuke > 0 or sc_n.p2_pre_armed_nuke > 0:
                                                    dstate["phase"] = "nuke_arm_spawn"
                                                    dstate["phase_start_loop"] = cur_gl
                                                    dstate["nuke_silo_tags"] = set()
                                                    dstate["nuke_arm_p1_issued"] = False
                                                    dstate["nuke_arm_p2_issued"] = False
                                                    dstate["nuke_arm_p1_ready"] = sc_n.p1_pre_armed_nuke <= 0
                                                    dstate["nuke_arm_p2_ready"] = sc_n.p2_pre_armed_nuke <= 0
                                                    dstate["nuke_arm_p1_issue_loop"] = -100
                                                    dstate["nuke_arm_p2_issue_loop"] = -100
                                                    return
                                            elif stg == "spawning":
                                                dstate["phase"] = "spawning"
                                                dstate["phase_start_loop"] = cur_gl
                                                return

                                    if dstate["phase"] == "wait_init" and gl >= 4:
                                        # Condition only on the actual town hall, before debug setup or combat.
                                        spawn = dstate["p1_orig_th_pos"]
                                        if args.expected_start and spawn and tuple(args.expected_start) != spawn:
                                            dstate["rejected_start"] = spawn
                                            dstate["done"].set()
                                            break
                                        first_sc = scenarios[0] if scenarios else None
                                        keep_p1_larva = bool(
                                            first_sc is not None
                                            and first_sc.our_race == "Zerg"
                                            and first_sc.use_main_base
                                            and (first_sc.p1_starter_buildings or first_sc.p1_minerals > 0)
                                        )
                                        kill_tags = [
                                            u.tag for u in obs.raw_data.units
                                            if u.alliance in (1, 4) and u.tag not in dstate["orig_th_tags"]
                                            and u.unit_type not in TOWNHALL_IDS
                                            and not (keep_p1_larva and u.alliance == 1 and u.unit_type == 151)
                                        ]
                                        dbg = [debug_pb2.DebugCommand(game_state=debug_pb2.show_map)]
                                        if kill_tags:
                                            dbg.append(debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=kill_tags)))
                                        await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg)))
                                        dstate["show_map_active"] = True
                                        dstate["p2_clear_ok"] = False
                                        dstate["phase"] = "clearing"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "clearing":
                                        next_sc = scenarios[dstate["scen_idx"]] if dstate["scen_idx"] < len(scenarios) else None
                                        keep_p1_larva = bool(
                                            next_sc is not None
                                            and next_sc.our_race == "Zerg"
                                            and next_sc.use_main_base
                                            and (next_sc.p1_starter_buildings or next_sc.p1_minerals > 0)
                                        )
                                        rem_u = [
                                            u for u in obs.raw_data.units
                                            if u.display_type == 1 and u.alliance == 1
                                            and u.tag not in dstate["orig_th_tags"]
                                            and not (dstate["p1_orig_th_tag"] is None and u.unit_type in TOWNHALL_IDS)
                                            and not (keep_p1_larva and u.unit_type == 151)
                                        ]
                                        ready = duel_setup_ready(next_sc, dstate, gl, rem_u)
                                        # Only kill non-original units (incl. temp upgrade buildings & workers)
                                        if rem_u:
                                            defer_broodling_cleanup(dstate, gl, (u.unit_type for u in rem_u))
                                            await rpc(sc2_ws, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(
                                                    debug=[debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=[u.tag for u in rem_u]))]
                                                )
                                            ))
                                        elif ready:
                                            dstate.pop("cleared_at", None)
                                            dstate.pop("upgrade_cleanup_until", None)
                                            scen = scenarios[dstate["scen_idx"]]
                                            need_p2_mtags = bool(scen.use_p2_main_base or scen.p2_worker_micro != "brawl")
                                            if need_p2_mtags and not dstate["p2_main_mineral_tags"] and gl < dstate["phase_start_loop"] + 28:
                                                # Wait for P2's own observation to populate `p2_main_mineral_tags`
                                                pass
                                            else:
                                                dstate["p1_starter_bldg_tags"] = set()
                                                dstate["pre_setup_info"] = []
                                                dstate["warmup_spawned_p1_workers"] = False
                                                dstate["warmup_spawned_p2_workers"] = False
                                                dstate["warmup_spawned_creep_tumors"] = False
                                                dstate.pop("concurrent_sites", None)
                                                dstate.pop("mining_setup", None)
                                                dstate.pop("mining_dispatch", None)
                                                dstate["warmup_p1_mine_issued"] = False
                                                dstate["warmup_p2_mine_issued"] = False
                                                dstate.pop("combat_setup", None)
                                                dstate.pop("opening_condition", None)
                                                dstate.pop("mining_line", None)
                                                dstate.pop("p2_line", None)
                                                dstate.pop("formation_check", None)
                                                dstate["carrier_fill_issued_p1"] = False
                                                dstate["carrier_fill_issued_p2"] = False
                                                dstate["nuke_silo_tags"] = set()
                                                dstate["nuke_arm_p1_issued"] = False
                                                dstate["nuke_arm_p2_issued"] = False
                                                dstate["nuke_arm_p1_ready"] = True
                                                dstate["nuke_arm_p2_ready"] = True
                                                dstate["p2_disruptor_cd"] = {}
                                                dstate["p2_disruptor_next_global"] = 0
                                                dstate["p1_bc_start_cnt"] = 0
                                                dstate["p1_bc_alive_cnt"] = 0
                                                if dstate["pre_setup_free_on"]:
                                                    await rpc(sc2_ws, sc2api_pb2.Request(
                                                        debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(game_state=debug_pb2.free)])
                                                    ))
                                                    dstate["pre_setup_free_on"] = False
                                                if dstate["carrier_fill_cheats_on"]:
                                                    await rpc(sc2_ws, sc2api_pb2.Request(
                                                        debug=sc2api_pb2.RequestDebug(debug=[
                                                            debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                            debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                        ])
                                                    ))
                                                    dstate["carrier_fill_cheats_on"] = False
                                                if dstate["nuke_arm_cheats_on"]:
                                                    await rpc(sc2_ws, sc2api_pb2.Request(
                                                        debug=sc2api_pb2.RequestDebug(debug=[
                                                            debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                            debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                        ])
                                                    ))
                                                    dstate["nuke_arm_cheats_on"] = False
                                                # Restore starting TownHall HP/Shields if any prior main-base round chipped it
                                                heal_th: list[Any] = []
                                                for u in obs.raw_data.units:
                                                    if u.tag in dstate["orig_th_tags"]:
                                                        if float(u.health) < float(u.health_max) - 1.0:
                                                            heal_th.append(debug_pb2.DebugCommand(
                                                                unit_value=debug_pb2.DebugSetUnitValue(
                                                                    unit_value=debug_pb2.DebugSetUnitValue.Life,
                                                                    value=float(u.health_max),
                                                                    unit_tag=u.tag,
                                                                )
                                                            ))
                                                        if float(getattr(u, "shield_max", 0.0)) > 0.0 and float(u.shield) < float(u.shield_max) - 1.0:
                                                            heal_th.append(debug_pb2.DebugCommand(
                                                                unit_value=debug_pb2.DebugSetUnitValue(
                                                                    unit_value=debug_pb2.DebugSetUnitValue.Shields,
                                                                    value=float(u.shield_max),
                                                                    unit_tag=u.tag,
                                                                )
                                                            ))
                                                if heal_th:
                                                    await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=heal_th)))
                                                _advance_pipeline("clearing", scen, gl, obs)

                                    elif dstate["phase"] == "upgrade_spawn":
                                        scen = scenarios[dstate["scen_idx"]]
                                        all_need_p1 = [u for u in scen.p1_upgrades if u not in dstate["p1_done_upgrades"]]
                                        all_need_p2 = [u for u in scen.p2_upgrades if u not in dstate["p2_done_upgrades"]]

                                        def _ready_upgrade_wave(need: list[str], done: set[str]) -> list[str]:
                                            wave: list[str] = []
                                            for u in need:
                                                req_u = UPGRADE_PREREQ_UPGRADES.get(u)
                                                if req_u is not None and req_u not in done:
                                                    continue
                                                wave.append(u)
                                            return wave or need[:1]

                                        need_p1 = _ready_upgrade_wave(all_need_p1, dstate["p1_done_upgrades"]) if all_need_p1 else []
                                        need_p2 = _ready_upgrade_wave(all_need_p2, dstate["p2_done_upgrades"]) if all_need_p2 else []
                                        an: MapTerrainAnalyzer | None = dstate["analyzer"]
                                        open_site = an.sites["open"] if an is not None else ArenaSite("open", 88.0, 88.0)
                                        dbg_u: list[Any] = []
                                        # Enable ONLY fast_build + free (NO tech_tree!) so upgrades stay 100% selective per player!
                                        if not dstate["cheats_enabled_p1"]:
                                            dbg_u.extend([
                                                debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                            ])
                                            dstate["cheats_enabled_p1"] = True

                                        def _queue_owner_bldgs(
                                            owner: int,
                                            upgs: list[str],
                                        ) -> tuple[list[tuple[str, int, int, float, float]], list[tuple[int, int, int, float, float]]]:
                                            pending_u: list[tuple[str, int, int, float, float]] = []
                                            pending_a: list[tuple[int, int, int, float, float]] = []
                                            if not upgs:
                                                return pending_u, pending_a
                                            base_pos = (
                                                dstate["p1_orig_th_pos"] if owner == 1 else dstate["p2_orig_th_pos"]
                                            ) or (open_site.cx, open_site.cy)
                                            def _upg_spec_for_map(unm_k: str) -> tuple[str, int, int, bool, tuple[int, int] | None, int | None]:
                                                if unm_k == "AdvancedBallistics" and "acropolis" in str(args.map).lower():
                                                    return ("Terran", 41, 805, False, (28, 487), 30)
                                                spec = UPGRADE_SPECS[unm_k]
                                                if unm_k == "InterferenceMatrix":
                                                    _, command = dstate["research_catalog"].get(unm_k, (0, 0))
                                                    if command:
                                                        return (*spec[:2], command, *spec[3:])
                                                return spec

                                            # Determine unique prereqs needed for this owner
                                            prereqs: list[int] = []
                                            for unm in upgs:
                                                pr = _upg_spec_for_map(unm)[5]
                                                if pr is not None and pr not in prereqs:
                                                    prereqs.append(pr)
                                            need_addon_cnt = sum(1 for u in upgs if _upg_spec_for_map(u)[4] is not None)
                                            need_plain_cnt = len(prereqs) + sum(
                                                1 for u in upgs
                                                if _upg_spec_for_map(u)[4] is None
                                                and not (_upg_spec_for_map(u)[1] == 86 and ((owner == 1 and our_race == "Zerg") or (owner == 2 and enemy_race == "Zerg")))
                                            )
                                            avoid_pts = [(open_site.cx, open_site.cy)]
                                            avoid_th = list(dstate["orig_th_positions"])
                                            addon_spots = (
                                                an.find_buildable_spots(
                                                    base_pos[0], base_pos[1], need_addon_cnt,
                                                    avoid=avoid_pts, with_addon=True, min_spacing=6.5,
                                                    avoid_large=avoid_th, large_radius=12.0,
                                                )
                                                if (an is not None and need_addon_cnt > 0) else []
                                            )
                                            avoid_pts2 = avoid_pts + addon_spots
                                            plain_spots = (
                                                an.find_buildable_spots(
                                                    base_pos[0], base_pos[1], need_plain_cnt,
                                                    avoid=avoid_pts2, with_addon=False, min_spacing=5.5,
                                                    avoid_large=avoid_th, large_radius=12.0,
                                                )
                                                if (an is not None and need_plain_cnt > 0) else []
                                            )
                                            ai, pi = 0, 0
                                            for pr_uid in prereqs:
                                                px, py = plain_spots[pi] if pi < len(plain_spots) else (base_pos[0] + 6.0, base_pos[1])
                                                pi += 1
                                                if any(UPGRADE_SPECS[u][3] for u in upgs if UPGRADE_SPECS[u][5] == pr_uid):
                                                    py_x, py_y = (
                                                        an.snap_buildable_footprint(px, py - 3.0, 2, avoid=[(px, py, 2.6)])
                                                        if an is not None else (px, py - 3.0)
                                                    )
                                                    dbg_u.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=60, owner=owner,
                                                            pos=common_pb2.Point2D(x=py_x, y=py_y), quantity=1,
                                                        )
                                                    ))
                                                dbg_u.append(debug_pb2.DebugCommand(
                                                    create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=pr_uid, owner=owner,
                                                        pos=common_pb2.Point2D(x=px, y=py), quantity=1,
                                                    )
                                                ))
                                            for unm in upgs:
                                                _ur, bldg_uid, ab_id, needs_pyl, addon_info, _pr = _upg_spec_for_map(unm)
                                                if bldg_uid == 86 and ((owner == 1 and our_race == "Zerg") or (owner == 2 and enemy_race == "Zerg")):
                                                    pending_u.append((unm, 86, ab_id, base_pos[0], base_pos[1]))
                                                    continue
                                                if addon_info is not None:
                                                    parent_uid, addon_ab = addon_info
                                                    bx, by = addon_spots[ai] if ai < len(addon_spots) else (base_pos[0] + 8.0, base_pos[1])
                                                    ai += 1
                                                    dbg_u.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=parent_uid, owner=owner,
                                                            pos=common_pb2.Point2D(x=bx, y=by), quantity=1,
                                                        )
                                                    ))
                                                    pending_a.append((parent_uid, addon_ab, bldg_uid, bx, by))
                                                    pending_u.append((unm, bldg_uid, ab_id, bx + 2.5, by - 0.5))
                                                else:
                                                    bx, by = plain_spots[pi] if pi < len(plain_spots) else (base_pos[0] + 8.0, base_pos[1])
                                                    pi += 1
                                                    if needs_pyl:
                                                        py_x, py_y = (
                                                            an.snap_buildable_footprint(bx, by - 3.0, 2, avoid=[(bx, by, 2.6)])
                                                            if an is not None else (bx, by - 3.0)
                                                        )
                                                        dbg_u.append(debug_pb2.DebugCommand(
                                                            create_unit=debug_pb2.DebugCreateUnit(
                                                                unit_type=60, owner=owner,
                                                                pos=common_pb2.Point2D(x=py_x, y=py_y), quantity=1,
                                                            )
                                                        ))
                                                    dbg_u.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=bldg_uid, owner=owner,
                                                            pos=common_pb2.Point2D(x=bx, y=by), quantity=1,
                                                        )
                                                    ))
                                                    pending_u.append((unm, bldg_uid, ab_id, bx, by))
                                            return pending_u, pending_a

                                        p1_u, p1_a = _queue_owner_bldgs(1, need_p1)
                                        p2_u, p2_a = _queue_owner_bldgs(2, need_p2)
                                        dstate["p1_pending_upgrades"] = p1_u
                                        dstate["p2_pending_upgrades"] = p2_u
                                        dstate["p1_pending_addons"] = p1_a
                                        dstate["p2_pending_addons"] = p2_a
                                        dstate["p1_upg_busy"] = bool(p1_u)
                                        dstate["p2_upg_busy"] = bool(p2_u)
                                        if dbg_u:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_u)))
                                        dstate["phase"] = "upgrade_addons" if (p1_a or p2_a) else "upgrade_issue"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "upgrade_addons" and gl >= dstate["phase_start_loop"] + 4:
                                        if not dstate["p1_addons_issued"]:
                                            if not dstate["p1_pending_addons"]:
                                                dstate["p1_addons_issued"] = True
                                                dstate["p1_addons_ready"] = True
                                            else:
                                                acts_a1: list[Any] = []
                                                used_a1: set[int] = set()
                                                for p_uid, a_ab, _a_uid, bx, by in dstate["p1_pending_addons"]:
                                                    cands = [u for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == p_uid and u.tag not in used_a1 and u.build_progress >= 0.99]
                                                    if cands:
                                                        b = min(cands, key=lambda u: math.hypot(u.pos.x - bx, u.pos.y - by))
                                                        used_a1.add(b.tag)
                                                        acts_a1.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(ability_id=a_ab, unit_tags=[b.tag]))))
                                                if acts_a1 and (len(acts_a1) >= len(dstate["p1_pending_addons"]) or gl >= dstate["phase_start_loop"] + 20):
                                                    await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_a1)))
                                                    dstate["p1_addons_issued"] = True
                                        if dstate["p1_addons_issued"] and not dstate["p1_addons_ready"]:
                                            need_c1: dict[int, int] = {}
                                            for _pu, _aa, a_uid, _, _ in dstate["p1_pending_addons"]:
                                                need_c1[a_uid] = need_c1.get(a_uid, 0) + 1
                                            if all(
                                                sum(1 for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == au and u.build_progress >= 0.99) >= cnt
                                                for au, cnt in need_c1.items()
                                            ):
                                                dstate["p1_addons_ready"] = True
                                        if (dstate["p1_addons_ready"] and dstate["p2_addons_ready"]) or gl >= dstate["phase_start_loop"] + 80:
                                            dstate["phase"] = "upgrade_issue"
                                            dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "upgrade_issue" and gl >= dstate["phase_start_loop"] + 4:
                                        if not dstate["p1_upg_issued"]:
                                            if not dstate["p1_pending_upgrades"]:
                                                dstate["p1_upg_issued"] = True
                                            else:
                                                rem_p1 = [it for it in dstate["p1_pending_upgrades"] if it[0] not in dstate["p1_accepted_upgrades"]]
                                                if not rem_p1:
                                                    dstate["p1_upg_issued"] = True
                                                else:
                                                    ok1, acc1 = await _issue_owner_upgrades(sc2_ws, obs, rem_p1)
                                                    dstate["p1_accepted_upgrades"].update(acc1)
                                                    if ok1 or len(dstate["p1_accepted_upgrades"]) >= len(dstate["p1_pending_upgrades"]) or gl >= dstate["phase_start_loop"] + 20:
                                                        dstate["p1_upg_issued"] = True
                                        if dstate["p1_upg_issued"] and (dstate["p2_upg_issued"] or gl >= dstate["phase_start_loop"] + 24):
                                            dstate["phase"] = "upgrade_wait"
                                            dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "upgrade_wait" and gl >= dstate["phase_start_loop"] + 12:
                                        p1_uids = {b for _, b, _, _, _ in dstate["p1_pending_upgrades"]}
                                        dstate["p1_upg_busy"] = bool(p1_uids) and any(
                                            u.alliance == 1 and u.unit_type in p1_uids and len(u.orders) > 0
                                            for u in obs.raw_data.units
                                        )
                                        if (not dstate["p1_upg_busy"] and not dstate["p2_upg_busy"]) or gl >= dstate["phase_start_loop"] + 360:
                                            dstate["upg_wave_attempts"] += 1
                                            # Mark accepted upgrades done (or all pending after max retry waves to avoid deadlock)
                                            force_mark = dstate["upg_wave_attempts"] >= 6
                                            for unm, _, _, _, _ in dstate["p1_pending_upgrades"]:
                                                if force_mark or unm in dstate["p1_accepted_upgrades"]:
                                                    dstate["p1_done_upgrades"].add(unm)
                                            for unm, _, _, _, _ in dstate["p2_pending_upgrades"]:
                                                if force_mark or unm in dstate["p2_accepted_upgrades"]:
                                                    dstate["p2_done_upgrades"].add(unm)
                                            # Include rival research sites that P1 cannot see.
                                            defer_broodling_cleanup(dstate, gl, (
                                                building for owner in ("p1", "p2")
                                                for _, building, *_ in dstate[f"{owner}_pending_upgrades"]
                                            ))
                                            dstate["p1_pending_upgrades"] = []
                                            dstate["p2_pending_upgrades"] = []
                                            dstate["p1_accepted_upgrades"] = set()
                                            dstate["p2_accepted_upgrades"] = set()
                                            dstate["p1_pending_addons"] = []
                                            dstate["p2_pending_addons"] = []
                                            kill_tmp = [
                                                u.tag for u in obs.raw_data.units
                                                if u.alliance in (1, 4) and u.tag not in dstate["orig_th_tags"]
                                                and not (dstate["p2_orig_th_tag"] is None and u.unit_type in TOWNHALL_IDS)
                                            ]
                                            dbg_done: list[Any] = []
                                            if kill_tmp:
                                                dbg_done.append(debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=kill_tmp)))
                                            if dstate["cheats_enabled_p1"]:
                                                dbg_done.extend([
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                ])
                                                dstate["cheats_enabled_p1"] = False
                                            if dbg_done:
                                                await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_done)))
                                            dstate["p2_clear_ok"] = False
                                            dstate["phase"] = "clearing"
                                            dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "preload_spawn" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dstate["arena_cx"], dstate["arena_cy"] = site.cx, site.cy
                                        site_ov = site if (scen.use_main_base or scen.use_p2_main_base or scen.breach_anchor) else None
                                        dbg_pl: list[Any] = []
                                        pl_structs: list[tuple[float, float, float]] = (
                                            [(site.cx, site.cy, 3.2)]
                                            if (scen.use_main_base or scen.use_p2_main_base)
                                            else []
                                        )
                                        for owner_pl, lt_list in ((1, scen.p1_loaded_transports), (2, scen.p2_loaded_transports)):
                                            for lt in lt_list:
                                                t_name = lt["transport"]
                                                t_uid = UNIT_IDS[t_name]
                                                lt_at_home = bool(lt.get("at_home")) and owner_pl == 1 and dstate.get("p1_main_mineral_site") is not None
                                                lt_site_ov = dstate["p1_main_mineral_site"] if lt_at_home else site_ov
                                                if lt_at_home:
                                                    p1_home_s = dstate["p1_main_mineral_site"]
                                                    pl_structs.append((p1_home_s.cx, p1_home_s.cy, 3.8))
                                                tx0, ty0 = (
                                                    an.resolve_spawn_point(scen, t_name, lt["dx"], lt["dy"], site_override=lt_site_ov)
                                                    if an is not None else (site.cx + lt["dx"], site.cy + lt["dy"])
                                                )
                                                if t_uid in STRUCTURE_IDS:
                                                    fp = STRUCTURE_FOOTPRINTS.get(t_uid, 3)
                                                    tx, ty = (
                                                        an.snap_buildable_footprint(tx0, ty0, fp, avoid=pl_structs)
                                                        if an is not None else (tx0, ty0)
                                                    )
                                                    pl_structs.append((tx, ty, 3.0))
                                                else:
                                                    tx, ty = tx0, ty0
                                                dbg_pl.append(debug_pb2.DebugCommand(
                                                    create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=t_uid, owner=owner_pl,
                                                        pos=common_pb2.Point2D(x=tx, y=ty), quantity=1,
                                                    )
                                                ))
                                                # Spawn cargo directly beneath/adjacent to transport on pathable ground
                                                c_gx, c_gy = (
                                                    an.snap_pathable(tx + (2.4 if t_uid in STRUCTURE_IDS else 0.0), ty, max_rad=5)
                                                    if an is not None else (tx, ty)
                                                )
                                                for cu_name, cu_cnt in lt["cargo"]:
                                                    dbg_pl.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=UNIT_IDS[cu_name], owner=owner_pl,
                                                            pos=common_pb2.Point2D(x=c_gx, y=c_gy), quantity=cu_cnt,
                                                        )
                                                    ))
                                        if dbg_pl:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_pl)))
                                        dstate["phase"] = "preload_wait"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "preload_wait" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        if not scen.p1_loaded_transports:
                                            dstate["p1_preload_ready"] = True
                                        elif not dstate["p1_preload_ready"] and gl >= dstate["p1_preload_last_loop"] + 4:
                                            dstate["p1_preload_last_loop"] = int(gl)
                                            dstate["p1_preload_ready"] = await _issue_preload_cmds(sc2_ws, obs, scen.p1_loaded_transports)
                                        if (dstate["p1_preload_ready"] and dstate["p2_preload_ready"]) or gl >= dstate["phase_start_loop"] + 48:
                                            _advance_pipeline("preload", scen, gl, obs)

                                    elif dstate["phase"] == "pre_setup_spawn" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dstate["arena_cx"], dstate["arena_cy"] = site.cx, site.cy
                                        dstate["p1_starter_bldg_tags"] = set()
                                        dstate["pre_setup_instant_positions"] = {}
                                        dstate["pre_setup_temp_worker_tags"] = set()
                                        dstate["pre_setup_claimed_geysers"] = set()
                                        dstate["pre_setup_info"] = []
                                        placed_ps: list[tuple[float, float, float]] = [(site.cx, site.cy, 3.6)]
                                        for u_env in obs.raw_data.units:
                                            if u_env.unit_type in MINERAL_IDS or u_env.unit_type in GEYSER_IDS:
                                                if math.hypot(float(u_env.pos.x) - site.cx, float(u_env.pos.y) - site.cy) <= 13.0:
                                                    placed_ps.append((float(u_env.pos.x), float(u_env.pos.y), 2.5))

                                        dbg_ps: list[Any] = []
                                        inprog_list: list[dict[str, Any]] = []
                                        for sb in scen.p1_starter_buildings:
                                            bname = sb["unit"]
                                            bspec = STARTER_BUILDING_SPECS[bname]
                                            prog = float(sb.get("progress", 1.0))
                                            halted = bool(sb.get("halted", False))
                                            on_geyser = bool(sb.get("on_geyser", bspec["on_geyser"]))
                                            if prog >= 0.99 and not on_geyser:
                                                fp = int(bspec["footprint"])
                                                if bspec["needs_pylon"] and "pylon" in dstate["pre_setup_instant_positions"]:
                                                    py_x, py_y = dstate["pre_setup_instant_positions"]["pylon"]
                                                    sx0, sy0 = py_x + 3.0 * site.ux, py_y + 3.0 * site.uy
                                                else:
                                                    sx0, sy0 = (
                                                        an.site_offset_world(site, float(sb["dx"]), float(sb["dy"]))
                                                        if an is not None else (site.cx + float(sb["dx"]), site.cy + float(sb["dy"]))
                                                    )
                                                creep_im = getattr(getattr(obs.raw_data, "map_state", None), "creep", None) if bspec["needs_creep"] else None
                                                sx, sy = (
                                                    an.snap_buildable_footprint(sx0, sy0, fp, avoid=placed_ps, creep_img=creep_im)
                                                    if an is not None else (sx0, sy0)
                                                )
                                                placed_ps.append((sx, sy, 3.0 if fp >= 3 else 2.4))
                                                dstate["pre_setup_instant_positions"][bname] = (sx, sy)
                                                dbg_ps.append(debug_pb2.DebugCommand(
                                                    create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=int(bspec["unit_id"]),
                                                        owner=1,
                                                        pos=common_pb2.Point2D(x=sx, y=sy),
                                                        quantity=1,
                                                    )
                                                ))
                                                dstate["pre_setup_info"].append({
                                                    "unit": bname, "mode": "instant", "target_progress": 1.0,
                                                    "actual_progress": 1.0, "halted": False,
                                                })
                                            else:
                                                b_loops = int(bspec["build_loops"])
                                                est_bank = 65 if (scen.p1_minerals > 50 and not halted) else 0
                                                adj_loops = max(24, int(round(b_loops * prog)) - est_bank)
                                                adj_prog = max(0.04, min(0.95, adj_loops / float(b_loops)))
                                                inprog_list.append({
                                                    "unit": bname,
                                                    "unit_id": int(bspec["unit_id"]),
                                                    "footprint": int(bspec["footprint"]),
                                                    "build_ability": int(bspec["build_ability"]),
                                                    "builder_uid": int(bspec["builder_uid"]),
                                                    "needs_pylon": bool(bspec["needs_pylon"]),
                                                    "needs_creep": bool(bspec["needs_creep"]),
                                                    "on_geyser": on_geyser,
                                                    "dx": float(sb["dx"]),
                                                    "dy": float(sb["dy"]),
                                                    "target_progress": prog,
                                                    "adj_target_loops": adj_loops,
                                                    "adj_target_prog": adj_prog,
                                                    "halted": halted,
                                                    "state": "pending",
                                                    "target_pos": None,
                                                    "target_tag": None,
                                                    "bldg_tag": None,
                                                    "spawn_loop": -1,
                                                    "last_cmd_loop": -100,
                                                    "actual_progress": 0.0,
                                                })
                                        max_adj = max((it["adj_target_loops"] for it in inprog_list), default=0)
                                        for it in inprog_list:
                                            it["start_offset"] = max(0, max_adj - it["adj_target_loops"])
                                        dstate["pre_setup_placed"] = placed_ps
                                        dstate["pre_setup_inprog"] = inprog_list
                                        dstate["pre_setup_max_loops"] = max_adj
                                        if dbg_ps:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_ps)))
                                        dstate["phase"] = "pre_setup_wait"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "pre_setup_wait" and gl >= dstate["phase_start_loop"] + 6:
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        for u_st in obs.raw_data.units:
                                            if u_st.alliance == 1 and u_st.tag not in dstate["orig_th_tags"] and u_st.unit_type in STARTER_BUILDING_UIDS:
                                                dstate["p1_starter_bldg_tags"].add(u_st.tag)
                                        inprog = dstate["pre_setup_inprog"]
                                        if not inprog:
                                            _advance_pipeline("pre_setup", scen, gl, obs)
                                        else:
                                            any_need_free = any(it["state"] in ("pending", "worker_spawned") for it in inprog)
                                            if any_need_free and not dstate["pre_setup_free_on"]:
                                                await rpc(sc2_ws, sc2api_pb2.Request(
                                                    debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(game_state=debug_pb2.free)])
                                                ))
                                                dstate["pre_setup_free_on"] = True
                                            elif not any_need_free and dstate["pre_setup_free_on"]:
                                                await rpc(sc2_ws, sc2api_pb2.Request(
                                                    debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(game_state=debug_pb2.free)])
                                                ))
                                                dstate["pre_setup_free_on"] = False

                                            elapsed_ps = gl - (dstate["phase_start_loop"] + 6)
                                            dbg_step: list[Any] = []
                                            acts_step: list[Any] = []
                                            kill_w_step: list[int] = []

                                            for it in inprog:
                                                st = it["state"]
                                                if st == "pending" and elapsed_ps >= it["start_offset"]:
                                                    if it["on_geyser"]:
                                                        g_cands = [
                                                            u_g for u_g in obs.raw_data.units
                                                            if u_g.unit_type in GEYSER_IDS and u_g.alliance == 3
                                                            and u_g.tag not in dstate["pre_setup_claimed_geysers"]
                                                            and math.hypot(float(u_g.pos.x) - site.cx, float(u_g.pos.y) - site.cy) <= 14.0
                                                        ]
                                                        if not g_cands:
                                                            it["state"] = "fallback"
                                                            continue
                                                        g_best = min(g_cands, key=lambda u_g: math.hypot(float(u_g.pos.x) - site.cx, float(u_g.pos.y) - site.cy))
                                                        dstate["pre_setup_claimed_geysers"].add(g_best.tag)
                                                        it["target_tag"] = int(g_best.tag)
                                                        tx, ty = float(g_best.pos.x), float(g_best.pos.y)
                                                        it["target_pos"] = (tx, ty)
                                                    else:
                                                        fp = int(it["footprint"])
                                                        if it["needs_pylon"] and "pylon" in dstate["pre_setup_instant_positions"]:
                                                            py_x, py_y = dstate["pre_setup_instant_positions"]["pylon"]
                                                            sx0, sy0 = py_x + 3.0 * site.ux, py_y + 3.0 * site.uy
                                                            tx, ty = (
                                                                an.snap_buildable_footprint(sx0, sy0, fp, avoid=dstate["pre_setup_placed"], max_rad=5)
                                                                if an is not None else (sx0, sy0)
                                                            )
                                                        else:
                                                            sx0, sy0 = (
                                                                an.site_offset_world(site, it["dx"], it["dy"])
                                                                if an is not None else (site.cx + it["dx"], site.cy + it["dy"])
                                                            )
                                                            creep_im = getattr(getattr(obs.raw_data, "map_state", None), "creep", None) if it["needs_creep"] else None
                                                            tx, ty = (
                                                                an.snap_buildable_footprint(sx0, sy0, fp, avoid=dstate["pre_setup_placed"], max_rad=10, creep_img=creep_im)
                                                                if an is not None else (sx0, sy0)
                                                            )
                                                        dstate["pre_setup_placed"].append((tx, ty, 3.0 if fp >= 3 else 2.4))
                                                        it["target_pos"] = (tx, ty)
                                                    wx0, wy0 = (
                                                        an.snap_pathable(tx - 2.2 * site.ux, ty - 2.2 * site.uy, max_rad=4)
                                                        if an is not None else (tx - 2.2, ty)
                                                    )
                                                    dbg_step.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=int(it["builder_uid"]),
                                                            owner=1,
                                                            pos=common_pb2.Point2D(x=wx0, y=wy0),
                                                            quantity=1,
                                                        )
                                                    ))
                                                    it["state"] = "worker_spawned"
                                                    it["spawn_loop"] = int(gl)

                                                elif st == "worker_spawned":
                                                    tx, ty = it["target_pos"]
                                                    found_b = [
                                                        u_b for u_b in obs.raw_data.units
                                                        if u_b.alliance == 1 and u_b.unit_type == it["unit_id"]
                                                        and u_b.tag not in dstate["p1_starter_bldg_tags"]
                                                        and math.hypot(float(u_b.pos.x) - tx, float(u_b.pos.y) - ty) <= 4.5
                                                    ]
                                                    if found_b:
                                                        b_u = min(found_b, key=lambda u_b: math.hypot(float(u_b.pos.x) - tx, float(u_b.pos.y) - ty))
                                                        it["state"] = "building"
                                                        it["bldg_tag"] = int(b_u.tag)
                                                        dstate["p1_starter_bldg_tags"].add(int(b_u.tag))
                                                    elif gl >= it["spawn_loop"] + 88:
                                                        it["state"] = "fallback"
                                                    elif gl >= it["last_cmd_loop"] + 8:
                                                        w_cands = [
                                                            u_w for u_w in obs.raw_data.units
                                                            if u_w.alliance == 1 and u_w.unit_type == it["builder_uid"]
                                                            and math.hypot(float(u_w.pos.x) - tx, float(u_w.pos.y) - ty) <= 10.0
                                                        ]
                                                        if w_cands:
                                                            bw = min(w_cands, key=lambda u_w: math.hypot(float(u_w.pos.x) - tx, float(u_w.pos.y) - ty))
                                                            dstate["pre_setup_temp_worker_tags"].add(int(bw.tag))
                                                            if it["target_tag"] is not None:
                                                                ucmd = raw_pb2.ActionRawUnitCommand(
                                                                    ability_id=int(it["build_ability"]),
                                                                    target_unit_tag=int(it["target_tag"]),
                                                                    unit_tags=[bw.tag],
                                                                )
                                                            else:
                                                                ucmd = raw_pb2.ActionRawUnitCommand(
                                                                    ability_id=int(it["build_ability"]),
                                                                    target_world_space_pos=common_pb2.Point2D(x=tx, y=ty),
                                                                    unit_tags=[bw.tag],
                                                                )
                                                            acts_step.append(sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=ucmd)))
                                                            it["last_cmd_loop"] = int(gl)

                                                elif st == "building":
                                                    b_tag = it["bldg_tag"]
                                                    b_matches = [u_b for u_b in obs.raw_data.units if u_b.tag == b_tag]
                                                    if not b_matches:
                                                        it["state"] = "fallback"
                                                    else:
                                                        b_u = b_matches[0]
                                                        it["actual_progress"] = round(float(b_u.build_progress), 3)
                                                        if float(b_u.build_progress) >= float(it["adj_target_prog"]) - 0.015:
                                                            it["state"] = "ready"
                                                            if it["halted"]:
                                                                # Kill the building SCV right at target progress -> genuine halted Terran building!
                                                                for u_w in obs.raw_data.units:
                                                                    if u_w.alliance == 1 and u_w.unit_type == it["builder_uid"] and math.hypot(float(u_w.pos.x) - float(b_u.pos.x), float(u_w.pos.y) - float(b_u.pos.y)) <= 5.5:
                                                                        kill_w_step.append(int(u_w.tag))

                                            if kill_w_step:
                                                dbg_step.append(debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=sorted(set(kill_w_step)))))
                                            if dbg_step:
                                                await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_step)))
                                            if acts_step:
                                                await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_step)))

                                            all_done_ps = all(it["state"] in ("ready", "fallback") for it in inprog)
                                            timed_out_ps = elapsed_ps >= int(dstate["pre_setup_max_loops"]) + 160
                                            if all_done_ps or timed_out_ps:
                                                dbg_fin: list[Any] = []
                                                stray_ws = [
                                                    u_w.tag for u_w in obs.raw_data.units
                                                    if u_w.alliance == 1 and u_w.unit_type in WORKER_IDS
                                                ]
                                                if stray_ws:
                                                    dbg_fin.append(debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=stray_ws)))
                                                if dstate["pre_setup_free_on"]:
                                                    dbg_fin.append(debug_pb2.DebugCommand(game_state=debug_pb2.free))
                                                    dstate["pre_setup_free_on"] = False
                                                for it in inprog:
                                                    mode_lbl = it["state"]
                                                    if it["state"] != "ready" and not it["on_geyser"] and it["bldg_tag"] is None:
                                                        tx, ty = it["target_pos"] or (site.cx + it["dx"], site.cy + it["dy"])
                                                        dbg_fin.append(debug_pb2.DebugCommand(
                                                            create_unit=debug_pb2.DebugCreateUnit(
                                                                unit_type=int(it["unit_id"]),
                                                                owner=1,
                                                                pos=common_pb2.Point2D(x=tx, y=ty),
                                                                quantity=1,
                                                            )
                                                        ))
                                                        mode_lbl = "fallback_debug_create"
                                                        it["actual_progress"] = 1.0
                                                    dstate["pre_setup_info"].append({
                                                        "unit": it["unit"],
                                                        "mode": mode_lbl,
                                                        "target_progress": it["target_progress"],
                                                        "actual_progress": it["actual_progress"],
                                                        "halted": it["halted"],
                                                    })
                                                if dbg_fin:
                                                    await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_fin)))
                                                _advance_pipeline("pre_setup", scen, gl, obs)

                                    elif dstate["phase"] == "pre_bank_spawn" and gl >= dstate["phase_start_loop"] + 4:
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dstate["arena_cx"], dstate["arena_cy"] = site.cx, site.cy
                                        cur_m = int(getattr(obs.player_common, "minerals", 50))
                                        need_m = max(0, int(scen.p1_minerals) - cur_m)
                                        if need_m <= 0:
                                            _advance_pipeline("pre_bank", scen, gl, obs)
                                        else:
                                            n_miners = min(14, max(1, (need_m + 4) // 5))
                                            w_uid = RACE_WORKER_IDS.get(scen.our_race, 45)
                                            bank_site = (
                                                build_site_from_mineral_positions(
                                                    dstate["p1_orig_th_pos"],
                                                    dstate["p1_main_mineral_positions"],
                                                )
                                                if dstate.get("p1_orig_th_pos") is not None
                                                else site
                                            )
                                            mx0, my0 = (
                                                an.site_offset_world(bank_site, -3.0, 0.0)
                                                if an is not None else (bank_site.cx - 3.0, bank_site.cy)
                                            )
                                            if an is not None:
                                                mx0, my0 = an.snap_pathable(mx0, my0, max_rad=4)
                                            await rpc(sc2_ws, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(debug=[
                                                    debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=w_uid,
                                                            owner=1,
                                                            pos=common_pb2.Point2D(x=mx0, y=my0),
                                                            quantity=n_miners,
                                                        )
                                                    )
                                                ])
                                            ))
                                            dstate["pre_bank_mine_issued"] = False
                                            dstate["phase"] = "pre_bank_wait"
                                            dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "pre_bank_wait" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        cur_m = int(getattr(obs.player_common, "minerals", 50))
                                        bank_ws = [
                                            u_w for u_w in obs.raw_data.units
                                            if u_w.alliance == 1 and u_w.unit_type in WORKER_IDS
                                        ]
                                        if not dstate["pre_bank_mine_issued"] and bank_ws and dstate["p1_main_mineral_tags"]:
                                            mtags_b = list(dstate["p1_main_mineral_tags"])
                                            # Prefer closest mineral patches to P1's main TownHall so trips complete quickly
                                            m_pos_map = {
                                                int(u_m.tag): (float(u_m.pos.x), float(u_m.pos.y))
                                                for u_m in obs.raw_data.units
                                                if int(u_m.tag) in set(mtags_b)
                                            }
                                            th_bx, th_by = dstate.get("p1_orig_th_pos") or (dstate["arena_cx"], dstate["arena_cy"])
                                            mtags_sorted = sorted(
                                                mtags_b,
                                                key=lambda mt: math.hypot(
                                                    m_pos_map.get(mt, (0.0, 0.0))[0] - th_bx,
                                                    m_pos_map.get(mt, (0.0, 0.0))[1] - th_by,
                                                ),
                                            )
                                            g_b_acts = [
                                                sc2api_pb2.Action(
                                                    action_raw=raw_pb2.ActionRaw(
                                                        unit_command=raw_pb2.ActionRawUnitCommand(
                                                            ability_id=3666,
                                                            target_unit_tag=mtags_sorted[i % len(mtags_sorted)],
                                                            unit_tags=[wu.tag],
                                                        )
                                                    )
                                                )
                                                for i, wu in enumerate(bank_ws)
                                            ]
                                            await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=g_b_acts)))
                                            dstate["pre_bank_mine_issued"] = True
                                        if cur_m >= int(scen.p1_minerals) or gl >= dstate["phase_start_loop"] + 380:
                                            if bank_ws:
                                                await rpc(sc2_ws, sc2api_pb2.Request(
                                                    debug=sc2api_pb2.RequestDebug(debug=[
                                                        debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=[u_w.tag for u_w in bank_ws]))
                                                    ])
                                                ))
                                            _advance_pipeline("pre_bank", scen, gl, obs)

                                    elif dstate["phase"] == "front_creep_spawn":
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        home = dstate["p1_main_mineral_site"] if worker_raid(scen) else None
                                        sites = concurrent_fight_sites(scen, an, home)
                                        dstate["concurrent_sites"] = sites
                                        tumors = [
                                            debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                unit_type=UNIT_IDS["creep-tumor-burrowed"], owner=owner,
                                                pos=common_pb2.Point2D(x=x, y=y), quantity=count,
                                            ))
                                            for owner, count, (x, y) in front_creep_tumors(scen, an, sites)
                                        ]
                                        await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=tumors)))
                                        dstate["warmup_spawned_creep_tumors"] = True
                                        dstate["phase"] = "front_creep_wait"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "front_creep_wait" and gl >= dstate["phase_start_loop"] + 48:
                                        scen = scenarios[dstate["scen_idx"]]
                                        _advance_pipeline("front_creep_warmup", scen, gl, obs)

                                    elif dstate["phase"] == "mine_warmup_spawn" and mining_spawn_due(
                                        scenarios[dstate["scen_idx"]], dstate["phase_start_loop"], gl, fixed_release
                                    ):
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dstate["arena_cx"], dstate["arena_cy"] = site.cx, site.cy
                                        site_ov = site if (scen.use_main_base or scen.use_p2_main_base or scen.breach_anchor) else None
                                        dstate["dual"] = (TwoBaseDefense.locate(
                                            an, obs, dstate["p1_orig_th_pos"], dstate["p1_main_mineral_positions"]
                                        ) if scen.p1_natural_units else None)
                                        dbg_wu: list[Any] = []
                                        if dstate["p1_orig_th_pos"] is not None:
                                            for uname, cnt, _dx, _dy in warmup_workers(scen):
                                                if UNIT_IDS[uname] in WORKER_IDS:
                                                    w_pts = compute_per_patch_worker_positions(
                                                        dstate["p1_main_mineral_positions"],
                                                        dstate["p1_orig_th_pos"],
                                                        cnt, mining_spawn_offset(scen),
                                                    )
                                                    for wx, wy in w_pts:
                                                        if an is not None:
                                                            wx, wy = an.snap_pathable(wx, wy, max_rad=3)
                                                        dbg_wu.append(debug_pb2.DebugCommand(
                                                            create_unit=debug_pb2.DebugCreateUnit(
                                                                unit_type=UNIT_IDS[uname], owner=1,
                                                                pos=common_pb2.Point2D(x=wx, y=wy), quantity=1,
                                                            )
                                                        ))
                                                    dstate["warmup_spawned_p1_workers"] = True
                                        if scen.use_p2_main_base and dstate["p2_orig_th_pos"] is not None:
                                            for uname, cnt, _dx, _dy in scen.p2_units:
                                                if UNIT_IDS[uname] in WORKER_IDS:
                                                    w_pts2 = compute_per_patch_worker_positions(
                                                        dstate["p2_main_mineral_positions"],
                                                        dstate["p2_orig_th_pos"],
                                                        cnt,
                                                    )
                                                    for wx, wy in w_pts2:
                                                        if an is not None:
                                                            wx, wy = an.snap_pathable(wx, wy, max_rad=3)
                                                        dbg_wu.append(debug_pb2.DebugCommand(
                                                            create_unit=debug_pb2.DebugCreateUnit(
                                                                unit_type=UNIT_IDS[uname], owner=2,
                                                                pos=common_pb2.Point2D(x=wx, y=wy), quantity=1,
                                                            )
                                                        ))
                                                    dstate["warmup_spawned_p2_workers"] = True
                                        dual = dstate["dual"]
                                        if fixed_release and dual is None:
                                            raise ValueError("Fixed release needs two located mineral lines")
                                        if dual:
                                            nx, ny = dual.centers["natural"]
                                            hall = {"Protoss": "nexus", "Terran": "command-center", "Zerg": "hatchery"}[scen.our_race]
                                            dbg_wu.append(debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                unit_type=UNIT_IDS[hall], owner=1, pos=common_pb2.Point2D(x=nx, y=ny), quantity=1,
                                            )))
                                            if scen.scout_depot:
                                                scout = dual.place_scout(an, obs.raw_data.units)
                                                if scout:
                                                    dbg_wu.append(debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=UNIT_IDS["supply-depot"], owner=1,
                                                        pos=common_pb2.Point2D(x=scout[0], y=scout[1]), quantity=1,
                                                    )))
                                            for name, count, *_ in scen.p1_natural_units:
                                                if UNIT_IDS[name] in WORKER_IDS:
                                                    for wx, wy in compute_per_patch_worker_positions(dual.patches["natural"], (nx, ny), count, mining_spawn_offset(scen)):
                                                        dbg_wu.append(debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=UNIT_IDS[name], owner=1, pos=common_pb2.Point2D(x=wx, y=wy), quantity=1,
                                                        )))
                                        for owner_ct, entries_ct in ((1, scen.p1_units), (2, scen.p2_units)):
                                            for uname, cnt, dx, dy in entries_ct:
                                                if uname == "creep-tumor-burrowed" and not scen.fights:
                                                    tx, ty = (
                                                        an.resolve_spawn_point(scen, uname, dx, dy, site_override=site_ov)
                                                        if an is not None else (site.cx + dx, site.cy + dy)
                                                    )
                                                    dbg_wu.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=UNIT_IDS[uname], owner=owner_ct,
                                                            pos=common_pb2.Point2D(x=tx, y=ty), quantity=cnt,
                                                        )
                                                    ))
                                                    dstate["warmup_spawned_creep_tumors"] = True
                                        if dbg_wu:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_wu)))
                                            dstate.pop("mining_dispatch", None)
                                            dstate["warmup_p1_mine_issued"] = False
                                            dstate["warmup_p2_mine_issued"] = False
                                            dstate["phase"] = "mine_warmup_wait"
                                            dstate["phase_start_loop"] = gl
                                        else:
                                            _advance_pipeline("mine_warmup", scen, gl, obs)

                                    elif dstate["phase"] == "mine_warmup_wait" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        if dstate["warmup_spawned_p1_workers"] and not dstate["warmup_p1_mine_issued"]:
                                            mtags1 = list(dstate["p1_main_mineral_tags"])
                                            p1_ws_wu = [
                                                u for u in obs.raw_data.units
                                                if u.display_type == 1 and u.alliance == 1
                                                and u.tag not in dstate["orig_th_tags"]
                                                and u.unit_type in WORKER_IDS
                                            ]
                                            dual = dstate.get("dual")
                                            if dual:
                                                ntags, npos = extract_main_mineral_info(obs.raw_data.units, dual.centers["natural"])
                                                natural_workers = [u for u in p1_ws_wu if dual.nearest(u) == "natural"]
                                                p1_ws_wu = [u for u in p1_ws_wu if dual.nearest(u) == "main"]
                                                if ntags and natural_workers:
                                                    nx, ny = dual.centers["natural"]
                                                    natural_workers = workers_in_spawn_order(natural_workers, npos, (nx, ny), mining_spawn_offset(scen))
                                                    gather = [sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(
                                                        unit_command=raw_pb2.ActionRawUnitCommand(
                                                            ability_id=3666, target_unit_tag=ntags[mineral_slot(i, len(ntags))], unit_tags=[u.tag],
                                                        )
                                                    )) for i, u in enumerate(natural_workers)]
                                                    dual.dispatch["natural"] = mining_dispatch(gl, natural_workers, gather)
                                                    await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=gather)))
                                            if p1_ws_wu and mtags1:
                                                th1_x, th1_y = dstate["p1_orig_th_pos"] or (dstate["arena_cx"], dstate["arena_cy"])
                                                p1_ws_wu = workers_in_spawn_order(p1_ws_wu, dstate["p1_main_mineral_positions"], (th1_x, th1_y), mining_spawn_offset(scen))
                                                g_wu1 = [
                                                    sc2api_pb2.Action(
                                                        action_raw=raw_pb2.ActionRaw(
                                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                                ability_id=3666,
                                                                target_unit_tag=mtags1[mineral_slot(i_w, len(mtags1))],
                                                                unit_tags=[wu.tag],
                                                            )
                                                        )
                                                    )
                                                    for i_w, wu in enumerate(p1_ws_wu)
                                                ]
                                                if dual:
                                                    dual.dispatch["main"] = mining_dispatch(gl, p1_ws_wu, g_wu1)
                                                if scen.paired_mining:
                                                    # Compare the positions and requested targets before movement.
                                                    # SC2 can move identical assignments differently by combat.
                                                    dstate["mining_dispatch"] = mining_dispatch(gl, p1_ws_wu, g_wu1)
                                                await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=g_wu1)))
                                                dstate["warmup_p1_mine_issued"] = True
                                        wu_loops = mining_warmup_loops(scen)
                                        if gl >= dstate["phase_start_loop"] + wu_loops:
                                            _advance_pipeline("mine_warmup", scen, gl, obs)

                                    elif dstate["phase"] == "nuke_arm_spawn" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dbg_nk: list[Any] = []
                                        if not dstate["nuke_arm_cheats_on"]:
                                            dbg_nk.extend([
                                                debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                            ])
                                            dstate["nuke_arm_cheats_on"] = True
                                        avoid_nk = [(site.cx, site.cy)]
                                        avoid_th_nk = list(dstate["orig_th_positions"])
                                        dstate["nuke_arm_temp_tags"] = set()
                                        for owner_nk, cnt_nk, base_pos_nk in (
                                            (1, scen.p1_pre_armed_nuke, dstate["p1_orig_th_pos"]),
                                            (2, scen.p2_pre_armed_nuke, dstate["p2_orig_th_pos"]),
                                        ):
                                            if cnt_nk <= 0:
                                                continue
                                            bp_nk = base_pos_nk or (site.cx, site.cy)
                                            spots_nk = (
                                                an.find_buildable_spots(
                                                    bp_nk[0], bp_nk[1], cnt_nk + 2,
                                                    avoid=avoid_nk, with_addon=False, min_spacing=5.5,
                                                    avoid_large=avoid_th_nk, large_radius=12.0,
                                                )
                                                if an is not None else []
                                            )
                                            for idx_nk in range(cnt_nk):
                                                nx_nk, ny_nk = (
                                                    spots_nk[idx_nk]
                                                    if idx_nk < len(spots_nk)
                                                    else (bp_nk[0] + 6.0 + 4.0 * idx_nk, bp_nk[1])
                                                )
                                                avoid_nk.append((nx_nk, ny_nk))
                                                dbg_nk.append(debug_pb2.DebugCommand(
                                                    create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=26, owner=owner_nk,
                                                        pos=common_pb2.Point2D(x=nx_nk, y=ny_nk), quantity=1,
                                                    )
                                                ))
                                            # Temporary Factory (27) + Barracks (21) satisfy ArmSiloWithNuke tech prereq
                                            for pr_off, pr_uid in enumerate((21, 27)):
                                                p_idx = cnt_nk + pr_off
                                                px_nk, py_nk = (
                                                    spots_nk[p_idx]
                                                    if p_idx < len(spots_nk)
                                                    else (bp_nk[0] + 6.0 + 4.0 * p_idx, bp_nk[1] + 4.0)
                                                )
                                                avoid_nk.append((px_nk, py_nk))
                                                dbg_nk.append(debug_pb2.DebugCommand(
                                                    create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=pr_uid, owner=owner_nk,
                                                        pos=common_pb2.Point2D(x=px_nk, y=py_nk), quantity=1,
                                                    )
                                                ))
                                        if dbg_nk:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_nk)))
                                        dstate["phase"] = "nuke_arm_wait"
                                        dstate["phase_start_loop"] = gl

                                    elif dstate["phase"] == "nuke_arm_wait" and gl >= dstate["phase_start_loop"] + 2:
                                        scen = scenarios[dstate["scen_idx"]]
                                        if scen.p1_pre_armed_nuke <= 0:
                                            dstate["nuke_arm_p1_ready"] = True
                                        else:
                                            p1_silos = [
                                                u for u in obs.raw_data.units
                                                if u.alliance == 1 and u.unit_type == 26 and u.build_progress >= 0.99
                                            ]
                                            for u_s in p1_silos:
                                                dstate["nuke_silo_tags"].add(u_s.tag)
                                            if not dstate["nuke_arm_p1_issued"] and (
                                                len(p1_silos) >= scen.p1_pre_armed_nuke
                                                or (p1_silos and gl >= dstate["phase_start_loop"] + 16)
                                            ):
                                                arm_a1 = [
                                                    sc2api_pb2.Action(
                                                        action_raw=raw_pb2.ActionRaw(
                                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                                ability_id=710,
                                                                unit_tags=[u_s.tag for u_s in p1_silos],
                                                            )
                                                        )
                                                    )
                                                ]
                                                arm_resp1 = await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=arm_a1)))
                                                res1 = list(arm_resp1.action.result)
                                                dstate["nuke_arm_p1_result"] = res1
                                                if res1 and all(r == 1 for r in res1):
                                                    dstate["nuke_arm_p1_issued"] = True
                                                    dstate["nuke_arm_p1_issue_loop"] = gl
                                                elif gl >= dstate["phase_start_loop"] + 20:
                                                    # Probe available abilities once on failure for clear diagnostics
                                                    q_ab = await rpc(sc2_ws, sc2api_pb2.Request(
                                                        query=query_pb2.RequestQuery(
                                                            abilities=[query_pb2.RequestQueryAvailableAbilities(unit_tag=u_s.tag) for u_s in p1_silos]
                                                        )
                                                    ))
                                                    dstate["nuke_arm_p1_avail"] = [[int(a.ability_id) for a in item.abilities] for item in q_ab.query.abilities]
                                                    dstate["nuke_arm_p1_issued"] = True
                                                    dstate["nuke_arm_p1_issue_loop"] = gl
                                            elif dstate["nuke_arm_p1_issued"] and gl >= dstate["nuke_arm_p1_issue_loop"] + 8:
                                                if not any(len(u_s.orders) > 0 for u_s in p1_silos):
                                                    dstate["nuke_arm_p1_ready"] = True
                                        if (dstate["nuke_arm_p1_ready"] and dstate["nuke_arm_p2_ready"]) or gl >= dstate["phase_start_loop"] + 80:
                                            dbg_nk_done: list[Any] = []
                                            tmp_prereq_tags = [
                                                u.tag for u in obs.raw_data.units
                                                if u.alliance in (1, 4) and u.unit_type in (21, 27)
                                                and u.tag not in dstate["orig_th_tags"]
                                            ]
                                            if tmp_prereq_tags:
                                                dbg_nk_done.append(debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=tmp_prereq_tags)))
                                            if dstate["nuke_arm_cheats_on"]:
                                                dbg_nk_done.extend([
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                ])
                                                dstate["nuke_arm_cheats_on"] = False
                                            if dbg_nk_done:
                                                await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_nk_done)))
                                            _advance_pipeline("nuke_arm", scen, gl, obs)

                                    elif dstate["phase"] == "spawning" and gl >= dstate["phase_start_loop"] + (4 if (scenarios[dstate["scen_idx"]].p1_starter_buildings or scenarios[dstate["scen_idx"]].p1_minerals > 0) else 2):
                                        scen = scenarios[dstate["scen_idx"]]
                                        an = dstate["analyzer"]
                                        site = _site_for_scen(scen)
                                        dstate["arena_cx"], dstate["arena_cy"] = site.cx, site.cy
                                        dstate["upg_wave_attempts"] = 0
                                        if dstate["pre_setup_free_on"]:
                                            await rpc(sc2_ws, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(game_state=debug_pb2.free)])
                                            ))
                                            dstate["pre_setup_free_on"] = False
                                        if scen.p1_starter_buildings:
                                            for u_sb in obs.raw_data.units:
                                                if u_sb.alliance == 1 and u_sb.tag not in dstate["orig_th_tags"] and u_sb.unit_type in STARTER_BUILDING_UIDS:
                                                    dstate["p1_starter_bldg_tags"].add(u_sb.tag)
                                        site_ov = site if (scen.use_main_base or scen.use_p2_main_base or scen.breach_anchor) else None
                                        dbg = []
                                        placed_structs: list[tuple[float, float, float]] = (
                                            [(site.cx, site.cy, 3.2)]
                                            if (scen.use_main_base or scen.use_p2_main_base)
                                            else []
                                        )

                                        def _spawn_side_entries(entries: list[tuple[str, int, float, float]], owner: int, site_ov: ArenaSite | None) -> None:
                                            # Ensure any Photon Cannon (`66`) has a powering Pylon (`60`) on that side!
                                            eff_entries = []
                                            for item in entries:
                                                uname_i = item[0]
                                                if owner == 1 and dstate["warmup_spawned_p1_workers"] and UNIT_IDS[uname_i] in WORKER_IDS:
                                                    continue
                                                if owner == 2 and dstate["warmup_spawned_p2_workers"] and UNIT_IDS[uname_i] in WORKER_IDS:
                                                    continue
                                                if dstate["warmup_spawned_creep_tumors"] and uname_i == "creep-tumor-burrowed":
                                                    continue
                                                eff_entries.append(item)
                                            has_cannon = [it for it in eff_entries if UNIT_IDS[it[0]] == 66]
                                            has_pylon = any(UNIT_IDS[it[0]] == 60 for it in eff_entries)
                                            if has_cannon and not has_pylon:
                                                c_dx, c_dy = has_cannon[0][2], has_cannon[0][3]
                                                eff_entries.append(("pylon", 1, c_dx + (1.5 if c_dx >= 0 else -1.5), c_dy))
                                            # Spawn static structures FIRST on exact buildable grid centers, then mobile units cleanly outside footprints!
                                            struct_items = [(u, c, dx, dy) for u, c, dx, dy in eff_entries if UNIT_IDS[u] in STRUCTURE_IDS]
                                            mobile_items = [(u, c, dx, dy) for u, c, dx, dy in eff_entries if UNIT_IDS[u] not in STRUCTURE_IDS]
                                            for uname, cnt, dx, dy in struct_items:
                                                uid = UNIT_IDS[uname]
                                                fp = STRUCTURE_FOOTPRINTS.get(uid, 2)
                                                use_p1_home_struct = bool(
                                                    owner == 1
                                                    and scen.use_p2_main_base
                                                    and dx >= 15.0
                                                    and dstate.get("p1_main_mineral_site") is not None
                                                )
                                                st_site_ov = dstate["p1_main_mineral_site"] if use_p1_home_struct else site_ov
                                                st_dx = (3.5 + (dx - 18.0)) if use_p1_home_struct else dx
                                                if use_p1_home_struct:
                                                    placed_structs.append((st_site_ov.cx, st_site_ov.cy, 3.8))
                                                sx0, sy0 = an.resolve_spawn_point(scen, uname, st_dx, dy, site_override=st_site_ov) if an is not None else (site.cx + st_dx, site.cy + dy)
                                                accepts = None
                                                if an is not None and owner == 1 and scen.turret_cover and uname == "missile-turret":
                                                    fly, _, ax, ay = scen.p2_units[0]
                                                    approach = an.resolve_spawn_point(scen, fly, ax, ay, site_override=site_ov)
                                                    patches = dstate["p1_main_mineral_positions"]

                                                    def accepts(x, y):
                                                        return turret_covers(scen.turret_cover, (x, y), [approach], patches)

                                                for _k in range(cnt):
                                                    sx, sy = (
                                                        # Preserve adjacent replay footprints. The review checks actual positions.
                                                        an.snap_buildable_footprint(sx0, sy0, fp, avoid=placed_structs, accepts=accepts)
                                                        if an is not None and not scen.p2_breach else (sx0, sy0)
                                                    )
                                                    placed_structs.append((sx, sy, 3.8 if fp >= 5 else 2.4))
                                                    dbg.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=uid, owner=owner,
                                                            pos=common_pb2.Point2D(x=sx, y=sy), quantity=1,
                                                        )
                                                    ))
                                            for uname, cnt, dx, dy in mobile_items:
                                                uid = UNIT_IDS[uname]
                                                sub_offsets = (
                                                    disperse_spawn_offsets(cnt, dx, dy)
                                                    if (scen.disperse_spawns and cnt > 1 and uid not in WORKER_IDS)
                                                    else [(dx, dy)]
                                                )
                                                per_qty = 1 if len(sub_offsets) > 1 else cnt
                                                for odx, ody in sub_offsets:
                                                    sx, sy = an.resolve_spawn_point(scen, uname, odx, ody, site_override=site_ov) if an is not None else (site.cx + odx, site.cy + ody)
                                                    if uid not in AIR_UNIT_IDS and placed_structs and not scen.p2_breach:
                                                        for stx, sty, st_rad in placed_structs:
                                                            min_clr = st_rad - 0.5
                                                            d_st = math.hypot(sx - stx, sy - sty)
                                                            if d_st < min_clr:
                                                                vx = (sx - stx) if d_st > 0.05 else (1.0 if odx >= 0 else -1.0)
                                                                vy = (sy - sty) if d_st > 0.05 else 0.0
                                                                vn = max(0.05, math.hypot(vx, vy))
                                                                sx = stx + (vx / vn) * (min_clr + 0.4)
                                                                sy = sty + (vy / vn) * (min_clr + 0.4)
                                                                if an is not None:
                                                                    sx, sy = an.snap_pathable(sx, sy, max_rad=4)
                                                    dbg.append(debug_pb2.DebugCommand(
                                                        create_unit=debug_pb2.DebugCreateUnit(
                                                            unit_type=uid, owner=owner,
                                                            pos=common_pb2.Point2D(x=sx, y=sy), quantity=per_qty,
                                                        )
                                                    ))

                                        dual = dstate.get("dual")
                                        if dual:
                                            natural = build_site_from_mineral_positions(dual.centers["natural"], dual.patches["natural"])
                                            placed_structs.append((natural.cx, natural.cy, 3.2))
                                            _spawn_side_entries(scen.p1_natural_units, 1, natural)
                                            _spawn_side_entries(scen.p2_natural_units, 2, natural)
                                        if scen.fights:
                                            home = dstate["p1_main_mineral_site"] if worker_raid(scen) else None
                                            sites = dstate.get("concurrent_sites") or concurrent_fight_sites(scen, an, home)
                                            dstate["concurrent_sites"] = sites
                                            dstate["concurrent"] = ConcurrentFights(scen, sites)
                                            for front, (_, own, enemy) in zip(sites, scen.fights):
                                                _spawn_side_entries(own, 1, front)
                                                _spawn_side_entries(enemy, 2, front)
                                        else:
                                            _spawn_side_entries(scen.p1_units, 1, site_ov)
                                            _spawn_side_entries(scen.p2_units, 2, site_ov)
                                        if scen.home_workers:
                                            if not dstate["p1_main_mineral_site"]:
                                                raise ValueError("no home mineral line for macro exercise")
                                            miners = home_worker_spawn(scen.fights, scen.our_race)
                                            _spawn_side_entries([miners], 1, dstate["p1_main_mineral_site"])
                                        if scen.p1_vespene > 0 and int(getattr(obs.player_common, "vespene", 0)) < int(scen.p1_vespene):
                                            if scen.p1_minerals > 0 and not scen.use_main_base:
                                                dbg.append(debug_pb2.DebugCommand(game_state=debug_pb2.all_resources))
                                            else:
                                                dbg.append(debug_pb2.DebugCommand(game_state=debug_pb2.gas))
                                        if dstate.get("show_map_active"):
                                            dbg.append(debug_pb2.DebugCommand(game_state=debug_pb2.show_map))
                                            dstate["show_map_active"] = False
                                        has_carriers = any(u == "carrier" for u, _, _, _ in (scen.p1_units + scen.p2_units))
                                        setup = stage_carrier_opening(scen, dbg, gl, args.step_size) if has_carriers else None
                                        if fixed_release:
                                            if gl != fixed_release.dispatch:
                                                raise ValueError(f"Missed fixed combat dispatch at {fixed_release.dispatch} (loop {gl})")
                                            setup = stage_combat(dbg, gl)
                                            setup.dispatch = fixed_release.dispatch
                                        elif (scen.replay_origin is not None and not has_carriers
                                                and args.step_size == 4
                                                and args.duel_seed is not None):
                                            setup = stage_combat(dbg, gl, replay=True)
                                        dstate["combat_setup"] = setup
                                        if dbg:
                                            await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg)))
                                        if setup and setup.dispatch is not None:
                                            dstate["phase"] = "combat_release"
                                        elif has_carriers and not scen.fights:
                                            dstate["carrier_fill_cheats_on"] = False
                                            dstate["carrier_fill_issued_p1"] = False
                                            dstate["carrier_fill_issued_p2"] = False
                                            dstate["phase"] = "carrier_fill"
                                        else:
                                            dstate["phase"] = "fighting"
                                        dstate["phase_start_loop"] = gl
                                        dstate["fight_start_loop"] = gl
                                        dstate["round_t0"] = time.monotonic()
                                        dstate["attack_cmds"] = 0
                                        dstate["move_cmds"] = 0
                                        dstate["spell_cmds"] = 0
                                        dstate["ability_counts"] = {}
                                        dstate["ability_accepted"] = {}
                                        dstate["ability_rejected"] = {}
                                        dstate["ability_reject_codes"] = {}
                                        dstate["focus"] = None
                                        dstate["order_evidence"] = OrderEvidence()
                                        dstate["p2_attack_cmds"] = 0
                                        dstate["p2_move_cmds"] = 0
                                        dstate["p2_spell_cmds"] = 0
                                        dstate["p2_ability_counts"] = {}
                                        dstate["rival_accepted"] = 0
                                        dstate["first_action_loop_offset"] = -1
                                        dstate["p1_start_cnt"] = 0
                                        dstate.pop("contact_types", None)
                                        dstate.pop("player_contact", None)
                                        dstate["p1_hp_override_tags"] = []
                                        dstate["last_forces"] = ([], [])
                                        dstate["start_hp"] = {}
                                        dstate["raid_orders"] = {}
                                        dstate["p2_bile_casts"] = []
                                        dstate["p2_bile_effects"] = {}
                                        dstate.pop("fight_snapshots", None)
                                        dstate.pop("opening_trial", None)
                                        dstate["cover_observation"] = {}
                                        dstate["p2_start_cnt"] = 0
                                        dstate["p1_start_val"] = 0.0
                                        dstate["p2_start_val"] = 0.0
                                        dstate["p1_bc_start_cnt"] = 0
                                        dstate["p1_bc_alive_cnt"] = 0
                                        dstate["p2_pf_start_cnt"] = 0
                                        dstate["p2_pf_alive_cnt"] = 0
                                        dstate["p2_det_start_cnt"] = 0
                                        dstate["p2_det_alive_cnt"] = 0
                                        for key in ("runby_start_valid", "runby_workers_cleared", "runby_hall_lost",
                                                    "runby_hall", "runby_minerals_loop"):
                                            dstate.pop(key, None)
                                        dstate["p2_w_start_cnt"] = 0
                                        dstate.pop("runby_first_lull", None)
                                        dstate["p2_w_alive_cnt"] = 0
                                        dstate["p2_own_units"] = None
                                        dstate["p2_own_units_loop"] = -1
                                        dstate["p2_pre_cloak_pending"] = False
                                        dstate["p2_runby_mine_issued"] = False
                                        dstate["p2_econ_start_minerals"] = 0.0
                                        dstate["p2_econ_cur_minerals"] = 0.0
                                        dstate["econ_start_minerals"] = 0.0
                                        dstate["econ_cur_minerals"] = 0.0
                                        dstate["econ_start_workers"] = 0
                                        dstate["econ_idle_since"] = {}
                                        dstate["max_idle_cargo_loops"] = 0
                                        dstate["econ_seen_worker_tags"] = set()
                                        dstate["econ_cur_worker_tags"] = set()
                                        dstate["econ_worker_mining_ticks"] = 0
                                        dstate["econ_worker_total_ticks"] = 0
                                        dstate["nc"] = {}
                                        dstate.pop("raid_clear_loop", None)
                                        dstate.pop("rush_clear", None)
                                        dstate["pos_samples"] = []
                                        dstate["p1_stasis"] = {}
                                        dstate["p2_stasis"] = {}
                                        dstate["step_ms_samples"] = []
                                        dstate["last_obs_sent_ts"] = None

                                    elif dstate["phase"] == "carrier_fill" and gl >= dstate["phase_start_loop"] + 2:
                                        setup = dstate.get("combat_setup")
                                        if setup:
                                            setup.observe(1, obs.raw_data.units)
                                        # Top off debug-spawned Carriers from SC2's default 4/8 -> full 8/8 Interceptors (`1042`)!
                                        if not dstate["carrier_fill_cheats_on"]:
                                            await rpc(sc2_ws, sc2api_pb2.Request(
                                                debug=sc2api_pb2.RequestDebug(debug=[
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                    debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                ])
                                            ))
                                            dstate["carrier_fill_cheats_on"] = True
                                        elif not dstate["carrier_fill_issued_p1"]:
                                            p1_carriers = [u.tag for u in obs.raw_data.units if u.alliance == 1 and u.unit_type == 79]
                                            if p1_carriers:
                                                acts_ic1 = [
                                                    sc2api_pb2.Action(
                                                        action_raw=raw_pb2.ActionRaw(
                                                            unit_command=raw_pb2.ActionRawUnitCommand(
                                                                ability_id=1042,
                                                                unit_tags=p1_carriers,
                                                            )
                                                        )
                                                    )
                                                    for _ in range(4)
                                                ]
                                                await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=acts_ic1)))
                                            dstate["carrier_fill_issued_p1"] = True
                                        elif setup and gl - setup.start >= 180:
                                            raise ValueError("Carrier production did not finish before the setup deadline")
                                        elif (setup.ready if setup else gl >= dstate["phase_start_loop"] + 16):
                                            if dstate["carrier_fill_cheats_on"]:
                                                await rpc(sc2_ws, sc2api_pb2.Request(
                                                    debug=sc2api_pb2.RequestDebug(debug=[
                                                        debug_pb2.DebugCommand(game_state=debug_pb2.fast_build),
                                                        debug_pb2.DebugCommand(game_state=debug_pb2.free),
                                                    ])
                                                ))
                                                dstate["carrier_fill_cheats_on"] = False
                                            if setup:
                                                setup.schedule(gl)
                                            dstate["phase"] = "combat_release" if setup else "fighting"
                                            dstate["phase_start_loop"] = gl
                                            dstate["fight_start_loop"] = gl
                                            dstate["round_t0"] = time.monotonic()

                                    elif dstate["phase"] == "combat_release":
                                        if gl > dstate["combat_setup"].dispatch:
                                            raise ValueError("Missed scheduled combat spawn")
                                    elif dstate["phase"] == "fighting":
                                        scen = scenarios[dstate["scen_idx"]]
                                        if args.dummy_ravager_bile:
                                            for effect in obs.raw_data.effects:
                                                if effect.effect_id == CORROSIVE_BILE_EFFECT and (effect.owner == 2 or effect.alliance == 4):
                                                    for p in effect.pos:
                                                        dstate["p2_bile_effects"].setdefault((p.x, p.y), {
                                                            "first_loop": gl, "point": [p.x, p.y],
                                                            "radius": effect.radius,
                                                        })
                                        cx, cy = dstate["arena_cx"], dstate["arena_cy"]
                                        want_workers = bool(
                                            {UNIT_IDS[u] for u, _, _, _ in (scen.p1_units + scen.p2_units)} & WORKER_IDS
                                        )
                                        p2_wr_f = is_p2_worker_rush_spec(scen)
                                        if dstate["p1_start_cnt"] == 0 and scen.p1_starter_buildings:
                                            for u_sb in obs.raw_data.units:
                                                if u_sb.alliance == 1 and u_sb.tag not in dstate["orig_th_tags"] and u_sb.unit_type in STARTER_BUILDING_UIDS:
                                                    dstate["p1_starter_bldg_tags"].add(u_sb.tag)
                                        p1u = defending_units(
                                            obs.raw_data.units, dstate, want_workers,
                                            scen.scoring_mode == "mineral-defense",
                                        )
                                        # Fog-immune P2 unit view from P2's own `sc2_ws2` observation (`alliance == 1`),
                                        # preventing backline SCVs/Medivacs/Tanks/burrowed units from being missed in P1's sight!
                                        # Player two samples on its own connection.
                                        paired = (dstate.get("dual") or scen.paired_mining or dstate.get("combat_setup")
                                                  or scen.use_p2_main_base or rival)
                                        dual_start = bool(scen.fights or scen.p2_breach or (rival and scen.p2_raid_pairs)
                                                          or (paired and not dstate["p1_start_cnt"]))
                                        # The last P1 observation can otherwise be paired with
                                        # a defender roster from the preceding step.
                                        raid_sync = (scen.scoring_mode == "worker-runby"
                                                     and (scen.fixed_runby_window or
                                                          gl - dstate["fight_start_loop"] >= scen.max_loops))
                                        if args.opening_trial or dual_start or raid_sync:
                                            deadline = time.monotonic() + (0.5 if dual_start or raid_sync else 0.05)
                                            while dstate["p2_own_units_loop"] < gl and time.monotonic() < deadline:
                                                await asyncio.sleep(0.001)
                                        p2_obs_fresh = (
                                            dstate["p2_own_units"] is not None
                                            and dstate["p2_own_units_loop"] >= dstate["phase_start_loop"]
                                            and (not dual_start or dstate["p2_own_units_loop"] == gl)
                                        )
                                        if p2_obs_fresh:
                                            p2u = list(dstate["p2_own_units"])
                                        else:
                                            p2u = attacking_units(
                                                obs.raw_data.units, dstate, want_workers, p2_wr_f,
                                                owner_view=False,
                                            )
                                        p2_sample_loop = int(dstate["p2_own_units_loop"]) if p2_obs_fresh else None
                                        exp_p1 = sum(cnt for _, cnt, _, _ in scen.p1_units + scen.p1_natural_units) + sum(
                                            1 + sum(cc for _, cc in lt["cargo"]) for lt in scen.p1_loaded_transports
                                        )
                                        exp_p2 = sum(cnt for _, cnt, _, _ in scen.p2_units + scen.p2_natural_units) + sum(
                                            1 + sum(cc for _, cc in lt["cargo"]) for lt in scen.p2_loaded_transports
                                        )
                                        if worker_raid(scen):
                                            # Count the economy even in an isolated raid with no armed guard.
                                            p1u = [u for u in p1u if u.unit_type not in WORKER_IDS]
                                            p1u.extend(u for u in obs.raw_data.units
                                                       if u.alliance == 1 and u.unit_type in WORKER_IDS)
                                        p1_tot_c = units_total_count(p1u)
                                        p2_tot_c = units_total_count(p2u)
                                        setup = dstate.get("combat_setup")
                                        complete = p1_tot_c >= exp_p1 and p2_tot_c >= exp_p2
                                        if setup and not dstate["p1_start_cnt"]:
                                            condition = {
                                                "p1": opening_condition(p1u),
                                                "p2": opening_condition(p2u),
                                                "p2_observed_loop": p2_sample_loop,
                                                "spawn_loop": setup.release,
                                            }
                                            if scen.replay_origin is not None:
                                                condition["rosters"] = [opening_roster(p1u), opening_roster(p2u)]
                                            if any(u == "carrier" for u, *_ in scen.p1_units + scen.p2_units):
                                                condition.update(
                                                    carrier_owner=setup.owner or "both",
                                                    carrier_load="refill" if setup.owner else "native",
                                                    carrier_queues_drained=setup.ready if setup.owner else None,
                                                    carrier_setup_loops=gl - setup.start,
                                                )
                                            if scen.fights:
                                                shortfall = [
                                                    opening_roster_shortfall(scen.p1_units, p1u),
                                                    opening_roster_shortfall(scen.p2_units, p2u),
                                                ]
                                                condition["roster_shortfall"] = shortfall
                                                complete = complete and not any(shortfall)
                                            setup.verify(gl, p2_sample_loop, complete, condition)
                                            dstate["phase_start_loop"] = gl
                                            dstate["round_t0"] = time.monotonic()
                                            dstate["opening_condition"] = condition
                                        if dstate["p1_start_cnt"] == 0 and (
                                            complete or (gl >= dstate["phase_start_loop"] + 16 and p1u and (exp_p2 == 0 or p2u))
                                        ):
                                            if dstate.get("dual"):
                                                dstate["dual"].start(scen, p1u, p2u, obs.raw_data.units, p2_obs_fresh, gl, args.duel_seed, args.map)
                                            if fixed_release:
                                                fixed_release.verify_mining(dstate.get("dual"))
                                            if scen.fights:
                                                dstate["concurrent"].start(p1u, p2u, gl, obs.raw_data.units)
                                            if scen.replay_origin is not None or open_formation(scen):
                                                dstate["formation_check"] = formation_check(
                                                    scen, _site_for_scen(scen), p1u, p2u
                                                )
                                            dstate["fight_start_loop"] = gl
                                            dstate["last_combat_event_loop"] = gl
                                            dstate["p1_fight_start_minerals"] = int(getattr(obs.player_common, "minerals", 0))
                                            dstate["prev_unit_hp_map"] = {
                                                u.tag: float(u.health) + float(u.shield) for u in (p1u + p2u)
                                            }
                                            # Initial health overrides below update this map in place.
                                            # Subsequent combat ticks replace the previous-frame map.
                                            dstate["start_hp"] = dstate["prev_unit_hp_map"]
                                            if scen.use_p2_main_base:
                                                line = dstate.get("p2_line")
                                                dstate["mining_line"] = line if line and line["loop"] == gl else None
                                            elif dstate["warmup_spawned_p1_workers"]:
                                                expected = sum(n for name, n, *_ in warmup_workers(scen)
                                                               if UNIT_IDS[name] in WORKER_IDS)
                                                dstate["mining_line"] = mining_line_start(obs, dstate["p1_orig_th_pos"], expected)
                                            if scen.p2_worker_exit is not None:
                                                dstate["worker_exit"] = dict(
                                                    scen.p2_worker_exit,
                                                    initial_attacks=[u.tag for u in p1u
                                                                     if u.orders and u.orders[0].ability_id in (23, 3674)])
                                            dstate["p1_start_cnt"] = p1_tot_c
                                            if setup:
                                                setup.playable.set()
                                            dstate["p2_start_cnt"] = p2_tot_c
                                            dstate["p1_start_tags"] = sorted(u.tag for u in p1u)
                                            dstate["p1_start_types"] = units_type_counts(p1u)
                                            if scen.source == "pro-tracker":
                                                dstate["contact_types"] = {UNIT_IDS[n]: n for n, *_ in scen.p2_units}
                                            dstate["cover_observation"] = observed_turret_cover(
                                                scen, p1u, p2u, dstate["p1_main_mineral_positions"]
                                            )
                                            if scen.focus_check is not None:
                                                visible = {u.tag for u in obs.raw_data.units
                                                           if u.alliance == 4 and u.display_type == 1}
                                                focus = FocusEvidence(scen, p1u, p2u, visible)
                                                if scen.use_main_base and dstate["p1_main_mineral_site"] is None:
                                                    focus.valid = False
                                                dstate["focus"] = focus
                                            if scen.paired_mining:
                                                dstate["mining_setup"] = mining_setup(
                                                    scen, p1u, p2u, obs, p2_obs_fresh,
                                                    args.duel_seed, args.step_size, dstate.get("mining_dispatch"),
                                                )
                                            if scen.p2_feint_loops is not None:
                                                dstate["feint_state"] = start_feint(
                                                    scen, _site_for_scen(scen), p1u, p2u,
                                                    dstate["p2_upgrade_ids_obs"],
                                                    dstate["p1_main_mineral_site"] is not None,
                                                    dstate["research_catalog"],
                                                )
                                            dstate["p2_start_types"] = units_type_counts(p2u)
                                            dstate["p1_start_val"] = drill_trade_value(scen, p1u)
                                            dstate["p2_start_val"] = drill_trade_value(scen, p2u)
                                            dstate["p1_bc_start_cnt"] = count_matching_unit_ids(p1u, {57})
                                            dstate["p1_bc_alive_cnt"] = dstate["p1_bc_start_cnt"]
                                            dstate["p2_pf_start_cnt"] = count_matching_unit_ids(p2u, {130})
                                            dstate["p2_pf_alive_cnt"] = dstate["p2_pf_start_cnt"]
                                            dstate["p2_det_start_cnt"] = count_matching_unit_ids(p2u, DETECTOR_IDS)
                                            dstate["p2_det_alive_cnt"] = dstate["p2_det_start_cnt"]
                                            dstate["p2_w_start_cnt"] = count_matching_unit_ids(p2u, WORKER_IDS)
                                            dstate["p2_w_alive_cnt"] = dstate["p2_w_start_cnt"]
                                            if scen.fixed_runby_window:
                                                dstate["runby_start_valid"] = (
                                                    p2_sample_loop == gl and dstate.get("runby_minerals_loop") == gl
                                                    and (dstate.get("runby_hall") or 0) > 0
                                                    and dstate["p2_w_start_cnt"] > 0
                                                )
                                                dstate["p2_econ_start_minerals"] = dstate["p2_econ_cur_minerals"]
                                            def _p1_energy_target(u_e: Any) -> float:
                                                e_max = float(u_e.energy_max)
                                                default_e = 140.0 if int(u_e.unit_type) == 499 else 120.0
                                                if scen.p1_energy is None:
                                                    return min(default_e, e_max)
                                                if isinstance(scen.p1_energy, dict):
                                                    cname_e = CANONICAL_UNIT_NAMES.get(int(u_e.unit_type), "")
                                                    val_e = scen.p1_energy.get(cname_e, scen.p1_energy.get("default", default_e))
                                                    return max(0.0, min(float(val_e), e_max))
                                                return max(0.0, min(float(scen.p1_energy), e_max))

                                            def _p1_hp_target_pct(u_h: Any) -> float | None:
                                                if scen.p1_hp_pct is None:
                                                    return None
                                                if isinstance(scen.p1_hp_pct, dict):
                                                    cname_h = CANONICAL_UNIT_NAMES.get(int(u_h.unit_type), "")
                                                    val_h = scen.p1_hp_pct.get(cname_h)
                                                    return float(val_h) if val_h is not None else None
                                                return float(scen.p1_hp_pct)

                                            init_val_cmds: list[Any] = []
                                            p1_en_units = list(p1u)
                                            if scen.use_main_base and dstate["p1_orig_th_tag"] is not None:
                                                for u_th in obs.raw_data.units:
                                                    if u_th.tag == dstate["p1_orig_th_tag"] and getattr(u_th, "energy_max", 0.0) > 0.0:
                                                        p1_en_units.append(u_th)
                                                        break
                                            for u_e in p1_en_units:
                                                if getattr(u_e, "energy_max", 0.0) > 0.0:
                                                    init_val_cmds.append(
                                                        debug_pb2.DebugCommand(
                                                            unit_value=debug_pb2.DebugSetUnitValue(
                                                                unit_value=debug_pb2.DebugSetUnitValue.Energy,
                                                                value=_p1_energy_target(u_e),
                                                                unit_tag=u_e.tag,
                                                            )
                                                        )
                                                    )
                                            def _p2_energy_target(u_e: Any) -> float:
                                                e_max = float(u_e.energy_max)
                                                default_e = 140.0 if int(u_e.unit_type) == 499 else 120.0
                                                if scen.p2_energy is None:
                                                    return min(default_e, e_max)
                                                if isinstance(scen.p2_energy, dict):
                                                    cname_e = CANONICAL_UNIT_NAMES.get(int(u_e.unit_type), "")
                                                    val_e = scen.p2_energy.get(cname_e, scen.p2_energy.get("default", default_e))
                                                    return max(0.0, min(float(val_e), e_max))
                                                return max(0.0, min(float(scen.p2_energy), e_max))

                                            for u_e in p2u:
                                                if getattr(u_e, "energy_max", 0.0) > 0.0:
                                                    init_val_cmds.append(
                                                        debug_pb2.DebugCommand(
                                                            unit_value=debug_pb2.DebugSetUnitValue(
                                                                unit_value=debug_pb2.DebugSetUnitValue.Energy,
                                                                value=_p2_energy_target(u_e),
                                                                unit_tag=u_e.tag,
                                                            )
                                                        )
                                                    )
                                            energy_commands = len(init_val_cmds)
                                            for u_h in p1u:
                                                pct_h = _p1_hp_target_pct(u_h)
                                                if pct_h is not None and pct_h < 0.999 and float(getattr(u_h, "health_max", 0.0)) > 0.0:
                                                    tgt_hp = max(1.0, round(float(u_h.health_max) * pct_h, 1))
                                                    dstate["p1_hp_override_tags"].append(int(u_h.tag))
                                                    init_val_cmds.append(
                                                        debug_pb2.DebugCommand(
                                                            unit_value=debug_pb2.DebugSetUnitValue(
                                                                unit_value=debug_pb2.DebugSetUnitValue.Life,
                                                                value=tgt_hp,
                                                                unit_tag=u_h.tag,
                                                            )
                                                        )
                                                    )
                                                    dstate["prev_unit_hp_map"][u_h.tag] = tgt_hp + float(u_h.shield)
                                                if scen.p1_shields:
                                                    kind = CANONICAL_UNIT_NAMES.get(int(u_h.unit_type))
                                                    if kind in scen.p1_shields:
                                                        points = scen.p1_shields[kind]
                                                        if not 0 <= points <= u_h.shield_max or not u_h.shield_max:
                                                            raise ValueError(f"{scen.id}: invalid shield points for {kind}")
                                                        init_val_cmds.append(debug_pb2.DebugCommand(
                                                            unit_value=debug_pb2.DebugSetUnitValue(
                                                                unit_value=debug_pb2.DebugSetUnitValue.Shields,
                                                                value=points, unit_tag=u_h.tag,
                                                            )
                                                        ))
                                                        if u_h.tag not in dstate["p1_hp_override_tags"]:
                                                            dstate["p1_hp_override_tags"].append(int(u_h.tag))
                                                        dstate["prev_unit_hp_map"][u_h.tag] += points - float(u_h.shield)
                                            if args.opening_trial and scen.scoring_mode == "combat" and not init_val_cmds:
                                                trial = OpeningTrial(args.opening_trial, gl, args.step_size)
                                                trial.setup(p1u, p2u, p2_sample_loop)
                                                dstate["opening_trial"] = trial
                                            if scen.scoring_mode in ("combat", "worker-runby", "mineral-defense"):
                                                dstate["fight_snapshots"] = FightSnapshots(
                                                    gl, args.step_size, (exp_p1, exp_p2),
                                                    health_override=len(init_val_cmds) > energy_commands,
                                                    energy_override=bool(energy_commands),
                                                    cargo=bool(scen.p1_loaded_transports or scen.p2_loaded_transports),
                                                    unit_facing=bool(dstate.get("dual")),
                                                )
                                            cur_gas_f = int(getattr(obs.player_common, "vespene", 0))
                                            dstate["p1_fight_start_vespene"] = cur_gas_f
                                            if scen.p1_vespene > 0 and cur_gas_f < int(scen.p1_vespene):
                                                init_val_cmds.append(debug_pb2.DebugCommand(game_state=debug_pb2.all_resources))
                                            if init_val_cmds:
                                                await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=init_val_cmds)))
                                            if scen.scoring_mode == "mineral-defense":
                                                dstate.pop("defended_hall", None)
                                                if scen.use_main_base and not scen.p1_natural_units:
                                                    sample_defended_hall(dstate, obs)
                                                cur_cm = float(getattr(obs.score.score_details, "collected_minerals", 0.0)) if obs.HasField("score") else 0.0
                                                dstate["econ_start_minerals"] = cur_cm
                                                dstate["econ_cur_minerals"] = cur_cm
                                                w_units = [u for u in p1u if u.unit_type in WORKER_IDS]
                                                dstate["econ_start_workers"] = len(w_units)
                                                dstate["econ_seen_worker_tags"] = {u.tag for u in w_units}
                                                dstate["econ_cur_worker_tags"] = {u.tag for u in w_units}
                                                dstate["econ_worker_mining_ticks"] = 0
                                                dstate["econ_worker_total_ticks"] = 0
                                            elif scen.scoring_mode == "non-combat":
                                                cur_cm_nc = float(getattr(obs.score.score_details, "collected_minerals", 0.0)) if obs.HasField("score") else 0.0
                                                site_nc = _site_for_scen(scen)
                                                an_nc = dstate.get("analyzer")
                                                fmeta_nc = (an_nc.feature_meta if an_nc is not None else {}) or {}
                                                nc_p = scen.non_combat_params or {}
                                                g_dx = float(nc_p.get("goal_dx", 6.0))
                                                g_dy = float(nc_p.get("goal_dy", 0.0))
                                                gx_nc = site_nc.cx + g_dx * site_nc.ux + g_dy * site_nc.px
                                                gy_nc = site_nc.cy + g_dx * site_nc.uy + g_dy * site_nc.py
                                                # Precompute close mineral patch tags for mining-priority
                                                close_mtags: set[int] = set()
                                                if dstate["p1_orig_th_pos"] is not None and dstate["p1_main_mineral_tags"]:
                                                    tx_m, ty_m = dstate["p1_orig_th_pos"]
                                                    m_dists = sorted(
                                                        (math.hypot(px_m - tx_m, py_m - ty_m), mt_m)
                                                        for mt_m, (px_m, py_m) in zip(dstate["p1_main_mineral_tags"], dstate["p1_main_mineral_positions"])
                                                    )
                                                    half_n = max(1, (len(m_dists) + 1) // 2)
                                                    close_mtags = {mt_m for _, mt_m in m_dists[:half_n]}
                                                # Count initial creep tiles for creep-vision
                                                creep_cnt0 = 0
                                                if obs.HasField("raw_data") and obs.raw_data.HasField("map_state") and obs.raw_data.map_state.HasField("creep"):
                                                    c_bytes = obs.raw_data.map_state.creep.data
                                                    creep_cnt0 = sum(bin(b).count("1") for b in c_bytes)
                                                wm_pos0 = list(fmeta_nc.get("mineral-wall", {}).get("positions") or [])
                                                rk_pos0 = list(fmeta_nc.get("destructible-rock", {}).get("positions") or [])
                                                ct_pos0 = list(fmeta_nc.get("collapsible-tower", {}).get("positions") or [])
                                                wm_tags0 = set(fmeta_nc.get("mineral-wall", {}).get("tags") or [])
                                                rk_tags0 = set(fmeta_nc.get("destructible-rock", {}).get("tags") or [])
                                                ct_tags0 = set(fmeta_nc.get("collapsible-tower", {}).get("tags") or [])
                                                debris_tags0 = {
                                                    int(u.tag) for u in obs.raw_data.units
                                                    if int(u.unit_type) in COLLAPSIBLE_DEBRIS_IDS
                                                }
                                                traps0 = {int(u.tag) for u in p2u if int(u.unit_type) == 732}
                                                rep_structs0 = [
                                                    u for u in p1u
                                                    if int(u.unit_type) in STRUCTURE_IDS
                                                ]
                                                float_structs0 = [
                                                    u for u in p2u
                                                    if int(u.unit_type) in FLYING_STRUCTURE_IDS
                                                    or (int(u.unit_type) in STRUCTURE_IDS and bool(getattr(u, "is_flying", False)))
                                                ]
                                                if not float_structs0 and scen.non_combat_objective == "building-cleanup":
                                                    float_structs0 = [
                                                        u for u in p2u if int(u.unit_type) in STRUCTURE_IDS
                                                    ]
                                                dstate["nc"] = {
                                                    "support_tags": {int(u.tag) for u in p1u} if scen.non_combat_objective == "support-survival" else set(),
                                                    "support_opponents": len(p2u),
                                                    "support_vision_ticks": 0,
                                                    "support_safe_ticks": 0,
                                                    "support_total_ticks": 0,
                                                    "support_suicide_attacks": 0,
                                                    "repair_struct_tags": {int(u.tag) for u in rep_structs0},
                                                    "repair_struct_start_hp": sum(float(u.health) + float(u.shield) for u in rep_structs0),
                                                    "repair_struct_end_hp": sum(float(u.health) + float(u.shield) for u in rep_structs0),
                                                    "repair_struct_alive": len(rep_structs0),
                                                    "repair_scv_start": sum(1 for u in p1u if int(u.unit_type) == 45),
                                                    "repair_scv_alive": sum(1 for u in p1u if int(u.unit_type) == 45),
                                                    "repair_active_ticks": 0,
                                                    "repair_damaged_ticks": 0,
                                                    "float_start_tags": {int(u.tag) for u in float_structs0},
                                                    "float_destroyed_cnt": 0,
                                                    "float_clear_loop": None,
                                                    "ground_stall_ticks": 0,
                                                    "cleanup_total_ticks": 0,
                                                    "site": site_nc,
                                                    "goal_pos": (gx_nc, gy_nc),
                                                    "start_minerals": cur_cm_nc,
                                                    "cur_minerals": cur_cm_nc,
                                                    "all_mineral_tags": set(int(t) for t in (dstate.get("p1_main_mineral_tags") or [])),
                                                    "close_mineral_tags": close_mtags,
                                                    "close_patch_ticks": 0,
                                                    "total_patch_ticks": 0,
                                                    "idle_worker_loops": 0,
                                                    "worker_last_patch": {},
                                                    "worker_bounces": 0,
                                                    "start_workers": sum(1 for u in p1u if u.unit_type in WORKER_IDS),
                                                    "alive_workers": sum(1 for u in p1u if u.unit_type in WORKER_IDS),
                                                    "min_stack_std_rad": 9.9,
                                                    "expand_block_loops": 0,
                                                    "p2_start_hp_sum": sum(float(u.health) + float(u.shield) for u in p2u),
                                                    "p2_dmg_dealt": 0.0,
                                                    "p2_workers_pulled_loops": int(dstate.get("nc", {}).get("p2_workers_pulled_loops", 0)),
                                                    "wall_start_tags": wm_tags0,
                                                    "wall_start_pos": wm_pos0,
                                                    "wall_start_cnt": len(wm_pos0),
                                                    "wall_cleared_cnt": 0,
                                                    "rock_start_tags": rk_tags0,
                                                    "rock_start_pos": rk_pos0,
                                                    "rock_start_cnt": len(rk_pos0),
                                                    "rocks_destroyed_cnt": 0,
                                                    "tower_start_tags": ct_tags0,
                                                    "tower_start_pos": ct_pos0,
                                                    "start_debris_tags": debris_tags0,
                                                    "choke_sealed_loop": None,
                                                    "enemy_breached_before_seal": False,
                                                    "clear_loop": None,
                                                    "allies_crossed_tags": set(),
                                                    "wall_control": WallControlEvidence(
                                                        str((scen.non_combat_params or {}).get("variant", "depot-wall"))
                                                    ) if scen.non_combat_objective == "deployable-wall-control" else None,
                                                    "worker_crossed_seam": False,
                                                    "worker_reached_goal_loop": None,
                                                    "enemies_frozen_tags": dstate["p2_stasis"],
                                                    "allies_frozen_tags": dstate["p1_stasis"],
                                                    "start_p2_traps": len(traps0),
                                                    "start_p2_trap_tags": traps0,
                                                    "traps_cleared": 0,
                                                    "start_creep_tiles": creep_cnt0,
                                                    "max_creep_tiles": creep_cnt0,
                                                    "pillar_vision_ticks": 0,
                                                    "pillar_total_ticks": 0,
                                                }
                                            if scen.use_main_base:
                                                # Only assign idle P1 workers (preserve active 2-per-patch warmup miners!)
                                                w_units_mb = [
                                                    u for u in p1u
                                                    if u.unit_type in WORKER_IDS
                                                    and not any(o.ability_id in MINING_ORDER_ABILITY_IDS for o in u.orders)
                                                ]
                                                mtags = list(dstate["p1_main_mineral_tags"])
                                                if w_units_mb and mtags and not dstate.get("dual"):
                                                    g_acts = [
                                                        sc2api_pb2.Action(
                                                            action_raw=raw_pb2.ActionRaw(
                                                                unit_command=raw_pb2.ActionRawUnitCommand(
                                                                    ability_id=3666,
                                                                    target_unit_tag=mtags[(i // 2) % len(mtags)],
                                                                    unit_tags=[wu.tag],
                                                                )
                                                            )
                                                        )
                                                        for i, wu in enumerate(w_units_mb)
                                                    ]
                                                    await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=g_acts)))
                                            if scen.p1_pre_cloaked:
                                                dstate["order_evidence"].expect_cloak(gl, scen.p1_units, p1u)
                                                await _issue_pre_cloak(sc2_ws, obs)
                                            if scen.p2_pre_cloaked:
                                                dstate["p2_pre_cloak_pending"] = True
                                        if dstate["p1_start_cnt"] > 0:
                                            p1_th_heal = anchor_townhall_heal_commands(
                                                scen, obs.raw_data.units, dstate["p1_orig_th_tag"], debug_pb2
                                            )
                                            if p1_th_heal:
                                                await rpc(sc2_ws, sc2api_pb2.Request(
                                                    debug=sc2api_pb2.RequestDebug(debug=p1_th_heal)
                                                ))
                                            p2_is_dummy = (opp_mode != "self")
                                            if scen.fights:
                                                if scen.home_production:
                                                    due = dstate["concurrent"].production_arrivals(
                                                        gl - dstate["fight_start_loop"],
                                                        dstate["p1_orig_th_pos"], obs.raw_data.units,
                                                        dstate["p1_main_mineral_site"])
                                                    if due:
                                                        await rpc(sc2_ws, sc2api_pb2.Request(
                                                            debug=sc2api_pb2.RequestDebug(debug=[
                                                                debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                                    unit_type=uid, owner=1, quantity=1,
                                                                    pos=common_pb2.Point2D(x=x, y=y)))
                                                                for uid, x, y in due])))
                                                if p2_obs_fresh:
                                                    dstate["concurrent"].observe(p1u, p2u, obs)
                                                else:
                                                    dstate["concurrent"].errors.add("missing synchronized opponent sample")
                                            if (scen.p2_raid_secondary or scen.p2_breach) and scen.home_workers:
                                                elapsed = gl - dstate["fight_start_loop"]
                                                evidence = dstate["raid_orders"]
                                                if rival and scen.p2_raid_secondary and (scen.p2_raid_pairs or scen.p1_reinforce_loop):
                                                    if not p2_obs_fresh and (elapsed == 0 or any(
                                                            elapsed == t for t, _, _ in scen.p2_raid_pairs)):
                                                        raise ValueError("missing live raid wave observation")
                                                    observe_live_split(scen, obs, p2u, evidence, elapsed)
                                                observe_split_raid(obs, evidence, elapsed)
                                                if scen.p2_breach:
                                                    if p2_obs_fresh:
                                                        if elapsed == 0 and scen.breach_anchor:
                                                            evidence["contact"] = breach_contact(
                                                                p1u, p2u, dstate["arena_cx"], dstate["arena_cy"])
                                                            evidence["grid_routes"] = breach_routes(
                                                                dstate["analyzer"], p1u, evidence["contact"], scen.p2_breach,
                                                                dstate["arena_cx"], dstate["arena_cy"])
                                                        observe_breach(scen.p2_breach, p1u, p2u, evidence, elapsed,
                                                                       dstate["arena_cx"], dstate["arena_cy"],
                                                                       dstate["p1_orig_th_pos"] if scen.breach_anchor else None)
                                                    else:
                                                        evidence.setdefault("missing", []).append(elapsed)
                                                reinforcements = []
                                                for arrival, dx, dy in scen.breach_arrivals:
                                                    if elapsed == arrival - 4:
                                                        reinforcements.append((2, "zergling", 1, {
                                                            "x": dstate["arena_cx"] + dx, "y": dstate["arena_cy"] + dy}))
                                                for arrival, dx, dy in scen.p2_raid_pairs:
                                                    if elapsed == arrival - 4:
                                                        evidence.setdefault("pairs", []).append({"requested": arrival})
                                                        reinforcements.append((2, "zergling", 2, {
                                                            "x": dstate["arena_cx"] + dx, "y": dstate["arena_cy"] + dy}))
                                                if scen.p1_reinforce_loop is not None:
                                                    point = reinforce_raid(obs, evidence, elapsed, scen.p1_reinforce_loop)
                                                    if point:
                                                        reinforcements.append((1, "zealot", 1, point))
                                                if reinforcements:
                                                    commands = [debug_pb2.DebugCommand(create_unit=debug_pb2.DebugCreateUnit(
                                                        unit_type=UNIT_IDS[kind], owner=owner, quantity=count,
                                                        pos=common_pb2.Point2D(**point)))
                                                        for owner, kind, count, point in reinforcements]
                                                    await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(
                                                        debug=commands)))
                                            survivors = p1u
                                            if scen.fights and scen.allow_macro:
                                                survivors = dstate["concurrent"].starting_survivors(p1u)
                                            dstate["last_forces"] = (survivors, p2u)
                                            if "fight_snapshots" in dstate:
                                                dstate["fight_snapshots"].observe(gl, p1u, p2u, p2_sample_loop)
                                            dstate["p1_alive_cnt"] = units_total_count(survivors)
                                            dstate["p2_alive_cnt"] = p2_tot_c
                                            dstate["p1_combat_alive_cnt"] = count_combat_capable(survivors, is_dummy=False)
                                            dstate["p2_combat_alive_cnt"] = count_combat_capable(p2u, is_dummy=p2_is_dummy)
                                            dstate["p1_rem_val"] = drill_trade_value(scen, survivors)
                                            dstate["p2_rem_val"] = drill_trade_value(scen, p2u)
                                            dstate["p1_bc_alive_cnt"] = count_matching_unit_ids(p1u, {57})
                                            dstate["p2_pf_alive_cnt"] = count_matching_unit_ids(p2u, {130})
                                            dstate["p2_det_alive_cnt"] = count_matching_unit_ids(p2u, DETECTOR_IDS)
                                            dstate["p2_w_alive_cnt"] = count_matching_unit_ids(p2u, WORKER_IDS)
                                            track_stasis(dstate["p1_stasis"], p1u)
                                            track_stasis(dstate["p2_stasis"], p2u)
                                            if p1u and p2u:
                                                pos_sites = (
                                                    dstate.get("concurrent_sites")
                                                    or getattr(dstate.get("concurrent"), "sites", None)
                                                ) if scen.fights else None
                                                for pos_f in compute_multifront_positioning_frame_metrics(p1u, p2u, pos_sites):
                                                    dstate["pos_samples"].append(pos_f)

                                            if scen.scoring_mode == "mineral-defense":
                                                if scen.use_main_base and not scen.p1_natural_units:
                                                    sample_defended_hall(dstate, obs)
                                                if obs.HasField("score"):
                                                    dstate["econ_cur_minerals"] = float(getattr(obs.score.score_details, "collected_minerals", dstate["econ_cur_minerals"]))
                                                cur_ws = [u for u in p1u if u.unit_type in WORKER_IDS]
                                                cur_wtags = {u.tag for u in cur_ws}
                                                dstate["econ_seen_worker_tags"].update(cur_wtags)
                                                dstate["econ_cur_worker_tags"] = cur_wtags
                                                if dstate.get("dual"):
                                                    dstate["dual"].observe(
                                                        cur_ws, gl - dstate["fight_start_loop"], p1u,
                                                        raw=obs.raw_data.units, step=args.step_size,
                                                        minerals=dstate["econ_cur_minerals"] if obs.HasField("score") else None)
                                                    dstate["dual"].observe_halls(obs.raw_data.units, obs.raw_data.event.dead_units,
                                                                                 gl - dstate["fight_start_loop"])
                                                    dstate["dual"].evidence(obs.raw_data.units, cur_ws,
                                                                             gl - dstate["fight_start_loop"],
                                                                             dstate["econ_cur_minerals"])
                                                sample_mining(dstate, cur_ws, gl)
                                            elif scen.scoring_mode == "non-combat" and isinstance(dstate.get("nc"), dict) and dstate["nc"]:
                                                nc = dstate["nc"]
                                                nc_obj = scen.non_combat_objective
                                                nc_p = scen.non_combat_params or {}
                                                site_nc: ArenaSite = nc["site"]
                                                gx_nc, gy_nc = nc["goal_pos"]
                                                fe_nc = gl - dstate["fight_start_loop"]
                                                step_sz = int(args.step_size)
                                                if obs.HasField("score"):
                                                    nc["cur_minerals"] = float(getattr(obs.score.score_details, "collected_minerals", nc["cur_minerals"]))
                                                cur_ws_nc = [u for u in p1u if u.unit_type in WORKER_IDS]
                                                nc["alive_workers"] = len(cur_ws_nc)
                                                if nc_obj == "support-survival":
                                                    nc["support_alive"] = {int(u.tag) for u in p1u}
                                                    nc["support_total_ticks"] = int(nc.get("support_total_ticks", 0)) + 1
                                                    vis_en = [
                                                        u for u in obs.raw_data.units
                                                        if u.alliance == 4 and u.display_type == 1 and not u.is_blip
                                                        and u.tag not in dstate["orig_th_tags"]
                                                    ]
                                                    if vis_en:
                                                        nc["support_vision_ticks"] = int(nc.get("support_vision_ticks", 0)) + 1
                                                    surv_p1 = [u for u in p1u if int(u.tag) in nc.get("support_tags", set())]
                                                    if surv_p1 and p2u:
                                                        min_d = min(
                                                            math.hypot(float(a.pos.x) - float(e.pos.x), float(a.pos.y) - float(e.pos.y))
                                                            for a in surv_p1
                                                            for e in p2u
                                                        )
                                                        if min_d >= 2.5:
                                                            nc["support_safe_ticks"] = int(nc.get("support_safe_ticks", 0)) + 1
                                                    if len(p2u) >= 3 * max(1, len(surv_p1)):
                                                        nc["support_suicide_attacks"] = int((dstate.get("ability_accepted") or {}).get("23", 0))
                                                elif nc_obj == "repair-hold":
                                                    r_tags = nc.get("repair_struct_tags") or set()
                                                    live_r = [u for u in p1u if int(u.tag) in r_tags]
                                                    nc["repair_struct_alive"] = len(live_r)
                                                    nc["repair_struct_end_hp"] = sum(float(u.health) + float(u.shield) for u in live_r)
                                                    live_scvs = [u for u in p1u if int(u.unit_type) == 45]
                                                    nc["repair_scv_alive"] = len(live_scvs)
                                                    damaged_now = any(
                                                        (float(u.health) + float(u.shield)) < 0.98 * max(1.0, float(u.health_max) + float(u.shield_max))
                                                        for u in live_r
                                                    )
                                                    if damaged_now:
                                                        nc["repair_damaged_ticks"] = int(nc.get("repair_damaged_ticks", 0)) + 1
                                                    if any(
                                                        any(int(o.ability_id) in REPAIR_ABILITY_IDS for o in u.orders)
                                                        for u in live_scvs
                                                    ):
                                                        nc["repair_active_ticks"] = int(nc.get("repair_active_ticks", 0)) + 1
                                                elif nc_obj == "building-cleanup":
                                                    f_tags = nc.get("float_start_tags") or set()
                                                    live_f = [u for u in p2u if int(u.tag) in f_tags]
                                                    f_dest = max(0, len(f_tags) - len(live_f))
                                                    nc["float_destroyed_cnt"] = f_dest
                                                    if f_tags and f_dest >= len(f_tags) and nc.get("float_clear_loop") is None:
                                                        nc["float_clear_loop"] = fe_nc
                                                    nc["cleanup_total_ticks"] = int(nc.get("cleanup_total_ticks", 0)) + 1
                                                    if live_f and all(
                                                        int(u.unit_type) in FLYING_STRUCTURE_IDS or bool(getattr(u, "is_flying", False))
                                                        for u in p2u
                                                    ):
                                                        gnd_stuck = [
                                                            u for u in p1u
                                                            if not unit_attack_caps(u, live_f)[1]
                                                            and any(
                                                                math.hypot(float(u.pos.x) - float(f.pos.x), float(u.pos.y) - float(f.pos.y)) <= 5.0
                                                                for f in live_f
                                                            )
                                                        ]
                                                        if gnd_stuck and not any(unit_attack_caps(u, live_f)[1] for u in p1u):
                                                            nc["ground_stall_ticks"] = int(nc.get("ground_stall_ticks", 0)) + 1
                                                if nc_obj == "mining-priority":
                                                    all_mset = nc.get("all_mineral_tags") or set()
                                                    close_set = nc["close_mineral_tags"]
                                                    last_p = nc["worker_last_patch"]
                                                    for wu in cur_ws_nc:
                                                        m_ords = [o for o in wu.orders if o.ability_id in MINING_ORDER_ABILITY_IDS]
                                                        carrying = any(b in CARRYING_MINERAL_BUFF_IDS for b in wu.buff_ids)
                                                        if not m_ords and not carrying:
                                                            nc["idle_worker_loops"] += step_sz
                                                        elif m_ords:
                                                            tgt_mt = int(getattr(m_ords[0], "target_unit_tag", 0) or 0)
                                                            if tgt_mt > 0 and (not all_mset or tgt_mt in all_mset):
                                                                nc["total_patch_ticks"] += 1
                                                                if tgt_mt in close_set:
                                                                    nc["close_patch_ticks"] += 1
                                                                prev_mt = last_p.get(wu.tag)
                                                                if prev_mt is not None and prev_mt != tgt_mt:
                                                                    nc["worker_bounces"] += 1
                                                                last_p[wu.tag] = tgt_mt
                                                elif nc_obj == "probe-harass-disrupt":
                                                    cur_p2_hp = sum(float(u.health) + float(u.shield) for u in p2u)
                                                    nc["p2_dmg_dealt"] = max(float(nc["p2_dmg_dealt"]), float(nc["p2_start_hp_sum"]) - cur_p2_hp)
                                                    if any(math.hypot(float(u.pos.x) - site_nc.cx, float(u.pos.y) - site_nc.cy) <= 4.5 for u in p1u):
                                                        nc["expand_block_loops"] += step_sz
                                                elif nc_obj == "worker-stack-drill":
                                                    if len(cur_ws_nc) >= 3:
                                                        wmx = sum(float(u.pos.x) for u in cur_ws_nc) / len(cur_ws_nc)
                                                        wmy = sum(float(u.pos.y) for u in cur_ws_nc) / len(cur_ws_nc)
                                                        rad = math.sqrt(sum((float(u.pos.x) - wmx) ** 2 + (float(u.pos.y) - wmy) ** 2 for u in cur_ws_nc) / len(cur_ws_nc))
                                                        nc["min_stack_std_rad"] = min(float(nc["min_stack_std_rad"]), rad)
                                                elif nc_obj == "mineral-wall-clear":
                                                    wm_pos = nc.get("wall_start_pos") or []
                                                    live_mpos = [
                                                        (float(u.pos.x), float(u.pos.y))
                                                        for u in obs.raw_data.units
                                                        if u.alliance == 3 and int(u.unit_type) in MINERAL_IDS
                                                    ]
                                                    rem_wm = sum(
                                                        1 for wx, wy in wm_pos
                                                        if any(math.hypot(mx - wx, my - wy) <= 1.8 for mx, my in live_mpos)
                                                    )
                                                    cleared = max(0, len(wm_pos) - rem_wm)
                                                    nc["wall_cleared_cnt"] = cleared
                                                    tgt_p = max(1, int(nc_p.get("target_patches", max(1, len(wm_pos)))))
                                                    if cleared >= tgt_p and nc["clear_loop"] is None:
                                                        nc["clear_loop"] = fe_nc
                                                    for u in p1u:
                                                        dot_u = (float(u.pos.x) - site_nc.cx) * site_nc.ux + (float(u.pos.y) - site_nc.cy) * site_nc.uy
                                                        if dot_u >= 3.0 or math.hypot(float(u.pos.x) - gx_nc, float(u.pos.y) - gy_nc) <= 5.5:
                                                            nc["allies_crossed_tags"].add(int(u.tag))
                                                elif nc_obj == "destructible-rocks":
                                                    if str(nc_p.get("variant", "breach")) == "collapsible-seal":
                                                        ct_pos = nc.get("tower_start_pos") or []
                                                        live_tpos = [
                                                            (float(u.pos.x), float(u.pos.y))
                                                            for u in obs.raw_data.units
                                                            if u.alliance == 3 and int(u.unit_type) in COLLAPSIBLE_TOWER_IDS
                                                        ]
                                                        rem_ct = sum(
                                                            1 for tx, ty in ct_pos
                                                            if any(math.hypot(lx - tx, ly - ty) <= 2.2 for lx, ly in live_tpos)
                                                        )
                                                        if ct_pos and rem_ct < len(ct_pos) and nc["choke_sealed_loop"] is None:
                                                            nc["choke_sealed_loop"] = fe_nc
                                                        if nc["choke_sealed_loop"] is None:
                                                            for e in p2u:
                                                                dot_e = (float(e.pos.x) - site_nc.cx) * site_nc.ux + (float(e.pos.y) - site_nc.cy) * site_nc.uy
                                                                if dot_e <= -2.0:
                                                                    nc["enemy_breached_before_seal"] = True
                                                    else:
                                                        rk_pos = nc.get("rock_start_pos") or []
                                                        live_rpos = [
                                                            (float(u.pos.x), float(u.pos.y))
                                                            for u in obs.raw_data.units
                                                            if u.alliance == 3 and int(u.unit_type) in DESTRUCTIBLE_ROCK_IDS
                                                        ]
                                                        rem_rk = sum(
                                                            1 for rx, ry in rk_pos
                                                            if any(math.hypot(lx - rx, ly - ry) <= 2.2 for lx, ly in live_rpos)
                                                        )
                                                        dest_rk = max(0, len(rk_pos) - rem_rk)
                                                        nc["rocks_destroyed_cnt"] = dest_rk
                                                        tgt_r = max(1, int(nc_p.get("target_rocks", 1)))
                                                        if dest_rk >= tgt_r and nc["clear_loop"] is None:
                                                            nc["clear_loop"] = fe_nc
                                                        for u in p1u:
                                                            dot_u = (float(u.pos.x) - site_nc.cx) * site_nc.ux + (float(u.pos.y) - site_nc.cy) * site_nc.uy
                                                            if dot_u >= 3.5 or math.hypot(float(u.pos.x) - gx_nc, float(u.pos.y) - gy_nc) <= 5.5:
                                                                nc["allies_crossed_tags"].add(int(u.tag))
                                                elif nc_obj == "deployable-wall-control":
                                                    nc["wall_control"].observe(p1u, p2u, site_nc)
                                                elif nc_obj == "worker-only-path":
                                                    for u in cur_ws_nc:
                                                        if math.hypot(float(u.pos.x) - site_nc.cx, float(u.pos.y) - site_nc.cy) <= 3.8:
                                                            nc["worker_crossed_seam"] = True
                                                        dot_u = (float(u.pos.x) - site_nc.cx) * site_nc.ux + (float(u.pos.y) - site_nc.cy) * site_nc.uy
                                                        if (dot_u >= 4.0 or math.hypot(float(u.pos.x) - gx_nc, float(u.pos.y) - gy_nc) <= 4.5) and nc["worker_reached_goal_loop"] is None:
                                                            nc["worker_reached_goal_loop"] = fe_nc
                                                elif nc_obj == "stasis-and-utility":
                                                    var_s = str(nc_p.get("variant", "stasis-place"))
                                                    if var_s == "stasis-defuse":
                                                        live_p2_traps = {int(u.tag) for u in p2u if int(u.unit_type) == 732}
                                                        nc["traps_cleared"] = max(0, len(nc["start_p2_trap_tags"]) - len(nc["start_p2_trap_tags"] & live_p2_traps))
                                                        for u in p1u:
                                                            if math.hypot(float(u.pos.x) - gx_nc, float(u.pos.y) - gy_nc) <= 5.5:
                                                                nc["allies_crossed_tags"].add(int(u.tag))
                                                    elif var_s == "creep-vision":
                                                        if obs.HasField("raw_data") and obs.raw_data.HasField("map_state") and obs.raw_data.map_state.HasField("creep"):
                                                            c_now = sum(bin(b).count("1") for b in obs.raw_data.map_state.creep.data)
                                                            nc["max_creep_tiles"] = max(int(nc["max_creep_tiles"]), c_now)
                                                        nc["pillar_total_ticks"] += 1
                                                        if any(int(u.unit_type) in (106, 129, 82, 1911) and float(u.health) > 0.0 for u in p1u):
                                                            nc["pillar_vision_ticks"] += 1

                                            # Track HP/shield damage or unit deaths for smart no-damage stalemate early-stop
                                            cur_hp = {u.tag: float(u.health) + float(u.shield) for u in (p1u + p2u)}
                                            prev_hp = dstate["prev_unit_hp_map"]
                                            dmg_or_death = any(t not in cur_hp for t in prev_hp) or any(
                                                (t in prev_hp and hp < prev_hp[t] - 0.5) for t, hp in cur_hp.items()
                                            )
                                            if dmg_or_death:
                                                dstate["last_combat_event_loop"] = gl
                                            dstate["prev_unit_hp_map"] = cur_hp

                                            fight_elapsed = gl - dstate["fight_start_loop"]
                                            if scen.focus_check is not None:
                                                dstate["focus"].observe(fight_elapsed, p1u, obs.raw_data.event.dead_units)
                                            if scen.p2_feint_loops is not None and fight_elapsed <= (scen.p2_feint_loops or 48):
                                                sample_feint_defenders(dstate["feint_state"], p1u)
                                            no_dmg_elapsed = gl - dstate["last_combat_event_loop"]
                                            end_reason: str | None = None
                                            ko_side = 0

                                            spell_wait_hold = bool(
                                                scen.expected_abilities
                                                and fight_elapsed < min(scen.max_loops, 240)
                                                and sum(int(dstate["ability_accepted"].get(str(ab), 0)) for ab in
                                                        wire_abilities(scen.expected_abilities, dstate["shroud_id"])) < int(scen.min_expected_casts)
                                            )
                                            if scen.scoring_mode == "mineral-defense":
                                                cleared = p2_wr_f and not p2u and dstate["p2_start_cnt"] > 0
                                                if cleared and scen.measure_recovery:
                                                    dstate.setdefault("rush_clear", (gl, dstate["econ_cur_minerals"]))
                                                tail_eligible = (
                                                    scen.post_clear_tail_loops > 0
                                                    and not scen.measure_recovery
                                                    and not scen.home_workers
                                                    and not scen.p1_natural_units
                                                    and not scen.p2_raid_pairs
                                                    and not scen.breach_arrivals
                                                )
                                                if tail_eligible and not p2u and dstate["p2_start_cnt"] > 0:
                                                    dstate.setdefault("raid_clear_loop", gl)
                                                if not p1u or (len(dstate["econ_cur_worker_tags"]) == 0 and dstate["p1_combat_alive_cnt"] == 0):
                                                    end_reason, ko_side = "ko_eliminated", 2
                                                elif cleared and not scen.measure_recovery:
                                                    end_reason, ko_side = "worker_rush_wiped", 1
                                                elif (
                                                    tail_eligible
                                                    and "raid_clear_loop" in dstate
                                                    and gl - int(dstate["raid_clear_loop"]) >= int(scen.post_clear_tail_loops)
                                                ):
                                                    end_reason, ko_side = "mineral_defense_cleared", 1
                                                elif fight_elapsed >= scen.max_loops:
                                                    end_reason = "mineral_defense_complete"
                                            elif scen.scoring_mode == "worker-runby":
                                                if (scen.fixed_runby_window and p2_sample_loop == gl
                                                        and dstate.get("runby_hall") == 0.0):
                                                    dstate.setdefault("runby_hall_lost", fight_elapsed)
                                                end_reason, ko_side = runby_stop(
                                                    scen, dstate, p1u, fight_elapsed, no_dmg_elapsed
                                                )
                                            elif scen.scoring_mode == "non-combat":
                                                nc_t = dstate.get("nc") or {}
                                                nc_tp = scen.non_combat_params or {}
                                                nc_obj_t = scen.non_combat_objective
                                                if not p1u:
                                                    end_reason, ko_side = "ko_eliminated", 2
                                                elif nc_obj_t == "worker-only-path" and nc_t.get("worker_reached_goal_loop") is not None:
                                                    end_reason = "non_combat_objective_complete"
                                                elif nc_obj_t == "mineral-wall-clear" and nc_t.get("clear_loop") is not None and len(nc_t.get("allies_crossed_tags") or set()) >= int(nc_tp.get("target_cross", 4)):
                                                    end_reason = "non_combat_objective_complete"
                                                elif nc_obj_t == "destructible-rocks" and str(nc_tp.get("variant", "breach")) != "collapsible-seal" and nc_t.get("clear_loop") is not None and len(nc_t.get("allies_crossed_tags") or set()) >= int(nc_tp.get("target_cross", 6)):
                                                    end_reason = "non_combat_objective_complete"
                                                elif nc_obj_t == "stasis-and-utility" and str(nc_tp.get("variant", "")) == "stasis-defuse" and int(nc_t.get("traps_cleared", 0)) >= max(1, int(nc_t.get("start_p2_traps", 2))) and len(nc_t.get("allies_crossed_tags") or set()) >= int(nc_tp.get("target_goal", 6)):
                                                    end_reason = "non_combat_objective_complete"
                                                elif nc_obj_t == "repair-hold" and nc_t.get("repair_struct_tags") and int(nc_t.get("repair_struct_alive", 0)) == 0:
                                                    end_reason, ko_side = "ko_eliminated", 2
                                                elif nc_obj_t == "repair-hold" and not p2u and dstate["p2_start_cnt"] > 0 and int(nc_t.get("repair_struct_alive", 0)) > 0:
                                                    end_reason = "non_combat_objective_complete"
                                                elif nc_obj_t == "building-cleanup" and nc_t.get("float_clear_loop") is not None:
                                                    end_reason = "non_combat_objective_complete"
                                                elif fight_elapsed >= scen.max_loops:
                                                    end_reason = "non_combat_complete"
                                            elif scen.home_workers:
                                                # Keep a fixed economy window across short and long fights.
                                                if fight_elapsed >= scen.max_loops:
                                                    end_reason = "economy_window_complete"
                                            elif scen.fights:
                                                if all(r["result"] != "unresolved" for r in dstate["concurrent"].rows):
                                                    end_reason = "all_fights_resolved"
                                            else:
                                                end_reason, ko_side = combat_stop(
                                                    p1u, p2u, p2_is_dummy, fight_elapsed, spell_wait_hold
                                                )

                                            if end_reason is None and scen.scoring_mode not in ("mineral-defense", "worker-runby", "non-combat"):
                                                has_live_locust_wave = any(u.unit_type in (489, 693) for u in p2u)
                                                if (not rival or fight_elapsed >= scen.max_loops and no_dmg_elapsed >= fight_elapsed) and quiet_stalemate(scen, fight_elapsed, no_dmg_elapsed, has_live_locust_wave):
                                                    end_reason = "no_damage_stalemate"
                                                elif fight_elapsed >= scen.max_loops:
                                                    end_reason = "max_loops"

                                            ended_now, sc2_end_reason, sc2_ko_side = extract_sc2_early_game_end(
                                                resp.status,
                                                resp.observation.player_result,
                                                sc2api_pb2.ended,
                                            )
                                            if ended_now:
                                                dstate["sc2_ended_reason"] = sc2_end_reason
                                                dstate["sc2_ended_ko_side"] = sc2_ko_side
                                                if end_reason is None:
                                                    end_reason = sc2_end_reason
                                                    ko_side = sc2_ko_side

                                            if end_reason is not None:
                                                finalize_current_round(gl, end_reason=end_reason, ko_winner_side=ko_side)
                                                dstate["scen_idx"] += 1
                                                if ended_now or dstate["scen_idx"] >= len(scenarios):
                                                    dstate["phase"] = "done"
                                                    dstate["done"].set()
                                                else:
                                                    survivors = [
                                                        u for u in obs.raw_data.units
                                                        if u.alliance in (1, 4) and u.tag not in dstate["orig_th_tags"]
                                                    ]
                                                    if survivors:
                                                        defer_broodling_cleanup(dstate, gl, (u.unit_type for u in survivors))
                                                        kill_tags = [u.tag for u in survivors]
                                                        await rpc(sc2_ws, sc2api_pb2.Request(
                                                            debug=sc2api_pb2.RequestDebug(
                                                                debug=[debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=kill_tags))]
                                                            )
                                                        ))
                                                    dstate["p2_clear_ok"] = False
                                                    dstate["phase"] = "clearing"
                                                    dstate["phase_start_loop"] = gl

                                if req.HasField("observation") and resp.HasField("observation"):
                                    cur_scen_obs = scenarios[min(dstate["scen_idx"], len(scenarios) - 1)] if scenarios else None
                                    keep_p2_th = bool(cur_scen_obs is not None and cur_scen_obs.use_p2_main_base)
                                    strip_hidden_enemy_townhall_from_obs(
                                        resp.observation.observation,
                                        dstate["p2_orig_th_tag"],
                                        keep_enemy_th=keep_p2_th,
                                        enemy_orig_th_pos=dstate["p2_orig_th_pos"],
                                    )
                                    hide_setup_contacts(dstate, resp.observation.observation)
                                    set_squad_playable(playable1, dstate)
                                    # Clients that validate step continuity need every
                                    # setup observation. Their orders remain suppressed.
                                    if challenger and not os.environ.get("DRILL_CONTINUOUS_CLOCK"):
                                        if not initial_frame and not duel_playable(dstate) and not dstate["done"].is_set():
                                            advance_setup = True
                                            continue
                                        initial_frame = False
                                    if "contact_types" in dstate:
                                        observe_drill_contact(dstate, resp.observation.observation)

                                if req.HasField("observation") and resp.HasField("observation") and dstate["phase"] == "fighting" and not dstate["done"].is_set():
                                    await dstate["order_evidence"].sample_choices(
                                        resp.observation.observation, rpc, sc2_ws, sc2api_pb2,
                                        recast=scenarios[dstate["scen_idx"]].min_expected_casts > 1,
                                    )
                                if blocked:
                                    from s2clientprotocol import error_pb2
                                    for index in blocked:
                                        resp.action.result.insert(index, error_pb2.NotSupported)
                                if challenger and req.HasField("id"):
                                    resp.id = req.id
                                payload = resp.SerializeToString()
                                if capture is not None:
                                    capture.exchange(msg.data, payload, capture.record(resp, payload))
                                await bot_ws.send_bytes(payload)
                                if req.HasField("observation") and resp.HasField("observation") and dstate["phase"] == "fighting":
                                    dstate["order_evidence"].observe(resp.observation.observation)
                                    if "opening_trial" in dstate:
                                        dstate["opening_trial"].observe(
                                            resp.observation.observation, COMBAT_IDS,
                                            dstate["p2_own_units"], dstate["p2_own_units_loop"],
                                        )
                                    dstate["last_obs_sent_ts"] = time.monotonic()
                                if dstate["done"].is_set():
                                    break
                        except Exception as exc:
                            dstate["errors"].append(f"p1_ws: {type(exc).__name__}: {exc}")
                        finally:
                            _ensure_active_round_finalized("early_match_end")
                            dstate["done"].set()
                        return bot_ws

                    app1 = web.Application()
                    app1.router.add_get("/sc2api", duel_ws_handler)
                    runner1 = web.AppRunner(app1)
                    await runner1.setup()
                    site1 = web.TCPSite(runner1, "127.0.0.1", PROXY_PORT_1)
                    await site1.start()

                    runner2: web.AppRunner | None = None
                    p2_task: asyncio.Task[Any] | None = None
                    bot_proc2: subprocess.Popen[bytes] | None = None
                    bot_log2 = None

                    batch_allow_macro = any(s.allow_macro for s in scenarios)
                    bot_env = dict(os.environ)
                    bot_env["MOTHMAN_TRACE_SQUADS"] = "1"
                    def player_env(side: str, marker: Path) -> dict[str, str]:
                        env = apply_pro_policy_env(dict(bot_env, MOTHMAN_TRACE_PLAYABLE=str(marker)), side)
                        env.pop("MOTHMAN_TRACE_ORDERS_FILE", None)
                        if env.get("MOTHMAN_TRACE_ORDERS") == "1" and args.stream_jsonl:
                            # Concurrent containers may share a progress stream.
                            stream = Path(args.stream_jsonl)
                            with tempfile.NamedTemporaryFile(dir=stream.parent, delete=False,
                                    prefix=f"{stream.stem}.{side}.orders.", suffix=".jsonl") as trace:
                                env["MOTHMAN_TRACE_ORDERS_FILE"] = trace.name
                        return env

                    if not batch_allow_macro:
                        bot_env["MOTHMAN_SKIP_BUILD_ORDER"] = "1"

                    if opp_mode == "self":
                        app2 = web.Application()
                        app2.router.add_get("/sc2api", duel_ws_handler_p2)
                        runner2 = web.AppRunner(app2)
                        await runner2.setup()
                        site2 = web.TCPSite(runner2, "127.0.0.1", PROXY_PORT_2)
                        await site2.start()
                        bot_cmd2 = build_mothman_bot_cmd(
                            bot_name=bname2,
                            proxy_port=PROXY_PORT_2,
                            start_port=8190,
                            opponent_id=bname1,
                            allow_macro=batch_allow_macro,
                        )
                        assert bot_dir2 is not None
                        if rival:
                            bot_cmd2 = challenger_command(
                                rival,
                                bot_dir2,
                                PROXY_PORT_2,
                                "player-one",
                                second=True,
                                combat_policy=os.environ.get("DRILL_P2_COMBAT_POLICY", ""),
                            )
                        bot_log2 = (bot_dir2 / "bot.log").open("wb")
                        bot_proc2 = subprocess.Popen(
                            bot_cmd2, cwd=str(bot_dir2), env=player_env("p2", playable2),
                            stdout=bot_log2, stderr=subprocess.STDOUT,
                        )
                    else:
                        p2_task = asyncio.create_task(p2_aggressive_micro_loop())

                    if challenger:
                        bot_cmd1 = challenger_command(
                            challenger,
                            bot_dir1,
                            PROXY_PORT_1,
                            p2_label,
                            combat_policy=os.environ.get("DRILL_P1_COMBAT_POLICY", ""),
                        )
                    else:
                        bot_cmd1 = build_mothman_bot_cmd(
                            bot_name=bname1,
                            proxy_port=PROXY_PORT_1,
                            start_port=8090,
                            opponent_id=p2_label,
                            allow_macro=batch_allow_macro,
                        )
                    bot_log1 = (bot_dir1 / "bot.log").open("wb")
                    bot_proc1 = subprocess.Popen(
                        bot_cmd1, cwd=str(bot_dir1), env=player_env("p1", playable1),
                        stdout=bot_log1, stderr=subprocess.STDOUT,
                    )
                    async def _watch_done_or_crash() -> None:
                        wall_budget = max(240.0, 35.0 * max(1, len(scenarios)))
                        if challenger:
                            wall_budget = max(90.0, 45.0 * len(scenarios))
                        deadline = time.monotonic() + wall_budget
                        while not dstate["done"].is_set():
                            if time.monotonic() >= deadline:
                                raise TimeoutError(f"Arena duel exceeded {wall_budget:.0f}s wall timeout ({len(scenarios)} scenarios)")
                            if bot_proc1.poll() is not None and not dstate["done"].is_set():
                                if not (bot_proc1.returncode == 0 and dstate.get("sc2_ended_reason")):
                                    dstate["errors"].append(f"bot_proc1 exited prematurely rc={bot_proc1.returncode}")
                                dstate["done"].set()
                                return
                            if bot_proc2 is not None and bot_proc2.poll() is not None and not dstate["done"].is_set():
                                if not (bot_proc2.returncode == 0 and dstate.get("sc2_ended_reason")):
                                    dstate["errors"].append(f"bot_proc2 exited prematurely rc={bot_proc2.returncode}")
                                dstate["done"].set()
                                return
                            if p2_task is not None and p2_task.done() and not dstate["done"].is_set():
                                exc = p2_task.exception() if not p2_task.cancelled() else None
                                dstate["errors"].append(f"p2_task stopped early: {exc!r}")
                                dstate["done"].set()
                                return
                            try:
                                await asyncio.wait_for(dstate["done"].wait(), timeout=0.25)
                            except asyncio.TimeoutError:
                                pass

                    try:
                        await _watch_done_or_crash()
                    finally:
                        dstate["done"].set()
                        if p2_task is not None:
                            p2_task.cancel()
                        for bp in (bot_proc1, bot_proc2):
                            if bp is not None:
                                bp.terminate()
                                try:
                                    bp.wait(timeout=3.0)
                                except Exception:
                                    bp.kill()
                        bot_log1.close()
                        if bot_log2 is not None:
                            bot_log2.close()
                        await runner1.cleanup()
                        if runner2 is not None:
                            await runner2.cleanup()
                        if p2_task is not None:
                            try:
                                await p2_task
                            except (asyncio.CancelledError, Exception):
                                pass

                    setup = dstate.get("combat_setup")
                    if setup and not setup.playable.is_set():
                        raise RuntimeError(f"Combat setup failed before play: {dstate['errors']}")
                    if "rejected_start" in dstate:
                        print(json.dumps({"rejected_start": dstate["rejected_start"]}))
                        return 0
                    _ensure_active_round_finalized("early_match_end")
                    replay_bytes = 0
                    if getattr(args, "save_replay_path", ""):
                        save_resp = await rpc(
                            sc2_ws,
                            sc2api_pb2.Request(save_replay=sc2api_pb2.RequestSaveReplay()),
                            timeout=30.0,
                        )
                        if not (save_resp.HasField("save_replay") and save_resp.save_replay.data):
                            raise RuntimeError(f"RequestSaveReplay returned empty data for race={our_race}")
                        rp = Path(args.save_replay_path)
                        rp.parent.mkdir(parents=True, exist_ok=True)
                        rp.write_bytes(save_resp.save_replay.data)
                        replay_bytes = len(save_resp.save_replay.data)
                        if capture is not None and dstate["results"]:
                            game, = dstate["results"]
                            game["duel_inputs"] = capture.finish(
                                save_resp.save_replay.data, our_race, game, batch_allow_macro
                            )

                    res = dstate["results"]
                    # The compact progress stream precedes log closure. Persist
                    # both sides in the final scenario records before aggregation.
                    attach_squad_events(res, "p1", Path(bot_log1.name))
                    p1_pol_tel = extract_bot_policy_telemetry(Path(bot_log1.name))
                    p2_pol_tel: dict[str, Any] = {}
                    if bot_log2 is not None:
                        attach_squad_events(res, "p2", Path(bot_log2.name))
                        p2_pol_tel = extract_bot_policy_telemetry(Path(bot_log2.name))
                    bot_policy_meta: dict[str, Any] = {}
                    if p1_pol_tel.get("resolved_combat_policy"):
                        bot_policy_meta["p1_resolved_combat_policy"] = p1_pol_tel["resolved_combat_policy"]
                    if p1_pol_tel.get("pro_weights_sha256"):
                        bot_policy_meta["p1_reported_pro_weights_sha256"] = p1_pol_tel["pro_weights_sha256"]
                    if p2_pol_tel.get("resolved_combat_policy"):
                        bot_policy_meta["p2_resolved_combat_policy"] = p2_pol_tel["resolved_combat_policy"]
                    if p2_pol_tel.get("pro_weights_sha256"):
                        bot_policy_meta["p2_reported_pro_weights_sha256"] = p2_pol_tel["pro_weights_sha256"]
                    if bot_policy_meta:
                        for row in res:
                            row.update(bot_policy_meta)
                    win_tag = "Mothman-P1" if opp_mode == "self" else "Mothman"
                    wins = sum(1 for s in res if s["winner"] == win_tag)
                    tot_p1 = sum(s["p1_lost_val"] for s in res)
                    tot_p2 = sum(s["p2_lost_val"] for s in res)
                    report: dict[str, Any] = {
                        "mode": "duel",
                        "opponent_mode": opp_mode,
                        "engine": "SC2_x64_Base75689",
                        "rev_id": in_container_rev_meta["rev_id"],
                        "commit_id": in_container_rev_meta["commit_id"],
                        "rev_label": in_container_rev_meta["rev_label"],
                        "bot": bname1,
                        "p2_bot": p2_label,
                        "race": our_race,
                        "enemy_race": enemy_race if opp_mode == "self" else "mixed",
                        "map": args.map,
                        "sc2_boot_ms": boot_ms,
                        "total_wall_ms": round((time.monotonic() - t_start) * 1000.0, 1),
                        "summary": {
                            "total": len(res),
                            "mothman_wins": wins,
                            "agg_trade_ratio": round(tot_p2 / max(1.0, tot_p1), 2) if tot_p1 > 0 else 99.0,
                        },
                        "scenarios": res,
                    }
                    if bot_policy_meta:
                        report.update(bot_policy_meta)
                    if dstate["errors"] or not res or (challenger and any(r.get("end_reason") == "early_match_end" for r in res)):
                        report["debug_phase"] = dstate["phase"]
                        report["debug_errors"] = dstate["errors"]
                        try:
                            report["bot1_log_tail"] = (bot_dir1 / "bot.log").read_text(encoding="utf-8", errors="ignore")[-1200:]
                        except Exception:
                            pass
                        if bot_dir2 is not None:
                            try:
                                report["bot2_log_tail"] = (bot_dir2 / "bot.log").read_text(encoding="utf-8", errors="ignore")[-1200:]
                            except Exception:
                                pass
                    if getattr(args, "save_replay_path", ""):
                        report["replay_path"] = args.save_replay_path
                        report["replay_bytes"] = replay_bytes
                    print(json.dumps(report, indent=2))
                    return 0
                finally:
                    sc2_proc2.terminate()
                    try:
                        sc2_proc2.wait(timeout=3.0)
                    except Exception:
                        sc2_proc2.kill()

            # --- Standalone RequestDebug Probe Mode ---
            primary_race = scenarios[0].our_race
            enemy_race = scenarios[0].enemy_race
            cg = sc2api_pb2.RequestCreateGame(
                local_map=sc2api_pb2.LocalMap(map_path=args.map),
                realtime=False,
                disable_fog=True,
            )
            p1 = cg.player_setup.add()
            p1.type = sc2api_pb2.Participant
            p1.race = RACE_ENUM.get(primary_race, common_pb2.Protoss)
            p2 = cg.player_setup.add()
            p2.type = sc2api_pb2.Computer
            p2.race = RACE_ENUM.get(enemy_race, common_pb2.Terran)
            p2.difficulty = sc2api_pb2.VeryEasy
            cg_resp = await rpc(sc2_ws, sc2api_pb2.Request(create_game=cg))
            if cg_resp.HasField("create_game") and cg_resp.create_game.HasField("error"):
                raise RuntimeError(f"CreateGame failed: {cg_resp.create_game.error_details}")

            jg = sc2api_pb2.RequestJoinGame(
                race=RACE_ENUM.get(primary_race, common_pb2.Protoss),
                options=sc2api_pb2.InterfaceOptions(
                    raw=True,
                    score=True,
                    show_cloaked=True,
                    show_burrowed_shadows=True,
                ),
            )
            await rpc(sc2_ws, sc2api_pb2.Request(join_game=jg))
            gi_resp = await rpc(sc2_ws, sc2api_pb2.Request(game_info=sc2api_pb2.RequestGameInfo()))
            an = MapTerrainAnalyzer(gi_resp.game_info)
            arena_cx, arena_cy = an.sites["open"].cx, an.sites["open"].cy

            await rpc(sc2_ws, sc2api_pb2.Request(
                debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(game_state=debug_pb2.show_map)])
            ))
            await rpc(sc2_ws, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=2)))

            results: list[dict[str, Any]] = []
            observed_wcd: list[float] = []
            for scen in scenarios[:3]:
                st0 = time.monotonic()
                obs_resp = await rpc(sc2_ws, sc2api_pb2.Request(observation=sc2api_pb2.RequestObservation()))
                kill_tags = [u.tag for u in obs_resp.observation.observation.raw_data.units if u.alliance in (1, 4) and u.unit_type not in TOWNHALL_IDS]
                if kill_tags:
                    await rpc(sc2_ws, sc2api_pb2.Request(
                        debug=sc2api_pb2.RequestDebug(debug=[debug_pb2.DebugCommand(kill_unit=debug_pb2.DebugKillUnit(tag=kill_tags))])
                    ))
                    await rpc(sc2_ws, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=2)))
                dbg_cmds = []
                for uname, cnt, dx, dy in scen.p1_units:
                    sx, sy = an.resolve_spawn_point(scen, uname, dx, dy)
                    dbg_cmds.append(debug_pb2.DebugCommand(
                        create_unit=debug_pb2.DebugCreateUnit(unit_type=UNIT_IDS[uname], owner=1, pos=common_pb2.Point2D(x=sx, y=sy), quantity=cnt)
                    ))
                for uname, cnt, dx, dy in scen.p2_units:
                    sx, sy = an.resolve_spawn_point(scen, uname, dx, dy)
                    dbg_cmds.append(debug_pb2.DebugCommand(
                        create_unit=debug_pb2.DebugCreateUnit(unit_type=UNIT_IDS[uname], owner=2, pos=common_pb2.Point2D(x=sx, y=sy), quantity=cnt)
                    ))
                await rpc(sc2_ws, sc2api_pb2.Request(debug=sc2api_pb2.RequestDebug(debug=dbg_cmds)))
                await rpc(sc2_ws, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=2)))

                obs0 = (await rpc(sc2_ws, sc2api_pb2.Request(observation=sc2api_pb2.RequestObservation()))).observation.observation
                site = an.scenario_site(scen)
                p1_start = [u for u in obs0.raw_data.units if u.alliance == 1 and u.unit_type not in TOWNHALL_IDS and math.hypot(u.pos.x - site.cx, u.pos.y - site.cy) < 35.0]
                p2_start = [u for u in obs0.raw_data.units if u.alliance == 4 and u.unit_type not in TOWNHALL_IDS and math.hypot(u.pos.x - site.cx, u.pos.y - site.cy) < 35.0]
                p1_alive, p2_alive = p1_start, p2_start
                loops_run = 0
                while loops_run < scen.max_loops and p1_alive and p2_alive:
                    ex = sum(u.pos.x for u in p2_alive) / len(p2_alive)
                    ey = sum(u.pos.y for u in p2_alive) / len(p2_alive)
                    act = sc2api_pb2.Action(action_raw=raw_pb2.ActionRaw(unit_command=raw_pb2.ActionRawUnitCommand(
                        ability_id=23, target_world_space_pos=common_pb2.Point2D(x=ex, y=ey), unit_tags=[u.tag for u in p1_alive]
                    )))
                    await rpc(sc2_ws, sc2api_pb2.Request(action=sc2api_pb2.RequestAction(actions=[act])))
                    await rpc(sc2_ws, sc2api_pb2.Request(step=sc2api_pb2.RequestStep(count=max(1, args.step_size))))
                    loops_run += max(1, args.step_size)
                    obs_now = (await rpc(sc2_ws, sc2api_pb2.Request(observation=sc2api_pb2.RequestObservation()))).observation.observation
                    p1_alive = [u for u in obs_now.raw_data.units if u.alliance == 1 and u.unit_type not in TOWNHALL_IDS and math.hypot(u.pos.x - site.cx, u.pos.y - site.cy) < 38.0]
                    p2_alive = [u for u in obs_now.raw_data.units if u.alliance == 4 and u.unit_type not in TOWNHALL_IDS and math.hypot(u.pos.x - site.cx, u.pos.y - site.cy) < 38.0]
                    for u in p1_alive:
                        if u.weapon_cooldown > 0.0:
                            observed_wcd.append(round(float(u.weapon_cooldown), 3))
                results.append({
                    "id": scen.id,
                    "terrain": scen.terrain,
                    "p1_start_cnt": len(p1_start),
                    "p2_start_cnt": len(p2_start),
                    "p1_alive_cnt": len(p1_alive),
                    "p2_alive_cnt": len(p2_alive),
                    "loops_simulated": loops_run,
                    "wall_ms": round((time.monotonic() - st0) * 1000.0, 1),
                })

            print(json.dumps({
                "mode": "probe",
                "engine": "SC2_x64_Base75689",
                "sc2_boot_ms": boot_ms,
                "total_wall_ms": round((time.monotonic() - t_start) * 1000.0, 1),
                "weapon_cooldown_in_game_loops_confirmed": (max(observed_wcd) > 5.0) if observed_wcd else False,
                "observed_weapon_cooldown_sample": observed_wcd[:10],
                "scenarios": results,
            }, indent=2))
            return 0
    finally:
        sc2_proc.terminate()
        try:
            sc2_proc.wait(timeout=3.0)
        except Exception:
            sc2_proc.kill()


def main() -> int:
    parser = argparse.ArgumentParser(description="Real-SC2_x64 RequestDebug Micro Skirmish Arena 3.0")
    parser.add_argument("--in-container", action="store_true")
    parser.add_argument("--command-control", choices=("passive", "no-move-after-attack"),
                        help="Diagnostic only. Block unit commands or block Move after the first attack request.")
    parser.add_argument("--opening-trial", choices=("attack", "retreat"),
                        help="Compare one opening order in isolated seeded dummy duels only")
    parser.add_argument("--duel-seed", type=int, help="SC2 seed for isolated paired duels")
    parser.add_argument("--two-base-release-loop", type=int,
                        help="Fix the first owner observation in one seeded two-base duel")
    parser.add_argument("--start-file", help="First player spawn per scenario for paired duels")
    parser.add_argument("--expected-start", type=float, nargs=2, help=argparse.SUPPRESS)
    parser.add_argument("--list", action="store_true", help="List matching scenarios & category/tier/race counts and exit")
    parser.add_argument("--validate", action="store_true", help="Validate entire scenario catalog (IDs, units, upgrades, transports, categories) and exit")
    parser.add_argument("--mode", choices=["probe", "duel"], default="duel")
    parser.add_argument("--opponent", choices=["dummy", "self"], default="self", help="Use live play by default. Scripted diagnostics require an explicit opt-in.")
    parser.add_argument("--dummy-ravager-bile", action="store_true",
                        help="Let the focus-fire dummy cast Corrosive Bile at visible targets. "
                             "Report cast receipts and distinct effect positions seen by player one.")
    parser.add_argument("--suite", choices=["core", "all", ""], default="", help="Scenario suite: core (~65 flagships across all categories, default for unfiltered runs) or all (all 200+ scenarios)")
    parser.add_argument("--category", default="", help=f"Optional comma-separated filter on scenario category ({', '.join(VALID_CATEGORIES)})")
    parser.add_argument("--race", default="all", help="Protoss | Terran | Zerg | all")
    parser.add_argument("--enemy-race", default="", help="Optional filter on scenario enemy_race")
    parser.add_argument("--challenger", default="", help="Use a roster bot as player one")
    parser.add_argument("--rival-arena", default="", help="Optional frozen opponent package directory")
    parser.add_argument("--rival", default="", help="Use a live roster bot as player two in a seeded self-play duel")
    parser.add_argument("--p1-policy", choices=["", *PRO_POLICY_CHOICES], default="", help="Optional combat policy override for P1 (MOTHMAN_COMBAT_POLICY)")
    parser.add_argument("--p2-policy", choices=["", *PRO_POLICY_CHOICES], default="", help="Optional combat policy override for P2 (MOTHMAN_COMBAT_POLICY)")
    parser.add_argument("--pro-weights", default="", help="Optional host JSON weights file mounted read-only for both P1 and P2")
    parser.add_argument("--p1-pro-weights", default="", help="Optional host JSON weights file mounted read-only for P1 (overrides --pro-weights)")
    parser.add_argument("--p2-pro-weights", default="", help="Optional host JSON weights file mounted read-only for P2 (overrides --pro-weights)")
    parser.add_argument("--p1-temperature", default="", help="Optional sampling temperature for P1 (MOTHMAN_PRO_TEMPERATURE)")
    parser.add_argument("--p2-temperature", default="", help="Optional sampling temperature for P2 (MOTHMAN_PRO_TEMPERATURE)")
    parser.add_argument("--p1-pro-seed", default="", help="Optional policy RNG seed for P1 (MOTHMAN_PRO_SEED)")
    parser.add_argument("--p2-pro-seed", default="", help="Optional policy RNG seed for P2 (MOTHMAN_PRO_SEED)")
    parser.add_argument("--log-pro-trajectories", action="store_true", default=False, help="Opt-in dual-side live policy JSONL trajectory logging (p1_pro_traj.jsonl, p2_pro_traj.jsonl)")
    parser.add_argument("--pro-traj-dir", default="", help="Optional host output directory for p1_pro_traj.jsonl and p2_pro_traj.jsonl (defaults to --out parent dir)")
    parser.add_argument("--scenarios", default="", help="Optional path to arena scenarios JSON catalog (defaults to tools/arena-scenarios.json)")
    parser.add_argument("--scenario", default="", help="Optional case-insensitive substring filter on scenario ID (e.g. 'p04' or 'burrow')")
    parser.add_argument("--terrain", default="", help=f"Optional filter on scenario terrain ({' | '.join(VALID_TERRAINS)})")
    parser.add_argument("--source", default="", help="Optional filter on scenario source (core | match-forensics | pro-db | pattern-coverage | replay-extract | custom)")
    parser.add_argument("--tier", choices=["canonical", "regression", "econ-harass", "non-combat", "all"], default="all", help="Optional filter on scenario tier (canonical | regression | econ-harass | non-combat | all)")
    parser.add_argument("--workers", type=int, default=3, help="Max parallel containers / 3D render workers (default: 3)")
    parser.add_argument("--map", default=DEFAULT_MAP)
    parser.add_argument("--step-size", type=int, default=4)
    parser.add_argument("--image", default=DEFAULT_IMAGE)
    parser.add_argument("--repo-dir", default=str(DEFAULT_REPO_DIR))
    parser.add_argument("--maps-dir", default=str(DEFAULT_MAPS_DIR))
    parser.add_argument("--arena-dir", default=str(DEFAULT_ARENA_DIR))
    parser.add_argument("--out", "--json-out", dest="out", default="", help="Output JSON report path")
    parser.add_argument("--compare", "--compare-baseline", dest="compare", default="", help="Optional baseline JSON path to emit A/B delta & spell-verification comparison")
    parser.add_argument("--render-dir", default="", help="Optional output directory to render real-3D SC2_x64 full-length MP4/WebP clips + Peak PNGs for all duels")
    parser.add_argument("--save-replays-dir", default="", help="Optional host directory to save raw .SC2Replay files from duels")
    parser.add_argument("--render-step", type=int, default=2, help="SC2 game loops per rendered 3D frame (default: 2)")
    parser.add_argument("--render-fps", type=int, default=16, help="Output 3D video FPS (default: 16)")
    parser.add_argument("--video-format", choices=["mp4", "webp"], default=DEFAULT_VIDEO_FORMAT, help="Output 3D video container/codec: mp4 (default H.264) or webp")
    parser.add_argument("--max-render-frames", type=int, default=DEFAULT_MAX_RENDER_FRAMES, help="Max rendered 3D frames per duel (default: 480 = full 960 loops @ step=2)")
    parser.add_argument("--scenario-ids", default="", help="Optional comma-separated exact scenario IDs to run")
    parser.add_argument("--shard-index", type=int, default=0, help="0-based shard index for deterministic scenario sharding (default: 0)")
    parser.add_argument("--shard-count", type=int, default=1, help="Total shard count for deterministic interleaved scenario sharding (default: 1)")
    parser.add_argument("--stream-jsonl", default="", help="Optional JSONL path to append and flush one compact record per completed scenario")
    parser.add_argument("--save-replay-path", default="", help=argparse.SUPPRESS)
    parser.add_argument("--capture-inputs", action="store_true",
                        help="Save player one inputs beside each replay for drill_orders.py")
    parser.add_argument("--rev-id", default="", help=argparse.SUPPRESS)
    parser.add_argument("--commit-id", default="", help=argparse.SUPPRESS)
    parser.add_argument("--rev-label", default="", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.dummy_ravager_bile and (args.mode != "duel" or args.opponent != "dummy"):
        parser.error("--dummy-ravager-bile requires a dummy duel")
    if args.capture_inputs and (args.mode != "duel" or not (
            args.save_replay_path if args.in_container else args.save_replays_dir)):
        parser.error("--capture-inputs requires duel mode and --save-replays-dir")
    if args.duel_seed is not None and (args.mode != "duel" or not 0 < args.duel_seed < 2**32):
        parser.error("--duel-seed requires a duel and a positive uint32")
    if args.command_control and (
        not args.duel_seed or args.opponent != "dummy" or not args.scenario_ids
        or args.opening_trial or args.challenger or args.capture_inputs
    ):
        parser.error("Command controls require a seeded Mothman dummy duel without other interventions")
    if args.opening_trial and (not args.duel_seed or args.opponent != "dummy" or not args.scenario_ids):
        parser.error("Opening trials require selected seeded dummy duels")
    if args.two_base_release_loop is not None and (
            not args.duel_seed or args.step_size != 4
            or len([s for s in args.scenario_ids.split(",") if s.strip()]) != 1
            or args.two_base_release_loop <= 0 or args.two_base_release_loop % 4):
        parser.error("--two-base-release-loop needs one seeded scenario, step size four and a positive multiple of four")
    if (args.start_file or args.expected_start) and args.duel_seed is None:
        parser.error("Spawn matching requires --duel-seed")
    if args.in_container:
        return asyncio.run(run_in_container(args))
    return run_host_driver(args)


if __name__ == "__main__":
    raise SystemExit(main())
