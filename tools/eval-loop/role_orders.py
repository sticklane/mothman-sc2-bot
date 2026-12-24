"""Compare selected groups and nearby formations in sampled replay contacts."""

import argparse
import gzip
import json
from bisect import bisect_left
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from choice_contacts import arc, center, decode, positions
from drill_comparison import WORKER_NAMES, unit
from interactions import form
from loss_sources import BUILDINGS

# Reporting cohorts only. Leave siege, splash and specialized units in the
# opposing roster without using their orders as examples of either style.
MELEE = {"zealot", "zergling", "ultralisk", "darktemplar"}
RANGED = {
    "marine",
    "marauder",
    "reaper",
    "hydralisk",
    "roach",
    "stalker",
    "adept",
    "immortal",
    "queen",
    "hellion",
    "thor",
    "ravager",
}
GROUND = (
    MELEE
    | RANGED
    | {
        "colossus",
        "siegetank",
        "siegetanksieged",
        "disruptor",
        "baneling",
        "widowmine",
        "widowmineburrowed",
        "hellbat",
        "hightemplar",
        "sentry",
        "archon",
        "lurkermp",
        "lurkermpburrowed",
        "infestor",
    }
)
STRUCTURES = {unit(n) for n in BUILDINGS}
RADIUS = 12
WINDOW = 90
FOLLOW = 45


def role(names):
    if names and names <= MELEE:
        return "melee"
    if names and names <= RANGED:
        return "ranged"
    if names <= GROUND and names & MELEE and names & RANGED:
        return "mixed"
    return None


def target_class(name, nearby):
    if name in WORKER_NAMES:
        return "worker"
    if name in STRUCTURES:
        return "structure"
    if name in GROUND:
        return "local_ground" if nearby else "other_ground"
    return "other" if name else "unknown"


def geometry(points, enemy, before, after):
    """Project common tags on the contact axis, keeping that axis fixed in time."""
    home, away = center([p[2:] for p in points.values()]), center(enemy)
    gap = dist(home, away)
    if gap < 1:
        return {}
    dx, dy = ((y - x) / gap for x, y in zip(home, away))

    def width(xy):
        offsets = [x * dy - y * dx for x, y in xy]
        return max(offsets) - min(offsets)

    def change(sample, sign):
        common = [k for k in points if k in sample and sample[k][:2] == points[k][:2]]
        if len(common) < 3:
            return None
        then = [sample[k][2:] for k in common]
        now = [points[k][2:] for k in common]
        return {
            "count": len(common),
            "widening": round(sign * (width(then) - width(now)), 2),
            "advance": round(
                sign
                * sum(
                    (u - v) * a for u, v, a in zip(center(then), center(now), (dx, dy))
                ),
                2,
            ),
        }

    # Split the observed line into thirds by lateral position. Either
    # wing lagging behind the center rules out a two-sided bow.
    line = sorted(
        (u[2] * dy - u[3] * dx, u[2] * dx + u[3] * dy) for u in points.values()
    )
    n = len(line) // 3
    wings = None
    if n >= 2 and line[n - 1][0] < line[n][0] and line[-n - 1][0] < line[-n][0]:

        def depth(part):
            return sum(x[1] for x in part) / len(part)

        wings = round(min(depth(line[:n]), depth(line[-n:])) - depth(line[n:-n]), 2)
    return {
        "wings": wings,
        "width": round(width([p[2:] for p in points.values()]), 2),
        "arc": arc([p[2:] for p in points.values()], enemy),
        "approach": change(before, -1),
        "follow": change(after, 1),
    }


def contact(t, snap, before, after, deaths=()):
    """A single local sample around the closest opposing pair per tick."""
    sides = [
        {k: u for k, u in snap.items() if u[0] == s and u[1] in GROUND} for s in (1, 2)
    ]
    nearest = min(
        (
            (dist(a[2:], b[2:]), i, j)
            for i, a in sides[0].items()
            for j, b in sides[1].items()
        ),
        default=None,
    )
    if not nearest or nearest[0] > RADIUS:
        return
    _, i, j = nearest
    mid = center([sides[0][i][2:], sides[1][j][2:]])
    groups = [
        {k: u for k, u in team.items() if dist(mid, u[2:]) <= RADIUS} for team in sides
    ]
    for side, team in enumerate(groups, 1):
        enemy = [u[2:] for u in groups[2 - side].values()]
        split = {
            label: {k: u for k, u in team.items() if u[1] in names}
            for label, names in [("melee", MELEE), ("ranged", RANGED)]
        }
        sizes = {key: len(g) for key, g in split.items()}

        def distance(g, enemy=enemy):
            return dist(center([u[2:] for u in g.values()]), center(enemy))

        front = (
            round(distance(split["ranged"]) - distance(split["melee"]), 2)
            if min(sizes.values()) >= 2
            else None
        )

        # Track loss of sampled tags even when the attacker is off screen.
        def killed(group, lo, hi):
            return sum(
                lo <= tick < hi and victim in group for tick, victim, x, y in deaths
            )

        for label, g in split.items():
            if len(g) >= 3 or (front is not None and label == "melee"):
                yield dict(
                    sample="position",
                    prior_deaths_nearby=sum(
                        t - WINDOW <= tick < t
                        and x is not None
                        and y is not None
                        and dist((x, y), mid) <= RADIUS
                        for tick, _, x, y in deaths
                    ),
                    own_losses=killed(g, t, t + WINDOW),
                    enemy_losses=killed(groups[2 - side], t, t + WINDOW),
                    t=t,
                    side=side,
                    role=label,
                    sizes=sizes,
                    enemy_count=len(enemy),
                    front=front,
                    mid=mid,
                    **geometry(g, enemy, before, after),
                )


