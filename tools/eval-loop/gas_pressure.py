"""Paired gas, opening and defense drills. Seeds identify the inspiring ladder games."""

import argparse
import json
from collections import Counter
from itertools import pairwise, zip_longest
from math import dist
from pathlib import Path
from statistics import mean

from assault_study import frames, replay, score
from breakoff_review import SETTINGS
from formation_trial import release_caps
from native_match import resolve_map, run_match
from native_opening import sha256
from opening_parity import ARMY, MINUTE, WORKER
from play_review import parse

# Offsets are relative to the initial town hall. Each group arrives on one tick.
CASES = {
    5229413: (
        "LeyLinesAIE_v3",
        "Terran",
        "Zerg",
        False,
        10560,
        [(105, 10, 6, -29), (110, 3, -5, 2)],
    ),
    5230256: (
        "UltraloveAIE_v2",
        "Protoss",
        "Terran",
        False,
        10960,
        [(48, 6, 22, -4), (51, 2, 22, -4)],
    ),
    5230724: (
        "TorchesAIE_v4",
        "Zerg",
        "Terran",
        False,
        10480,
        [(48, 6, -6, 0), (48, 4, -25, -2)],
    ),
    5231300: ("PylonAIE_v4", "Zerg", "Protoss", True, 11520, [(74, 4, -22, -2)]),
}


# One destination receives miners as the second wave reaches it.
# Vary the timing without changing the map, start or scripted force.
TWO_BASES = [(105, 24, -64, -7), (105, 10, -19, 35)]
TRANSFERS = {
    "both": (5229448, 10752, TWO_BASES),
    "early": (5229448, 10592, TWO_BASES),
    "late": (5229448, 10912, TWO_BASES),
    "incoming": (5229448, 10752, TWO_BASES[1:]),
    "single": (5229448, 10752, [(105, 32, -64, -7)]),
    "roaches": (5229448, 10752, [(110, 4, -19, 35)]),
    "stalkers": (5230276, 10944, [(74, 10, -38, -48)]),
    "mixed": (5230276, 10944, [(74, 6, -38, -48), (73, 4, 7, -27)]),
}
TRANSFER_STARTS = {
    5229448: ("PylonAIE_v4", "Zerg"),
    5230276: ("LeyLinesAIE_v3", "Protoss"),
}


# Local reconstructions. The enemy computer plays its usual race, even
# when the drill injects Terran units to test another map and base layout.
MINE_STARTS = {
    5229679: ("PylonAIE_v4", "Protoss", "Terran"),
    5229448: ("PylonAIE_v4", "Terran", "Zerg"),
    5230276: ("LeyLinesAIE_v3", "Terran", "Protoss"),
    5229046: ("UltraloveAIE_v2", "Zerg", "Zerg"),
    5229483: ("IncorporealAIE_v4", "Protoss", "Zerg"),
}
# Game loop, mode, count and displacement from the starting hall.
MINES = {
    "one": (5229679, [(10752, 500, 1, 4, 1)]),
    "pair": (5229679, [(10752, 500, 2, 5, -3), (10976, 500, 2, 3, -5)]),
    "repeat": (5229679, [(10752, 500, 4, 4, -4), (11424, 500, 3, 3, -5)]),
    "three": (
        5229679,
        [(10752, 500, 3, 4, -4), (11648, 500, 3, 3, -5), (12432, 500, 3, 4, 1)],
    ),
    "group": (5229679, [(6720, 500, 7, 4, -3)]),
    "mobile": (5229679, [(6720, 498, 5, 6, -3), (6944, 498, 3, 2, -5)]),
    "early": (5229679, [(6720, 500, 4, 5, -3), (6944, 500, 3, 3, -5)]),
    "spaced": (5229679, [(6720, 500, 4, 5, -3), (7400, 500, 3, 3, -5)]),
    "pylon": (5229448, [(10304, 500, 3, 4, -3), (10976, 500, 3, 3, -5)]),
    "ley": (5230276, [(10304, 500, 3, 4, 3), (10976, 500, 3, 3, 5)]),
    "ultralove": (5229046, [(10304, 500, 3, -4, -3), (10976, 500, 3, -3, -5)]),
    "incorporeal": (5229483, [(10304, 500, 3, 4, -3), (10976, 500, 3, 3, -5)]),
}


