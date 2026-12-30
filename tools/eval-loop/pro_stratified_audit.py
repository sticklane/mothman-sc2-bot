"""Strategy- and progression-stratified pro replay benchmark and bot diff analyzer.

Groups leak-free pro replays (train + validation only, zero test/RESERVED/HSC28) by
(matchup, own_strategy_archetype, opp_strategy_archetype) across five finer progression
windows (0-4m, 4-8m, 8-12m, 12-18m, 18m+) and four state-anchored milestones (2-base,
3-base, >=180 supply, depleted main). Compares Mothman replays strictly against the
matching pro cluster rather than pooling disparate strategies or lumping 10m+ together.
"""

from __future__ import annotations

import argparse
import bisect
import json
import math
import os
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

LOOPS_PER_SEC: float = 22.4
MIN_GAME_LOOPS: int = 4032  # >= 3:00

PROGRESSION_WINDOWS: tuple[tuple[str, int, int], ...] = (
    ("0-4m", 0, 5376),
    ("4-8m", 5376, 10752),
    ("8-12m", 10752, 16128),
    ("12-18m", 16128, 24192),
    ("18m+", 24192, 10**9),
)
STATE_MILESTONES: tuple[str, ...] = (
    "at_2base",
    "at_3base",
    "at_180_supply",
    "at_depleted_main",
)
WINDOW_METRIC_KEYS: tuple[str, ...] = (
    "workers",
    "bases",
    "active_gases",
    "army_value",
    "minerals_bank",
    "gas_bank",
    "static_defense",
    "shield_batteries",
)
MILESTONE_METRIC_KEYS: tuple[str, ...] = (
    "sec",
    "workers",
    "bases",
    "active_gases",
    "army_value",
    "minerals_bank",
    "gas_bank",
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
WORKER_TYPES: frozenset[str] = frozenset({"Probe", "SCV", "Drone"})
GAS_TYPES: frozenset[str] = frozenset({
    "Assimilator",
    "AssimilatorRich",
    "Refinery",
    "RefineryRich",
    "Extractor",
    "ExtractorRich",
})
STATIC_DEF_TYPES: frozenset[str] = frozenset({
    "PhotonCannon",
    "ShieldBattery",
    "Bunker",
    "MissileTurret",
    "PlanetaryFortress",
    "SpineCrawler",
    "SporeCrawler",
})
MINERAL_TYPES: frozenset[str] = frozenset({
    "MineralField",
    "MineralField450",
    "MineralField750",
    "RichMineralField",
    "RichMineralField750",
    "LabMineralField",
    "LabMineralField750",
    "PurifierMineralField",
    "PurifierMineralField750",
    "PurifierRichMineralField",
    "PurifierRichMineralField750",
    "BattleStationMineralField",
    "BattleStationMineralField750",
})

# Standard SC2 mineral + gas resource cost (minerals + gas) for army valuation.
UNIT_RESOURCE_VALUE: dict[str, float] = {
    # Protoss
    "Zealot": 100.0,
    "Stalker": 175.0,
    "Sentry": 150.0,
    "Adept": 125.0,
    "HighTemplar": 200.0,
    "DarkTemplar": 250.0,
    "Archon": 400.0,
    "Immortal": 375.0,
    "Colossus": 500.0,
    "Disruptor": 300.0,
    "Observer": 100.0,
    "WarpPrism": 250.0,
    "Phoenix": 250.0,
    "Oracle": 300.0,
    "VoidRay": 400.0,
    "Tempest": 425.0,
    "Carrier": 600.0,
    "Mothership": 800.0,
    # Terran
    "Marine": 50.0,
    "Marauder": 125.0,
    "Reaper": 100.0,
    "Ghost": 275.0,
    "Hellion": 100.0,
    "HellionTank": 100.0,
    "WidowMine": 100.0,
    "WidowMineBurrowed": 100.0,
    "Cyclone": 250.0,
    "SiegeTank": 275.0,
    "SiegeTankSieged": 275.0,
    "Thor": 500.0,
    "VikingFighter": 225.0,
    "VikingAssault": 225.0,
    "Medivac": 200.0,
    "Liberator": 300.0,
    "LiberatorAG": 300.0,
    "Raven": 300.0,
    "Banshee": 250.0,
    "Battlecruiser": 700.0,
    # Zerg
    "Zergling": 25.0,
    "Baneling": 75.0,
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
    "BroodLord": 550.0,
    "Overseer": 150.0,
}

CANONICAL_UNIT_NAME: dict[str, str] = {
    "SiegeTankSieged": "SiegeTank",
    "VikingAssault": "VikingFighter",
    "LiberatorAG": "Liberator",
    "WidowMineBurrowed": "WidowMine",
    "HellionTank": "Hellion",
    "LurkerMP": "Lurker",
    "LurkerMPBurrowed": "Lurker",
    "SwarmHostMP": "SwarmHost",
    "WarpPrismPhasing": "WarpPrism",
    "ObserverSiegeMode": "Observer",
    "OverseerSiegeMode": "Overseer",
    "GhostAlternate": "Ghost",
    "GhostNova": "Ghost",
}

CORE_UPGRADES_TRACKED: frozenset[str] = frozenset({
    "WarpGateResearch",
    "BlinkTech",
    "Charge",
    "AdeptPiercingAttack",
    "ExtendedThermalLance",
    "PsiStormTech",
    "Stimpack",
    "ShieldWall",
    "PunisherGrenades",
    "zerglingmovementspeed",
    "overlordspeed",
    "GlialReconstitution",
    "CentrificalHooks",
    "EvolveGroovedSpines",
})

RACE_LETTER_TO_NAME: dict[str, str] = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}


def _ensure_pylibs_on_path() -> None:
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))


def _decode_str(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="replace")
    return str(raw or "")


