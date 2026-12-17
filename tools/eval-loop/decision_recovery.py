"""Compare the next ten seconds after a worker dies. Never alter contact scores."""

import json
import sqlite3
from bisect import bisect_right
from collections import defaultdict
from contextlib import closing
from itertools import groupby
from pathlib import Path
from statistics import median

from clips import WORKERS
from play_review import FPS, encode, peer_limit, peer_priority, save
from replay_archive import load
from situations import RADIUS, SCOUTS, WINDOW, hall_sites

HORIZON = round(10 * FPS)
VERSION = 1


def local_losses(game):
    """Assign a death to one site. Keep counting during a base collapse."""
    sites = list(hall_sites(game))
    losses = defaultdict(list)
    for t, side, name, x, y, killer, _ in game["kills"]:
        if name not in WORKERS:
            continue
        nearby = []
        for first, stop, base in sites:
            start, owner, _, bx, by, _, end, *_ = base
            if owner != side or not first <= t < stop or (end is not None and end <= t - WINDOW):
                continue
            distance = (x - bx) ** 2 + (y - by) ** 2
            if distance <= RADIUS**2:
                nearby.append((end is not None and end < t, distance, bx, by, start))
        if nearby:
            fallen, _, bx, by, start = min(nearby)
            losses[side, bx, by].append((t, killer, fallen, start))
    return losses


def reactions(game, rows):
    """Start once per defense, with disjoint ten-second follow-ups per site."""
    losses = local_losses(game)
    by_side = defaultdict(list)
    for r in rows:
        if r["threat"] not in SCOUTS and r["threat"] != "Unknown":
            by_side[r["side"]].append(r)
    for side, contacts in by_side.items():
        contacts.sort(key=lambda r: (r["tick"], r["seq"]))
        times = [r["tick"] for r in contacts]
        until = defaultdict(int)
        for r in contacts:
            if r["role"] != "defend":
                continue
            t, x, y = r["tick"], r["x"], r["y"]
            events = losses[side, x, y]
            hit = min((u for u, *_ in events if t <= u < t + WINDOW), default=None)
            if hit is None or hit < until[x, y] or hit + HORIZON > game["end"]:
                continue
            first = [(n, fallen, start) for u, n, fallen, start in events if u == hit]
            if len(set(first)) != 1 or not first[0][0]:
                continue
            killer, fallen, start = first[0]
            until[x, y] = hit + HORIZON
            left, right = bisect_right(times, hit - WINDOW), bisect_right(times, hit)
            other = [v for v in contacts[left:right] if v["seq"] != r["seq"]]
            distant = [
                v
                for v in other
                if (v["x"] - x) ** 2 + (v["y"] - y) ** 2 > (2 * RADIUS) ** 2
            ]
            follow = [n for u, n, _, _ in events if hit < u < hit + HORIZON]
            yield {
                "side": side,
                "seq": r["seq"],
                "x": x,
                "y": y,
                "hit": hit,
                "site": "fallen" if fallen else "expansion" if start else "main",
                "killer": killer,
                "initial": len(first),
                "prior": sum(hit - WINDOW < u < hit for u, *_ in events),
                "other": sorted({v["role"] for v in other}),
                "distant": sorted({v["role"] for v in distant}),
                "lost": len(follow),
                "credited": follow.count(killer),
            }


def signature(r):
    return (r["matchup"], r["site"], r["killer"], r["initial"], min(3, r["prior"]))


