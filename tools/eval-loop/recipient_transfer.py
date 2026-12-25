"""Score frozen reload decisions on new SC2 formations without any fitting."""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

import numpy as np
from play_review import save
from recipient_policy import recommend, weights
from recipient_q import FIRST, OPTIONS, terminal

SELECTORS = ("choose_by_estimate", "bandit_greedy")


def interval(values, draws):
    """Percentile intervals for paired differences. Each source has one vote."""
    result = {}
    for key, func in (("mean", np.mean), ("median", np.median)):
        result[key] = float(func(values))
        result[key + "_95"] = np.quantile(
            func(values[draws], axis=1), [0.025, 0.975]
        ).tolist()
    return result


def score(models, data):
    model = models["final"]
    if model["horizon"] != "final" or model["actions"] != list(OPTIONS):
        raise ValueError("need frozen hold, step and switch terminal heads")
    seen = {g for m in models.values() for g in m["training_formations"]}
    if any(not row["formation"] or row["formation"] in seen for row in data.values()):
        raise ValueError("missing or overlapping training formation")
    paths, groups, observations, choices = [], [], [], []
    excluded = Counter()
    metrics = model["metrics"]
    for path, row in sorted(data.items()):
        if not row["changed"]:
            excluded["unchanged"] += 1
            continue
        if set(row["outcomes"]) != set(OPTIONS):
            raise ValueError("unmatched alternatives")
        # Score the frozen decision before reading terminal labels.
        prediction = recommend(model, row)
        by_estimate = max(OPTIONS, key=lambda a: prediction["effects"][a]["net"])
        play = {SELECTORS[0]: by_estimate, SELECTORS[1]: prediction["choice"]}
        values = {"controller": terminal(row["controller"], metrics)}
        for a in OPTIONS:
            values[a] = terminal(row["outcomes"][a], metrics)
        if any(v is None for v in values.values()):
            excluded["incomplete"] += 1
            continue
        choices.append(
            {
                **play,
                "predicted_net": {a: prediction["effects"][a]["net"] for a in OPTIONS},
            }
        )
        groups.append(row["formation"])
        paths.append(path)
        observations.append(values | {s: values[a] for s, a in play.items()})

    report = {
        "starts": len(paths),
        "formations": len(set(groups)),
        "excluded": excluded,
    }
    if not paths:
        return {**report, "abstained": "no complete fresh starts"}
    labels = sorted(set(groups))
    w = weights(groups)
    groups = np.array(groups)
    rng = np.random.default_rng(0)
    draws = rng.integers(len(labels), size=(10000, len(labels)))

    def contrast(selector, control):
        delta = np.array([v[selector] - v[control] for v in observations])
        net = np.array([delta[groups == g, 0].mean() for g in labels])
        return {
            "effects": dict(
                zip(metrics, np.average(delta, axis=0, weights=w).tolist(), strict=True)
            ),
            "net_by_formation": dict(zip(labels, net.tolist(), strict=True)),
            "improved": int((net > 0).sum()),
            "worse": int((net < 0).sum()),
            "net": interval(net, draws)
            if len(labels) > 1
            else {"mean": float(net[0]), "median": float(net[0])},
        }

    # Error uses the training target (delta vs hold), independently from the
    # policy comparison against the unchanged controller on the same cohort.
    measured = np.array(
        [[v[a][0] - v["hold"][0] for a in OPTIONS[1:]] for v in observations]
    )
    predicted = np.array(
        [[r["predicted_net"][a] for a in OPTIONS[1:]] for r in choices]
    )
    return {
        **report,
        "no_change_mae": float(np.average(abs(measured).mean(axis=1), weights=w)),
        "model_mae": float(
            np.average(abs(predicted - measured).mean(axis=1), weights=w)
        ),
        "training_formations": len(seen),
        "bootstrap": "10000 paired resamples of source formation means, seed 0",
        "fixed_vs_controller": {a: contrast(a, "controller") for a in OPTIONS},
        **{
            s: {
                "choices": Counter(t[s] for t in choices),
                "versus": {a: contrast(s, a) for a in FIRST},
            }
            for s in SELECTORS
        },
        "held_out": [
            {"path": p, "formation": str(g), **c}
            for p, g, c in zip(paths, groups, choices, strict=True)
        ],
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("model", type=Path)
    p.add_argument("test", type=Path)
    p.add_argument("report", type=Path)
    p.add_argument("--sha256", help="Require the pre-registered frozen policy digest")
    args = p.parse_args()
    model = args.model.read_bytes()
    digest = hashlib.sha256(model).hexdigest()
    if args.sha256 and digest != args.sha256:
        p.error("model changed since freeze")
    test = args.test.read_bytes()
    evaluation = score(json.loads(model), json.loads(test))
    evaluation.update(model_sha256=digest, test_sha256=hashlib.sha256(test).hexdigest())
    save(args.report, json.dumps(evaluation, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