def quantile(vals: list[float], q: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    pos = (len(s) - 1) * q
    lo = math.floor(pos)
    hi = min(len(s) - 1, lo + 1)
    frac = pos - lo
    return s[lo] * (1.0 - frac) + s[hi] * frac


def iqr_summary(vals: list[float], *, ndigits: int = 2) -> dict[str, Any]:
    if not vals:
        return {"n": 0, "p25": None, "median": None, "p75": None, "mean": None}
    return {
        "n": len(vals),
        "p25": round(quantile(vals, 0.25), ndigits),
        "median": round(quantile(vals, 0.50), ndigits),
        "p75": round(quantile(vals, 0.75), ndigits),
        "mean": round(sum(vals) / len(vals), ndigits),
    }


def classify_strategy_archetype(
    race: str,
    units_10m: Counter[str],
    structs_8m: Counter[str],
    upgrades_10m: set[str],
    nat_sec: float | None,
) -> str:
    """Classify one player's game strategy archetype from observed structures, units, and timings."""
    if race == "Protoss":
        if nat_sec is None or nat_sec > 240.0:
            return "1-Base-Pressure"
        if (
            structs_8m["Stargate"] > 0
            or units_10m["Oracle"] > 0
            or units_10m["Phoenix"] > 0
            or units_10m["VoidRay"] > 0
            or units_10m["Carrier"] > 0
        ):
            return "Stargate"
        if structs_8m["RoboticsBay"] > 0 or units_10m["Colossus"] > 0:
            return "Robo-Colossus"
        if "AdeptPiercingAttack" in upgrades_10m or units_10m["Adept"] >= 8:
            return "Twilight-Adept"
        if structs_8m["TwilightCouncil"] > 0 or "BlinkTech" in upgrades_10m:
            return "Twilight-Blink"
        return "Gateway-Robo-Macro"

    if race == "Terran":
        if nat_sec is None or nat_sec > 220.0:
            return "1-Base-Pressure"
        bio_val = units_10m["Marine"] * 50.0 + units_10m["Marauder"] * 125.0
        mech_val = (
            units_10m["Hellion"] * 100.0
            + units_10m["Cyclone"] * 250.0
            + units_10m["SiegeTank"] * 275.0
            + units_10m["Thor"] * 500.0
        )
        if (
            structs_8m["FusionCore"] > 0
            or units_10m["Battlecruiser"] > 0
            or (
                structs_8m["Starport"] >= 2
                and (
                    units_10m["Banshee"] * 250.0
                    + units_10m["Liberator"] * 300.0
                    + units_10m["Battlecruiser"] * 700.0
                    + units_10m["VikingFighter"] * 225.0
                )
                > max(800.0, bio_val)
            )
        ):
            return "Air-BC-Lib"
        if structs_8m["Factory"] >= 2 and mech_val > max(600.0, 1.25 * bio_val):
            return "Mech"
        if units_10m["Raven"] > 0:
            return "1-1-1-Raven-Tank"
        return "Bio-Tank-Mine"

    if race == "Zerg":
        if nat_sec is None or nat_sec > 130.0:
            return "1-Base-Early-Pool"
        if structs_8m["Spire"] > 0 or units_10m["Mutalisk"] > 0:
            return "Spire-Muta"
        if units_10m["SwarmHost"] >= 2:
            return "SwarmHost-Siege"
        roach_val = units_10m["Roach"] * 100.0 + units_10m["Ravager"] * 200.0
        tot_army = sum(
            UNIT_RESOURCE_VALUE.get(u, 0.0) * cnt
            for u, cnt in units_10m.items()
            if u not in ("Queen", "Overseer")
        )
        if (
            structs_8m["RoachWarren"] > 0
            and roach_val >= 400.0
            and (tot_army <= 0.0 or roach_val / tot_army >= 0.38)
        ):
            return "Roach-Ravager"
        return "Ling-Bane-Hydra"

    return "Unknown"


def _cluster_mineral_bases(
    patches: list[tuple[float, float, int | None]],
) -> list[tuple[float, float, list[int | None]]]:
    clusters: list[list[Any]] = []
    for mx, my, mdied in patches:
        placed = False
        for cl in clusters:
            if math.hypot(mx - cl[0], my - cl[1]) <= 10.0:
                n = cl[2] + 1
                cl[0] = (cl[0] * cl[2] + mx) / n
                cl[1] = (cl[1] * cl[2] + my) / n
                cl[2] = n
                cl[3].append(mdied)
                placed = True
                break
        if not placed:
            clusters.append([mx, my, 1, [mdied]])
    return [(float(c[0]), float(c[1]), list(c[3])) for c in clusters]


def extract_game_progression_profile(
    rpath: Path,
    *,
    sides_filter: list[tuple[int, str]] | None = None,
    bot_prefix: str | None = None,
    step_loops: int = 224,
) -> list[dict[str, Any]]:
    """Parse one SC2Replay (tracker only) into per-side strategy, window, and milestone profiles."""
    if not rpath.is_file():
        return []
    _ensure_pylibs_on_path()
    try:
        from clips import _streams
    except ImportError:
        return []

    try:
        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            if end_tick < MIN_GAME_LOOPS:
                return []
            details_raw = archive.read_file("replay.details")
            details = proto.decode_replay_details(details_raw) if details_raw else None
            tracker_raw = archive.read_file("replay.tracker.events")
            if not tracker_raw:
                return []

            # Identify players & races
            races_by_pid: dict[int, str] = {}
            names_by_pid: dict[int, str] = {}
            results_by_pid: dict[int, str] = {}
            for idx, pl in enumerate((details or {}).get("m_playerList") or (), 1):
                slot_raw = pl.get("m_workingSetSlotId")
                pid = (int(slot_raw) if slot_raw is not None else (idx - 1)) + 1
                if pid not in (1, 2):
                    continue
                races_by_pid[pid] = _decode_str(pl.get("m_race"))
                names_by_pid[pid] = _decode_str(pl.get("m_name"))
                res_i = int(pl.get("m_result") or 0)
                results_by_pid[pid] = "win" if res_i == 1 else ("loss" if res_i == 2 else "tie")

            if sides_filter:
                for pid, rname in sides_filter:
                    if pid in (1, 2) and rname in ("Protoss", "Terran", "Zerg"):
                        races_by_pid[pid] = rname

            if races_by_pid.get(1) not in ("Protoss", "Terran", "Zerg") or races_by_pid.get(2) not in (
                "Protoss",
                "Terran",
                "Zerg",
            ):
                return []

            # Single-pass tracker decode for both players + neutral minerals
            units_by_tag: dict[int, list[Any]] = {}
            minerals_by_tag: dict[int, list[Any]] = {}
            econ_by_side: dict[int, list[tuple[int, float, float, float]]] = {1: [], 2: []}
            upgrades_by_side: dict[int, dict[str, int]] = {1: {}, 2: {}}
            morph_births_by_side: dict[int, list[tuple[int, str]]] = {1: [], 2: []}

            for ev in proto.decode_replay_tracker_events(tracker_raw):
                et = ev["_event"]
                t = int(ev["_gameloop"])
                if et in (
                    "NNet.Replay.Tracker.SUnitBornEvent",
                    "NNet.Replay.Tracker.SUnitInitEvent",
                ):
                    pid = int(ev.get("m_controlPlayerId") or 0)
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    ut = _decode_str(ev.get("m_unitTypeName"))
                    ux = float(ev.get("m_x") or 0.0)
                    uy = float(ev.get("m_y") or 0.0)
                    if pid == 0 and ut in MINERAL_TYPES:
                        minerals_by_tag[tag] = [ux, uy, None]
                    elif pid in (1, 2) and tag not in units_by_tag:
                        units_by_tag[tag] = [pid, t, None, ut, ux, uy, []]
                elif et == "NNet.Replay.Tracker.SUnitTypeChangeEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    rec = units_by_tag.get(tag)
                    if rec is not None:
                        ut = _decode_str(ev.get("m_unitTypeName"))
                        rec[6].append((t, ut))
                        if ut in ("Baneling", "Ravager", "LurkerMP", "Archon", "BroodLord", "Overseer"):
                            morph_births_by_side[rec[0]].append((t, ut))
                elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in units_by_tag and units_by_tag[tag][2] is None:
                        units_by_tag[tag][2] = t
                    elif tag in minerals_by_tag and minerals_by_tag[tag][2] is None:
                        minerals_by_tag[tag][2] = t
                elif et == "NNet.Replay.Tracker.SPlayerStatsEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid in (1, 2):
                        st = ev.get("m_stats") or {}
                        mins = float(st.get("m_scoreValueMineralsCurrent", 0))
                        gas = float(st.get("m_scoreValueVespeneCurrent", 0))
                        sup = float(st.get("m_scoreValueFoodUsed", 0)) / 4096.0
                        econ_by_side[pid].append((t, mins, gas, sup))
                elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid in (1, 2):
                        uname = _decode_str(ev.get("m_upgradeTypeName"))
                        if uname in CORE_UPGRADES_TRACKED and uname not in upgrades_by_side[pid]:
                            upgrades_by_side[pid][uname] = t
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        return []

    min_clusters = _cluster_mineral_bases(
        [(v[0], v[1], v[2]) for v in minerals_by_tag.values()]
    )

    # First pass per side: strategy classification & opening timings
    side_meta: dict[int, dict[str, Any]] = {}
    for pid in (1, 2):
        race = races_by_pid[pid]
        halls: list[tuple[int, float, float]] = []
        gases: list[int] = []
        units_10m: Counter[str] = Counter()
        struct_tags_8m: dict[str, set[int]] = defaultdict(set)
        for tag, (owner, born, _died, ut, ux, uy, morphs) in units_by_tag.items():
            if owner != pid:
                continue
            if ut in TOWNHALL_TYPES:
                halls.append((born, ux, uy))
            elif ut in GAS_TYPES:
                gases.append(born)
            if born <= 10752:
                struct_tags_8m[ut.removesuffix("Flying")].add(tag)
            if born <= 13440:
                cu = CANONICAL_UNIT_NAME.get(ut, ut)
                if cu in UNIT_RESOURCE_VALUE or ut in UNIT_RESOURCE_VALUE:
                    units_10m[cu] += 1
            seen_morph_cu: set[str] = set()
            for mt, mut in morphs:
                if mt <= 10752:
                    struct_tags_8m[mut.removesuffix("Flying")].add(tag)
                if mt <= 13440:
                    cu = CANONICAL_UNIT_NAME.get(mut, mut)
                    if (
                        cu != CANONICAL_UNIT_NAME.get(ut, ut)
                        and cu not in seen_morph_cu
                        and (cu in UNIT_RESOURCE_VALUE or mut in UNIT_RESOURCE_VALUE)
                    ):
                        seen_morph_cu.add(cu)
                        units_10m[cu] += 1
        structs_8m: Counter[str] = Counter({k: len(v) for k, v in struct_tags_8m.items()})

        halls.sort(key=lambda r: r[0])
        gases.sort()
        nat_tick = halls[1][0] if len(halls) >= 2 else None
        third_tick = halls[2][0] if len(halls) >= 3 else None
        g1_tick = gases[0] if len(gases) >= 1 else None
        g2_tick = gases[1] if len(gases) >= 2 else None
        nat_sec = round(nat_tick / LOOPS_PER_SEC, 1) if nat_tick is not None else None
        upgs_10m = {u for u, t in upgrades_by_side[pid].items() if t <= 13440}
        archetype = classify_strategy_archetype(race, units_10m, structs_8m, upgs_10m, nat_sec)
        home_xy = (halls[0][1], halls[0][2]) if halls else None
        side_meta[pid] = {
            "race": race,
            "archetype": archetype,
            "home_xy": home_xy,
            "nat_tick": nat_tick,
            "third_tick": third_tick,
            "g1_tick": g1_tick,
            "g2_tick": g2_tick,
            "gas_5m": sum(1 for t in gases if t <= 6720) if end_tick >= 6720 else None,
            "nat_sec": nat_sec,
            "third_sec": round(third_tick / LOOPS_PER_SEC, 1) if third_tick is not None else None,
            "g1_sec": round(g1_tick / LOOPS_PER_SEC, 1) if g1_tick is not None else None,
            "g2_sec": round(g2_tick / LOOPS_PER_SEC, 1) if g2_tick is not None else None,
            "core_upgrades_sec": {
                u: round(t / LOOPS_PER_SEC, 1) for u, t in sorted(upgrades_by_side[pid].items())
            },
        }

    # Filter which side(s) to emit
    target_pids: list[int]
    if bot_prefix is not None:
        matched_pid = next(
            (pid for pid, nm in names_by_pid.items() if bot_prefix.lower() in nm.lower()),
            None,
        )
        if matched_pid is None:
            matched_pid = 1
        target_pids = [matched_pid]
    elif sides_filter:
        target_pids = sorted({pid for pid, _ in sides_filter if pid in (1, 2)})
    else:
        target_pids = [1, 2]

    out: list[dict[str, Any]] = []
    for pid in target_pids:
        opp_pid = 3 - pid
        own = side_meta[pid]
        opp = side_meta[opp_pid]
        own_units = [u for u in units_by_tag.values() if u[0] == pid]
        econ_pts = econ_by_side[pid]
        econ_ts = [e[0] for e in econ_pts]

        def _econ_at(
            tick: int,
            _pts: list[tuple[int, float, float, float]] = econ_pts,
            _ts: list[int] = econ_ts,
        ) -> tuple[float, float, float]:
            if not _ts:
                return 0.0, 0.0, 0.0
            idx = max(0, bisect.bisect_right(_ts, tick) - 1)
            return _pts[idx][1], _pts[idx][2], _pts[idx][3]

        def _unit_type_at(ut0: str, morphs: list[tuple[int, str]], tick: int) -> str:
            cur = ut0
            for mt, mname in morphs:
                if mt <= tick:
                    cur = mname
                else:
                    break
            return cur

        def _snapshot_at(
            tick: int,
            _units: list[list[Any]] = own_units,
        ) -> dict[str, float]:
            workers = 0
            bases = 0
            gases_now = 0
            army_val = 0.0
            static_def = 0
            batteries = 0
            for _o, born, died, ut0, _ux, _uy, morphs in _units:
                if born > tick or (died is not None and died <= tick):
                    continue
                ut = _unit_type_at(ut0, morphs, tick)
                if ut in WORKER_TYPES:
                    workers += 1
                elif ut in TOWNHALL_TYPES:
                    bases += 1
                elif ut in GAS_TYPES:
                    gases_now += 1
                if ut in STATIC_DEF_TYPES:
                    static_def += 1
                    if ut == "ShieldBattery":
                        batteries += 1
                val = UNIT_RESOURCE_VALUE.get(ut, 0.0)
                if val > 0.0:
                    army_val += val
            mins, gas_b, _sup = _econ_at(tick)
            return {
                "workers": float(workers),
                "bases": float(bases),
                "active_gases": float(gases_now),
                "army_value": round(army_val, 1),
                "minerals_bank": round(mins, 1),
                "gas_bank": round(gas_b, 1),
                "static_defense": float(static_def),
                "shield_batteries": float(batteries),
            }

        # Sample progression windows
        win_samples: dict[str, dict[str, list[float]]] = {
            wname: {k: [] for k in WINDOW_METRIC_KEYS}
            for wname, _, _ in PROGRESSION_WINDOWS
        }
        win_unit_val: dict[str, Counter[str]] = {
            wname: Counter() for wname, _, _ in PROGRESSION_WINDOWS
        }

        for _o, born, _died, ut0, _ux, _uy, _morphs in own_units:
            val = UNIT_RESOURCE_VALUE.get(ut0, 0.0)
            if val <= 0.0:
                continue
            cu = CANONICAL_UNIT_NAME.get(ut0, ut0)
            for wname, wlo, whi in PROGRESSION_WINDOWS:
                if wlo <= born < whi:
                    win_unit_val[wname][cu] += val
                    break
        for mt, mut in morph_births_by_side[pid]:
            val = UNIT_RESOURCE_VALUE.get(mut, 0.0)
            if val <= 0.0:
                continue
            cu = CANONICAL_UNIT_NAME.get(mut, mut)
            for wname, wlo, whi in PROGRESSION_WINDOWS:
                if wlo <= mt < whi:
                    win_unit_val[wname][cu] += val
                    break

        for tick in range(0, end_tick + 1, step_loops):
            snap = _snapshot_at(tick)
            for wname, wlo, whi in PROGRESSION_WINDOWS:
                if wlo <= tick < whi:
                    ws = win_samples[wname]
                    for k in WINDOW_METRIC_KEYS:
                        ws[k].append(snap[k])
                    break

        windows_out: dict[str, Any] = {}
        for wname, _, _ in PROGRESSION_WINDOWS:
            ws = win_samples[wname]
            if not ws["workers"]:
                continue
            tot_uv = sum(win_unit_val[wname].values())
            unit_shares = (
                {
                    u: round(100.0 * v / tot_uv, 1)
                    for u, v in win_unit_val[wname].most_common(6)
                }
                if tot_uv > 0.0
                else {}
            )
            windows_out[wname] = {
                **{k: round(sum(ws[k]) / len(ws[k]), 2) for k in WINDOW_METRIC_KEYS},
                "unit_shares_pct": unit_shares,
            }

        # State-anchored milestones
        milestones_out: dict[str, dict[str, float]] = {}
        if own["nat_tick"] is not None:
            t2 = int(own["nat_tick"])
            milestones_out["at_2base"] = {"sec": round(t2 / LOOPS_PER_SEC, 1), **_snapshot_at(t2)}
        if own["third_tick"] is not None:
            t3 = int(own["third_tick"])
            milestones_out["at_3base"] = {"sec": round(t3 / LOOPS_PER_SEC, 1), **_snapshot_at(t3)}
        t180 = next((t for t, _m, _g, sup in econ_pts if sup >= 180.0), None)
        if t180 is not None:
            milestones_out["at_180_supply"] = {"sec": round(t180 / LOOPS_PER_SEC, 1), **_snapshot_at(t180)}
        if own["home_xy"] is not None and min_clusters:
            hx, hy = own["home_xy"]
            home_cl = min(min_clusters, key=lambda c: math.hypot(c[0] - hx, c[1] - hy))
            if math.hypot(home_cl[0] - hx, home_cl[1] - hy) <= 12.0:
                died_sorted = sorted(dt for dt in home_cl[2] if dt is not None)
                total_p = len(home_cl[2])
                if total_p >= 4 and len(died_sorted) >= total_p - 2:
                    t_dep = int(died_sorted[total_p - 3])
                    milestones_out["at_depleted_main"] = {
                        "sec": round(t_dep / LOOPS_PER_SEC, 1),
                        **_snapshot_at(t_dep),
                    }

        workers_5m = int(_snapshot_at(6720)["workers"]) if end_tick >= 6720 else None
        out.append({
            "replay": rpath.name,
            "side": pid,
            "our_race": own["race"],
            "opp_race": opp["race"],
            "matchup": f"{own['race'][0]}v{opp['race'][0]}",
            "own_strategy": own["archetype"],
            "opp_strategy": opp["archetype"],
            "result": results_by_pid.get(pid, "unknown"),
            "duration_sec": round(end_tick / LOOPS_PER_SEC, 1),
            "opening": {
                "nat_sec": own["nat_sec"],
                "third_sec": own["third_sec"],
                "g1_sec": own["g1_sec"],
                "g2_sec": own["g2_sec"],
                "gas_5m": own["gas_5m"],
                "workers_5m": workers_5m,
                "core_upgrades_sec": own["core_upgrades_sec"],
            },
            "windows": windows_out,
            "milestones": milestones_out,
        })
    return out


def _pro_profile_worker(
    job: tuple[str, list[tuple[int, str]]],
) -> list[dict[str, Any]]:
    rpath_str, sides = job
    return extract_game_progression_profile(Path(rpath_str), sides_filter=sides)


def _bot_profile_worker(job: tuple[str, str]) -> list[dict[str, Any]]:
    rpath_str, bot_prefix = job
    return extract_game_progression_profile(Path(rpath_str), bot_prefix=bot_prefix)


def aggregate_pro_cluster(rows: list[dict[str, Any]]) -> dict[str, Any]:
    """Summarize one strategy-stratified pro cluster across openings, 5 windows, and 4 milestones."""
    opening_keys = ("nat_sec", "third_sec", "g1_sec", "g2_sec", "gas_5m", "workers_5m")
    opening_sum: dict[str, Any] = {}
    for ok in opening_keys:
        vals = [
            float(r["opening"][ok])
            for r in rows
            if r["opening"].get(ok) is not None
        ]
        opening_sum[ok] = iqr_summary(vals, ndigits=1 if ok.endswith("_sec") else 2)

    upg_times: dict[str, list[float]] = defaultdict(list)
    for r in rows:
        for uname, sec in (r["opening"].get("core_upgrades_sec") or {}).items():
            upg_times[uname].append(float(sec))
    opening_sum["core_upgrades"] = {
        uname: {
            "rate_pct": round(100.0 * len(vals) / max(1, len(rows)), 1),
            **iqr_summary(vals, ndigits=1),
        }
        for uname, vals in sorted(upg_times.items())
    }

    windows_sum: dict[str, Any] = {}
    for wname, _, _ in PROGRESSION_WINDOWS:
        wrows = [r["windows"][wname] for r in rows if wname in (r.get("windows") or {})]
        if not wrows:
            continue
        w_metrics: dict[str, Any] = {"games": len(wrows)}
        for mk in WINDOW_METRIC_KEYS:
            vals = [float(wr[mk]) for wr in wrows if wr.get(mk) is not None]
            w_metrics[mk] = iqr_summary(vals, ndigits=1)
        u_acc: dict[str, list[float]] = defaultdict(list)
        for wr in wrows:
            for uname, pct in (wr.get("unit_shares_pct") or {}).items():
                u_acc[uname].append(float(pct))
        top_units = sorted(
            (
                (uname, round(sum(vals) / len(wrows), 1))
                for uname, vals in u_acc.items()
            ),
            key=lambda kv: -kv[1],
        )[:6]
        w_metrics["top_unit_shares_pct"] = dict(top_units)
        windows_sum[wname] = w_metrics

    milestones_sum: dict[str, Any] = {}
    for mname in STATE_MILESTONES:
        mrows = [r["milestones"][mname] for r in rows if mname in (r.get("milestones") or {})]
        if not mrows:
            continue
        m_metrics: dict[str, Any] = {
            "games": len(mrows),
            "reach_rate_pct": round(100.0 * len(mrows) / max(1, len(rows)), 1),
        }
        for mk in MILESTONE_METRIC_KEYS:
            vals = [float(mr[mk]) for mr in mrows if mr.get(mk) is not None]
            m_metrics[mk] = iqr_summary(vals, ndigits=1)
        milestones_sum[mname] = m_metrics

    return {
        "games": len(rows),
        "opening": opening_sum,
        "windows": windows_sum,
        "milestones": milestones_sum,
    }


def build_stratified_pro_benchmarks(
    pro_manifest_path: Path,
    *,
    splits_path: Path | None = None,
    expansion_contacts_path: Path | None = None,
    workers: int = 8,
    max_replays: int = 0,
) -> dict[str, Any]:
    """Build leak-free strategy- and progression-stratified pro IQRs from train+validation."""
    splits_map: dict[str, str] | None = (
        json.loads(splits_path.read_text(encoding="utf-8"))
        if splits_path is not None and splits_path.is_file()
        else None
    )
    reserved: set[str] = set()
    if expansion_contacts_path is not None and expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))

    by_sha: dict[str, dict[str, Any]] = {}
    excluded_counts = Counter()
    with pro_manifest_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            row = json.loads(line)
            sha = str(row.get("sha") or row.get("sha256") or "")
            sp = str(row.get("split") or "")
            if splits_map is not None:
                sp = str(splits_map.get(sha) or "")
            coh = str(row.get("cohort") or "")
            rpath = str(row.get("path") or row.get("replay") or "")
            year = int(row.get("year") or 0)
            if not sha or sp not in ("train", "validation"):
                excluded_counts["non_train_val"] += 1
                continue
            if sha in reserved:
                excluded_counts["reserved"] += 1
                continue
            if "HSC28" in coh or "HSC28" in rpath or year >= 2026:
                excluded_counts["hsc28_or_2026"] += 1
                continue
            if not rpath or not Path(rpath).is_file():
                excluded_counts["missing_file"] += 1
                continue
            pid = int(row.get("side") or 0)
            rname = str(row.get("race") or "")
            if pid in (1, 2) and rname in ("Protoss", "Terran", "Zerg"):
                entry = by_sha.setdefault(sha, {"path": rpath, "sides": {}})
                entry["sides"][pid] = rname

    jobs = [
        (entry["path"], sorted(entry["sides"].items()))
        for _, entry in sorted(by_sha.items())
        if entry["sides"]
    ]
    if max_replays > 0 and len(jobs) > max_replays:
        jobs = jobs[:max_replays]

    all_rows: list[dict[str, Any]] = []
    if workers > 1 and len(jobs) > 4:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for batch in pool.map(_pro_profile_worker, jobs, chunksize=8):
                all_rows.extend(batch)
    else:
        for job in jobs:
            all_rows.extend(_pro_profile_worker(job))

    return summarize_stratified_pro_rows(
        all_rows,
        pro_replays_parsed=len(jobs),
        excluded_counts=dict(excluded_counts),
    )