def alive(u, at):
    return u[1] <= at and (u[5] is None or at < u[5])


def orders(t, snap, units, actions, start, stop):
    previous = {}
    for at, side, tags, cmd, victim, xy in actions:
        # Tracker deaths do not always have a matching selection delta.
        tags = [k for k in tags if k not in units or alive(units[k], at)]
        if not tags:
            previous.pop(side, None)
            continue
        # Do not join orders across intervening casts or subgroup adjustments.
        group = frozenset(tags)
        last = previous.setdefault(side, {})
        prior = last.get(tags[0])
        if prior and (prior[1] != group or any(last.get(k) != prior for k in tags)):
            prior = None
        for tag in tags:
            last[tag] = (at, group, cmd)
        if not start <= at < stop or cmd not in ("target", "attack", "move", "hold"):
            continue
        names = {unit(form(units[k], at)) if k in units else "?" for k in group}
        label = role(names)
        if not label:
            continue
        local = [
            snap[k][2:]
            for k in group
            if k in snap and snap[k][0] == side and snap[k][1] in names
        ]
        if len(local) * 2 < len(group):
            continue
        anchor = center(local)
        if any(dist(pt, anchor) > RADIUS for pt in local):
            continue
        foes = {
            k: u[2:]
            for k, u in snap.items()
            if u[0] == 3 - side
            and u[1] in GROUND
            and alive(units[k], at)
            and dist(anchor, u[2:]) <= RADIUS
        }
        if not foes:
            continue
        enemy = center(foes.values())
        target = unit(form(units[victim], at)) if victim in units else None
        prev = prior[2] if prior and 0 < at - prior[0] <= FOLLOW else None
        yield {
            "sample": "order",
            "t": t,
            "at": at,
            "side": side,
            "role": label,
            "kind": cmd,
            "count": len(group),
            "seen": len(local),
            "types": sorted(names),
            "target": target,
            "nearby": dict(Counter(unit(form(units[k], at)) for k in foes)),
            "target_class": target_class(target, victim in foes)
            if cmd == "target"
            else None,
            "previous": prev,
            "xy": xy,
            "anchor": anchor,
            "enemy": enemy,
            "near_point": dist(xy, enemy) <= RADIUS if xy else None,
            "change": round(dist(xy, enemy) - dist(anchor, enemy), 2) if xy else None,
        }


def analyze(game, actions):
    pts = positions(game)
    units = {int(k): v for k, v in game["units"].items()}
    deaths = sorted((e[0], e[4], e[5], e[6]) for e in game["events"] if e[1] == "kill")
    death_times = [v[0] for v in deaths]
    ticks = sorted(pts)
    times = [x[0] for x in actions]
    for i, t in enumerate(ticks):
        if {u[0] for u in pts[t].values() if u[1] in GROUND} != {1, 2}:
            continue
        yield from contact(
            t,
            pts[t],
            pts.get(t - 240, {}),
            pts.get(t + 240, {}),
            deaths[
                bisect_left(death_times, t - WINDOW) : bisect_left(
                    death_times, t + WINDOW
                )
            ],
        )
        start = max(t - WINDOW, (ticks[i - 1] + t + 1) // 2) if i else t - WINDOW
        stop = (
            min(t + WINDOW, (t + ticks[i + 1] + 1) // 2)
            if i + 1 < len(ticks)
            else t + WINDOW
        )
        window = actions[bisect_left(times, start - FOLLOW) : bisect_left(times, stop)]
        yield from orders(t, pts[t], units, window, start, stop)


def one(job):
    key, meta, pairs, events = job
    raw = pairs / (key + ".json")
    source = events / (key.removeprefix("pro") + ".gz")
    if not raw.exists() or not source.exists():
        return None
    game = json.loads(raw.read_bytes())
    with gzip.open(source) as f:
        actions = decode(*json.load(f), game["build"])
    if actions is None:
        return None
    return [
        dict(id=key, year=meta[r["side"]]["year"], mu=meta[r["side"]]["match"], **r)
        for r in analyze(game, actions)
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("players", "pairs", "events", "output"):
        parser.add_argument(arg, type=Path)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    jobs = defaultdict(dict)
    for r in json.loads(args.players.read_bytes())["rows"]:
        if r["key"].startswith("pro") and r["patch"] != "5.0.16":
            jobs[r["key"]][r["side"]] = r
    missing = []
    count = 0
    inputs = [
        (key, meta, args.pairs, args.events) for key, meta in sorted(jobs.items())
    ]
    with (
        ProcessPoolExecutor(args.workers) as pool,
        gzip.open(args.output, "wt", compresslevel=1) as out,
    ):
        for (key, *_), results in zip(inputs, pool.map(one, inputs), strict=True):
            if results is None:
                missing.append(key)
                continue
            for r in results:
                out.write(json.dumps(r) + "\n")
            count += len(results)
    print(
        json.dumps(
            {"games": len(inputs) - len(missing), "missing": missing, "rows": count}
        )
    )


if __name__ == "__main__":
    main()
