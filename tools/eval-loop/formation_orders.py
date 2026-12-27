"""Inspect professional ground formations using recorded selections and target snapshots."""

import argparse
import gzip
import json
import sys
from bisect import bisect_left
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path
from statistics import median

from choice_contacts import RANGED, decode
from interactions import form
from map_orders import AIRBORNE, normalize_unit, pro_games, target_evidence
from order_sequence import ARMY, living
from replay_commands import COMMAND, expand_commands, record_player

GROUND = ARMY - AIRBORNE


def command_rows(tracker, events, build):
    """Preserve selection, order category, queue flag and command target snapshot."""
    players = {}
    for e in tracker:
        if e["_event"].endswith("SPlayerSetupEvent"):
            record_player(players, e)
    flags = {}
    raw = []
    for event in expand_commands(events):
        uid = (event.get("_userid") or {}).get("m_userId")
        if uid not in players:
            continue
        if event["_event"].endswith(".SCommandManagerResetEvent"):
            flags.pop(uid, None)
        if event["_event"] != COMMAND:
            continue
        if "_target_update" not in event:
            flags[uid] = event["m_cmdFlags"]
        unit = event["m_data"].get("TargetUnit") or {}
        pt = unit.get("m_snapshotPoint")
        raw.append(
            (
                event["_gameloop"],
                players[uid],
                bool(flags[uid] & 2),
                (pt["x"] / 4096, pt["y"] / 4096) if pt else None,
            )
        )
    decoded = decode(tracker, events, build)
    if decoded is None:
        raise ValueError("unsupported command build or player slots")
    orders = []
    for cmd, (tick, side, queued, pos) in zip(decoded, raw, strict=True):
        if cmd[:2] != (tick, side):
            raise ValueError("command streams disagree on loop or player")
        orders.append((*cmd, queued, pos))
    return orders


def extract(job):
    sha, sides, data, path = job
    with gzip.open(path) as f:
        tracker, events = json.load(f)
    orders = command_rows(tracker, events, data["build"])
    return {
        "sha": sha,
        "sides": sides,
        "units": data["units"],
        "positions": data["positions"],
        "orders": orders,
        "build": data["build"],
    }


def cache(root, path, jobs):
    tasks = (
        (sha, sides, data, root / "checks/route-0722/events" / source.name)
        for sha, sides, data, source in pro_games(root)
    )
    partial = path.with_suffix(".partial")
    i = 0
    with (
        ProcessPoolExecutor(jobs) as pool,
        gzip.open(partial, "xt", compresslevel=1) as f,
    ):
        for i, game in enumerate(pool.map(extract, tasks), 1):
            f.write(json.dumps(game, separators=(",", ":")) + "\n")
    if not i:
        raise ValueError("no matching pro games")
    partial.rename(path)
    print(i, "games", file=sys.stderr)


WINDOW = 22
FRESH = 8
SHOOTERS = GROUND & RANGED


def bearing(start, end, target):
    """Project an order onto the line to the enemy. Diagonals keep their lateral component."""
    d, r = dist(start, end), dist(start, target)
    if d < 1 or r < 1:
        return None
    dx, dy = ((b - a) / d for a, b in zip(start, end))
    ux, uy = ((b - a) / r for a, b in zip(start, target))
    along = dx * ux + dy * uy
    across = dx * uy - dy * ux
    return (
        "forward" if along >= 0.5 else "back" if along <= -0.5 else "across",
        round(along, 3),
        round(across, 3),
    )


def first(orders, i, group, units, until):
    """Find the next command to any live member. Unresolved selections break a chain."""
    for j in range(i + 1, len(orders)):
        t, s, tags, _kind, _, _, queued, _ = orders[j]
        if t > until:
            break
        if not tags:
            return None
        shared = {k for k in tags if k in group and living(units, k, s, t)}
        if shared:
            if queued or t == orders[i][0]:
                return None
            return j, shared
    return None