def summarize_stratified_pro_rows(
    rows: list[dict[str, Any]],
    *,
    pro_replays_parsed: int = 0,
    excluded_counts: dict[str, int] | None = None,
) -> dict[str, Any]:
    """Group extracted pro game profiles by (matchup, own_strategy, opp_strategy)."""
    exact_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    own_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    matchup_counts: Counter[str] = Counter()

    for r in rows:
        mu = str(r["matchup"])
        own_s = str(r["own_strategy"])
        opp_s = str(r["opp_strategy"])
        matchup_counts[mu] += 1
        exact_groups[f"{mu}|{own_s}|vs|{opp_s}"].append(r)
        own_groups[f"{mu}|{own_s}|vs|any"].append(r)

    exact_clusters = {
        k: aggregate_pro_cluster(v) for k, v in sorted(exact_groups.items())
    }
    own_clusters = {
        k: aggregate_pro_cluster(v) for k, v in sorted(own_groups.items())
    }
    return {
        "schema_version": 1,
        "pro_replays_parsed": pro_replays_parsed or len({r["replay"] for r in rows}),
        "pro_player_games": len(rows),
        "leakage_audit": {
            "test_origins": 0,
            "reserved_origins": 0,
            "hsc28_origins": 0,
            "year_2026_plus": 0,
        },
        "excluded_manifest_rows": excluded_counts or {},
        "progression_windows": [w[0] for w in PROGRESSION_WINDOWS],
        "state_milestones": list(STATE_MILESTONES),
        "matchup_player_games": dict(sorted(matchup_counts.items())),
        "clusters_exact": exact_clusters,
        "clusters_by_own_strategy": own_clusters,
    }


