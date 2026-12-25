"""Match pro withdrawal orders with nearby peers still at risk at the same loop."""

import argparse
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from choice_contacts import sampled_form
from formation_advisor import decode_game, trials
from mine_formations import (
    ALL_UNIT_IDS,
    GROUND_COMBATANTS,
    PROTOSS_COMBATANTS,
    ZERG_COMBATANTS,
)
from pair_events import tag
from study_formations import net_trade, sha, write_json

# Restrict the cohort to mobile ground combatants. A morph can change eligibility.
GROUND = (
    GROUND_COMBATANTS.keys() | PROTOSS_COMBATANTS.keys() | ZERG_COMBATANTS.keys()
) - {
    "SiegeTankSieged",
    "LurkerMPBurrowed",
    "WidowMineBurrowed",
    "BroodLord",
    "Mutalisk",
    "Carrier",
    "Oracle",
    "Tempest",
    "VoidRay",
    "Baneling",
}


def match(actors, threats, events, deaths):
    """One observation per tag per window. No future movement in control selection."""

    def gap(xy):
        return min(dist(xy, p) for p in threats)

    distance = {k: gap(xy) for k, (_, xy) in actors.items()}
    used = set()
    pulled = {}
    moving = defaultdict(set)
    for at, selected, kind, destination in events:
        if kind == "move" and destination is not None:
            moving[at].update(selected)
    pairs = []
    actions = []
    for at, selected, kind, destination in sorted(events, key=lambda e: e[0]):
        local = {k for k in selected if k in actors and deaths.get(k, 241) > at}
        if not local:
            continue
        away = set()
        if kind == "move" and destination is not None:
            target = gap(destination)
            # Tracker locations are rounded. Require more than a tile of clearance gained.
            away = {k for k in local if target > distance[k] + 1}
        actions.append(
            {"at": at, "kind": kind, "local": sorted(local), "away": sorted(away)}
        )
        eligible = away - used - pulled.keys()
        for k in away:
            pulled.setdefault(k, at)
        edges = []
        for k in eligible:
            name, pos = actors[k]
            for other, (typ, xy) in actors.items():
                if (
                    other in moving[at]
                    or other in pulled
                    or other in used
                    or deaths.get(other, 241) <= at
                ):
                    continue
                delta = abs(distance[k] - distance[other])
                if typ == name and delta <= 1 and dist(pos, xy) <= 4:
                    edges.append((delta, dist(pos, xy), k, other))
        for _, _, k, other in sorted(edges):
            if k in used or other in used:
                continue
            used.update((k, other))
            pairs.append(
                {
                    "at": at,
                    "unit": actors[k][0],
                    "actor": k,
                    "peer": other,
                    "distances": [distance[k], distance[other]],
                    "death_offsets": [deaths.get(k), deaths.get(other)],
                }
            )
    for pair in pairs:
        pair["peer_later_move"] = pulled.get(pair["peer"])
    return {
        "size": len(actors),
        "pulled": len(pulled),
        "actions": actions,
        "pairs": pairs,
    }


def nearby(frame, side, threat):
    threats = [
        xy for owner, name, xy in frame.values() if owner == 3 - side and name == threat
    ]
    actors = {
        k: (name, xy)
        for k, (owner, name, xy) in frame.items()
        if owner == side
        and name in GROUND
        and name != threat
        and any(dist(xy, p) <= 12 for p in threats)
    }
    if len(actors) < 3 or not any(
        dist(xy, p) <= 6 for _, xy in actors.values() for p in threats
    ):
        return {}, []
    return actors, threats


def encounters(data, commands, deaths, end, threat):
    frames = defaultdict(dict)
    for t, k, x, y in data["positions"]:
        if t + 240 > end:
            continue
        unit = data["units"][k]
        frames[t][k] = unit[0], sampled_form(data, unit, k, t), (x, y)
    by_side = defaultdict(list)
    for at, side, selected, kind, _, point in commands:
        t = (at - 1) // 240 * 240
        if (
            t in frames
            and 0 < at - t <= 90
            and kind in ("move", "attack", "target", "hold", "blink")
        ):
            by_side[t, side].append((at - t, selected, kind, point))
    for t, frame in frames.items():
        for side in (1, 2):
            actors, threats = nearby(frame, side, threat)
            if not actors:
                continue
            # A change of owner ends observation without proving death.
            if any(
                data["units"][k][5] is not None
                and data["units"][k][5] <= t + 240
                and deaths.get(k) != data["units"][k][5]
                for k in actors
            ):
                continue
            lost = {
                k: deaths[k] - t
                for k in actors
                if k in deaths and t < deaths[k] <= t + 240
            }
            yield t, side, actors, threats, by_side[t, side], lost


def windows(data, commands, deaths, end, threat):
    for t, side, actors, threats, actions, lost in encounters(
        data, commands, deaths, end, threat
    ):
        yield {"tick": t, "side": side, **match(actors, threats, actions, lost)}


