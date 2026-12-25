"""Fit offline positioning, focus and loss estimates to replay contacts."""

import argparse
import gzip
import json
import sqlite3
from bisect import bisect_right
from collections import Counter, defaultdict
from contextlib import closing
from math import dist
from pathlib import Path

from choice_contacts import center, positions
from play_review import encode, save
from role_orders import GROUND, MELEE, RADIUS, RANGED, WINDOW, geometry

TASKS = ("advance", "nearest", "loss", "move_away", "target_order")
INTERVAL = 240


def contacts(frame):
    """Take disjoint local rosters, starting with the closest ground pair."""
    teams = [
        {k: u for k, u in frame.items() if u[0] == s and u[1] in GROUND} for s in (1, 2)
    ]
    pairs = sorted(
        (gap, i, j)
        for i, a in teams[0].items()
        for j, b in teams[1].items()
        if (gap := dist(a[2:], b[2:])) <= RADIUS
    )
    centers = []
    used = set()
    for _, i, j in pairs:
        if i in used or j in used:
            continue
        mid = center([teams[0][i][2:], teams[1][j][2:]])
        if any(dist(mid, other) < 2 * RADIUS for other in centers):
            continue
        local = [
            {
                k: u
                for k, u in team.items()
                if k not in used and dist(mid, u[2:]) <= RADIUS
            }
            for team in teams
        ]
        for team in local:
            used.update(team)
        centers.append(mid)
        yield local


def local_orders(areas, orders):
    """Do not credit cross-site selections or remote targets to either fight."""
    site = {k: i for i, area in enumerate(areas) for team in area for k in team}
    assigned = defaultdict(list)
    for order in orders:
        _, _, tags, kind, victim, _ = order
        matches = {site[k] for k in tags if k in site}
        if len(matches) != 1:
            continue
        i = matches.pop()
        if kind == "target" and victim not in areas[i][0] and victim not in areas[i][1]:
            continue
        assigned[i].append(order)
    return assigned


def groups(areas):
    for site, teams in enumerate(areas):
        for side in (1, 2):
            team = teams[side - 1]
            for role, types in (("melee", MELEE), ("ranged", RANGED)):
                ours = {k: u for k, u in team.items() if u[1] in types}
                if ours:
                    yield site, side, role, ours, teams[2 - side]


def samples(data, actions, sides, end):
    frames = positions(data)
    kills = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
    # Bot pair caches only have single-selection target events. Absence of
    # those is never interpreted as a move, hold or point attack.
    complete = actions is not None
    if not complete:
        actions = [
            (t, s, [a], kind, b, None)
            for t, kind, s, a, b, *_ in data["events"]
            if kind == "target"
        ]
    actions = sorted(actions, key=lambda a: a[0])
    ticks = [a[0] for a in actions]
    for t, frame in frames.items():
        if t + WINDOW > end:
            continue
        orders = actions[bisect_right(ticks, t) : bisect_right(ticks, t + WINDOW)]
        areas = list(contacts(frame))
        if not areas:
            continue
        by_site = local_orders(areas, orders)
        for site, side, role, ours, foes in groups(areas):
            if side not in sides:
                continue
            home = center([p[2:] for p in ours.values()])
            enemy = [p[2:] for p in foes.values()]
            away = center(enemy)
            gaps = {k: dist(home, p[2:]) for k, p in foes.items()}
            closest = min(gaps.values())
            farthest = max(gaps.values())
            names = Counter(p[1] for p in ours.values())
            x = {
                "role": role,
                "our": len(ours),
                "enemy": len(foes),
                "gap": dist(home, away),
                "spread": farthest - closest,
                "nearest_share": sum(d == closest for d in gaps.values()) / len(gaps),
                "roster": sorted({p[1] for p in foes.values()}),
                "unit": names.most_common(1)[0][0],
            }
            y = {"loss": any(t < kills.get(k, 0) <= t + WINDOW for k in ours)}
            motion = geometry(ours, enemy, {}, frames.get(t + INTERVAL, {})).get(
                "follow"
            )
            if motion and t + INTERVAL <= end:
                y["advance"] = motion["advance"] > 1
            target = None
            for at, s, tags, kind, victim, xy in by_site[site]:
                if (
                    s != side
                    or kind not in ("move", "attack", "target", "hold")
                    or ours.keys().isdisjoint(tags)
                ):
                    continue
                if complete:
                    y.setdefault("target_order", kind == "target" and victim in foes)
                    if kind == "move" and xy is not None:
                        y.setdefault("move_away", dist(xy, away) > x["gap"])
                if (
                    kind == "target"
                    and victim in foes
                    and farthest > closest
                    and target is None
                ):
                    y["nearest"] = gaps[victim] == closest
                    target = {
                        "loop": at,
                        "chosen": foes[victim][1],
                        "nearest": foes[min(gaps, key=gaps.get)][1],
                        "distance": gaps[victim],
                        "minimum": closest,
                    }
            yield dict(
                side=side,
                tick=t,
                site=site,
                sites=len(areas),
                xy=home,
                x=x,
                y=y,
                target=target,
                **sides[side],
            )


