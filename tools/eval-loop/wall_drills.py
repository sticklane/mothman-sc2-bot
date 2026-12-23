"""Replay opening choices and score proposed foundations or guard positions."""

import argparse
import json
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from math import dist
from pathlib import Path

from clips import WORKERS
from play_review import BASE, FPS
from replay_archive import load

CUTOFF = round(360 * FPS)
WINDOW = round(20 * FPS)
GUARDS = {
    "Probe",
    "Zealot",
    "Stalker",
    "Adept",
    "Sentry",
    "Marine",
    "SCV",
    "Queen",
    "Zergling",
    "Drone",
}
GROUND = GUARDS | {
    "Hellion",
    "Marauder",
    "Roach",
    "Ravager",
    "Baneling",
    "Reaper",
    "DarkTemplar",
}
SMALL = (
    "Pylon ShieldBattery PhotonCannon SupplyDepot MissileTurret "
    "SpineCrawler SporeCrawler DarkShrine Spire"
)
LARGE = (
    "Barracks Bunker EngineeringBay Factory Starport Refinery Gateway Forge "
    "CyberneticsCore TwilightCouncil RoboticsFacility Stargate Assimilator "
    "SpawningPool RoachWarren EvolutionChamber Extractor"
)
SIZES = {
    **dict.fromkeys(BASE, 5),
    **dict.fromkeys(SMALL.split(), 2),
    **dict.fromkeys(LARGE.split(), 3),
}
BLOCKERS = {
    "Pylon",
    "Hatchery",
    "Bunker",
    "EngineeringBay",
    "SupplyDepot",
    "ShieldBattery",
}


