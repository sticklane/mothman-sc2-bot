"""Imitate local pro commands. No future positions, match outcome or player identity as input."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from functools import cache
from pathlib import Path

from drill_comparison import unit
from interactions import form
from loss_sources import UNITS
from mix_drills import arena_module

# Direct unit targets, point attacks, and motion relative to the nearest contact.
ACTIONS = ("target", "attack", "close", "back", "side", "hold", "blink")
PREVIOUS = ("unknown", "target", "attack", "move", "hold", "blink")
RADIUS = 12
WINDOW = 36
WORKERS = {45, 84, 104}
NONCOMBAT = WORKERS | {106, 893, 82, 1911, 129, 1912, 81, 136, 54, 56, 499}


# The raw replay normalization and the arena share SC2's integer type IDs.
@cache
def vocabulary():
    mobile = {unit(k) for k in UNITS}
    table = {
        unit(k): v for k, v in arena_module().UNIT_IDS.items() if unit(k) in mobile
    }
    return table


def geometry(origin, friends, enemies):
    """Rotation-invariant features. The actor does not count as its own support."""
    x, y = origin
    nearby = []
    for tag, kind, u, v in enemies:
        d2 = (x - u) ** 2 + (y - v) ** 2
        if d2 <= RADIUS**2:
            nearby.append((d2, tag, kind, u - x, v - y))
    if not nearby:
        return None
    d2, _, foe, dx, dy = min(nearby)
    near = math.sqrt(d2)
    support = front = packed = workers = 0
    for kind, u, v in friends:
        gap = (x - u) ** 2 + (y - v) ** 2
        if gap <= RADIUS**2:
            workers += int(kind in WORKERS)
            support += int(kind not in WORKERS)
            packed += int(gap <= 3**2)
            front += int((u - x) * dx + (v - y) * dy > 0)
    n = len(nearby)
    scale = lambda count: math.log1p(count) / 4
    return (
        foe,
        [
            near / RADIUS,
            scale(support),
            scale(n),
            scale(packed),
            scale(workers),
            scale(front),
            scale(sum(e[0] <= 4**2 for e in nearby)),
            scale(sum(e[2] in WORKERS for e in nearby)),
            scale(sum(e[2] == foe for e in nearby)),
            (support + 1 - n) / (support + 1 + n),
        ],
        (dx, dy),
    )


def direction(point, origin, axis):
    if not point:
        return None
    a, b = point[0] - origin[0], point[1] - origin[1]
    dx, dy = axis
    length = math.hypot(a, b) * math.hypot(dx, dy)
    if length == 0:
        return None
    cosine = (a * dx + b * dy) / length
    return "close" if cosine > 0.5 else "back" if cosine < -0.5 else "side"


def alive(unit_record, tick):
    return unit_record[1] <= tick and (unit_record[5] is None or tick < unit_record[5])


def contacts(game, kinds, *, max_lag=WINDOW):
    """Use the freshest eligible sample per actor, with one vote per order."""
    if not 1 <= max_lag <= WINDOW:
        raise ValueError(f"max_lag must be between 1 and {WINDOW} loops")
    units = {int(k): v for k, v in game["units"].items()}
    sides = {s: (mu, split) for s, mu, split, _ in game["sides"]}
    by_tick = defaultdict(dict)
    for tick, tag, x, y in game["positions"]:
        u = units[tag]
        kind = kinds.get(unit(form(u, tick)))
        if kind and u[0] in sides and alive(u, tick):
            by_tick[tick][tag] = (u[0], kind, x, y)
    orders = game["orders"]
    i = 0
    past = {}
    samples_by_order = defaultdict(dict)
    for tick, frame in sorted(by_tick.items()):
        while i < len(orders) and orders[i][0] <= tick:
            when, side, tags, action, _, _, queued, _ = orders[i]
            if not queued:
                for tag in tags:
                    past[side, tag] = (when, action)
            i += 1
        groups = defaultdict(list)
        for tag, (owner, kind, x, y) in frame.items():
            groups[owner].append((tag, kind, x, y))
        if not groups[1] or not groups[2]:
            continue
        used = set()
        for j in range(i, len(orders)):
            when, side, tags, action, target, point, queued, _ = orders[j]
            if when > tick + max_lag:
                break
            if queued or side not in sides or not tags:
                continue
            fresh = set(tags).difference(used)
            used.update(tags)
            if action not in PREVIOUS[1:]:
                continue
            if action == "target":
                victim = units.get(target)
                if victim is None or victim[0] != 3 - side or not alive(victim, when):
                    continue
            for tag in sorted(fresh.intersection(frame)):
                owner, kind, x, y = frame[tag]
                actor = units[tag]
                if owner != side or kind in NONCOMBAT or not alive(actor, when):
                    continue
                if any(tick < changed <= when for changed, _ in actor[6]):
                    continue
                info = geometry(
                    (x, y),
                    (t[1:] for t in groups[side] if t[0] != tag),
                    groups[3 - side],
                )
                if info is None:
                    continue
                foe, vec, axis = info
                label = direction(point, (x, y), axis) if action == "move" else action
                if not label:
                    continue
                then, prev = past.get((side, tag), (-1000, None))
                if tick - then > WINDOW or prev not in PREVIOUS:
                    prev = "unknown"
                mu, split = sides[side]
                samples_by_order[j][tag] = [
                    game["sha"],
                    split,
                    mu,
                    tick,
                    side,
                    j,
                    kind,
                    foe,
                    PREVIOUS.index(prev),
                    vec,
                    ACTIONS.index(label),
                ]
    for order in sorted(samples_by_order):
        samples = samples_by_order[order]
        for tag in sorted(samples):
            yield [*samples[tag], 1 / len(samples)]


def extract(sources, out, *, max_lag=WINDOW):
    seen = set()
    counts = Counter()
    kinds = vocabulary()
    with gzip.open(out, "wt", compresslevel=2) as target:
        for src in sources:
            with gzip.open(src) as stream:
                for line in stream:
                    game = json.loads(line)
                    key = game["sha"]
                    if key in seen or len({s[2] for s in game["sides"]}) != 1:
                        raise ValueError(f"duplicate replay or crossed split {key}")
                    seen.add(key)
                    for row in contacts(game, kinds, max_lag=max_lag):
                        counts[row[1], row[2][0]] += 1
                        print(json.dumps(row, separators=(",", ":")), file=target)
    print(len(seen), counts, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("files", type=Path, nargs="+")
    parser.add_argument(
        "--max-lag",
        type=int,
        choices=range(1, WINDOW + 1),
        default=WINDOW,
        metavar="LOOPS",
        help="maximum loops between tracker sample and labeled order",
    )
    args = parser.parse_args()
    extract(args.files, args.out, max_lag=args.max_lag)
