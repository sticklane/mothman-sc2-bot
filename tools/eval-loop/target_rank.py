"""Fit a conditional logit over individual targets, with partial pooling by race."""

import argparse
import gzip
import json
from collections import Counter, defaultdict
from math import log1p
from pathlib import Path

import numpy as np
from scipy.optimize import minimize

RACES = "TPZ"


def features(option):
    _, support, nearest, average, exposed, prior = option
    return [log1p(support), nearest, average, exposed, prior]


def score(policy, race, option):
    p = policy["shared"] if "shared" in policy else policy[race]
    return p["types"].get(str(option[0]), 0.0) + sum(
        a * b for a, b in zip(p["w"], features(option), strict=True)
    )


def fit(rows, penalty, *, by_race=True, practice=()):
    """A shared type bias and geometry, with regularized race-specific offsets."""
    if not rows or any(row[1] != "train" for row in rows):
        raise ValueError("expected training inputs only")
    # Each demonstrated click gets one vote. Divide one additional vote
    # across all switches, repeated games and recipients per practice origin.
    origins = Counter(r[0] for r in practice)
    weights = np.array([1.0] * len(rows) + [1.0 / origins[r[0]] for r in practice])
    rows = [*rows, *practice]
    if any(r[1] != "train" for r in practice):
        raise ValueError("reserved drill origin")
    types = sorted({opt[0] for row in rows for opt in row[-1]})
    width = 5 + len(types)
    slots = {k: i + 5 for i, k in enumerate(types)}
    counts = np.array([len(r[-1]) for r in rows])
    offsets = counts.cumsum() - counts
    labels = offsets + np.array([r[6] for r in rows])
    repeated_weights = np.repeat(weights, counts)
    x = np.zeros((int(counts.sum()), width * (4 if by_race else 1)))
    for i, row in enumerate(rows):
        race = RACES.index(row[2][0]) + 1
        for j, option in enumerate(row[-1]):
            entry = x[offsets[i] + j]
            entry[:5] = features(option)
            entry[slots[option[0]]] = 1
            if by_race:
                entry[race * width : (race + 1) * width] = entry[:width]

    def objective(w):
        logits = x @ w
        high = np.maximum.reduceat(logits, offsets)
        exp = np.exp(logits - np.repeat(high, counts))
        sums = np.add.reduceat(exp, offsets)
        error = exp / np.repeat(sums, counts)
        error[labels] -= 1
        return (
            weights @ (high + np.log(sums) - logits[labels]) + 0.5 * penalty * (w @ w),
            x.T @ (error * repeated_weights) + penalty * w,
        )

    fit_result = minimize(
        objective,
        np.zeros(x.shape[1]),
        method="L-BFGS-B",
        jac=True,
        options={"maxiter": 500},
    )
    if not fit_result.success:
        raise RuntimeError(fit_result.message)
    blocks = fit_result.x.reshape(-1, width)

    def export(w):
        return {"w": w[:5].tolist(), "types": {str(k): w[i] for k, i in slots.items()}}

    if not by_race:
        return {"shared": export(blocks[0])}
    return {race: export(blocks[0] + blocks[i]) for i, race in enumerate(RACES, 1)}


def predictions(policy, rows):
    for sha, _, mu, tick, when, _, label, options in rows:
        logits = np.asarray([score(policy, mu[0], o) for o in options])
        baseline = [(-o[1], o[2]) for o in options]

        def credit(keys, label=label):
            # Identical geometry is frequent in rounded tracker samples.
            return 1.0 / keys.count(keys[label]) if keys[label] == min(keys) else 0.0

        yield {
            "sha": sha,
            "matchup": mu,
            "age": when - tick,
            "choices": len(options),
            "mixed": len({o[0] for o in options}) > 1,
            "prior": any(o[-1] for o in options),
            "nearest": credit([o[2] for o in options]),
            "support": credit(baseline),
            "repeat": credit([(-o[-1], *k) for o, k in zip(options, baseline)]),
            "learned": credit(list(-logits)),
            "top_ties": int(np.sum(logits == logits.max()) > 1),
            "loss": float(np.logaddexp.reduce(logits) - logits[label]),
        }