class Recovery:
    def __init__(self, training):
        self.pool = defaultdict(list)
        for r in training:
            if r["source"] == "pro" and r["split"] == "train":
                self.pool[signature(r)].append(r)

    def compare(self, r):
        # Group by simultaneous activities before ranking. A distant front
        # is stricter than two nearby contacts in the same fight.
        groups = defaultdict(list)
        for p in self.pool.get(signature(r), ()):
            if p["sha"] == r["sha"]:
                continue
            early = min(r["hit"], p["hit"]) / FPS
            radius = (45 if early < 240 else 120 if early < 420 else 240) * FPS
            dt = abs(p["hit"] - r["hit"])
            if dt > radius:
                continue
            cross, penalty = peer_priority(r["baseBuild"], p)
            rank = (
                cross,
                dt / radius + penalty,
                p["sha"],
                p["side"],
                p["seq"],
                p,
                None,
            )
            groups["local"].append(rank)
            if r["other"] == p["other"]:
                groups["activity"].append(rank)
                if r["distant"] and r["distant"] == p["distant"]:
                    groups["distant"].append(rank)
        for kind in ("distant", "activity", "local"):
            unique = {}
            for item in sorted(groups[kind], key=lambda v: v[:5]):
                unique.setdefault(item[2], item)
            if len(unique) < 3:
                continue
            peers = [v[-2] for v in peer_limit(list(unique.values()), r["baseBuild"])]
            typical = median(v["lost"] for v in peers)
            return {
                "level": kind,
                "median": typical,
                "gap": r["lost"] - typical,
                "refs": [
                    [
                        v[k]
                        for k in (
                            "sha",
                            "side",
                            "seq",
                            "hit",
                            "x",
                            "y",
                            "lost",
                            "year",
                            "baseBuild",
                        )
                    ]
                    for v in peers
                ],
            }
        return {"level": "unmatched", "refs": []}


def collect(db, out, cache):
    cache.execute(
        "create table if not exists reactions(sha text primary key, stamp text, body text)"
    )
    cached = dict(cache.execute("select sha,stamp from reactions"))
    games = db.execute("""select sha,stamp,source,split,year,baseBuild from games join game_builds using(sha)
        where error='' and split in ('train','validation') and source in ('pro','loop','archive')
        order by source='pro' desc,source='loop' desc,sha""")
    for i, (sha, stamp, source, split, year, build) in enumerate(games):
        token = f"{VERSION}:{stamp}"
        if cached.get(sha) != token:
            rows = db.execute(
                """select side,seq,tick,x,y,threat,role from cases where sha=?
                                and role in ('defend','raid','field')""",
                (sha,),
            ).fetchall()
            body = list(reactions(load(out, sha), rows))
            cache.execute(
                "insert or replace into reactions values(?,?,?)",
                (sha, token, encode(body)),
            )
            if i % 100 == 0:
                cache.commit()
        else:
            body = json.loads(
                cache.execute(
                    "select body from reactions where sha=?", (sha,)
                ).fetchone()[0]
            )
        sides = {
            s: (match, name, result, bot)
            for s, match, name, result, bot in db.execute(
                "select side,matchup,name,result,bot from sides where sha=?", (sha,)
            )
        }
        for r in body:
            match, name, result, bot = sides[r["side"]]
            yield dict(
                **r,
                sha=sha,
                matchup=match,
                name=name,
                result=result,
                bot=bot,
                outside=not sides[3 - r["side"]][3],
                source=source,
                split=split,
                year=year,
                baseBuild=build,
            )
    cache.commit()


