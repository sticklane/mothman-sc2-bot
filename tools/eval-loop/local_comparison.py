"""Find comparable decisions from first contact, before looking at later losses."""

from collections import Counter, defaultdict
from enum import IntEnum
from statistics import mean, median

from decision_mining import POSITION_INTERVAL, extract
from play_review import profile
from situations import SCOUTS, WINDOW


class Support(IntEnum):
    CLOSE = 0
    WIDER = 1
    SITUATIONAL = 2


def opening_at(game, side, tick):
    # The opening stops changing after three minutes. Earlier decisions may
    # only see buildings already started. Never condition on the next purchase.
    cutoff = min(tick, 6 * WINDOW)
    view = dict(game, buildings=[b for b in game["buildings"] if b[0] <= cutoff])
    return tuple(profile(view, s)["opening"] for s in (3 - side, side))


def inventory(game, side, tick):
    """Count only structures alive by this tick. Never use future completion."""
    stock = Counter()
    for start, owner, name, _, _, done, death, *_ in game["buildings"]:
        if (
            owner != side
            or start > tick
            or death is not None
            and death <= tick
            or name.startswith("CreepTumor")
        ):
            continue
        stock[name] += 1
        if done is None or done > tick:
            stock["pending " + name] += 1
    return dict(stock)


def stock_distance(a, b):
    return sum(
        abs(min(a.get(name, 0), 3) - min(b.get(name, 0), 3))
        for name in a.keys() | b.keys()
    )


def observations(game):
    rows = sorted(extract(game, full_game=True), key=lambda r: r[1])
    last = {}
    openings = {}
    for side, tick, x, y, ctx, outcome in rows:
        if ctx["role"] == "loss" or tick + WINDOW > game["end"]:
            continue
        if ctx["role"] == "economy":
            key = side, min(tick, 6 * WINDOW)
            if key not in openings:
                openings[key] = opening_at(game, side, tick)
            ctx["opening"] = openings[key]
            ctx["stock"] = inventory(game, side, tick)
        if ctx["role"] in ("defend", "raid") and ctx["threat"] not in SCOUTS | {
            "Unknown"
        }:
            key = side, ctx["role"], x, y
            if key in last and 0 < tick - last[key] <= WINDOW + POSITION_INTERVAL:
                ctx["recentContact"] = tick - last[key]
            last[key] = tick
        yield side, tick, ctx, outcome


def event(ctx, tick):
    """Keep raw killer mode, victim type and direction, even between position reports."""
    return tuple(
        sorted(
            (i, killer, victim)
            for i, losses in enumerate(ctx.get("losses", []))
            for t, victim, _, _, killer in losses
            if t == tick and killer and killer != "Unknown"
        )
    )


def opening_family(name):
    # Keep proxies, fast pools, multiple production facilities and tech-first
    # commitments distinct. A gas or expansion sequence can drift with a patch.
    if name in {"Gateway first", "Nexus first"}:
        return "Protoss development"
    return name


def key(match, tick, c):
    role = c["role"]
    if role == "economy":
        own, enemy = c["opening"]
        return (match, role, c["ready"], opening_family(own), opening_family(enemy))
    if role == "loss":
        return
    # Main and expansion defenses can be useful to each other. A site
    # already lost has a different objective.
    site = "base" if c["site"] in ("main", "expansion") else c["site"]
    hit = event(c, tick)
    if hit:
        return (match, role, site, "casualty", tuple(sorted(set(hit))))
    if c.get("losses") or c["threat"] in SCOUTS | {"Unknown"}:
        return
    if c["threat"] in c["sample"][int(role != "raid")]:
        return (match, role, site, "position", c["threat"])


def differences(c, other):
    if c["role"] == "economy":
        return [
            name
            for name, x, y in (
                ("our opening", *[r["opening"][0] for r in (c, other)]),
                ("enemy opening", *[r["opening"][1] for r in (c, other)]),
                ("bases started", c["bases"], other["bases"]),
            )
            if x != y
        ]
    return [
        name
        for name, x, y in (
            ("site", c["site"], other["site"]),
            (
                "recent visit",
                bool(c.get("recentContact")),
                bool(other.get("recentContact")),
            ),
            ("static defenses", set(c["static"]), set(other["static"])),
            (
                "other contacts",
                list(map(bool, c["parallel"])),
                list(map(bool, other["parallel"])),
            ),
        )
        if x != y
    ]


