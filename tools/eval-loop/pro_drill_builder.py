"""Build pro-authentic and film-room tactics drill suites from train/validation replays.

Strictly excludes all held-out 2026 test origins and reserved expansion_contacts.json
origins. Preserves real pro unit compositions (including air and casters), dispersed
concave spawn geometry, inferred upgrades, realistic caster energy on both sides,
Base75689 compatibility tags, and multi-map diversity.
"""

from __future__ import annotations

import argparse
import bisect
import csv
import gzip
import hashlib
import importlib.util
import json
import math
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parents[2]
ARENA_SCRIPT = REPO / "tools" / "sc2-tactics-arena.py"
DEFAULT_EXPANSION_CONTACTS = Path(__file__).resolve().with_name("expansion_contacts.json")
ALLOWED_DEV_SPLITS = ("train", "validation")

MATCHUPS = ("PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ")
RACE_NAME = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
WORKER_NAME = {"P": "probe", "T": "scv", "Z": "drone"}

# Replay tracker CamelCase unit names -> arena UNIT_IDS canonical names.
# Intentionally excludes Base75689-incompatible units (Cyclone, Raven, Mothership)
# and non-combat structures/beacons/eggs/larvae so extracted drills stay clean.
REPLAY_TO_ARENA_UNIT: dict[str, str] = {
    # Terran
    "Marine": "marine",
    "Reaper": "reaper",
    "Marauder": "marauder",
    "Medivac": "medivac",
    "SiegeTank": "siege-tank",
    "SiegeTankSieged": "siege-tank-sieged",
    "Hellion": "hellion",
    "HellionTank": "hellbat",
    "Ghost": "ghost",
    "Thor": "thor",
    "ThorAP": "thor-ap",
    "VikingFighter": "viking-fighter",
    "VikingAssault": "viking-assault",
    "Banshee": "banshee",
    "WidowMine": "widow-mine",
    "WidowMineBurrowed": "widow-mine-burrowed",
    "Liberator": "liberator",
    "LiberatorAG": "liberator-ag",
    "Battlecruiser": "battlecruiser",
    # Protoss
    "Zealot": "zealot",
    "Stalker": "stalker",
    "Sentry": "sentry",
    "Adept": "adept",
    "Immortal": "immortal",
    "Colossus": "colossus",
    "Disruptor": "disruptor",
    "HighTemplar": "high-templar",
    "DarkTemplar": "dark-templar",
    "Archon": "archon",
    "Phoenix": "phoenix",
    "Oracle": "oracle",
    "VoidRay": "void-ray",
    "Carrier": "carrier",
    "Tempest": "tempest",
    "Observer": "observer",
    "WarpPrism": "warp-prism",
    # Zerg
    "Zergling": "zergling",
    "Baneling": "baneling",
    "Roach": "roach",
    "Ravager": "ravager",
    "Hydralisk": "hydralisk",
    "Mutalisk": "mutalisk",
    "Corruptor": "corruptor",
    "Queen": "queen",
    "Ultralisk": "ultralisk",
    "Infestor": "infestor",
    "Viper": "viper",
    "BroodLord": "brood-lord",
    "LurkerMP": "lurker-mp",
    "LurkerMPBurrowed": "lurker-mp-burrowed",
    "Overseer": "overseer",
}

UNIT_RACE: dict[str, str] = {
    # Terran
    "marine": "Terran",
    "reaper": "Terran",
    "marauder": "Terran",
    "medivac": "Terran",
    "siege-tank": "Terran",
    "siege-tank-sieged": "Terran",
    "hellion": "Terran",
    "hellbat": "Terran",
    "ghost": "Terran",
    "thor": "Terran",
    "thor-ap": "Terran",
    "viking-fighter": "Terran",
    "viking-assault": "Terran",
    "banshee": "Terran",
    "widow-mine": "Terran",
    "widow-mine-burrowed": "Terran",
    "liberator": "Terran",
    "liberator-ag": "Terran",
    "battlecruiser": "Terran",
    # Protoss
    "zealot": "Protoss",
    "stalker": "Protoss",
    "sentry": "Protoss",
    "adept": "Protoss",
    "immortal": "Protoss",
    "colossus": "Protoss",
    "disruptor": "Protoss",
    "high-templar": "Protoss",
    "dark-templar": "Protoss",
    "archon": "Protoss",
    "phoenix": "Protoss",
    "oracle": "Protoss",
    "void-ray": "Protoss",
    "carrier": "Protoss",
    "tempest": "Protoss",
    "observer": "Protoss",
    "warp-prism": "Protoss",
    # Zerg
    "zergling": "Zerg",
    "baneling": "Zerg",
    "roach": "Zerg",
    "ravager": "Zerg",
    "hydralisk": "Zerg",
    "mutalisk": "Zerg",
    "corruptor": "Zerg",
    "queen": "Zerg",
    "ultralisk": "Zerg",
    "infestor": "Zerg",
    "viper": "Zerg",
    "brood-lord": "Zerg",
    "lurker-mp": "Zerg",
    "lurker-mp-burrowed": "Zerg",
    "overseer": "Zerg",
}

# Tactical role depth layers for realistic pro concave formation:
# 0 = frontline/melee, 1 = ranged core, 2 = artillery/caster/support/air
UNIT_LAYER: dict[str, int] = {
    "zealot": 0,
    "zergling": 0,
    "baneling": 0,
    "ultralisk": 0,
    "hellbat": 0,
    "hellion": 0,
    "reaper": 0,
    "marauder": 0,
    "roach": 0,
    "archon": 0,
    "dark-templar": 0,
    "marine": 1,
    "stalker": 1,
    "adept": 1,
    "immortal": 1,
    "ravager": 1,
    "hydralisk": 1,
    "queen": 1,
    "thor": 1,
    "thor-ap": 1,
    "viking-assault": 1,
    "widow-mine": 1,
    "widow-mine-burrowed": 1,
    "lurker-mp": 1,
    "lurker-mp-burrowed": 1,
    "sentry": 2,
    "colossus": 2,
    "disruptor": 2,
    "high-templar": 2,
    "phoenix": 2,
    "oracle": 2,
    "void-ray": 2,
    "carrier": 2,
    "tempest": 2,
    "observer": 2,
    "warp-prism": 2,
    "medivac": 2,
    "siege-tank": 2,
    "siege-tank-sieged": 2,
    "ghost": 2,
    "viking-fighter": 2,
    "banshee": 2,
    "liberator": 2,
    "liberator-ag": 2,
    "battlecruiser": 2,
    "mutalisk": 2,
    "corruptor": 2,
    "infestor": 2,
    "viper": 2,
    "brood-lord": 2,
    "overseer": 2,
}

# Realistic starting caster energy by unit type (avoids flat 120/140 on every unit).
CASTER_ENERGY: dict[str, float] = {
    "queen": 50.0,
    "sentry": 75.0,
    "oracle": 60.0,
    "phoenix": 65.0,
    "high-templar": 100.0,
    "ghost": 100.0,
    "medivac": 100.0,
    "banshee": 75.0,
    "infestor": 100.0,
    "viper": 125.0,
}

# Units disallowed in concurrent fights[] (PURE_UNARMED_IDS in sc2-tactics-arena.py,
# plus carrier which triggers stage_carrier_opening single-tick RequestDebug dispatch
# and cannot refill Interceptors cleanly across simultaneous fronts).
CONCURRENT_DISALLOWED_UNITS = {
    "medivac",
    "observer",
    "warp-prism",
    "overseer",
    "lurker-mp-burrowed",
    "widow-mine-burrowed",
    "carrier",
}

ABILITY_TO_EXPECTED_ID: dict[str, int] = {
    "Blink": 1442,
    "Psionic Storm": 1036,
    "Force Field": 1526,
    "Psionic Transfer": 2544,
    "Corrosive Bile": 2338,
    "Transfuse": 1664,
    "Fungal Growth": 74,
    "EMP Round": 1628,
    "Steady Targeting": 2714,
    "Purification Nova": 2346,
    "Stimpack": 3675,
    "Guardian Shield": 76,
    "Graviton Beam": 173,
    "KD8 Charge": 2588,
}

# Approximate unit values matching sc2-tactics-arena.py for balanced fight selection.
APPROX_VALUE: dict[str, float] = {
    "scv": 50.0,
    "probe": 50.0,
    "drone": 50.0,
    "drone-burrowed": 50.0,
    "planetary-fortress": 775.0,
    "orbital-command": 550.0,
    "orbital-command-flying": 550.0,
    "command-center": 400.0,
    "command-center-flying": 400.0,
    "bunker": 100.0,
    "missile-turret": 100.0,
    "sensor-tower": 275.0,
    "ghost-academy": 225.0,
    "barracks-flying": 150.0,
    "factory-flying": 300.0,
    "starport-flying": 300.0,
    "nexus": 400.0,
    "photon-cannon": 150.0,
    "shield-battery": 100.0,
    "pylon": 0.0,
    "spine-crawler": 150.0,
    "spore-crawler": 125.0,
    "creep-tumor-burrowed": 0.0,
    "hatchery": 300.0,
    "marine": 50.0,
    "reaper": 125.0,
    "marauder": 137.5,
    "medivac": 250.0,
    "siege-tank": 337.5,
    "siege-tank-sieged": 337.5,
    "hellion": 100.0,
    "hellbat": 100.0,
    "ghost": 337.5,
    "thor": 600.0,
    "thor-ap": 600.0,
    "viking-fighter": 262.5,
    "viking-assault": 262.5,
    "banshee": 300.0,
    "widow-mine": 112.5,
    "widow-mine-burrowed": 112.5,
    "liberator": 375.0,
    "liberator-ag": 375.0,
    "battlecruiser": 850.0,
    "zealot": 100.0,
    "stalker": 200.0,
    "sentry": 200.0,
    "adept": 137.5,
    "immortal": 425.0,
    "colossus": 600.0,
    "disruptor": 375.0,
    "high-templar": 275.0,
    "dark-templar": 312.5,
    "archon": 550.0,
    "phoenix": 300.0,
    "oracle": 375.0,
    "oracle-stasis-trap": 50.0,
    "void-ray": 475.0,
    "carrier": 725.0,
    "tempest": 512.5,
    "observer": 137.5,
    "warp-prism": 250.0,
    "zergling": 25.0,
    "zergling-burrowed": 25.0,
    "baneling": 87.5,
    "roach": 112.5,
    "ravager": 250.0,
    "hydralisk": 175.0,
    "mutalisk": 250.0,
    "corruptor": 300.0,
    "queen": 150.0,
    "ultralisk": 575.0,
    "infestor": 325.0,
    "viper": 400.0,
    "brood-lord": 675.0,
    "lurker-mp": 375.0,
    "lurker-mp-burrowed": 375.0,
    "overlord": 100.0,
    "overseer": 225.0,
}


def load_arena_module(script_path: Path = ARENA_SCRIPT) -> Any:
    """Import sc2-tactics-arena.py for validation and Base75689 compatibility tagging."""
    mod_name = "_sc2_tactics_arena_builder"
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, script_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load arena runner module from {script_path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def load_reserved_origins(expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS) -> set[str]:
    """Return all origin_match_id values reserved in expansion_contacts.json."""
    doc = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
    return {
        str(sc["origin_match_id"])
        for sc in doc.get("scenarios", [])
        if sc.get("origin_match_id")
    }


def load_allowed_origins(
    splits_path: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    allowed_splits: tuple[str, ...] = ALLOWED_DEV_SPLITS,
) -> tuple[dict[str, str], set[str]]:
    """Load split mapping and return (allowed_sha_to_split, reserved_shas).

    Refuses to include the held-out test split.
    """
    if "test" in allowed_splits:
        raise ValueError("Held-out test split must never be used to build dev drills")
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved = load_reserved_origins(expansion_contacts_path)
    allowed = {
        sha: sp
        for sha, sp in splits.items()
        if sp in allowed_splits and sha not in reserved
    }
    return allowed, reserved


def discover_maps(maps_dir: Path) -> list[str]:
    """Discover available local SC2Map filenames sorted deterministically."""
    maps = sorted(p.name for p in maps_dir.glob("*.SC2Map") if p.is_file())
    if not maps:
        raise FileNotFoundError(f"No .SC2Map files found in {maps_dir}")
    return maps


AIR_ATTACKERS = {
    "banshee",
    "liberator",
    "liberator-ag",
    "battlecruiser",
    "oracle",
    "void-ray",
    "carrier",
    "tempest",
    "mutalisk",
    "brood-lord",
}
ANTI_AIR_UNITS = {
    "marine",
    "ghost",
    "thor",
    "thor-ap",
    "viking-fighter",
    "liberator",
    "battlecruiser",
    "widow-mine",
    "stalker",
    "sentry",
    "archon",
    "phoenix",
    "void-ray",
    "carrier",
    "tempest",
    "high-templar",
    "hydralisk",
    "mutalisk",
    "corruptor",
    "queen",
    "infestor",
    "viper",
}
DETECTOR_UNITS = {
    "observer",
    "observer-siege-mode",
    "oracle",
    "raven",
    "overseer",
    "overseer-siege-mode",
    "missile-turret",
    "photon-cannon",
    "spore-crawler",
    "orbital-command",
}
CLOAK_OR_BURROW_UNITS = {
    "lurker-mp",
    "lurker-mp-burrowed",
    "widow-mine",
    "widow-mine-burrowed",
    "dark-templar",
    "oracle-stasis-trap",
    "zergling-burrowed",
    "baneling-burrowed",
    "roach-burrowed",
    "ravager-burrowed",
    "hydralisk-burrowed",
    "queen-burrowed",
    "ultralisk-burrowed",
    "infestor-burrowed",
    "swarm-host-burrowed",
    "drone-burrowed",
}
AA_ONLY_UNITS = {"corruptor", "viking-fighter", "phoenix"}
COMBAT_AIR_UNITS = {
    "medivac",
    "viking-fighter",
    "banshee",
    "raven",
    "liberator",
    "liberator-ag",
    "battlecruiser",
    "phoenix",
    "oracle",
    "void-ray",
    "carrier",
    "tempest",
    "mothership",
    "warp-prism",
    "warp-prism-phasing",
    "mutalisk",
    "corruptor",
    "viper",
    "brood-lord",
    "overlord-transport",
    "dropperlord",
}
UNARMED_UTILITY_UNITS = {
    "overseer",
    "overseer-siege-mode",
    "overlord",
    "overlord-transport",
    "dropperlord",
    "observer",
    "observer-siege-mode",
    "medivac",
    "warp-prism",
    "warp-prism-phasing",
}
WORKER_UNITS = {"scv", "probe", "drone", "drone-burrowed"}
AIR_ONLY_SKIP_RADIUS_UNITS = COMBAT_AIR_UNITS | {
    "overseer",
    "overseer-siege-mode",
    "overlord",
    "observer",
    "observer-siege-mode",
    "command-center-flying",
    "orbital-command-flying",
    "barracks-flying",
    "factory-flying",
    "starport-flying",
}


def _count_unit_entries(entries: list[Any] | None) -> dict[str, int]:
    counts: dict[str, int] = {}
    for row in entries or []:
        if not row:
            continue
        uname = str(row[0]).lower()
        cnt = int(row[1]) if len(row) > 1 else 1
        counts[uname] = counts.get(uname, 0) + cnt
    return counts


def _side_has_cloak_or_burrow(
    counts: dict[str, int],
    upgrades: list[str] | None,
    pre_burrowed: list[str] | None,
    pre_cloaked: bool,
) -> bool:
    if pre_cloaked or pre_burrowed:
        return True
    if set(counts) & CLOAK_OR_BURROW_UNITS:
        return True
    upg_set = set(upgrades or [])
    if "BansheeCloak" in upg_set and "banshee" in counts:
        return True
    return "PersonalCloaking" in upg_set and "ghost" in counts


def _trim_value_toward(counts: dict[str, int], target_val: float) -> dict[str, int]:
    """Proportionally trim a combat roster so its value approaches target_val without emptying it."""
    cur = dict(counts)
    while roster_value(cur) > target_val and sum(cur.values()) > 1:
        # Prefer trimming units with count > 1, then highest-value non-detector units.
        cands = [u for u, c in cur.items() if c > 1]
        if not cands:
            cands = [u for u in cur if u not in DETECTOR_UNITS and len(cur) > 1]
        if not cands:
            break
        u_drop = max(cands, key=lambda u: (cur[u] * APPROX_VALUE.get(u, 100.0), u))
        if cur[u_drop] > 1:
            cur[u_drop] -= 1
        else:
            del cur[u_drop]
    return cur


def sanitize_combat_rosters(
    our_race: str,
    enemy_race: str,
    own_raw: dict[str, int],
    enemy_raw: dict[str, int],
    *,
    is_multifront: bool = False,
    mode: str = "combat",
) -> tuple[dict[str, int], dict[str, int]] | None:
    """Clean dead-weight AA/unarmed units, enforce detection, and keep per-front value balanced."""
    own = {u: int(n) for u, n in own_raw.items() if int(n) > 0}
    enemy = {u: int(n) for u, n in enemy_raw.items() if int(n) > 0}
    if not own or not enemy:
        return None

    # 1. Strip dead-weight AA-only units when opponent has 0 combat air, and cap
    # AA-only raiders on mineral-line drills when AA-only value swamps enemy air.
    p1_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in own.items() if u in COMBAT_AIR_UNITS)
    p2_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in enemy.items() if u in COMBAT_AIR_UNITS)
    if p2_air_v <= 0.0:
        own = {u: n for u, n in own.items() if u not in AA_ONLY_UNITS}
    if p1_air_v <= 0.0:
        enemy = {u: n for u, n in enemy.items() if u not in AA_ONLY_UNITS}
    if mode in ("mineral-defense", "worker-runby"):
        for roster, opp_air_v in ((own, p2_air_v), (enemy, p1_air_v)):
            while roster:
                tot_v = roster_value(roster)
                aa_u = [u for u in roster if u in AA_ONLY_UNITS]
                if not aa_u or tot_v <= 0.0:
                    break
                aa_v = sum(APPROX_VALUE.get(u, 100.0) * roster[u] for u in aa_u)
                if aa_v / tot_v <= 0.30 or aa_v <= 2.0 * max(1.0, opp_air_v):
                    break
                u_trim = max(aa_u, key=lambda u: (roster[u] * APPROX_VALUE.get(u, 100.0), u))
                if roster[u_trim] > 1:
                    roster[u_trim] -= 1
                else:
                    del roster[u_trim]
    if not own or not enemy:
        return None

    # 2. In multi-front fights[], observer/overseer are disallowed, so disallow undetectable
    # cloak/burrow units unless the opponent already has an armed detector (e.g. Oracle).
    if is_multifront:
        if (set(own) & CLOAK_OR_BURROW_UNITS) and not (set(enemy) & (DETECTOR_UNITS - CONCURRENT_DISALLOWED_UNITS)):
            own = {u: n for u, n in own.items() if u not in CLOAK_OR_BURROW_UNITS}
        if (set(enemy) & CLOAK_OR_BURROW_UNITS) and not (set(own) & (DETECTOR_UNITS - CONCURRENT_DISALLOWED_UNITS)):
            enemy = {u: n for u, n in enemy.items() if u not in CLOAK_OR_BURROW_UNITS}
        if not own or not enemy:
            return None

    # 3. Cap unarmed utility/transport share to <= 30% of side combat value.
    for roster in (own, enemy):
        while roster:
            tot_v = roster_value(roster)
            unarmed_u = [u for u in roster if u in UNARMED_UTILITY_UNITS]
            if not unarmed_u or tot_v <= 0.0:
                break
            unarmed_v = sum(APPROX_VALUE.get(u, 100.0) * roster[u] for u in unarmed_u)
            if unarmed_v / tot_v <= 0.30:
                break
            u_trim = max(unarmed_u, key=lambda u: (roster[u] * APPROX_VALUE.get(u, 100.0), u))
            if roster[u_trim] > 1:
                roster[u_trim] -= 1
            else:
                del roster[u_trim]
    if not own or not enemy:
        return None

    # 4. Enforce mandatory Base75689-clean detection vs cloaked/burrowed units on single-front drills.
    if not is_multifront:
        for attacker, defender, def_race in ((own, enemy, enemy_race), (enemy, own, our_race)):
            cloak_cnt = sum(n for u, n in attacker.items() if u in CLOAK_OR_BURROW_UNITS)
            if cloak_cnt > 0:
                det_needed = 2 if cloak_cnt >= 4 else 1
                cur_det = sum(n for u, n in defender.items() if u in DETECTOR_UNITS)
                if cur_det < det_needed:
                    if def_race == "Protoss":
                        defender["observer"] = defender.get("observer", 0) + (det_needed - cur_det)
                    elif def_race == "Zerg":
                        defender["overseer"] = defender.get("overseer", 0) + (det_needed - cur_det)
                    elif cur_det == 0:
                        # Terran mobile detector (Raven) is Base75689-incompatible; strip undetectable
                        # burrowed/cloaked threats on open Terran fronts instead of creating 50s stalemates.
                        for cu in list(attacker):
                            if cu in CLOAK_OR_BURROW_UNITS:
                                del attacker[cu]
    if not own or not enemy:
        return None
    if not _sides_can_fight_each_other(own, enemy):
        return None

    # Re-check unarmed utility cap after adding any detector.
    for roster in (own, enemy):
        tot_v = roster_value(roster)
        unarmed_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in roster.items() if u in UNARMED_UTILITY_UNITS)
        if tot_v <= 0.0 or unarmed_v / tot_v > 0.35:
            return None

    # 5. Enforce mode-appropriate combat value balance.
    v1 = roster_value(own)
    v2 = roster_value(enemy)
    if v1 < 200.0 or v2 < 200.0:
        return None
    if mode == "combat":
        if v1 / v2 > 1.30:
            own = _trim_value_toward(own, v2 * 1.15)
        elif v2 / v1 > 1.30:
            enemy = _trim_value_toward(enemy, v1 * 1.15)
        v1, v2 = roster_value(own), roster_value(enemy)
        if v2 <= 0.0 or not (0.75 <= v1 / v2 <= 1.35):
            return None
    elif mode == "worker-runby":
        if v1 > 2400.0:
            own = _trim_value_toward(own, 2000.0)
        v1, v2 = roster_value(own), roster_value(enemy)
        if v1 > 2500.0 or v2 <= 0.0:
            return None
        if v1 / v2 < 0.60:
            enemy = _trim_value_toward(enemy, v1 / 0.85)
        v1, v2 = roster_value(own), roster_value(enemy)
        if v2 <= 0.0 or v1 / v2 < 0.55:
            return None
    elif mode == "mineral-defense":
        if v2 / v1 < 0.45:
            own = _trim_value_toward(own, v2 / 0.65)
        v1, v2 = roster_value(own), roster_value(enemy)
        if v1 <= 0.0 or v2 / v1 < 0.40 or v1 / max(1.0, v2) > 2.5:
            return None

    if not _sides_can_fight_each_other(own, enemy):
        return None
    return own, enemy


FORTIFIED_ARMED_STRUCTS: frozenset[str] = frozenset({
    "planetary-fortress",
    "photon-cannon",
    "spine-crawler",
    "spore-crawler",
    "missile-turret",
})
FORTIFIED_SIEGE_UNITS: frozenset[str] = frozenset({
    "siege-tank-sieged",
    "lurker-mp-burrowed",
    "liberator-ag",
})
FORTIFIED_SUPPORT_STRUCTS: frozenset[str] = frozenset({
    "pylon",
    "shield-battery",
    "creep-tumor-burrowed",
})
REPLAY_STATIC_TO_ARENA: dict[str, str] = {
    "Bunker": "bunker",
    "PhotonCannon": "photon-cannon",
    "ShieldBattery": "shield-battery",
    "SpineCrawler": "spine-crawler",
    "SporeCrawler": "spore-crawler",
    "PlanetaryFortress": "planetary-fortress",
    "MissileTurret": "missile-turret",
}


def _count_loaded_transport_cargo(lt_specs: list[Any] | None) -> dict[str, int]:
    counts: dict[str, int] = {}
    for lt in lt_specs or []:
        if not isinstance(lt, dict):
            continue
        tname = str(lt.get("transport", "")).lower()
        if tname:
            counts[tname] = counts.get(tname, 0) + 1
        for row in lt.get("cargo") or []:
            if not row:
                continue
            cname = str(row[0]).lower()
            cnt = int(row[1]) if len(row) > 1 else 1
            counts[cname] = counts.get(cname, 0) + cnt
    return counts


def lint_scenario_construct_validity(
    sc: dict[str, Any],
    arena_mod: Any | None = None,
) -> list[str]:
    """Preflight construct-validity linter catching unfair, stalemating, or dead-weight drills."""
    errs: list[str] = []
    sid = str(sc.get("id") or "<unnamed>")
    mode = str(sc.get("scoring_mode") or "combat")
    patterns = {str(p).lower() for p in (sc.get("patterns") or [])}
    is_fortified = "fortified-line" in patterns
    is_outnumbered = "outnumbered-disengage" in patterns
    arena = arena_mod or load_arena_module()

    if not sc.get("allow_incompatible_base75689", False):
        compat = arena.classify_base75689_compat(sc)
        if not compat.get("compatible", True):
            errs.append(f"{sid}: Base75689 incompatible ({'; '.join(compat.get('reasons') or [])})")

    if mode == "non-combat":
        nc_obj = str(sc.get("non_combat_objective") or "")
        nc_p = sc.get("non_combat_params") or {}
        if (
            nc_obj in ("mining-priority", "probe-harass-disrupt", "worker-only-path", "repair-hold", "building-cleanup")
            and not bool(nc_p.get("require_active_orders", False))
        ):
            errs.append(f"{sid}: non-combat {nc_obj} must set non_combat_params.require_active_orders=True")
        return errs

    fights = sc.get("fights") or []
    front_items: list[tuple[str, list[Any], list[Any]]] = []
    if fights:
        for idx, f in enumerate(fights, 1):
            front_items.append((f"front-{idx}", list(f.get("p1_units") or []), list(f.get("p2_units") or [])))
    else:
        front_items.append(("main", list(sc.get("p1_units") or []), list(sc.get("p2_units") or [])))

    p1_upgs = list(sc.get("p1_upgrades") or [])
    p2_upgs = list(sc.get("p2_upgrades") or [])
    p1_pre_b = list(sc.get("p1_pre_burrowed") or [])
    p2_pre_b = list(sc.get("p2_pre_burrowed") or [])
    p1_pre_c = bool(sc.get("p1_pre_cloaked", False))
    p2_pre_c = bool(sc.get("p2_pre_cloaked", False))
    p1_lt_list = list(sc.get("p1_loaded_transports") or [])
    p2_lt_list = list(sc.get("p2_loaded_transports") or [])
    loaded_p1 = {str(lt.get("transport", "")).lower() for lt in p1_lt_list if isinstance(lt, dict)}
    loaded_p2 = {str(lt.get("transport", "")).lower() for lt in p2_lt_list if isinstance(lt, dict)}
    lt_p1_counts = _count_loaded_transport_cargo(p1_lt_list)
    lt_p2_counts = _count_loaded_transport_cargo(p2_lt_list)

    for flabel, p1_e, p2_e in front_items:
        p1_raw = _count_unit_entries(p1_e)
        p2_raw = _count_unit_entries(p2_e)
        p1_all = dict(p1_raw)
        p2_all = dict(p2_raw)
        if not fights:
            for k, v in lt_p1_counts.items():
                p1_all[k] = p1_all.get(k, 0) + v
            for k, v in lt_p2_counts.items():
                p2_all[k] = p2_all.get(k, 0) + v
        p1_combat = {u: n for u, n in p1_all.items() if u not in WORKER_UNITS}
        p2_combat = {u: n for u, n in p2_all.items() if u not in WORKER_UNITS}
        p1_w = {u: n for u, n in p1_all.items() if u in WORKER_UNITS}
        p2_w = {u: n for u, n in p2_all.items() if u in WORKER_UNITS}
        v1_c = roster_value(p1_combat)
        v2_c = roster_value(p2_combat)
        v1_w = roster_value(p1_w)
        v2_w = roster_value(p2_w)

        # (a) Zero detection vs cloaked/burrowed units
        if _side_has_cloak_or_burrow(p1_all, p1_upgs, p1_pre_b, p1_pre_c) and not (set(p2_all) & DETECTOR_UNITS):
            errs.append(f"{sid}[{flabel}]: P1 has cloaked/burrowed units vs 0 P2 detection")
        if _side_has_cloak_or_burrow(p2_all, p2_upgs, p2_pre_b, p2_pre_c) and not (set(p1_all) & DETECTOR_UNITS):
            errs.append(f"{sid}[{flabel}]: P2 has cloaked/burrowed units vs 0 P1 detection")

        # (a2) Fortified-line construct invariants (power, creep, pre-loaded bunkers)
        if is_fortified:
            has_fort_anchor = bool(
                (set(p1_all) | set(p2_all)) & (FORTIFIED_ARMED_STRUCTS | FORTIFIED_SIEGE_UNITS)
                or "bunker" in loaded_p1
                or "bunker" in loaded_p2
            )
            if not has_fort_anchor:
                errs.append(f"{sid}[{flabel}]: fortified-line missing armed static defense, loaded bunker, or siege anchor")
            for slbl, sraw, sall in (("P1", p1_raw, p1_all), ("P2", p2_raw, p2_all)):
                if "bunker" in sraw:
                    errs.append(f"{sid}[{flabel}]: {slbl} raw unloaded bunker must use loaded_transports")
                if ({"photon-cannon", "shield-battery"} & set(sall)) and "pylon" not in sall:
                    errs.append(f"{sid}[{flabel}]: {slbl} photon-cannon/shield-battery missing powering pylon")
                if ({"spine-crawler", "spore-crawler"} & set(sall)) and not ({"creep-tumor-burrowed", "hatchery"} & set(sall)):
                    errs.append(f"{sid}[{flabel}]: {slbl} spine/spore crawler missing creep-tumor-burrowed or hatchery")

        # (b) >30% AA-only dead weight vs 0 combat air (or excessive AA-only on mineral raids)
        p1_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in p1_all.items() if u in COMBAT_AIR_UNITS)
        p2_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in p2_all.items() if u in COMBAT_AIR_UNITS)
        if v1_c > 0.0:
            aa1 = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in p1_combat.items() if u in AA_ONLY_UNITS)
            if p2_air_v <= 0.0 and aa1 / v1_c > 0.30:
                errs.append(f"{sid}[{flabel}]: P1 has {100.0*aa1/v1_c:.0f}% AA-only value vs 0 P2 air")
            elif mode in ("mineral-defense", "worker-runby") and aa1 / v1_c > 0.30 and aa1 > 2.0 * max(1.0, p2_air_v):
                errs.append(f"{sid}[{flabel}]: P1 has {100.0*aa1/v1_c:.0f}% AA-only value on mineral drill vs {p2_air_v:.0f} P2 air")
        if v2_c > 0.0:
            aa2 = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in p2_combat.items() if u in AA_ONLY_UNITS)
            if p1_air_v <= 0.0 and aa2 / v2_c > 0.30:
                errs.append(f"{sid}[{flabel}]: P2 has {100.0*aa2/v2_c:.0f}% AA-only value vs 0 P1 air")
            elif mode in ("mineral-defense", "worker-runby") and aa2 / v2_c > 0.30 and aa2 > 2.0 * max(1.0, p1_air_v):
                errs.append(f"{sid}[{flabel}]: P2 has {100.0*aa2/v2_c:.0f}% AA-only value on mineral drill vs {p1_air_v:.0f} P1 air")

        # (c) >35% unarmed utility / empty-transport dead weight
        fort_exempt = FORTIFIED_SUPPORT_STRUCTS if is_fortified else frozenset()
        if v1_c > 0.0:
            un1 = sum(
                APPROX_VALUE.get(u, 100.0) * n
                for u, n in p1_combat.items()
                if u in UNARMED_UTILITY_UNITS and u not in loaded_p1 and u not in fort_exempt
            )
            if un1 / v1_c > 0.35:
                errs.append(f"{sid}[{flabel}]: P1 unarmed/empty-transport value {100.0*un1/v1_c:.0f}% > 35%")
        if v2_c > 0.0:
            un2 = sum(
                APPROX_VALUE.get(u, 100.0) * n
                for u, n in p2_combat.items()
                if u in UNARMED_UTILITY_UNITS and u not in loaded_p2 and u not in fort_exempt
            )
            if un2 / v2_c > 0.35:
                errs.append(f"{sid}[{flabel}]: P2 unarmed/empty-transport value {100.0*un2/v2_c:.0f}% > 35%")

        # (d) Mode-specific balance checks (per-front on multi-front drills!)
        is_pure_wvw = (not p1_combat and not p2_combat and sum(p1_w.values()) >= 4 and sum(p2_w.values()) >= 4)
        if mode == "combat":
            if is_pure_wvw:
                ratio = v1_w / max(1.0, v2_w)
                if not (0.75 <= ratio <= 1.35):
                    errs.append(f"{sid}[{flabel}]: pure worker combat ratio {ratio:.2f}x outside [0.75, 1.35]")
            elif is_outnumbered:
                if not bool(sc.get("allow_disengage", False)):
                    errs.append(f"{sid}[{flabel}]: outnumbered-disengage must set allow_disengage=True")
                ratio = v1_c / max(1.0, v2_c)
                if not (0.22 <= ratio <= 0.55 or 1.80 <= ratio <= 4.50):
                    errs.append(f"{sid}[{flabel}]: outnumbered-disengage ratio {ratio:.2f}x outside [0.22,0.55] U [1.80,4.50]")
            elif is_fortified:
                ratio = v1_c / max(1.0, v2_c)
                if not (0.45 <= ratio <= 1.85):
                    errs.append(f"{sid}[{flabel}]: fortified-line ratio {ratio:.2f}x outside [0.45, 1.85]")
            else:
                ratio = v1_c / max(1.0, v2_c)
                if not (0.75 <= ratio <= 1.35):
                    errs.append(f"{sid}[{flabel}]: combat value ratio {ratio:.2f}x outside [0.75, 1.35]")
        elif mode == "worker-runby":
            raider_val = v1_c if p1_combat else v1_w
            if raider_val > 2500.0:
                errs.append(f"{sid}[{flabel}]: worker-runby raider value {raider_val:.0f} > 2500 (misclassified late-game army)")
            if p1_combat and p2_combat and (v1_c / max(1.0, v2_c)) < 0.55:
                errs.append(f"{sid}[{flabel}]: worker-runby raiders outnumbered {v1_c:.0f} vs {v2_c:.0f} (<0.55x)")
        elif mode == "mineral-defense":
            if not p2_combat and sum(p2_w.values()) >= 4:
                w_ratio = v2_w / max(1.0, v1_w)
                if not (0.55 <= w_ratio <= 1.50):
                    errs.append(f"{sid}[{flabel}]: worker-rush ratio {w_ratio:.2f}x outside [0.55, 1.50]")
            elif p1_combat and p2_combat:
                r_vs_d = v2_c / max(1.0, v1_c)
                if r_vs_d < 0.40:
                    errs.append(f"{sid}[{flabel}]: mineral-defense raiders too weak ({r_vs_d:.2f}x < 0.40x)")

        # (e) Pure worker-rush sight check (<= 7.8t loop-0 sight!)
        is_worker_rush = (
            (not p2_combat and sum(p2_w.values()) >= 4)
            or (not p1_combat and sum(p1_w.values()) >= 4)
            or "worker-rush" in patterns
            or "worker-rush-combat" in patterns
        )
        if is_worker_rush and p1_e and p2_e:
            gap = min_frontline_gap(p1_e, p2_e)
            if gap > 7.8:
                errs.append(f"{sid}[{flabel}]: worker-rush frontline gap {gap:.2f}t > 7.8t sight")

        # (f) Multi-front ground spawn radius & sight check
        if fights and p1_e and p2_e:
            gap = min_frontline_gap(p1_e, p2_e)
            if gap > 8.5:
                errs.append(f"{sid}[{flabel}]: multifront frontline gap {gap:.2f}t > 8.5t")
            for side_lbl, entries in (("p1", p1_e), ("p2", p2_e)):
                for row in entries:
                    if str(row[0]).lower() in AIR_ONLY_SKIP_RADIUS_UNITS:
                        continue
                    rad = math.hypot(float(row[2]), float(row[3]))
                    if rad > 12.0:
                        errs.append(f"{sid}[{flabel}]: {side_lbl} ground unit {row[0]} radius {rad:.2f}t > 12.0t")
                        break

    return errs


def lint_suite_construct_validity(
    scenarios: list[dict[str, Any]],
    arena_mod: Any | None = None,
) -> list[str]:
    """Run construct-validity preflight checks across an entire scenario list."""
    arena = arena_mod or load_arena_module()
    errs: list[str] = []
    for sc in scenarios:
        errs.extend(lint_scenario_construct_validity(sc, arena_mod=arena))
    return errs


def _sides_can_fight_each_other(own: dict[str, int], enemy: dict[str, int]) -> bool:
    """Require anti-air coverage whenever the opponent brings flying attackers."""
    if (set(own) & AIR_ATTACKERS) and not (set(enemy) & ANTI_AIR_UNITS):
        return False
    return not ((set(enemy) & AIR_ATTACKERS) and not (set(own) & ANTI_AIR_UNITS))


def choose_local_map(replay_map_name: str, available_maps: list[str], fallback_index: int) -> str:
    """Match a pro replay map name to a local map stem if present, else rotate across maps."""
    norm_replay = "".join(ch for ch in replay_map_name.lower() if ch.isalnum())
    for fname in available_maps:
        stem = fname.split(".")[0].split("_")[0].lower().removesuffix("aie")
        if len(stem) >= 4 and stem in norm_replay:
            return fname
    return available_maps[fallback_index % len(available_maps)]


def roster_value(counts: dict[str, int]) -> float:
    return sum(APPROX_VALUE.get(u, 100.0) * n for u, n in counts.items())


