"""Start with an interaction and recover the participants' earlier evidence."""

import json
import math
from bisect import bisect_left
from collections import defaultdict
from itertools import combinations

from clips import WORKERS
from play_review import OMIT

# Positions in the archive are sparse. Never extrapolate from the last point.
STRIDE = 240


def sample_tick(t):
    return (t + STRIDE // 2) // STRIDE * STRIDE


def form(u, t):
    for tick, name in reversed(u[6]):
        if tick <= t:
            return name
    return u[2]


def proximity(positions, radius):
    """Keep the nearest opponent of each type, including screens in front of shooters.

    This is a bounded set of leads. It cannot establish player vision.
    """
    sides = [[], []]
    for tag, (p, n, x, y) in positions.items():
        if n not in OMIT and p in (1, 2):
            sides[p - 1].append((tag, x, y))
    closest = {}
    for a, x, y in sides[0]:
        for b, u, v in sides[1]:
            if abs(u - x) > radius or abs(v - y) > radius:
                continue
            d = (u - x) ** 2 + (v - y) ** 2
            if d > radius**2:
                continue
            pair = (d, a, b, (x + u) / 2, (y + v) / 2)
            for i in ((a, positions[b][1]), (b, positions[a][1])):
                if i not in closest or pair < closest[i]:
                    closest[i] = pair
    return sorted(set(closest.values()))


def indexed_windows(folder, key, game, radius):
    path = folder / (key + ".json")
    if not path.is_file():
        return [], None
    data = json.loads(path.read_text())
    if data["build"] != game["build"]:
        raise ValueError(f"{key}: wrong interaction index build")
    return list(windows(data, radius)), data["orders"]


def controller_pairs(pos, radius):
    """Find near units across controllers without assuming who is allied."""
    groups = defaultdict(dict)
    for tag, (owner, name, x, y) in pos.items():
        groups[owner][tag] = (name, x, y)
    for left, right in combinations(sorted(groups), 2):
        projected = {
            tag: (side, *unit)
            for side, owner in enumerate((left, right), 1)
            for tag, unit in groups[owner].items()
        }
        yield from proximity(projected, radius)


def windows(data, radius, *, scenario=False):
    units = {int(k): v for k, v in data["units"].items()}
    samples = defaultdict(dict)
    tracks = defaultdict(list)
    for tick, i, x, y in data["positions"]:
        u = units[i]
        samples[tick][i] = (u[0], form(u, tick), x, y)
        tracks[i].append([tick, x, y])
    events = list(data["events"])
    nearby = controller_pairs if scenario else proximity
    for tick, pos in samples.items():
        for _, a, b, x, y in nearby(pos, radius):
            events.append((tick, "near", pos[a][0], a, b, x, y, None))
    previous = {}
    for t, kind, p, a, b, x, y, ability in sorted(events, key=lambda e: e[0]):
        actor = units.get(a)
        other = units.get(b)
        if not actor or actor[1] > t:
            continue
        if kind == "product":
            # Force Fields belong to player zero. Use the creator's owner.
            if p not in (0, actor[0]):
                continue
            p = actor[0]
            target = ability
        else:
            if not other or other[1] > t or actor[0] != p:
                continue
            if other[0] == p or (not scenario and other[0] != 3 - p):
                continue
            target = form(other, t)
            if target in OMIT:
                continue
        source = form(actor, t)
        if source in OMIT:
            continue
        before = []
        for tag in (a, b):
            path = tracks.get(tag, [])
            stop = bisect_left(path, [t])
            before.append(
                [pt for pt in path[max(0, stop - 2) : stop] if t - pt[0] <= 2 * STRIDE]
            )
        # A range change needs the same two full tags at an earlier tick.
        delta = None
        if kind == "near":
            prior = {pt[0]: pt[1:] for pt in before[0]}
            for tick, u, v in reversed(before[1]):
                if tick in prior:
                    delta = [
                        tick,
                        round(math.dist(prior[tick], (u, v)), 2),
                        round(math.dist(samples[t][a][2:], samples[t][b][2:]), 2),
                    ]
                    break
        # Look up the exact pair independently of the proximity shortlist.
        # Only compare positions from the same tick, strictly before the event.
        separation = []
        if kind in ("kill", "target"):
            previous_xy = {pt[0]: pt[1:] for pt in before[0]}
            separation = [
                [tick, round(math.dist(previous_xy[tick], (x0, y0)), 2)]
                for tick, x0, y0 in before[1]
                if tick in previous_xy
            ]
        pair = tuple(sorted((a, b))) if b is not None else None
        prev = previous.get(pair)
        if pair and kind != "product":
            previous[pair] = [t, kind]
        yield {
            "loop": t,
            "kind": kind,
            "side": p,
            "source": source,
            "target": target,
            "tags": [a, b],
            "xy": [x, y],
            "before": before,
            "range": delta,
            "separation": separation,
            "caster_xy": samples.get(t // STRIDE * STRIDE, {}).get(a, [None, None])[2:]
            if kind == "product"
            else None,
            "prior": prev if prev and 0 < t - prev[0] <= 2 * STRIDE else None,
        }


def impacts(events, sources, victims, *, radius=11, lookback=224):
    """Group credited losses by actor and tick. Retain only earlier local evidence."""
    groups = defaultdict(list)
    direct = []
    for event in events:
        if event["kind"] not in ("kill", "target"):
            continue
        direct.append(event)
        if (
            event["kind"] == "kill"
            and event["source"] in sources
            and event["target"] in victims
        ):
            groups[event["loop"], event["tags"][0]].append(event)
    direct.sort(key=lambda e: e["loop"])
    ticks = [e["loop"] for e in direct]
    for (loop, actor), hits in groups.items():
        prior = [
            e
            for e in direct[
                bisect_left(ticks, loop - lookback) : bisect_left(ticks, loop)
            ]
            if any(math.dist(e["xy"], hit["xy"]) <= radius for hit in hits)
        ]
        yield {
            "loop": loop,
            "actor": actor,
            "side": hits[0]["side"],
            "hits": hits,
            "prior": prior,
        }


def signature(e, side, normalize):
    """Use only directed observations for drill lookups. Do not score proximity."""
    if e["kind"] == "product":
        if side == e["side"]:
            return "product", normalize(e["source"]), e["target"]
    elif e["kind"] == "near" and e["range"] and e["range"][1] != e["range"][2]:
        a, b = normalize(e["source"]), normalize(e["target"])
        return ("distance", a, b) if side == e["side"] else ("distance", b, a)
    elif e["kind"] in ("kill", "target"):
        a, b = normalize(e["source"]), normalize(e["target"])
        if side == e["side"]:
            return e["kind"], a, b
        if e["target"] in WORKERS:
            return "worker " + e["kind"], b, a
    return None


class Evidence:
    """Index examples by matchup and both roles. Keep drill counts distinct from event counts."""

    def __init__(self):
        self.index = defaultdict(lambda: defaultdict(lambda: [0, set(), None]))
        self.available = defaultdict(list)

    def record(self, key, game, events, sites, normalize, stats, radius):
        races = [game["bases"][str(p)][0] for p in (1, 2)]
        match = [races[0] + "v" + races[1], races[1] + "v" + races[0]]
        built = [set(), set()]
        for seq in ["positions", "born", "buildings"]:
            for _, p, n, *_ in game[seq]:
                if p in (1, 2):
                    built[p - 1].add(normalize(n))
        for i in range(2):
            self.available[match[i]].append((key, built[i], built[1 - i]))
        centers = defaultdict(list)
        for s in sites:
            if s["origin"] == "loss":
                centers[s["loop"]].append(s["xy"])
        for e in events:
            k = e["kind"]
            stats[k] += 1
            covered = any(
                math.dist(c, e["xy"]) <= radius for c in centers[sample_tick(e["loop"])]
            )
            if not covered:
                stats["outside_" + k] += 1
            if e["range"]:
                stats["earlier_distance"] += 1
            if e.get("separation"):
                stats["tracked_" + k] += 1
                if len(e["separation"]) > 1:
                    stats["twice_" + k] += 1
            if all(e["before"]):
                stats["earlier_both"] += 1
            if k == "near" and not e["range"]:
                continue
            for p in (1, 2):
                sig = signature(e, p, normalize)
                if not sig:
                    continue
                r = self.index[match[p - 1]][sig]
                r[0] += 1
                r[1].add(key)
                rank = (
                    len(e.get("separation", [])),
                    bool(e["prior"]),
                    sum(bool(x) for x in e["before"]),
                    not covered,
                )
                if r[2] is None or r[2][0] < rank:
                    r[2] = (
                        rank,
                        dict(
                            e,
                            key=key,
                            players=game["names"],
                            map=game["map"],
                            patch=game["patch"],
                            perspective=p,
                            near_old=covered,
                        ),
                    )

    def lookup(self, row, worker_names, ignore):
        ours, enemy = set(row["our"]), set(row["enemy"])
        matches = self.available[row["matchup"]]
        feasible = len(
            {key for key, a, b in matches if ours - ignore <= a and enemy - ignore <= b}
        )
        result = {"available_games": feasible}
        bykind = {}
        for (k, a, b), (count, keys, example) in self.index[row["matchup"]].items():
            if a not in ours:
                continue
            if k == "product":
                if b not in row["expected_effects"]:
                    continue
            elif b not in enemy:
                continue
            elif row["role"] == "defend":
                # Distance is symmetric and has no attacker. The lookup
                # perspective already puts the defending unit first.
                if k == "distance":
                    if a not in worker_names:
                        continue
                elif not k.startswith("worker "):
                    continue
            elif row["role"] == "raid":
                if b not in worker_names:
                    continue
            elif a in worker_names or b in worker_names:
                continue
            bucket = bykind.setdefault(k, [0, set(), None])
            bucket[0] += count
            bucket[1].update(keys)
            if bucket[2] is None or example[0] > bucket[2][0]:
                bucket[2] = example
        result["actions"] = {
            k: {"events": n, "games": len(games), "example": ex[1]}
            for k, (n, games, ex) in bykind.items()
        }
        result["movement"] = result["actions"].pop("distance", None)
        return result