def distance(t, c, u, other, *, wider=False):
    # Evaluate each side independently. Missing position samples give no
    # evidence for either an empty base or a one-unit force.
    dt = abs(t - u)
    if c["role"] == "economy":
        early = min(t, u) < 6 * WINDOW
        if dt > (0 if early else WINDOW if min(t, u) < 12 * WINDOW else 2 * WINDOW):
            return
        pending = abs(c["bases"] - other["bases"])
        if pending > 1 or (min(t, u) < 8 * WINDOW and pending):
            return
        if bool(c["lost"]) != bool(other["lost"]) or bool(c["parallel"][0]) != bool(
            other["parallel"][0]
        ):
            return
        diff = abs(c["workers"] - other["workers"])
        if diff > 3:
            return
        return (
            dt / WINDOW
            + diff / 2
            + 2 * len(differences(c, other))
            + stock_distance(c["stock"], other["stock"]) / 2
        )
    limit = 12 if wider else 8
    if dt > (2 if min(t, u) < 8 * WINDOW else limit) * WINDOW:
        return
    if bool(c["static"]) != bool(other["static"]):
        return
    if wider and abs(c["hit"] - other["hit"]) > 1:
        return
    cost = dt / ((6 if wider else 4) * WINDOW)
    cost += abs(len(c["front"]) - len(other["front"])) / 4
    for left, right in zip(c["sample"], other["sample"], strict=True):
        small, large = sorted((sum(left.values()), sum(right.values())))
        if small:
            shared = sum(min(count, right.get(name, 0)) for name, count in left.items())
            if not shared or large > (3 if wider else 2) * small:
                return
            cost += 1 - shared / large
        elif large:
            if large > (6 if wider else 3):
                return
            cost += 1
    if wider:
        cost += len(differences(c, other)) / 2
        return cost if cost <= 5 else None
    cost += (c["site"] != other["site"]) + abs(c["hit"] - other["hit"])
    cost += len(set(c["static"]) ^ set(other["static"]))
    cost += bool(c.get("recentContact")) != bool(other.get("recentContact"))
    cost += (
        sum(
            abs(min(2, x) - min(2, y))
            for x, y in zip(c["parallel"], other["parallel"], strict=True)
        )
        / 4
    )
    return cost if cost <= 4 else None


def state_key(match, tick, c):
    """After the opening, compare economies that have converged."""
    return (match, tick, c["ready"], c["bases"])


def state_distance(t, c, u, other):
    if min(t, u) < 6 * WINDOW:
        return
    # Do not cross a proxy or all-in commitment during the opening response.
    for a, b in zip(c["opening"], other["opening"], strict=True):
        if a == b:
            continue
        if min(t, u) < 12 * WINDOW and any(
            name.startswith(("Forward ", "Multiple "))
            or name in {"Pool by 0:30", "Forge first", "Unknown"}
            for name in (a, b)
        ):
            return
    d = distance(t, c, u, other)
    if d is None:
        return
    # A different opening label needs supporting evidence from current buildings.
    if stock_distance(c["stock"], other["stock"]) > (
        4 if min(t, u) < 12 * WINDOW else 8
    ):
        return
    return d


def situational_distance(t, c, u, other):
    """Last resort for sparse groups. The index still fixes the interaction."""
    age = min(t, u)
    drift = abs(t - u) / WINDOW
    if c["role"] == "economy":
        # Timing and opening commitments dominate early. Later, prioritize
        # capacity, the mix of buildings and the rate of worker production.
        if age < 12 * WINDOW or drift > 4 or c["ready"] != other["ready"]:
            return
        if bool(c["lost"]) != bool(other["lost"]) or bool(c["parallel"][0]) != bool(
            other["parallel"][0]
        ):
            return
        pending = abs(c["bases"] - other["bases"])
        if pending > 1:
            return
        stock = stock_distance(c["stock"], other["stock"])
        size = sum(min(3, v) for row in (c, other) for v in row["stock"].values())
        if stock > max(4, size * 0.45):
            return
        workers = abs(c["workers"] - other["workers"])
        if workers > 5:
            return
        cost = drift / 2 + pending + workers / 2 + 6 * stock / max(1, size)
        cost += (
            sum(a != b for a, b in zip(c["opening"], other["opening"], strict=True)) / 2
        )
    else:
        if drift > (2 if age < 8 * WINDOW else 16):
            return
        if bool(c["static"]) != bool(other["static"]):
            return
        hits = abs(c["hit"] - other["hit"])
        if hits > 1:
            return
        cost = drift / 8 + hits + len(differences(c, other)) / 2
        cost += min(1, abs(len(c["front"]) - len(other["front"])) / 4)
        overlap = False
        missing = 0
        for left, right in zip(c["sample"], other["sample"], strict=True):
            small, large = sorted((sum(left.values()), sum(right.values())))
            if not large:
                continue
            if not small:
                # One missing sample need not rule out a known kill. Still
                # charge uncertainty according to the size of the other force.
                missing = max(missing, large)
                cost += 1 + large / 10
                continue
            shared = sum(min(count, right.get(name, 0)) for name, count in left.items())
            if large > 6 * small:
                return
            overlap |= bool(shared)
            cost += 1 - shared / small + (large / small - 1) / 4
        if not overlap and missing > 6:
            return
    return cost if cost <= 5 else None


