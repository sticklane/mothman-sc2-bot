"""Match on evidence available by the decision tick. Keep references for audit."""

import hashlib
import json
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
from functools import lru_cache
from statistics import median

from decision_mining import POSITION_INTERVAL
from play_review import FPS, encode, peer_limit, peer_priority, save
from situations import SCOUTS, WINDOW

VERSION = 8


def attackers(c):
    return c["sample"][int(c["role"] == "defend")]


def sampled_attack(c):
    return c["role"] in ("defend", "raid") and c["threat"] not in SCOUTS


def activity(c):
    return tuple(bool(n) for n in c["parallel"])


def contact_history(rows):
    """Rows must be ordered by replay and tick. Track each base separately."""
    current = None
    last = {}
    for row in rows:
        if row["sha"] != current:
            current = row["sha"]
            last.clear()
        if row["role"] in ("raid", "defend") and row["threat"] not in SCOUTS | {
            "Unknown"
        }:
            key = row["side"], row["role"], row["x"], row["y"]
            tick = row["tick"]
            previous = last.get(key)
            last[key] = tick
            # A second window can open just after the first timed out.
            # This is evidence of recent contact, not proof of the same units.
            if (
                previous is not None
                and 0 < tick - previous <= WINDOW + POSITION_INTERVAL
            ):
                c = json.loads(row["context"])
                c["recentContact"] = tick - previous
                row = dict(row, context=encode(c))
        yield row


def local_forces(a, b):
    """Compare sampled escorts and opposition without assuming unseen units."""
    role = a["role"]
    i = int(role == "defend")
    left, right = a["sample"][i], b["sample"][i]
    lead = a["threat"]
    if lead not in left or lead not in right:
        return None
    # Do not use a solo-type runby as the benchmark for a mixed push.
    x, y = set(left) - {lead}, set(right) - {lead}
    if (x or y) and not x & y:
        return None
    cost = 0
    for l, r in zip(a["sample"], b["sample"], strict=True):
        small, large = sorted((sum(l.values()), sum(r.values())))
        if not large:
            continue
        shared = sum(min(n, r.get(k, 0)) for k, n in l.items())
        # Use the same twofold sampling tolerance for each local force.
        if not shared or large > 2 * small:
            return None
        cost += 1 - shared / large
    return cost


def signature(match, t, c):
    if c["role"] == "economy":
        return (
            match,
            t,
            c["bases"],
            c["ready"],
            c["threat"],
            bool(c["lost"]),
            bool(c["parallel"][0]),
        )
    key = (match, c["role"], c["site"], c["threat"], bool(c["hit"]))
    if sampled_attack(c):
        return (*key, bool(c.get("recentContact")), tuple(sorted(set(c["static"]))))
    return key


def distance(a, b):
    if a["role"] == "economy":
        d = abs(a["workers"] - b["workers"])
        return d / 4 if d <= 3 else None
    if abs(len(a["static"]) - len(b["static"])) > 1:
        return None
    force_cost = 0
    if sampled_attack(a):
        if bool(a.get("recentContact")) != bool(b.get("recentContact")) or set(
            a["static"]
        ) != set(b["static"]):
            return None
        force_cost = local_forces(a, b)
        if force_cost is None:
            return None
    score = (
        sum(
            abs(min(x, 2) - min(y, 2))
            for x, y in zip(a["parallel"], b["parallel"], strict=True)
        )
        / 4
    )
    score += abs(min(3, len(a["front"])) - min(3, len(b["front"]))) / 6
    for group in ("ours", "theirs", "static"):
        x, y = set(a[group]), set(b[group])
        if group != "static" and x and y and not x & y:
            return None
        if group == "ours" and a["role"] == "field" and not x & y:
            return None
        score += len(x ^ y) / max(1, len(x | y))
    return score + force_cost + abs(min(6, a["tags"]) - min(6, b["tags"])) / 6


class References:
    def __init__(self, rows):
        index = defaultdict(list)
        for r in rows:
            c = json.loads(r["context"])
            if c["role"] == "loss":
                continue
            c.update(baseBuild=r["baseBuild"], year=r["year"])
            index[signature(r["matchup"], r["tick"], c)].append(
                (r["tick"], r["sha"], r["side"], r["seq"], c, json.loads(r["outcome"]))
            )
        self.index = {k: sorted(v, key=lambda x: x[:4]) for k, v in index.items()}
        self.rank = lru_cache(maxsize=30000)(self._rank)

    def _rank(self, match, t, context, build):
        c = json.loads(context)
        if c["role"] == "loss" or c["threat"] == "Unknown":
            return []
        if sampled_attack(c) and c["threat"] not in attackers(c):
            return []
        parallel = activity(c) if sampled_attack(c) else None
        choices = self.index.get(signature(match, t, c), ())
        radius = int((45 if t < 240 * FPS else 120 if t < 420 * FPS else 240) * FPS)
        ranked = []
        for tick, key, side, seq, other, result in choices[
            bisect_left(choices, (t - radius,)) : bisect_right(
                choices, (t + radius + 1,)
            )
        ]:
            if (
                tick < 240 * FPS
                and abs(tick - t) > 45 * FPS
                or tick < 420 * FPS
                and abs(tick - t) > 120 * FPS
            ):
                continue
            cross, penalty = peer_priority(build, other)
            if cross and c["role"] == "economy":
                continue
            d = distance(c, other)
            if d is not None:
                # Choose the closest matching mix before truncating to eight.
                # Build compatibility remains the first criterion.
                mismatch = parallel is not None and activity(other) != parallel
                rank = (cross, mismatch, d + abs(tick - t) / radius + penalty)
                ranked.append((rank, key, side, tick, seq, other, result))
        unique = {}
        for pair in sorted(ranked, key=lambda p: p[:5]):
            unique.setdefault(pair[1], pair)
            if len(unique) == 9:
                break
        return list(unique.values())

    def choose(self, r):
        return peer_limit(
            [
                p
                for p in self.rank(
                    r["matchup"], r["tick"], r["context"], r["baseBuild"]
                )
                if p[1] != r["sha"]
            ],
            r["baseBuild"],
        )