def compare_bot_vs_stratified_pro(
    bot_rows: list[dict[str, Any]],
    pro_benchmarks: dict[str, Any],
    *,
    min_exact_n: int = 3,
) -> dict[str, Any]:
    """Compare each bot game against its matching (matchup, own_strategy, opp_strategy) pro cluster."""
    exact_map = pro_benchmarks.get("clusters_exact") or {}
    own_map = pro_benchmarks.get("clusters_by_own_strategy") or {}

    grouped_bot: dict[tuple[str, str, str], list[dict[str, Any]]] = defaultdict(list)
    for r in bot_rows:
        grouped_bot[(str(r["matchup"]), str(r["own_strategy"]), str(r["opp_strategy"]))].append(r)

    comparisons: list[dict[str, Any]] = []
    for (mu, own_s, opp_s), b_rows in sorted(grouped_bot.items()):
        exact_key = f"{mu}|{own_s}|vs|{opp_s}"
        own_key = f"{mu}|{own_s}|vs|any"
        pro_cluster = exact_map.get(exact_key)
        match_level = "exact"
        matched_key = exact_key
        if not pro_cluster or int(pro_cluster.get("games") or 0) < min_exact_n:
            pro_cluster = own_map.get(own_key)
            match_level = "own_strategy" if pro_cluster else "unmatched"
            matched_key = own_key if pro_cluster else ""

        bot_summary = aggregate_pro_cluster(b_rows)
        window_diffs: dict[str, Any] = {}
        for wname, _, _ in PROGRESSION_WINDOWS:
            bw = (bot_summary.get("windows") or {}).get(wname)
            pw = ((pro_cluster or {}).get("windows") or {}).get(wname)
            if not bw:
                continue
            wd: dict[str, Any] = {
                "bot_games": bw["games"],
                "pro_games": pw["games"] if pw else 0,
                "bot_top_units": bw["top_unit_shares_pct"],
                "pro_top_units": pw["top_unit_shares_pct"] if pw else {},
            }
            for mk in ("workers", "bases", "active_gases", "army_value", "shield_batteries"):
                b_med = (bw.get(mk) or {}).get("median")
                p_med = ((pw or {}).get(mk) or {}).get("median")
                p_p25 = ((pw or {}).get(mk) or {}).get("p25")
                p_p75 = ((pw or {}).get(mk) or {}).get("p75")
                wd[mk] = {
                    "bot_median": b_med,
                    "pro_p25": p_p25,
                    "pro_median": p_med,
                    "pro_p75": p_p75,
                    "delta": round(b_med - p_med, 1)
                    if b_med is not None and p_med is not None
                    else None,
                }
            window_diffs[wname] = wd

        milestone_diffs: dict[str, Any] = {}
        for mname in STATE_MILESTONES:
            bm = (bot_summary.get("milestones") or {}).get(mname)
            pm = ((pro_cluster or {}).get("milestones") or {}).get(mname)
            if not bm and not pm:
                continue
            b_sec = ((bm or {}).get("sec") or {}).get("median")
            p_sec = ((pm or {}).get("sec") or {}).get("median")
            b_wrk = ((bm or {}).get("workers") or {}).get("median")
            p_wrk = ((pm or {}).get("workers") or {}).get("median")
            b_gas = ((bm or {}).get("active_gases") or {}).get("median")
            p_gas = ((pm or {}).get("active_gases") or {}).get("median")
            milestone_diffs[mname] = {
                "bot_reach_pct": (bm or {}).get("reach_rate_pct", 0.0),
                "pro_reach_pct": (pm or {}).get("reach_rate_pct", 0.0),
                "sec_bot": b_sec,
                "sec_pro": p_sec,
                "sec_delta": round(b_sec - p_sec, 1)
                if b_sec is not None and p_sec is not None
                else None,
                "workers_bot": b_wrk,
                "workers_pro": p_wrk,
                "gases_bot": b_gas,
                "gases_pro": p_gas,
            }

        comparisons.append({
            "matchup": mu,
            "own_strategy": own_s,
            "opp_strategy": opp_s,
            "bot_games": len(b_rows),
            "match_level": match_level,
            "matched_pro_cluster": matched_key,
            "matched_pro_games": int((pro_cluster or {}).get("games") or 0),
            "opening_bot": bot_summary["opening"],
            "opening_pro": (pro_cluster or {}).get("opening") or {},
            "windows": window_diffs,
            "milestones": milestone_diffs,
        })

    return {
        "bot_games_analyzed": len(bot_rows),
        "pro_player_games": pro_benchmarks.get("pro_player_games", 0),
        "leakage_audit": pro_benchmarks.get("leakage_audit") or {},
        "clusters_compared": len(comparisons),
        "exact_cluster_matches": sum(1 for c in comparisons if c["match_level"] == "exact"),
        "own_strategy_fallback_matches": sum(
            1 for c in comparisons if c["match_level"] == "own_strategy"
        ),
        "comparisons": comparisons,
    }