def replay(job):
    path, threat = job
    header, tracker, commands, data = decode_game(path)
    deaths = {
        tag(e): e["_gameloop"]
        for e in tracker
        if e["_event"].endswith(".SUnitDiedEvent")
    }
    return list(windows(data, commands, deaths, header["m_elapsedGameLoops"], threat))


def summary(games):
    rows = [r for group in games.values() for r in group]
    pairs = [p for r in rows for p in r["pairs"]]
    return {
        "games": len(games),
        "windows": len(rows),
        "with_orders": sum(bool(r["actions"]) for r in rows),
        "subgroup": sum(0 < r["pulled"] < r["size"] for r in rows),
        "all": sum(r["pulled"] == r["size"] for r in rows),
        "matched_games": sum(
            any(r["pairs"] for r in group) for group in games.values()
        ),
        "matched_windows": sum(bool(r["pairs"]) for r in rows),
        "pairs": len(pairs),
        "types": Counter(p["unit"] for p in pairs),
        "peer_later_move": sum(p["peer_later_move"] is not None for p in pairs),
        "deaths": [
            sum(p["death_offsets"][i] is not None for p in pairs) for i in (0, 1)
        ],
    }


def native_start(front, threat):
    """Use only the first complete pre-order drill observation."""
    _, ours, theirs = front["samples"][0]
    names = {v: k for k, v in ALL_UNIT_IDS.items()}
    tags = front["guards"] + front["attackers"]
    kinds = {tag: names[u[0]] for tag, u in zip(tags, front["initial"], strict=True)}
    frame = {
        k: (side, kinds[k], (x, y))
        for side, units in enumerate((ours, theirs), 1)
        for k, x, y, *_ in units
    }
    if set(frame) != set(tags):
        raise ValueError("missing starting tags")
    return nearby(frame, 1, threat)


def native(front, threat):
    start = front["samples"][0][0]
    if front["samples"][-1][0] < start + 240:
        raise ValueError("short native window")
    actors, threats = native_start(front, threat)
    if not actors:
        return None
    events = []
    for t, ability, selected, target, _ in front["orders"]:
        if not start <= t < start + 90:
            continue
        point = target if isinstance(target, list) else None
        if ability in (1, 16, 23, 3674) and point:
            kind = "move" if ability in (1, 16) else "attack"
        elif ability in (1, 23, 3674) and target in front["attackers"]:
            kind = "target"
        elif ability == 18:
            kind = "hold"
        else:
            continue
        events.append((t - start, selected, kind, point))
    deaths = {
        int(k): t - start
        for k, t in front["death_ticks"].items()
        if start < t <= start + 240
    }
    return match(actors, threats, events, deaths)


def score_studies(paths, threat):
    failures = []
    groups = defaultdict(lambda: defaultdict(list))
    scores = []
    for fixture, trial, alternative, delta in trials(paths, failures):
        fronts = [trial[arm]["fronts"] for arm in ("defend", alternative)]
        for left, right in zip(*fronts, strict=True):
            if (
                left["samples"][0] != right["samples"][0]
                or left["initial"] != right["initial"]
            ):
                raise ValueError("changed spawn")

        def omissions(fs):
            return sum(len(a["omissions"]) for f in fs for a in f["admissions"])

        for arm, sites in zip(("defend", alternative), fronts, strict=True):
            for index, f in enumerate(sites, 1):
                window = native(f, threat)
                if window:
                    groups[arm][fixture["key"]].append(
                        {"front": index, "tick": fixture["tick"], **window}
                    )
        scores.append(
            {
                "source": fixture["key"],
                "tick": fixture["tick"],
                "fronts": len(fronts[0]),
                "matchup": fixture.get("matchup", "TvT"),
                "alternative": alternative,
                "trade": net_trade(delta["score"], include_friendly_fire=True),
                "defenders_saved": -delta["totals"]["guard_deaths"],
                "extra_omissions": omissions(fronts[1]) - omissions(fronts[0]),
            }
        )
    return {
        "threat": threat,
        "summary": {arm: summary(rows) for arm, rows in groups.items()},
        "unpaired": failures,
        "trials": scores,
        "groups": groups,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--manifest", type=Path, help="JSON list of distinct pro replay paths"
    )
    mode.add_argument(
        "--studies", type=Path, nargs="+", help="Paired study summary files"
    )
    parser.add_argument("out", type=Path)
    parser.add_argument("--threat", default="Baneling")
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    if args.studies:
        report = score_studies(args.studies, args.threat)
        write_json(args.out, report)
        print(json.dumps(report["summary"]))
        raise SystemExit(0)
    paths = [Path(p) for p in json.loads(args.manifest.read_bytes())]
    files = {sha(p): p for p in paths}
    if len(paths) != len(files) or not paths:
        parser.error("expected distinct replays")
    with ProcessPoolExecutor(args.jobs) as pool:
        games = dict(
            zip(
                files,
                pool.map(replay, ((p, args.threat) for p in files.values())),
                strict=True,
            )
        )
    result = summary(games)
    write_json(args.out, {"threat": args.threat, "summary": result, "games": games})
    print(json.dumps(result))