def stats(rows):
    if not rows:
        return {}
    by_game = defaultdict(list)
    for r in rows:
        by_game[r["sha"]].append(r["learned"] - r["repeat"])
    means = np.array([np.mean(v) for v in by_game.values()])
    boot = np.random.default_rng(1700).choice(means, (2000, len(means))).mean(axis=1)
    return {
        "gain_95": np.quantile(boot, [0.025, 0.975]).tolist(),
        "games": len(by_game),
        "orders": len(rows),
        **{
            k: sum(r[k] for r in rows)
            for k in ("nearest", "support", "repeat", "learned", "top_ties")
        },
        "log_loss": float(np.mean([r["loss"] for r in rows])),
        "mean_game_gain_over_repeat": float(means.mean()),
    }


def evaluate(policy, rows):
    results = list(predictions(policy, rows))
    first = {}
    groups = defaultdict(list)
    for r in results:
        first.setdefault(r["sha"], r)
        for label in (
            "all",
            r["matchup"],
            r["matchup"][0],
            "mixed" if r["mixed"] else "same_type",
            "prior" if r["prior"] else "fresh",
        ):
            groups[label].append(r)
        if r["mixed"] and not r["prior"]:
            groups["fresh_mixed"].append(r)
        if r["age"] <= 16:
            groups["recent_sample"].append(r)
    groups["first"] = list(first.values())
    return {k: stats(v) for k, v in groups.items()}


def train(rows, practice=()):
    all_rows = [*rows, *practice]
    if len({r[0] for r in all_rows}) != len({(r[0], r[1]) for r in all_rows}):
        raise ValueError("replay crossed partitions")
    train_set = [r for r in rows if r[1] == "train"]
    valid = [r for r in rows if r[1] == "validation"]
    if not valid:
        raise ValueError("no validation orders")
    trials = []
    for by_race in [False, True]:
        for penalty in (1.0, 4.0, 16.0, 64.0):
            policy = fit(train_set, penalty, by_race=by_race)
            trial = {
                "by_race": by_race,
                "penalty": penalty,
                "validation": stats(list(predictions(policy, valid))),
            }
            trials.append((trial, policy))
    best, policy = min(trials, key=lambda t: t[0]["validation"]["log_loss"])
    if practice:
        policy = fit(
            train_set, best["penalty"], by_race=best["by_race"], practice=practice
        )
    return policy, {
        "practice_origins": len({r[0] for r in practice}),
        "practice_rows": len(practice),
        "training_games": len({r[0] for r in train_set}),
        "training_orders": len(train_set),
        "trials": [x for x, _ in trials],
        "chosen": best,
        "validation": evaluate(policy, valid),
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("samples", type=Path)
    cli.add_argument("out", type=Path)
    cli.add_argument(
        "--test", action="store_true", help="report the test fold after selection"
    )
    cli.add_argument(
        "--splits", type=Path, help="full pro split manifest required for practice"
    )
    cli.add_argument(
        "--contrast",
        action="append",
        nargs=4,
        type=Path,
        metavar=("BASE", "CHALLENGER", "BASE_ARENA", "CHALLENGER_ARENA"),
    )
    args = cli.parse_args()
    with gzip.open(args.samples) as samples:
        rows = list(map(json.loads, samples))
    audit = []
    practice = []
    if args.contrast:
        from target_feedback import feedback, supported_switches

        if not args.splits:
            cli.error("supply --splits for --contrast")
        splits = json.loads(args.splits.read_bytes())
        if any(splits.get(r[0]) != r[1] for r in rows):
            raise ValueError("pro data does not match the split manifest")
        practice = list(feedback(args.contrast, splits, audit))
    model, report = train(rows, practice)
    report["pairs"] = audit
    if args.test:
        report["test"] = evaluate(model, [r for r in rows if r[1] == "test"])
    args.out.mkdir(parents=True, exist_ok=False)
    (args.out / "policy.json").write_text(
        json.dumps(model, indent=2, allow_nan=False) + "\n"
    )
    if args.contrast:
        report["switch_results"] = supported_switches(audit)
        allowed = [x["switch"] for x in report["switch_results"] if x["supported"]]
        student = {key: head | {"supported": allowed} for key, head in model.items()}
        (args.out / "student.json").write_text(
            json.dumps(student, indent=2, allow_nan=False) + "\n"
        )
    (args.out / "report.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(report["chosen"])