# Attack the natural while production grows. Offsets are relative to the main.
PRODUCTION_STARTS = {
    5229465: ("IncorporealAIE_v4", "Zerg", 110, -31, 4),
    5228800: ("MagannathaAIE_v2", "Zerg", 110, -29, -7),
    5233356: ("PersephoneAIE_v4", "Terran", 48, 31, -5),
}
# Seed, units per attack, arrival loops.
OPENING_WAVES = range(6912, 11904, 672)
PRODUCTION = {
    "incorporeal": (5229465, 2, OPENING_WAVES),
    "incorporeal-heavy": (5229465, 4, OPENING_WAVES),
    "magannatha": (5228800, 2, OPENING_WAVES),
    "magannatha-heavy": (5228800, 4, OPENING_WAVES),
    "persephone": (5233356, 4, OPENING_WAVES),
    "magannatha-late": (5228800, 3, range(8352, 12800, 448)),
    "magannatha-frequent": (5228800, 2, range(9120, 12800, 336)),
    "incorporeal-frequent": (5229465, 2, range(9120, 12800, 336)),
    "incorporeal-late": (5229465, 3, range(8688, 12800, 672)),
    "persephone-late": (5233356, 6, range(8352, 12800, 448)),
}


# Recreate the growing Reaper pressure from 5232806 and 5232149 on two
# existing starts. Keep the approach fixed across races, with no camera limit.
REAPERS = {
    f"{name}-{race.lower()}": (seed, race)
    for name, seed in (("incorporeal", 5229465), ("persephone", 5233356))
    for race in ("Terran", "Protoss", "Zerg")
}
REAPER_WAVES = ((3584, 2), (4480, 3), (5376, 4))
# Stress the interval between a first Marine and a first Reaper.
EARLY_REAPERS = {
    "incorporeal": (5229465, "Terran"),
    "persephone": (5233356, "Terran"),
    "magannatha": (5228800, "Terran"),
}
EARLY_WAVES = ((2368, 2), (3264, 2))

# Flank offsets from each spawn's starting town hall. These are synthetic attacks.
RAID_END = 5040
FOLLOW_THROUGH = (4928, 7616)
FOUNDATION_STARTS = {
    "incorporeal-5229465": (5229465, "IncorporealAIE_v4", -30, 8),
    "persephone": (5233356, "PersephoneAIE_v4", 31, -3),
    "magannatha": (5228800, "MagannathaAIE_v2", -28, -3),
    "ultralove": (5232149, "UltraloveAIE_v2", 31, 2),
    "torches": (5233450, "TorchesAIE_v4", -33, 9),
    "leylines": (5232806, "LeyLinesAIE_v3", 4, 34),
    "acropolis": (5233444, "AcropolisAIE", -3, 31),
    "incorporeal-5232998": (5232998, "IncorporealAIE_v4", 30, -8),
}
FOUNDATION_PATTERNS = {
    "wide": (2608, 49, 2),
    "delayed": (2800, 49, 2),
    "blind": (3024, 51, 2),
    "simultaneous": (2608, 49, 2),
}
FOUNDATION_RAIDS = {
    f"{name}-{pattern}-{race.lower()}": (seed, race, level, pattern, x, y)
    for name, (seed, level, x, y) in FOUNDATION_STARTS.items()
    for pattern in FOUNDATION_PATTERNS
    for race in ("Terran", "Protoss", "Zerg")
}