def collect(db, pairs, actions, limit):
    with closing(sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True)) as c:
        pro = c.execute("""select sha,side,matchup,name,split,duration from games join sides using(sha)
            where source='pro' and split in ('train','validation') and error='' order by sha,side""").fetchall()
        bots = c.execute(
            """select sha,side,matchup,name,'bot',duration from games join sides using(sha)
            where source in ('archive','loop') and bot=1 and error='' and split in ('train','validation')
            and not exists(select 1 from sides o where o.sha=games.sha and o.side!=sides.side and o.bot=1)
            order by sha,side limit ?""",
            (limit,),
        ).fetchall()
    jobs = defaultdict(dict)
    for sha, side, mu, name, split, end in pro + bots:
        jobs[sha][side] = {"replay": sha, "split": split, "mu": mu, "name": name}
        if len({r["split"] for r in jobs[sha].values()}) != 1:
            raise ValueError("Replay crosses splits")
    ends = {r[0]: r[-1] for r in pro + bots}
    skipped = Counter()
    rows = []
    for sha, sides in jobs.items():
        path = pairs / (sha + ".json")
        orders = actions / (sha + ".gz")
        bot = next(iter(sides.values()))["split"] == "bot"
        if not path.exists() or (not bot and not orders.exists()):
            skipped["bot" if bot else "pro"] += 1
            continue
        data = json.loads(path.read_bytes())
        commands = None
        if not bot:
            with gzip.open(orders) as f:
                commands = json.load(f)
        rows.extend(samples(data, commands, sides, ends[sha]))
    return rows, dict(skipped)


def buckets(x, task):
    """Keys contain only features observed at the reference tick."""
    size = "solo" if x["our"] == 1 else "small" if x["our"] < 5 else "large"
    count = "few" if x["enemy"] < 4 else "many"
    gap = "close" if x["gap"] < 5 else "far"
    features = {
        "advance": (gap, count, x["unit"]),
        "nearest": (count, x["spread"] > 4, size),
        "move_away": (gap, size, count),
        "target_order": (size, count, gap),
        "loss": (size, count, gap),
    }
    path = [x["role"], *features[task]]
    return ["/".join(map(str, path[:i])) for i in range(1, len(path) + 1)]


def fit(rows):
    counts = defaultdict(Counter)
    games = defaultdict(set)
    for r in rows:
        if r["split"] != "train":
            raise ValueError("Training data includes held-out rows")
        for task, y in r["y"].items():
            for key in buckets(r["x"], task):
                cell = task, key
                counts[cell][bool(y)] += 1
                games[cell].add(r["replay"])
    weights = {task: {} for task in TASKS}
    for (task, key), n in counts.items():
        weights[task][key] = [n[True], n.total(), len(games[task, key])]
    return weights


def predict(weights, x, task):
    p = 0.5
    baseline = None
    keys = buckets(x, task)
    for key in keys:
        yes, n, _ = weights[task].get(key, [0, 0, 0])
        prior = 20 if baseline is not None else 2
        p = (yes + prior * p) / (n + prior)
        if baseline is None:
            baseline = p
    return p, baseline, weights[task].get(keys[-1], [0, 0, 0])[-1]


