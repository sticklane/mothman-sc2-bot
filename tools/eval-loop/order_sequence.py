"""Measure what a selection does after a direct order while the target survives."""

import argparse
import gzip
import json
from collections import Counter, deque
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from choice_contacts import decode
from interactions import form
from map_orders import MOBILE, normalize_unit, pro_games, target_evidence

WINDOW = 16
LENGTH = 8
ACTIONS = ("target", "attack", "move", "hold", "blink")
ARMY = MOBILE - {"probe", "drone", "scv"}


def living(units, tag, side, tick):
    u = units.get(tag)
    return u and u[0] == side and u[1] <= tick and (u[5] is None or u[5] > tick)


def label(orders, i, tags, units, end):
    """Count a subsequent order to any surviving member. Silence is a separate outcome."""
    tick, side, _, _, victim, _ = orders[i]
    until = tick + WINDOW
    for j in range(i + 1, len(orders)):
        at, _, group, kind, target, _ = orders[j]
        if at > until:
            break
        if not group:
            return "unknown_selection"
        overlap = tags.intersection(group)
        if not overlap:
            continue
        if at == tick:
            return "same_tick"
        if not living(units, victim, 3 - side, at):
            return "target_gone"
        if not any(living(units, k, side, at) for k in overlap):
            return "actor_gone"
        if kind not in ACTIONS:
            return "other_order"
        if kind == "target":
            if not living(units, target, 3 - side, at):
                return "unknown_target"
            if target != victim:
                return "switch"
            before = set(orders[i][2])
            after = set(group)
            if after - before:
                return "added"
            return "same" if before == after else "subset"
        return kind
    if until > end:
        return "truncated"
    if not living(units, victim, 3 - side, until):
        return "target_gone"
    if not any(living(units, k, side, until) for k in tags):
        return "actor_gone"
    return "quiet"


def sequence(trail, tick, tags, victim):
    """Only past and current selections and commands. An uncertain selection breaks history."""
    steps = []
    for at, _, group, kind, target, _ in reversed(trail):
        if tick - at > 240 or not group:
            break
        shared = len(tags.intersection(group))
        if not shared:
            continue
        steps.append(
            [
                *(int(kind == a) for a in ACTIONS),
                int(target == victim),
                shared / len(tags),
                shared / len(group),
                min(len(group) / 16, 1.0),
                (tick - at) / 240,
            ]
        )
        if len(steps) == LENGTH:
            break
    return steps[::-1]


LABELS = ("quiet", "repeat", "switch", "move", "attack", "hold", "blink")


def decisions(data, commands, side, mu, end):
    units = {int(k): v for k, v in data["units"].items()}
    orders = sorted((x for x in commands if x[1] == side), key=lambda x: x[0])
    trail = deque()
    counts = Counter()
    rows = []
    repeats = []
    for i, cmd in enumerate(orders):
        tick, _, group, kind, target, _ = cmd
        trail.append(cmd)
        while trail[0][0] < tick - 240:
            trail.popleft()
        if kind != "target":
            continue
        counts["issued"] += 1
        if not group:
            counts["unresolved"] += 1
            continue
        if not living(units, target, 3 - side, tick):
            counts["invalid_target"] += 1
            continue
        actors = {
            tag: normalize_unit(form(units[tag], tick))
            for tag in group
            if living(units, tag, side, tick)
        }
        tags = {
            k
            for k, name in actors.items()
            if name in ARMY
            and not target_evidence(data, side, target, tick, name).get(
                "incompatible_target"
            )
        }
        if not tags:
            counts["no_army"] += 1
            continue
        y = label(orders, i, tags, units, end)
        membership = y if y in ("added", "same", "subset") else None
        if membership:
            y = "repeat"
        counts[y] += 1
        if y not in LABELS:
            continue
        # A follow-up may involve any eligible member. Never attribute it to
        # a guessed leader, or use the future recipient to name the selection.
        kinds = {actors[k] for k in tags}
        actor = kinds.pop() if len(kinds) == 1 else "mixed"
        enemy = normalize_unit(form(units[target], tick))
        if membership:
            # Follow-up membership is an outcome. Keep it outside the input tensor.
            repeats.append([tick, actor, enemy, membership])
        rows.append([tick, actor, enemy, sequence(trail, tick, tags, target), y])
    return {
        "matchup": mu,
        "side": side,
        "counts": counts,
        "rows": rows,
        "repeats": repeats,
    }


def parse(job):
    digest, sides, data, path = job
    with gzip.open(path) as f:
        tracker, events = json.load(f)
    orders = decode(tracker, events, data["build"])
    if orders is None:
        raise ValueError(f"Unknown command protocol in {digest}")
    return [
        dict(decisions(data, orders, side, mu, end), digest=digest, split=split)
        for side, mu, split, end in sides
    ]


def extract(runtime, out, jobs):
    root = runtime / "checks/route-0722/events"
    tasks = (
        (digest, sides, data, root / path.name)
        for digest, sides, data, path in pro_games(runtime)
    )
    with ProcessPoolExecutor(jobs) as pool:
        games = [g for batch in pool.map(parse, tasks, chunksize=2) for g in batch]
    with gzip.open(out, "xt", compresslevel=1) as stream:
        json.dump(games, stream, separators=(",", ":"))
    for split in ("train", "validation"):
        counts = Counter()
        for g in games:
            if g["split"] == split:
                counts.update(g["counts"])
        print(split, counts)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--jobs", type=int, default=6)
    args = p.parse_args()
    extract(args.runtime, args.out, args.jobs)