def trial(
    arena,
    binary,
    folder,
    seed,
    *,
    transfer=None,
    mines=None,
    production=None,
    reapers=None,
    early_reapers=None,
    foundation_raids=None,
    follow_through=False,
    caps=None,
):
    families = (transfer, mines, production, reapers, early_reapers, foundation_raids)
    if sum(v is not None for v in families) > 1:
        raise ValueError("Choose one drill family")
    if follow_through and foundation_raids is None:
        raise ValueError("Follow-through requires a foundation raid")
    if caps is None:
        caps = list(map(int, release_caps()))
    if foundation_raids is not None:
        expected, race, level, pattern, x, y = FOUNDATION_RAIDS[foundation_raids]
        if seed != expected:
            raise ValueError("Wrong start for foundation raid")
        opponent, rush, start = "Terran", False, 4
        limit = FOLLOW_THROUGH[-1] if follow_through else RAID_END
        tick, kind, count = FOUNDATION_PATTERNS[pattern]
        arrivals = [(tick, kind, count, x, y)]
        if pattern == "simultaneous":
            arrivals.append((tick, 49, 1, 5, 2))
        family = "follow_through" if follow_through else "foundation_raids"
        folder = folder / family / foundation_raids
    elif reapers is not None or early_reapers is not None:
        early = early_reapers is not None
        expected, race = EARLY_REAPERS[early_reapers] if early else REAPERS[reapers]
        if seed != expected:
            raise ValueError("Wrong start for Reaper drill")
        level, _, _, x, y = PRODUCTION_STARTS[seed]
        opponent, rush, limit, start = "Terran", False, 5376 if early else 7616, 4
        waves = EARLY_WAVES if early else REAPER_WAVES
        arrivals = [(t, 49, count, x, y) for t, count in waves]
        folder = (
            folder / "early_reapers" / early_reapers
            if early
            else folder / "reapers" / reapers
        )
    elif production is not None:
        expected, count, times = PRODUCTION[production]
        if seed != expected:
            raise ValueError("Wrong start for production drill")
        level, opponent, kind, x, y = PRODUCTION_STARTS[seed]
        race, rush, limit, start = "Terran", False, 13440, 2800
        arrivals = [(t, kind, count, x, y) for t in times]
        folder = folder / "production" / production
    elif mines is not None:
        expected, arrivals = MINES[mines]
        if seed != expected:
            raise ValueError("Wrong start for mine drill")
        level, race, opponent = MINE_STARTS[seed]
        rush = False
        limit, start = (14448, 9856) if arrivals[0][0] >= 10080 else (10080, 5952)
        folder = folder / "mines" / mines
    else:
        if transfer is None:
            level, race, opponent, rush, tick, groups = CASES[seed]
            limit, start = 14784, 2600
        else:
            expected, tick, groups = TRANSFERS[transfer]
            if seed != expected:
                raise ValueError("Wrong start for transfer drill")
            level, opponent = TRANSFER_STARTS[seed]
            race, rush, limit, start = "Terran", False, 13440, 8200
            folder = folder / transfer
        arrivals = [(tick, *group) for group in groups]
    waves = [
        {"tick": tick, "kind": kind, "count": n, "dx": x, "dy": y, "ally": False}
        for tick, kind, n, x, y in arrivals
    ]
    level = resolve_map(arena, level + ".SC2Map")
    path = folder / f"{seed}.json"
    if path.is_file():
        m = json.loads(path.read_bytes())
    else:
        folder.mkdir(parents=True, exist_ok=True)
        m = run_match(
            binary,
            level,
            race,
            seed,
            caps,
            opponent,
            3,
            limit,
            timeout=250,
            gas=True,
            expand=True,
            rush_goal=rush,
            support_tech=race != "Zerg",
            wait_for_support=not rush,
            waves=waves,
            study_from=start,
            replay=path.with_suffix(".SC2Replay"),
        )
        path.write_text(json.dumps(m))
    if (
        m["binary_sha256"] != sha256(binary)
        or m["map_sha256"] != sha256(level)
        or m["seed"] != seed
        or m["race"] != race
        or m["opponent"] != opponent
        or m["siege"]["waves"] != waves
        or m["loop_limit"] != limit
        or m["difficulty"] != 3
        or not m["gas"]
        or not m["expand"]
        or m["caps"] != caps
        or bool(m.get("rush_goal")) != rush
        or ("support_tech" in m) != (race != "Zerg")
        or bool(m.get("wait_for_support")) == rush
        or m["study"]["start"] != start
    ):
        raise ValueError(f"Stale settings in {path}")
    return m