def cycles(orders, units, tracks, side, end):
    """One row per direct target order. Never expand a group order into many shots."""
    for i, (tick, _, tags, kind, victim, _, queued, point) in enumerate(orders):
        if (
            kind != "target"
            or queued
            or not point
            or tick + 2 * WINDOW > end
            or not living(units, victim, 3 - side, tick)
        ):
            continue
        names = {
            k: normalize_unit(form(units[k], tick))
            for k in tags
            if living(units, k, side, tick)
        }
        actors = {
            k
            for k, name in names.items()
            if name in SHOOTERS
            and not target_evidence({"units": units}, side, victim, tick, name).get(
                "incompatible_target"
            )
        }
        if not actors:
            continue
        types = {names[k] for k in actors}
        row = {
            "tick": tick,
            "unit": next(iter(types)) if len(types) == 1 else "mixed",
            "target": normalize_unit(form(units[victim], tick)),
            "size": len(actors),
            "selected": len(tags),
            "victim": victim,
        }
        nxt = first(orders, i, actors, units, tick + WINDOW)
        if nxt and orders[nxt[0]][3] == "move":
            step, movers = nxt
            at, _, group, _, _, dest, _, _ = orders[step]
            live = {k for k in actors if living(units, k, side, at)}
            row.update(
                wait=at - tick,
                moving=len(movers),
                live=len(live),
                added=len(set(group) - actors),
                destination=dest,
                enemy=point,
            )
            # A target snapshot from the opponent or a tracker point. Do not use a future position.
            angles = []
            for k in sorted(movers):
                seen = [v for v in tracks.get(k, ()) if at - FRESH <= v[0] <= at]
                if not seen or at - tick > FRESH:
                    continue
                when, source, xy = max(seen)
                if dist(xy, point) > 12:
                    continue
                angle = bearing(xy, dest, point)
                if angle:
                    angles.append((k, *angle, source, at - when, xy))
            row["sample"] = angles
            # Repeated move clicks count once. Require an unbroken chain on a common shooter.
            last, chain = step, movers
            while follow := first(orders, last, chain, units, at + WINDOW):
                last, chain = follow
                now, _, new, action, other, *_ = orders[last]
                if action == "move":
                    continue
                if action in ("attack", "target"):
                    row.update(
                        resume=now - at,
                        cycle=now - tick,
                        return_order=action
                        if action == "attack"
                        else "same"
                        if other == victim
                        else "switch",
                        returning=len(chain),
                        original_reselected=len(set(new) & actors),
                        target_alive=bool(living(units, victim, 3 - side, now)),
                    )
                break
        yield row


def relative(origin, point, axis):
    return bearing(origin, point, tuple(a + b for a, b in zip(origin, axis)))


