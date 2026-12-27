"""Recover individual clicked enemies from strictly earlier pro tracker samples."""

import argparse
import gzip
import json
from bisect import bisect_left
from collections import Counter, defaultdict
from math import dist
from pathlib import Path

from drill_comparison import unit
from interactions import form
from map_orders import AIRBORNE
from micro_imitation import NONCOMBAT, WINDOW, alive, vocabulary


def weapons(path):
    from s2clientprotocol import sc2api_pb2

    response = sc2api_pb2.Response.FromString(path.read_bytes())
    known = set(vocabulary().values())
    result = {
        u.unit_id: tuple(
            max((w.range for w in u.weapons if w.type in (3, domain)), default=0.0)
            for domain in (1, 2)
        )
        for u in response.data.units
        if u.unit_id in known
    }
    if not result:
        raise ValueError("expected an SC2 unit catalogue")
    return result


def reach(ranges, flying, actor, victim):
    ground, air = ranges[actor]
    if victim == 4:  # Colossus
        return max(ground, air)
    return air if victim in flying else ground


def alternatives(friends, foes, ranges, flying):
    """Return one row per sampled enemy tag with a nominally reachable shot."""
    candidates = {}
    for tag, (kind, point) in sorted(foes.items()):
        if kind not in ranges:
            continue
        distances = []
        exposed = engaged = 0
        for actor, origin, prior in friends:
            d = dist(origin, point)
            weapon = reach(ranges, flying, actor, kind)
            # Approximate the two collision radii. Only Rust decides live eligibility.
            if weapon <= 1 or d > weapon + 1 or (actor == 32 and d < 3):
                continue
            distances.append(d)
            incoming = reach(ranges, flying, kind, actor)
            exposed += int(
                incoming > 0 and d <= incoming + 1 and not (kind == 32 and d < 3)
            )
            engaged += int(prior == tag)
        if distances:
            n = len(distances)
            candidates[tag] = [
                kind,
                n,
                min(distances),
                sum(distances) / n,
                exposed / n,
                engaged / n,
            ]
    return candidates


def samples(game, fold, kinds, ranges, flying, counts):
    sides = {s: mu for s, mu, *_ in game["sides"]}
    units = {int(k): v for k, v in game["units"].items()}
    frames = defaultdict(dict)
    for tick, tag, x, y in game["positions"]:
        frames[tick][tag] = (x, y)
    ticks = sorted(frames)
    history = {}
    for j, (when, side, selected, action, target, _, queued, _) in enumerate(
        game["orders"]
    ):
        if queued or side not in sides or not selected:
            continue
        tags = set(selected)
        previous = {t: history.get((side, t)) for t in tags}
        for t in tags:
            history[side, t] = (when, target if action == "target" else None)
        if action != "target":
            continue
        counts["direct"] += 1
        i = bisect_left(ticks, when) - 1
        if i < 0 or when - ticks[i] > WINDOW:
            counts["stale"] += 1
            continue
        tick = ticks[i]
        foes = {}
        friends = []
        for tag, point in frames[tick].items():
            u = units[tag]
            if u[0] == side and tag not in tags:
                continue
            if (
                not alive(u, tick)
                or not alive(u, when)
                or any(tick < t <= when for t, _ in u[6])
            ):
                continue
            kind = kinds.get(unit(form(u, tick)))
            if kind not in ranges:
                continue
            if u[0] == 3 - side:
                foes[tag] = (kind, point)
            elif u[0] == side and kind not in NONCOMBAT and max(ranges[kind]) > 1:
                prior = previous[tag]
                friends.append(
                    (
                        kind,
                        point,
                        prior[1] if prior and 0 < when - prior[0] <= WINDOW else None,
                    )
                )
        if not friends:
            counts["no_sampled_shooter"] += 1
            continue
        if target not in foes:
            counts["missing_enemy"] += 1
            continue
        candidates = alternatives(friends, foes, ranges, flying)
        if target not in candidates:
            counts["outside_estimated_reach"] += 1
            continue
        if len(candidates) < 2:
            counts["single"] += 1
            continue
        counts["eligible"] += 1
        yield [
            game["sha"],
            fold,
            sides[side],
            tick,
            when,
            j,
            list(candidates).index(target),
            list(candidates.values()),
        ]


def extract(sources, splits, catalog, out):
    kinds = vocabulary()
    flying = {k for n, k in kinds.items() if n in AIRBORNE}
    ranges = weapons(catalog)
    counts = defaultdict(Counter)
    seen = set()
    with gzip.open(out, "xt", compresslevel=2) as target:
        for path in sources:
            with gzip.open(path) as stream:
                for line in stream:
                    game = json.loads(line)
                    key = game["sha"]
                    if key not in splits:
                        counts["excluded"]["unassigned"] += 1
                        continue
                    fold = splits[key]
                    if key in seen or fold not in ("train", "validation", "test"):
                        raise ValueError(f"duplicate or invalid replay {key}")
                    seen.add(key)
                    counts[fold]["games"] += 1
                    for row in samples(game, fold, kinds, ranges, flying, counts[fold]):
                        print(json.dumps(row, separators=(",", ":")), file=target)
    if seen != set(splits):
        raise ValueError("missing split replays")
    return counts


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("splits", type=Path)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("sources", type=Path, nargs="+")
    args = parser.parse_args()
    print(
        json.dumps(
            extract(
                args.sources,
                json.loads(args.splits.read_bytes()),
                args.catalog,
                args.out,
            ),
            indent=2,
        )
    )