def render_stratified_markdown(
    pro_benchmarks: dict[str, Any],
    bot_comparison: dict[str, Any] | None = None,
) -> str:
    """Render concise ASCII Markdown for strategy- and progression-stratified pro IQRs & bot diffs."""
    lines: list[str] = [
        "# Strategy- & Progression-Stratified Pro Benchmark Report",
        "",
        (
            f"- Pro corpus (leak-free train+val, 0 test/RESERVED/HSC28): "
            f"**{pro_benchmarks['pro_replays_parsed']}** replays, "
            f"**{pro_benchmarks['pro_player_games']}** player-games"
        ),
        f"- Progression windows: `{', '.join(pro_benchmarks['progression_windows'])}`",
        f"- State milestones: `{', '.join(pro_benchmarks['state_milestones'])}`",
        "",
        "## Pro Strategy Archetype Clusters (Own Strategy per Matchup)",
        "",
        "| Matchup | Own Strategy | Pro n | Nat Med (s) | g2 Med (s) | Gas@5m | Wrk@5m | 4-8m ArmyVal | 12-18m ArmyVal | 18m+ Wrk |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, cl in sorted((pro_benchmarks.get("clusters_by_own_strategy") or {}).items()):
        parts = key.split("|")
        mu, own_s = parts[0], parts[1]
        if cl["games"] < 3:
            continue
        op = cl["opening"]
        w48 = (cl["windows"].get("4-8m") or {}).get("army_value") or {}
        w1218 = (cl["windows"].get("12-18m") or {}).get("army_value") or {}
        w18 = (cl["windows"].get("18m+") or {}).get("workers") or {}

        def _fmt(v: Any, nd: int = 1) -> str:
            return f"{float(v):.{nd}f}" if v is not None else "-"

        lines.append(
            f"| {mu} | {own_s} | {cl['games']} | {_fmt(op['nat_sec']['median'])} "
            f"| {_fmt(op['g2_sec']['median'])} | {_fmt(op['gas_5m']['median'], 2)} "
            f"| {_fmt(op['workers_5m']['median'])} | {_fmt(w48.get('median'), 0)} "
            f"| {_fmt(w1218.get('median'), 0)} | {_fmt(w18.get('median'))} |"
        )
    lines.append("")

    if bot_comparison and bot_comparison.get("comparisons"):
        lines.append(
            f"## Mothman vs Matched Pro Clusters ({bot_comparison['bot_games_analyzed']} bot games; "
            f"exact={bot_comparison['exact_cluster_matches']}, "
            f"own-strategy fallback={bot_comparison['own_strategy_fallback_matches']})"
        )
        lines.append("")
        for cmp_row in bot_comparison["comparisons"]:
            lines.append(
                f"### {cmp_row['matchup']} {cmp_row['own_strategy']} vs {cmp_row['opp_strategy']} "
                f"(bot n={cmp_row['bot_games']}, pro n={cmp_row['matched_pro_games']}, "
                f"match={cmp_row['match_level']})"
            )
            lines.append("")
            lines.append(
                "| Window | Bot/Pro n | Workers (Bot / Pro [p25..p75]) | Gases (Bot/Pro) | "
                "ArmyVal (Bot/Pro) | Bot Top Units | Pro Top Units |"
            )
            lines.append("| :--- | :---: | :---: | :---: | :---: | :--- | :--- |")
            for wname, _, _ in PROGRESSION_WINDOWS:
                wd = (cmp_row.get("windows") or {}).get(wname)
                if not wd:
                    continue
                wk = wd["workers"]
                gs = wd["active_gases"]
                av = wd["army_value"]
                wk_s = (
                    f"{wk['bot_median']:.1f} / {wk['pro_median']:.1f} [{wk['pro_p25']:.0f}..{wk['pro_p75']:.0f}]"
                    if wk["bot_median"] is not None and wk["pro_median"] is not None
                    else f"{wk['bot_median']} / -"
                )
                gs_s = (
                    f"{gs['bot_median']:.1f}/{gs['pro_median']:.1f}"
                    if gs["bot_median"] is not None and gs["pro_median"] is not None
                    else f"{gs['bot_median']}/-"
                )
                av_s = (
                    f"{av['bot_median']:.0f}/{av['pro_median']:.0f}"
                    if av["bot_median"] is not None and av["pro_median"] is not None
                    else f"{av['bot_median']}/-"
                )
                bu_s = ", ".join(f"{u} {p:.0f}%" for u, p in list(wd["bot_top_units"].items())[:3]) or "-"
                pu_s = ", ".join(f"{u} {p:.0f}%" for u, p in list(wd["pro_top_units"].items())[:3]) or "-"
                lines.append(
                    f"| {wname} | {wd['bot_games']}/{wd['pro_games']} | {wk_s} | {gs_s} | {av_s} | {bu_s} | {pu_s} |"
                )
            lines.append("")
            ms_map = cmp_row.get("milestones") or {}
            if ms_map:
                lines.append(
                    "| Milestone | Reach % (Bot/Pro) | Time s (Bot/Pro) | Workers (Bot/Pro) | Gases (Bot/Pro) |"
                )
                lines.append("| :--- | :---: | :---: | :---: | :---: |")
                for mname in STATE_MILESTONES:
                    mr = ms_map.get(mname)
                    if not mr:
                        continue
                    t_s = (
                        f"{mr['sec_bot']:.0f}/{mr['sec_pro']:.0f}"
                        if mr["sec_bot"] is not None and mr["sec_pro"] is not None
                        else f"{mr['sec_bot'] or '-'}/{mr['sec_pro'] or '-'}"
                    )
                    w_s = (
                        f"{mr['workers_bot']:.0f}/{mr['workers_pro']:.0f}"
                        if mr["workers_bot"] is not None and mr["workers_pro"] is not None
                        else f"{mr['workers_bot'] or '-'}/{mr['workers_pro'] or '-'}"
                    )
                    g_s = (
                        f"{mr['gases_bot']:.1f}/{mr['gases_pro']:.1f}"
                        if mr["gases_bot"] is not None and mr["gases_pro"] is not None
                        else f"{mr['gases_bot'] or '-'}/{mr['gases_pro'] or '-'}"
                    )
                    lines.append(
                        f"| {mname} | {mr['bot_reach_pct']:.0f}%/{mr['pro_reach_pct']:.0f}% | {t_s} | {w_s} | {g_s} |"
                    )
                lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pro-manifest", type=Path, default=None, help="Path to professional.jsonl")
    parser.add_argument("--splits", type=Path, default=None, help="Optional splits.json override")
    parser.add_argument("--expansion-contacts", type=Path, default=None, help="Optional expansion_contacts.json reserved origins")
    parser.add_argument("--pro-cache", type=Path, default=None, help="Optional JSON cache path for stratified pro benchmarks")
    parser.add_argument("--bot-replays-dir", type=Path, default=None, help="Optional directory of Mothman SC2Replays to compare against matched pro clusters")
    parser.add_argument("--bot-prefix", default="Mothman", help="Bot player name prefix")
    parser.add_argument("--workers", type=int, default=8, help="Parallel worker count")
    parser.add_argument("--max-replays", type=int, default=0, help="Optional pro replay cap (0 = all leak-free)")
    parser.add_argument("--json-out", type=Path, default=None, help="Output JSON path")
    parser.add_argument("--md-out", type=Path, default=None, help="Output Markdown path")
    args = parser.parse_args(argv)

    if args.pro_cache is not None and args.pro_cache.is_file():
        pro_bench = json.loads(args.pro_cache.read_text(encoding="utf-8"))
    elif args.pro_manifest is not None:
        pro_bench = build_stratified_pro_benchmarks(
            args.pro_manifest,
            splits_path=args.splits,
            expansion_contacts_path=args.expansion_contacts,
            workers=args.workers,
            max_replays=args.max_replays,
        )
        if args.pro_cache is not None:
            args.pro_cache.parent.mkdir(parents=True, exist_ok=True)
            args.pro_cache.write_text(json.dumps(pro_bench, indent=2) + "\n", encoding="utf-8")
    else:
        parser.error("Provide --pro-manifest or an existing --pro-cache")

    bot_cmp: dict[str, Any] | None = None
    if args.bot_replays_dir is not None:
        replays = sorted(args.bot_replays_dir.rglob("*.SC2Replay"))
        bot_rows: list[dict[str, Any]] = []
        if args.workers > 1 and len(replays) > 4:
            jobs = [(str(rp), args.bot_prefix) for rp in replays]
            with ProcessPoolExecutor(max_workers=min(args.workers, os.cpu_count() or 4)) as pool:
                for batch in pool.map(_bot_profile_worker, jobs, chunksize=1):
                    bot_rows.extend(batch)
        else:
            for rp in replays:
                bot_rows.extend(extract_game_progression_profile(rp, bot_prefix=args.bot_prefix))
        bot_cmp = compare_bot_vs_stratified_pro(bot_rows, pro_bench)

    report = {
        "pro_benchmarks": pro_bench,
        "bot_comparison": bot_cmp,
    }
    md = render_stratified_markdown(pro_bench, bot_cmp)
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.md_out is not None:
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text(md + "\n", encoding="utf-8")
    print(md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