def nearby_orders(orders, units, samples, side, window):
    """One observation per side and tracker tick. Require a shared nearby enemy."""
    for tick, sample in samples.items():
        own = {}
        foes = {}
        for tag, pt in sample.items():
            if tag not in units or not living(units, tag, units[tag][0], tick):
                continue
            name = normalize_unit(form(units[tag], tick))
            if name not in GROUND or "burrowed" in name or name == "siegetanksieged":
                continue
            if units[tag][0] == side:
                own[tag] = pt
            else:
                foes[tag] = pt
        if len(own) < 2 or not foes:
            continue
        idx = bisect_left(orders, tick, key=lambda e: e[0])
        moved = []
        seen = set()
        for j in range(idx, len(orders)):
            t, _, tags, kind, _, pt, queued, _ = orders[j]
            if t > tick + window or not tags:
                break
            fresh = (own.keys() & set(tags)) - seen
            seen.update(tags)
            if queued or kind != "move" or not fresh:
                continue
            for tag in sorted(fresh):
                if living(units, tag, side, t):
                    moved.append((tag, j, pt))
        # Only the closest common enemy defines the axis for a given pair.
        pairs = []
        for a, (u, j, p) in enumerate(moved):
            for v, k, q in moved[a + 1 :]:
                if j == k or dist(own[u], own[v]) > 6:
                    continue
                enemy = min(
                    foes,
                    key=lambda e: max(dist(own[u], foes[e]), dist(own[v], foes[e])),
                )
                if max(dist(own[u], foes[enemy]), dist(own[v], foes[enemy])) > 10:
                    continue
                # Require simultaneous distinct instructions. A later group reselect can cancel the first.
                if any(u in orders[m][2] for m in range(j + 1, k + 1)) or not living(
                    units, u, side, orders[k][0]
                ):
                    continue
                center = tuple((x + y) / 2 for x, y in zip(own[u], own[v]))
                if dist(center, foes[enemy]) < 2:
                    continue

                axis = tuple(x - y for x, y in zip(foes[enemy], center))
                l = relative(own[u], p, axis)
                r = relative(own[v], q, axis)
                if not l or not r:
                    continue
                opposite = {l[0], r[0]} == {"back", "forward"}
                cosine = l[1] * r[1] + l[2] * r[2]
                pairs.append(
                    {
                        "opposite": opposite,
                        "cosine": round(cosine, 3),
                        "u": u,
                        "v": v,
                        "moves": [
                            (
                                normalize_unit(form(units[tag], tick)),
                                orders[index][0] - tick,
                                own[tag],
                                goal,
                                angle,
                            )
                            for tag, index, goal, angle in ((u, j, p, l), (v, k, q, r))
                        ],
                        "enemy": foes[enemy],
                    }
                )
        if pairs:
            example = min(pairs, key=lambda p: (not p["opposite"], p["cosine"]))
            u, v = example["u"], example["v"]
            # Follow the two observed tags through reselections, including orders to larger groups.
            trace = []
            for j in range(
                bisect_left(orders, tick - WINDOW, key=lambda e: e[0]), len(orders)
            ):
                t, _, tags, kind, _, point, queued, pos = orders[j]
                if t > tick + 2 * WINDOW:
                    break
                recipients = [
                    k for k in (u, v) if k in tags and living(units, k, side, t)
                ]
                if recipients:
                    trace.append(
                        [t - tick, recipients, len(tags), kind, point or pos, queued]
                    )
            yield {
                "tick": tick,
                "pairs": len(pairs),
                "opposing": sum(p["opposite"] for p in pairs),
                "example": example,
                "trace": trace,
            }


def front_cycles(orders, units, samples, side, window):
    """Start from a local move. Recover attack-moves as well as focus orders."""
    for tick, sample in samples.items():
        local = {}
        enemy = {}
        for k, pos in sample.items():
            if k not in units or not living(units, k, units[k][0], tick):
                continue
            kind = normalize_unit(form(units[k], tick))
            if units[k][0] == side and kind in SHOOTERS:
                local[k] = pos
            if units[k][0] == 3 - side and kind in GROUND and "burrowed" not in kind:
                enemy[k] = pos
        if len(local) < 2 or not enemy:
            continue
        start = bisect_left(orders, tick, key=lambda e: e[0])
        for j in range(start, len(orders)):
            when, _, tags, action, _, goal, queued, _ = orders[j]
            if when > tick + window:
                break
            if action != "move" or queued:
                continue
            members = sorted(
                k for k in tags if k in local and living(units, k, side, when)
            )
            if len(members) < 2:
                continue
            center = tuple(
                sum(local[k][i] for k in members) / len(members) for i in range(2)
            )
            if max(dist(local[k], center) for k in members) > 5:
                continue
            foe = min(enemy, key=lambda k: dist(center, enemy[k]))
            distance = dist(center, enemy[foe])
            if not 2 <= distance <= 10:
                continue
            angle = bearing(center, goal, enemy[foe])
            if not angle:
                continue
            # Strict intersection. A different unit stepping after an attack is not a cycle.
            shared = set(members)
            before = None
            for i in range(j - 1, -1, -1):
                t, _, prior, kind, _, _, queue, _ = orders[i]
                if when - t > WINDOW or not prior:
                    break
                if shared.intersection(prior):
                    if not queue and kind in ("target", "attack") and t < when:
                        shared = {
                            k
                            for k in shared.intersection(prior)
                            if living(units, k, side, t)
                        }
                        if len(shared) >= 2:
                            before = kind
                    break
            if not before:
                continue
            return_to_sample = False
            last = j
            while follow := first(orders, last, shared, units, when + WINDOW):
                last, shared = follow
                if len(shared) < 2:
                    break
                after = orders[last][3]
                if after == "move":
                    continue
                if after in ("target", "attack"):
                    kinds = {normalize_unit(form(units[k], when)) for k in shared}
                    yield {
                        "tick": tick,
                        "offset": when - tick,
                        "wait": when - t,
                        "resume": orders[last][0] - when,
                        "unit": next(iter(kinds)) if len(kinds) == 1 else "mixed",
                        "nearest": normalize_unit(form(units[foe], tick)),
                        "angle": angle,
                        "range": distance,
                        "pre": before,
                        "post": after,
                        "observed": len(shared),
                        "center": center,
                        "enemy": enemy[foe],
                        "goal": goal,
                    }
                    # At most one eligible command per side and position sample.
                    return_to_sample = True

                break
            if return_to_sample:
                break