def tracker(match):
    stats = {}

    def record(e):
        if (
            e["_event"].endswith("SPlayerStatsEvent")
            and e["m_playerId"] == match["player_id"]
        ):
            s = e["m_stats"]
            stats[e["_gameloop"]] = {
                "used": s["m_scoreValueFoodUsed"] / 4096,
                "cap": s["m_scoreValueFoodMade"] / 4096,
                "workers": s["m_scoreValueWorkersActiveCount"],
                "army": s["m_scoreValueMineralsUsedCurrentArmy"]
                + s["m_scoreValueVespeneUsedCurrentArmy"],
                "minerals": s["m_scoreValueMineralsCurrent"],
                "gas": s["m_scoreValueVespeneCurrent"],
            }

    parse(Path(match["replay_path"]), on_tracker_event=record)
    return stats


def orders(match):
    for frame in match["study"]["frames"]:
        for command in frame["commands"]:
            if command["code"] == 1 and command["ability"] is not None:
                yield {**command, "tick": frame["tick"]}


def spending(samples):
    capped = [s for s in samples if s["used"] >= s["cap"] and s["cap"] < 200]
    return {
        "samples": len(samples),
        "capped": len(capped),
        "mean_minerals": mean(s["minerals"] for s in samples),
        "mean_army": mean(s["army"] for s in samples),
    }


def completed_losses(game, side, start, end):
    """A burning building can die without awarding a kill to the opponent."""
    return sorted(
        [lost, name]
        for _, owner, name, _, _, done, lost, *_ in game["buildings"]
        if owner == side
        and done is not None
        and lost is not None
        and done <= lost
        and start <= lost <= end
    )


def mine_exchange(game, side, home, start, end):
    """Separate the first ten seconds from continued exposure at this base."""
    hits, cleared = [], []
    for tick, owner, name, x, y, killer, *_ in game["kills"]:
        if not start <= tick <= end or dist(home, (x, y)) > 14.5:
            continue
        if (
            owner == side
            and name in {"SCV", "Probe", "Drone"}
            and killer in {"WidowMineBurrowed", "WidowMine"}
        ):
            hits.append(tick - start)
        if owner == 3 - side and name in {"WidowMineBurrowed", "WidowMine"}:
            cleared.append([tick - start, killer])
    return {
        "worker_loss_offsets": hits,
        "after_ten_seconds": sum(t > 224 for t in hits),
        "mines_cleared": cleared,
    }


def production_starts(game, side, end):
    """Keep the actual sequence and interrupted foundations through the common cutoff."""
    return [
        [start, name, done if done is not None and done <= end else None]
        for start, owner, name, _, _, done, *_ in game["buildings"]
        if owner == side
        and start <= end
        and name
        in {
            "CommandCenter",
            "Refinery",
            "RefineryRich",
            "Barracks",
            "Factory",
            "Starport",
        }
    ]


def production_wait(frames):
    """Follow continuously budget-denied purchases to their SC2 acknowledgement."""
    active = {}
    waited = []
    refused = 0
    previous = None
    for frame in frames:
        tick = frame["tick"]
        if previous is not None and tick != previous + 4:
            active.clear()
        previous = tick
        for cmd in frame["commands"]:
            if cmd.get("source") == 1 and cmd["code"] == 1:
                for tag in cmd["tags"]:
                    key = (tag, cmd["ability"])
                    if key in active:
                        waited.append((tick - active[key], active[key], tick, *key))
        denied = {
            (o["tag"], o["ability"])
            for o in frame.get("omissions", ())
            if o["source"] == 1 and o["reason"].startswith("Budget")
        }
        refused += bool(denied)
        active = {k: active.get(k, tick) for k in denied}
    return {
        "blocked_frames": refused,
        "longest_completed_wait": max(waited, default=None),
    }


def first_divergence(left, right):
    """Reject different observations before the intervention, including its frame."""
    if not left or not right:
        raise ValueError("Missing opening frames")
    for i, (a, b) in enumerate(zip(left, right)):
        t = i * 4
        if (
            a["tick"] != t
            or b["tick"] != t
            or not a.get("digest")
            or a["digest"] != b["digest"]
        ):
            raise ValueError(f"Unmatched opening at loop {t}")
        if a["commands"] != b["commands"]:
            return t
    if len(left) != len(right):
        raise ValueError("Unexplained opening length difference")
    return None