def cap_roster_proportionally(counts: dict[str, int], max_units: int = 24) -> dict[str, int]:
    """Keep real pro unit ratios intact while capping extreme late-game blobs for crisp drills."""
    total = sum(counts.values())
    if total <= max_units:
        return dict(counts)
    scale = max_units / float(total)
    scaled: dict[str, int] = {}
    for uname, cnt in sorted(counts.items(), key=lambda kv: (-APPROX_VALUE.get(kv[0], 0.0), kv[0])):
        scaled[uname] = max(1, round(cnt * scale))
    # Trim largest cheapest stacks if rounding pushed slightly over max_units.
    while sum(scaled.values()) > max_units:
        trimmable = [u for u, c in scaled.items() if c > 1]
        if not trimmable:
            break
        u_trim = max(trimmable, key=lambda u: (scaled[u], -APPROX_VALUE.get(u, 0.0)))
        scaled[u_trim] -= 1
    return scaled


def infer_upgrades(
    race: str,
    counts: dict[str, int],
    loop: int,
    abilities: set[str],
    enemy_counts: dict[str, int] | None = None,
) -> list[str]:
    """Infer realistic Base75689-compatible pro upgrades from loop, units, and cast abilities."""
    upgs: list[str] = []
    units = set(counts)
    enemy_has_detector = bool(enemy_counts and (set(enemy_counts) & DETECTOR_UNITS))
    if race == "Terran":
        if units & {"marine", "marauder"}:
            if "Stimpack" in abilities or loop >= 5600:
                upgs.append("Stim")
            if loop >= 6200:
                upgs.append("CombatShield")
            if "marauder" in units and loop >= 5800:
                upgs.append("ConcussiveShells")
        if "banshee" in units and enemy_has_detector and loop >= 5600:
            upgs.append("BansheeCloak")
        if "hellion" in units and loop >= 6800:
            upgs.append("InfernalPreigniter")
        if "widow-mine" in units and loop >= 8500:
            upgs.append("DrillingClaws")
        if "ghost" in units and enemy_has_detector and loop >= 9500:
            upgs.append("PersonalCloaking")
        if "liberator" in units and loop >= 12000:
            upgs.append("AdvancedBallistics")
    elif race == "Protoss":
        if "stalker" in units and ("Blink" in abilities or loop >= 5600):
            upgs.append("Blink")
        if "zealot" in units and loop >= 6400:
            upgs.append("Charge")
        if "adept" in units and loop >= 5000:
            upgs.append("ResonatingGlaives")
        if "colossus" in units and loop >= 7800:
            upgs.append("ThermalLance")
        if "high-templar" in units and ("Psionic Storm" in abilities or loop >= 8500):
            upgs.append("PsiStorm")
        if "warp-prism" in units and loop >= 9000:
            upgs.append("GraviticDrive")
        if "phoenix" in units and loop >= 9000:
            upgs.append("AnionPulseCrystals")
    elif race == "Zerg":
        if "zergling" in units and loop >= 4000:
            upgs.append("MetabolicBoost")
        if "zergling" in units and loop >= 13500:
            upgs.append("AdrenalGlands")
        if "baneling" in units and loop >= 6500:
            upgs.append("CentrifugalHooks")
        if "roach" in units and loop >= 6000:
            upgs.append("GlialReconstitution")
        if "hydralisk" in units and loop >= 7800:
            upgs.extend(["GroovedSpines", "MuscularAugments"])
        if "ultralisk" in units and loop >= 12000:
            upgs.extend(["ChitinousPlating", "AnabolicSynthesis"])
        if units & {"lurker-mp", "lurker-mp-burrowed"} and loop >= 11000:
            upgs.extend(["LurkerRange", "AdaptiveTalons"])
    return upgs


def caster_energy_map(counts: dict[str, int]) -> dict[str, float] | None:
    """Return realistic per-caster starting energy map if any caster is present."""
    out = {u: CASTER_ENERGY[u] for u in sorted(counts) if u in CASTER_ENERGY}
    return out or None


def build_concave_entries(
    counts: dict[str, int],
    side: int,
    *,
    base_x: float = 3.95,
    layer_step: float = 1.9,
    row_step: float = 1.25,
    spacing: float = 1.15,
    min_front_x: float = 3.75,
    max_radius: float = 17.5,
    max_per_row: int = 7,
) -> list[list[Any]]:
    """Lay out units into explicit per-unit dispersed concave entries [name, 1, dx, dy].

    side == 1 faces +x from negative x; side == 2 faces -x from positive x.
    Normalizes depth layers relative to each side's front-most present layer and advances
    row depth monotonically so frontline lead units always spawn within mutual loop-0 SC2
    sight (~7.5-8.0 tiles edge-to-edge) while deeper rows/layers never crowd or overlap.
    """
    sign = -1.0 if side == 1 else 1.0
    by_layer: dict[int, list[str]] = defaultdict(list)
    for uname, cnt in sorted(counts.items()):
        layer = UNIT_LAYER.get(uname, 1)
        by_layer[layer].extend([uname] * cnt)

    present_layers = sorted(by_layer)
    layer_extra = max(0.15, layer_step - row_step)
    entries: list[list[Any]] = []
    depth_cursor = base_x
    for rel_layer, layer_idx in enumerate(present_layers):
        units = by_layer[layer_idx]
        if rel_layer > 0:
            depth_cursor = max(depth_cursor + layer_extra, base_x + rel_layer * layer_step)
        # Keep rows wide enough to avoid pushing multifront layers beyond map clearance.
        per_row = min(max_per_row, max(3, math.ceil(math.sqrt(len(units) * 2.2))))
        if max_per_row >= 8 and len(units) <= max_per_row:
            per_row = len(units)
        cursor = 0
        while cursor < len(units):
            chunk = units[cursor : cursor + per_row]
            mid = (len(chunk) - 1) / 2.0
            for col, uname in enumerate(chunk):
                lat = (col - mid) * spacing
                # Bow edges gently inward toward opponent while clamping lead depth >= min_front_x.
                arc_in = min(0.20, 0.12 * (abs(col - mid) ** 1.2))
                depth = max(min_front_x, depth_cursor - arc_in)
                dx = sign * depth
                dy = lat
                rad = math.hypot(dx, dy)
                if rad > max_radius:
                    shrink = (max_radius - 0.15) / rad
                    dx *= shrink
                    dy *= shrink
                entries.append([uname, 1, round(dx, 2), round(dy, 2)])
            cursor += per_row
            depth_cursor += row_step
    return entries


def build_mineral_line_entries(
    counts: dict[str, int],
    *,
    anchor_x: float,
    spacing: float = 1.1,
    row_step: float = 1.1,
    max_radius: float = 16.0,
    depth_dir: float = 1.0,
) -> list[list[Any]]:
    """Place dispersed defenders or raiders relative to a mineral-line site.

    depth_dir < 0 expands deeper defender rows back toward the TownHall (staying clear of
    its 2.5-tile footprint when anchor_x >= 4.5); depth_dir > 0 expands raiders outward.
    """
    units: list[str] = []
    for uname, cnt in sorted(counts.items(), key=lambda kv: (UNIT_LAYER.get(kv[0], 1), kv[0])):
        units.extend([uname] * cnt)
    entries: list[list[Any]] = []
    if depth_dir < 0:
        per_row = min(7, max(2, math.ceil(len(units) / 2.0)))
    else:
        per_row = min(6, max(2, math.ceil(math.sqrt(len(units) * 1.8))))
    cursor = 0
    row = 0
    while cursor < len(units):
        chunk = units[cursor : cursor + per_row]
        mid = (len(chunk) - 1) / 2.0
        for col, uname in enumerate(chunk):
            dx = anchor_x + depth_dir * row * row_step
            dy = (col - mid) * spacing
            rad = math.hypot(dx, dy)
            if rad > max_radius:
                shrink = (max_radius - 0.15) / rad
                dx *= shrink
                dy *= shrink
            entries.append([uname, 1, round(dx, 2), round(dy, 2)])
        cursor += per_row
        row += 1
    return entries


def min_frontline_gap(
    p1_entries: list[list[Any]],
    p2_entries: list[list[Any]],
    *,
    ignore_workers: bool = True,
) -> float:
    """Compute minimum Euclidean distance between P1 and P2 frontline spawn points (falls back to workers on worker-only sides)."""
    workers = {"scv", "probe", "drone", "drone-burrowed"}
    pts1 = [
        (float(e[2]), float(e[3]))
        for e in p1_entries
        if not (ignore_workers and str(e[0]) in workers)
    ]
    pts2 = [
        (float(e[2]), float(e[3]))
        for e in p2_entries
        if not (ignore_workers and str(e[0]) in workers)
    ]
    if ignore_workers and not pts1 and p1_entries:
        pts1 = [(float(e[2]), float(e[3])) for e in p1_entries]
    if ignore_workers and not pts2 and p2_entries:
        pts2 = [(float(e[2]), float(e[3])) for e in p2_entries]
    if not pts1 or not pts2:
        return 0.0
    return min(math.hypot(x2 - x1, y2 - y1) for x1, y1 in pts1 for x2, y2 in pts2)


def suite_gap_summary(scenarios: list[dict[str, Any]]) -> dict[str, dict[str, float]]:
    """Return aggregate frontline-gap and centroid-separation stats across a suite."""
    front_gaps: list[float] = []
    centroid_gaps: list[float] = []
    for sc in scenarios:
        pairs = (
            [(f["p1_units"], f["p2_units"]) for f in sc["fights"]]
            if sc.get("fights")
            else [(sc["p1_units"], sc["p2_units"])]
        )
        for p1_e, p2_e in pairs:
            front_gaps.append(min_frontline_gap(p1_e, p2_e))
            centroid_gaps.append(centroid_separation(p1_e, p2_e))

    def _stats(vals: list[float]) -> dict[str, float]:
        if not vals:
            return {"min": 0.0, "median": 0.0, "max": 0.0}
        ordered = sorted(vals)
        mid = len(ordered) // 2
        med = (
            ordered[mid]
            if len(ordered) % 2 == 1
            else 0.5 * (ordered[mid - 1] + ordered[mid])
        )
        return {
            "min": round(ordered[0], 2),
            "median": round(med, 2),
            "max": round(ordered[-1], 2),
        }

    return {
        "min_frontline_gap": _stats(front_gaps),
        "centroid_separation": _stats(centroid_gaps),
    }


def centroid_separation(
    p1_entries: list[list[Any]],
    p2_entries: list[list[Any]],
    *,
    ignore_workers: bool = True,
) -> float:
    """Compute Euclidean distance between P1 and P2 unit centroids (falls back to workers on worker-only sides)."""
    workers = {"scv", "probe", "drone", "drone-burrowed"}
    def _center(entries: list[list[Any]]) -> tuple[float, float] | None:
        pts = [
            (float(e[2]), float(e[3]), int(e[1]))
            for e in entries
            if not (ignore_workers and str(e[0]) in workers)
        ]
        if ignore_workers and not pts and entries:
            pts = [(float(e[2]), float(e[3]), int(e[1])) for e in entries]
        tot = sum(w for _, _, w in pts)
        if tot <= 0:
            return None
        return (
            sum(x * w for x, _, w in pts) / tot,
            sum(y * w for _, y, w in pts) / tot,
        )

    c1 = _center(p1_entries)
    c2 = _center(p2_entries)
    if c1 is None or c2 is None:
        return 0.0
    return math.hypot(c2[0] - c1[0], c2[1] - c1[1])


TOWNHALL_REPLAY_TYPES = {
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Nexus",
    "Hatchery",
    "Lair",
    "Hive",
}
WORKER_REPLAY_TYPES = {"SCV", "Probe", "Drone"}


def _cluster_contacts(
    p1_units: list[tuple[str, float, float, bool]],
    p2_units: list[tuple[str, float, float, bool]],
    radius: float = 20.0,
) -> list[tuple[float, float, dict[str, int], dict[str, int], bool]]:
    """Find disjoint spatial battle pockets where P1 and P2 combat units are within contact radius."""
    if not p1_units or not p2_units:
        return []
    # Seed pockets from P1 units that have at least one P2 unit within 16 tiles.
    engaged_p1: list[int] = []
    for idx, (_, x1, y1, _) in enumerate(p1_units):
        if any(math.hypot(x1 - x2, y1 - y2) <= 16.0 for _, x2, y2, _ in p2_units):
            engaged_p1.append(idx)
    if not engaged_p1:
        return []
    used_p1: set[int] = set()
    pockets: list[tuple[float, float, dict[str, int], dict[str, int], bool]] = []
    for seed_idx in engaged_p1:
        if seed_idx in used_p1:
            continue
        sx, sy = p1_units[seed_idx][1], p1_units[seed_idx][2]
        # Gather local P1 and P2 units around the contact seed.
        c1: Counter[str] = Counter()
        c2: Counter[str] = Counter()
        xs: list[float] = []
        ys: list[float] = []
        incompat = False
        for idx, (u, x, y, inc) in enumerate(p1_units):
            if math.hypot(x - sx, y - sy) <= radius:
                used_p1.add(idx)
                if inc:
                    incompat = True
                elif u:
                    c1[u] += 1
                    xs.append(x)
                    ys.append(y)
        for u, x, y, inc in p2_units:
            if math.hypot(x - sx, y - sy) <= radius:
                if inc:
                    incompat = True
                elif u:
                    c2[u] += 1
                    xs.append(x)
                    ys.append(y)
        if c1 and c2 and xs:
            cx = sum(xs) / len(xs)
            cy = sum(ys) / len(ys)
            pockets.append((cx, cy, dict(c1), dict(c2), incompat))
    return pockets


MAX_POSITION_SAMPLE_AGE = 224
MAX_MISSING_POSITION_FRAC = 0.35


