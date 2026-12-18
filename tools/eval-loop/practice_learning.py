"""Compare recent local practice with equal amounts of repeated practice."""

import fcntl
import json
import random
import sqlite3
from collections import defaultdict
from statistics import mean

import decision_risk as risk
from loop import digest
from situation_exposure import candidates


def partition(games, batches):
    """Keep the original validation games. Drop training repeats of their fixtures."""
    if batches < 1:
        raise ValueError("need at least one recent training batch")
    held = {fixture for _, fixture, split in games.values() if split == "validation"}
    train = {
        sha: batch
        for sha, (batch, fixture, split) in games.items()
        if split == "train" and fixture not in held
    }
    ordered = sorted(set(train.values()))
    if len(ordered) <= batches:
        raise ValueError("need training batches before the comparison period")
    recent = set(ordered[-batches:])
    return {
        sha: "validation"
        if split == "validation"
        else "recent"
        if batch in recent
        else "earlier"
        for sha, (batch, _, split) in games.items()
        if sha in train or split == "validation"
    }


def score(rows):
    """Positive gain means less probability error with recent practice."""
    by_game = defaultdict(list)
    for r in rows:
        by_game[r["key"][0]].append(r)

    def error(name, r):
        return (r[name] - r["label"]) ** 2

    gain = [
        mean(error("repeat", r) - error("recent", r) for r in game)
        for game in by_game.values()
    ]
    return {
        "windows": len(rows),
        "games": len(by_game),
        "brier": {
            k: mean(error(k, r) for r in rows) for k in ("earlier", "repeat", "recent")
        },
        "game_mean_gain": mean(gain),
        "better_games": sum(g > 0 for g in gain),
        "worse_games": sum(g < 0 for g in gain),
    }


def evaluate(rows, seed, entries):
    import torch

    torch.set_num_threads(1)
    groups = defaultdict(list)
    seen = defaultdict(set)
    for cohort, group, key, x, y in rows:
        groups[cohort].append((group, key, x, y))
        if cohort != "validation":
            seen[risk.exposure_key(group, x)].add(cohort)
    old, new, held = (groups[k] for k in ("earlier", "recent", "validation"))
    if not new or not held or len({r[3] for r in old}) < 2:
        raise ValueError(
            "need both labels before practice and nonempty recent and validation windows"
        )

    def tensor(values):
        return torch.tensor(values, dtype=torch.float32)

    valid = tensor([r[2] for r in held])
    # The last two fits see identical row counts, initialization and permutations.
    # Only the examples occupying the added slots change.
    repeats = random.Random(seed).choices(old, k=len(new))
    weights, predictions = {}, {}
    for name, data in (
        ("earlier", old),
        ("repeat", old + repeats),
        ("recent", old + new),
    ):
        p, weights[name] = risk.fit(
            tensor([r[2] for r in data]), tensor([r[3] for r in data]), valid, seed=seed
        )
        predictions[name] = p.tolist()
    by_slice = defaultdict(list)
    for i, (group, key, x, y) in enumerate(held):
        exposure = seen[risk.exposure_key(group, x)]
        row = dict(
            key=key,
            entry=entries[key[0]],
            matchup=group[0],
            threat=group[1],
            label=y,
            exposures=sorted(exposure),
            **{k: v[i] for k, v in predictions.items()},
        )
        for name in (
            "all",
            group[0],
            row["entry"],
            f"{row['entry']}/{group[0]}",
            "parallel" if any(x[-3:]) else "isolated",
            "+".join(sorted(exposure)) or "unseen",
        ):
            by_slice[name].append(row)
    return {
        "seed": seed,
        "scores": {k: score(v) for k, v in by_slice.items()},
        "validation": by_slice["all"],
        "weights": weights,
    }


def compare(rows, seeds, entries):
    if not seeds or len(set(seeds)) != len(seeds):
        raise ValueError("need distinct seeds")
    runs = [evaluate(rows, seed, entries) for seed in seeds]
    summary = {}
    for name in runs[0]["scores"]:
        same = [r["scores"][name] for r in runs]
        gains = [s["game_mean_gain"] for s in same]
        summary[name] = {
            "games": same[0]["games"],
            "windows": same[0]["windows"],
            "brier": {
                key: mean(s["brier"][key] for s in same) for key in same[0]["brier"]
            },
            "game_mean_gain": mean(gains),
            "positive_seeds": sum(g > 0 for g in gains),
        }
    groups = defaultdict(list)
    for cohort, _, key, *_ in rows:
        groups[cohort].append(key[0])
    return {
        "features": risk.FEATURES,
        "baseBuild": risk.ARENA_BUILD,
        "horizon": risk.WINDOW,
        "inputs_sha256": digest(rows),
        "windows": {k: len(v) for k, v in groups.items()},
        "games": {k: len(set(v)) for k, v in groups.items()},
        "scores": summary,
        "runs": runs,
    }


def inputs(arena, batches):
    runtime = arena.resolve() / "eval-loop/runtime"
    path = runtime / "play/decisions/decisions.sqlite"
    runs = {sha: (batch, key) for batch, sha, key, *_ in candidates(runtime)}
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
    try:
        db.execute("begin")
        games = {
            sha: (*runs[sha], split)
            for sha, split in db.execute(
                "select sha,split from games where source='loop' and error=''"
            )
            if sha in runs
        }
        cohort = partition(games, batches)
        rows = [
            (cohort[key[0]], group, key, x, y)
            for _, domain, group, key, x, y in risk.examples(db)
            if domain == "loop" and key[0] in cohort
        ]
    finally:
        db.close()
    return rows, {sha: [cohort[sha], *games[sha][:2]] for sha in cohort}


def study(arena, batches, out, seeds=tuple(range(1700, 1705))):
    folder = arena.resolve() / "eval-loop/runtime/play/decisions"
    with (folder / "sync.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        if (folder / "pending").exists():
            raise ValueError("unfinished decision review")
        rows, manifest = inputs(arena, batches)
    entries = {sha: fixture[0] for sha, (_, _, fixture) in manifest.items()}
    result = compare(rows, seeds, entries)
    result.update(batches=batches, manifest=manifest)
    with (out / "learning.json").open("x") as stream:
        json.dump(result, stream, allow_nan=False)
    return result


def show(result):
    print("Games", result["games"], "windows", result["windows"])
    for name in ("all", "parallel", "recent", "earlier+recent"):
        if name in result["scores"]:
            s = result["scores"][name]
            print(
                name,
                s["games"],
                "games",
                {k: round(v, 5) for k, v in s["brier"].items()},
                "game mean gain",
                round(s["game_mean_gain"], 6),
                f"{s['positive_seeds']}/{len(result['runs'])} seeds improved",
            )