def opening_wait(match, until):
    """Measure accepted purchases and funded gas opportunities before contact."""
    reasons = Counter()
    first = None
    times = []
    for f in match["study"]["frames"]:
        t = f["tick"]
        if t >= until:
            break
        if reason := f.get("first_gas"):
            reasons[reason] += 1
            if first is None and reason == "blocked_by_incomplete_production_site":
                first = {"tick": t, "minerals": f["bank"]}
        if any(c.get("source") == 1 and c["code"] == 1 for c in f["commands"]):
            times.append(t)
    return {
        "accepted_purchase_frames": len(times),
        "max_gap_between_purchases": max(
            (b - a for a, b in pairwise(times)), default=None
        ),
        "first_gas_frames": dict(reasons),
        "first_funded_gas_block": first,
        "first_army": match["stats"].get("first_army"),
        "first_advanced": match["stats"].get("first_advanced"),
        "first_contact": match["stats"].get("first_contact"),
        "expansion_order": match["stats"].get("expansion_order"),
        "expansion_complete": match["stats"].get("expansion_complete"),
    }


# Actual start race determines the first basic production building and worker order.
OPENING_SITES = {
    "Terran": ("Barracks", "CommandCenter", 524),
    "Protoss": ("Gateway", "Nexus", 1006),
    "Zerg": ("SpawningPool", "Hatchery", 1342),
}


def opening_cohort(match, game, until):
    """Describe observed opening milestones through a shared inclusive cutoff.

    The worker window starts at the first foundation and ends before its
    completion or destruction. Accepted worker orders and completed births
    are separate. The 2:00 checkpoint reports visible and hidden workers
    separately. Expansion order and completion are independent firsts.
    """
    end = min(until, match["end_tick"], game["end"])
    side = match["player_id"]
    race = match["race"]
    production, hall, worker_ability = OPENING_SITES[race]

    def observed(tick):
        return tick if tick is not None and tick <= end else None

    buildings = [
        (start, name, done, lost)
        for start, owner, name, _, _, done, lost, *_ in game["buildings"]
        if owner == side and start <= end
    ]
    foundation = min(
        (row for row in buildings if row[1] == production),
        key=lambda row: row[0],
        default=None,
    )
    first_site = None
    if foundation is not None:
        start, name, done, lost = foundation
        first_site = {
            "kind": name,
            "start": start,
            "complete": observed(done),
            "lost": observed(lost),
        }
    expansion_complete = min(
        (
            done
            for start, name, done, _ in buildings
            if name == hall and start > 0 and observed(done) is not None
        ),
        default=None,
    )

    def under_construction(tick):
        if first_site is None or not first_site["start"] <= tick <= end:
            return False
        complete, lost = first_site["complete"], first_site["lost"]
        return (complete is None or tick < complete) and (lost is None or tick < lost)

    births = [
        (tick, name)
        for tick, owner, name, x, _, *_ in game["born"]
        # The parsed stream also lists type changes, with no birth position.
        if owner == side and 0 < tick <= end and x is not None
    ]
    workforce = next(
        (
            {"visible": row["workers"], "hidden": row.get("hidden_workers")}
            for row in match["checkpoints"]
            if row["tick"] == 2 * MINUTE <= end
        ),
        None,
    )
    return {
        "first_production": first_site,
        "workers_during_construction": {
            "order_ticks": [
                command["tick"]
                for command in orders(match)
                if command.get("source") == 1
                and command["ability"] == worker_ability
                and under_construction(command["tick"])
            ],
            "birth_ticks": [
                tick
                for tick, name in births
                if name == WORKER[race] and under_construction(tick)
            ],
        },
        "first_fighters": [
            {"kind": name, "tick": tick} for tick, name in births if name in ARMY
        ][:3],
        "workers_at_2m": workforce,
        "expansion_order": observed(match["stats"].get("expansion_order")),
        "expansion_complete": expansion_complete,
    }