def worker_killers(role, outcome):
    """Describe the following exchange only after selecting peers."""
    if role not in ("defend", "raid") or not outcome.get("workerHits"):
        return {}
    hits = outcome["workerHits"][int(role == "raid")]
    return dict(Counter(name for _, name in hits).most_common())


def worker_intervals(role, outcome):
    """Local deaths after contact in three successive ten-second intervals."""
    if role not in ("defend", "raid"):
        return None
    side = int(role == "raid")
    # The miner omits workerHits when neither player lost workers.
    if not outcome.get("workerHits"):
        if "worker" in outcome and outcome["worker"][side] == 0:
            return [0, 0, 0]
        return None
    hits = outcome["workerHits"][side]
    width = WINDOW // 3
    return [
        sum(start < t <= start + width for t, _ in hits)
        for start in range(0, WINDOW, width)
    ]


def measure(role, y):
    if role == "economy":
        return y["workers"]
    if role == "field":
        return y["unit"][1] - y["unit"][0]
    return y["worker"][int(role == "raid")]


def label(role, value):
    # Binary error for worker damage and unfavorable unit count trades.
    # Worker production is a count, scored with absolute error.
    if role == "economy":
        return value
    return value < 0 if role == "field" else value > 0


def prior_key(match, t, ctx):
    return match, ctx["role"], ctx["site"], t // (4 * WINDOW)


def estimate(role, values, prior):
    # Stabilize small samples with eight observations worth of the broader
    # matchup rate. Worker output stays conditional on the build and bases.
    if len(values) < 3 or prior is None:
        return
    if role == "economy":
        return mean(values)
    return (sum(label(role, v) for v in values) + 8 * prior) / (len(values) + 8)


