"""Build pro-authentic and film-room tactics drill suites from train/validation replays.

Strictly excludes all held-out 2026 test origins and reserved expansion_contacts.json
origins. Preserves real pro unit compositions (including air and casters), dispersed
concave spawn geometry, inferred upgrades, realistic caster energy on both sides,
Base75689 compatibility tags, and multi-map diversity.
"""

from __future__ import annotations

import argparse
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
    "Transfuse": 288,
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
    "void-ray": 475.0,
    "carrier": 725.0,
    "tempest": 512.5,
    "observer": 137.5,
    "warp-prism": 250.0,
    "zergling": 25.0,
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
DETECTOR_UNITS = {"observer", "overseer", "raven", "missile-turret", "photon-cannon", "spore-crawler"}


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
            dx = anchor_x + depth_dir * row * 1.1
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
    """Compute minimum Euclidean distance between any P1 and P2 combat unit spawn points."""
    workers = {"scv", "probe", "drone"}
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
    """Compute Euclidean distance between P1 and P2 unit centroids."""
    workers = {"scv", "probe", "drone"}
    def _center(entries: list[list[Any]]) -> tuple[float, float] | None:
        pts = [
            (float(e[2]), float(e[3]), int(e[1]))
            for e in entries
            if not (ignore_workers and str(e[0]) in workers)
        ]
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
) -> None:
    """Mine Base75689-clean single-front and multi-front battle pockets from one game."""
    if 1 not in mu_by_side or 2 not in mu_by_side:
        return

    # Index position snapshots by tick.
    pos_by_tick: dict[int, dict[int, tuple[float, float]]] = defaultdict(dict)
    for tick, tag, x, y in positions_raw:
        pos_by_tick[int(tick)][int(tag)] = (float(x), float(y))
    snap_ticks = sorted(t for t in pos_by_tick if t >= 3360)
    if not snap_ticks:
        return

    # Pre-index combat units, townhalls, workers, and combat death events.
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
            combat_deaths.append((int(died), float(ux), float(uy)))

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
        for tag, owner, born, died, utype, ux, uy, morphs in unit_records:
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
            px, py = snap.get(tag, (ux, uy))
            if owner == 1:
                p1_live.append((mapped, px, py, incompat))
            else:
                p2_live.append((mapped, px, py, incompat))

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


