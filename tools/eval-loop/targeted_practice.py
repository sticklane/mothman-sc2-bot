"""Test scarce defense examples against equal local and ladder practice."""

import fcntl
import json
import random
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from statistics import mean

import decision_risk as risk
import practice_learning
from loop import digest
from situation_exposure import ladder_replays

SCOUT = risk.FEATURES.index("scout")
MAIN = risk.FEATURES.index("main")


def signature(row):
    group, _, x, _ = row
    return risk.exposure_key(group, x)


def busy(row):
    x = row[2]
    return any(x[-3:]) and not x[SCOUT]


def family(row):
    return row[0], signature(row)[1], row[2][MAIN]


def coverage(held, known, pool):
    """Audit potential matches after training. Never use these to select examples."""
    available = {signature(r) for r in pool}
    families = {family(r) for r in pool}
    counts = defaultdict(Counter)
    for domain, row in held:
        if not busy(row):
            continue
        sig = signature(row)
        if sig in known:
            level = "local"
        elif sig in available:
            level = "new_exact"
        elif family(row) in families:
            level = "family_only"
        else:
            level = "absent"
        counts[domain][level] += 1
    return dict(counts)


def select(pool, known, seed):
    """Draw distinct new signatures in recurrent situations, spreading games."""
    rng = random.Random(seed)
    support = defaultdict(set)
    examples = defaultdict(list)
    for row in pool:
        sig, group = signature(row), family(row)
        support[group].add(row[1][0])
        if sig not in known:
            examples[group, sig].append(row)

    # One example per signature. Visit each replay once before taking
    # seconds from long games. No label or validation data enters the draw.
    games = defaultdict(list)
    for (group, _), rows in examples.items():
        if len(support[group]) >= 3:
            pick = rng.choice(rows)
            games[pick[1][0]].append(pick)
    for rows in games.values():
        rng.shuffle(rows)
    draws = []
    active = list(games)
    while active:
        rng.shuffle(active)
        draws.extend(games[k].pop() for k in active)
        active = [k for k in active if games[k]]
    return draws


def experiment(local, ladder, budget, seeds):
    import torch

    torch.set_num_threads(1)
    base = [r[1:] for r in local if r[0] in ("earlier", "recent")]
    pool = [r[1:] for r in ladder if r[0] == "train" and busy(r[1:])]
    held = [
        (domain, r[1:])
        for domain, rows in (("local", local), ("ladder", ladder))
        for r in rows
        if r[0] == "validation"
    ]
    if {r[1][0] for r in base + pool}.intersection(r[1][0] for _, r in held):
        raise ValueError("validation replay in practice")
    if (
        not seeds
        or len(set(seeds)) != len(seeds)
        or not held
        or len({r[3] for r in base}) < 2
    ):
        raise ValueError("need distinct seeds, validation and both training labels")
    known = {signature(r) for r in base}
    runs = []
    valid = torch.tensor([r[2] for _, r in held], dtype=torch.float32)
    for seed in seeds:
        ranked = select(pool, known, seed)
        n = min(budget, len(ranked))
        if n <= 0:
            raise ValueError("no targeted practice available")
        arms = {
            "repeat": random.Random(seed).choices(base, k=n),
            "uniform": random.Random(seed).sample(pool, n),
            "targeted": ranked[:n],
        }
        scores = {}
        for arm, extra in arms.items():
            data = base + extra
            preds, _ = risk.fit(
                torch.tensor([r[2] for r in data], dtype=torch.float32),
                torch.tensor([r[3] for r in data], dtype=torch.float32),
                valid,
                seed=seed,
            )
            added = {signature(r) for r in extra} - known
            errors = defaultdict(lambda: defaultdict(list))
            matches = Counter()
            for (domain, r), p in zip(held, preds.tolist(), strict=True):
                for name in (domain, domain + ("/busy" if busy(r) else "/other")):
                    errors[name][r[1][0]].append((p - r[3]) ** 2)
                    matches[name] += signature(r) in added
            scores[arm] = {
                "draw": [r[1] for r in extra],
                "new_signatures": len(added),
                "results": {
                    name: {
                        "games": len(values),
                        "windows": sum(map(len, values.values())),
                        "new_matches": matches[name],
                        "brier": mean(mean(game) for game in values.values()),
                    }
                    for name, values in errors.items()
                },
            }
        runs.append({"seed": seed, "arms": scores})
    summary = {}
    for name in runs[0]["arms"]["uniform"]["results"]:
        by_arm = {arm: [r["arms"][arm]["results"][name] for r in runs] for arm in arms}
        first = by_arm["uniform"][0]
        summary[name] = {
            "games": first["games"],
            "windows": first["windows"],
            "brier": {a: mean(v["brier"] for v in vals) for a, vals in by_arm.items()},
            "new_matches": {
                a: mean(v["new_matches"] for v in vals) for a, vals in by_arm.items()
            },
            "better_than_uniform": sum(
                t["brier"] < u["brier"]
                for t, u in zip(by_arm["targeted"], by_arm["uniform"], strict=True)
            ),
        }
    return {
        "inputs_sha256": digest([local, ladder]),
        "budget": n,
        "pool": len(pool),
        "eligible": len(ranked),
        "busy_coverage": coverage(held, known, pool),
        "summary": summary,
        "runs": runs,
    }


def study(arena, batches, out, seeds=tuple(range(1700, 1705))):
    folder = arena.resolve() / "eval-loop/runtime/play/decisions"
    with (folder / "sync.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        if (folder / "pending").exists():
            raise ValueError("unfinished decision review")
        local, manifest = practice_learning.inputs(arena, batches)
        ids = {sha: mid for mid, sha in ladder_replays(folder.parent)}
        with closing(
            sqlite3.connect(
                (folder / "decisions.sqlite").as_uri() + "?mode=ro", uri=True
            )
        ) as db:
            ladder = [
                (split, group, key, x, y)
                for split, src, group, key, x, y in risk.examples(db)
                if src == "archive" and key[0] in ids
            ]
    budget = sum(r[0] == "recent" for r in local)
    report = experiment(local, ladder, budget, seeds)
    report.update(
        manifest=manifest, ladder=ids, batches=batches, build=risk.ARENA_BUILD
    )
    with (out / "targeted.json").open("x") as stream:
        json.dump(report, stream, allow_nan=False)
    print(
        f"Targeted practice {report['budget']} of {report['eligible']} eligible signatures in {report['pool']} busy ladder windows"
    )
    for domain, counts in report["busy_coverage"].items():
        print(domain, "busy validation coverage", dict(counts))
    for name, row in report["summary"].items():
        print(
            name,
            row["games"],
            "games, game mean Brier",
            {a: round(b, 5) for a, b in row["brier"].items()},
            "first matches",
            row["new_matches"],
            "targeted beats uniform",
            row["better_than_uniform"],
            "of",
            len(seeds),
        )