def raid_outcomes(match, game, ticks):
    """Measure recovery and the following attack at fixed times in one replay."""
    from route_stalls import routes

    trace = frames(match, allow_terminal=True)
    checkpoints = {row["tick"]: row for row in match["checkpoints"]}
    side = match["player_id"]
    done = match["stats"].get("expansion_complete")
    results = []
    for tick in ticks:
        if tick not in checkpoints or tick > min(game["end"], match["end_tick"]):
            raise ValueError(f"Missing raid checkpoint at loop {tick}")
        row = checkpoints[tick]
        kills = [event for event in game["kills"] if event[0] <= tick]
        ours, enemy = (score(kills, player) for player in (side, 3 - side))
        # Do not charge a command at the observation cutoff to the earlier period.
        observed = trace[1 : tick // 4]
        movement = routes(observed)
        results.append(
            {
                "tick": tick,
                "workers": row["workers"],
                "supply": row["used"],
                "expansion_complete": done
                if done is not None and done <= tick
                else None,
                "ours": ours,
                "enemy": enemy,
                "estimated_net_trade": enemy["known_value"] - ours["known_value"],
                "repeated_unit_orders": movement["repeated_unit_orders"],
                "departure_delays": len(movement["departure_delays"]),
                "budget_frames": sum(
                    any(
                        o["reason"].startswith("Budget") for o in f.get("omissions", [])
                    )
                    for f in observed
                ),
            }
        )
    return results


def compare(before, after, *, relax_trial=False, raid_ticks=()):
    same = before["binary_sha256"] == after["binary_sha256"]
    if relax_trial and (
        not before.get("caps") or after.get("caps") != [10 * x for x in before["caps"]]
    ):
        raise ValueError("Expected a tenfold local budget control")
    if same != relax_trial or any(
        before.get(k) != after.get(k)
        for k in (*SETTINGS, "siege", "wait_for_support", "rush_goal", "caps")
        if not (relax_trial and k == "caps")
    ):
        raise ValueError("Invalid binary or drill settings for this comparison")
    opening = {}
    if any(m["study"].get("start") == 4 for m in (before, after)):
        if before["study"].get("start") != after["study"].get("start"):
            raise ValueError("Mismatched opening study windows")
        opening["first_command_change_loop"] = first_divergence(
            before["study"]["frames"], after["study"]["frames"]
        )
    games = [replay(m) for m in (before, after)]
    if any(games[0][k] != games[1][k] for k in ("map", "patch", "bases", "build")):
        raise ValueError("Unmatched replay starts")
    left, right = map(tracker, (before, after))
    attack = before["siege"]["waves"][0]["tick"]
    ticks = left.keys() & right.keys()
    t0 = max(t for t in ticks if t < attack)
    t1 = max(t for t in ticks if t > attack and t <= min(g["end"] for g in games))

    # Fix the observation window independently of how early the treatment acts.
    shared = sorted(t for t in ticks if attack - 2688 <= t <= t1)
    changed = next(
        ((a, b) for a, b in zip_longest(orders(before), orders(after)) if a != b),
        None,
    )

    def result(m, g, stats):
        lost = score([k for k in g["kills"] if k[0] <= t1], m["player_id"])
        since = score([k for k in g["kills"] if attack <= k[0] <= t1], m["player_id"])
        return {
            **(
                {
                    "mine_exchange": mine_exchange(
                        g, m["player_id"], m["siege"]["home"], attack, t1
                    )
                }
                if any(w.get("kind") in (498, 500) for w in m["siege"]["waves"])
                else {}
            ),
            **(
                {
                    "production_starts": production_starts(g, m["player_id"], t1),
                    "capacity_frames_full_run": m["stats"].get("capacity_frames"),
                }
                if m.get("race") == "Terran"
                else {}
            ),
            **(
                {
                    "opening": opening_wait(m, attack),
                    "opening_cohort": opening_cohort(m, g, t1),
                }
                if m["study"].get("start") == 4
                else {}
            ),
            **(
                {
                    "raid_outcomes": raid_outcomes(m, g, raid_ticks),
                    "binary_sha256": m["binary_sha256"],
                    "replay_sha256": m["replay_sha256"],
                    "caps": m["caps"],
                }
                if raid_ticks
                else {}
            ),
            "production_wait": production_wait(m["study"]["frames"]),
            "workers_lost_since_wave": since["worker_losses"],
            "structures_lost_since_wave": completed_losses(
                g, m["player_id"], attack, t1
            ),
            "enemy_structure_kills_since_wave": since["structures"],
            "spending": spending([stats[t] for t in shared]),
            "before": stats[t0],
            "after": stats[t1],
            "workers_lost_through_sample": lost["worker_losses"],
            "end": g["end"],
            "result": m["result"],
            "peak_gas_workers": m["stats"]["peak_gas_workers"],
            "rejected": m["stats"]["rejected"],
            "delayed_errors": m["stats"]["delayed_errors"],
        }

    return {
        **opening,
        "seed": before["seed"],
        "ticks": [t0, t1],
        "first_changed_commands": changed,
        "spending_ticks": shared,
        "baseline": result(before, games[0], left),
        "candidate": result(after, games[1], right),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    which = p.add_mutually_exclusive_group()
    which.add_argument("--seed", type=int, choices=CASES)
    which.add_argument(
        "--transfer",
        choices=[*TRANSFERS, "all"],
        help="Run a mining transfer drill or the whole transfer suite",
    )
    which.add_argument(
        "--mines", choices=[*MINES, "all"], help="Run one or all repeated mine drills"
    )
    which.add_argument(
        "--production",
        choices=[*PRODUCTION, "all"],
        help="Repeated pressure during production growth",
    )
    which.add_argument(
        "--early-reapers",
        choices=[*EARLY_REAPERS, "all"],
        help="Test the first defender against two earlier attacks on three starts",
    )
    which.add_argument(
        "--reapers",
        choices=[*REAPERS, "all"],
        help="Test all three openings under Reaper pressure",
    )
    which.add_argument(
        "--foundation-raids",
        choices=[*FOUNDATION_RAIDS, "all"],
        metavar="CASE",
        help=(
            "Raid the natural foundation alone or simultaneously with the main. "
            "Use START-{wide,delayed,blind,simultaneous}-{terran,protoss,zerg} or all. "
            f"Starts are {', '.join(FOUNDATION_STARTS)}"
        ),
    )
    p.add_argument(
        "--follow-through",
        action="store_true",
        help="For foundation raids compare both 3:40 and 5:40 in the same game",
    )
    p.add_argument(
        "--relax-trial",
        action="store_true",
        help="Use tenfold command budgets on the same local binary in the second arm",
    )
    args = p.parse_args()
    if args.follow_through and not args.foundation_raids:
        p.error("--follow-through requires --foundation-raids")
    if args.relax_trial and sha256(args.baseline) != sha256(args.candidate):
        p.error("cap comparison requires identical binaries")
    caps = list(map(int, release_caps()))
    jobs = [(seed, None) for seed in ([args.seed] if args.seed else CASES)]
    for family, cases in (
        ("reapers", REAPERS),
        ("early_reapers", EARLY_REAPERS),
        ("foundation_raids", FOUNDATION_RAIDS),
        ("production", PRODUCTION),
        ("mines", MINES),
        ("transfer", TRANSFERS),
    ):
        choice = getattr(args, family)
        if choice:
            jobs = [
                (cases[name][0], name)
                for name in (cases if choice == "all" else [choice])
            ]
            break
    for seed, case in jobs:
        a, b = [
            trial(
                args.arena,
                getattr(args, k),
                args.output / k,
                seed,
                caps=[10 * x for x in caps]
                if args.relax_trial and k == "candidate"
                else caps,
                follow_through=args.follow_through,
                **({family: case} if case else {}),
            )
            for k in ("baseline", "candidate")
        ]
        ticks = ()
        if args.foundation_raids:
            ticks = FOLLOW_THROUGH if args.follow_through else (RAID_END,)
        result = compare(a, b, relax_trial=args.relax_trial, raid_ticks=ticks)
        if ticks:
            result.update(race=a["race"], map_sha256=a["map_sha256"])
        if case:
            result[family] = case
        print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