class Comparisons:
    def __init__(self):
        self.rows = defaultdict(list)
        self.states = defaultdict(list)
        self.timeline = defaultdict(list)
        self.totals = defaultdict(Counter)
        self.counts = defaultdict(Counter)

    def add(self, sha, game):
        for side, tick, ctx, outcome in observations(game):
            match = game["bases"][str(side)][0] + "v" + game["bases"][str(3 - side)][0]
            k = key(match, tick, ctx)
            if k:
                if k[1] == "economy":
                    self.timeline[match, tick].append(
                        (
                            sha,
                            ctx["stock"],
                            {s[0] for s in outcome["starts"]},
                            game["build"],
                        )
                    )
                bucket = prior_key(match, tick, ctx)
                self.totals[bucket][sha] += label(k[1], measure(k[1], outcome))
                self.counts[bucket][sha] += 1
                row = (sha, side, tick, game.get("year"), game["build"], ctx, outcome)
                self.rows[k].append(row)
                if k[1] == "economy" and tick >= 6 * WINDOW:
                    self.states[state_key(match, tick, ctx)].append(row)

    def construction(self, sha, match, tick, stock, nearest, build):
        """Blend local play with the same-clock frequency by current structure count."""
        group = [r for r in self.timeline[match, tick] if r[0] != sha]
        if len(nearest) < 3 or len({r[0] for r in group}) < 3:
            return None
        same_build = [r for r in group if r[3] == build]
        if len({r[0] for r in same_build}) >= 3:
            group = same_build
        nearby = Counter(
            name
            for _, row in nearest[:24]
            for name in {s[0] for s in row[-1]["starts"]}
        )
        baseline = Counter(name for _, _, starts, _ in group for name in starts)
        # Farther examples are more useful for the sequence of buildings
        # than for predicting the exact half-minute an order is placed.
        sparse = any(rank[0] == Support.SITUATIONAL for rank, _ in nearest)
        probabilities = {}
        for name in sorted(baseline.keys() | nearby.keys()):
            # Use all races' own production history. Distinguish, for example,
            # the first tech structure from another copy of an existing one.
            started = min(2, stock.get(name, 0))
            pending = bool(stock.get("pending " + name))
            same = [
                name in starts
                for _, other, starts, _ in group
                if min(2, other.get(name, 0)) == started
                and bool(other.get("pending " + name)) == pending
            ]
            frequency = (sum(same) + 4 * baseline[name] / len(group)) / (len(same) + 4)
            conditional = (nearby[name] + 16 * frequency) / (min(24, len(nearest)) + 16)
            probabilities[name] = (
                (conditional + baseline[name] / len(group)) / 2
                if sparse
                else conditional
            )
        return probabilities

    def find(self, sha, match, tick, ctx, build=None):
        k = key(match, tick, ctx)
        if k is None:
            return
        economy = ctx["role"] == "economy"
        choices = {}

        def consider(rows, tier=Support.CLOSE):
            for row in rows:
                ref, side, u, year, patch, other, _ = row
                if ref == sha:
                    continue
                if tier == Support.SITUATIONAL:
                    cost = situational_distance(tick, ctx, u, other)
                elif economy and tier:
                    cost = state_distance(tick, ctx, u, other)
                else:
                    cost = distance(tick, ctx, u, other, wider=bool(tier))
                if cost is None:
                    continue
                # Keep timing on the same build where possible. Contact identity
                # matters more than the patch for an individual fight.
                cross = build is not None and patch != build
                rank = (
                    tier,
                    economy and cross,
                    cost,
                    cross,
                    -(year or 0),
                    ref,
                    side,
                    u,
                )
                if ref not in choices or rank < choices[ref][0]:
                    choices[ref] = (rank, row)

        consider(self.rows.get(k, ()))
        close = len(choices)
        if close < 3:
            if economy and tick >= 6 * WINDOW:
                for offset in range(-2, 3):
                    state = state_key(match, tick + offset * WINDOW, ctx)
                    consider(self.states.get(state, ()), tier=Support.WIDER)
            elif not economy:
                consider(self.rows.get(k, ()), tier=Support.WIDER)
        if len(choices) < 3:
            if economy and tick >= 12 * WINDOW:
                for offset in range(-4, 5):
                    for pending in (-1, 0, 1):
                        state = (
                            match,
                            tick + offset * WINDOW,
                            ctx["ready"],
                            ctx["bases"] + pending,
                        )
                        consider(self.states.get(state, ()), tier=Support.SITUATIONAL)
            elif not economy:
                consider(self.rows.get(k, ()), tier=Support.SITUATIONAL)
        if not choices:
            return
        nearest = sorted(choices.values())
        if economy and build is not None:
            same_build = [pair for pair in nearest if pair[1][4] == build]
            if len(same_build) >= 3:
                nearest = same_build
                close = sum(not rank[0] for rank, _ in nearest)
        refs = []
        for rank, (ref, side, u, year, patch, other, y) in nearest[:8]:
            refs.append(
                {
                    "sha": ref,
                    "side": side,
                    "tick": u,
                    "year": year,
                    "build": patch,
                    "value": measure(ctx["role"], y),
                    "worker_killers": worker_killers(ctx["role"], y),
                    "worker_intervals": worker_intervals(ctx["role"], y),
                    "changes": differences(ctx, other),
                    "worker_delta": other["workers"] - ctx["workers"]
                    if economy
                    else None,
                    "stock_difference": stock_distance(ctx["stock"], other["stock"])
                    if economy
                    else None,
                    "parallel": other["parallel"],
                    "site": other["site"],
                    "opening": other.get("opening"),
                    "starts": sorted({b[0] for b in y.get("starts", [])}),
                    "sample": other.get("sample"),
                    "distance": round(rank[2], 3),
                    "wider": bool(rank[0]),
                    "situational": rank[0] == Support.SITUATIONAL,
                    "cross_build": build is not None and patch != build,
                }
            )
        bucket = prior_key(match, tick, ctx)
        counts, totals = self.counts[bucket], self.totals[bucket]
        n = counts.total() - counts[sha]
        prior = (totals.total() - totals[sha]) / n if n else None
        values = [measure(ctx["role"], row[-1]) for _, row in nearest[:24]]
        return {
            "construction": self.construction(
                sha, match, tick, ctx["stock"], nearest, build
            )
            if ctx["role"] == "economy"
            else {},
            "prior": prior,
            "estimate": estimate(ctx["role"], values, prior),
            "basis": "opening" if ctx["role"] == "economy" else k[3],
            "interaction": event(ctx, tick),
            "starts": Counter(
                name
                for _, row in nearest[:8]
                for name in sorted({start[0] for start in row[-1].get("starts", [])})
            ).most_common(4),
            "median": median(r["value"] for r in refs) if len(refs) >= 3 else None,
            "available": len(nearest),
            "close": close,
            "situational": sum(rank[0] == Support.SITUATIONAL for rank, _ in nearest),
            "cross_build": build is not None
            and any(row[4] != build for _, row in nearest[:24]),
            "values": values,
            "peers": refs,
        }