def evaluate(db, out, folder):
    """Cache per-game comparisons, invalidating all scores if the pro pool changes."""
    import hashlib

    with closing(sqlite3.connect(folder / "recovery.sqlite", timeout=30)) as cache:
        cache.execute(
            "create table if not exists scores(sha text primary key, stamp text, body text)"
        )
        stamps = dict(
            db.execute(
                "select sha,stamp from games where error='' and split in ('train','validation')"
            )
        )
        pool = list(
            map(
                tuple,
                db.execute(
                    "select sha,stamp from games where source='pro' and error='' and split='train' order by sha"
                ),
            )
        )
        revision = hashlib.sha256(encode([VERSION, pool]).encode()).hexdigest()
        old = dict(cache.execute("select sha,stamp from scores"))
        current = set()
        training = []
        model = None
        totals = defaultdict(int)
        loops = []
        for sha, items in groupby(collect(db, out, cache), key=lambda v: v["sha"]):
            batch = list(items)
            if batch[0]["source"] == "pro":
                training.extend(batch)
                continue
            if model is None:
                model = Recovery(training)
            current.add(sha)
            token = revision + stamps[sha]
            if old.get(sha) != token:
                scored = [dict(**r, **model.compare(r)) for r in batch]
                cache.execute(
                    "insert or replace into scores values(?,?,?)",
                    (sha, token, encode(scored)),
                )
            else:
                scored = json.loads(
                    cache.execute(
                        "select body from scores where sha=?", (sha,)
                    ).fetchone()[0]
                )
            for r in scored:
                totals[r["source"]] += 1
                if r["source"] == "loop" and r["bot"] and r["outside"]:
                    loops.append(r)
        cache.executemany(
            "delete from scores where sha=?", [(k,) for k in old.keys() - current]
        )
        cache.commit()
    return loops, dict(totals)


def training_cases(rows):
    """Only repeated, attributable shortfalls with matched simultaneous activity."""
    votes = defaultdict(dict)
    for r in rows:
        if (
            r["split"] != "train"
            or r["source"] != "loop"
            or not r["bot"]
            or not r["outside"]
            or not r["other"]
            or r["level"] not in ("activity", "distant")
            or r["site"] == "fallen"
            or r["gap"] <= 0
            or r["credited"] * 2 <= r["lost"]
            or r["credited"] <= r["median"]
        ):
            continue
        phase = "opening" if r["hit"] < 240 * FPS else "later"
        key = (r["matchup"], r["killer"], phase, tuple(r["other"]))
        votes[key].setdefault(r["sha"], r)
    for key, games in sorted(votes.items(), key=lambda item: -len(item[1])):
        if len(games) >= 3:
            yield key, list(games.values())


def original_defenses(db):
    """Join on decision ID, never infer an initial grade from a later death."""
    contacts = {}
    for (
        sha,
        side,
        seq,
        ctx,
    ) in db.execute("""select sha,side,seq,context from cases join games using(sha)
        where source='pro' and split='train' and role='defend' and complete"""):
        contacts[sha, side, seq] = tuple(map(bool, json.loads(ctx)["parallel"]))
    for (
        sha,
        side,
        seq,
        threat,
        ctx,
        outcome,
        refs,
    ) in db.execute("""select sha,side,seq,threat,context,outcome,refs
        from games join sides using(sha) join cases using(sha,side) left join pairs using(sha,side,seq)
        where source='loop' and bot and complete and role='defend' and split!='exclude'
        and not exists(select 1 from sides b where b.sha=games.sha and b.side!=sides.side and b.bot)"""):
        if threat in SCOUTS or threat == "Unknown":
            continue
        other = tuple(map(bool, json.loads(ctx)["parallel"]))
        if not any(other):
            continue
        same = {
            k
            for k, s, t, i in json.loads(refs or "[]")
            if contacts.get((k, s, i)) == other
        }
        yield (
            (sha, side, seq),
            {"scored": len(same) >= 3, "workers": json.loads(outcome)["worker"][0]},
        )


def publish(db, out, folder):
    rows, totals = evaluate(db, out, folder)
    before = dict(original_defenses(db))
    for r in rows:
        r["before"] = before.get((r["sha"], r["side"], r["seq"]))
    totals["severe"] = sum(
        not v["scored"] and v["workers"] >= 5 for v in before.values()
    )
    totals["missing"] = sum(not v["scored"] for v in before.values())
    groups = [
        [match, killer, phase, other, len(games), sum(v["result"] == 1 for v in games)]
        for (match, killer, phase, other), games in training_cases(rows)
    ]
    save(
        folder / "recovery.js",
        "const RECOVERY=" + encode({"rows": rows, "totals": totals, "groups": groups}),
    )
    save(
        folder / "recovery.html",
        Path(__file__).with_name("decision_recovery.html").read_text(),
    )
    return rows