def evaluate(rows):
    train = [r for r in rows if r["split"] == "train"]
    validation = [r for r in rows if r["split"] == "validation"]
    bot = [r for r in rows if r["split"] == "bot"]
    splits = {
        s: {r["replay"] for r in rows if r["split"] == s}
        for s in ("train", "validation", "bot")
    }
    if (
        not train
        or not validation
        or sum(map(len, splits.values())) != len(set.union(*splits.values()))
    ):
        raise ValueError("Missing pro split or replay overlap")
    parallel = defaultdict(set)
    for r in rows:
        parallel[r["split"], r["replay"], r["tick"], r["side"]].add(r["site"])
    weights = fit(train)
    scores = {}
    for task in TASKS:
        cases = [r for r in validation if task in r["y"]]
        if not cases:
            continue
        errors = [0.0, 0.0]
        for r in cases:
            for i, p in enumerate(predict(weights, r["x"], task)[:2]):
                errors[i] += (p - r["y"][task]) ** 2
        scores[task] = {
            "train": sum(task in r["y"] for r in train),
            "validation": len(cases),
            "games": len({r["replay"] for r in cases}),
            "positive": sum(r["y"][task] for r in cases),
            "brier": errors[0] / len(cases),
            "role_baseline": errors[1] / len(cases),
        }
        if task == "nearest":
            scores[task]["uniform_target"] = sum(
                (r["x"]["nearest_share"] - r["y"][task]) ** 2 for r in cases
            ) / len(cases)
    advice = []
    for task in ("advance", "nearest"):
        score = scores.get(task)
        if not score or score["games"] < 20 or score["brier"] >= score["role_baseline"]:
            continue
        if task == "nearest" and score["brier"] >= score["uniform_target"]:
            continue
        peers = {}
        for r in train:
            if task in r["y"]:
                key = (buckets(r["x"], task)[-1], r["mu"], r["x"]["unit"], r["y"][task])
                peers.setdefault(key, {}).setdefault(r["replay"], r)
        seen = set()
        for r in bot:
            if task not in r["y"] or r["replay"] in seen:
                continue
            p, baseline, n = predict(weights, r["x"], task)
            choice = p >= 0.5
            if choice == r["y"][task] or max(p, 1 - p) < 0.65 or n < 12:
                continue
            key = (buckets(r["x"], task)[-1], r["mu"], r["x"]["unit"], choice)
            matches = peers.get(key, {})
            if len(matches) < 4:
                continue
            available = [
                peer
                for peer in matches.values()
                if task != "nearest" or peer["target"]["chosen"] in r["x"]["roster"]
            ]
            if not available:
                continue
            peer = min(
                available, key=lambda other: abs(other["x"]["gap"] - r["x"]["gap"])
            )
            advice.append(
                {
                    "task": task,
                    "try_label": choice,
                    "drill": ("advance" if choice else "hold or fall back")
                    if task == "advance"
                    else (
                        "focus the nearest sampled enemy"
                        if choice
                        else "compare the nearest target with a farther visible target in range"
                    ),
                    "probability": p,
                    "role_baseline": baseline,
                    "support_games": n,
                    "matching_examples": len(matches),
                    "bot": r,
                    "pro": peer,
                    "loss_risk": predict(weights, r["x"], "loss")[0],
                }
            )
            seen.add(r["replay"])
    return (
        weights,
        {
            "games": {k: len(v) for k, v in splits.items()},
            "tasks": scores,
            "parallel_side_ticks": dict(
                Counter(key[0] for key, sites in parallel.items() if len(sites) > 1)
            ),
            "parallel_games": {
                s: len(
                    {
                        key[1]
                        for key, sites in parallel.items()
                        if key[0] == s and len(sites) > 1
                    }
                )
                for s in splits
            },
            "bot_labels": dict(Counter(k for r in bot for k in r["y"])),
            "drills": dict(Counter(r["task"] for r in advice)),
        },
        advice,
    )


def concurrent_examples(rows, weights):
    """Keep one multi-contact frame per held-out game, independent of losses."""
    frames = defaultdict(list)
    for row in rows:
        if row["split"] in ("validation", "bot") and row["sites"] > 1:
            frames[row["replay"], row["tick"], row["side"]].append(row)
    best = {}
    for (replay, tick, side), group in frames.items():
        sites = {r["site"] for r in group}
        if len(sites) < 2:
            continue
        # Prefer wider observed command coverage, then more local fights.
        rank = (
            len({r["site"] for r in group if r["target"]}),
            len(sites),
            -tick,
            -side,
        )
        if replay not in best or rank > best[replay][0]:
            best[replay] = rank, group
    return [
        [dict(r, loss_risk=predict(weights, r["x"], "loss")[0]) for r in group]
        for _, group in best.values()
    ]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for name in ("db", "pairs", "actions", "output"):
        ap.add_argument(name, type=Path)
    ap.add_argument("--bots", type=int, default=400)
    args = ap.parse_args()
    rows, missing = collect(args.db, args.pairs, args.actions, args.bots)
    weights, metrics, advice = evaluate(rows)
    metrics["missing_cache"] = missing
    args.output.mkdir(parents=True, exist_ok=True)
    for name, obj in (
        ("weights", weights),
        ("evaluation", metrics),
        ("advice", advice),
        ("concurrent", concurrent_examples(rows, weights)),
    ):
        save(args.output / (name + ".json"), encode(obj))
    print(json.dumps(metrics, indent=2))


if __name__ == "__main__":
    main()