def analyze(game):
    units = {int(k): v for k, v in game["units"].items()}
    tracks = defaultdict(list)
    samples = defaultdict(dict)
    for t, k, x, y in game["positions"]:
        tracks[k].append((t, "grid", (x, y)))
        samples[t][k] = (x, y)
    for t, s, _, kind, target, _, _, pos in game["orders"]:
        if kind == "target" and pos and living(units, target, 3 - s, t):
            tracks[target].append((t, "target", pos))
    for side, mu, split, end in game["sides"]:
        orders = [o for o in game["orders"] if o[1] == side]
        for method, rows in (
            ("cycles", cycles(orders, units, tracks, side, end)),
            ("front", front_cycles(orders, units, samples, side, 16)),
            ("pairs", nearby_orders(orders, units, samples, side, 16)),
        ):
            for row in rows:
                yield dict(
                    sha=game["sha"],
                    build=game["build"],
                    split=split,
                    side=side,
                    matchup=mu,
                    method=method,
                    **row,
                )


def study(path, out):
    with gzip.open(path, "rt") as f, out.open("x") as dest:
        for line in f:
            for row in analyze(json.loads(line)):
                print(json.dumps(row, separators=(",", ":")), file=dest)


def describe(rows):
    counts = Counter(r["angle"][0] for r in rows)
    return {
        "orders": len(rows),
        "games": len({r["sha"] for r in rows}),
        "directions": counts,
        "attack_to_move": median(r["wait"] for r in rows) if rows else None,
        "move_to_attack": median(r["resume"] for r in rows) if rows else None,
    }


def report(path):
    with path.open() as f:
        rows = [json.loads(line) for line in f]
    front = [r for r in rows if r["method"] == "front"]
    groups = [r for r in rows if r["method"] == "cycles" and r["size"] >= 2]
    resumed = [r for r in groups if "resume" in r]
    pairs = [r for r in rows if r["method"] == "pairs"]
    return {
        "direct": len(groups),
        "moved": sum("wait" in r for r in groups),
        "resumed": len(resumed),
        "full_move": sum(r["moving"] == r["live"] for r in resumed),
        "one_of_many": sum(r["live"] > r["moving"] == 1 for r in resumed),
        "sampled": describe(front),
        "within_eight": describe([r for r in front if r["offset"] <= 8]),
        "pairs": len(pairs),
        "opposite": [r for r in pairs if r["opposing"]],
        "breakdown": {
            field: {
                key: describe([r for r in front if r[field] == key])
                for key in sorted({r[field] for r in front})
            }
            for field in ("pre", "unit", "nearest", "matchup", "split", "build")
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--jobs", type=int, choices=range(1, 13), default=6)
    args = parser.parse_args()
    args.output.mkdir(exist_ok=True)
    orders = args.output / "orders.gz"
    rows = args.output / "all.jsonl"
    if not orders.exists():
        cache(args.runtime, orders, args.jobs)
    study(orders, rows)
    print(json.dumps(report(rows), indent=2))