def grade(role, threat, actual, peers, build):
    if role == "loss":
        return {}
    cross = any(p[-2]["baseBuild"] != build for p in peers)
    metadata = {"crossBuild": True} if cross else {}
    if cross and role in ("field", "economy"):
        return metadata
    if len(peers) < 3 or (role != "economy" and threat in SCOUTS):
        return metadata
    if role == "economy":
        measure = lambda y: y["workers"]
    elif role == "field":
        measure = lambda y: y["unit"][1] - y["unit"][0]
    else:
        measure = lambda y: y["worker"][int(role == "raid")]
    typical = median(measure(p[-1]) for p in peers)
    gap = (measure(actual) - typical) * (1 if role == "defend" else -1)
    result = {**metadata, "median": typical, "gap": gap}
    if cross:
        return result
    if role == "economy":
        result["expanding"] = sum(bool(p[-1]["expansions"]) for p in peers)
        starts = Counter(
            n for p in peers for n in sorted({b[0] for b in p[-1]["starts"]})
        )
        result["starts"] = starts.most_common(4)
    else:
        result["buildings"] = [
            median(p[-1]["building"][i] for p in peers) for i in (0, 1)
        ]
        if role != "field":
            result["static"] = median(len(p[-2]["static"]) for p in peers)
            result["ready"] = median(sum(b[3] for b in p[-2]["front"]) for p in peers)
    return result


def compare(db, folder):
    db.executescript("""
    create table if not exists matched(sha text primary key, version text);
    create table if not exists pairs(sha text, side integer, seq integer, n integer, gap real, refs text, primary key(sha,side,seq));
    create index if not exists deficits on pairs(gap) where gap>0;
    """)
    pool = "from games where source='pro' and split='train' and error=''"
    revision = hashlib.sha256(
        encode(
            [
                VERSION,
                [
                    tuple(r)
                    for r in db.execute("select sha,stamp " + pool + " order by sha")
                ],
            ]
        ).encode()
    ).hexdigest()
    refs = References(
        contact_history(
            db.execute(f"""select c.*,s.matchup,b.baseBuild,b.year from cases c join sides s using(sha,side)
        join game_builds b using(sha)
        where c.sha in (select sha {pool}) and c.complete=1 order by c.sha,c.tick,c.seq""")
        )
    )
    todo = list(
        db.execute(
            """select sha,stamp,split,duration from games left join matched using(sha)
        where error='' and (version is null or version!=?||stamp)
        order by source='pro' desc,modified desc""",
            (revision,),
        )
    )
    for i, (sha, stamp, split, end) in enumerate(todo):
        db.execute("delete from pairs where sha=?", (sha,))
        views = [[], []]
        rows = db.execute(
            """select c.*,s.matchup,b.baseBuild from cases c join sides s using(sha,side)
        join game_builds b using(sha)
        where c.sha=? order by tick,seq""",
            (sha,),
        )
        for r in contact_history(rows):
            y = json.loads(r["outcome"])
            peers = refs.choose(r) if r["complete"] and split != "exclude" else []
            score = grade(r["role"], r["threat"], y, peers, r["baseBuild"])
            keys = [p[1:5] for p in peers]
            score["n"] = len(keys)
            if keys:
                score["recent"] = sum(p[-2]["year"] >= 2025 for p in peers)
                db.execute(
                    "insert into pairs values(?,?,?,?,?,?)",
                    (
                        sha,
                        r["side"],
                        r["seq"],
                        len(keys),
                        score.get("gap"),
                        encode(keys),
                    ),
                )
            views[r["side"] - 1].append(
                [
                    r["tick"],
                    r["x"],
                    r["y"],
                    r["seq"],
                    json.loads(r["context"]),
                    y,
                    score,
                    keys[:3],
                ]
            )
        save(
            folder / (sha + ".js"), "showGame(" + encode([sha, end, split, views]) + ")"
        )
        db.execute(
            "insert or replace into matched values(?,?)", (sha, revision + stamp)
        )
        if i % 100 == 0:
            db.commit()
        if i % 2000 == 0:
            print("Matched", i, "of", len(todo), flush=True)
    db.commit()
    return len(todo)