def _extract_contacts_from_game(
    sha: str,
    split: str,
    mu_by_side: dict[int, str],
    replay_map: str,
    patch: str,
    units_raw: dict[Any, Any],
    positions_raw: list[Any],
    orders_raw: list[Any] | tuple[Any, ...],
    b_sides: dict[int, dict[str, Any]],
    single_by_mu: dict[str, list[dict[str, Any]]],
    multi_by_mu: dict[str, list[dict[str, Any]]],
    *,
    max_sample_age: int = MAX_POSITION_SAMPLE_AGE,
    max_missing_pos_frac: float = MAX_MISSING_POSITION_FRAC,
) -> None:
    """Mine Base75689-clean single-front and multi-front battle pockets from one game."""
    if 1 not in mu_by_side or 2 not in mu_by_side:
        return

    # Index position snapshots by tick AND chronologically by unit tag (D1/D2).
    pos_by_tick: dict[int, dict[int, tuple[float, float]]] = defaultdict(dict)
    raw_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
    for tick, tag, x, y in positions_raw:
        itick = int(tick)
        itag = int(tag)
        fx, fy = float(x), float(y)
        pos_by_tick[itick][itag] = (fx, fy)
        raw_by_tag[itag].append((itick, fx, fy))
    snap_ticks = sorted(t for t in pos_by_tick if t >= 3360)
    if not snap_ticks:
        return

    pos_ticks_by_tag: dict[int, list[int]] = {}
    pos_xy_by_tag: dict[int, list[tuple[float, float]]] = {}
    for itag, rows in raw_by_tag.items():
        rows.sort(key=lambda r: r[0])
        pos_ticks_by_tag[itag] = [r[0] for r in rows]
        pos_xy_by_tag[itag] = [(r[1], r[2]) for r in rows]

    def _recent_pos(itag: int, target_tick: int) -> tuple[float, float] | None:
        ticks = pos_ticks_by_tag.get(itag)
        if not ticks:
            return None
        idx = bisect.bisect_right(ticks, target_tick) - 1
        if idx < 0:
            return None
        if target_tick - ticks[idx] > max_sample_age:
            return None
        return pos_xy_by_tag[itag][idx]

    # Pre-index combat units, townhalls, workers, and combat death events using ONLY recent samples (D1).
    halls: list[tuple[int, int, int | None, float, float]] = []
    combat_deaths: list[tuple[int, float, float]] = []
    unit_records: list[tuple[int, int, int, int | None, str, float, float, list[Any]]] = []
    for tag_s, u in units_raw.items():
        owner, born, utype, ux, uy, died, morphs = u
        if owner not in (1, 2):
            continue
        tag = int(tag_s)
        if utype in TOWNHALL_REPLAY_TYPES:
            halls.append((owner, int(born), int(died) if died is not None else None, float(ux), float(uy)))
            continue
        if utype in WORKER_REPLAY_TYPES:
            continue
        if (
            utype not in REPLAY_TO_ARENA_UNIT
            and utype not in ("Cyclone", "Raven", "Mothership")
            and not any(m[1] in REPLAY_TO_ARENA_UNIT for m in (morphs or ()))
        ):
            continue
        unit_records.append(
            (tag, int(owner), int(born), int(died) if died is not None else None, str(utype), float(ux), float(uy), list(morphs or ()))
        )
        if died is not None:
            dpos = _recent_pos(tag, int(died))
            if dpos is not None:
                combat_deaths.append((int(died), dpos[0], dpos[1]))

    # Check blink orders by tick bucket from orders.gz when present.
    blink_ticks: dict[int, set[int]] = defaultdict(set)
    for order in orders_raw:
        if len(order) >= 4 and order[3] == "blink":
            blink_ticks[int(order[0]) // 240 * 240].add(int(order[1]))

    best_single_by_side: dict[int, list[dict[str, Any]]] = {1: [], 2: []}
    p1_pockets_by_tick: list[dict[str, Any]] = []

    for snap_t in snap_ticks:
        snap = pos_by_tick[snap_t]
        # Require active deaths around this snapshot so we capture real combat, not idle rallies.
        near_deaths = [d for d in combat_deaths if snap_t - 60 <= d[0] <= snap_t + 360]
        if len(near_deaths) < 2:
            continue

        p1_live: list[tuple[str, float, float, bool]] = []
        p2_live: list[tuple[str, float, float, bool]] = []
        missing_pos_cnt = 0
        live_total_cnt = 0
        for tag, owner, born, died, utype, _ux, _uy, morphs in unit_records:
            if born > snap_t or (died is not None and died <= snap_t):
                continue
            cur = utype
            for mt, mtype in morphs:
                if mt <= snap_t:
                    cur = mtype
            incompat = cur in ("Cyclone", "Raven", "Mothership")
            mapped = REPLAY_TO_ARENA_UNIT.get(cur, "")
            if not incompat and not mapped:
                continue
            live_total_cnt += 1
            pos = snap.get(tag)
            if pos is None:
                pos = _recent_pos(tag, snap_t)
            if pos is None:
                # D2: never fall back to birth position for unsampled units.
                missing_pos_cnt += 1
                continue
            px, py = pos
            if owner == 1:
                p1_live.append((mapped, px, py, incompat))
            else:
                p2_live.append((mapped, px, py, incompat))

        missing_pos_frac = float(missing_pos_cnt) / max(1, live_total_cnt)
        if missing_pos_cnt > 0 and missing_pos_frac > max_missing_pos_frac:
            continue

        pockets = _cluster_contacts(p1_live, p2_live, radius=20.0)
        if not pockets:
            continue

        # Determine whether each pocket is near a player's base or in the open field.
        live_halls_1 = [(hx, hy) for o, b, d, hx, hy in halls if o == 1 and b <= snap_t and (d is None or d > snap_t)]
        live_halls_2 = [(hx, hy) for o, b, d, hx, hy in halls if o == 2 and b <= snap_t and (d is None or d > snap_t)]

        for cx, cy, c1, c2, incompat in pockets:
            if incompat:
                continue
            if not any(math.hypot(dx - cx, dy - cy) <= 24.0 for _, dx, dy in near_deaths):
                continue
            near_h1 = any(math.hypot(hx - cx, hy - cy) <= 18.0 for hx, hy in live_halls_1)
            near_h2 = any(math.hypot(hx - cx, hy - cy) <= 18.0 for hx, hy in live_halls_2)

            # Merge decoded abilities from battles.json if available, plus Blink from orders.gz.
            abils: set[str] = set()
            if blink_ticks.get(snap_t):
                abils.add("Blink")
            for b_obj in b_sides.values():
                for r in b_obj.get("rows", ()):
                    if abs(int(r[0]) - snap_t) <= 360 and math.hypot(float(r[11]) - cx, float(r[12]) - cy) <= 24.0:
                        abils.update(r[9] or ())

            for p_side in (1, 2):
                mu = mu_by_side[p_side]
                our_race = RACE_NAME[mu[0]]
                enemy_race = RACE_NAME[mu[2]]
                own_raw = c1 if p_side == 1 else c2
                en_raw = c2 if p_side == 1 else c1
                own_c = {u: n for u, n in own_raw.items() if UNIT_RACE.get(u) == our_race}
                en_c = {u: n for u, n in en_raw.items() if UNIT_RACE.get(u) == enemy_race}
                if not own_c or not en_c or not _sides_can_fight_each_other(own_c, en_c):
                    continue
                own_armed = sum(n for u, n in own_c.items() if u not in CONCURRENT_DISALLOWED_UNITS)
                en_armed = sum(n for u, n in en_c.items() if u not in CONCURRENT_DISALLOWED_UNITS)
                if own_armed < 3 or en_armed < 3:
                    continue
                v_own = roster_value(own_c)
                v_en = roster_value(en_c)
                if v_own < 350.0 or v_en < 350.0:
                    continue
                ratio = v_own / max(1.0, v_en)
                if p_side == 1:
                    loc = "Home expansion" if near_h1 else ("Enemy expansion" if near_h2 else "Field")
                else:
                    loc = "Home expansion" if near_h2 else ("Enemy expansion" if near_h1 else "Field")
                contact = {
                    "sha": sha,
                    "split": split,
                    "side": p_side,
                    "match": mu,
                    "our_race": our_race,
                    "enemy_race": enemy_race,
                    "map_replay": replay_map,
                    "patch": patch,
                    "loop": snap_t,
                    "loc": loc,
                    "xy": [round(cx, 1), round(cy, 1)],
                    "own": own_c,
                    "enemy": en_c,
                    "value_ratio": ratio,
                    "abilities": sorted(abils),
                    "score_val": min(v_own, v_en),
                    "missing_position_count": missing_pos_cnt,
                    "missing_position_frac": round(missing_pos_frac, 4),
                }
                best_single_by_side[p_side].append(contact)
                if p_side == 1 and 0.45 <= ratio <= 2.2:
                    p1_pockets_by_tick.append(contact)

    # Keep top contacts per game/side to keep selection fast and diverse.
    for p_side in (1, 2):
        items = best_single_by_side[p_side]
        if not items:
            continue
        items.sort(
            key=lambda c: (
                -min(3, len(c["abilities"])),
                -min(4, len(c["own"]) + len(c["enemy"])),
                abs(math.log(max(0.1, c["value_ratio"]))),
                -min(2500.0, c["score_val"]),
                c["loop"],
            )
        )
        # Keep best field contact and best base contact per game/side.
        kept_locs: set[str] = set()
        for c in items:
            if c["loc"] not in kept_locs:
                kept_locs.add(c["loc"])
                single_by_mu[c["match"]].append(c)
                if len(kept_locs) >= 3:
                    break

    # Detect simultaneous multi-front battles from the same game.
    if len(p1_pockets_by_tick) >= 2:
        best_pair = None
        for i in range(len(p1_pockets_by_tick)):
            for j in range(i + 1, len(p1_pockets_by_tick)):
                a, b = p1_pockets_by_tick[i], p1_pockets_by_tick[j]
                if abs(a["loop"] - b["loop"]) > 480:
                    continue
                if math.hypot(a["xy"][0] - b["xy"][0], a["xy"][1] - b["xy"][1]) < 28.0:
                    continue
                a_own = {u: n for u, n in a["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
                a_en = {u: n for u, n in a["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
                b_own = {u: n for u, n in b["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
                b_en = {u: n for u, n in b["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
                if not (
                    a_own and a_en and b_own and b_en
                    and _sides_can_fight_each_other(a_own, a_en)
                    and _sides_can_fight_each_other(b_own, b_en)
                ):
                    continue
                pair_score = (
                    1 if split == "validation" else 0,
                    len(set(a["abilities"]) | set(b["abilities"])),
                    min(roster_value(a_own), roster_value(a_en), roster_value(b_own), roster_value(b_en)),
                )
                if best_pair is None or pair_score > best_pair[0]:
                    best_pair = (pair_score, [a, b])
        if best_pair is not None:
            mu_s1 = mu_by_side[1]
            multi_by_mu[mu_s1].append(
                {
                    "sha": sha,
                    "split": split,
                    "match": mu_s1,
                    "map_replay": replay_map,
                    "fronts": best_pair[1],
                    "rank": best_pair[0],
                }
            )


def extract_pro_contacts(
    battles_path: Path,
    orders_path: Path,
    allowed_shas: dict[str, str],
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, list[dict[str, Any]]]]:
    """Extract Base75689-clean pro battle snapshots across all 9 matchups from orders.gz + battles.json."""
    battles = json.loads(battles_path.read_text(encoding="utf-8"))
    by_sha: dict[str, dict[int, dict[str, Any]]] = defaultdict(dict)
    for row in battles:
        if row.get("cohort") != "pro":
            continue
        sha = str(row.get("sha", ""))
        if sha not in allowed_shas:
            continue
        by_sha[sha][int(row["side"])] = row

    single_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)
    multi_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)

    with gzip.open(orders_path, "rt", encoding="utf-8") as stream:
        for line in stream:
            game = json.loads(line)
            sha = str(game["sha"])
            if sha not in allowed_shas:
                continue
            sides_meta = game.get("sides") or []
            if len(sides_meta) < 2:
                continue
            mu_by_side = {int(s[0]): str(s[1]) for s in sides_meta}
            b_sides = by_sha.get(sha, {})
            replay_map = str((b_sides.get(1) or b_sides.get(2) or {}).get("map", ""))
            patch = str((b_sides.get(1) or b_sides.get(2) or {}).get("patch", "5.0"))
            _extract_contacts_from_game(
                sha,
                allowed_shas[sha],
                mu_by_side,
                replay_map,
                patch,
                game.get("units", {}),
                game.get("positions", ()),
                game.get("orders", ()),
                b_sides,
                single_by_mu,
                multi_by_mu,
            )

    return single_by_mu, multi_by_mu


def load_peeked_test_origins(
    splits_path: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    exclude_paths: list[Path] | None = None,
) -> set[str]:
    """Return all test-split SHAs appearing in expansion_contacts.json or prior exam artifacts."""
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    test_shas = {sha for sha, sp in splits.items() if sp == "test"}
    peeked = load_reserved_origins(expansion_contacts_path) & test_shas
    for path in exclude_paths or []:
        if not path.exists():
            continue
        files = [path] if path.is_file() else [
            f for f in sorted(path.rglob("*.json")) if f.name != "splits.json"
        ]
        for fpath in files:
            txt = fpath.read_text(encoding="utf-8", errors="ignore")
            for sha in test_shas:
                if sha not in peeked and sha in txt:
                    peeked.add(sha)
    return peeked


def load_virgin_test_origins(
    splits_path: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    exclude_paths: list[Path] | None = None,
) -> tuple[dict[str, str], set[str]]:
    """Return (virgin_test_sha_to_split, peeked_test_shas) strictly excluding reserved/peeked."""
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    peeked = load_peeked_test_origins(splits_path, expansion_contacts_path, exclude_paths)
    virgin = {
        sha: "test"
        for sha, sp in splits.items()
        if sp == "test" and sha not in peeked
    }
    return virgin, peeked


def extract_pro_contacts_from_replays(
    battles_path: Path,
    replays_dir: Path,
    allowed_shas: dict[str, str],
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, list[dict[str, Any]]]]:
    """Extract Base75689-clean battle pockets directly from raw .SC2Replay tracker events."""
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    import pair_events
    from pro import _replay_tools

    tools = _replay_tools()
    battles = json.loads(battles_path.read_text(encoding="utf-8"))
    by_sha: dict[str, dict[int, dict[str, Any]]] = defaultdict(dict)
    for row in battles:
        if row.get("cohort") != "pro":
            continue
        sha = str(row.get("sha", ""))
        if sha not in allowed_shas:
            continue
        by_sha[sha][int(row["side"])] = row

    single_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)
    multi_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)

    for rp in sorted(replays_dir.rglob("*.SC2Replay")):
        sha = hashlib.sha256(rp.read_bytes()).hexdigest()
        if sha not in allowed_shas:
            continue
        b_sides = by_sha.get(sha, {})
        if 1 not in b_sides or 2 not in b_sides:
            continue
        mu_by_side = {1: str(b_sides[1]["match"]), 2: str(b_sides[2]["match"])}
        replay_map = str(b_sides[1].get("map") or b_sides[2].get("map") or "")
        patch = str(b_sides[1].get("patch") or b_sides[2].get("patch") or "5.0")
        archive = tools.StdlibMPQArchive(str(rp))
        tracker_raw = archive.read_file("replay.tracker.events")
        if not tracker_raw:
            continue
        data = pair_events.extract(
            tools.StdlibS2Protocol.decode_replay_tracker_events(tracker_raw),
            (),
        )
        _extract_contacts_from_game(
            sha,
            allowed_shas[sha],
            mu_by_side,
            replay_map,
            patch,
            data.get("units", {}),
            data.get("positions", ()),
            (),
            b_sides,
            single_by_mu,
            multi_by_mu,
        )

    return single_by_mu, multi_by_mu


ABILITY_REQUIRED_ACTORS: dict[str, set[str]] = {
    "Blink": {"stalker"},
    "Psionic Storm": {"high-templar"},
    "Force Field": {"sentry"},
    "Guardian Shield": {"sentry"},
    "Graviton Beam": {"phoenix"},
    "Psionic Transfer": {"adept"},
    "Corrosive Bile": {"ravager"},
    "Transfuse": {"queen"},
    "Fungal Growth": {"infestor"},
    "EMP Round": {"ghost"},
    "Steady Targeting": {"ghost"},
    "Purification Nova": {"disruptor"},
    "Stimpack": {"marine", "marauder"},
    "KD8 Charge": {"reaper"},
}


def _expected_abilities_from_names(
    names: list[str],
    own_counts: dict[str, int],
    arena_mod: Any | None = None,
) -> list[int]:
    arena = arena_mod or load_arena_module()
    canon_fn = getattr(arena, "canonical_ability_id", lambda x: int(x))
    own_set = set(own_counts)
    out: list[int] = []
    for name in names:
        ab = ABILITY_TO_EXPECTED_ID.get(name)
        if ab is None:
            continue
        req = ABILITY_REQUIRED_ACTORS.get(name)
        if req is not None and not (own_set & req):
            continue
        canon = int(canon_fn(ab))
        if canon not in out:
            out.append(canon)
    return out[:2]


def _pick_skirmish_category(own: dict[str, int], enemy: dict[str, int], abilities: list[str]) -> str:
    all_u = set(own) | set(enemy)
    if "Blink" in abilities or ("stalker" in own and len(own) <= 2):
        return "stalker-blink"
    if all_u & {"high-templar", "infestor", "ghost", "viper", "sentry", "disruptor"}:
        return "spellcasters"
    if all_u & {"phoenix", "mutalisk", "corruptor", "viking-fighter", "banshee", "liberator", "oracle"}:
        return "air-superiority"
    return "kiting-concave"


def _make_concave_scenario(
    contact: dict[str, Any],
    local_map: str,
    arena_mod: Any,
    terrain: str = "open",
    id_prefix: str = "pro-v2",
    slot_tag: str = "",
) -> dict[str, Any]:
    # Cap rosters and sanitize construct validity before building concaves.
    cap_n = 18 if ("carrier" in contact["own"] and "carrier" in contact["enemy"]) else 20
    sanitized = sanitize_combat_rosters(
        contact["our_race"],
        contact["enemy_race"],
        cap_roster_proportionally(contact["own"], max_units=cap_n),
        cap_roster_proportionally(contact["enemy"], max_units=cap_n),
        is_multifront=False,
        mode="combat",
    )
    if sanitized is not None:
        own, enemy = sanitized
    else:
        own = cap_roster_proportionally(contact["own"], max_units=cap_n)
        enemy = cap_roster_proportionally(contact["enemy"], max_units=cap_n)
    p1_entries = build_concave_entries(
        own, side=1, base_x=3.95, layer_step=1.9, row_step=1.25, spacing=1.15, min_front_x=3.75, max_radius=17.5
    )
    p2_entries = build_concave_entries(
        enemy, side=2, base_x=3.95, layer_step=1.9, row_step=1.25, spacing=1.15, min_front_x=3.75, max_radius=17.5
    )
    abil_set = set(contact["abilities"])
    p1_upgs = infer_upgrades(contact["our_race"], own, contact["loop"], abil_set, enemy)
    p2_upgs = infer_upgrades(contact["enemy_race"], enemy, contact["loop"], abil_set, own)
    exp_abs = _expected_abilities_from_names(contact["abilities"], own)
    cat = _pick_skirmish_category(own, enemy, contact["abilities"])
    tag_part = f"-{slot_tag}" if slot_tag else ""
    sc: dict[str, Any] = {
        "id": f"{id_prefix}-{contact['match'].lower()}-skirmish{tag_part}-{contact['sha'][:8]}",
        "our_race": contact["our_race"],
        "enemy_race": contact["enemy_race"],
        "description": (
            f"Pro {contact['match']} field skirmish ({contact['split']}) from "
            f"{contact['map_replay']} loop {contact['loop']} with dispersed concave."
        ),
        "origin_match_id": contact["sha"],
        "pro_origin_split": contact["split"],
        "source": "pro-db",
        "tier": "canonical",
        "category": cat,
        "terrain": terrain,
        "scoring_mode": "combat",
        "map": local_map,
        "max_loops": 1120,
        "stalemate_no_damage_loops": 336,
        "disperse_spawns": True,
        "p1_upgrades": p1_upgs,
        "p2_upgrades": p2_upgs,
        "p1_units": p1_entries,
        "p2_units": p2_entries,
        "patterns": ["pro-authentic", "dispersed-concave", cat],
        "pro_evidence": {
            "split": contact["split"],
            "replay_map": contact["map_replay"],
            "loop": contact["loop"],
            "side": contact["side"],
            "abilities": contact["abilities"],
            "raw_own_counts": contact["own"],
            "raw_enemy_counts": contact["enemy"],
        },
    }
    if exp_abs:
        sc["expected_abilities"] = exp_abs
    e1 = caster_energy_map(own)
    e2 = caster_energy_map(enemy)
    if e1:
        sc["p1_energy"] = e1
    if e2:
        sc["p2_energy"] = e2
    sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
    return sc


def _make_multifront_scenario(
    mu: str,
    fronts: list[dict[str, Any]],
    origin_sha: str,
    origin_split: str,
    replay_map: str,
    local_map: str,
    arena_mod: Any,
    id_prefix: str = "pro-v2",
    slot_tag: str = "",
) -> dict[str, Any]:
    our_race = RACE_NAME[mu[0]]
    enemy_race = RACE_NAME[mu[2]]
    fight_specs: list[dict[str, Any]] = []
    p1_upgs_all: list[str] = []
    p2_upgs_all: list[str] = []
    p1_counts_all: Counter[str] = Counter()
    p2_counts_all: Counter[str] = Counter()
    for idx, f in enumerate(fronts):
        own_raw = {u: n for u, n in f["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
        en_raw = {u: n for u, n in f["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS}
        san = sanitize_combat_rosters(
            our_race,
            enemy_race,
            cap_roster_proportionally(own_raw, max_units=12),
            cap_roster_proportionally(en_raw, max_units=12),
            is_multifront=True,
            mode="combat",
        )
        if san is not None:
            own, enemy = san
        else:
            own = cap_roster_proportionally(own_raw, max_units=12)
            enemy = cap_roster_proportionally(en_raw, max_units=12)
        p1_counts_all.update(own)
        p2_counts_all.update(enemy)
        # Compact 3-layer concave keeping ground footprints inside fight_sites' core
        # [-7, +7] x [-4, +4] walkable patch while preserving 7.5-7.9t loop-0 sight gap.
        p1_e = build_concave_entries(
            own,
            side=1,
            base_x=3.95,
            layer_step=1.10,
            row_step=0.95,
            spacing=0.90,
            min_front_x=3.75,
            max_radius=11.0,
            max_per_row=8,
        )
        p2_e = build_concave_entries(
            enemy,
            side=2,
            base_x=3.95,
            layer_step=1.10,
            row_step=0.95,
            spacing=0.90,
            min_front_x=3.75,
            max_radius=11.0,
            max_per_row=8,
        )
        fight_specs.append(
            {
                "p1_units": p1_e,
                "p2_units": p2_e,
                "source": {
                    "formation": "concave",
                    "front_index": idx + 1,
                    "origin_sha": f["sha"],
                    "origin_loop": f["loop"],
                },
            }
        )
        abil_set = set(f["abilities"])
        for u in infer_upgrades(our_race, own, f["loop"], abil_set, enemy):
            if u not in p1_upgs_all:
                p1_upgs_all.append(u)
        for u in infer_upgrades(enemy_race, enemy, f["loop"], abil_set, own):
            if u not in p2_upgs_all:
                p2_upgs_all.append(u)

    tag_part = f"-{slot_tag}" if slot_tag else ""
    sc: dict[str, Any] = {
        "id": f"{id_prefix}-{mu.lower()}-multifront{tag_part}-{origin_sha[:8]}",
        "our_race": our_race,
        "enemy_race": enemy_race,
        "description": (
            f"Pro {mu} {len(fight_specs)}-front simultaneous skirmish ({origin_split}) "
            f"from {replay_map} with dispersed concaves and disengage grace."
        ),
        "origin_match_id": origin_sha,
        "pro_origin_split": origin_split,
        "source": "pro-db",
        "tier": "canonical",
        "category": "kiting-concave",
        "terrain": "open",
        "scoring_mode": "combat",
        "map": local_map,
        "max_loops": 1120,
        "stalemate_no_damage_loops": 336,
        "concede_grace_loops": 168,
        "allow_disengage": True,
        "disperse_spawns": True,
        "p1_upgrades": p1_upgs_all,
        "p2_upgrades": p2_upgs_all,
        "fights": fight_specs,
        "patterns": ["pro-authentic", "multifront-concave", "disengage-allowed"],
        "pro_evidence": {
            "split": origin_split,
            "replay_map": replay_map,
            "front_origins": [{"sha": f["sha"], "loop": f["loop"]} for f in fronts],
        },
    }
    e1 = caster_energy_map(dict(p1_counts_all))
    e2 = caster_energy_map(dict(p2_counts_all))
    if e1:
        sc["p1_energy"] = e1
    if e2:
        sc["p2_energy"] = e2
    sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
    return sc


def _make_mineral_scenario(
    contact: dict[str, Any],
    local_map: str,
    arena_mod: Any,
    *,
    mode: str,
    id_prefix: str = "pro-v2",
    slot_tag: str = "",
) -> dict[str, Any]:
    """Build either a mineral-defense or worker-runby drill from a real base-pressure contact."""
    san = sanitize_combat_rosters(
        contact["our_race"],
        contact["enemy_race"],
        cap_roster_proportionally(contact["own"], max_units=12),
        cap_roster_proportionally(contact["enemy"], max_units=12),
        is_multifront=False,
        mode=mode,
    )
    if san is not None:
        own, enemy = san
    else:
        own = cap_roster_proportionally(contact["own"], max_units=12)
        enemy = cap_roster_proportionally(contact["enemy"], max_units=12)
    abil_set = set(contact["abilities"])
    p1_upgs = infer_upgrades(contact["our_race"], own, contact["loop"], abil_set, enemy)
    p2_upgs = infer_upgrades(contact["enemy_race"], enemy, contact["loop"], abil_set, own)
    w_p1 = WORKER_NAME[contact["match"][0]]
    w_p2 = WORKER_NAME[contact["match"][2]]
    tag_part = f"-{slot_tag}" if slot_tag else ""

    if mode == "worker-runby":
        p1_entries = build_mineral_line_entries(own, anchor_x=12.2, spacing=1.1, max_radius=19.0, depth_dir=1.0)
        p2_def = build_mineral_line_entries(enemy, anchor_x=4.5, spacing=1.1, max_radius=12.0, depth_dir=-1.0)
        p2_entries = [[w_p2, 14, -3.2, 0.0]] + p2_def
        sc: dict[str, Any] = {
            "id": f"{id_prefix}-{contact['match'].lower()}-runby{tag_part}-{contact['sha'][:8]}",
            "our_race": contact["our_race"],
            "enemy_race": contact["enemy_race"],
            "description": (
                f"Pro {contact['match']} mineral-line raid ({contact['split']}) from "
                f"{contact['map_replay']} loop {contact['loop']}."
            ),
            "origin_match_id": contact["sha"],
            "pro_origin_split": contact["split"],
            "source": "pro-db",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": 4,
            "map": local_map,
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": p1_upgs,
            "p2_upgrades": p2_upgs,
            "p1_units": p1_entries,
            "p2_units": p2_entries,
            "patterns": ["pro-authentic", "worker-runby", "dispersed-approach"],
        }
    else:
        p1_def = build_mineral_line_entries(own, anchor_x=4.5, spacing=1.1, max_radius=12.0, depth_dir=-1.0)
        p1_entries = [[w_p1, 14, -3.2, 0.0]] + p1_def
        p2_entries = build_mineral_line_entries(enemy, anchor_x=12.2, spacing=1.1, max_radius=19.0, depth_dir=1.0)
        sc = {
            "id": f"{id_prefix}-{contact['match'].lower()}-defense{tag_part}-{contact['sha'][:8]}",
            "our_race": contact["our_race"],
            "enemy_race": contact["enemy_race"],
            "description": (
                f"Pro {contact['match']} mineral-line defense ({contact['split']}) from "
                f"{contact['map_replay']} loop {contact['loop']}."
            ),
            "origin_match_id": contact["sha"],
            "pro_origin_split": contact["split"],
            "source": "pro-db",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": 400.0,
            "post_clear_tail_loops": 135,
            "map": local_map,
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": p1_upgs,
            "p2_upgrades": p2_upgs,
            "p1_units": p1_entries,
            "p2_units": p2_entries,
            "patterns": ["pro-authentic", "mineral-defense", "dispersed-approach"],
        }
    sc["pro_evidence"] = {
        "split": contact["split"],
        "replay_map": contact["map_replay"],
        "loop": contact["loop"],
        "side": contact["side"],
        "loc": contact["loc"],
        "abilities": contact["abilities"],
        "raw_own_counts": contact["own"],
        "raw_enemy_counts": contact["enemy"],
    }
    e1 = caster_energy_map(own)
    e2 = caster_energy_map(enemy)
    if e1:
        sc["p1_energy"] = e1
    if e2:
        sc["p2_energy"] = e2
    sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
    return sc


def build_pro_authentic_dev_suite(
    battles_path: Path,
    orders_path: Path,
    splits_path: Path,
    maps_dir: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
) -> dict[str, Any]:
    """Build 27 pro-authentic dev drills (3 per matchup across all 9 matchups)."""
    arena_mod = load_arena_module()
    allowed_shas, reserved = load_allowed_origins(splits_path, expansion_contacts_path)
    available_maps = discover_maps(maps_dir)
    single_by_mu, multi_by_mu = extract_pro_contacts(battles_path, orders_path, allowed_shas)

    scenarios: list[dict[str, Any]] = []
    used_origins: set[str] = set()
    map_cursor = 0

    for mu_idx, mu in enumerate(MATCHUPS):
        cands = single_by_mu.get(mu, [])
        if not cands:
            raise ValueError(f"No allowed train/validation pro contacts found for {mu}")

        # Slot A: High-signal 1-front concave skirmish (prefer spells/air/mixed roster, balanced value, validation bias).
        balanced = [c for c in cands if 0.70 <= c["value_ratio"] <= 1.45 and c["sha"] not in used_origins]
        if not balanced:
            balanced = [c for c in cands if c["sha"] not in used_origins] or cands
        balanced.sort(
            key=lambda c: (
                -(1 if c["split"] == "validation" else 0),
                -min(3, len(c["abilities"])),
                -min(4, len(c["own"]) + len(c["enemy"])),
                abs(math.log(max(0.1, c["value_ratio"]))),
                -min(2500.0, c["score_val"]),
                c["sha"],
                c["loop"],
            )
        )
        terrain_a = "high-ground-ramp" if mu_idx % 3 == 1 else "open"
        pick_a = None
        scen_a = None
        for cand_a in balanced:
            map_try = choose_local_map(cand_a["map_replay"], available_maps, map_cursor)
            sc_try = _make_concave_scenario(cand_a, map_try, arena_mod, terrain=terrain_a)
            if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                pick_a = cand_a
                scen_a = sc_try
                break
        if pick_a is None or scen_a is None:
            pick_a = balanced[0]
            map_try = choose_local_map(pick_a["map_replay"], available_maps, map_cursor)
            scen_a = _make_concave_scenario(pick_a, map_try, arena_mod, terrain=terrain_a)
        used_origins.add(pick_a["sha"])
        map_cursor += 1
        scenarios.append(scen_a)

        # Slot B: 2-front (or 3-front if available) concurrent skirmish (every front construct-valid!).
        # Prefer validation native multi-fronts first, then validation paired fronts, before any train fallback.
        multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_origins]
        multi_val = [m for m in multi_cands if m["split"] == "validation"]
        multi_train = [m for m in multi_cands if m["split"] != "validation"]
        multi_val.sort(key=lambda m: (-m["rank"][1], -m["rank"][2], m["sha"]))
        multi_train.sort(key=lambda m: (-m["rank"][1], -m["rank"][2], m["sha"]))
        scen_b = None
        pick_b_shas: list[str] = []
        for cand_b in multi_val:
            map_try = choose_local_map(cand_b["map_replay"], available_maps, map_cursor)
            sc_try = _make_multifront_scenario(
                mu,
                cand_b["fronts"],
                cand_b["sha"],
                cand_b["split"],
                cand_b["map_replay"],
                map_try,
                arena_mod,
            )
            if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                scen_b = sc_try
                pick_b_shas = [cand_b["sha"]]
                break
        if scen_b is None:
            # Try pairing two distinct validation contacts before falling back to train origins.
            val_pair_pool = [
                c
                for c in cands
                if c["split"] == "validation"
                and c["sha"] not in used_origins
                and 0.65 <= c["value_ratio"] <= 1.55
                and sanitize_combat_rosters(
                    c["our_race"],
                    c["enemy_race"],
                    {u: n for u, n in c["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                    {u: n for u, n in c["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                    is_multifront=True,
                    mode="combat",
                )
                is not None
            ]
            val_pair_pool.sort(key=lambda c: (-c["score_val"], c["sha"]))
            val_distinct: list[dict[str, Any]] = []
            seen_vp: set[str] = set()
            for vc in val_pair_pool:
                if vc["sha"] not in seen_vp:
                    seen_vp.add(vc["sha"])
                    val_distinct.append(vc)
            if len(val_distinct) >= 2:
                f1, f2 = val_distinct[0], val_distinct[1]
                map_try = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                sc_try = _make_multifront_scenario(
                    mu,
                    [f1, f2],
                    f1["sha"],
                    f1["split"],
                    f1["map_replay"],
                    map_try,
                    arena_mod,
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    scen_b = sc_try
                    pick_b_shas = [f1["sha"], f2["sha"]]
        if scen_b is None:
            for cand_b in multi_train:
                map_try = choose_local_map(cand_b["map_replay"], available_maps, map_cursor)
                sc_try = _make_multifront_scenario(
                    mu,
                    cand_b["fronts"],
                    cand_b["sha"],
                    cand_b["split"],
                    cand_b["map_replay"],
                    map_try,
                    arena_mod,
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    scen_b = sc_try
                    pick_b_shas = [cand_b["sha"]]
                    break
        if scen_b is None:
            # Final fallback: pair two distinct balanced pro contacts from this matchup.
            pair_pool = [
                c
                for c in cands
                if c["sha"] not in used_origins
                and 0.65 <= c["value_ratio"] <= 1.55
                and sanitize_combat_rosters(
                    c["our_race"],
                    c["enemy_race"],
                    {u: n for u, n in c["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                    {u: n for u, n in c["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                    is_multifront=True,
                    mode="combat",
                )
                is not None
            ]
            pair_pool.sort(key=lambda c: (-(1 if c["split"] == "validation" else 0), -c["score_val"], c["sha"]))
            if len(pair_pool) < 2:
                pair_pool = [c for c in cands if c["sha"] not in used_origins][:4]
            f1 = pair_pool[0]
            f2 = next((c for c in pair_pool[1:] if c["sha"] != f1["sha"]), pair_pool[min(1, len(pair_pool) - 1)])
            pick_b_shas = [f1["sha"], f2["sha"]]
            map_try = choose_local_map(f1["map_replay"], available_maps, map_cursor)
            scen_b = _make_multifront_scenario(
                mu,
                [f1, f2],
                f1["sha"],
                f1["split"],
                f1["map_replay"],
                map_try,
                arena_mod,
            )
        for sha_b in pick_b_shas:
            used_origins.add(sha_b)
        map_cursor += 1
        scenarios.append(scen_b)

        # Slot C: Mineral-line defense or worker-runby harass from a real base-pressure pro contact.
        want_runby = mu_idx % 3 == 2
        slot_c_mode = "worker-runby" if want_runby else "mineral-defense"
        if want_runby:
            loc_pref = ("Enemy expansion", "Enemy main", "Home expansion")
        else:
            loc_pref = ("Home expansion", "Home main", "Enemy expansion")
        base_cands = [
            c
            for c in cands
            if c["sha"] not in used_origins
            and c["loc"] in loc_pref
            and 0.4 <= c["value_ratio"] <= 2.4
            and (not want_runby or roster_value(c["own"]) <= 3200.0)
        ]
        if not base_cands:
            base_cands = [c for c in cands if c["sha"] not in used_origins] or cands
        base_cands.sort(
            key=lambda c: (
                loc_pref.index(c["loc"]) if c["loc"] in loc_pref else 9,
                -(1 if c["split"] == "validation" else 0),
                -min(2, len(c["abilities"])),
                abs(math.log(max(0.1, c["value_ratio"]))),
                c["sha"],
                c["loop"],
            )
        )
        pick_c = None
        scen_c = None
        for cand_c in base_cands + [c for c in cands if c["sha"] not in used_origins]:
            map_try = choose_local_map(cand_c["map_replay"], available_maps, map_cursor)
            sc_try = _make_mineral_scenario(cand_c, map_try, arena_mod, mode=slot_c_mode)
            if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                pick_c = cand_c
                scen_c = sc_try
                break
        if pick_c is None or scen_c is None:
            pick_c = base_cands[0]
            map_try = choose_local_map(pick_c["map_replay"], available_maps, map_cursor)
            scen_c = _make_mineral_scenario(pick_c, map_try, arena_mod, mode=slot_c_mode)
        used_origins.add(pick_c["sha"])
        map_cursor += 1
        scenarios.append(scen_c)

    assert_no_leakage(scenarios, splits_path, expansion_contacts_path)
    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"Construct-validity lint failed on pro-authentic-dev: {lint_errs[:5]}")
    return {
        "schema_version": 3,
        "suite_name": "pro-authentic-dev",
        "splits_used": list(ALLOWED_DEV_SPLITS),
        "reserved_excluded_count": len(reserved),
        "scenarios": scenarios,
    }


def _seed_for_id(sid: str) -> int:
    digest = hashlib.sha256(sid.encode("utf-8")).digest()
    return (int.from_bytes(digest[:4], "big") % 2_000_000_000) + 1


def build_film_room_repro_suite(maps_dir: Path) -> dict[str, Any]:
    """Build dual-live Base75689-compatible reproductions of the open film-room notes."""
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    scenarios: list[dict[str, Any]] = [
        # Film Note #2: Balanced Reaper harass vs Queen + Speedlings + Drones (live P1 & P2).
        {
            "id": "film-note02-zvt-reaper-queen-speedling-defense",
            "our_race": "Zerg",
            "enemy_race": "Terran",
            "description": (
                "Film Note #2 repro (live dual-bot): 16 Drones, 2 Queens, and 6 Speedlings "
                "defending the main plateau against 5 microing Reapers with KD8 and cliff-kiting."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": 350.0,
            "post_clear_tail_loops": 135,
            "map": _pick_map(0),
            "duel_seed": _seed_for_id("film-note02-zvt-reaper-queen-speedling-defense"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["MetabolicBoost"],
            "p2_upgrades": [],
            "p1_energy": {"queen": 50.0},
            "expected_abilities": [1664],
            "p1_units": [["drone", 16, -3.2, 0.0]]
            + build_mineral_line_entries({"queen": 2, "zergling": 6}, anchor_x=4.5, spacing=1.1, depth_dir=-1.0),
            "p2_units": build_mineral_line_entries({"reaper": 5}, anchor_x=11.8, spacing=1.25, depth_dir=1.0),
            "patterns": ["film-room-repro", "note-2", "reaper-micro", "mineral-defense"],
            "film_note_id": 2,
        },
        # Film Note #3: Balanced Drone + early Ling mineral harass vs Protoss main (live P1 & P2).
        {
            "id": "film-note03-pvz-drone-ling-mineral-defense",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Note #3 repro (live dual-bot): Protoss main mineral line defending "
                "against an engaging 2-Drone and 6-Speedling mineral pressure."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": 250.0,
            "post_clear_tail_loops": 135,
            "map": _pick_map(3),
            "duel_seed": _seed_for_id("film-note03-pvz-drone-ling-mineral-defense"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": [],
            "p2_upgrades": ["MetabolicBoost"],
            "p1_units": [["probe", 14, -3.2, 0.0]]
            + build_mineral_line_entries({"zealot": 1, "adept": 1}, anchor_x=4.5, spacing=1.2, depth_dir=-1.0),
            "p2_units": [["drone", 1, 11.7, -1.4], ["drone", 1, 11.7, 1.4]]
            + build_mineral_line_entries({"zergling": 6}, anchor_x=11.9, spacing=1.05, depth_dir=1.0),
            "patterns": ["film-room-repro", "note-3", "drone-harass", "mineral-defense"],
            "film_note_id": 3,
        },
        # Film Note #5: Balanced 3-front TvT concurrent skirmish replacing unfair volley-40-press.
        {
            "id": "film-note05-tvt-multifront-tank-bio-skirmish",
            "our_race": "Terran",
            "enemy_race": "Terran",
            "description": (
                "Film Note #5 repro (live dual-bot): 3 balanced concurrent TvT fronts with "
                "dispersed Marine/Marauder/Tank/Viking concaves and disengage grace."
            ),
            "source": "replay-review",
            "tier": "canonical",
            "category": "kiting-concave",
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(1),
            "duel_seed": _seed_for_id("film-note05-tvt-multifront-tank-bio-skirmish"),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "concede_grace_loops": 168,
            "allow_disengage": True,
            "disperse_spawns": True,
            "p1_upgrades": ["Stim", "CombatShield"],
            "p2_upgrades": ["Stim", "CombatShield"],
            "fights": [
                {
                    "p1_units": build_concave_entries({"marine": 6, "siege-tank-sieged": 1}, side=1, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "p2_units": build_concave_entries({"marine": 6, "siege-tank-sieged": 1}, side=2, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "source": {"formation": "concave", "front_index": 1},
                },
                {
                    "p1_units": build_concave_entries({"marine": 5, "marauder": 2, "viking-fighter": 2}, side=1, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "p2_units": build_concave_entries({"marine": 5, "marauder": 2, "viking-fighter": 2}, side=2, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "source": {"formation": "concave", "front_index": 2},
                },
                {
                    "p1_units": build_concave_entries({"marine": 6, "siege-tank": 1, "hellion": 2}, side=1, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "p2_units": build_concave_entries({"marine": 6, "siege-tank": 1, "hellion": 2}, side=2, base_x=3.95, layer_step=1.65, row_step=1.15, spacing=1.05, min_front_x=3.75, max_radius=11.5),
                    "source": {"formation": "concave", "front_index": 3},
                },
            ],
            "patterns": ["film-room-repro", "note-5", "multifront-concave"],
            "film_note_id": 5,
        },
        # Film Note #7: Late-game TvZ Ghost/Viking/Bio vs Brood Lord/Ultra/Infestor concave.
        {
            "id": "film-note07-tvz-ghost-bio-vs-brood-ultra-infestor",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "description": (
                "Film Note #7 repro (live dual-bot): Dispersed Terran Ghost/Bio/Viking/Medivac "
                "concave vs Zerg Brood Lord/Ultralisk/Infestor/Corruptor with active casting on both sides."
            ),
            "source": "replay-review",
            "tier": "canonical",
            "category": "spellcasters",
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(4),
            "duel_seed": _seed_for_id("film-note07-tvz-ghost-bio-vs-brood-ultra-infestor"),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["Stim", "CombatShield", "ConcussiveShells"],
            "p2_upgrades": ["ChitinousPlating", "AnabolicSynthesis", "MetabolicBoost"],
            "p1_energy": {"ghost": 100.0, "medivac": 100.0},
            "p2_energy": {"infestor": 100.0},
            "expected_abilities": [2714],
            "p1_units": build_concave_entries(
                {"marauder": 8, "marine": 6, "ghost": 5, "viking-fighter": 6, "medivac": 2},
                side=1,
                base_x=3.95,
                layer_step=1.9,
                row_step=1.25,
                min_front_x=3.75,
                max_radius=17.5,
            ),
            "p2_units": build_concave_entries(
                {"zergling": 6, "ultralisk": 2, "infestor": 2, "corruptor": 4, "brood-lord": 3},
                side=2,
                base_x=3.95,
                layer_step=1.9,
                row_step=1.25,
                min_front_x=3.75,
                max_radius=17.5,
            ),
            "patterns": ["film-room-repro", "note-7", "ghost-snipe", "infestor-fungal", "dispersed-concave"],
            "film_note_id": 7,
        },
        # Film Note #9/#10: 3-Adept Shade harass vs Queen + Speedlings + Drones (live P1 & P2).
        {
            "id": "film-note09-pvz-2adept-shade-vs-queen-ling",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Notes #9/#10 repro (live dual-bot): 3 Glaive Adepts using Shades to split "
                "past 1 Queen and 6 Speedlings toward 16 mining Drones."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": 3,
            "map": _pick_map(6),
            "duel_seed": _seed_for_id("film-note09-pvz-2adept-shade-vs-queen-ling"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["ResonatingGlaives"],
            "p2_upgrades": ["MetabolicBoost"],
            "p2_energy": {"queen": 50.0},
            "expected_abilities": [2544],
            "p1_units": build_mineral_line_entries({"adept": 3}, anchor_x=11.6, spacing=1.4, depth_dir=1.0),
            "p2_units": [["drone", 16, -3.2, 0.0]]
            + build_mineral_line_entries({"queen": 1, "zergling": 6}, anchor_x=4.5, spacing=1.1, depth_dir=-1.0),
            "patterns": ["film-room-repro", "note-9", "note-10", "adept-shade-split"],
            "film_note_id": 9,
        },
        # Film Note #11: Balanced 4-Adept open Shade split vs Speedlings + Queens.
        {
            "id": "film-note11-pvz-3adept-shade-split-vs-lings-queens",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Note #11 repro (live dual-bot): 4 Glaive Adepts splitting Shades and bodies "
                "away from 8 Speedlings and 2 Queens in open field."
            ),
            "source": "replay-review",
            "tier": "canonical",
            "category": "spellcasters",
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(4),
            "duel_seed": _seed_for_id("film-note11-pvz-3adept-shade-split-vs-lings-queens"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["ResonatingGlaives"],
            "p2_upgrades": ["MetabolicBoost"],
            "p2_energy": {"queen": 50.0},
            "expected_abilities": [2544],
            "p1_units": build_concave_entries({"adept": 4}, side=1, base_x=3.95, spacing=1.4, min_front_x=3.75),
            "p2_units": build_concave_entries({"zergling": 8, "queen": 2}, side=2, base_x=3.95, layer_step=1.8, row_step=1.2, spacing=1.15, min_front_x=3.75),
            "patterns": ["film-room-repro", "note-11", "adept-shade-split"],
            "film_note_id": 11,
        },
    ]

    for sc in scenarios:
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"Construct-validity lint failed on film-room-repro: {lint_errs}")

    return {
        "schema_version": 3,
        "suite_name": "film-room-repro-v2.5",
        "notes_covered": [2, 3, 5, 7, 9, 10, 11],
        "quarantined_notes": {
            "6": "Raven Anti-Armor Missile / Stasis Ward drill quarantined due to Base75689 (4.10) vs 5.0.14 Raven spell drift.",
            "8": "1 Zergling vs 3 Zerglings + Queen scout moment moved to noncombat-v2.5.json under support-survival scout-evade.",
        },
        "scenarios": scenarios,
    }


def build_worker_rush_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 15 symmetric worker-rush combat drills (<=7.5t loop-0 sight, dispersed spawns)."""
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _rush_offense(
        sid: str,
        our_race: str,
        enemy_race: str,
        atk_w: str,
        atk_n: int,
        def_w: str,
        def_n: int,
        map_idx: int,
        desc: str,
    ) -> dict[str, Any]:
        return {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "worker-rush-suite",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": max(4, atk_n // 3),
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_units": build_mineral_line_entries({atk_w: atk_n}, anchor_x=3.3, spacing=0.80, row_step=0.75, max_radius=6.0, depth_dir=1.0),
            "p2_units": [[def_w, def_n, -3.2, 0.0]],
            "patterns": ["worker-rush-combat", "worker-rush-offense", "dispersed-approach"],
        }

    def _rush_defense(
        sid: str,
        our_race: str,
        enemy_race: str,
        def_w: str,
        def_n: int,
        atk_w: str,
        atk_n: int,
        map_idx: int,
        desc: str,
        pass_min: float = 300.0,
    ) -> dict[str, Any]:
        return {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "worker-rush-suite",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": pass_min,
            "post_clear_tail_loops": 135,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_units": [[def_w, def_n, -3.2, 0.0]],
            "p2_units": build_mineral_line_entries({atk_w: atk_n}, anchor_x=3.3, spacing=0.80, row_step=0.75, max_radius=6.0, depth_dir=1.0),
            "patterns": ["worker-rush-combat", "worker-rush-defense", "dispersed-approach"],
        }

    def _worker_brawl(
        sid: str,
        our_race: str,
        enemy_race: str,
        w1: str,
        n1: int,
        w2: str,
        n2: int,
        map_idx: int,
        desc: str,
    ) -> dict[str, Any]:
        return {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "worker-rush-suite",
            "tier": "canonical",
            "category": "early-rush-defense",
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_units": build_concave_entries({w1: n1}, side=1, base_x=3.55, layer_step=1.1, row_step=0.95, spacing=0.95, min_front_x=3.5, max_radius=9.0),
            "p2_units": build_concave_entries({w2: n2}, side=2, base_x=3.55, layer_step=1.1, row_step=0.95, spacing=0.95, min_front_x=3.5, max_radius=9.0),
            "patterns": ["worker-rush-combat", "worker-brawl", "dispersed-concave"],
        }

    scenarios: list[dict[str, Any]] = [
        # 12-Drone rush offense across all 3 matchups
        _rush_offense("wr-01-zvp-12drone-rush-vs-probes", "Zerg", "Protoss", "drone", 12, "probe", 14, 0, "Worker-rush offense (ZvP): 12 Drones rushing 14 Protoss Probes in main mineral line."),
        _rush_offense("wr-02-zvt-12drone-rush-vs-scvs", "Zerg", "Terran", "drone", 12, "scv", 14, 1, "Worker-rush offense (ZvT): 12 Drones rushing 14 Terran SCVs in main mineral line."),
        _rush_offense("wr-03-zvz-12drone-rush-vs-drones", "Zerg", "Zerg", "drone", 12, "drone", 14, 2, "Worker-rush offense (ZvZ): 12 Drones rushing 14 Zerg Drones in main mineral line."),
        # 12-Drone rush defense across all 3 matchups
        _rush_defense("wr-04-pvz-probe-hold-vs-12drone-rush", "Protoss", "Zerg", "probe", 14, "drone", 12, 3, "Worker-rush defense (PvZ): 14 Probes defending main against 12-Drone rush."),
        _rush_defense("wr-05-tvz-scv-hold-vs-12drone-rush", "Terran", "Zerg", "scv", 14, "drone", 12, 4, "Worker-rush defense (TvZ): 14 SCVs defending main against 12-Drone rush."),
        _rush_defense("wr-06-zvz-drone-hold-vs-12drone-rush", "Zerg", "Zerg", "drone", 14, "drone", 12, 5, "Worker-rush defense (ZvZ): 14 Drones defending main against 12-Drone rush."),
        # 15-Probe rush defense (fixed r02/r05/r06 within 7.2t loop-0 sight)
        _rush_defense("wr-07-zvp-drone-hold-vs-15probe-rush", "Zerg", "Protoss", "drone", 16, "probe", 15, 0, "Worker-rush defense (ZvP, fixed r02): 16 Drones holding 15-Probe rush in loop-0 sight."),
        _rush_defense("wr-08-tvp-scv-hold-vs-15probe-rush", "Terran", "Protoss", "scv", 16, "probe", 15, 1, "Worker-rush defense (TvP, fixed r05): 16 SCVs holding 15-Probe rush in loop-0 sight."),
        _rush_defense("wr-09-pvp-probe-hold-vs-15probe-rush", "Protoss", "Protoss", "probe", 16, "probe", 15, 2, "Worker-rush defense (PvP, fixed r06): 16 Probes holding 15-Probe rush in loop-0 sight."),
        # 15-Probe rush offense (attacker POV)
        _rush_offense("wr-10-pvz-15probe-rush-vs-drones", "Protoss", "Zerg", "probe", 15, "drone", 16, 3, "Worker-rush offense (PvZ): 15 Probes rushing 16 Zerg Drones in main mineral line."),
        _rush_offense("wr-11-pvp-15probe-rush-vs-probes", "Protoss", "Protoss", "probe", 15, "probe", 16, 4, "Worker-rush offense (PvP): 15 Probes rushing 16 Protoss Probes in main mineral line."),
        # SCV pull / open worker-vs-worker combat brawls
        _worker_brawl("wr-12-tvp-scv-pull-vs-probes", "Terran", "Protoss", "scv", 14, "probe", 14, 5, "Worker-rush brawl (TvP): 14 SCVs vs 14 Probes in open field loop-0 contact."),
        _worker_brawl("wr-13-tvz-scv-pull-vs-drones", "Terran", "Zerg", "scv", 14, "drone", 14, 6, "Worker-rush brawl (TvZ): 14 SCVs vs 14 Drones in open field loop-0 contact."),
        # Promoted sc2-nc-06 Drone drill-stack vs 10 Probes + early 8-Drone cheese defense
        _rush_defense("wr-14-zvp-nc06-drone-drill-vs-10probes", "Zerg", "Protoss", "drone", 12, "probe", 10, 0, "Promoted sc2-nc-06 (ZvP): 12 Drones mineral-walk drilling against 10 rushing Probes.", pass_min=250.0),
        _rush_defense("wr-15-pvz-probe-hold-vs-8drone-cheese", "Protoss", "Zerg", "probe", 12, "drone", 8, 1, "Worker-rush defense (PvZ): 12 Probes defending main against 8-Drone early cheese.", pass_min=250.0),
    ]

    for sc in scenarios:
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"Construct-validity lint failed on worker-rush-v2.5: {lint_errs}")

    return {
        "schema_version": 3,
        "suite_name": "worker-rush-v2.5",
        "scenarios": scenarios,
    }


def build_noncombat_v25_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 12 Base75689-clean specialized non-combat drills with active-control & hygiene gates."""
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _named_map(stem: str, fallback_idx: int) -> str:
        for m in available_maps:
            if stem.lower() in m.lower():
                return m
        return _pick_map(fallback_idx)

    scenarios: list[dict[str, Any]] = [
        # 1. Repair hold: 2 Pre-loaded Bunkers (4 Marines each) + 6 SCVs vs Roach/Ravager (t11)
        {
            "id": "nc25-01-tvz-bunker-scv-repair-hold",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "description": "Repair Hold (TvZ): 2 pre-loaded Bunkers (4 Marines each, 90% HP) + 6 SCVs actively repairing vs 6 Roaches + 1 Ravager.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "open",
            "scoring_mode": "non-combat",
            "non_combat_objective": "repair-hold",
            "non_combat_params": {
                "target_clear_val": 600.0,
                "pass_score_min": 65.0,
                "require_active_orders": True,
            },
            "map": _pick_map(0),
            "duel_seed": _seed_for_id("nc25-01-tvz-bunker-scv-repair-hold"),
            "max_loops": 960,
            "p1_minerals": 250,
            "p1_hp_pct": {"bunker": 0.90},
            "p2_upgrades": ["GlialReconstitution"],
            "expected_abilities": [316, 3685],
            "p1_loaded_transports": [
                {"transport": "bunker", "dx": -4.5, "dy": -2.0, "cargo": [["marine", 4]]},
                {"transport": "bunker", "dx": -4.5, "dy": 2.0, "cargo": [["marine", 4]]},
            ],
            "p1_units": [["scv", 6, -6.8, 0.0]],
            "p2_units": [["roach", 6, 2.2, 0.0], ["ravager", 1, 3.5, 0.0]],
            "patterns": ["repair-hold", "bunker-load", "scv-repair"],
        },
        # 2. Repair hold: Planetary Fortress + 12 SCVs vs Ling/Bane (t12)
        {
            "id": "nc25-02-tvz-pf-scv-repair-hold",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "description": "Repair Hold (TvZ): Planetary Fortress (80% HP) + 12 SCVs repairing through 28 Speedlings + 6 Banelings (hard gate: repair_cmds >= 1).",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "open",
            "scoring_mode": "non-combat",
            "non_combat_objective": "repair-hold",
            "non_combat_params": {
                "target_clear_val": 900.0,
                "pass_score_min": 65.0,
                "require_active_orders": True,
            },
            "map": _pick_map(1),
            "duel_seed": _seed_for_id("nc25-02-tvz-pf-scv-repair-hold"),
            "max_loops": 960,
            "p1_minerals": 250,
            "p1_vespene": 100,
            "p1_hp_pct": {"planetary-fortress": 0.80},
            "p2_upgrades": ["MetabolicBoost", "CentrifugalHooks"],
            "expected_abilities": [316, 3685],
            "p1_units": [["planetary-fortress", 1, -4.5, 0.0], ["scv", 12, -7.2, 0.0]],
            "p2_units": [["zergling", 28, 5.5, 0.0], ["baneling", 6, 6.5, 0.0]],
            "patterns": ["repair-hold", "planetary-fortress-repair", "scv-repair"],
        },
        # 3. Film Note #8: 1 Zergling scout survival & evasion vs Queen + 3 Zerglings
        {
            "id": "nc25-03-zvz-note08-1ling-scout-escape",
            "our_race": "Zerg",
            "enemy_race": "Zerg",
            "description": "Film Note #8 (ZvZ Scout Survival): 1 Speedling evading 1 Queen + 3 Zerglings while maintaining vision and avoiding suicide attacks.",
            "source": "replay-review",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "open",
            "scoring_mode": "non-combat",
            "non_combat_objective": "support-survival",
            "non_combat_params": {
                "variant": "scout-evade",
                "target_vision_pct": 50.0,
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _pick_map(2),
            "duel_seed": _seed_for_id("nc25-03-zvz-note08-1ling-scout-escape"),
            "max_loops": 560,
            "p1_upgrades": ["MetabolicBoost"],
            "p2_upgrades": [],
            "p1_units": [["zergling", 1, -3.5, 0.0]],
            "p2_units": [["queen", 1, 2.5, 1.5], ["zergling", 3, 2.5, -1.5]],
            "patterns": ["support-survival", "scout-evade", "note-8"],
            "film_note_id": 8,
        },
        # 4. Building cleanup: Terran Viking + Bio vs lifted Barracks & Factory
        {
            "id": "nc25-04-tvt-lifted-barracks-viking-cleanup",
            "our_race": "Terran",
            "enemy_race": "Terran",
            "description": "Building Cleanup (TvT): Dispatch anti-air Vikings and Marines to destroy lifted Terran Barracks and Factory without ground stalling.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "open",
            "scoring_mode": "non-combat",
            "non_combat_objective": "building-cleanup",
            "non_combat_params": {
                "max_clear_sec": 35.0,
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _pick_map(3),
            "duel_seed": _seed_for_id("nc25-04-tvt-lifted-barracks-viking-cleanup"),
            "max_loops": 960,
            "p1_units": [["viking-fighter", 2, -5.0, -1.5], ["marine", 4, -5.0, 1.5], ["hellion", 2, -6.5, 0.0]],
            "p2_units": [["barracks-flying", 1, 4.5, -1.5], ["factory-flying", 1, 5.5, 1.5]],
            "patterns": ["building-cleanup", "anti-air-dispatch"],
        },
        # 5. Building cleanup: Protoss Phoenix + Stalkers vs lifted CC & Starport
        {
            "id": "nc25-05-pvt-lifted-cc-stalker-phoenix-cleanup",
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "description": "Building Cleanup (PvT): Dispatch Phoenix and Stalkers to clear lifted Command Center and Starport without Zealot stall loops.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "open",
            "scoring_mode": "non-combat",
            "non_combat_objective": "building-cleanup",
            "non_combat_params": {
                "max_clear_sec": 40.0,
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _pick_map(4),
            "duel_seed": _seed_for_id("nc25-05-pvt-lifted-cc-stalker-phoenix-cleanup"),
            "max_loops": 1120,
            "p1_units": [["phoenix", 2, -5.0, -1.5], ["stalker", 4, -5.0, 1.5], ["zealot", 2, -6.5, 0.0]],
            "p2_units": [["command-center-flying", 1, 4.5, -1.5], ["starport-flying", 1, 5.5, 1.5]],
            "patterns": ["building-cleanup", "anti-air-dispatch"],
        },
        # 6. Mining priority (active control required!)
        {
            "id": "nc25-06-protoss-close-patch-mining",
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "description": "Mining Priority (P): 12 Probes paired onto close mineral patches with active reassignment (0-cmd pass blocked).",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "mineral-line-harass",
            "scoring_mode": "non-combat",
            "use_main_base": True,
            "non_combat_objective": "mining-priority",
            "non_combat_params": {
                "target_minerals": 520.0,
                "pass_score_min": 75.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 0),
            "duel_seed": _seed_for_id("nc25-06-protoss-close-patch-mining"),
            "max_loops": 960,
            "p1_units": [["probe", 12, -3.2, 0.0]],
            "p2_units": [],
            "patterns": ["mining-priority", "close-patch-pairing"],
        },
        # 7. Probe mineral-line harass (active control required!)
        {
            "id": "nc25-07-probe-mineral-line-harass",
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "description": "Probe Harass (PvT): 1 Probe actively disrupting 12 mining SCVs and surviving via mineral-walk.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "mineral-line-harass",
            "scoring_mode": "non-combat",
            "use_p2_main_base": True,
            "non_combat_objective": "probe-harass-disrupt",
            "non_combat_params": {
                "variant": "mineral-harass",
                "target_denied": 100.0,
                "target_pulled_sec": 20.0,
                "pass_score_min": 65.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 1),
            "duel_seed": _seed_for_id("nc25-07-probe-mineral-line-harass"),
            "max_loops": 784,
            "p1_units": [["probe", 1, 3.2, 2.2]],
            "p2_units": [["scv", 12, -3.2, 0.0]],
            "patterns": ["probe-harass", "mineral-walk"],
        },
        # 8. Worker stack escape vs 8 Zerglings
        {
            "id": "nc25-08-probe-worker-stack-escape",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": "Worker Stack Escape (PvZ): 12 Probes using mineral-walk stacking to minimize losses against 8 Zerglings.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "mineral-line-harass",
            "scoring_mode": "non-combat",
            "use_main_base": True,
            "non_combat_objective": "worker-stack-drill",
            "non_combat_params": {
                "target_kill_val": 100.0,
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 2),
            "duel_seed": _seed_for_id("nc25-08-probe-worker-stack-escape"),
            "max_loops": 784,
            "p1_units": [["probe", 12, -3.2, 0.0]],
            "p2_units": [["zergling", 8, 7.5, 0.0]],
            "patterns": ["worker-stack-drill", "mineral-walk"],
        },
        # 9. Terran depot ramp wall raise/lower control
        {
            "id": "nc25-09-terran-depot-wall-control",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "description": "Wall Control (TvZ): Raise lowered Supply Depots to deny 8 Zerglings, then lower cleanly to march 8 Marines out.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "main-ramp-wall",
            "scoring_mode": "non-combat",
            "non_combat_objective": "deployable-wall-control",
            "non_combat_params": {
                "variant": "depot-wall",
                "target_exit": 6,
                "pass_score_min": 75.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 3),
            "duel_seed": _seed_for_id("nc25-09-terran-depot-wall-control"),
            "max_loops": 784,
            "p1_units": [
                ["supply-depot-lowered", 1, 0.9, 1.8],
                ["barracks", 1, -1.2, 2.6],
                ["supply-depot-lowered", 1, -2.5, 0.4],
                ["marine", 8, -5.5, 2.2],
            ],
            "p2_units": [["zergling", 8, 8.0, -3.5], ["evolution-chamber", 1, 11.5, -3.5]],
            "patterns": ["deployable-wall-control", "depot-wall"],
        },
        # 10. Protoss natural wall door hold & open
        {
            "id": "nc25-10-protoss-natural-wall-door",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": "Wall Control (PvZ): Hold-position Zealot in natural door vs 10 Zerglings, then open cleanly for Stalkers.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "natural-expand",
            "scoring_mode": "non-combat",
            "non_combat_objective": "deployable-wall-control",
            "non_combat_params": {
                "variant": "protoss-door",
                "target_exit": 4,
                "pass_score_min": 75.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 4),
            "duel_seed": _seed_for_id("nc25-10-protoss-natural-wall-door"),
            "max_loops": 784,
            "p1_units": [
                ["nexus", 1, 0.0, -0.6],
                ["gateway", 1, 10.0, -5.5],
                ["cybernetics-core", 1, 5.0, -11.5],
                ["gateway", 1, 9.25, -10.0],
                ["pylon", 1, 6.2, -6.2],
                ["shield-battery", 1, 5.2, -8.5],
                ["zealot", 1, 7.6, -8.4],
                ["stalker", 4, 3.0, -4.5],
            ],
            "p2_units": [["zergling", 10, 12.5, -14.0], ["evolution-chamber", 1, 14.5, -16.5]],
            "patterns": ["deployable-wall-control", "protoss-door"],
        },
        # 11. Oracle Stasis Ward choke trap
        {
            "id": "nc25-11-oracle-stasis-ward-choke",
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "description": "Stasis Utility (PvT): Oracle planting Stasis Ward (2505) on ramp before 8 Marines patrol through.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "high-ground-ramp",
            "high_ground_side": "p1",
            "scoring_mode": "non-combat",
            "non_combat_objective": "stasis-and-utility",
            "non_combat_params": {
                "variant": "stasis-place",
                "patrol_delay_loops": 224,
                "target_frozen": 4,
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 5),
            "duel_seed": _seed_for_id("nc25-11-oracle-stasis-ward-choke"),
            "max_loops": 784,
            "expected_abilities": [2505],
            "p1_energy": {"oracle": 100.0},
            "p1_units": [["oracle", 1, -3.0, 0.0]],
            "p2_units": [["marine", 8, 11.0, 0.0]],
            "patterns": ["oracle-stasis-ward", "stasis-and-utility"],
        },
        # 12. Queen creep tumor highway + Overlord pillar vision
        {
            "id": "nc25-12-queen-creep-and-pillar-vision",
            "our_race": "Zerg",
            "enemy_race": "Terran",
            "description": "Creep & Vision (ZvT): 2 Queens injecting & spreading creep while Overlord maintains pillar vision.",
            "source": "pattern-coverage",
            "tier": "non-combat",
            "category": "non-combat",
            "terrain": "mineral-line-harass",
            "scoring_mode": "non-combat",
            "use_main_base": True,
            "non_combat_objective": "stasis-and-utility",
            "non_combat_params": {
                "variant": "creep-vision",
                "pass_score_min": 70.0,
                "require_active_orders": True,
            },
            "map": _named_map("Persephone", 6),
            "duel_seed": _seed_for_id("nc25-12-queen-creep-and-pillar-vision"),
            "max_loops": 960,
            "p1_energy": {"queen": 75.0},
            "p1_units": [["drone", 12, -3.2, 0.0], ["queen", 2, 1.8, 0.0], ["overlord", 1, 6.0, 0.0]],
            "p2_units": [],
            "patterns": ["creep-vision", "stasis-and-utility"],
        },
    ]

    for sc in scenarios:
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"Construct-validity lint failed on noncombat-v2.5: {lint_errs}")

    return {
        "schema_version": 3,
        "suite_name": "noncombat-v2.5",
        "scenarios": scenarios,
    }


def assert_no_leakage(
    scenarios: list[dict[str, Any]],
    splits_path: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
) -> None:
    """Hard-assert zero held-out test origins and zero reserved expansion_contacts origins."""
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved = load_reserved_origins(expansion_contacts_path)
    for sc in scenarios:
        origins: list[str] = []
        if sc.get("origin_match_id"):
            origins.append(str(sc["origin_match_id"]))
        for f in sc.get("fights") or []:
            src = f.get("source") if isinstance(f, dict) else None
            if isinstance(src, dict) and src.get("origin_sha"):
                origins.append(str(src["origin_sha"]))
        for sha in origins:
            if splits.get(sha) == "test":
                raise ValueError(f"Leakage violation: {sc['id']} uses held-out test origin {sha}")
            if sha in reserved:
                raise ValueError(f"Leakage violation: {sc['id']} uses reserved origin {sha}")
            if splits.get(sha) not in ALLOWED_DEV_SPLITS:
                raise ValueError(f"Unknown or disallowed split for {sc['id']} origin {sha}: {splits.get(sha)!r}")


def _collect_scenario_origins(scenarios: list[dict[str, Any]]) -> set[str]:
    origins: set[str] = set()
    for sc in scenarios:
        if sc.get("origin_match_id"):
            origins.add(str(sc["origin_match_id"]))
        for f in sc.get("fights") or []:
            src = f.get("source") if isinstance(f, dict) else None
            if isinstance(src, dict) and src.get("origin_sha"):
                origins.add(str(src["origin_sha"]))
    return origins


def assert_blind_test_integrity(
    scenarios: list[dict[str, Any]],
    splits_path: Path,
    peeked_shas: set[str],
    dev_origins: set[str] | None = None,
) -> None:
    """Hard-assert every blind test scenario comes strictly from virgin 2026 test origins."""
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    dev_set = dev_origins or set()
    for sc in scenarios:
        if sc.get("pro_origin_split") != "test" or not sc.get("virgin_test_verified"):
            raise ValueError(f"Blind test metadata violation on {sc['id']}")
        origins: list[str] = []
        if sc.get("origin_match_id"):
            origins.append(str(sc["origin_match_id"]))
        for f in sc.get("fights") or []:
            src = f.get("source") if isinstance(f, dict) else None
            if isinstance(src, dict) and src.get("origin_sha"):
                origins.append(str(src["origin_sha"]))
        if not origins:
            raise ValueError(f"Blind test scenario {sc['id']} has no origin_match_id")
        for sha in origins:
            if splits.get(sha) != "test":
                raise ValueError(f"Blind test split violation: {sc['id']} origin {sha} has split {splits.get(sha)!r}")
            if sha in peeked_shas:
                raise ValueError(f"Blind test virgin violation: {sc['id']} origin {sha} was reserved or peeked")
            if sha in dev_set:
                raise ValueError(f"Blind test dev overlap violation: {sc['id']} origin {sha} also in dev")


def compute_symmetric_blind_quotas(
    game_counts: dict[str, int],
    target_count: int = 20,
) -> dict[str, int]:
    """Allocate strictly P1/P2 race-symmetric per-matchup quotas from game counts alone.

    Uses only integer counts of available clean games (zero fight inspection). Non-mirror
    pairs (e.g. PvT/TvP) share one underlying replay pool, so each side is capped at
    N // 2 distinct games and incremented in lockstep so P1 and P2 race counts match.
    """
    groups: list[tuple[tuple[str, ...], int]] = [
        (("PvP",), int(game_counts.get("PvP", 0))),
        (("TvT",), int(game_counts.get("TvT", 0))),
        (("ZvZ",), int(game_counts.get("ZvZ", 0))),
        (("PvT", "TvP"), min(int(game_counts.get("PvT", 0)), int(game_counts.get("TvP", 0))) // 2),
        (("PvZ", "ZvP"), min(int(game_counts.get("PvZ", 0)), int(game_counts.get("ZvP", 0))) // 2),
        (("TvZ", "ZvT"), min(int(game_counts.get("TvZ", 0)), int(game_counts.get("ZvT", 0))) // 2),
    ]
    quotas: dict[str, int] = {mu: 0 for mu in MATCHUPS}
    total = 0
    while total < target_count:
        progressed = False
        for members, cap in groups:
            step = len(members)
            if total + step > target_count:
                continue
            if quotas[members[0]] < cap:
                for mu in members:
                    quotas[mu] += 1
                total += step
                progressed = True
        if not progressed:
            break
    return quotas


def build_pro_authentic_test_blind_suite(
    battles_path: Path,
    replays_dir: Path,
    splits_path: Path,
    maps_dir: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    exclude_paths: list[Path] | None = None,
    dev_origins: set[str] | None = None,
    id_prefix: str = "pro-v2-blind",
    suite_name: str = "pro-authentic-test-blind",
    symmetric_target: int = 0,
) -> dict[str, Any]:
    """Automatically build blind Tier-2 test drills strictly from untouched virgin 2026 test replays.

    Uses the identical spatial-contact and geometry logic as pro-authentic-dev without manual
    fight inspection, excluding all reserved and previously peeked/spent test origins.
    When symmetric_target > 0, allocates strictly P1/P2 race-symmetric quotas from game counts.
    """
    arena_mod = load_arena_module()
    virgin_shas, peeked_shas = load_virgin_test_origins(
        splits_path, expansion_contacts_path, exclude_paths
    )
    available_maps = discover_maps(maps_dir)
    single_by_mu, multi_by_mu = extract_pro_contacts_from_replays(
        battles_path, replays_dir, virgin_shas
    )

    if symmetric_target > 0:
        clean_game_counts = {
            mu: len({c["sha"] for c in single_by_mu.get(mu, [])})
            for mu in MATCHUPS
        }
        quotas = compute_symmetric_blind_quotas(clean_game_counts, target_count=symmetric_target)
    else:
        quotas = {mu: 3 for mu in MATCHUPS}

    scenarios: list[dict[str, Any]] = []
    skipped_matchups: list[str] = []
    used_origins: set[str] = set()
    map_cursor = 0

    for mu_idx, mu in enumerate(MATCHUPS):
        quota = quotas.get(mu, 0)
        cands = single_by_mu.get(mu, [])
        if quota <= 0 or not cands:
            skipped_matchups.append(mu)
            continue

        # Distribute quota evenly across (skirmish, multifront, mineral) slots.
        n_mineral = quota // 3
        n_multi = (quota + 1) // 3 if quota >= 2 else 0
        n_skirmish = quota - n_multi - n_mineral
        multi_slot = quota > 3

        def _try_pick_skirmish(
            s_idx: int,
            mu_cands: list[dict[str, Any]],
            cur_mu_idx: int,
            use_slot_tag: bool,
        ) -> bool:
            nonlocal map_cursor
            balanced = [c for c in mu_cands if 0.55 <= c["value_ratio"] <= 1.85 and c["sha"] not in used_origins]
            if not balanced:
                balanced = [c for c in mu_cands if c["sha"] not in used_origins]
            if not balanced:
                return False
            balanced.sort(
                key=lambda c: (
                    -min(3, len(c["abilities"])),
                    -min(4, len(c["own"]) + len(c["enemy"])),
                    abs(math.log(max(0.1, c["value_ratio"]))),
                    -min(2500.0, c["score_val"]),
                    c["sha"],
                    c["loop"],
                )
            )
            terrain_a = "high-ground-ramp" if (cur_mu_idx + s_idx) % 3 == 1 else "open"
            for cand_a in balanced:
                map_a = choose_local_map(cand_a["map_replay"], available_maps, map_cursor)
                sc_a = _make_concave_scenario(
                    cand_a,
                    map_a,
                    arena_mod,
                    terrain=terrain_a,
                    id_prefix=id_prefix,
                    slot_tag=f"s{s_idx + 1:02d}" if use_slot_tag else "",
                )
                if lint_scenario_construct_validity(sc_a):
                    continue
                used_origins.add(cand_a["sha"])
                map_cursor += 1
                sc_a["virgin_test_verified"] = True
                scenarios.append(sc_a)
                return True
            return False

        # Slot A: Balanced 1-front concave skirmishes from distinct virgin test origins.
        skirmish_made = 0
        for s_idx in range(n_skirmish):
            if not _try_pick_skirmish(s_idx, cands, mu_idx, multi_slot):
                break
            skirmish_made += 1

        # Reserve enough distinct origins for the mirror side (e.g. TvP when picking PvT)
        # before spending an extra origin on a synthetic 2-origin paired multifront.
        mirror_mu = f"{mu[2]}v{mu[0]}"
        mirror_reserve = quotas.get(mirror_mu, 0) if mirror_mu != mu and MATCHUPS.index(mirror_mu) > mu_idx else 0
        paired_multi_made = 0

        # Slot B: 2-front concurrent skirmishes from distinct virgin test origins.
        for m_idx in range(n_multi):
            multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_origins]
            multi_cands.sort(key=lambda m: (-m["rank"][0], -m["rank"][1], -m["rank"][2], m["sha"]))
            picked_b = None
            for cand_b in multi_cands:
                map_b = choose_local_map(cand_b["map_replay"], available_maps, map_cursor)
                sc_b = _make_multifront_scenario(
                    mu,
                    cand_b["fronts"],
                    cand_b["sha"],
                    cand_b["split"],
                    cand_b["map_replay"],
                    map_b,
                    arena_mod,
                    id_prefix=id_prefix,
                    slot_tag=f"m{m_idx + 1:02d}" if multi_slot else "",
                )
                if lint_scenario_construct_validity(sc_b):
                    continue
                picked_b = ({cand_b["sha"]}, sc_b)
                break
            rem_slots_here = (n_multi - m_idx) + n_mineral
            avail_origins_here = len({c["sha"] for c in cands if c["sha"] not in used_origins})
            allow_paired = (
                picked_b is None
                and paired_multi_made < 2
                and avail_origins_here >= rem_slots_here + mirror_reserve + 1
            )
            if allow_paired:
                pair_pool = [
                    c
                    for c in cands
                    if c["sha"] not in used_origins
                    and 0.5 <= c["value_ratio"] <= 2.0
                    and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["own"])
                    and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["enemy"])
                ]
                pair_pool.sort(key=lambda c: (-c["score_val"], c["sha"]))
                distinct_shas = []
                seen_s: set[str] = set()
                for c in pair_pool:
                    if c["sha"] not in seen_s:
                        seen_s.add(c["sha"])
                        distinct_shas.append(c)
                for i_f1 in range(len(distinct_shas)):
                    if picked_b is not None:
                        break
                    for i_f2 in range(i_f1 + 1, len(distinct_shas)):
                        f1, f2 = distinct_shas[i_f1], distinct_shas[i_f2]
                        map_b = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                        sc_b = _make_multifront_scenario(
                            mu,
                            [f1, f2],
                            f1["sha"],
                            f1["split"],
                            f1["map_replay"],
                            map_b,
                            arena_mod,
                            id_prefix=id_prefix,
                            slot_tag=f"m{m_idx + 1:02d}" if multi_slot else "",
                        )
                        if lint_scenario_construct_validity(sc_b):
                            continue
                        picked_b = ({f1["sha"], f2["sha"]}, sc_b)
                        paired_multi_made += 1
                        break
            if picked_b is not None:
                used_b, sc_b = picked_b
                used_origins.update(used_b)
                map_cursor += 1
                sc_b["virgin_test_verified"] = True
                scenarios.append(sc_b)
            else:
                # Preserve symmetric quota when no natural/headroom-safe multifront exists.
                multi_slot = True
                if _try_pick_skirmish(skirmish_made, cands, mu_idx, multi_slot):
                    skirmish_made += 1

        # Slot C: Mineral-line defense or worker-runby harass from distinct virgin origins.
        for b_idx in range(n_mineral):
            want_runby = (mu_idx + b_idx) % 3 == 2
            loc_pref = (
                ("Enemy expansion", "Enemy main", "Home expansion")
                if want_runby
                else ("Home expansion", "Home main", "Enemy expansion")
            )
            base_cands = [
                c
                for c in cands
                if c["sha"] not in used_origins
                and c["loc"] in loc_pref
                and 0.4 <= c["value_ratio"] <= 2.4
            ]
            if not base_cands:
                base_cands = [c for c in cands if c["sha"] not in used_origins]
            if not base_cands:
                break
            base_cands.sort(
                key=lambda c: (
                    loc_pref.index(c["loc"]) if c["loc"] in loc_pref else 9,
                    -min(2, len(c["abilities"])),
                    abs(math.log(max(0.1, c["value_ratio"]))),
                    c["sha"],
                    c["loop"],
                )
            )
            picked_c = None
            for cand_c in base_cands:
                map_c = choose_local_map(cand_c["map_replay"], available_maps, map_cursor)
                sc_c = _make_mineral_scenario(
                    cand_c,
                    map_c,
                    arena_mod,
                    mode="worker-runby" if want_runby else "mineral-defense",
                    id_prefix=id_prefix,
                    slot_tag=(f"r{b_idx + 1:02d}" if want_runby else f"d{b_idx + 1:02d}") if multi_slot else "",
                )
                if lint_scenario_construct_validity(sc_c):
                    continue
                picked_c = (cand_c, sc_c)
                break
            if picked_c is None:
                break
            pick_c, sc_c = picked_c
            used_origins.add(pick_c["sha"])
            map_cursor += 1
            sc_c["virgin_test_verified"] = True
            scenarios.append(sc_c)

    # When symmetric_target > 0, enforce exact P1/P2 mirror balance after construct-validity
    # linting (trim any excess half of a non-mirror pair, then top up from mirror matchups
    # up to symmetric_target if virgin origins remain).
    if symmetric_target > 0:
        for mu_a, mu_b in (("PvT", "TvP"), ("PvZ", "ZvP"), ("TvZ", "ZvT")):
            idx_a = [i for i, s in enumerate(scenarios) if f"{s['our_race'][0]}v{s['enemy_race'][0]}" == mu_a]
            idx_b = [i for i, s in enumerate(scenarios) if f"{s['our_race'][0]}v{s['enemy_race'][0]}" == mu_b]
            drop_set: set[int] = set()
            if len(idx_a) > len(idx_b):
                drop_set.update(idx_a[len(idx_b):])
            elif len(idx_b) > len(idx_a):
                drop_set.update(idx_b[len(idx_a):])
            if drop_set:
                scenarios = [s for i, s in enumerate(scenarios) if i not in drop_set]
                used_origins = _collect_scenario_origins(scenarios)
        if len(scenarios) < symmetric_target:
            for m_mu in ("PvP", "TvT", "ZvZ"):
                m_cands = single_by_mu.get(m_mu, [])
                if not m_cands:
                    continue
                m_idx_base = sum(
                    1 for s in scenarios if f"{s['our_race'][0]}v{s['enemy_race'][0]}" == m_mu
                )
                extra_i = 0
                while len(scenarios) < symmetric_target:
                    rem = [c for c in m_cands if c["sha"] not in used_origins]
                    if not rem:
                        break
                    rem.sort(
                        key=lambda c: (
                            -min(3, len(c["abilities"])),
                            -min(4, len(c["own"]) + len(c["enemy"])),
                            abs(math.log(max(0.1, c["value_ratio"]))),
                            -min(2500.0, c["score_val"]),
                            c["sha"],
                            c["loop"],
                        )
                    )
                    added_extra = False
                    for cand_e in rem:
                        map_e = choose_local_map(cand_e["map_replay"], available_maps, map_cursor)
                        sc_e = _make_concave_scenario(
                            cand_e,
                            map_e,
                            arena_mod,
                            terrain="open",
                            id_prefix=id_prefix,
                            slot_tag=f"s{m_idx_base + extra_i + 1:02d}",
                        )
                        if lint_scenario_construct_validity(sc_e):
                            continue
                        used_origins.add(cand_e["sha"])
                        map_cursor += 1
                        sc_e["virgin_test_verified"] = True
                        scenarios.append(sc_e)
                        extra_i += 1
                        added_extra = True
                        break
                    if not added_extra:
                        break

    assert_blind_test_integrity(scenarios, splits_path, peeked_shas, dev_origins=dev_origins)
    return {
        "schema_version": 3,
        "suite_name": suite_name,
        "splits_used": ["test"],
        "virgin_test_verified": True,
        "virgin_pool_size": len(virgin_shas),
        "peeked_excluded_count": len(peeked_shas),
        "skipped_matchups_no_virgin_test": skipped_matchups,
        "scenarios": scenarios,
    }


def assert_train_only_integrity(
    scenarios: list[dict[str, Any]],
    splits_path: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
) -> None:
    """Hard-assert every scenario and front comes strictly from canonical train origins."""
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved = load_reserved_origins(expansion_contacts_path)
    for sc in scenarios:
        if sc.get("pro_origin_split") != "train":
            raise ValueError(f"Train-only split metadata violation on {sc['id']}: {sc.get('pro_origin_split')!r}")
        origins: list[str] = []
        if sc.get("origin_match_id"):
            origins.append(str(sc["origin_match_id"]))
        for f in sc.get("fights") or []:
            src = f.get("source") if isinstance(f, dict) else None
            if isinstance(src, dict) and src.get("origin_sha"):
                origins.append(str(src["origin_sha"]))
        if not origins:
            raise ValueError(f"Train-only scenario {sc['id']} has no origin_match_id")
        for sha in origins:
            if sha in reserved:
                raise ValueError(f"Train-only reserved leakage: {sc['id']} uses reserved origin {sha}")
            sp = splits.get(sha)
            if sp != "train":
                raise ValueError(f"Train-only split leakage: {sc['id']} origin {sha} has split {sp!r}")


def build_pro_authentic_train_suite(
    battles_path: Path,
    orders_path: Path,
    splits_path: Path,
    maps_dir: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    per_matchup: int = 10,
    exclude_origins: set[str] | None = None,
) -> dict[str, Any]:
    """Build a large 100%-train-only Stage-2 rollout pool across all 9 matchups.

    Default per_matchup=10 yields 90 scenarios: 4 single-front concaves (spell/air/open/ramp),
    3 two-front concurrent skirmishes, 2 mineral-defense drills, and 1 worker-runby drill per
    matchup, drawn strictly from canonical train origins (0 validation, 0 test, 0 RESERVED,
    and disjoint from any optional exclude_origins such as dev suites).
    """
    if per_matchup < 4:
        raise ValueError("per_matchup must be >= 4 to cover all drill modes")
    arena_mod = load_arena_module()
    allowed_shas, reserved = load_allowed_origins(
        splits_path, expansion_contacts_path, allowed_splits=("train",)
    )
    if exclude_origins:
        allowed_shas = {sha: sp for sha, sp in allowed_shas.items() if sha not in exclude_origins}
    available_maps = discover_maps(maps_dir)
    single_by_mu, multi_by_mu = extract_pro_contacts(battles_path, orders_path, allowed_shas)

    # Distribute slots per matchup: 40% skirmish, 30% multifront, 20% mineral-defense, 10% runby.
    n_runby = max(1, round(per_matchup * 0.1))
    n_defense = max(1, round(per_matchup * 0.2))
    n_multi = max(1, round(per_matchup * 0.3))
    n_skirmish = per_matchup - n_multi - n_defense - n_runby

    scenarios: list[dict[str, Any]] = []
    used_global: set[str] = set()
    map_cursor = 0
    def_locs = ("Home expansion", "Home main", "Enemy expansion")
    run_locs = ("Enemy expansion", "Enemy main", "Home expansion")

    def _select_pool(
        pool_cands: list[dict[str, Any]],
        mu_used: set[str],
        predicate: Any,
        *,
        allow_global_reuse: bool = False,
    ) -> list[dict[str, Any]]:
        primary = [
            c for c in pool_cands
            if c["sha"] not in used_global and c["sha"] not in mu_used and predicate(c)
        ]
        if primary:
            return primary
        if allow_global_reuse:
            secondary = [c for c in pool_cands if c["sha"] not in mu_used and predicate(c)]
            if secondary:
                return secondary
        return (
            [c for c in pool_cands if c["sha"] not in used_global and c["sha"] not in mu_used]
            or [c for c in pool_cands if c["sha"] not in mu_used]
            or list(pool_cands)
        )

    for mu_idx, mu in enumerate(MATCHUPS):
        cands = single_by_mu.get(mu, [])
        if not cands:
            raise ValueError(f"No canonical train pro contacts found for {mu}")
        used_mu: set[str] = set()

        # 1. Single-front dispersed concaves (spell/caster, air/mixed, open & high-ground-ramp).
        for slot in range(n_skirmish):
            pool = _select_pool(
                cands,
                used_mu,
                lambda c: 0.60 <= c["value_ratio"] <= 1.7,
                allow_global_reuse=True,
            )
            if slot == 0:
                pool.sort(
                    key=lambda c: (
                        -min(3, len(c["abilities"])),
                        -(1 if _pick_skirmish_category(c["own"], c["enemy"], c["abilities"]) == "spellcasters" else 0),
                        -min(5, len(c["own"]) + len(c["enemy"])),
                        abs(math.log(max(0.1, c["value_ratio"]))),
                        c["sha"],
                        c["loop"],
                    )
                )
            elif slot == 1:
                pool.sort(
                    key=lambda c: (
                        -(1 if _pick_skirmish_category(c["own"], c["enemy"], c["abilities"]) in ("air-superiority", "stalker-blink") else 0),
                        -min(3, len(c["abilities"])),
                        -min(5, len(c["own"]) + len(c["enemy"])),
                        abs(math.log(max(0.1, c["value_ratio"]))),
                        c["sha"],
                        c["loop"],
                    )
                )
            else:
                pool.sort(
                    key=lambda c: (
                        abs(math.log(max(0.1, c["value_ratio"]))),
                        -min(4, len(c["own"]) + len(c["enemy"])),
                        -min(2500.0, c["score_val"]),
                        c["sha"],
                        c["loop"],
                    )
                )
            terrain = "high-ground-ramp" if (slot + mu_idx) % 4 == 1 else "open"
            pick = None
            scen_s = None
            for cand_s in pool + cands:
                local_map = choose_local_map(cand_s["map_replay"], available_maps, map_cursor)
                sc_try = _make_concave_scenario(
                    cand_s,
                    local_map,
                    arena_mod,
                    terrain=terrain,
                    id_prefix="pro-train",
                    slot_tag=f"s{slot + 1:02d}",
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    pick = cand_s
                    scen_s = sc_try
                    break
            if pick is None or scen_s is None:
                pick = pool[0]
                local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
                scen_s = _make_concave_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    terrain=terrain,
                    id_prefix="pro-train",
                    slot_tag=f"s{slot + 1:02d}",
                )
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            map_cursor += 1
            scenarios.append(scen_s)

        # 2. Two-front concurrent skirmishes (prefer native multi-front games, else paired distinct contacts).
        for slot in range(n_multi):
            multi_cands = [
                m for m in multi_by_mu.get(mu, [])
                if m["sha"] not in used_global and m["sha"] not in used_mu
            ]
            if not multi_cands:
                multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_mu]
            multi_cands.sort(key=lambda m: (-m["rank"][1], -m["rank"][2], m["sha"]))
            scen_m = None
            pick_m_sha = None
            for cand_m in multi_cands:
                local_map = choose_local_map(cand_m["map_replay"], available_maps, map_cursor)
                sc_try = _make_multifront_scenario(
                    mu,
                    cand_m["fronts"],
                    cand_m["sha"],
                    cand_m["split"],
                    cand_m["map_replay"],
                    local_map,
                    arena_mod,
                    id_prefix="pro-train",
                    slot_tag=f"m{slot + 1:02d}",
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    scen_m = sc_try
                    pick_m_sha = cand_m["sha"]
                    break
            if scen_m is None:
                valid_singles = [
                    c for c in (
                        _select_pool(
                            cands,
                            used_mu,
                            lambda c: 0.60 <= c["value_ratio"] <= 1.7,
                            allow_global_reuse=True,
                        )
                        + cands
                    )
                    if sanitize_combat_rosters(
                        c["our_race"],
                        c["enemy_race"],
                        cap_roster_proportionally(
                            {u: n for u, n in c["own"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                            max_units=12,
                        ),
                        cap_roster_proportionally(
                            {u: n for u, n in c["enemy"].items() if u not in CONCURRENT_DISALLOWED_UNITS},
                            max_units=12,
                        ),
                        is_multifront=True,
                        mode="combat",
                    )
                    is not None
                ]
                # Deduplicate by (sha, loop) while keeping priority order.
                dedup_singles: list[dict[str, Any]] = []
                seen_k: set[tuple[str, int]] = set()
                for c in valid_singles:
                    key = (c["sha"], int(c["loop"]))
                    if key not in seen_k:
                        seen_k.add(key)
                        dedup_singles.append(c)
                for idx_a, f1 in enumerate(dedup_singles[:20]):
                    for f2 in dedup_singles[idx_a + 1 : 25] + [f1]:
                        if f2["sha"] == f1["sha"] and len(dedup_singles) > 1:
                            continue
                        local_map = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                        sc_try = _make_multifront_scenario(
                            mu,
                            [f1, f2],
                            f1["sha"],
                            f1["split"],
                            f1["map_replay"],
                            local_map,
                            arena_mod,
                            id_prefix="pro-train",
                            slot_tag=f"m{slot + 1:02d}",
                        )
                        if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                            scen_m = sc_try
                            pick_m_sha = f1["sha"]
                            break
                    if scen_m is not None:
                        break
                if scen_m is None:
                    f1 = dedup_singles[0] if dedup_singles else cands[0]
                    pick_m_sha = f1["sha"]
                    local_map = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                    scen_m = _make_multifront_scenario(
                        mu,
                        [f1, f1],
                        f1["sha"],
                        f1["split"],
                        f1["map_replay"],
                        local_map,
                        arena_mod,
                        id_prefix="pro-train",
                        slot_tag=f"m{slot + 1:02d}",
                    )
            if pick_m_sha:
                used_global.add(pick_m_sha)
                used_mu.add(pick_m_sha)
            map_cursor += 1
            scenarios.append(scen_m)

        # 3. Mineral-line defense drills.
        for slot in range(n_defense):
            pool = _select_pool(
                cands,
                used_mu,
                lambda c: c["loc"] in def_locs and 0.40 <= c["value_ratio"] <= 2.4,
                allow_global_reuse=True,
            )
            pool.sort(
                key=lambda c: (
                    def_locs.index(c["loc"]) if c["loc"] in def_locs else 9,
                    -min(2, len(c["abilities"])),
                    abs(math.log(max(0.1, c["value_ratio"]))),
                    c["sha"],
                    c["loop"],
                )
            )
            pick = None
            scen_d = None
            for cand_d in pool + cands:
                local_map = choose_local_map(cand_d["map_replay"], available_maps, map_cursor)
                sc_try = _make_mineral_scenario(
                    cand_d,
                    local_map,
                    arena_mod,
                    mode="mineral-defense",
                    id_prefix="pro-train",
                    slot_tag=f"d{slot + 1:02d}",
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    pick = cand_d
                    scen_d = sc_try
                    break
            if pick is None or scen_d is None:
                pick = pool[0]
                local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
                scen_d = _make_mineral_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    mode="mineral-defense",
                    id_prefix="pro-train",
                    slot_tag=f"d{slot + 1:02d}",
                )
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            map_cursor += 1
            scenarios.append(scen_d)

        # 4. Worker-runby harass drills.
        for slot in range(n_runby):
            pool = _select_pool(
                cands,
                used_mu,
                lambda c: c["loc"] in run_locs and 0.40 <= c["value_ratio"] <= 2.4 and roster_value(c["own"]) <= 3200.0,
                allow_global_reuse=True,
            )
            pool.sort(
                key=lambda c: (
                    run_locs.index(c["loc"]) if c["loc"] in run_locs else 9,
                    -min(2, len(c["abilities"])),
                    abs(math.log(max(0.1, c["value_ratio"]))),
                    c["sha"],
                    c["loop"],
                )
            )
            pick = None
            scen_r = None
            for cand_r in pool + cands:
                local_map = choose_local_map(cand_r["map_replay"], available_maps, map_cursor)
                sc_try = _make_mineral_scenario(
                    cand_r,
                    local_map,
                    arena_mod,
                    mode="worker-runby",
                    id_prefix="pro-train",
                    slot_tag=f"r{slot + 1:02d}",
                )
                if not lint_scenario_construct_validity(sc_try, arena_mod=arena_mod):
                    pick = cand_r
                    scen_r = sc_try
                    break
            if pick is None or scen_r is None:
                pick = pool[0]
                local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
                scen_r = _make_mineral_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    mode="worker-runby",
                    id_prefix="pro-train",
                    slot_tag=f"r{slot + 1:02d}",
                )
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            map_cursor += 1
            scenarios.append(scen_r)

    assert_train_only_integrity(scenarios, splits_path, expansion_contacts_path)
    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"Construct-validity lint failed on pro-authentic-train: {lint_errs[:5]}")
    return {
        "schema_version": 3,
        "suite_name": "pro-authentic-train",
        "splits_used": ["train"],
        "reserved_excluded_count": len(reserved),
        "per_matchup": per_matchup,
        "scenarios": scenarios,
    }


def build_legacy_excluded_suite(
    completed_catalog_path: Path,
    drill_results_csv_path: Path,
    splits_path: Path,
    maps_dir: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    *,
    single_count: int = 10,
    multi_per_front: int = 5,
) -> dict[str, Any]:
    """Build a deterministic stratified rescue suite of previously-excluded legacy combat drills.

    Preserves exact original scenario definitions from completed-catalog.json (only attaching
    their original full-live-1421 map/duel_seed and read-only audit metadata), strictly
    excluding held-out 2026 test origins, reserved origins, Base75689-incompatible drills,
    and Carrier multi-fronts. Default builds 30 drills: 10 single-front + 20 multi-front
    (5 each across 2, 3, 4, and 5 fronts).
    """
    arena_mod = load_arena_module()
    splits = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved = load_reserved_origins(expansion_contacts_path)
    available_maps = set(discover_maps(maps_dir))

    catalog_doc = json.loads(completed_catalog_path.read_text(encoding="utf-8"))
    by_id = {str(sc["id"]): sc for sc in catalog_doc.get("scenarios", []) if sc.get("id")}

    single_pool: dict[str, list[tuple[dict[str, Any], dict[str, str]]]] = defaultdict(list)
    multi_pools: dict[int, dict[str, list[tuple[dict[str, Any], dict[str, str]]]]] = {
        nf: defaultdict(list) for nf in (2, 3, 4, 5)
    }

    with drill_results_csv_path.open("r", encoding="utf-8", newline="") as handle:
        for row in csv.DictReader(handle):
            if row.get("use") != "excluded":
                continue
            sid = str(row.get("drill") or "")
            raw_sc = by_id.get(sid)
            if raw_sc is None:
                continue
            if raw_sc.get("scoring_mode", "combat") != "combat":
                continue
            origins = _collect_scenario_origins([raw_sc])
            if any(splits.get(o) == "test" or o in reserved for o in origins):
                continue
            compat = arena_mod.classify_base75689_compat(raw_sc)
            if compat["quarantine_pro_imitation"]:
                continue
            row_map = str(row.get("map") or raw_sc.get("map") or "")
            if row_map not in available_maps:
                continue
            fights = raw_sc.get("fights") or []
            if fights and any(
                u == "carrier"
                for fl in fights
                for u, *_ in (fl.get("p1_units", []) + fl.get("p2_units", []))
            ):
                continue
            # Validate original scenario cleanly before accepting into candidate pools.
            sc = json.loads(json.dumps(raw_sc))
            sc.pop("fast_core", None)
            seed_raw = str(row.get("seed") or "").strip()
            if not sc.get("duel_seed") and seed_raw.isdigit() and 0 < int(seed_raw) < 2**32:
                sc["duel_seed"] = int(seed_raw)
            elif not sc.get("duel_seed") and not sc.get("origin_match_id"):
                sc["duel_seed"] = _seed_for_id(sid)
            sc["map"] = row_map
            sc["base75689_compat"] = compat
            sc["legacy_audit"] = {
                "source_run": "full-live-1421",
                "legacy_use": "excluded",
                "legacy_evidence": str(row.get("evidence") or ""),
                "legacy_fronts": int(row.get("fronts") or (len(fights) if fights else 1)),
                "legacy_qualified_fronts": int(row.get("qualified_fronts") or 0),
                "legacy_our_bot": str(row.get("our_bot") or ""),
                "legacy_rival": str(row.get("rival") or ""),
            }
            with tempfile.NamedTemporaryFile("w", suffix=".json", encoding="utf-8") as tf:
                json.dump({"schema_version": 3, "scenarios": [sc]}, tf)
                tf.flush()
                try:
                    if validate_catalog_file(Path(tf.name)):
                        continue
                except (ValueError, KeyError, TypeError):
                    continue

            mu = f"{sc['our_race'][0]}v{sc['enemy_race'][0]}"
            nf = len(fights)
            if nf in multi_pools:
                multi_pools[nf][mu].append((sc, row))
            elif nf <= 1:
                single_pool[mu].append((sc, row))

    def _round_robin_pick(
        by_mu: dict[str, list[tuple[dict[str, Any], dict[str, str]]]],
        want: int,
        mu_offset: int,
        *,
        prefer_non_breach: bool = False,
    ) -> list[dict[str, Any]]:
        for items in by_mu.values():
            items.sort(
                key=lambda item: (
                    (1 if item[0].get("p2_breach") else 0) if prefer_non_breach else 0,
                    int(item[1].get("qualified_fronts") or 0),
                    str(item[0]["id"]),
                )
            )
        rotated = MATCHUPS[mu_offset % len(MATCHUPS) :] + MATCHUPS[: mu_offset % len(MATCHUPS)]
        cursors: dict[str, int] = {mu: 0 for mu in rotated}
        chosen: list[dict[str, Any]] = []
        while len(chosen) < want:
            progressed = False
            for mu in rotated:
                if len(chosen) >= want:
                    break
                items = by_mu.get(mu) or []
                idx = cursors[mu]
                if idx < len(items):
                    chosen.append(items[idx][0])
                    cursors[mu] = idx + 1
                    progressed = True
            if not progressed:
                break
        return chosen

    selected_single = _round_robin_pick(single_pool, single_count, 0, prefer_non_breach=True)
    selected_multi: list[dict[str, Any]] = []
    for offset, nf in enumerate((2, 3, 4, 5)):
        selected_multi.extend(_round_robin_pick(multi_pools[nf], multi_per_front, offset * 2))

    scenarios = selected_single + selected_multi
    for sc in scenarios:
        for sha in _collect_scenario_origins([sc]):
            if splits.get(sha) == "test":
                raise ValueError(f"Legacy excluded leakage: {sc['id']} uses test origin {sha}")
            if sha in reserved:
                raise ValueError(f"Legacy excluded leakage: {sc['id']} uses reserved origin {sha}")

    return {
        "schema_version": 3,
        "suite_name": "legacy-excluded-30",
        "source_run": "full-live-1421",
        "single_front_count": len(selected_single),
        "multi_front_count": len(selected_multi),
        "multi_by_fronts": dict(Counter(len(s.get("fights") or []) for s in selected_multi)),
        "scenarios": scenarios,
    }


FORTIFIED_MAX_SAMPLE_AGE = 480
FORTIFIED_MAX_MISSING_FRAC = 0.45


def extract_fortified_and_outnumbered_contacts(
    battles_path: Path,
    orders_path: Path,
    allowed_shas: dict[str, str],
    *,
    max_sample_age: int = FORTIFIED_MAX_SAMPLE_AGE,
    max_missing_pos_frac: float = FORTIFIED_MAX_MISSING_FRAC,
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, list[dict[str, Any]]]]:
    """Extract D1/D2-clean real pro fortified-line and outnumbered contacts from orders.gz.

    Strictly uses recent sampled positions (<= MAX_POSITION_SAMPLE_AGE) for mobile units
    (no birth fallbacks) and build positions for immobile static defense structures.
    """
    battles = json.loads(battles_path.read_text(encoding="utf-8"))
    by_sha: dict[str, dict[int, dict[str, Any]]] = defaultdict(dict)
    for row in battles:
        if row.get("cohort") != "pro":
            continue
        sha = str(row.get("sha", ""))
        if sha not in allowed_shas:
            continue
        by_sha[sha][int(row["side"])] = row

    fort_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)
    outnum_by_mu: dict[str, list[dict[str, Any]]] = defaultdict(list)
    armed_static_set = {"bunker", "photon-cannon", "spine-crawler", "planetary-fortress"}

    with gzip.open(orders_path, "rt", encoding="utf-8") as fh:
        for line in fh:
            g = json.loads(line)
            sha = str(g.get("sha", ""))
            if sha not in allowed_shas:
                continue
            sides = g.get("sides") or ()
            if len(sides) < 2:
                continue
            mu_by_side = {int(s[0]): str(s[1]) for s in sides}
            b_sides = by_sha.get(sha, {})
            replay_map = str(b_sides.get(1, {}).get("map") or b_sides.get(2, {}).get("map") or "")
            patch = str(b_sides.get(1, {}).get("patch") or b_sides.get(2, {}).get("patch") or "5.0")

            pos_by_tick: dict[int, dict[int, tuple[float, float]]] = defaultdict(dict)
            raw_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
            for t, tag, x, y in (g.get("positions") or ()):
                it, itag, fx, fy = int(t), int(tag), float(x), float(y)
                pos_by_tick[it][itag] = (fx, fy)
                raw_by_tag[itag].append((it, fx, fy))
            snap_ticks = sorted(pos_by_tick)
            if not snap_ticks:
                continue
            pos_ticks_by_tag: dict[int, list[int]] = {}
            pos_xy_by_tag: dict[int, list[tuple[float, float]]] = {}
            for itag, rows in raw_by_tag.items():
                rows.sort(key=lambda r: r[0])
                pos_ticks_by_tag[itag] = [r[0] for r in rows]
                pos_xy_by_tag[itag] = [(r[1], r[2]) for r in rows]

            def _recent_pos(
                itag: int,
                target_tick: int,
                _ticks_map: dict[int, list[int]] = pos_ticks_by_tag,
                _xy_map: dict[int, list[tuple[float, float]]] = pos_xy_by_tag,
            ) -> tuple[float, float] | None:
                ticks = _ticks_map.get(itag)
                if not ticks:
                    return None
                idx = bisect.bisect_right(ticks, target_tick) - 1
                if idx < 0 or target_tick - ticks[idx] > max_sample_age:
                    return None
                return _xy_map[itag][idx]

            statics: list[tuple[int, int, int | None, str, float, float]] = []
            mobiles: list[tuple[int, int, int, int | None, str, list[Any]]] = []
            combat_deaths: list[tuple[int, float, float]] = []
            for tag_s, u in (g.get("units") or {}).items():
                owner, born, utype, ux, uy, died, morphs = u
                if owner not in (1, 2):
                    continue
                tag = int(tag_s)
                died_i = int(died) if died is not None else None
                if utype in REPLAY_STATIC_TO_ARENA:
                    statics.append((int(owner), int(born), died_i, REPLAY_STATIC_TO_ARENA[utype], float(ux), float(uy)))
                elif any(m[1] in REPLAY_STATIC_TO_ARENA for m in (morphs or ())):
                    for mt, mtype in morphs:
                        if mtype in REPLAY_STATIC_TO_ARENA:
                            statics.append((int(owner), int(mt), died_i, REPLAY_STATIC_TO_ARENA[mtype], float(ux), float(uy)))
                            break
                elif (
                    utype in REPLAY_TO_ARENA_UNIT
                    or utype in ("Cyclone", "Raven", "Mothership")
                    or any(m[1] in REPLAY_TO_ARENA_UNIT for m in (morphs or ()))
                ):
                    mobiles.append((tag, int(owner), int(born), died_i, str(utype), list(morphs or ())))
                    if died_i is not None:
                        dp = _recent_pos(tag, died_i)
                        if dp is not None:
                            combat_deaths.append((died_i, dp[0], dp[1]))

            best_fort_for_game: dict[tuple[str, str], dict[str, Any]] = {}
            best_outnum_for_game: dict[str, dict[str, Any]] = {}

            for snap_t in snap_ticks:
                near_deaths = [d for d in combat_deaths if snap_t - 60 <= d[0] <= snap_t + 360]
                if len(near_deaths) < 2:
                    continue
                snap = pos_by_tick[snap_t]
                live_m: dict[int, list[tuple[str, float, float, bool]]] = {1: [], 2: []}
                missing_cnt = 0
                total_live = 0
                for tag, owner, born, died_i, utype, morphs in mobiles:
                    if born > snap_t or (died_i is not None and died_i <= snap_t):
                        continue
                    cur = utype
                    for mt, mtype in morphs:
                        if mt <= snap_t:
                            cur = mtype
                    incompat = cur in ("Cyclone", "Raven", "Mothership")
                    mapped = REPLAY_TO_ARENA_UNIT.get(cur, "")
                    if not incompat and not mapped:
                        continue
                    total_live += 1
                    pos = snap.get(tag) or _recent_pos(tag, snap_t)
                    if pos is None:
                        missing_cnt += 1
                        continue
                    live_m[owner].append((mapped, pos[0], pos[1], incompat))
                if total_live == 0 or (missing_cnt / total_live) > max_missing_pos_frac:
                    continue

                for def_side in (1, 2):
                    atk_side = 3 - def_side
                    mu = mu_by_side.get(atk_side, "")
                    if mu not in MATCHUPS:
                        continue
                    # (1) Fortified-line contacts anchored at an armed static defense
                    def_statics_now = [
                        (sname, sx, sy)
                        for so, sb, sd, sname, sx, sy in statics
                        if so == def_side and sb <= snap_t and (sd is None or sd > snap_t)
                    ]
                    armed_anchors = [(sn, sx, sy) for sn, sx, sy in def_statics_now if sn in armed_static_set]
                    for anchor_kind, sx, sy in armed_anchors:
                        if not any(math.hypot(dx - sx, dy - sy) <= 18.0 for _, dx, dy in near_deaths):
                            continue
                        near_atk = [u for u in live_m[atk_side] if math.hypot(u[1] - sx, u[2] - sy) <= 17.0]
                        near_def = [u for u in live_m[def_side] if math.hypot(u[1] - sx, u[2] - sy) <= 17.0]
                        if len(near_atk) < 3 or len(near_def) < 1:
                            continue
                        if any(u[3] for u in near_atk) or any(u[3] for u in near_def):
                            continue
                        near_st = [
                            sn for sn, ox, oy in def_statics_now if math.hypot(ox - sx, oy - sy) <= 13.0
                        ]
                        atk_c = dict(Counter(u[0] for u in near_atk))
                        def_c = dict(Counter(u[0] for u in near_def))
                        st_c = dict(Counter(near_st))
                        v_atk = roster_value(atk_c)
                        v_def_eff = roster_value(def_c) + roster_value(st_c) + 200.0 * st_c.get("bunker", 0)
                        if v_atk < 300.0 or v_def_eff < 350.0:
                            continue
                        ratio = v_atk / max(1.0, v_def_eff)
                        if not (0.45 <= ratio <= 1.80):
                            continue
                        score_v = min(v_atk, v_def_eff)
                        cand = {
                            "sha": sha,
                            "split": allowed_shas[sha],
                            "mu": mu,
                            "loop": snap_t,
                            "map_replay": replay_map,
                            "patch": patch,
                            "fort_kind": anchor_kind,
                            "own": atk_c,
                            "enemy": def_c,
                            "enemy_statics": st_c,
                            "value_ratio": ratio,
                            "score_val": score_v,
                            "abilities": [],
                        }
                        key = (mu, anchor_kind)
                        prev = best_fort_for_game.get(key)
                        if prev is None or abs(math.log(ratio)) < abs(math.log(prev["value_ratio"])):
                            best_fort_for_game[key] = cand

                    # (2) Siege-zone contacts (SiegeTankSieged / LurkerMPBurrowed)
                    siege_anchors = [
                        u for u in live_m[def_side] if not u[3] and u[0] in ("siege-tank-sieged", "lurker-mp-burrowed")
                    ]
                    if siege_anchors:
                        sx, sy = siege_anchors[0][1], siege_anchors[0][2]
                        if any(math.hypot(dx - sx, dy - sy) <= 18.0 for _, dx, dy in near_deaths):
                            near_atk = [u for u in live_m[atk_side] if math.hypot(u[1] - sx, u[2] - sy) <= 17.0]
                            near_def = [u for u in live_m[def_side] if math.hypot(u[1] - sx, u[2] - sy) <= 17.0]
                            if (
                                len(near_atk) >= 4
                                and len(near_def) >= 3
                                and not any(u[3] for u in near_atk)
                                and not any(u[3] for u in near_def)
                            ):
                                atk_c = dict(Counter(u[0] for u in near_atk))
                                def_c = dict(Counter(u[0] for u in near_def))
                                v_atk = roster_value(atk_c)
                                v_def = roster_value(def_c)
                                ratio = v_atk / max(1.0, v_def)
                                if v_atk >= 450.0 and v_def >= 500.0 and 0.50 <= ratio <= 1.60:
                                    cand = {
                                        "sha": sha,
                                        "split": allowed_shas[sha],
                                        "mu": mu,
                                        "loop": snap_t,
                                        "map_replay": replay_map,
                                        "patch": patch,
                                        "fort_kind": "siege-zone",
                                        "own": atk_c,
                                        "enemy": def_c,
                                        "enemy_statics": {},
                                        "value_ratio": ratio,
                                        "score_val": min(v_atk, v_def),
                                        "abilities": [],
                                    }
                                    key = (mu, "siege-zone")
                                    prev = best_fort_for_game.get(key)
                                    if prev is None or abs(math.log(ratio)) < abs(math.log(prev["value_ratio"])):
                                        best_fort_for_game[key] = cand

                    # (3) Severely outnumbered contacts (P1 is 0.25x..0.48x of P2, incl. optional statics)
                    if len(live_m[atk_side]) >= 3 and len(live_m[def_side]) >= 5:
                        for _, dpx, dpy in near_deaths[:3]:
                            near_atk = [u for u in live_m[atk_side] if math.hypot(u[1] - dpx, u[2] - dpy) <= 15.0]
                            near_def = [u for u in live_m[def_side] if math.hypot(u[1] - dpx, u[2] - dpy) <= 17.0]
                            if (
                                not (3 <= len(near_atk) <= 10)
                                or len(near_def) < 6
                                or any(u[3] for u in near_atk)
                                or any(u[3] for u in near_def)
                            ):
                                continue
                            near_st = [
                                sn for sn, ox, oy in def_statics_now
                                if sn in armed_static_set and math.hypot(ox - dpx, oy - dpy) <= 14.0
                            ]
                            atk_c = dict(Counter(u[0] for u in near_atk))
                            def_c = dict(Counter(u[0] for u in near_def))
                            st_c = dict(Counter(near_st))
                            v_atk = roster_value(atk_c)
                            v_def = roster_value(def_c) + roster_value(st_c) + 200.0 * st_c.get("bunker", 0)
                            ratio = v_atk / max(1.0, v_def)
                            if v_atk >= 300.0 and v_def >= 900.0 and 0.25 <= ratio <= 0.48:
                                cand_o = {
                                    "sha": sha,
                                    "split": allowed_shas[sha],
                                    "mu": mu,
                                    "loop": snap_t,
                                    "map_replay": replay_map,
                                    "patch": patch,
                                    "fort_kind": next(iter(st_c), "army-advantage"),
                                    "own": atk_c,
                                    "enemy": def_c,
                                    "enemy_statics": st_c,
                                    "value_ratio": ratio,
                                    "score_val": v_atk,
                                    "abilities": [],
                                }
                                prev_o = best_outnum_for_game.get(mu)
                                if prev_o is None or (bool(st_c), -abs(ratio - 0.36)) > (
                                    bool(prev_o["enemy_statics"]),
                                    -abs(prev_o["value_ratio"] - 0.36),
                                ):
                                    best_outnum_for_game[mu] = cand_o

            for (mu, _), cand in best_fort_for_game.items():
                fort_by_mu[mu].append(cand)
            for mu, cand_o in best_outnum_for_game.items():
                outnum_by_mu[mu].append(cand_o)

    return fort_by_mu, outnum_by_mu


def _place_p2_fortifications(
    enemy_statics: dict[str, int],
    enemy_mobile: dict[str, int],
    own_mobile: dict[str, int],
    enemy_race: str,
) -> tuple[list[list[Any]], list[dict[str, Any]], dict[str, float]]:
    """Build construct-valid P2 static defense entries, loaded bunkers, and battery energy."""
    struct_entries: list[list[Any]] = []
    loaded_transports: list[dict[str, Any]] = []
    extra_energy: dict[str, float] = {}
    p1_has_air = any(u in COMBAT_AIR_UNITS for u in own_mobile)

    n_bunk = min(2, int(enemy_statics.get("bunker", 0)))
    if n_bunk > 0 and enemy_race == "Terran":
        ys = [0.0] if n_bunk == 1 else [-2.2, 2.2]
        for y in ys:
            loaded_transports.append({
                "transport": "bunker",
                "dx": 3.8,
                "dy": y,
                "cargo": [["marine", 4]],
            })
        # Trim overlapping mobile marines if plenty exist so bunker cargo stays realistic
        if enemy_mobile.get("marine", 0) > 6:
            enemy_mobile["marine"] = max(4, enemy_mobile["marine"] - 2 * n_bunk)

    if int(enemy_statics.get("planetary-fortress", 0)) > 0 and enemy_race == "Terran":
        struct_entries.append(["planetary-fortress", 1, 4.6, 0.0])

    n_can = min(2, int(enemy_statics.get("photon-cannon", 0)))
    n_bat = min(1, int(enemy_statics.get("shield-battery", 0)))
    if (n_can > 0 or n_bat > 0) and enemy_race == "Protoss":
        c_ys = [0.0] if n_can == 1 else [-2.0, 2.0]
        for y in c_ys[:n_can]:
            struct_entries.append(["photon-cannon", 1, 4.0, y])
        if n_bat > 0 or n_can > 0:
            struct_entries.append(["shield-battery", 1, 5.4, 0.0])
            extra_energy["shield-battery"] = 100.0
        struct_entries.append(["pylon", 1, 6.6, 0.0])

    n_spine = min(2, int(enemy_statics.get("spine-crawler", 0)))
    n_spore = min(1, int(enemy_statics.get("spore-crawler", 0))) if p1_has_air else 0
    if (n_spine > 0 or n_spore > 0) and enemy_race == "Zerg":
        s_ys = [0.0] if n_spine == 1 else [-2.0, 2.0]
        for y in s_ys[:n_spine]:
            struct_entries.append(["spine-crawler", 1, 4.2, y])
        if n_spore > 0:
            struct_entries.append(["spore-crawler", 1, 5.4, 0.0])
        struct_entries.append(["creep-tumor-burrowed", 1, 4.8, 0.0])

    return struct_entries, loaded_transports, extra_energy


def _sanitize_fortified_sides(
    our_race: str,
    enemy_race: str,
    own_raw: dict[str, int],
    enemy_raw: dict[str, int],
    *,
    has_loaded_bunker: bool = False,
) -> tuple[dict[str, int], dict[str, int]] | None:
    """Clean AA dead-weight, unarmed utility, and detection without forcing 1:1 mobile balance."""
    own = {u: int(n) for u, n in own_raw.items() if int(n) > 0}
    enemy = {u: int(n) for u, n in enemy_raw.items() if int(n) > 0}
    if not own or (not enemy and not has_loaded_bunker):
        return None
    p1_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in own.items() if u in COMBAT_AIR_UNITS)
    p2_air_v = sum(APPROX_VALUE.get(u, 100.0) * n for u, n in enemy.items() if u in COMBAT_AIR_UNITS)
    if p2_air_v <= 0.0:
        own = {u: n for u, n in own.items() if u not in AA_ONLY_UNITS}
    if p1_air_v <= 0.0:
        enemy = {u: n for u, n in enemy.items() if u not in AA_ONLY_UNITS}
    for roster in (own, enemy):
        while roster:
            tot_v = roster_value(roster)
            un_u = [u for u in roster if u in UNARMED_UTILITY_UNITS]
            if not un_u or tot_v <= 0.0:
                break
            if sum(APPROX_VALUE.get(u, 100.0) * roster[u] for u in un_u) / tot_v <= 0.28:
                break
            u_trim = max(un_u, key=lambda u: (roster[u] * APPROX_VALUE.get(u, 100.0), u))
            if roster[u_trim] > 1:
                roster[u_trim] -= 1
            else:
                del roster[u_trim]
    if not own or (not enemy and not has_loaded_bunker):
        return None
    for attacker, defender, def_race in ((own, enemy, enemy_race), (enemy, own, our_race)):
        cloak_cnt = sum(n for u, n in attacker.items() if u in CLOAK_OR_BURROW_UNITS)
        if cloak_cnt > 0:
            det_needed = 2 if cloak_cnt >= 4 else 1
            cur_det = sum(n for u, n in defender.items() if u in DETECTOR_UNITS)
            if cur_det < det_needed:
                if def_race == "Protoss":
                    defender["observer"] = defender.get("observer", 0) + (det_needed - cur_det)
                elif def_race == "Zerg":
                    defender["overseer"] = defender.get("overseer", 0) + (det_needed - cur_det)
                elif cur_det == 0:
                    for cu in list(attacker):
                        if cu in CLOAK_OR_BURROW_UNITS:
                            del attacker[cu]
    if not own or (not enemy and not has_loaded_bunker):
        return None
    if enemy and not _sides_can_fight_each_other(own, enemy) and not has_loaded_bunker:
        return None
    return own, enemy


def _make_fortified_or_outnumbered_scenario(
    contact: dict[str, Any],
    local_map: str,
    arena_mod: Any,
    *,
    kind: str,
    id_prefix: str,
    slot_tag: str = "",
) -> dict[str, Any] | None:
    """Build one construct-valid fortified-line or outnumbered-disengage scenario."""
    mu = contact["mu"]
    our_race = RACE_NAME[mu[0]]
    enemy_race = RACE_NAME[mu[2]]
    is_outnum = kind == "outnumbered"
    own_raw = cap_roster_proportionally(dict(contact["own"]), max_units=8 if is_outnum else 14)
    enemy_raw = cap_roster_proportionally(dict(contact["enemy"]), max_units=16 if is_outnum else 11)
    enemy_statics = dict(contact.get("enemy_statics") or {})

    has_bunk = int(enemy_statics.get("bunker", 0)) > 0 and enemy_race == "Terran"
    san = _sanitize_fortified_sides(our_race, enemy_race, own_raw, enemy_raw, has_loaded_bunker=has_bunk)
    if san is None:
        return None
    own_c, enemy_c = san

    struct_entries, loaded_p2, extra_e2 = _place_p2_fortifications(enemy_statics, enemy_c, own_c, enemy_race)
    struct_val = sum(APPROX_VALUE.get(str(e[0]), 100.0) * int(e[1]) for e in struct_entries)
    bunk_val = sum(
        APPROX_VALUE.get(lt["transport"], 100.0) + sum(APPROX_VALUE.get(cu, 50.0) * int(cn) for cu, cn in lt["cargo"])
        for lt in loaded_p2
    )
    v1 = roster_value(own_c)
    v2_eff = roster_value(enemy_c) + struct_val + bunk_val
    if v1 < 250.0 or v2_eff < 350.0:
        return None

    if is_outnum:
        # Ensure genuine 0.25x..0.50x disadvantage for P1
        if v1 / v2_eff > 0.50:
            own_c = _trim_value_toward(own_c, v2_eff * 0.40)
            v1 = roster_value(own_c)
        if not (0.24 <= v1 / max(1.0, v2_eff) <= 0.52):
            return None
    else:
        # Fortified-line assault: keep ratio cleanly in [0.55, 1.50]
        if v1 / v2_eff > 1.50:
            own_c = _trim_value_toward(own_c, v2_eff * 1.25)
            v1 = roster_value(own_c)
        elif v1 / v2_eff < 0.55 and roster_value(enemy_c) > 250.0:
            target_mob = max(200.0, (v1 / 0.72) - struct_val - bunk_val)
            enemy_c = _trim_value_toward(enemy_c, target_mob)
            v2_eff = roster_value(enemy_c) + struct_val + bunk_val
        if not (0.50 <= v1 / max(1.0, v2_eff) <= 1.65):
            return None

    p1_entries = build_concave_entries(own_c, side=1, base_x=3.9, layer_step=1.6, row_step=1.1, spacing=1.05)
    p2_base_x = 5.6 if (struct_entries or loaded_p2) else 4.0
    p2_mob_entries = build_concave_entries(enemy_c, side=2, base_x=p2_base_x, layer_step=1.6, row_step=1.1, spacing=1.05) if enemy_c else []
    p2_entries = struct_entries + p2_mob_entries

    fort_kind = str(contact.get("fort_kind") or "fortified")
    tag_mid = f"{kind}-{fort_kind.replace('-', '')}" if not is_outnum else "outnumbered"
    slot_part = f"-{slot_tag}" if slot_tag else ""
    sid = f"{id_prefix}-{mu.lower()}-{tag_mid}{slot_part}-{contact['sha'][:8]}"

    ab_set = set(contact.get("abilities") or ())
    p1_upgs = infer_upgrades(our_race, own_c, contact["loop"], ab_set, enemy_counts=enemy_c)
    p2_upgs = infer_upgrades(enemy_race, enemy_c, contact["loop"], ab_set, enemy_counts=own_c)
    e1 = dict(caster_energy_map(own_c) or {})
    e2 = dict(caster_energy_map(enemy_c) or {})
    e2.update(extra_e2)

    patterns = ["pro-authentic", "disengage-allowed"]
    if is_outnum:
        patterns.append("outnumbered-disengage")
    if struct_entries or loaded_p2 or (set(enemy_c) & FORTIFIED_SIEGE_UNITS):
        patterns.append("fortified-line")
        patterns.append(fort_kind)

    def _fmt_units(d: dict[str, int]) -> str:
        return ", ".join(f"{n} {u}" for u, n in sorted(d.items()))

    map_label = f" from {contact['map_replay']}" if contact.get("map_replay") else ""
    sc: dict[str, Any] = {
        "id": sid,
        "our_race": our_race,
        "enemy_race": enemy_race,
        "description": (
            f"Pro {mu} {'outnumbered disengage' if is_outnum else f'fortified-line ({fort_kind})'} "
            f"({contact['split']}, loop {contact['loop']}){map_label}: "
            f"{_fmt_units(own_c)} vs {_fmt_units(enemy_c)}"
            + (f" + {fort_kind}" if (struct_entries or loaded_p2) else "")
            + "."
        ),
        "origin_match_id": contact["sha"],
        "pro_origin_split": contact["split"],
        "source": "pro-db",
        "tier": "canonical",
        "category": "kiting-concave",
        "terrain": "open",
        "scoring_mode": "combat",
        "map": local_map,
        "duel_seed": _seed_for_id(sid),
        "max_loops": 840 if is_outnum else 960,
        "stalemate_no_damage_loops": 224 if is_outnum else 336,
        "concede_grace_loops": 168,
        "allow_disengage": True,
        "disperse_spawns": True,
        "p1_upgrades": p1_upgs,
        "p2_upgrades": p2_upgs,
        "p1_units": p1_entries,
        "p2_units": p2_entries,
        "patterns": patterns,
        "pro_evidence": {
            "split": contact["split"],
            "replay_map": contact["map_replay"],
            "loop": contact["loop"],
            "fort_kind": fort_kind,
            "value_ratio": round(v1 / max(1.0, v2_eff), 3),
        },
    }
    if loaded_p2:
        sc["p2_loaded_transports"] = loaded_p2
    if e1:
        sc["p1_energy"] = e1
    if e2:
        sc["p2_energy"] = e2
    sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
    if lint_scenario_construct_validity(sc, arena_mod=arena_mod):
        return None
    return sc


def build_fortified_disengage_suite(
    battles_path: Path,
    orders_path: Path,
    splits_path: Path,
    maps_dir: Path,
    expansion_contacts_path: Path = DEFAULT_EXPANSION_CONTACTS,
    *,
    split: str = "train",
    exclude_origins: set[str] | None = None,
    prefer_unused_origins: set[str] | None = None,
    suite_name: str = "fortified-train-v2.7",
    id_prefix: str = "pro-v27-fort",
) -> dict[str, Any]:
    """Build strictly split-isolated fortified-line and outnumbered-disengage drill suites.

    - split='train': 27 drills (3/matchup across all 9 matchups: 2 fortified + 1 outnumbered).
    - split='validation': 12 drills balanced 4P / 4T / 4Z across all static-defense + outnumbered archetypes.
    """
    if split not in ALLOWED_DEV_SPLITS:
        raise ValueError(f"Disallowed split for fortified suite: {split!r}")
    arena_mod = load_arena_module()
    allowed_shas, _ = load_allowed_origins(splits_path, expansion_contacts_path, allowed_splits=(split,))
    if exclude_origins:
        allowed_shas = {sha: sp for sha, sp in allowed_shas.items() if sha not in exclude_origins}
    available_maps = discover_maps(maps_dir)
    fort_by_mu, outnum_by_mu = extract_fortified_and_outnumbered_contacts(
        battles_path, orders_path, allowed_shas
    )

    prefer_avoid = prefer_unused_origins or set()
    used_origins: set[str] = set()
    scenarios: list[dict[str, Any]] = []
    map_cursor = 0

    def _pick_fort(mu: str, preferred_kinds: tuple[str, ...], slot_tag: str) -> dict[str, Any] | None:
        nonlocal map_cursor
        cands = [c for c in fort_by_mu.get(mu, []) if c["sha"] not in used_origins]
        cands.sort(
            key=lambda c: (
                0 if c["fort_kind"] in preferred_kinds else 1,
                preferred_kinds.index(c["fort_kind"]) if c["fort_kind"] in preferred_kinds else 9,
                1 if c["sha"] in prefer_avoid else 0,
                abs(math.log(max(0.1, c["value_ratio"]))),
                -c["score_val"],
                c["sha"],
            )
        )
        for cand in cands:
            local_map = choose_local_map(cand["map_replay"], available_maps, map_cursor)
            sc = _make_fortified_or_outnumbered_scenario(
                cand, local_map, arena_mod, kind="fort", id_prefix=id_prefix, slot_tag=slot_tag
            )
            if sc is not None:
                used_origins.add(cand["sha"])
                map_cursor += 1
                return sc
        return None

    def _pick_outnum(mu: str, slot_tag: str) -> dict[str, Any] | None:
        nonlocal map_cursor
        cands = [c for c in outnum_by_mu.get(mu, []) if c["sha"] not in used_origins]
        cands.sort(
            key=lambda c: (
                0 if c["enemy_statics"] else 1,
                1 if c["sha"] in prefer_avoid else 0,
                abs(c["value_ratio"] - 0.36),
                -c["score_val"],
                c["sha"],
            )
        )
        for cand in cands:
            local_map = choose_local_map(cand["map_replay"], available_maps, map_cursor)
            sc = _make_fortified_or_outnumbered_scenario(
                cand, local_map, arena_mod, kind="outnumbered", id_prefix=id_prefix, slot_tag=slot_tag
            )
            if sc is not None:
                used_origins.add(cand["sha"])
                map_cursor += 1
                return sc
        return None

    if split == "train":
        # 3 drills per matchup across all 9 matchups (27 total: 18 fortified + 9 outnumbered)
        fort_prefs: dict[str, tuple[tuple[str, ...], tuple[str, ...]]] = {
            "PvP": (("photon-cannon",), ("photon-cannon", "siege-zone")),
            "PvT": (("bunker",), ("planetary-fortress", "siege-zone")),
            "PvZ": (("spine-crawler",), ("siege-zone", "spine-crawler")),
            "TvP": (("photon-cannon",), ("photon-cannon", "siege-zone")),
            "TvT": (("planetary-fortress", "bunker"), ("siege-zone", "bunker", "planetary-fortress")),
            "TvZ": (("spine-crawler",), ("siege-zone", "spine-crawler")),
            "ZvP": (("photon-cannon",), ("photon-cannon", "siege-zone")),
            "ZvT": (("bunker",), ("planetary-fortress", "siege-zone")),
            "ZvZ": (("spine-crawler",), ("siege-zone", "spine-crawler")),
        }
        for mu in MATCHUPS:
            p1_kinds, p2_kinds = fort_prefs[mu]
            sc1 = _pick_fort(mu, p1_kinds, "f01")
            if sc1 is not None:
                scenarios.append(sc1)
            sc2 = _pick_fort(mu, p2_kinds, "f02")
            if sc2 is not None:
                scenarios.append(sc2)
            sc3 = _pick_outnum(mu, "o01")
            if sc3 is not None:
                scenarios.append(sc3)
    else:
        # Balanced 12-drill validation suite: 4 Protoss P1, 4 Terran P1, 4 Zerg P1
        # covering Bunkers, Planetary Fortresses, Cannons+Batteries, Spine Crawlers, Siege Zones, and Outnumbered!
        val_plan: list[tuple[str, str, tuple[str, ...], str]] = [
            ("PvT", "fort", ("bunker",), "d01"),
            ("PvZ", "fort", ("spine-crawler",), "d02"),
            ("PvP", "fort", ("photon-cannon",), "d03"),
            ("PvZ", "outnum", (), "d04"),
            ("TvP", "fort", ("photon-cannon",), "d05"),
            ("TvT", "fort", ("planetary-fortress",), "d06"),
            ("TvZ", "fort", ("spine-crawler", "siege-zone"), "d07"),
            ("TvP", "outnum", (), "d08"),
            ("ZvT", "fort", ("bunker",), "d09"),
            ("ZvT", "fort", ("planetary-fortress",), "d10"),
            ("ZvP", "fort", ("photon-cannon",), "d11"),
            ("ZvZ", "outnum", (), "d12"),
        ]
        for mu, skind, pkinds, stag in val_plan:
            if skind == "fort":
                sc = _pick_fort(mu, pkinds, stag)
                if sc is None:
                    # Fallback to another fortified matchup for same P1 race
                    for alt_mu in (m for m in MATCHUPS if m[0] == mu[0] and m != mu):
                        sc = _pick_fort(alt_mu, ("planetary-fortress", "bunker", "photon-cannon", "spine-crawler", "siege-zone"), stag)
                        if sc is not None:
                            break
            else:
                sc = _pick_outnum(mu, stag)
                if sc is None:
                    for alt_mu in (m for m in MATCHUPS if m[0] == mu[0] and m != mu):
                        sc = _pick_outnum(alt_mu, stag)
                        if sc is not None:
                            break
            if sc is not None:
                scenarios.append(sc)

    assert_no_leakage(scenarios, splits_path, expansion_contacts_path)
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    for sc in scenarios:
        sha = str(sc["origin_match_id"])
        if splits_map.get(sha) != split:
            raise ValueError(f"Split mismatch on {sc['id']}: expected {split!r}, got {splits_map.get(sha)!r}")
        if exclude_origins and sha in exclude_origins:
            raise ValueError(f"Overlap violation on {sc['id']}: {sha} in exclude_origins")

    return {
        "schema_version": 3,
        "suite_name": suite_name,
        "splits_used": [split],
        "scenarios": scenarios,
    }


def build_detect_dev_v28_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 12 leak-free detection, early PvT Reaper mineral-defense, and Tank FF drills (4P/4T/4Z)."""
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _open_detect(
        sid: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p2_pre_cloaked: bool = False,
        category: str = "detection-snipe",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = list(p1_structs or []) + build_concave_entries(
            p1_mob, side=1, base_x=3.9, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = build_concave_entries(
            p2_mob, side=2, base_x=3.9, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "detect-dev-v2.8",
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["detection-dev-v28", *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p2_pre_cloaked:
            sc["p2_pre_cloaked"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _mineral_detect(
        sid: str,
        our_race: str,
        enemy_race: str,
        worker: str,
        p1_def: dict[str, int],
        p2_raid: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p2_pre_cloaked: bool = False,
        extra_patterns: list[str] | None = None,
        pass_min: float = 250.0,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = (
            [[worker, 16, -3.2, 0.0]]
            + list(p1_structs or [])
            + build_mineral_line_entries(p1_def, anchor_x=4.5, depth_dir=-1.0)
        )
        p2_e = build_mineral_line_entries(p2_raid, anchor_x=12.2, depth_dir=1.0)
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "detect-dev-v2.8",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": pass_min,
            "post_clear_tail_loops": 135,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["detection-dev-v28", "mineral-defense", *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_def) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_raid) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p2_pre_cloaked:
            sc["p2_pre_cloaked"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        _open_detect(
            "det28-01-pvt-widow-mine-field",
            "Protoss",
            "Terran",
            {"stalker": 6, "zealot": 4, "immortal": 1, "observer": 2},
            {"marine": 14, "marauder": 5, "medivac": 1, "widow-mine-burrowed": 3},
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["Stim", "CombatShield", "DrillingClaws"],
            extra_patterns=["widow-mine-detect"],
            map_idx=0,
            desc="PvT open-field Widow Mine detection: 6 Stalkers, 4 Zealots, 1 Immortal, 2 Observers vs Bio + 3 burrowed Widow Mines.",
        ),
        _mineral_detect(
            "det28-02-pvt-reaper-mineral-stalker",
            "Protoss",
            "Terran",
            "probe",
            {"stalker": 1, "adept": 1},
            {"reaper": 3},
            extra_patterns=["pvt-reaper-defense"],
            map_idx=1,
            desc="Early PvT Reaper mineral-line hold: 16 Probes + 1 Stalker, 1 Adept anchored vs 3 Reapers.",
        ),
        _mineral_detect(
            "det28-03-pvt-reaper-mineral-battery",
            "Protoss",
            "Terran",
            "probe",
            {"stalker": 2},
            {"reaper": 4},
            p1_structs=[["shield-battery", 1, 3.6, 2.2], ["pylon", 1, 3.6, 4.4]],
            p1_energy={"shield-battery": 100.0},
            extra_patterns=["pvt-reaper-defense"],
            map_idx=2,
            desc="Early PvT Reaper mineral-line hold with Shield Battery: 16 Probes + 2 Stalkers + Battery vs 4 Reapers.",
        ),
        _open_detect(
            "det28-04-pvz-lurker-detection-push",
            "Protoss",
            "Zerg",
            {"stalker": 6, "immortal": 3, "archon": 1, "observer": 2},
            {"roach": 7, "hydralisk": 5, "lurker-mp-burrowed": 3},
            p1_upgs=["Blink"],
            p2_upgs=["GlialReconstitution", "GroovedSpines", "LurkerRange"],
            extra_patterns=["lurker-detect"],
            map_idx=3,
            desc="PvZ Burrowed Lurker detection: 6 Stalkers, 3 Immortals, 1 Archon, 2 Observers vs Roach/Hydra + 3 burrowed Lurkers.",
        ),
        _mineral_detect(
            "det28-05-zvt-cloak-banshee-mineral",
            "Zerg",
            "Terran",
            "drone",
            {"queen": 3, "hydralisk": 4, "overseer": 1},
            {"banshee": 2, "hellion": 4},
            p1_upgs=["GroovedSpines"],
            p2_upgs=["BansheeCloak"],
            p2_energy={"banshee": 100.0},
            p2_pre_cloaked=True,
            extra_patterns=["cloak-banshee-detect"],
            map_idx=4,
            desc="ZvT Cloak Banshee mineral-line hold: 16 Drones + 3 Queens, 4 Hydralisks, 1 Overseer vs 2 Cloaked Banshees + 4 Hellions.",
        ),
        _open_detect(
            "det28-06-zvt-cloak-banshee-field",
            "Zerg",
            "Terran",
            {"hydralisk": 6, "roach": 6, "queen": 2, "overseer": 2},
            {"marine": 14, "marauder": 4, "medivac": 1, "banshee": 3},
            p1_upgs=["GlialReconstitution", "GroovedSpines", "MuscularAugments"],
            p2_upgs=["Stim", "CombatShield", "BansheeCloak"],
            p2_energy={"banshee": 100.0},
            p2_pre_cloaked=True,
            extra_patterns=["cloak-banshee-detect"],
            map_idx=5,
            desc="ZvT open-field Cloak Banshee detection: 6 Hydralisks, 6 Roaches, 2 Queens, 2 Overseers vs Bio/Medivac + 3 Cloaked Banshees.",
        ),
        _open_detect(
            "det28-07-zvt-widow-mine-field",
            "Zerg",
            "Terran",
            {"hydralisk": 5, "roach": 6, "zergling": 10, "overseer": 2},
            {"marine": 14, "marauder": 5, "medivac": 1, "widow-mine-burrowed": 3},
            p1_upgs=["MetabolicBoost", "GlialReconstitution", "GroovedSpines"],
            p2_upgs=["Stim", "CombatShield", "DrillingClaws"],
            extra_patterns=["widow-mine-detect"],
            map_idx=6,
            desc="ZvT Burrowed Widow Mine detection: 5 Hydralisks, 6 Roaches, 10 Lings, 2 Overseers vs Bio/Medivac + 3 burrowed Widow Mines.",
        ),
        _mineral_detect(
            "det28-08-zvp-dark-templar-mineral",
            "Zerg",
            "Protoss",
            "drone",
            {"roach": 6, "queen": 2, "zergling": 6, "overseer": 2},
            {"dark-templar": 3, "stalker": 4},
            p1_upgs=["MetabolicBoost", "GlialReconstitution"],
            p2_upgs=["Blink"],
            extra_patterns=["dark-templar-detect"],
            map_idx=7,
            desc="ZvP Dark Templar mineral-line hold: 16 Drones + 6 Roaches, 2 Queens, 6 Lings, 2 Overseers vs 3 Dark Templar + 4 Stalkers.",
        ),
        _open_detect(
            "det28-09-tvp-dark-templar-turret",
            "Terran",
            "Protoss",
            {"marine": 12, "marauder": 5, "medivac": 1},
            {"dark-templar": 3, "stalker": 5, "zealot": 4},
            p1_structs=[["missile-turret", 1, -4.4, -2.0], ["missile-turret", 1, -4.4, 2.0]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Blink", "Charge"],
            extra_patterns=["dark-templar-detect", "fortified-line"],
            map_idx=8,
            desc="TvP Dark Templar detection behind Missile Turrets: Bio/Medivac + 2 Turrets vs 3 Dark Templar + Stalker/Zealot.",
        ),
        _open_detect(
            "det28-10-tvp-dark-templar-scan",
            "Terran",
            "Protoss",
            {"marine": 12, "marauder": 5, "medivac": 1},
            {"dark-templar": 3, "stalker": 5, "zealot": 4},
            p1_structs=[["orbital-command", 1, -7.2, 0.0]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Blink", "Charge"],
            p1_energy={"orbital-command": 100.0},
            extra_patterns=["dark-templar-detect", "scanner-sweep"],
            map_idx=9,
            desc="TvP Dark Templar Orbital Scan detection: Bio/Medivac + 100-energy Orbital Command vs 3 Dark Templar + Stalker/Zealot.",
        ),
        _mineral_detect(
            "det28-11-tvt-cloak-banshee-mineral",
            "Terran",
            "Terran",
            "scv",
            {"marine": 6, "viking-fighter": 2},
            {"banshee": 2, "hellion": 4},
            p1_structs=[["missile-turret", 1, 3.6, 2.0]],
            p1_upgs=["Stim", "CombatShield"],
            p2_upgs=["BansheeCloak"],
            p2_energy={"banshee": 100.0},
            p2_pre_cloaked=True,
            extra_patterns=["cloak-banshee-detect"],
            map_idx=10,
            desc="TvT Cloak Banshee mineral-line hold: 16 SCVs + 6 Marines, 2 Vikings, 1 Missile Turret vs 2 Cloaked Banshees + 4 Hellions.",
        ),
        _open_detect(
            "det28-12-tvz-lurker-tank-ff",
            "Terran",
            "Zerg",
            {"marine": 12, "marauder": 4, "siege-tank": 2, "medivac": 1},
            {"zergling": 12, "baneling": 4, "roach": 6, "lurker-mp-burrowed": 2},
            p1_structs=[["missile-turret", 1, -4.4, -2.0], ["missile-turret", 1, -4.4, 2.0]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution", "LurkerRange"],
            category="kiting-concave",
            extra_patterns=["lurker-detect", "tank-pre-siege-ff", "fortified-line"],
            map_idx=11,
            desc="TvZ Burrowed Lurker detection + Siege Tank pre-siege/FF test: Bio + 2 unsieged Tanks + Medivac + 2 Turrets vs Ling/Bane/Roach + 2 Lurkers.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"detect-dev-v2.8 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "detect-dev-v2.8",
        "splits_used": ["synthetic-dev"],
        "scenarios": scenarios,
    }


def build_ops_dev_v29_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 12-drill leak-free W09 operational & multi-front dev suite (4P/4T/4Z).

    Covers 4 operational buckets (3 drills = 1P/1T/1Z each), strictly zero train/test/RESERVED/HSC28
    origins and 100% Base75689 clean:
      1. Runby Exposure (worker-runby): exposed enemy mineral lines.
      2. Flank / Backstab Pincer (2-front fights[] / flank-surround): simultaneous main + side pincer.
      3. Proportionate Counter-Runby Defense (mineral-defense / 2-front split): hold runby without abandoning main.
      4. Reinforce Batch-Hold / Divert (allow_disengage / 2-front intercept): stage/divert without trickling.
    """
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _mf_front(
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        front_index: int,
    ) -> dict[str, Any]:
        return {
            "p1_units": build_concave_entries(
                p1_mob,
                side=1,
                base_x=3.95,
                layer_step=1.65,
                row_step=1.15,
                spacing=1.05,
                min_front_x=3.75,
                max_radius=11.2,
            ),
            "p2_units": build_concave_entries(
                p2_mob,
                side=2,
                base_x=3.95,
                layer_step=1.65,
                row_step=1.15,
                spacing=1.05,
                min_front_x=3.75,
                max_radius=11.2,
            ),
            "source": {"formation": "concave", "front_index": front_index},
        }

    def _runby(
        sid: str,
        our_race: str,
        enemy_race: str,
        enemy_worker: str,
        p1_raid: dict[str, int],
        p2_def: dict[str, int],
        *,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        pass_wkills: int = 4,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "ops-dev-v2.9",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": pass_wkills,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": build_mineral_line_entries(p1_raid, anchor_x=11.6, depth_dir=1.0),
            "p2_units": [[enemy_worker, 16, -3.2, 0.0]]
            + build_mineral_line_entries(p2_def, anchor_x=4.5, depth_dir=-1.0),
            "patterns": ["ops-dev-v29", "runby-exposure", "worker-runby"],
        }
        e1 = caster_energy_map(p1_raid)
        e2 = caster_energy_map(p2_def)
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _mineral_def(
        sid: str,
        our_race: str,
        enemy_race: str,
        worker: str,
        p1_def: dict[str, int],
        p2_raid: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        pass_min: float = 250.0,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "ops-dev-v2.9",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": pass_min,
            "post_clear_tail_loops": 135,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": (
                [[worker, 16, -3.2, 0.0]]
                + list(p1_structs or [])
                + build_mineral_line_entries(p1_def, anchor_x=4.5, depth_dir=-1.0)
            ),
            "p2_units": build_mineral_line_entries(p2_raid, anchor_x=12.2, depth_dir=1.0),
            "patterns": ["ops-dev-v29", "counter-runby-defense", "mineral-defense"],
        }
        e1 = dict(caster_energy_map(p1_def) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_raid) or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _multifront(
        sid: str,
        our_race: str,
        enemy_race: str,
        front1: tuple[dict[str, int], dict[str, int]],
        front2: tuple[dict[str, int], dict[str, int]],
        *,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        allow_disengage: bool = True,
        category: str = "kiting-concave",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        all_p1 = dict(front1[0])
        for k, v in front2[0].items():
            all_p1[k] = all_p1.get(k, 0) + v
        all_p2 = dict(front1[1])
        for k, v in front2[1].items():
            all_p2[k] = all_p2.get(k, 0) + v
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "ops-dev-v2.9",
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "concede_grace_loops": 168,
            "allow_disengage": allow_disengage,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "fights": [
                _mf_front(front1[0], front1[1], 1),
                _mf_front(front2[0], front2[1], 2),
            ],
            "patterns": ["ops-dev-v29", "multifront-ops", *(extra_patterns or [])],
        }
        e1 = caster_energy_map(all_p1)
        e2 = caster_energy_map(all_p2)
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # Bucket 1: Runby Exposure (3 drills: 1P, 1T, 1Z)
        _runby(
            "ops29-01-pvz-zealot-runby-exposure",
            "Protoss",
            "Zerg",
            "drone",
            {"zealot": 6},
            {"queen": 2, "zergling": 6},
            p1_upgs=["Charge"],
            p2_upgs=["MetabolicBoost"],
            map_idx=0,
            desc="Runby Exposure (PvZ): 6 Charge Zealots raiding exposed Zerg mineral line defended by 2 Queens + 6 Speedlings.",
        ),
        _runby(
            "ops29-02-tvp-hellion-runby-exposure",
            "Terran",
            "Protoss",
            "probe",
            {"hellion": 6},
            {"stalker": 2, "zealot": 2},
            p1_upgs=["InfernalPreigniter"],
            p2_upgs=["Blink"],
            map_idx=1,
            desc="Runby Exposure (TvP): 6 Blue-Flame Hellions hitting exposed Protoss mineral line defended by 2 Stalkers + 2 Zealots.",
        ),
        _runby(
            "ops29-03-zvt-ling-bane-runby-exposure",
            "Zerg",
            "Terran",
            "scv",
            {"zergling": 14, "baneling": 4},
            {"marine": 6, "marauder": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p2_upgs=["Stim", "CombatShield"],
            map_idx=2,
            desc="Runby Exposure (ZvT): 14 Speedlings + 4 Banelings crashing into exposed Terran mineral line defended by 6 Marines + 2 Marauders.",
        ),
        # Bucket 2: Flank / Backstab Pincer (3 drills: 1P, 1T, 1Z)
        _multifront(
            "ops29-04-pvt-flank-backstab-pincer",
            "Protoss",
            "Terran",
            (
                {"stalker": 5, "zealot": 4, "immortal": 1},
                {"marine": 14, "marauder": 4, "siege-tank-sieged": 1},
            ),
            (
                {"zealot": 4, "stalker": 2},
                {"marine": 6, "marauder": 2, "hellion": 2},
            ),
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            extra_patterns=["flank-backstab-pincer"],
            map_idx=3,
            desc="Flank/Backstab Pincer (PvT): 2-front push with Stalker/Zealot/Immortal main + Zealot/Stalker backstab wing vs Bio/Tank.",
        ),
        {
            "id": "ops29-05-tvz-flank-backstab-pincer",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "description": (
                "Flank/Backstab Pincer (TvZ): Bio + 2 Siege Tanks executing a flank-surround "
                "engagement against Speedling/Baneling/Roach/Ravager."
            ),
            "source": "ops-dev-v2.9",
            "tier": "canonical",
            "category": "flank-surround",
            "terrain": "flank-surround",
            "scoring_mode": "combat",
            "map": _pick_map(4),
            "duel_seed": _seed_for_id("ops29-05-tvz-flank-backstab-pincer"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["Stim", "CombatShield", "ConcussiveShells"],
            "p2_upgrades": ["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution"],
            "p1_units": build_concave_entries(
                {"marine": 14, "marauder": 5, "siege-tank": 2},
                side=1,
                base_x=3.9,
                layer_step=1.7,
                row_step=1.15,
                spacing=1.1,
            ),
            "p2_units": build_concave_entries(
                {"zergling": 16, "baneling": 5, "roach": 8, "ravager": 2},
                side=2,
                base_x=3.9,
                layer_step=1.7,
                row_step=1.15,
                spacing=1.1,
            ),
            "patterns": ["ops-dev-v29", "flank-backstab-pincer"],
            "base75689_compat": arena_mod.classify_base75689_compat({
                "p1_units": [["marine", 14, -4.0, 0.0], ["marauder", 5, -5.0, 0.0], ["siege-tank", 2, -6.5, 0.0]],
                "p2_units": [["zergling", 16, 4.0, 0.0], ["baneling", 5, 4.5, 0.0], ["roach", 8, 5.5, 0.0], ["ravager", 2, 6.5, 0.0]],
            }),
        },
        _multifront(
            "ops29-06-zvp-flank-backstab-pincer",
            "Zerg",
            "Protoss",
            (
                {"roach": 8, "ravager": 2, "hydralisk": 4},
                {"stalker": 5, "zealot": 5, "immortal": 1},
            ),
            (
                {"zergling": 16, "baneling": 4},
                {"stalker": 3, "zealot": 2},
            ),
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution", "GroovedSpines"],
            p2_upgs=["Blink", "Charge"],
            extra_patterns=["flank-backstab-pincer"],
            map_idx=5,
            desc="Flank/Backstab Pincer (ZvP): 2-front Roach/Ravager/Hydra main + Ling/Bane backstab pincer vs Stalker/Zealot/Immortal.",
        ),
        # Bucket 3: Proportionate Counter-Runby Defense (3 drills: 1P, 1T, 1Z)
        _mineral_def(
            "ops29-07-pvz-counter-runby-defense",
            "Protoss",
            "Zerg",
            "probe",
            {"zealot": 3, "stalker": 2},
            {"zergling": 14, "baneling": 4},
            p1_structs=[["shield-battery", 1, 3.6, 2.2], ["pylon", 1, 3.6, 4.4]],
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p1_energy={"shield-battery": 100.0},
            map_idx=6,
            desc="Proportionate Counter-Runby Defense (PvZ): 16 Probes + 3 Zealots, 2 Stalkers, Battery holding 14 Lings + 4 Banes.",
        ),
        _multifront(
            "ops29-08-tvz-counter-runby-split-defense",
            "Terran",
            "Zerg",
            (
                {"marine": 12, "marauder": 4, "siege-tank-sieged": 2},
                {"roach": 12, "ravager": 3},
            ),
            (
                {"marine": 8, "hellbat": 2},
                {"zergling": 14, "baneling": 3},
            ),
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution"],
            extra_patterns=["counter-runby-defense"],
            map_idx=7,
            desc="Proportionate Counter-Runby Defense (TvZ): 2-front Bio/Tank holding Roach/Ravager main while Marine/Hellbat squad clears Ling/Bane runby.",
        ),
        _mineral_def(
            "ops29-09-zvt-counter-runby-defense",
            "Zerg",
            "Terran",
            "drone",
            {"queen": 2, "zergling": 12},
            {"hellion": 6},
            p1_upgs=["MetabolicBoost"],
            p2_upgs=["InfernalPreigniter"],
            map_idx=8,
            desc="Proportionate Counter-Runby Defense (ZvT): 16 Drones + 2 Queens + 12 Speedlings shutting down 6 Blue-Flame Hellions.",
        ),
        # Bucket 4: Reinforce Batch-Hold / Divert (3 drills: 1P, 1T, 1Z)
        _multifront(
            "ops29-10-pvp-reinforce-batch-divert",
            "Protoss",
            "Protoss",
            (
                {"stalker": 5, "zealot": 4, "immortal": 1},
                {"stalker": 5, "zealot": 4, "immortal": 1},
            ),
            (
                {"stalker": 3, "zealot": 2},
                {"stalker": 3, "zealot": 2},
            ),
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["Blink", "Charge"],
            allow_disengage=True,
            extra_patterns=["reinforce-batch-divert"],
            map_idx=9,
            desc="Reinforce Batch-Hold/Divert (PvP): 2-front main clash + reinforcing Stalker/Zealot wing coordinating without trickling.",
        ),
        {
            "id": "ops29-11-tvp-reinforce-batch-hold",
            "our_race": "Terran",
            "enemy_race": "Protoss",
            "description": (
                "Reinforce Batch-Hold/Divert (TvP): Outnumbered Bio reinforcement batch (6 Marines, 2 Marauders) "
                "holding/disengaging from 5 Blink Stalkers + 4 Charge Zealots instead of trickling into a wipe."
            ),
            "source": "ops-dev-v2.9",
            "tier": "canonical",
            "category": "kiting-concave",
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(10),
            "duel_seed": _seed_for_id("ops29-11-tvp-reinforce-batch-hold"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "concede_grace_loops": 168,
            "allow_disengage": True,
            "disperse_spawns": True,
            "p1_upgrades": ["Stim", "CombatShield", "ConcussiveShells"],
            "p2_upgrades": ["Blink", "Charge"],
            "p1_units": build_concave_entries(
                {"marine": 6, "marauder": 2},
                side=1,
                base_x=3.9,
                layer_step=1.7,
                row_step=1.15,
                spacing=1.1,
            ),
            "p2_units": build_concave_entries(
                {"stalker": 5, "zealot": 4},
                side=2,
                base_x=3.9,
                layer_step=1.7,
                row_step=1.15,
                spacing=1.1,
            ),
            "patterns": ["ops-dev-v29", "reinforce-batch-divert", "outnumbered-disengage"],
            "base75689_compat": arena_mod.classify_base75689_compat({
                "p1_units": [["marine", 6, -4.0, 0.0], ["marauder", 2, -5.0, 0.0]],
                "p2_units": [["stalker", 5, 4.0, 0.0], ["zealot", 4, 5.0, 0.0]],
            }),
        },
        _multifront(
            "ops29-12-zvz-reinforce-divert-home",
            "Zerg",
            "Zerg",
            (
                {"roach": 8, "ravager": 2},
                {"roach": 8, "ravager": 2},
            ),
            (
                {"zergling": 12, "baneling": 3},
                {"zergling": 12, "baneling": 3},
            ),
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks", "GlialReconstitution"],
            allow_disengage=True,
            extra_patterns=["reinforce-batch-divert"],
            map_idx=11,
            desc="Reinforce Batch-Hold/Divert (ZvZ): 2-front Roach/Ravager main clash + Ling/Bane reinforcement intercept.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"ops-dev-v2.9 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "ops-dev-v2.9",
        "splits_used": ["synthetic-dev"],
        "buckets": {
            "runby_exposure": 3,
            "flank_backstab_pincer": 3,
            "counter_runby_defense": 3,
            "reinforce_batch_divert": 3,
        },
        "scenarios": scenarios,
    }


def build_defend_cliffs_v29_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 12-drill leak-free W09 defensive cliffs suite (4P/4T/4Z) from #393/#398 audit.

    Covers all 12 measured live AI Arena defensive win-rate cliffs with 100% Base75689-compatible,
    construct-valid drills and zero train/test/RESERVED/HSC28 leakage.
    """
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _open_cliff(
        sid: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p2_pre_cloaked: bool = False,
        category: str = "kiting-concave",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = list(p1_structs or []) + build_concave_entries(
            p1_mob, side=1, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = list(p2_structs or []) + build_concave_entries(
            p2_mob, side=2, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "defend-cliffs-v2.9",
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["defend-cliffs-v29", *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p2_pre_cloaked:
            sc["p2_pre_cloaked"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _mineral_cliff(
        sid: str,
        our_race: str,
        enemy_race: str,
        worker: str,
        p1_def: dict[str, int],
        p2_raid: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_extra: list[list[Any]] | None = None,
        p2_loaded_transports: list[dict[str, Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p2_pre_cloaked: bool = False,
        p2_anchor_x: float = 9.2,
        extra_patterns: list[str] | None = None,
        pass_min: float = 250.0,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = (
            [[worker, 16, -3.2, 0.0]]
            + list(p1_structs or [])
            + build_mineral_line_entries(p1_def, anchor_x=4.5, depth_dir=-1.0)
        )
        p2_e = list(p2_extra or []) + (
            build_mineral_line_entries(p2_raid, anchor_x=p2_anchor_x, depth_dir=1.0) if p2_raid else []
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "defend-cliffs-v2.9",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": pass_min,
            "post_clear_tail_loops": 135,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["defend-cliffs-v29", "mineral-defense", *(extra_patterns or [])],
        }
        if p2_loaded_transports:
            sc["p2_loaded_transports"] = p2_loaded_transports
        e1 = dict(caster_energy_map(p1_def) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_raid) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p2_pre_cloaked:
            sc["p2_pre_cloaked"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # 1. Mutalisk Mineral-Line Harass (P1 = Protoss #1)
        _mineral_cliff(
            "cliff29-01-pvz-mutalisk-mineral-harass",
            "Protoss",
            "Zerg",
            "probe",
            {"stalker": 4},
            {"mutalisk": 7},
            p1_structs=[["shield-battery", 1, 3.6, 2.0], ["pylon", 1, 3.6, 4.2]],
            p1_upgs=["Blink"],
            p1_energy={"shield-battery": 100.0},
            p2_anchor_x=8.4,
            extra_patterns=["mutalisk-mineral-defense"],
            map_idx=0,
            desc="Cliff #1 (Mutalisk 10.0% WR): 16 Probes + 4 Blink Stalkers + Shield Battery vs 7 Mutalisks raiding mineral line.",
        ),
        # 2. Cloak Banshee Mineral-Line Raid (P1 = Zerg #1)
        _mineral_cliff(
            "cliff29-02-zvt-cloak-banshee-mineral-raid",
            "Zerg",
            "Terran",
            "drone",
            {"queen": 2, "hydralisk": 3, "zergling": 4, "overseer": 1},
            {"banshee": 3, "hellion": 4},
            p1_upgs=["GroovedSpines", "MetabolicBoost"],
            p2_upgs=["BansheeCloak"],
            p2_energy={"banshee": 100.0},
            p2_pre_cloaked=True,
            p2_anchor_x=8.8,
            extra_patterns=["cloak-banshee-defense"],
            map_idx=1,
            desc="Cliff #2 (Banshee 10.5% WR): 16 Drones + 2 Queens + 3 Hydras + 4 Speedlings + Overseer vs 3 Cloaked Banshees + 4 Hellions.",
        ),
        # 3. High Templar Psi Storm Dodge & Counter (P1 = Terran #1)
        _open_cliff(
            "cliff29-03-tvp-ht-psi-storm-counter",
            "Terran",
            "Protoss",
            {"marine": 16, "marauder": 6, "ghost": 2, "medivac": 2},
            {"zealot": 8, "stalker": 6, "high-templar": 4, "archon": 1},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Charge", "Blink", "PsiStorm"],
            p1_energy={"ghost": 100.0, "medivac": 100.0},
            p2_energy={"high-templar": 100.0},
            category="spellcasters",
            extra_patterns=["psi-storm-dodge-counter"],
            map_idx=2,
            desc="Cliff #3 (Psi Storm 12.5% WR): Bio/Ghost/Medivac stepping out of Psi Storm and EMP/focusing 4 High Templar + Archon.",
        ),
        # 4. Burrowed Lurker Contain w/ Detector Push (P1 = Terran #2)
        _open_cliff(
            "cliff29-04-tvz-burrowed-lurker-contain",
            "Terran",
            "Zerg",
            {"marine": 12, "marauder": 5, "siege-tank": 2, "medivac": 1},
            {"roach": 8, "hydralisk": 5, "lurker-mp-burrowed": 3},
            p1_structs=[["orbital-command", 1, -7.2, 0.0]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["GlialReconstitution", "GroovedSpines", "LurkerRange", "AdaptiveTalons"],
            p1_energy={"orbital-command": 100.0, "medivac": 100.0},
            category="detection-snipe",
            extra_patterns=["lurker-contain-clear", "fortified-line"],
            map_idx=3,
            desc="Cliff #4 (Lurker 15.8% WR): Bio/Tank + Orbital Scan clearing 3 burrowed Lurkers + Roach/Hydra without melee feed.",
        ),
        # 5. T3 Air Siege (Tempest / Carrier / VoidRay) (P1 = Zerg #2)
        _open_cliff(
            "cliff29-05-zvp-t3-air-tempest-carrier-siege",
            "Zerg",
            "Protoss",
            {"corruptor": 6, "hydralisk": 8, "viper": 1},
            {"tempest": 3, "carrier": 3, "void-ray": 2},
            p1_upgs=["GroovedSpines", "MuscularAugments"],
            p1_energy={"viper": 125.0},
            category="capital-endgame",
            extra_patterns=["t3-capital-air-defense"],
            map_idx=4,
            desc="Cliff #5 (T3 Air 16.7% WR): Corruptor/Hydra/Viper committing decisively into Tempest/Carrier/VoidRay siege.",
        ),
        # 6. Liberator Defender Circles (LiberatorAG) (P1 = Protoss #2)
        _mineral_cliff(
            "cliff29-06-pvt-liberator-ag-mineral-circles",
            "Protoss",
            "Terran",
            "probe",
            {"stalker": 3},
            {"liberator": 3, "marine": 6},
            p1_upgs=["Blink"],
            p2_upgs=["AdvancedBallistics", "Stim"],
            p2_anchor_x=8.4,
            extra_patterns=["liberator-ag-circle-defense"],
            map_idx=5,
            desc="Cliff #6 (Liberator 20.0% WR): 16 Probes + 3 Blink Stalkers evacuating Liberator Defender circles and sniping 3 Liberators + Marines.",
        ),
        # 7. Cloaked Ghost Counter (Nuke EffectId 1 verified in w09-rust unit tests) (P1 = Zerg #3)
        _open_cliff(
            "cliff29-07-zvt-cloaked-ghost-counter",
            "Zerg",
            "Terran",
            {"zergling": 14, "baneling": 4, "hydralisk": 5, "ultralisk": 2, "overseer": 2},
            {"ghost": 6, "marine": 12, "marauder": 4, "medivac": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GroovedSpines", "ChitinousPlating"],
            p2_upgs=["PersonalCloaking", "Stim", "CombatShield"],
            p2_energy={"ghost": 125.0, "medivac": 100.0},
            p2_pre_cloaked=True,
            category="detection-snipe",
            extra_patterns=["cloaked-ghost-counter"],
            map_idx=6,
            desc="Cliff #7 (Ghost/Nuke 23.1%/28.6% WR): Overseer + Ling/Bane/Hydra/Ultra detecting and focusing 6 Cloaked Ghosts + Bio.",
        ),
        # 8. Breaking Planetary Fortress + Repairing SCVs (P1 = Zerg #4)
        _open_cliff(
            "cliff29-08-zvt-planetary-fortress-repair-breach",
            "Zerg",
            "Terran",
            {"roach": 10, "ravager": 6, "hydralisk": 4},
            {"siege-tank-sieged": 1, "marine": 6, "marauder": 3},
            p2_structs=[
                ["planetary-fortress", 1, 4.2, 0.0],
                ["scv", 5, 5.4, -1.6],
                ["missile-turret", 1, 5.8, 2.4],
            ],
            p1_upgs=["GlialReconstitution", "GroovedSpines"],
            p2_upgs=["Stim", "CombatShield"],
            category="kiting-concave",
            extra_patterns=["fortified-line", "pf-repair-breach"],
            map_idx=7,
            desc="Cliff #8 (Planetary Fortress 25.0% WR): 10 Roaches + 6 Ravagers + 4 Hydras focusing repairing SCVs and biling PF + Sieged Tank.",
        ),
        # 9. Infestor Fungal & Viper Abduct/Blinding Cloud Skirmish (P1 = Terran #3)
        _open_cliff(
            "cliff29-09-tvz-infestor-viper-caster-skirmish",
            "Terran",
            "Zerg",
            {"marine": 14, "marauder": 6, "ghost": 2, "medivac": 2, "viking-fighter": 2},
            {"roach": 10, "hydralisk": 8, "infestor": 3, "viper": 2},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["GlialReconstitution", "GroovedSpines", "MuscularAugments"],
            p1_energy={"ghost": 100.0, "medivac": 100.0},
            p2_energy={"infestor": 100.0, "viper": 125.0},
            category="spellcasters",
            extra_patterns=["infestor-viper-counter"],
            map_idx=8,
            desc="Cliff #9 (Infestor/Viper 28.0%/28.6% WR): Bio/Ghost/Viking focusing 3 Infestors & 2 Vipers while dodging Fungal/Cloud.",
        ),
        # 10. Warp Prism Zealot Drop + Oracle Stasis Ward Defense (P1 = Terran #4)
        _mineral_cliff(
            "cliff29-10-tvp-warp-prism-stasis-drop-defense",
            "Terran",
            "Protoss",
            "scv",
            {"marine": 6, "marauder": 2},
            {"stalker": 3},
            p1_structs=[["missile-turret", 1, 3.6, 2.2]],
            p2_extra=[["oracle-stasis-trap", 1, 6.2, -1.4], ["oracle-stasis-trap", 1, 6.2, 1.4]],
            p2_loaded_transports=[{"transport": "warp-prism", "dx": 7.6, "dy": 0.0, "cargo": [["zealot", 4]]}],
            p1_upgs=["Stim", "CombatShield"],
            p2_upgs=["Charge", "Blink"],
            p2_anchor_x=8.8,
            extra_patterns=["warp-prism-drop-defense", "stasis-ward-clear"],
            map_idx=9,
            desc="Cliff #10 (Warp Prism Drop 36.0% WR + Stasis Trap): SCVs + Bio/Turret prioritizing Warp Prism and clearing 2 Stasis Traps.",
        ),
        # 11. Shield Battery + Spine Crawler Wall + Burrowed Expansion Blocker (P1 = Protoss #3)
        _open_cliff(
            "cliff29-11-pvz-spine-wall-battery-burrow-breach",
            "Protoss",
            "Zerg",
            {"stalker": 3, "immortal": 2, "zealot": 4, "observer": 1},
            {"queen": 2, "roach": 12, "zergling-burrowed": 1},
            p1_structs=[["shield-battery", 1, -6.2, 2.0], ["pylon", 1, -6.2, 4.2]],
            p2_structs=[
                ["spine-crawler", 1, 4.2, -3.6],
                ["spine-crawler", 1, 4.2, -1.8],
                ["spine-crawler", 1, 4.2, 0.0],
                ["spine-crawler", 1, 4.2, 1.8],
                ["spine-crawler", 1, 4.2, 3.6],
                ["creep-tumor-burrowed", 1, 5.4, 0.0],
            ],
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["GlialReconstitution", "Burrow"],
            p1_energy={"shield-battery": 100.0},
            category="kiting-concave",
            extra_patterns=["fortified-line", "spine-wall-battery-breach", "burrow-blocker-clear"],
            map_idx=10,
            desc="Cliff #11 (Shield Battery 35.6% WR + Spine Wall 1,757 deaths + Burrow Blocker): Immortal/Stalker/Zealot/Observer breaching 5 Spines + 12 Roaches + Burrowed Ling.",
        ),
        # 12. Medivac Widow Mine + Bio Drop Mineral-Line Defense (P1 = Protoss #4)
        _mineral_cliff(
            "cliff29-12-pvt-medivac-widow-mine-drop-defense",
            "Protoss",
            "Terran",
            "probe",
            {"stalker": 3, "observer": 1},
            {},
            p2_extra=[["widow-mine-burrowed", 1, 5.6, -2.0], ["widow-mine-burrowed", 1, 5.6, 2.0]],
            p2_loaded_transports=[{"transport": "medivac", "dx": 8.0, "dy": 0.0, "cargo": [["marine", 6], ["marauder", 1]]}],
            p1_upgs=["Blink"],
            p2_upgs=["DrillingClaws", "Stim", "CombatShield"],
            extra_patterns=["widow-mine-drop-defense", "medivac-drop-defense"],
            map_idx=11,
            desc="Cliff #12 (Widow Mine 141w/695a kills + Medivac Drop 33.3% WR): Probes + 3 Blink Stalkers + Observer clearing 2 burrowed Mines + Medivac Bio drop.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"defend-cliffs-v2.9 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "defend-cliffs-v2.9",
        "splits_used": ["synthetic-dev"],
        "cliffs_covered": [
            "mutalisk_mineral_harass",
            "cloak_banshee_mineral_raid",
            "psi_storm_dodge_counter",
            "burrowed_lurker_contain",
            "t3_air_tempest_carrier",
            "liberator_ag_circles",
            "cloaked_ghost_counter",
            "planetary_fortress_repair",
            "infestor_viper_casters",
            "warp_prism_stasis_drop",
            "spine_wall_battery_burrow",
            "medivac_widow_mine_drop",
        ],
        "scenarios": scenarios,
    }


def build_pro_harass_v30_suite(maps_dir: Path) -> dict[str, Any]:
    """Build 12-drill leak-free W10 pro harass & endgame caster suite (4P/4T/4Z).

    Covers burrowed ling/tumor expansion denial, Baneling/Mine/Prism/Medivac drops,
    LiberatorAG mineral circles, Oracle Stasis/Pulsar harass, Sentry Hallucination
    soak, Cloaked Ghost zoning, Mutalisk harass, and endgame caster poke-and-pull.
    Zero train/test/RESERVED/HSC28 leakage and 100% Base75689 compatible.
    """
    arena_mod = load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _open_harass(
        sid: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p1_pre_cloaked: bool = False,
        p1_pre_armed_nuke: int = 0,
        p1_base_x: float = 3.95,
        category: str = "spellcasters",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = list(p1_structs or []) + build_concave_entries(
            p1_mob, side=1, base_x=p1_base_x, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = list(p2_structs or []) + build_concave_entries(
            p2_mob, side=2, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "pro-harass-v3.0",
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["pro-harass-v30", *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p1_pre_cloaked:
            sc["p1_pre_cloaked"] = True
        if p1_pre_armed_nuke > 0:
            sc["p1_pre_armed_nuke"] = int(p1_pre_armed_nuke)
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _runby_harass(
        sid: str,
        our_race: str,
        enemy_race: str,
        enemy_worker: str,
        p1_raid: dict[str, int],
        p2_def: dict[str, int],
        *,
        p1_loaded_transports: list[dict[str, Any]] | None = None,
        p2_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        pass_wkills: int = 4,
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = build_mineral_line_entries(p1_raid, anchor_x=10.6, depth_dir=1.0) if p1_raid else []
        p2_e = (
            [[enemy_worker, 16, -3.2, 0.0]]
            + list(p2_structs or [])
            + build_mineral_line_entries(p2_def, anchor_x=4.5, depth_dir=-1.0)
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "pro-harass-v3.0",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": pass_wkills,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["pro-harass-v30", "worker-runby", *(extra_patterns or [])],
        }
        if p1_loaded_transports:
            sc["p1_loaded_transports"] = p1_loaded_transports
        e1 = dict(caster_energy_map(p1_raid) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_def) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # 1. Burrowed Ling + Creep Tumor expansion denial (P1 = Zerg #1)
        _open_harass(
            "harass30-01-zvp-burrowed-ling-tumor-exp-denial",
            "Zerg",
            "Protoss",
            {"zergling": 10, "zergling-burrowed": 2, "roach": 5, "ravager": 3},
            {"stalker": 5, "zealot": 5, "observer": 1},
            p1_structs=[["creep-tumor-burrowed", 1, -2.5, 0.0]],
            p2_structs=[["nexus", 1, 9.6, 0.0]],
            p1_upgs=["Burrow", "MetabolicBoost", "GlialReconstitution"],
            p2_upgs=["Blink", "Charge"],
            category="burrow-micro",
            extra_patterns=["burrowed-exp-denial"],
            map_idx=0,
            desc="Pro Harass #1 (Burrow/Tumor Denial): Burrowed Zerglings + Creep Tumor + Roach/Ravager contesting Protoss expansion Nexus.",
        ),
        # 2. Baneling Overlord Drop Offense (P1 = Zerg #2)
        _runby_harass(
            "harass30-02-zvp-baneling-overlord-drop-offense",
            "Zerg",
            "Protoss",
            "probe",
            {"zergling": 6},
            {"stalker": 2, "zealot": 1},
            p1_loaded_transports=[{"transport": "overlord-transport", "dx": 9.2, "dy": 0.0, "cargo": [["baneling", 4]]}],
            p1_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p2_upgs=["Blink"],
            extra_patterns=["baneling-overlord-drop"],
            map_idx=1,
            desc="Pro Harass #2 (Baneling Drop): Overlord Transport loaded with 4 Banelings + 6 Speedlings hitting Protoss mineral line.",
        ),
        # 3. Medivac Widow Mine Drop Offense (P1 = Terran #1)
        _runby_harass(
            "harass30-03-tvp-medivac-widow-mine-drop-offense",
            "Terran",
            "Protoss",
            "probe",
            {},
            {"stalker": 2, "observer": 1},
            p1_loaded_transports=[{"transport": "medivac", "dx": 9.2, "dy": 0.0, "cargo": [["widow-mine", 2], ["marine", 4]]}],
            p1_upgs=["DrillingClaws", "Stim"],
            p2_upgs=["Blink"],
            extra_patterns=["widow-mine-drop"],
            map_idx=2,
            desc="Pro Harass #3 (Widow Mine Drop): Medivac dropping 2 Drilling-Claws Widow Mines + 4 Marines onto 16 Probes.",
        ),
        # 4. Warp Prism Zealot Drop Offense (P1 = Protoss #1)
        _runby_harass(
            "harass30-04-pvz-warp-prism-zealot-drop-offense",
            "Protoss",
            "Zerg",
            "drone",
            {"stalker": 2},
            {"queen": 2, "zergling": 10},
            p1_loaded_transports=[{"transport": "warp-prism", "dx": 9.2, "dy": 0.0, "cargo": [["zealot", 4]]}],
            p1_upgs=["Charge", "Blink"],
            p2_upgs=["MetabolicBoost"],
            extra_patterns=["warp-prism-drop"],
            map_idx=3,
            desc="Pro Harass #4 (Warp Prism Drop): Warp Prism dropping 4 Charge Zealots + 2 Blink Stalkers into Zerg mineral line.",
        ),
        # 5. Medivac Bio Drop Offense (P1 = Terran #2)
        _runby_harass(
            "harass30-05-tvz-medivac-bio-drop-offense",
            "Terran",
            "Zerg",
            "drone",
            {},
            {"queen": 2, "zergling": 8},
            p1_loaded_transports=[{"transport": "medivac", "dx": 9.4, "dy": 0.0, "cargo": [["marine", 8]]}],
            p1_upgs=["Stim", "CombatShield"],
            p2_upgs=["MetabolicBoost"],
            extra_patterns=["medivac-bio-drop"],
            map_idx=4,
            desc="Pro Harass #5 (Medivac Bio Drop): Boosted Medivac dropping 8 Stim Marines onto 16 Drones defended by 2 Queens + 8 Lings.",
        ),
        # 6. Liberator AG Mineral-Line Circles Offense (P1 = Terran #3)
        _runby_harass(
            "harass30-06-tvz-liberator-ag-mineral-offense",
            "Terran",
            "Zerg",
            "drone",
            {"liberator": 2, "hellion": 4},
            {"queen": 3, "zergling": 6},
            p1_upgs=["AdvancedBallistics", "InfernalPreigniter"],
            p2_upgs=["MetabolicBoost"],
            extra_patterns=["liberator-mineral-harass"],
            map_idx=5,
            desc="Pro Harass #6 (Liberator Mineral Circles): 2 Liberators + 4 Hellions zoning and shredding Zerg mineral line.",
        ),
        # 7. Oracle Stasis & Pulsar Beam Mineral Harass (P1 = Protoss #2)
        _runby_harass(
            "harass30-07-pvt-oracle-stasis-pulsar-harass",
            "Protoss",
            "Terran",
            "scv",
            {"oracle": 2, "stalker": 2},
            {"marine": 6, "marauder": 1},
            p2_structs=[["missile-turret", 1, 3.6, 2.2]],
            p1_upgs=["Blink"],
            p2_upgs=["Stim"],
            p1_energy={"oracle": 100.0},
            extra_patterns=["oracle-stasis-pulsar"],
            map_idx=6,
            desc="Pro Harass #7 (Oracle Stasis/Pulsar): 2 Oracles + 2 Blink Stalkers sniping SCVs and planting Stasis Wards.",
        ),
        # 8. Sentry Ground-Soak Hallucination & Force Field Concave (P1 = Protoss #3)
        _open_harass(
            "harass30-08-pvz-sentry-hallucination-soak-concave",
            "Protoss",
            "Zerg",
            {"stalker": 6, "immortal": 2, "zealot": 5},
            {"roach": 8, "ravager": 2, "hydralisk": 6},
            p1_structs=[
                ["sentry", 1, -4.9, -1.6],
                ["sentry", 1, -4.9, 0.0],
                ["sentry", 1, -4.9, 1.6],
            ],
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["GlialReconstitution", "GroovedSpines"],
            p1_energy={"sentry": 85.0},
            extra_patterns=["sentry-hallucination-soak"],
            map_idx=7,
            desc="Pro Harass #8 (Sentry Ground-Soak Hallucination/FF): 3 forward Sentries (85e, <=8.9t) + Immortal/Stalker/Zealot vs Roach/Ravager/Hydra.",
        ),
        # 9. Cloaked Ghost Armed-Nuke Zoning & EMP Fortified Expansion Breach (P1 = Terran #4)
        _open_harass(
            "harass30-09-tvp-ghost-nuke-zone-and-emp",
            "Terran",
            "Protoss",
            {"marine": 10, "marauder": 4, "medivac": 2},
            {"stalker": 5, "zealot": 4, "high-templar": 2, "archon": 1, "observer": 2},
            p1_structs=[
                ["ghost", 1, -4.0, -1.65],
                ["ghost", 1, -4.0, -0.55],
                ["ghost", 1, -4.0, 0.55],
                ["ghost", 1, -4.0, 1.65],
            ],
            p2_structs=[
                ["nexus", 1, 7.8, 0.0],
                ["photon-cannon", 1, 5.4, -2.6],
                ["photon-cannon", 1, 5.4, 2.6],
                ["shield-battery", 1, 6.4, 0.0],
                ["pylon", 1, 9.2, 3.4],
            ],
            p1_upgs=["PersonalCloaking", "Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Blink", "Charge", "PsiStorm"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 100.0, "shield-battery": 100.0},
            p1_pre_cloaked=True,
            p1_pre_armed_nuke=2,
            p1_base_x=5.6,
            extra_patterns=["fortified-line", "ghost-nuke-emp-zone"],
            map_idx=8,
            desc="Pro Harass #9 (Ghost Armed-Nuke Zone/EMP): 4 Cloaked Ghosts with 2 armed home Ghost Academy Nukes + Bio/Medivac breaching fortified Protoss Nexus.",
        ),
        # 10. Endgame Viper + Infestor Poke-and-Pull (P1 = Zerg #3)
        _open_harass(
            "harass30-10-zvt-endgame-viper-infestor-poke-pull",
            "Zerg",
            "Terran",
            {"viper": 3, "infestor": 2, "hydralisk": 8, "corruptor": 4, "roach": 4},
            {"siege-tank-sieged": 3, "liberator": 2, "thor": 2, "marine": 12, "medivac": 2, "ghost": 2},
            p1_upgs=["GroovedSpines", "MuscularAugments", "GlialReconstitution"],
            p2_upgs=["Stim", "CombatShield", "AdvancedBallistics"],
            p1_energy={"viper": 150.0, "infestor": 100.0},
            p2_energy={"ghost": 100.0, "medivac": 100.0},
            extra_patterns=["endgame-caster-poke-pull"],
            map_idx=9,
            desc="Pro Harass #10 (Endgame Viper/Infestor Poke-Pull): Vipers abducting Tanks/Thors + Infestor Fungal vs Terran Mech/Ghost.",
        ),
        # 11. Endgame HT + Disruptor + Warp Prism Poke-and-Pull (P1 = Protoss #4)
        _open_harass(
            "harass30-11-pvt-endgame-ht-disruptor-prism-poke-pull",
            "Protoss",
            "Terran",
            {"high-templar": 2, "disruptor": 2, "warp-prism": 1, "stalker": 6, "zealot": 6, "colossus": 1},
            {"marine": 16, "marauder": 8, "ghost": 3, "medivac": 2, "viking-fighter": 2},
            p1_upgs=["Blink", "Charge", "PsiStorm", "ThermalLance"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p1_energy={"high-templar": 100.0},
            p2_energy={"ghost": 100.0, "medivac": 100.0},
            extra_patterns=["endgame-caster-poke-pull"],
            map_idx=10,
            desc="Pro Harass #11 (Endgame HT/Disruptor/Prism Poke-Pull): HT Storm + Disruptor Nova + Prism pickup vs Bio/Ghost/Viking.",
        ),
        # 12. Mutalisk + Speedling Mineral-Line Harass (P1 = Zerg #4)
        _runby_harass(
            "harass30-12-zvp-muta-ling-mineral-harass",
            "Zerg",
            "Protoss",
            "probe",
            {"mutalisk": 6, "zergling": 8},
            {"stalker": 3},
            p2_structs=[["photon-cannon", 1, 3.6, -2.0], ["shield-battery", 1, 3.6, 2.0], ["pylon", 1, 3.6, 4.2]],
            p1_upgs=["MetabolicBoost"],
            p2_upgs=["Blink"],
            p2_energy={"shield-battery": 100.0},
            extra_patterns=["mutalisk-harass"],
            map_idx=11,
            desc="Pro Harass #12 (Mutalisk Harass): 6 Mutalisks + 8 Speedlings darting around Stalkers/Cannon to wipe Probes.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"pro-harass-v3.0 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "pro-harass-v3.0",
        "splits_used": ["synthetic-dev"],
        "tactics_covered": [
            "burrowed_ling_tumor_exp_denial",
            "baneling_overlord_drop",
            "medivac_widow_mine_drop",
            "warp_prism_zealot_drop",
            "medivac_bio_drop",
            "liberator_ag_mineral_circles",
            "oracle_stasis_pulsar_harass",
            "sentry_hallucination_soak",
            "ghost_nuke_emp_zoning",
            "endgame_viper_infestor_poke_pull",
            "endgame_ht_disruptor_prism_poke_pull",
            "mutalisk_ling_mineral_harass",
        ],
        "scenarios": scenarios,
    }


def build_shortfalls_v31_suite(
    maps_dir: Path,
    arena_mod: Any | None = None,
) -> dict[str, Any]:
    """Build leak-free 12-drill (4P/4T/4Z) W11-v3.1 shortfall suite across 4 buckets.

    Covers T3 Air Attrition (3), Siege/Fortified Breach (3), Stealth/Standoff
    Draw-Breaking (3), and Active Recon, Fog Vision & Expansion-Blocker Clearing (3).
    100% synthetic (0 pro/test/RESERVED/HSC28 origins) and Base75689-compatible (0 Ravens).
    """
    arena_mod = arena_mod or load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _sf_drill(
        sid: str,
        bucket: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_structs: list[list[Any]] | None = None,
        p2_loaded_transports: list[dict[str, Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p2_pre_cloaked: bool = False,
        category: str = "spellcasters",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = list(p1_structs or []) + build_concave_entries(
            p1_mob, side=1, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = list(p2_structs or []) + build_concave_entries(
            p2_mob, side=2, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "shortfalls-v3.1",
            "shortfall_bucket": bucket,
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1344,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["shortfalls-v31", bucket, *(extra_patterns or [])],
        }
        if p2_loaded_transports:
            sc["p2_loaded_transports"] = p2_loaded_transports
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p2_pre_cloaked:
            sc["p2_pre_cloaked"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # --- Bucket 1: T3 Air / Capital-Ship Attrition (1Z, 1T, 1P) ---
        _sf_drill(
            "sf31-01-zvp-t3-air-corruptor-hydra-viper",
            "t3_air_attrition",
            "Zerg",
            "Protoss",
            {"corruptor": 8, "hydralisk": 8, "viper": 2, "queen": 2},
            {"carrier": 3, "tempest": 3, "high-templar": 2, "stalker": 4},
            p1_upgs=["GroovedSpines", "MuscularAugments"],
            p2_upgs=["PsiStorm", "Blink"],
            p1_energy={"viper": 150.0, "queen": 100.0},
            p2_energy={"high-templar": 100.0},
            category="capital-endgame",
            extra_patterns=["t3-air-attrition"],
            map_idx=0,
            desc="Shortfall #1 (ZvP T3 Air): Corruptors + Hydralisks + Vipers (Abduct/Parasitic Bomb) vs Carrier/Tempest/HT.",
        ),
        _sf_drill(
            "sf31-02-tvp-t3-air-viking-ghost-bio",
            "t3_air_attrition",
            "Terran",
            "Protoss",
            {"viking-fighter": 7, "ghost": 3, "marine": 4, "marauder": 4, "medivac": 2},
            {"carrier": 3, "tempest": 2, "high-templar": 2, "stalker": 3, "zealot": 2},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["PsiStorm", "Blink", "Charge"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 100.0},
            category="capital-endgame",
            extra_patterns=["t3-air-attrition"],
            map_idx=1,
            desc="Shortfall #2 (TvP T3 Air): Vikings + Ghost EMP + Bio/Medivac kiting Carrier/Tempest/HT.",
        ),
        _sf_drill(
            "sf31-03-pvt-t3-air-stalker-tempest-oracle",
            "t3_air_attrition",
            "Protoss",
            "Terran",
            {"tempest": 4, "stalker": 8, "oracle": 2, "high-templar": 2},
            {"battlecruiser": 3, "viking-fighter": 6, "marine": 8, "medivac": 1},
            p1_upgs=["Blink", "PsiStorm"],
            p2_upgs=["Stim", "CombatShield"],
            p1_energy={"oracle": 100.0, "high-templar": 100.0},
            p2_energy={"medivac": 100.0},
            category="capital-endgame",
            extra_patterns=["t3-air-attrition"],
            map_idx=2,
            desc="Shortfall #3 (PvT T3 Air): Tempests + Blink Stalkers + Oracle Revelation/HT vs Battlecruiser/Viking.",
        ),
        # --- Bucket 2: Siege / Fortified Breach & Draw-Breaking (1Z, 1T, 1P) ---
        _sf_drill(
            "sf31-04-zvt-pf-tank-viper-ravager-breach",
            "siege_fortified_breach",
            "Zerg",
            "Terran",
            {"ravager": 5, "roach": 8, "viper": 2, "zergling": 10, "lurker-mp": 2, "overseer": 1},
            {"siege-tank-sieged": 3, "marine": 10, "liberator": 1},
            p2_structs=[
                ["planetary-fortress", 1, 7.6, 0.0],
                ["missile-turret", 1, 6.2, 3.2],
                ["scv", 6, 9.6, 0.0],
            ],
            p1_upgs=["GlialReconstitution", "MetabolicBoost", "LurkerRange", "AdaptiveTalons"],
            p2_upgs=["Stim", "CombatShield", "AdvancedBallistics"],
            p1_energy={"viper": 150.0},
            category="kiting-concave",
            extra_patterns=["fortified-line", "siege-breach"],
            map_idx=3,
            desc="Shortfall #4 (ZvT PF+Tank Breach): Ravagers + Vipers + Lurkers breaking repaired Planetary Fortress + Sieged Tanks.",
        ),
        _sf_drill(
            "sf31-05-tvz-scan-tank-lib-lurker-breach",
            "siege_fortified_breach",
            "Terran",
            "Zerg",
            {"siege-tank": 3, "liberator": 2, "marine": 12, "marauder": 4, "medivac": 2},
            {"lurker-mp-burrowed": 4, "hydralisk": 6, "roach": 6, "ravager": 2, "overseer": 1},
            p1_structs=[["orbital-command", 1, -10.0, 0.0]],
            p2_structs=[
                ["spine-crawler", 1, 6.6, 2.4],
                ["creep-tumor-burrowed", 1, 5.2, 0.0],
            ],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells", "AdvancedBallistics"],
            p2_upgs=["LurkerRange", "AdaptiveTalons", "GroovedSpines", "GlialReconstitution"],
            p1_energy={"orbital-command": 150.0, "medivac": 100.0},
            category="kiting-concave",
            extra_patterns=["fortified-line", "siege-breach", "orbital-scan-breach"],
            map_idx=4,
            desc="Shortfall #5 (TvZ Scan+Tank/Lib Breach): Orbital Scan (150e) + Tanks + Liberators breaching burrowed Lurker contain.",
        ),
        _sf_drill(
            "sf31-06-pvt-breach-tank-viking-siege",
            "siege_fortified_breach",
            "Protoss",
            "Terran",
            {"immortal": 3, "stalker": 8, "zealot": 8, "warp-prism": 1, "observer": 1, "colossus": 1},
            {"siege-tank-sieged": 3, "viking-fighter": 2, "marauder": 4, "marine": 10, "medivac": 1},
            p2_loaded_transports=[{"transport": "bunker", "dx": 5.4, "dy": -1.8, "cargo": [["marine", 4]]}],
            p1_upgs=["Blink", "Charge", "ThermalLance"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_energy={"medivac": 100.0},
            category="kiting-concave",
            extra_patterns=["fortified-line", "siege-breach"],
            map_idx=5,
            desc="Shortfall #6 (PvT Tank/Bunker Siege Breach): Charge Zealots + Immortals + Blink Stalkers + Colossus/Prism breaking Tank/Bunker line.",
        ),
        # --- Bucket 3: Stealth / Standoff Draw-Breaking (1Z, 1T, 1P) ---
        _sf_drill(
            "sf31-07-zvt-overseer-ling-bane-cloaked-ghost",
            "stealth_standoff_break",
            "Zerg",
            "Terran",
            {"overseer": 2, "zergling": 16, "baneling": 6, "hydralisk": 8, "roach": 4},
            {"ghost": 4, "marine": 10, "marauder": 4, "medivac": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GroovedSpines", "GlialReconstitution"],
            p2_upgs=["PersonalCloaking", "Stim", "CombatShield", "ConcussiveShells"],
            p2_energy={"ghost": 125.0, "medivac": 100.0},
            p2_pre_cloaked=True,
            category="detection-snipe",
            extra_patterns=["stealth-standoff-break"],
            map_idx=6,
            desc="Shortfall #7 (ZvT Cloaked Ghost Break): 2 Overseers + Ling/Bane/Hydra breaking cloaked Ghost + Bio standoff.",
        ),
        _sf_drill(
            "sf31-08-pvz-break-sentry-ravager-standoff",
            "stealth_standoff_break",
            "Protoss",
            "Zerg",
            {"sentry": 3, "immortal": 3, "stalker": 6, "zealot": 6, "high-templar": 2},
            {"roach": 10, "ravager": 4, "hydralisk": 8, "baneling": 4},
            p1_upgs=["Blink", "Charge", "PsiStorm"],
            p2_upgs=["GlialReconstitution", "GroovedSpines", "CentrifugalHooks"],
            p1_energy={"sentry": 100.0, "high-templar": 100.0},
            category="spellcasters",
            extra_patterns=["standoff-draw-break"],
            map_idx=7,
            desc="Shortfall #8 (PvZ Standoff Break): Sentries (100e) + Immortals + HT Storm breaking Roach/Ravager/Hydra standoff.",
        ),
        _sf_drill(
            "sf31-09-tvp-scan-bio-dt-ht-breach",
            "stealth_standoff_break",
            "Terran",
            "Protoss",
            {"ghost": 3, "marine": 14, "marauder": 6, "medivac": 2},
            {"dark-templar": 4, "high-templar": 2, "stalker": 6, "zealot": 4, "observer": 1},
            p1_structs=[["orbital-command", 1, -9.6, 0.0]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Blink", "Charge", "PsiStorm"],
            p1_energy={"orbital-command": 150.0, "ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 100.0},
            category="detection-snipe",
            extra_patterns=["stealth-standoff-break", "orbital-scan-breach"],
            map_idx=8,
            desc="Shortfall #9 (TvP Scan+Ghost vs DT/HT): Orbital Scan (150e, no Raven) + Ghost EMP + Bio breaking DT/HT standoff.",
        ),
        # --- Bucket 4: Active Recon, Fog Vision & Expansion-Blocker Clearing (1T, 1Z, 1P) ---
        _sf_drill(
            "sf31-10-tvp-orbital-scan-sensor-exp-blocker",
            "active_recon_and_exp_blocker",
            "Terran",
            "Protoss",
            {"marine": 10, "marauder": 4, "siege-tank": 2, "medivac": 1},
            {"dark-templar": 2, "stalker": 6, "zealot": 4, "oracle": 1, "observer": 1},
            p1_structs=[
                ["orbital-command", 1, -9.8, 0.0],
                ["sensor-tower", 1, -8.6, 4.4],
            ],
            p2_structs=[["oracle-stasis-trap", 1, 3.8, -1.5]],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["Blink", "Charge"],
            p1_energy={"orbital-command": 150.0, "medivac": 100.0},
            p2_energy={"oracle": 100.0},
            category="detection-snipe",
            extra_patterns=["active-recon", "exp-blocker-clear", "orbital-scan-recon"],
            map_idx=9,
            desc="Shortfall #10 (TvP Active Recon + StasisTrap Clear): Orbital Scan (150e) + Sensor Tower spotting & clearing Oracle Stasis Trap + DT blocker.",
        ),
        _sf_drill(
            "sf31-11-zvt-overseer-changeling-exp-block-recon",
            "active_recon_and_exp_blocker",
            "Zerg",
            "Terran",
            {"overseer": 2, "zergling": 12, "roach": 8, "ravager": 3},
            {"widow-mine-burrowed": 3, "marine": 10, "marauder": 4, "siege-tank": 2, "medivac": 1},
            p1_structs=[["overlord", 1, -8.2, 4.8]],
            p1_upgs=["MetabolicBoost", "GlialReconstitution"],
            p2_upgs=["DrillingClaws", "Stim", "CombatShield"],
            p1_energy={"overseer": 100.0},
            p2_energy={"medivac": 100.0},
            category="detection-snipe",
            extra_patterns=["active-recon", "exp-blocker-clear", "changeling-recon"],
            map_idx=10,
            desc="Shortfall #11 (ZvT Active Recon + Mine Blocker Clear): Overseers (100e Changeling) + perimeter Overlord + Ravager/Roach clearing burrowed Widow Mines.",
        ),
        _sf_drill(
            "sf31-12-pvz-sentry-hallucinate-obs-exp-block-recon",
            "active_recon_and_exp_blocker",
            "Protoss",
            "Zerg",
            {"sentry": 2, "observer": 2, "stalker": 8, "immortal": 2, "zealot": 4},
            {"zergling-burrowed": 3, "zergling": 8, "roach": 6, "hydralisk": 6, "ravager": 3, "overseer": 1},
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["Burrow", "MetabolicBoost", "GlialReconstitution", "GroovedSpines"],
            p1_energy={"sentry": 125.0},
            category="detection-snipe",
            extra_patterns=["active-recon", "exp-blocker-clear", "hallucinate-recon"],
            map_idx=11,
            desc="Shortfall #12 (PvZ Active Recon + Burrowed Ling Blocker Clear): Sentries (125e Hallucinate Phoenix) + Observers clearing burrowed Zergling expansion blockers.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"shortfalls-v3.1 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "shortfalls-v3.1",
        "splits_used": ["synthetic-dev"],
        "buckets_covered": [
            "t3_air_attrition",
            "siege_fortified_breach",
            "stealth_standoff_break",
            "active_recon_and_exp_blocker",
        ],
        "scenarios": scenarios,
    }


def build_endgame_ladder_v29_config() -> dict[str, Any]:
    """Build 6-game (2P/2T/2Z) 25-minute (33,600L) macro/endgame ladder probe config."""
    matches = [
        {"bot": "Mothman-P", "opponent": "PolyMorph", "map": "PylonAIE_v4", "random_seed": 7901},
        {"bot": "Mothman-P", "opponent": "QueenBot", "map": "TorchesAIE_v4", "random_seed": 7902},
        {"bot": "Mothman-T", "opponent": "PolyMorph", "map": "IncorporealAIE_v4", "random_seed": 7903},
        {"bot": "Mothman-T", "opponent": "puck", "map": "LeyLinesAIE_v3", "random_seed": 7904},
        {"bot": "Mothman-Z", "opponent": "QueenBot", "map": "MagannathaAIE_v2", "random_seed": 7905},
        {"bot": "Mothman-Z", "opponent": "puck", "map": "PersephoneAIE_v4", "random_seed": 7906},
    ]
    return {
        "schema_version": 1,
        "suite_name": "endgame-ladder-v2.9",
        "max_game_loops": 33600,
        "max_game_minutes": 25.0,
        "matches": matches,
        "tracked_endgame_metrics": [
            "remax_latency_sec_after_big_trade",
            "army_supply_at_15m_20m",
            "worker_count_at_15m_20m",
            "late_static_defense_count",
            "t3_tech_units_reached",
            "max_minerals_bank_after_15m",
            "upgrades_completed_non_cosmetic",
        ],
    }


def build_hazard_train_v33_suite(
    maps_dir: Path,
    arena_mod: Any | None = None,
) -> dict[str, Any]:
    """Build 18 dedicated synthetic train-only hazard & Z/P skirmish drills for W13 Stage-2.

    100% synthetic (source="synthetic-hazard-train-v3.3", 0 pro/val/test/RESERVED/HSC28 origins)
    and disjoint from every Gate B/C/E evaluation suite. Maximizes live ground-hazard density
    (PsiStorm, CorrosiveBile, PurificationNova, LiberatorAG, LurkerSpines, FungalGrowth,
    BlindingCloud, ParasiticBomb, TacNukeStrike, WidowMine, StasisTrap, ForceField, KD8Charge)
    plus Zerg & Protoss short-fight and mineral-defense trades.
    """
    arena_mod = arena_mod or load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _ht_open(
        sid: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        p1_pre_armed_nuke: int = 0,
        category: str = "spellcasters",
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = build_concave_entries(
            p1_mob, side=1, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = build_concave_entries(
            p2_mob, side=2, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "synthetic-hazard-train-v3.3",
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["hazard-train-v33", *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if p1_pre_armed_nuke > 0:
            sc["p1_pre_armed_nuke"] = int(p1_pre_armed_nuke)
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    def _ht_mindef(
        sid: str,
        our_race: str,
        enemy_race: str,
        our_worker: str,
        p1_def: dict[str, int],
        p2_raid: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_loaded_transports: list[dict[str, Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        extra_patterns: list[str] | None = None,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = (
            [[our_worker, 16, -3.2, 0.0]]
            + list(p1_structs or [])
            + build_mineral_line_entries(p1_def, anchor_x=4.5, depth_dir=-1.0)
        )
        p2_e = build_mineral_line_entries(p2_raid, anchor_x=11.6, depth_dir=1.0) if p2_raid else []
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "synthetic-hazard-train-v3.3",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_workers_lost_max": 5,
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1120,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["hazard-train-v33", "mineral-defense", *(extra_patterns or [])],
        }
        if p2_loaded_transports:
            sc["p2_loaded_transports"] = p2_loaded_transports
        e1 = dict(caster_energy_map(p1_def) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_raid) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # 1-4: PsiStorm / EMP / PurificationNova / ForceField hazards
        _ht_open(
            "ht33-01-zvp-hydra-ling-bane-vs-ht-storm-immortal",
            "Zerg",
            "Protoss",
            {"hydralisk": 8, "zergling": 12, "baneling": 6, "roach": 6},
            {"high-templar": 3, "immortal": 2, "stalker": 4, "zealot": 5},
            p1_upgs=["GroovedSpines", "MuscularAugments", "MetabolicBoost", "CentrifugalHooks", "GlialReconstitution"],
            p2_upgs=["PsiStorm", "Blink", "Charge"],
            p2_energy={"high-templar": 125.0},
            extra_patterns=["psistorm-dodge"],
            map_idx=0,
            desc="Hazard Train #1 (ZvP PsiStorm Dodge): Ling/Bane/Hydra/Roach vs 3 High Templar + Immortal/Stalker/Zealot.",
        ),
        _ht_open(
            "ht33-02-tvp-bio-ghost-vs-ht-storm-colossus",
            "Terran",
            "Protoss",
            {"ghost": 3, "marine": 12, "marauder": 6, "medivac": 2},
            {"high-templar": 3, "colossus": 2, "stalker": 4, "zealot": 4},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["PsiStorm", "ThermalLance", "Blink", "Charge"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 125.0},
            extra_patterns=["psistorm-emp"],
            map_idx=1,
            desc="Hazard Train #2 (TvP Storm+EMP): Bio/Ghost/Medivac vs 3 High Templar + 2 Colossi.",
        ),
        _ht_open(
            "ht33-03-pvz-blink-stalker-ht-vs-roach-ravager-bile",
            "Protoss",
            "Zerg",
            {"high-templar": 2, "stalker": 8, "immortal": 2, "zealot": 4},
            {"ravager": 5, "roach": 10, "hydralisk": 6},
            p1_upgs=["PsiStorm", "Blink", "Charge"],
            p2_upgs=["GlialReconstitution", "GroovedSpines"],
            p1_energy={"high-templar": 125.0},
            extra_patterns=["psistorm-bile"],
            map_idx=2,
            desc="Hazard Train #3 (PvZ Storm vs Bile): Blink Stalker/HT/Immortal vs 5 Ravagers + Roach/Hydra.",
        ),
        _ht_open(
            "ht33-04-pvp-sentry-stalker-disruptor-nova-clash",
            "Protoss",
            "Protoss",
            {"disruptor": 2, "sentry": 2, "stalker": 8, "immortal": 1},
            {"disruptor": 2, "sentry": 2, "stalker": 8, "zealot": 4},
            p1_upgs=["Blink"],
            p2_upgs=["Blink", "Charge"],
            p1_energy={"sentry": 100.0},
            p2_energy={"sentry": 100.0},
            extra_patterns=["disruptor-nova-forcefield"],
            map_idx=3,
            desc="Hazard Train #4 (PvP Disruptor Nova + ForceField): Mirror Disruptor/Sentry/Blink Stalker clash.",
        ),
        # 5-8: CorrosiveBile / LurkerSpines / BlindingCloud / FungalGrowth / ParasiticBomb
        _ht_open(
            "ht33-05-zvz-roach-ravager-bile-dodge-skirmish",
            "Zerg",
            "Zerg",
            {"ravager": 5, "roach": 10, "zergling": 8},
            {"ravager": 5, "roach": 10, "zergling": 8},
            p1_upgs=["GlialReconstitution", "MetabolicBoost"],
            p2_upgs=["GlialReconstitution", "MetabolicBoost"],
            extra_patterns=["corrosive-bile-dodge"],
            map_idx=4,
            desc="Hazard Train #5 (ZvZ Corrosive Bile Dodge): 5v5 Ravager + Roach/Ling mirror with dense Bile circles.",
        ),
        _ht_open(
            "ht33-06-pvz-immortal-zealot-archon-vs-lurker-hydra-viper",
            "Protoss",
            "Zerg",
            {"immortal": 3, "archon": 2, "stalker": 6, "zealot": 4, "observer": 2},
            {"lurker-mp-burrowed": 4, "viper": 2, "hydralisk": 8, "roach": 4},
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["LurkerRange", "AdaptiveTalons", "GroovedSpines", "GlialReconstitution"],
            p2_energy={"viper": 150.0},
            category="detection-snipe",
            extra_patterns=["lurker-blinding-cloud"],
            map_idx=5,
            desc="Hazard Train #6 (PvZ Lurker + BlindingCloud): Immortal/Archon/Stalker/Obs vs 4 Lurkers + 2 Vipers.",
        ),
        _ht_open(
            "ht33-07-zvt-ling-bane-hydra-infestor-vs-bio-tank-lib",
            "Zerg",
            "Terran",
            {"infestor": 2, "hydralisk": 8, "baneling": 6, "zergling": 14, "ravager": 3},
            {"siege-tank-sieged": 3, "liberator": 2, "marine": 12, "marauder": 4, "medivac": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GroovedSpines"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells", "AdvancedBallistics"],
            p1_energy={"infestor": 125.0},
            p2_energy={"medivac": 100.0},
            extra_patterns=["fungal-liberator-tank"],
            map_idx=6,
            desc="Hazard Train #7 (ZvT Fungal + LiberatorAG): Infestor/Ling/Bane/Hydra/Ravager vs Bio/Tank/Liberator.",
        ),
        _ht_open(
            "ht33-08-zvp-corruptor-viper-hydra-vs-carrier-tempest-ht",
            "Zerg",
            "Protoss",
            {"corruptor": 7, "viper": 2, "hydralisk": 8, "queen": 2},
            {"carrier": 3, "tempest": 2, "high-templar": 2, "stalker": 4},
            p1_upgs=["GroovedSpines", "MuscularAugments"],
            p2_upgs=["PsiStorm", "Blink"],
            p1_energy={"viper": 150.0, "queen": 100.0},
            p2_energy={"high-templar": 125.0},
            category="capital-endgame",
            extra_patterns=["parasitic-bomb-storm-air"],
            map_idx=7,
            desc="Hazard Train #8 (ZvP ParasiticBomb + Storm Air): Corruptor/Viper/Hydra vs Carrier/Tempest/HT.",
        ),
        # 9-12: Disruptor / Oracle Stasis / WidowMine / LiberatorAG / Ghost Nuke
        _ht_open(
            "ht33-09-pvz-stalker-disruptor-oracle-vs-ling-bane-ravager",
            "Protoss",
            "Zerg",
            {"disruptor": 2, "oracle": 2, "stalker": 8, "zealot": 4},
            {"ravager": 4, "roach": 8, "baneling": 6, "hydralisk": 6},
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["GlialReconstitution", "CentrifugalHooks", "GroovedSpines"],
            p1_energy={"oracle": 100.0},
            extra_patterns=["nova-stasis-bile"],
            map_idx=8,
            desc="Hazard Train #9 (PvZ Nova + Stasis + Bile): Disruptor/Oracle/Stalker vs Ravager/Roach/Bane/Hydra.",
        ),
        _ht_open(
            "ht33-10-tvz-bio-mine-lib-vs-ling-bane-muta",
            "Terran",
            "Zerg",
            {"widow-mine-burrowed": 3, "liberator": 2, "marine": 14, "marauder": 4, "medivac": 2},
            {"mutalisk": 5, "baneling": 6, "zergling": 16, "hydralisk": 4, "overseer": 2},
            p1_upgs=["DrillingClaws", "Stim", "CombatShield", "AdvancedBallistics"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks", "GroovedSpines"],
            p1_energy={"medivac": 100.0},
            category="detection-snipe",
            extra_patterns=["mine-liberator-muta"],
            map_idx=9,
            desc="Hazard Train #10 (TvZ Mine + LiberatorAG): Bio/3 Burrowed Mines/2 Libs vs Muta/Ling/Bane/Overseer.",
        ),
        _ht_open(
            "ht33-11-pvt-stalker-zealot-prism-vs-bio-mine-lib-tank",
            "Protoss",
            "Terran",
            {"stalker": 8, "zealot": 6, "immortal": 2, "warp-prism": 1, "observer": 2},
            {"widow-mine-burrowed": 3, "liberator": 2, "siege-tank-sieged": 2, "marine": 12, "marauder": 4, "medivac": 2},
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["DrillingClaws", "Stim", "CombatShield", "AdvancedBallistics"],
            p2_energy={"medivac": 100.0},
            category="detection-snipe",
            extra_patterns=["mine-lib-tank-dodge"],
            map_idx=10,
            desc="Hazard Train #11 (PvT Mine/Lib/Tank Dodge): Stalker/Zealot/Immortal/Obs vs Burrowed Mines + Libs + Tanks.",
        ),
        _ht_open(
            "ht33-12-tvp-ghost-nuke-bio-vs-stalker-ht-archon",
            "Terran",
            "Protoss",
            {"ghost": 3, "marine": 12, "marauder": 6, "medivac": 2},
            {"high-templar": 2, "archon": 2, "stalker": 6, "zealot": 4, "observer": 1},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["PsiStorm", "Blink", "Charge"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 125.0},
            p1_pre_armed_nuke=2,
            extra_patterns=["nuke-emp-storm"],
            map_idx=11,
            desc="Hazard Train #12 (TvP Armed Nuke + EMP + Storm): 3 Ghosts with 2 armed Nukes + Bio vs HT/Archon/Stalker.",
        ),
        # 13-18: Zerg & Protoss Mineral-Defense & Short-Skirmish Trade Lift (3Z, 3P)
        _ht_mindef(
            "ht33-13-zvt-mineral-def-queens-lings-vs-hellion-reaper",
            "Zerg",
            "Terran",
            "drone",
            {"queen": 2, "zergling": 12},
            {"hellion": 4, "reaper": 3},
            p1_upgs=["MetabolicBoost"],
            p1_energy={"queen": 75.0},
            extra_patterns=["kd8-hellion-reaper-def"],
            map_idx=0,
            desc="Hazard Train #13 (ZvT Mineral Defense): 2 Queens + 12 Speedlings defending Drones vs 4 Hellions + 3 Reapers (KD8).",
        ),
        _ht_mindef(
            "ht33-14-zvp-mineral-def-queens-roaches-vs-adept-oracle",
            "Zerg",
            "Protoss",
            "drone",
            {"queen": 3, "roach": 4},
            {"adept": 4, "oracle": 1},
            p1_upgs=["GlialReconstitution"],
            p2_upgs=["ResonatingGlaives"],
            p1_energy={"queen": 75.0},
            p2_energy={"oracle": 100.0},
            extra_patterns=["adept-oracle-def"],
            map_idx=1,
            desc="Hazard Train #14 (ZvP Mineral Defense): 3 Queens + 4 Roaches defending Drones vs 4 Glaive Adepts + Oracle.",
        ),
        _ht_mindef(
            "ht33-15-pvt-mineral-def-stalker-battery-vs-bio-mine-drop",
            "Protoss",
            "Terran",
            "probe",
            {"stalker": 4, "observer": 1},
            {"marine": 4},
            p1_structs=[["shield-battery", 1, 3.6, -2.0], ["pylon", 1, 3.6, -4.2]],
            p2_loaded_transports=[{"transport": "medivac", "dx": 9.2, "dy": 0.0, "cargo": [["widow-mine", 2], ["marine", 4]]}],
            p1_upgs=["Blink"],
            p2_upgs=["DrillingClaws", "Stim"],
            p1_energy={"shield-battery": 100.0},
            extra_patterns=["mine-drop-def"],
            map_idx=2,
            desc="Hazard Train #15 (PvT Mineral Defense): 4 Blink Stalkers + Battery + Obs defending Probes vs Mine/Bio Drop.",
        ),
        _ht_mindef(
            "ht33-16-pvz-mineral-def-stalker-zealot-battery-vs-ling-bane",
            "Protoss",
            "Zerg",
            "probe",
            {"stalker": 3, "zealot": 3},
            {"zergling": 14, "baneling": 6},
            p1_structs=[["shield-battery", 1, 3.6, 2.0], ["pylon", 1, 3.6, 4.2]],
            p1_upgs=["Blink", "Charge"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p1_energy={"shield-battery": 100.0},
            extra_patterns=["ling-bane-runby-def"],
            map_idx=3,
            desc="Hazard Train #16 (PvZ Mineral Defense): Stalker/Zealot/Battery defending Probes vs Ling/Bane runby.",
        ),
        _ht_open(
            "ht33-17-zvz-ling-bane-queen-short-skirmish",
            "Zerg",
            "Zerg",
            {"zergling": 18, "baneling": 6, "queen": 2},
            {"zergling": 18, "baneling": 6, "queen": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p2_upgs=["MetabolicBoost", "CentrifugalHooks"],
            p1_energy={"queen": 75.0},
            p2_energy={"queen": 75.0},
            category="kiting-concave",
            extra_patterns=["zerg-short-skirmish"],
            map_idx=4,
            desc="Hazard Train #17 (ZvZ Short Skirmish): 18 Ling + 6 Bane + 2 Queen mirror split & transfuse micro.",
        ),
        _ht_open(
            "ht33-18-pvp-blink-stalker-immortal-short-skirmish",
            "Protoss",
            "Protoss",
            {"stalker": 9, "immortal": 2},
            {"stalker": 9, "immortal": 2},
            p1_upgs=["Blink"],
            p2_upgs=["Blink"],
            category="stalker-blink",
            extra_patterns=["protoss-short-skirmish"],
            map_idx=5,
            desc="Hazard Train #18 (PvP Short Skirmish): 9 Blink Stalkers + 2 Immortals mirror focus-fire & wounded Blink.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"hazard-train-v3.3 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "hazard-train-v3.3",
        "splits_used": ["synthetic-train"],
        "scenarios": scenarios,
    }


def build_prod_gaps_v34_suite(
    maps_dir: Path,
    arena_mod: Any | None = None,
) -> dict[str, Any]:
    """Build 9 balanced (3T/3P/3Z, all 9 matchups) live-prod-gap tactics drills for W14-v3.4.

    Covers all 8 live AI Arena W12 loss & pro-composition gap archetypes (#5256031,
    #5256034, #5256038, #5256048/#5256072, #5256052, #5256068, plus PvZ and ZvP pro
    midgame composition gaps) and adds the ZvT Ling/Bane/Hydra pro midgame drill for
    exact 3T/3P/3Z symmetry across all 9 SC2 matchups. 100% synthetic (0 pro/test/HSC28
    origins).
    """
    arena_mod = arena_mod or load_arena_module()
    available_maps = discover_maps(maps_dir)

    def _pick_map(idx: int) -> str:
        return available_maps[idx % len(available_maps)]

    def _pg_drill(
        sid: str,
        archetype: str,
        our_race: str,
        enemy_race: str,
        p1_mob: dict[str, int],
        p2_mob: dict[str, int],
        *,
        p1_structs: list[list[Any]] | None = None,
        p2_structs: list[list[Any]] | None = None,
        p1_upgs: list[str] | None = None,
        p2_upgs: list[str] | None = None,
        p1_energy: dict[str, float] | None = None,
        p2_energy: dict[str, float] | None = None,
        category: str = "kiting-concave",
        extra_patterns: list[str] | None = None,
        allow_incompatible_base75689: bool = False,
        map_idx: int = 0,
        desc: str = "",
    ) -> dict[str, Any]:
        p1_e = list(p1_structs or []) + build_concave_entries(
            p1_mob, side=1, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        p2_e = list(p2_structs or []) + build_concave_entries(
            p2_mob, side=2, base_x=3.95, layer_step=1.7, row_step=1.15, spacing=1.1
        )
        sc: dict[str, Any] = {
            "id": sid,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "description": desc,
            "source": "prod-gaps-v3.4",
            "prod_gap_archetype": archetype,
            "tier": "canonical",
            "category": category,
            "terrain": "open",
            "scoring_mode": "combat",
            "map": _pick_map(map_idx),
            "duel_seed": _seed_for_id(sid),
            "max_loops": 1344,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": list(p1_upgs or []),
            "p2_upgrades": list(p2_upgs or []),
            "p1_units": p1_e,
            "p2_units": p2_e,
            "patterns": ["prod-gaps-v34", archetype, *(extra_patterns or [])],
        }
        e1 = dict(caster_energy_map(p1_mob) or {})
        e1.update(p1_energy or {})
        e2 = dict(caster_energy_map(p2_mob) or {})
        e2.update(p2_energy or {})
        if e1:
            sc["p1_energy"] = e1
        if e2:
            sc["p2_energy"] = e2
        if allow_incompatible_base75689:
            sc["allow_incompatible_base75689"] = True
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)
        return sc

    scenarios: list[dict[str, Any]] = [
        # 1. TvT vs mass Liberators + Siege Tanks (#5256031)
        _pg_drill(
            "pg34-01-tvt-viking-raven-bio-tank-vs-mass-lib-tank",
            "tvt_mass_liberator_tank",
            "Terran",
            "Terran",
            {"viking-fighter": 6, "raven": 2, "siege-tank": 2, "marine": 12, "medivac": 1},
            {"liberator": 5, "siege-tank-sieged": 3, "marine": 10, "viking-fighter": 2},
            p1_upgs=["Stim", "CombatShield"],
            p2_upgs=["Stim", "CombatShield", "AdvancedBallistics"],
            p1_energy={"raven": 125.0, "medivac": 100.0},
            category="spellcasters",
            extra_patterns=["fortified-line", "siege-breach", "raven-interference-matrix"],
            allow_incompatible_base75689=True,
            map_idx=0,
            desc="Prod Gap #1 (#5256031 TvT): Vikings + Raven Interference Matrix + Bio/Tank breaking mass Liberators + Sieged Tanks.",
        ),
        # 2. PvP vs Glaive Adept flood with defensive Shield Battery (#5256048 / #5256072)
        _pg_drill(
            "pg34-02-pvp-stalker-immortal-battery-vs-glaive-adepts",
            "pvp_glaive_adept_battery_hold",
            "Protoss",
            "Protoss",
            {"stalker": 8, "immortal": 2, "zealot": 4},
            {"adept": 15, "stalker": 4},
            p1_structs=[
                ["shield-battery", 1, -4.4, -2.0],
                ["shield-battery", 1, -4.4, 2.0],
                ["pylon", 1, -6.2, 0.0],
            ],
            p1_upgs=["Blink"],
            p2_upgs=["ResonatingGlaives", "Blink"],
            p1_energy={"shield-battery": 100.0},
            category="kiting-concave",
            extra_patterns=["shield-battery-hold", "glaive-adept-flood"],
            map_idx=1,
            desc="Prod Gap #2 (#5256048/#5256072 PvP): Blink Stalkers + Immortals + powered Shield Batteries holding mass Glaive Adepts.",
        ),
        # 3. PvT vs Stim Bio timing push with defensive Shield Battery (#5256052)
        _pg_drill(
            "pg34-03-pvt-blink-colossus-battery-vs-stim-bio-push",
            "pvt_stim_bio_battery_hold",
            "Protoss",
            "Terran",
            {"stalker": 8, "colossus": 2, "immortal": 1, "zealot": 4},
            {"marine": 16, "marauder": 8, "medivac": 3, "viking-fighter": 3, "siege-tank": 1},
            p1_structs=[
                ["shield-battery", 1, -5.2, -2.0],
                ["shield-battery", 1, -5.2, 2.0],
                ["pylon", 1, -7.0, 0.0],
            ],
            p1_upgs=["Blink", "ThermalLance", "Charge"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p1_energy={"shield-battery": 100.0},
            p2_energy={"medivac": 100.0},
            category="kiting-concave",
            extra_patterns=["shield-battery-hold", "stim-bio-timing"],
            map_idx=2,
            desc="Prod Gap #3 (#5256052 PvT): Blink Stalkers + Colossi + Immortal + powered Shield Batteries holding Stim Bio/Medivac push.",
        ),
        # 4. TvZ vs Swarm Host + Spine Crawler siege (#5256034)
        _pg_drill(
            "pg34-04-tvz-bio-tank-lib-ghost-vs-swarmhost-spines",
            "tvz_swarmhost_spine_breach",
            "Terran",
            "Zerg",
            {"siege-tank": 3, "liberator": 2, "ghost": 3, "marine": 10, "marauder": 4, "medivac": 2},
            {"swarm-host": 5, "hydralisk": 8, "roach": 6, "queen": 2},
            p2_structs=[
                ["spine-crawler", 1, 5.4, -2.6],
                ["spine-crawler", 1, 5.4, 0.0],
                ["spine-crawler", 1, 5.4, 2.6],
                ["spore-crawler", 1, 6.8, -1.8],
                ["creep-tumor-burrowed", 1, 5.8, 0.0],
            ],
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells", "AdvancedBallistics"],
            p2_upgs=["GroovedSpines", "MuscularAugments", "GlialReconstitution"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"queen": 100.0},
            category="spellcasters",
            extra_patterns=["fortified-line", "siege-breach", "swarmhost-locust-siege"],
            map_idx=3,
            desc="Prod Gap #4 (#5256034 TvZ): Bio/Tank/Liberator/Ghost breaking Swarm Host Locust waves and Spine Crawler wall.",
        ),
        # 5. ZvZ vs Swarm Host / Roach-Hydra + Spine wall (#5256068)
        _pg_drill(
            "pg34-05-zvz-roach-ravager-hydra-lurker-vs-swarmhost-spines",
            "zvz_swarmhost_spine_breach",
            "Zerg",
            "Zerg",
            {"ravager": 5, "lurker-mp": 3, "hydralisk": 7, "roach": 6, "overseer": 1},
            {"swarm-host": 4, "roach": 8, "hydralisk": 7, "ravager": 2, "overseer": 1},
            p2_structs=[
                ["spine-crawler", 1, 5.4, -2.5],
                ["spine-crawler", 1, 5.4, 0.0],
                ["spine-crawler", 1, 5.4, 2.5],
                ["creep-tumor-burrowed", 1, 5.8, 0.0],
            ],
            p1_upgs=["GlialReconstitution", "GroovedSpines", "MuscularAugments", "LurkerRange", "AdaptiveTalons"],
            p2_upgs=["GlialReconstitution", "GroovedSpines", "MuscularAugments"],
            category="kiting-concave",
            extra_patterns=["fortified-line", "siege-breach", "swarmhost-locust-siege"],
            map_idx=4,
            desc="Prod Gap #5 (#5256068 ZvZ): Roach/Ravager/Hydra/Lurker breaching fortified Swarm Host + Roach/Hydra + Spine wall.",
        ),
        # 6. TvP vs Colossus/Stalker with Marauder/Viking/Ghost (#5256038)
        _pg_drill(
            "pg34-06-tvp-marauder-viking-ghost-vs-colossus-stalker",
            "tvp_marauder_viking_ghost_vs_colossus",
            "Terran",
            "Protoss",
            {"marauder": 9, "viking-fighter": 5, "ghost": 3, "marine": 8, "medivac": 2},
            {"colossus": 3, "stalker": 7, "zealot": 5, "high-templar": 2, "warp-prism": 1, "observer": 1},
            p1_upgs=["Stim", "CombatShield", "ConcussiveShells"],
            p2_upgs=["ThermalLance", "Blink", "Charge", "PsiStorm"],
            p1_energy={"ghost": 125.0, "medivac": 100.0},
            p2_energy={"high-templar": 125.0},
            category="spellcasters",
            extra_patterns=["marauder-viking-ghost", "colossus-stalker-ht"],
            map_idx=5,
            desc="Prod Gap #6 (#5256038 TvP): Marauder/Viking/Ghost EMP + Medivac countering Colossus/Stalker/HT/Prism.",
        ),
        # 7. PvZ vs Roach/Hydra/Lurker with HT/Archon/Observer (pro PvZ midgame composition gap)
        _pg_drill(
            "pg34-07-pvz-ht-archon-immortal-obs-vs-roach-hydra-lurker",
            "pvz_ht_archon_obs_vs_lurker",
            "Protoss",
            "Zerg",
            {"high-templar": 3, "archon": 3, "immortal": 3, "stalker": 5, "zealot": 4, "observer": 2},
            {"lurker-mp-burrowed": 3, "hydralisk": 9, "roach": 6, "ravager": 4, "overseer": 1},
            p1_upgs=["PsiStorm", "Blink", "Charge"],
            p2_upgs=["LurkerRange", "AdaptiveTalons", "GroovedSpines", "MuscularAugments", "GlialReconstitution"],
            p1_energy={"high-templar": 125.0},
            category="detection-snipe",
            extra_patterns=["fortified-line", "ht-archon-lurker-breach"],
            map_idx=6,
            desc="Prod Gap #7 (PvZ Pro Midgame): High Templar Storm + Archons + Immortals + Observers breaking Roach/Hydra/Lurker.",
        ),
        # 8. ZvP vs Blink Stalker/Immortal with Ling/Bane/Ravager/Lurker (pro ZvP midgame composition gap)
        _pg_drill(
            "pg34-08-zvp-ling-bane-ravager-lurker-vs-blink-immortal",
            "zvp_ling_bane_lurker_vs_blink_immortal",
            "Zerg",
            "Protoss",
            {"zergling": 12, "baneling": 6, "ravager": 4, "lurker-mp": 3, "hydralisk": 5},
            {"stalker": 8, "immortal": 3, "zealot": 4, "sentry": 2, "observer": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "LurkerRange", "AdaptiveTalons", "GroovedSpines"],
            p2_upgs=["Blink", "Charge"],
            p2_energy={"sentry": 100.0},
            category="spellcasters",
            extra_patterns=["zvp-ling-bane-lurker", "blink-immortal-clash"],
            map_idx=7,
            desc="Prod Gap #8 (ZvP Pro Midgame): Ling/Bane/Ravager/Lurker/Hydra engaging Blink Stalker/Immortal/Sentry/Observer.",
        ),
        # 9. ZvT vs Bio/Tank/Mine with pro Ling/Bane/Hydra (completes 3T/3P/3Z and all 9 matchups)
        _pg_drill(
            "pg34-09-zvt-ling-bane-hydra-vs-bio-tank-medivac",
            "zvt_ling_bane_hydra_vs_bio_tank",
            "Zerg",
            "Terran",
            {"zergling": 12, "baneling": 7, "hydralisk": 9, "ravager": 3, "overseer": 1},
            {"siege-tank-sieged": 2, "marine": 12, "marauder": 4, "widow-mine-burrowed": 1, "medivac": 2},
            p1_upgs=["MetabolicBoost", "CentrifugalHooks", "GroovedSpines", "MuscularAugments"],
            p2_upgs=["Stim", "CombatShield", "ConcussiveShells", "DrillingClaws"],
            p2_energy={"medivac": 100.0},
            category="detection-snipe",
            extra_patterns=["fortified-line", "zvt-ling-bane-hydra"],
            map_idx=8,
            desc="Prod Gap #9 (ZvT Pro Midgame): Ling/Bane/Hydra/Ravager + Overseer breaking Sieged Tank + Bio + Widow Mine line.",
        ),
    ]

    lint_errs = lint_suite_construct_validity(scenarios, arena_mod=arena_mod)
    if lint_errs:
        raise ValueError(f"prod-gaps-v3.4 failed construct-validity lint: {lint_errs}")
    return {
        "schema_version": 3,
        "suite_name": "prod-gaps-v3.4",
        "splits_used": ["synthetic-dev"],
        "archetypes_covered": [s["prod_gap_archetype"] for s in scenarios],
        "scenarios": scenarios,
    }


def validate_catalog_file(catalog_path: Path, arena_script: Path = ARENA_SCRIPT) -> list[str]:
    """Load and validate a generated catalog with sc2-tactics-arena.py."""
    arena_mod = load_arena_module(arena_script)
    specs = arena_mod.load_scenarios(str(catalog_path), REPO)
    return arena_mod.validate_scenarios(specs)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--battles", type=Path, required=True, help="Path to battles.json")
    parser.add_argument("--orders", type=Path, required=True, help="Path to verified orders.gz")
    parser.add_argument("--splits", type=Path, required=True, help="Path to splits.json")
    parser.add_argument("--maps-dir", type=Path, required=True, help="Directory of local .SC2Map files")
    parser.add_argument(
        "--expansion-contacts",
        type=Path,
        default=DEFAULT_EXPANSION_CONTACTS,
        help="Path to expansion_contacts.json reserved origins",
    )
    parser.add_argument(
        "--test-replays-dir",
        type=Path,
        default=None,
        help="Optional directory of 2026 test .SC2Replay files for blind Tier-2 extraction",
    )
    parser.add_argument(
        "--exclude-origin-path",
        type=Path,
        action="append",
        default=[],
        help="Prior exam JSON file/directory whose test SHAs must be excluded from virgin test suite",
    )
    parser.add_argument("--out-dir", type=Path, default=None, help="Output directory for dev/film/blind JSON drill suites")
    parser.add_argument("--train-out", type=Path, default=None, help="Optional output JSON path for 100%-train-only Stage-2 rollout pool")
    parser.add_argument("--train-per-matchup", type=int, default=10, help="Scenarios per matchup for --train-out (default: 10 -> 90 total)")
    parser.add_argument("--blind-out", type=Path, default=None, help="Optional standalone output JSON path for a fresh virgin blind 2026 test suite")
    parser.add_argument("--blind-id-prefix", default="pro-v2-blind", help="Scenario ID prefix for --blind-out (default: pro-v2-blind)")
    parser.add_argument("--blind-suite-name", default="pro-authentic-test-blind", help="Suite name metadata for --blind-out")
    parser.add_argument("--blind-symmetric-target", type=int, default=0, help="Optional target count for strictly P1/P2 race-symmetric blind allocation (0 = 3/matchup)")
    parser.add_argument("--legacy-excluded-out", type=Path, default=None, help="Optional output JSON path for stratified legacy-excluded-30 rescue benchmark")
    parser.add_argument("--worker-rush-out", type=Path, default=None, help="Optional output JSON path for v2.5 symmetric worker-rush combat suite")
    parser.add_argument("--noncombat-out", type=Path, default=None, help="Optional output JSON path for v2.5 Base75689-clean non-combat & repair suite")
    parser.add_argument("--fortified-train-out", type=Path, default=None, help="Optional output JSON path for strictly train-only v2.7 fortified-line & outnumbered suite")
    parser.add_argument("--fortified-dev-out", type=Path, default=None, help="Optional output JSON path for strictly validation-only v2.7 fortified-line & outnumbered suite")
    parser.add_argument("--detect-dev-out", type=Path, default=None, help="Optional output JSON path for leak-free v2.8 detection, PvT Reaper mineral-defense, and Tank FF suite")
    parser.add_argument("--ops-dev-out", type=Path, default=None, help="Optional output JSON path for leak-free v2.9 12-drill multi-front/runby/reinforce ops suite")
    parser.add_argument("--defend-cliffs-out", type=Path, default=None, help="Optional output JSON path for leak-free v2.9 12-drill live defensive win-rate cliffs suite")
    parser.add_argument("--pro-harass-out", type=Path, default=None, help="Optional output JSON path for leak-free v3.0 12-drill pro harass, drops, burrow denial, and endgame caster suite")
    parser.add_argument("--shortfalls-out", type=Path, default=None, help="Optional output JSON path for leak-free W11-v3.1 12-drill shortfall suite (T3 air, siege breach, stealth standoff, active recon/exp-block)")
    parser.add_argument("--hazard-train-out", type=Path, default=None, help="Optional output JSON path for synthetic train-only W13-v3.3 18-drill live hazard & Z/P skirmish suite")
    parser.add_argument("--prod-gaps-out", type=Path, default=None, help="Optional output JSON path for leak-free W14-v3.4 9-drill live AI Arena prod-gaps & pro-comp suite")
    parser.add_argument("--endgame-ladder-out", type=Path, default=None, help="Optional output JSON path for v2.9 6-game 25m endgame ladder probe config")
    parser.add_argument("--completed-catalog", type=Path, default=None, help="Path to full-live-1421/completed-catalog.json (required with --legacy-excluded-out)")
    parser.add_argument("--drill-results-csv", type=Path, default=None, help="Path to drill-results.csv (required with --legacy-excluded-out)")
    args = parser.parse_args(argv)

    if (
        args.out_dir is None
        and args.train_out is None
        and args.blind_out is None
        and args.legacy_excluded_out is None
        and args.worker_rush_out is None
        and args.noncombat_out is None
        and args.fortified_train_out is None
        and args.fortified_dev_out is None
        and args.detect_dev_out is None
        and args.ops_dev_out is None
        and args.defend_cliffs_out is None
        and args.pro_harass_out is None
        and args.shortfalls_out is None
        and args.hazard_train_out is None
        and args.prod_gaps_out is None
        and args.endgame_ladder_out is None
    ):
        parser.error("Specify --out-dir, --train-out, --blind-out, --legacy-excluded-out, --worker-rush-out, --noncombat-out, --fortified-train-out, --fortified-dev-out, --detect-dev-out, --ops-dev-out, --defend-cliffs-out, --pro-harass-out, --shortfalls-out, --hazard-train-out, --prod-gaps-out, and/or --endgame-ladder-out")
    if args.blind_out is not None and args.test_replays_dir is None:
        parser.error("--blind-out requires --test-replays-dir")
    if args.legacy_excluded_out is not None and (args.completed_catalog is None or args.drill_results_csv is None):
        parser.error("--legacy-excluded-out requires --completed-catalog and --drill-results-csv")

    to_validate: list[tuple[str, Path]] = []
    summary: dict[str, Any] = {}

    dev_origins_built: set[str] = set()
    if args.out_dir is not None:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        dev_suite = build_pro_authentic_dev_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
        )
        dev_origins_built = _collect_scenario_origins(dev_suite["scenarios"])
        film_suite = build_film_room_repro_suite(args.maps_dir)

        dev_path = args.out_dir / "pro-authentic-dev.json"
        film_path = args.out_dir / "film-room-repro.json"
        dev_path.write_text(json.dumps(dev_suite, indent=2) + "\n", encoding="utf-8")
        film_path.write_text(json.dumps(film_suite, indent=2) + "\n", encoding="utf-8")

        to_validate.extend([
            ("pro-authentic-dev", dev_path),
            ("film-room-repro", film_path),
        ])
        summary["pro_authentic_dev"] = {
            "path": str(dev_path),
            "count": len(dev_suite["scenarios"]),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in dev_suite["scenarios"])),
            "by_split": dict(Counter(s["pro_origin_split"] for s in dev_suite["scenarios"])),
            "by_map": dict(Counter(s["map"] for s in dev_suite["scenarios"])),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in dev_suite["scenarios"])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in dev_suite["scenarios"])),
            "multifront_count": sum(1 for s in dev_suite["scenarios"] if s.get("fights")),
            "geometry": suite_gap_summary(dev_suite["scenarios"]),
        }
        summary["film_room_repro"] = {
            "path": str(film_path),
            "count": len(film_suite["scenarios"]),
            "notes_covered": film_suite["notes_covered"],
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in film_suite["scenarios"])),
            "geometry": suite_gap_summary(film_suite["scenarios"]),
        }

        if args.test_replays_dir is not None:
            blind_suite = build_pro_authentic_test_blind_suite(
                args.battles,
                args.test_replays_dir,
                args.splits,
                args.maps_dir,
                args.expansion_contacts,
                exclude_paths=list(args.exclude_origin_path),
                dev_origins=_collect_scenario_origins(dev_suite["scenarios"]),
            )
            blind_path = args.out_dir / "pro-authentic-test-blind.json"
            blind_path.write_text(json.dumps(blind_suite, indent=2) + "\n", encoding="utf-8")
            to_validate.append(("pro-authentic-test-blind", blind_path))
            # Print aggregate structural/integrity stats only (never individual blind test fights).
            summary["pro_authentic_test_blind"] = {
                "path": str(blind_path),
                "count": len(blind_suite["scenarios"]),
                "virgin_test_verified": blind_suite["virgin_test_verified"],
                "virgin_pool_size": blind_suite["virgin_pool_size"],
                "peeked_excluded_count": blind_suite["peeked_excluded_count"],
                "skipped_matchups_no_virgin_test": blind_suite["skipped_matchups_no_virgin_test"],
                "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in blind_suite["scenarios"])),
                "by_split": dict(Counter(s["pro_origin_split"] for s in blind_suite["scenarios"])),
                "by_map": dict(Counter(s["map"] for s in blind_suite["scenarios"])),
                "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in blind_suite["scenarios"])),
                "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in blind_suite["scenarios"])),
                "multifront_count": sum(1 for s in blind_suite["scenarios"] if s.get("fights")),
                "geometry": suite_gap_summary(blind_suite["scenarios"]),
            }

    if args.train_out is not None:
        args.train_out.parent.mkdir(parents=True, exist_ok=True)
        excl_train = set(dev_origins_built)
        for ep in args.exclude_origin_path:
            if ep.is_file():
                try:
                    edoc = json.loads(ep.read_text(encoding="utf-8"))
                    excl_train.update(_collect_scenario_origins(edoc.get("scenarios") or []))
                except (OSError, ValueError):
                    pass
        train_suite = build_pro_authentic_train_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
            per_matchup=args.train_per_matchup,
            exclude_origins=excl_train or None,
        )
        args.train_out.write_text(json.dumps(train_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("pro-authentic-train", args.train_out))
        summary["pro_authentic_train"] = {
            "path": str(args.train_out),
            "count": len(train_suite["scenarios"]),
            "unique_origins": len(_collect_scenario_origins(train_suite["scenarios"])),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in train_suite["scenarios"])),
            "by_split": dict(Counter(s["pro_origin_split"] for s in train_suite["scenarios"])),
            "by_map": dict(Counter(s["map"] for s in train_suite["scenarios"])),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in train_suite["scenarios"])),
            "by_category": dict(Counter(s["category"] for s in train_suite["scenarios"])),
            "by_terrain": dict(Counter(s["terrain"] for s in train_suite["scenarios"])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in train_suite["scenarios"])),
            "multifront_count": sum(1 for s in train_suite["scenarios"] if s.get("fights")),
            "geometry": suite_gap_summary(train_suite["scenarios"]),
        }

    if args.blind_out is not None:
        args.blind_out.parent.mkdir(parents=True, exist_ok=True)
        blind_standalone = build_pro_authentic_test_blind_suite(
            args.battles,
            args.test_replays_dir,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
            exclude_paths=list(args.exclude_origin_path),
            id_prefix=args.blind_id_prefix,
            suite_name=args.blind_suite_name,
            symmetric_target=args.blind_symmetric_target,
        )
        args.blind_out.write_text(json.dumps(blind_standalone, indent=2) + "\n", encoding="utf-8")
        to_validate.append((args.blind_suite_name, args.blind_out))
        # Aggregate structural/integrity stats only (never individual blind test fights).
        summary["pro_authentic_test_blind_standalone"] = {
            "path": str(args.blind_out),
            "suite_name": args.blind_suite_name,
            "count": len(blind_standalone["scenarios"]),
            "unique_origins": len(_collect_scenario_origins(blind_standalone["scenarios"])),
            "virgin_test_verified": blind_standalone["virgin_test_verified"],
            "virgin_pool_size": blind_standalone["virgin_pool_size"],
            "peeked_excluded_count": blind_standalone["peeked_excluded_count"],
            "skipped_matchups_no_virgin_test": blind_standalone["skipped_matchups_no_virgin_test"],
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in blind_standalone["scenarios"])),
            "by_split": dict(Counter(s["pro_origin_split"] for s in blind_standalone["scenarios"])),
            "by_map": dict(Counter(s["map"] for s in blind_standalone["scenarios"])),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in blind_standalone["scenarios"])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in blind_standalone["scenarios"])),
            "multifront_count": sum(1 for s in blind_standalone["scenarios"] if s.get("fights")),
            "geometry": suite_gap_summary(blind_standalone["scenarios"]),
        }

    if args.legacy_excluded_out is not None:
        args.legacy_excluded_out.parent.mkdir(parents=True, exist_ok=True)
        legacy_suite = build_legacy_excluded_suite(
            args.completed_catalog,
            args.drill_results_csv,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
        )
        args.legacy_excluded_out.write_text(json.dumps(legacy_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("legacy-excluded-30", args.legacy_excluded_out))
        scens_leg = legacy_suite["scenarios"]
        summary["legacy_excluded_30"] = {
            "path": str(args.legacy_excluded_out),
            "count": len(scens_leg),
            "single_front_count": legacy_suite["single_front_count"],
            "multi_front_count": legacy_suite["multi_front_count"],
            "multi_by_fronts": legacy_suite["multi_by_fronts"],
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in scens_leg)),
            "by_map": dict(Counter(s["map"] for s in scens_leg)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in scens_leg)),
            "by_terrain": dict(Counter(s.get("terrain", "open") for s in scens_leg)),
        }

    if args.worker_rush_out is not None:
        args.worker_rush_out.parent.mkdir(parents=True, exist_ok=True)
        wr_suite = build_worker_rush_suite(args.maps_dir)
        args.worker_rush_out.write_text(json.dumps(wr_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("worker-rush-v2.5", args.worker_rush_out))
        summary["worker_rush_v25"] = {
            "path": str(args.worker_rush_out),
            "count": len(wr_suite["scenarios"]),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in wr_suite["scenarios"])),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in wr_suite["scenarios"])),
            "geometry": suite_gap_summary(wr_suite["scenarios"]),
        }

    if args.noncombat_out is not None:
        args.noncombat_out.parent.mkdir(parents=True, exist_ok=True)
        nc_suite = build_noncombat_v25_suite(args.maps_dir)
        args.noncombat_out.write_text(json.dumps(nc_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("noncombat-v2.5", args.noncombat_out))
        summary["noncombat_v25"] = {
            "path": str(args.noncombat_out),
            "count": len(nc_suite["scenarios"]),
            "by_objective": dict(Counter(s["non_combat_objective"] for s in nc_suite["scenarios"])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in nc_suite["scenarios"])),
        }

    excl_fort = set(dev_origins_built)
    for ep in args.exclude_origin_path:
        if ep.is_file():
            try:
                edoc = json.loads(ep.read_text(encoding="utf-8"))
                excl_fort.update(_collect_scenario_origins(edoc.get("scenarios") or []))
            except (OSError, ValueError):
                pass

    if args.fortified_train_out is not None:
        args.fortified_train_out.parent.mkdir(parents=True, exist_ok=True)
        ft_suite = build_fortified_disengage_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
            split="train",
            exclude_origins=excl_fort or None,
            suite_name="fortified-train-v2.7",
            id_prefix="pro-v27-fort",
        )
        args.fortified_train_out.write_text(json.dumps(ft_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("fortified-train-v2.7", args.fortified_train_out))
        ft_sc = ft_suite["scenarios"]
        summary["fortified_train_v27"] = {
            "path": str(args.fortified_train_out),
            "count": len(ft_sc),
            "unique_origins": len(_collect_scenario_origins(ft_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in ft_sc)),
            "by_split": dict(Counter(s["pro_origin_split"] for s in ft_sc)),
            "by_fort_kind": dict(Counter(s["pro_evidence"]["fort_kind"] for s in ft_sc)),
            "outnumbered_count": sum(1 for s in ft_sc if "outnumbered-disengage" in (s.get("patterns") or [])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in ft_sc)),
            "geometry": suite_gap_summary(ft_sc),
        }

    if args.fortified_dev_out is not None:
        args.fortified_dev_out.parent.mkdir(parents=True, exist_ok=True)
        fd_suite = build_fortified_disengage_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
            split="validation",
            exclude_origins=excl_fort or None,
            suite_name="fortified-dev-v2.7",
            id_prefix="pro-v27-fdev",
        )
        args.fortified_dev_out.write_text(json.dumps(fd_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("fortified-dev-v2.7", args.fortified_dev_out))
        fd_sc = fd_suite["scenarios"]
        summary["fortified_dev_v27"] = {
            "path": str(args.fortified_dev_out),
            "count": len(fd_sc),
            "unique_origins": len(_collect_scenario_origins(fd_sc)),
            "by_p1_race": dict(Counter(s["our_race"] for s in fd_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in fd_sc)),
            "by_split": dict(Counter(s["pro_origin_split"] for s in fd_sc)),
            "by_fort_kind": dict(Counter(s["pro_evidence"]["fort_kind"] for s in fd_sc)),
            "outnumbered_count": sum(1 for s in fd_sc if "outnumbered-disengage" in (s.get("patterns") or [])),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in fd_sc)),
            "geometry": suite_gap_summary(fd_sc),
        }

    if args.detect_dev_out is not None:
        args.detect_dev_out.parent.mkdir(parents=True, exist_ok=True)
        dd_suite = build_detect_dev_v28_suite(args.maps_dir)
        args.detect_dev_out.write_text(json.dumps(dd_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("detect-dev-v2.8", args.detect_dev_out))
        dd_sc = dd_suite["scenarios"]
        summary["detect_dev_v28"] = {
            "path": str(args.detect_dev_out),
            "count": len(dd_sc),
            "by_p1_race": dict(Counter(s["our_race"] for s in dd_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in dd_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in dd_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in dd_sc)),
            "geometry": suite_gap_summary(dd_sc),
        }

    if args.ops_dev_out is not None:
        args.ops_dev_out.parent.mkdir(parents=True, exist_ok=True)
        od_suite = build_ops_dev_v29_suite(args.maps_dir)
        args.ops_dev_out.write_text(json.dumps(od_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("ops-dev-v2.9", args.ops_dev_out))
        od_sc = od_suite["scenarios"]
        summary["ops_dev_v29"] = {
            "path": str(args.ops_dev_out),
            "count": len(od_sc),
            "buckets": od_suite["buckets"],
            "by_p1_race": dict(Counter(s["our_race"] for s in od_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in od_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in od_sc)),
            "multifront_count": sum(1 for s in od_sc if s.get("fights")),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in od_sc)),
            "geometry": suite_gap_summary(od_sc),
        }

    if args.defend_cliffs_out is not None:
        args.defend_cliffs_out.parent.mkdir(parents=True, exist_ok=True)
        dc_suite = build_defend_cliffs_v29_suite(args.maps_dir)
        args.defend_cliffs_out.write_text(json.dumps(dc_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("defend-cliffs-v2.9", args.defend_cliffs_out))
        dc_sc = dc_suite["scenarios"]
        summary["defend_cliffs_v29"] = {
            "path": str(args.defend_cliffs_out),
            "count": len(dc_sc),
            "cliffs_covered": dc_suite["cliffs_covered"],
            "by_p1_race": dict(Counter(s["our_race"] for s in dc_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in dc_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in dc_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in dc_sc)),
            "geometry": suite_gap_summary(dc_sc),
        }

    if args.pro_harass_out is not None:
        args.pro_harass_out.parent.mkdir(parents=True, exist_ok=True)
        ph_suite = build_pro_harass_v30_suite(args.maps_dir)
        args.pro_harass_out.write_text(json.dumps(ph_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("pro-harass-v3.0", args.pro_harass_out))
        ph_sc = ph_suite["scenarios"]
        summary["pro_harass_v30"] = {
            "path": str(args.pro_harass_out),
            "count": len(ph_sc),
            "tactics_covered": ph_suite["tactics_covered"],
            "by_p1_race": dict(Counter(s["our_race"] for s in ph_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in ph_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in ph_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in ph_sc)),
            "geometry": suite_gap_summary(ph_sc),
        }

    if args.shortfalls_out is not None:
        args.shortfalls_out.parent.mkdir(parents=True, exist_ok=True)
        sf_suite = build_shortfalls_v31_suite(args.maps_dir)
        args.shortfalls_out.write_text(json.dumps(sf_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("shortfalls-v3.1", args.shortfalls_out))
        sf_sc = sf_suite["scenarios"]
        summary["shortfalls_v31"] = {
            "path": str(args.shortfalls_out),
            "count": len(sf_sc),
            "buckets_covered": sf_suite["buckets_covered"],
            "by_bucket": dict(Counter(s["shortfall_bucket"] for s in sf_sc)),
            "by_p1_race": dict(Counter(s["our_race"] for s in sf_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in sf_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in sf_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in sf_sc)),
            "geometry": suite_gap_summary(sf_sc),
        }

    if args.hazard_train_out is not None:
        args.hazard_train_out.parent.mkdir(parents=True, exist_ok=True)
        ht_suite = build_hazard_train_v33_suite(args.maps_dir)
        args.hazard_train_out.write_text(json.dumps(ht_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("hazard-train-v3.3", args.hazard_train_out))
        ht_sc = ht_suite["scenarios"]
        summary["hazard_train_v33"] = {
            "path": str(args.hazard_train_out),
            "count": len(ht_sc),
            "by_p1_race": dict(Counter(s["our_race"] for s in ht_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in ht_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in ht_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in ht_sc)),
            "geometry": suite_gap_summary(ht_sc),
        }

    if args.prod_gaps_out is not None:
        args.prod_gaps_out.parent.mkdir(parents=True, exist_ok=True)
        pg_suite = build_prod_gaps_v34_suite(args.maps_dir)
        args.prod_gaps_out.write_text(json.dumps(pg_suite, indent=2) + "\n", encoding="utf-8")
        to_validate.append(("prod-gaps-v3.4", args.prod_gaps_out))
        pg_sc = pg_suite["scenarios"]
        summary["prod_gaps_v34"] = {
            "path": str(args.prod_gaps_out),
            "count": len(pg_sc),
            "archetypes_covered": pg_suite["archetypes_covered"],
            "by_p1_race": dict(Counter(s["our_race"] for s in pg_sc)),
            "by_matchup": dict(Counter(f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in pg_sc)),
            "by_scoring_mode": dict(Counter(s["scoring_mode"] for s in pg_sc)),
            "by_compat": dict(Counter(s["base75689_compat"]["tier"] for s in pg_sc)),
            "geometry": suite_gap_summary(pg_sc),
        }

    if args.endgame_ladder_out is not None:
        args.endgame_ladder_out.parent.mkdir(parents=True, exist_ok=True)
        eg_cfg = build_endgame_ladder_v29_config()
        args.endgame_ladder_out.write_text(json.dumps(eg_cfg, indent=2) + "\n", encoding="utf-8")
        matches_only = args.endgame_ladder_out.with_name(args.endgame_ladder_out.stem + "-matches.json")
        matches_only.write_text(json.dumps(eg_cfg["matches"], indent=2) + "\n", encoding="utf-8")
        summary["endgame_ladder_v29"] = {
            "path": str(args.endgame_ladder_out),
            "matches_path": str(matches_only),
            "count": len(eg_cfg["matches"]),
            "max_game_loops": eg_cfg["max_game_loops"],
            "by_bot": dict(Counter(m["bot"] for m in eg_cfg["matches"])),
            "by_opponent": dict(Counter(m["opponent"] for m in eg_cfg["matches"])),
        }

    for label, path in to_validate:
        errs = validate_catalog_file(path)
        if errs:
            raise ValueError(f"Validation failed for {label}: {errs}")

    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
