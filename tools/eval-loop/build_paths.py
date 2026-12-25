"""Compare building choices at the same step of an opening, independent of timing grades."""

from collections import Counter, defaultdict
from itertools import groupby

from local_comparison import inventory, opening_at, stock_distance
from play_review import BASE
from situations import WINDOW


def commitment(name):
    # A proxy, multi-production opening or fast pool changes the response even at equal supply.
    if name.startswith(("Forward ", "Multiple ")) or name in {
        "Pool by 0:30",
        "Forge first",
    }:
        return name


def steps(game, side):
    """One observation per start tick. Group simultaneous starts without ordering them."""
    starts = sorted(
        (t, name)
        for t, owner, name, *_ in game["buildings"]
        if owner == side and t > 0 and not name.startswith("CreepTumor")
    )
    groups = [
        (t, tuple(n for _, n in rows)) for t, rows in groupby(starts, lambda p: p[0])
    ]
    past = []
    for i, (tick, names) in enumerate(groups):
        if tick >= 12 * WINDOW:
            break
        stock = inventory(game, side, tick)
        yield {
            "tick": tick,
            "anchor": names,
            "prefix": past[-4:],
            "stock": stock,
            "bases": sum(stock.get(b, 0) for b in BASE),
            "opening": opening_at(game, side, tick),
            "following": [group for _, group in groups[i + 2 : i + 4]],
            "next": groups[i + 1][1] if i + 1 < len(groups) else (),
        }
        past.append(names)


def bucket(match, step):
    return (
        match,
        step["anchor"],
        step["bases"],
        tuple(map(commitment, step["opening"])),
    )


def distance(a, b):
    # Pending structures can finish in a different order on another patch.
    drift = abs(a["tick"] - b["tick"]) / WINDOW
    if drift > 4:
        return
    stock = stock_distance(a["stock"], b["stock"])
    size = min(sum(s.values()) for s in (a["stock"], b["stock"]))
    if stock > max(2, size // 2):
        return
    x, y = a["prefix"], b["prefix"]
    order = abs(len(x) - len(y)) + sum(i != j for i, j in zip(reversed(x), reversed(y)))
    opening = sum(i != j for i, j in zip(a["opening"], b["opening"], strict=True))
    return stock + order + opening + drift / 2


def difference(step, peers):
    """Compare the same copy of a building, even if the orders are reversed."""
    if len(peers) < 5 or not step["next"]:
        return
    # A simultaneous group has no single next choice. Keep it in the denominator.
    votes = Counter((p["next"][0], p["copy"]) for p in peers if len(p["next"]) == 1)
    if not votes:
        return
    (name, copy), n = votes.most_common(1)[0]
    if 3 * n < 2 * len(peers):
        return
    have = step["stock"].get(name, 0)
    if have >= copy:
        status = "Already started"
    elif have + step["next"].count(name) >= copy:
        return
    elif (
        have + sum(group.count(name) for group in [step["next"], *step["following"]])
        >= copy
    ):
        status = "Started later"
    elif len(step["following"]) < 2:
        status = "Incomplete sequence"
    else:
        status = "Outside next three starts"
    return {"name": name, "copy": copy, "votes": n, "status": status}


class BuildPaths:
    def __init__(self):
        self.rows = defaultdict(list)

    def add(self, sha, game):
        for side in (1, 2):
            match = game["bases"][str(side)][0] + "v" + game["bases"][str(3 - side)][0]
            for step in steps(game, side):
                self.rows[bucket(match, step)].append((sha, side, game["build"], step))

    def find(self, sha, match, build, step, *, exclude_patch=False):
        choices = {}
        for ref, side, patch, other in self.rows.get(bucket(match, step), ()):
            if ref == sha or (exclude_patch and build == patch):
                continue
            cost = distance(step, other)
            if cost is None:
                continue
            rank = (patch != build, cost, ref, side, other["tick"])
            if ref not in choices or rank < choices[ref][0]:
                choices[ref] = (rank, patch, other)
        if len(choices) < 3:
            return []
        best = sorted(choices.values())
        if sum(patch == build for _, patch, _ in best) >= 3:
            best = [r for r in best if not r[0][0]]
        return [
            {
                "sha": rank[2],
                "side": rank[3],
                "build": patch,
                "tick": other["tick"],
                "opening": other["opening"],
                "prefix": other["prefix"],
                "next": other["next"],
                "following": other["following"],
                "copy": other["stock"].get(other["next"][0], 0) + 1
                if len(other["next"]) == 1
                else None,
                "stock_difference": stock_distance(step["stock"], other["stock"]),
            }
            for rank, patch, other in best[:8]
        ]