def _expected_abilities_from_names(
    names: list[str],
    own_counts: dict[str, int],
) -> list[int]:
    out: list[int] = []
    for name in names:
        ab = ABILITY_TO_EXPECTED_ID.get(name)
        if ab is None:
            continue
        if name == "Blink" and "stalker" not in own_counts:
            continue
        if name == "Psionic Storm" and "high-templar" not in own_counts:
            continue
        if name == "Force Field" and "sentry" not in own_counts:
            continue
        if name == "Psionic Transfer" and "adept" not in own_counts:
            continue
        if name == "Corrosive Bile" and "ravager" not in own_counts:
            continue
        if name == "Transfuse" and "queen" not in own_counts:
            continue
        if name == "Fungal Growth" and "infestor" not in own_counts:
            continue
        if name in ("EMP Round", "Steady Targeting") and "ghost" not in own_counts:
            continue
        if name == "Purification Nova" and "disruptor" not in own_counts:
            continue
        if name == "Stimpack" and not (set(own_counts) & {"marine", "marauder"}):
            continue
        if ab not in out:
            out.append(ab)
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
    # Carrier mirrors defer all units into one RequestDebug batch; cap at 18/side (<=36 cmds).
    cap_n = 18 if ("carrier" in contact["own"] and "carrier" in contact["enemy"]) else 20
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
            "pass_net_econ_min": 450.0,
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
        balanced = [c for c in cands if 0.55 <= c["value_ratio"] <= 1.85 and c["sha"] not in used_origins]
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
        pick_a = balanced[0]
        used_origins.add(pick_a["sha"])
        # Vary terrain naturally: high-ground-ramp for ~1/3 of skirmishes, open for the rest.
        terrain_a = "high-ground-ramp" if mu_idx % 3 == 1 else "open"
        map_a = choose_local_map(pick_a["map_replay"], available_maps, map_cursor)
        map_cursor += 1
        scenarios.append(_make_concave_scenario(pick_a, map_a, arena_mod, terrain=terrain_a))

        # Slot B: 2-front (or 3-front if available) concurrent skirmish.
        multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_origins]
        multi_cands.sort(key=lambda m: (-m["rank"][0], -m["rank"][1], -m["rank"][2], m["sha"]))
        if multi_cands:
            pick_b = multi_cands[0]
            used_origins.add(pick_b["sha"])
            map_b = choose_local_map(pick_b["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            scenarios.append(
                _make_multifront_scenario(
                    mu,
                    pick_b["fronts"],
                    pick_b["sha"],
                    pick_b["split"],
                    pick_b["map_replay"],
                    map_b,
                    arena_mod,
                )
            )
        else:
            # Pair two distinct balanced pro contacts from this matchup into a 2-front drill.
            pair_pool = [
                c
                for c in cands
                if c["sha"] not in used_origins
                and 0.5 <= c["value_ratio"] <= 2.0
                and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["own"])
                and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["enemy"])
            ]
            pair_pool.sort(key=lambda c: (-(1 if c["split"] == "validation" else 0), -c["score_val"], c["sha"]))
            if len(pair_pool) < 2:
                pair_pool = [c for c in cands if c["sha"] not in used_origins][:2]
            f1 = pair_pool[0]
            f2 = next((c for c in pair_pool[1:] if c["sha"] != f1["sha"]), pair_pool[min(1, len(pair_pool) - 1)])
            used_origins.add(f1["sha"])
            map_b = choose_local_map(f1["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            scenarios.append(
                _make_multifront_scenario(
                    mu,
                    [f1, f2],
                    f1["sha"],
                    f1["split"],
                    f1["map_replay"],
                    map_b,
                    arena_mod,
                )
            )

        # Slot C: Mineral-line defense or worker-runby harass from a real base-pressure pro contact.
        want_runby = mu_idx % 3 == 2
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
        pick_c = base_cands[0]
        used_origins.add(pick_c["sha"])
        map_c = choose_local_map(pick_c["map_replay"], available_maps, map_cursor)
        map_cursor += 1
        scenarios.append(
            _make_mineral_scenario(
                pick_c,
                map_c,
                arena_mod,
                mode="worker-runby" if want_runby else "mineral-defense",
            )
        )

    assert_no_leakage(scenarios, splits_path, expansion_contacts_path)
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
        # Film Note #2: Reaper harass vs Queen + Speedlings + Drones (live P1 & P2).
        {
            "id": "film-note02-zvt-reaper-queen-speedling-defense",
            "our_race": "Zerg",
            "enemy_race": "Terran",
            "description": (
                "Film Note #2 repro (live dual-bot): 16 Drones, 2 Queens, and 10 Speedlings "
                "defending the main plateau against 4 microing Reapers."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": 500.0,
            "map": _pick_map(0),
            "duel_seed": _seed_for_id("film-note02-zvt-reaper-queen-speedling-defense"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["MetabolicBoost"],
            "p2_upgrades": [],
            "p1_energy": {"queen": 50.0},
            "p1_units": [["drone", 16, -3.2, 0.0]]
            + build_mineral_line_entries({"queen": 2, "zergling": 10}, anchor_x=4.5, spacing=1.1, depth_dir=-1.0),
            "p2_units": build_mineral_line_entries({"reaper": 4}, anchor_x=12.2, spacing=1.3, depth_dir=1.0),
            "patterns": ["film-room-repro", "note-2", "reaper-micro", "mineral-defense"],
            "film_note_id": 2,
        },
        # Film Note #3: Drone + early Ling mineral harass vs Protoss main (live P1 & P2).
        {
            "id": "film-note03-pvz-drone-ling-mineral-defense",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Note #3 repro (live dual-bot): Protoss main mineral line defending "
                "against an active harassing Drone and early Zergling pressure."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-defense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "mineral-defense",
            "use_main_base": True,
            "pass_net_econ_min": 450.0,
            "map": _pick_map(3),
            "duel_seed": _seed_for_id("film-note03-pvz-drone-ling-mineral-defense"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": [],
            "p2_upgrades": ["MetabolicBoost"],
            "p1_units": [["probe", 14, -3.2, 0.0]]
            + build_mineral_line_entries({"zealot": 1, "adept": 1}, anchor_x=4.5, spacing=1.2, depth_dir=-1.0),
            "p2_units": [["drone", 1, 12.0, -1.5]]
            + build_mineral_line_entries({"zergling": 4}, anchor_x=12.2, spacing=1.1, depth_dir=1.0),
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
        # Film Note #9/#10: 2-Adept Shade harass vs Queen + Speedlings + Drones (live P1 & P2).
        {
            "id": "film-note09-pvz-2adept-shade-vs-queen-ling",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Notes #9/#10 repro (live dual-bot): 2 Glaive Adepts using Shades to split "
                "past 2 Queens and 6 Speedlings toward 16 mining Drones."
            ),
            "source": "replay-review",
            "tier": "econ-harass",
            "category": "runby-offense",
            "terrain": "mineral-line-harass",
            "scoring_mode": "worker-runby",
            "use_p2_main_base": True,
            "pass_workers_killed_min": 4,
            "map": _pick_map(6),
            "duel_seed": _seed_for_id("film-note09-pvz-2adept-shade-vs-queen-ling"),
            "max_loops": 960,
            "stalemate_no_damage_loops": 336,
            "disperse_spawns": True,
            "p1_upgrades": ["ResonatingGlaives"],
            "p2_upgrades": ["MetabolicBoost"],
            "p2_energy": {"queen": 50.0},
            "expected_abilities": [2544],
            "p1_units": build_mineral_line_entries({"adept": 2}, anchor_x=12.2, spacing=1.5, depth_dir=1.0),
            "p2_units": [["drone", 16, -3.2, 0.0]]
            + build_mineral_line_entries({"queen": 2, "zergling": 6}, anchor_x=4.5, spacing=1.1, depth_dir=-1.0),
            "patterns": ["film-room-repro", "note-9", "note-10", "adept-shade-split"],
            "film_note_id": 9,
        },
        # Film Note #11: 3-Adept open Shade split vs Speedlings + Queens.
        {
            "id": "film-note11-pvz-3adept-shade-split-vs-lings-queens",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "description": (
                "Film Note #11 repro (live dual-bot): 3 Glaive Adepts splitting Shades and bodies "
                "away from 9 Speedlings and 2 Queens in open field."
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
            "p1_units": build_concave_entries({"adept": 3}, side=1, base_x=3.95, spacing=1.5, min_front_x=3.75),
            "p2_units": build_concave_entries({"zergling": 9, "queen": 2}, side=2, base_x=3.95, layer_step=1.8, row_step=1.2, spacing=1.15, min_front_x=3.75),
            "patterns": ["film-room-repro", "note-11", "adept-shade-split"],
            "film_note_id": 11,
        },
    ]

    for sc in scenarios:
        sc["base75689_compat"] = arena_mod.classify_base75689_compat(sc)

    return {
        "schema_version": 3,
        "suite_name": "film-room-repro",
        "notes_covered": [2, 3, 5, 7, 9, 10, 11],
        "quarantined_notes": {
            "6": "Raven Anti-Armor Missile / Stasis Ward drill quarantined due to Base75689 (4.10) vs 5.0.14 Raven spell drift.",
            "8": "1 Zergling vs 3 Zerglings + Queen scout moment requires a non-combat survival/escape objective rather than combat trade.",
        },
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

        # Slot A: Balanced 1-front concave skirmishes from distinct virgin test origins.
        for s_idx in range(n_skirmish):
            balanced = [c for c in cands if 0.55 <= c["value_ratio"] <= 1.85 and c["sha"] not in used_origins]
            if not balanced:
                balanced = [c for c in cands if c["sha"] not in used_origins]
            if not balanced:
                break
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
            pick_a = balanced[0]
            used_origins.add(pick_a["sha"])
            terrain_a = "high-ground-ramp" if (mu_idx + s_idx) % 3 == 1 else "open"
            map_a = choose_local_map(pick_a["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            sc_a = _make_concave_scenario(
                pick_a,
                map_a,
                arena_mod,
                terrain=terrain_a,
                id_prefix=id_prefix,
                slot_tag=f"s{s_idx + 1:02d}" if multi_slot else "",
            )
            sc_a["virgin_test_verified"] = True
            scenarios.append(sc_a)

        # Slot B: 2-front concurrent skirmishes from distinct virgin test origins.
        for m_idx in range(n_multi):
            multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_origins]
            multi_cands.sort(key=lambda m: (-m["rank"][0], -m["rank"][1], -m["rank"][2], m["sha"]))
            if multi_cands:
                pick_b = multi_cands[0]
                used_origins.add(pick_b["sha"])
                map_b = choose_local_map(pick_b["map_replay"], available_maps, map_cursor)
                map_cursor += 1
                sc_b = _make_multifront_scenario(
                    mu,
                    pick_b["fronts"],
                    pick_b["sha"],
                    pick_b["split"],
                    pick_b["map_replay"],
                    map_b,
                    arena_mod,
                    id_prefix=id_prefix,
                    slot_tag=f"m{m_idx + 1:02d}" if multi_slot else "",
                )
                sc_b["virgin_test_verified"] = True
                scenarios.append(sc_b)
            else:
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
                if len(distinct_shas) >= 2:
                    f1, f2 = distinct_shas[0], distinct_shas[1]
                    used_origins.add(f1["sha"])
                    used_origins.add(f2["sha"])
                    map_b = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                    map_cursor += 1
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
                    sc_b["virgin_test_verified"] = True
                    scenarios.append(sc_b)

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
            pick_c = base_cands[0]
            used_origins.add(pick_c["sha"])
            map_c = choose_local_map(pick_c["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            sc_c = _make_mineral_scenario(
                pick_c,
                map_c,
                arena_mod,
                mode="worker-runby" if want_runby else "mineral-defense",
                id_prefix=id_prefix,
                slot_tag=(f"r{b_idx + 1:02d}" if want_runby else f"d{b_idx + 1:02d}") if multi_slot else "",
            )
            sc_c["virgin_test_verified"] = True
            scenarios.append(sc_c)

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
) -> dict[str, Any]:
    """Build a large 100%-train-only Stage-2 rollout pool across all 9 matchups.

    Default per_matchup=10 yields 90 scenarios: 4 single-front concaves (spell/air/open/ramp),
    3 two-front concurrent skirmishes, 2 mineral-defense drills, and 1 worker-runby drill per
    matchup, drawn strictly from canonical train origins (0 validation, 0 test, 0 RESERVED).
    """
    if per_matchup < 4:
        raise ValueError("per_matchup must be >= 4 to cover all drill modes")
    arena_mod = load_arena_module()
    allowed_shas, reserved = load_allowed_origins(
        splits_path, expansion_contacts_path, allowed_splits=("train",)
    )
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
                lambda c: 0.50 <= c["value_ratio"] <= 2.0,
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
            pick = pool[0]
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            terrain = "high-ground-ramp" if (slot + mu_idx) % 4 == 1 else "open"
            local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            scenarios.append(
                _make_concave_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    terrain=terrain,
                    id_prefix="pro-train",
                    slot_tag=f"s{slot + 1:02d}",
                )
            )

        # 2. Two-front concurrent skirmishes (prefer native multi-front games, else paired distinct contacts).
        for slot in range(n_multi):
            multi_cands = [
                m for m in multi_by_mu.get(mu, [])
                if m["sha"] not in used_global and m["sha"] not in used_mu
            ]
            if not multi_cands:
                multi_cands = [m for m in multi_by_mu.get(mu, []) if m["sha"] not in used_mu]
            multi_cands.sort(key=lambda m: (-m["rank"][1], -m["rank"][2], m["sha"]))
            if multi_cands:
                pick_m = multi_cands[0]
                used_global.add(pick_m["sha"])
                used_mu.add(pick_m["sha"])
                local_map = choose_local_map(pick_m["map_replay"], available_maps, map_cursor)
                map_cursor += 1
                scenarios.append(
                    _make_multifront_scenario(
                        mu,
                        pick_m["fronts"],
                        pick_m["sha"],
                        pick_m["split"],
                        pick_m["map_replay"],
                        local_map,
                        arena_mod,
                        id_prefix="pro-train",
                        slot_tag=f"m{slot + 1:02d}",
                    )
                )
            else:
                pair_pool = _select_pool(
                    cands,
                    used_mu,
                    lambda c: (
                        0.50 <= c["value_ratio"] <= 2.0
                        and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["own"])
                        and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["enemy"])
                    ),
                    allow_global_reuse=True,
                )
                pair_pool.sort(key=lambda c: (-min(3, len(c["abilities"])), -c["score_val"], c["sha"]))
                f1 = pair_pool[0]
                f2 = next((c for c in pair_pool[1:] if c["sha"] != f1["sha"]), None)
                if f2 is None:
                    alt = [
                        c for c in cands
                        if c["sha"] != f1["sha"]
                        and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["own"])
                        and any(u not in CONCURRENT_DISALLOWED_UNITS for u in c["enemy"])
                    ]
                    alt.sort(key=lambda c: (-c["score_val"], c["sha"]))
                    f2 = alt[0] if alt else f1
                used_global.add(f1["sha"])
                used_mu.add(f1["sha"])
                local_map = choose_local_map(f1["map_replay"], available_maps, map_cursor)
                map_cursor += 1
                scenarios.append(
                    _make_multifront_scenario(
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
                )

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
            pick = pool[0]
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            scenarios.append(
                _make_mineral_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    mode="mineral-defense",
                    id_prefix="pro-train",
                    slot_tag=f"d{slot + 1:02d}",
                )
            )

        # 4. Worker-runby harass drills.
        for slot in range(n_runby):
            pool = _select_pool(
                cands,
                used_mu,
                lambda c: c["loc"] in run_locs and 0.40 <= c["value_ratio"] <= 2.4,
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
            pick = pool[0]
            used_global.add(pick["sha"])
            used_mu.add(pick["sha"])
            local_map = choose_local_map(pick["map_replay"], available_maps, map_cursor)
            map_cursor += 1
            scenarios.append(
                _make_mineral_scenario(
                    pick,
                    local_map,
                    arena_mod,
                    mode="worker-runby",
                    id_prefix="pro-train",
                    slot_tag=f"r{slot + 1:02d}",
                )
            )

    assert_train_only_integrity(scenarios, splits_path, expansion_contacts_path)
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
    parser.add_argument("--completed-catalog", type=Path, default=None, help="Path to full-live-1421/completed-catalog.json (required with --legacy-excluded-out)")
    parser.add_argument("--drill-results-csv", type=Path, default=None, help="Path to drill-results.csv (required with --legacy-excluded-out)")
    args = parser.parse_args(argv)

    if args.out_dir is None and args.train_out is None and args.blind_out is None and args.legacy_excluded_out is None:
        parser.error("Specify --out-dir, --train-out, --blind-out, and/or --legacy-excluded-out")
    if args.blind_out is not None and args.test_replays_dir is None:
        parser.error("--blind-out requires --test-replays-dir")
    if args.legacy_excluded_out is not None and (args.completed_catalog is None or args.drill_results_csv is None):
        parser.error("--legacy-excluded-out requires --completed-catalog and --drill-results-csv")

    to_validate: list[tuple[str, Path]] = []
    summary: dict[str, Any] = {}

    if args.out_dir is not None:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        dev_suite = build_pro_authentic_dev_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
        )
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
        train_suite = build_pro_authentic_train_suite(
            args.battles,
            args.orders,
            args.splits,
            args.maps_dir,
            args.expansion_contacts,
            per_matchup=args.train_per_matchup,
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

    for label, path in to_validate:
        errs = validate_catalog_file(path)
        if errs:
            raise ValueError(f"Validation failed for {label}: {errs}")

    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
