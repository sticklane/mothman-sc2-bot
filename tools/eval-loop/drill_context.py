"""Attach before and after evidence to pro drills without changing policy inputs."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from archive_review import read
from drill_comparison import RADIUS
from interactions import STRIDE, form
from pair_audit import FOLLOW
from play_review import save
from replay_context import prepare


def state_at(states, side, tick, after=False):
    """Use complete simultaneous player reports outside the requested window."""
    samples = [{r["loop"]: r for r in states[str(p)]} for p in (side, 3 - side)]
    ticks = samples[0].keys() & samples[1].keys()
    if after:
        t = min((x for x in ticks if x >= tick), default=None)
    else:
        t = max((x for x in ticks if x <= tick), default=None)
    if t is None or abs(t - tick) > STRIDE:
        return None
    a, b = (rows[t] for rows in samples)
    return {
        "loop": t,
        "own": a,
        "opponent": b,
        "gap": {name: a[name] - b[name] for name in a if name != "loop"},
    }


def evidence(peer, raw, data):
    """Keep tracker evidence separate from player vision. Distances are local."""
    side, t, origin = peer["side"], peer["event"], peer["xy"]
    own, enemy = peer["tags"]
    start, stop = t - FOLLOW, t + FOLLOW
    units = data["units"]
    if not (
        raw["sha"] == peer["key"][3:]
        and raw["build"] == data["build"]
        and units[str(own)][0] == side
        and units[str(enemy)][0] == 3 - side
        and peer["loop"] < t <= raw["end"]
    ):
        raise ValueError("invalid pro interaction")
    orders = []
    for order in raw["orders"] or ():
        if not start <= order["loop"] <= stop:
            continue
        if (own if order["side"] == side else enemy) in order["selected"] or order[
            "target"
        ] in (own, enemy):
            orders.append(order)
    casualties = []
    for loop, kind, killer, source, victim, x, y, _ in data["events"]:
        if (
            kind != "kill"
            or not start <= loop <= stop
            or math.dist((x, y), origin) > RADIUS
        ):
            continue
        u = units.get(str(victim))
        if u and killer == 3 - u[0]:
            casualties.append([loop, u[0], form(u, loop), victim, source])
    # A later sighting near this location could be a unit that was simply
    # absent from a sparse tracker update. Do not call it a reinforcement.
    local = defaultdict(list)
    for loop, tag, x, y in data["positions"]:
        if (
            loop in (peer["loop"], peer["loop"] + STRIDE)
            and math.dist((x, y), origin) <= RADIUS
        ):
            u = units[str(tag)]
            local[loop].append([tag, u[0], form(u, loop), x, y])
    before = state_at(raw["states"], side, start)
    after = state_at(raw["states"], side, stop, after=True)
    delta = None
    if before and after:
        delta = {k: after["gap"][k] - v for k, v in before["gap"].items()}
    return {
        "side": side,
        "event": t,
        "tags": peer["tags"],
        "center": origin,
        "before": before,
        "after": after,
        "gap_change": delta,
        "positions": local,
        "casualties": casualties,
        "commands_available": raw["orders"] is not None,
        "orders": orders,
        "full_window": start >= 0 and stop <= raw["end"],
    }


def analyze(work, out, catalogs, jobs):
    groups = defaultdict(list)
    ids = set()
    for path in catalogs:
        for drill in json.loads(path.read_text())["scenarios"]:
            if drill["id"] in ids:
                raise ValueError("duplicate scenario")
            ids.add(drill["id"])
            peer = drill["reference"]["pro"]
            groups[peer["key"][3:]].append((drill["id"], peer))
    prepare(work, out / "raw", set(groups), jobs)
    counts = Counter(games=len(groups))
    with gzip.open(out / "context.jsonl.gz", "wt", compresslevel=2) as stream:
        for key, rows in groups.items():
            raw = read(out / "raw" / (key + ".json.gz"))
            data = json.loads((work / "pairs" / (key + ".json")).read_text())
            for sid, peer in rows:
                r = evidence(peer, raw, data)
                counts["scenarios"] += 1
                counts["no_protocol"] += int(not r["commands_available"])
                counts["paired_stats"] += int(r["gap_change"] is not None)
                counts["selected"] += int(
                    any(
                        r["tags"][0] in o["selected"]
                        and o["side"] == r["side"]
                        and o["loop"] < r["event"]
                        for o in r["orders"]
                    )
                )
                stream.write(
                    json.dumps(dict(r, id=sid, sha=key), separators=(",", ":")) + "\n"
                )
    save(out / "context.json", json.dumps(counts, indent=2))
    print(counts)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("catalogs", type=Path, nargs="+")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    analyze(args.work, args.out, args.catalogs, args.jobs)