def tiles(kind, x, y):
    """Integer tracker coordinates drop the half tile on odd footprints."""
    width = SIZES[kind]
    return {
        (x + i - width // 2, y + j - width // 2)
        for i in range(width)
        for j in range(width)
    }


def lanes(occupied, width):
    """Open strips bounded by opposing building faces, ignoring terrain."""
    for x, y in occupied:
        for dx, dy in ((1, 0), (0, 1)):
            if (x + dx * (width + 1), y + dy * (width + 1)) in occupied:
                gap = {(x + dx * i, y + dy * i) for i in range(1, width + 1)}
                if gap.isdisjoint(occupied):
                    yield gap


def active(rows, tick):
    return [r for r in rows if r[0] < tick and (r[6] is None or r[6] > tick)]


def sites(rows):
    return set().union(*(tiles(*r[2:5]) for r in rows))


def observations(game, side, tick, point):
    near = [r for r in game["kills"] if dist(r[3:5], point) <= 12]
    result = {
        "enemy_starts": [
            r[:5] for r in game["buildings"] if r[1] == 3 - side and r[0] < tick
        ]
    }
    for label, start, end in (
        ("before", tick - WINDOW, tick),
        ("after", tick, tick + WINDOW),
    ):
        events = [r for r in near if start <= r[0] < end]
        result[label] = {
            "loops": min(game["end"], end) - max(0, start),
            "workers_lost": sum(r[1] == side and r[2] in WORKERS for r in events),
            "enemy_losses": sum(r[1] == 3 - side for r in events),
        }
    return result


def drill(game, side, rows, task, row, target=(), **details):
    tick, _, kind, x, y = row[:5]
    # No future completions or losses in the prefix.
    history = [r[:5] for r in rows if r[0] < tick]
    current = [r[2:5] for r in active(rows, tick)]
    outcome = observations(game, side, tick, [x, y])
    if task in {"battery", "block", "guard"}:
        end = tick + WINDOW if task == "guard" else row[6]
        outcome["contacts"] = [
            r[:5]
            for r in game["positions"]
            if tick - WINDOW <= r[0] < end
            and r[1] == 3 - side
            and dist(r[3:5], (x, y)) <= 12
        ]
    return {
        "task": task,
        "side": side,
        "matchup": game["bases"][str(side)][0] + "v" + game["bases"][str(3 - side)][0],
        "home": game["bases"][str(side)][1:],
        "tick": tick,
        "prefix": history,
        "standing": current,
        "target": sorted(map(list, target)),
        "reference": {"kind": kind, "x": x, "y": y, "tick": tick},
        "outcome": outcome,
        **details,
    }


def opening(game, side, rows):
    starts = [r for r in rows if r[0] > 0]
    for r in starts[:6]:
        # There is no unique next action when two starts share a loop.
        if sum(b[0] == r[0] for b in starts) == 1:
            yield drill(game, side, rows, "order", r)


def touches(a, b):
    return any(
        (x + dx, y + dy) in b
        for x, y in a
        for dx, dy in ((0, 1), (1, 0), (0, -1), (-1, 0))
    )


def joins_wall(footprint, current):
    close = [
        tiles(k, x, y)
        for k, x, y in current
        if k not in BASE
        and any(abs(x - u) <= 7 and abs(y - v) <= 7 for u, v in footprint)
    ]
    return any(
        touches(footprint, a)
        and any(a != b and (touches(a, b) or touches(footprint, b)) for b in close)
        for a in close
    )


def wall(game, side, rows):
    pieces = [r for r in rows if r[2] not in BASE]
    for r in pieces:
        tick, _, kind, _, _, done, lost, *_ = r
        if kind not in {
            "Barracks",
            "SupplyDepot",
            "Gateway",
            "CyberneticsCore",
            "Pylon",
            "Forge",
            "ShieldBattery",
        }:
            continue
        before = active(pieces, tick)
        footprint = tiles(*r[2:5])
        # A touching third piece of a connected wall. No claim of a sealed ramp.
        if kind != "ShieldBattery" and joins_wall(footprint, [b[2:5] for b in before]):
            yield drill(game, side, rows, "wall", r)
        if (
            kind == "ShieldBattery"
            and done is None
            and lost
            and lost - tick <= round(60 * FPS)
        ):
            gaps = list(lanes(sites(before), 2))
            if any(a | b == footprint for a in gaps for b in gaps):
                case = drill(game, side, rows, "battery", r, footprint)
                case["reference"]["until"] = lost
                yield case
    by_tick = defaultdict(list)
    for row in game["positions"]:
        if row[0] <= CUTOFF and row[2] in GROUND:
            by_tick[row[0]].append(row)
    seen = set()
    for tick, units in sorted(by_tick.items()):
        for row in units:
            _, owner, kind, x, y, *_ = row
            if owner != side or kind not in GUARDS or (kind, x, y) in seen:
                continue
            threats = [
                r[2:5] for r in units if r[1] == 3 - side and dist((x, y), r[3:5]) <= 10
            ]
            if threats and {(x, y)} in lanes(sites(active(pieces, tick)), 1):
                seen.add((kind, x, y))
                yield drill(game, side, rows, "guard", row, [(x, y)], threats=threats)


def blocks(game, side, rows):
    # A later observed enemy foundation supplies the exact disputed base tiles.
    halls = [
        r for r in game["buildings"] if r[1] == 3 - side and r[2] in BASE and r[0] > 0
    ]
    for row in rows:
        if row[2] not in BLOCKERS or not row[6]:
            continue
        for hall in halls:
            target = tiles(*hall[2:5])
            if row[6] <= hall[0] and tiles(*row[2:5]) & target:
                case = drill(game, side, rows, "block", row, target)
                case["reference"]["until"] = row[6]
                case["outcome"]["hall_start"] = hall[0]
                yield case
                break


def extract(game):
    for side in (1, 2):
        rows = sorted(
            (
                r
                for r in game["buildings"]
                if r[1] == side and r[2] in SIZES and r[0] <= CUTOFF
            ),
            key=lambda r: r[0],
        )
        # Tracker type changes do not locate a building after it moves.
        stop = min(
            (
                t
                for t, owner, change in game["upgrades"]
                if owner == side and change.endswith(("Flying", "Uprooted"))
            ),
            default=CUTOFF + 1,
        )
        for task in (opening, wall, blocks):
            for case in task(game, side, rows):
                if case["tick"] < stop:
                    yield case


def mine(folder):
    with closing(
        sqlite3.connect(
            f"file:{folder / 'decisions/decisions.sqlite'}?mode=ro", uri=True
        )
    ) as db:
        for sha, year, build in db.execute("""
             select sha, year, baseBuild from games join game_builds using(sha)
             where source='pro' and split='train' and error='' and year>=2024
             order by year desc,sha"""):
            game = load(folder, sha)
            for index, d in enumerate(extract(game)):
                who = d["side"]
                yield {
                    **d,
                    "sha": sha,
                    "year": year,
                    "build": build,
                    "patch": game["patch"],
                    "map": game["map"],
                    "players": game["names"],
                    "id": f"{sha}-{who}-{d['task']}-{index}",
                }


def score(case, action):
    """Compare one observed action against the replay. None is an explicit omission."""
    ref = case["reference"]
    if action is None:
        if "until" in ref:
            return {
                "omitted": True,
                "covered_loops": 0,
                "reference_loops": ref["until"] - ref["tick"],
            }
        return {"omitted": True}
    kind = action["kind"]
    x, y, tick = [action[k] for k in ("x", "y", "tick")]
    if not all(type(v) is int and v >= 0 for v in (x, y, tick)):
        raise ValueError("expected nonnegative integer tracker coordinates and tick")
    task = case["task"]
    result = {
        "omitted": False,
        "same_kind": kind == ref["kind"],
        "same_tile": (x, y) == (ref["x"], ref["y"]),
        "delay": tick - ref["tick"],
        "same_tick": tick == ref["tick"],
    }
    if task == "guard":
        result["occupied"] = (
            kind in GUARDS and result["same_tile"] and tick == ref["tick"]
        )
        return result
    if kind not in SIZES:
        raise ValueError("expected a supported building")
    footprint = tiles(kind, x, y)
    standing = case["standing"]
    clear = all(footprint.isdisjoint(tiles(*r)) for r in standing)
    result["clear_of_prior_sites"] = clear
    if task == "wall":
        source = tiles(ref["kind"], ref["x"], ref["y"])
        contacts = [
            tiles(*r)
            for r in standing
            if r[0] not in BASE and touches(source, tiles(*r))
        ]
        result["joins_wall"] = (
            clear
            and joins_wall(footprint, standing)
            and all(touches(footprint, b) for b in contacts)
        )
    if task in ("block", "battery"):
        target = set(map(tuple, case["target"]))
        covers = (
            bool(footprint & target)
            if task == "block"
            else kind == "ShieldBattery" and footprint == target
        )
        until = action["until"]
        if type(until) is not int or until <= tick:
            raise ValueError("expected end of observed occupancy after start")
        overlap = max(0, min(until, ref["until"]) - max(tick, ref["tick"]))
        result["covered_loops"] = overlap if clear and covers else 0
        result["reference_loops"] = ref["until"] - ref["tick"]
        result["release_delay"] = until - ref["until"]
    return result


def report(cases, actions):
    if actions.keys() != cases.keys():
        raise ValueError("supply one action or null for every drill ID")
    groups = defaultdict(Counter)
    scores = {}
    for key, case in cases.items():
        row = scores[key] = score(case, actions[key])
        counts = groups[
            f"{case['year']} / {case['patch']} / {case['build']} / {case['matchup']} / {case['task']}"
        ]
        counts["cases"] += 1
        counts.update(
            {
                k: int(v)
                for k, v in row.items()
                if type(v) is bool or k.endswith("_loops")
            }
        )
    return {"groups": groups, "scores": scores}


def write(folder, name, data):
    (folder / name).write_text(json.dumps(data, sort_keys=True) + "\n")


def prompt(case):
    return {
        k: v
        for k, v in case.items()
        if k not in {"reference", "outcome"}
        and (k != "target" or case["task"] == "block")
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("archive", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--actions", type=Path)
    args = p.parse_args()
    submitted = json.loads(args.actions.read_bytes()) if args.actions else None
    cases = {}
    for case in mine(args.archive):
        key = case.pop("id")
        if key in cases:
            raise ValueError(f"duplicate drill {key}")
        cases[key] = case
    if not cases:
        raise ValueError("no training cases")
    args.output.mkdir(parents=True, exist_ok=True)
    reference = {key: c["reference"] for key, c in cases.items()}
    write(args.output, "prompts.json", {k: prompt(c) for k, c in cases.items()})
    write(args.output, "cases.json", cases)
    write(args.output, "reference.json", reference)
    if args.actions:
        graded = report(cases, submitted)
        write(args.output, "scores.json", graded)
        print(json.dumps(graded["groups"], indent=2))
    else:
        controls = {}
        for name, dx, dt in (
            ("observed", 0, 0),
            ("one_tile", 1, 0),
            ("four_seconds", 0, round(4 * FPS)),
        ):
            actions = {}
            for key, r in reference.items():
                actions[key] = dict(r, x=r["x"] + dx, tick=r["tick"] + dt)
                if "until" in r:
                    actions[key]["until"] += dt
            controls[name] = report(cases, actions)["groups"]
        write(args.output, "controls.json", controls)
        print(
            len({c["sha"] for c in cases.values()}),
            "training games",
            dict(Counter(c["task"] for c in cases.values())),
        )


if __name__ == "__main__":
    main()
