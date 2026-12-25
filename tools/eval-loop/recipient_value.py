"""Can the observed squad state predict the effect of changing a single step?"""

import argparse
import json
from collections import Counter
from pathlib import Path
from statistics import mean

from play_review import save


def vector(features):
    """Pool all omitted actors into a single example for the shared decision."""
    state = [len(features)]
    for key in (
        "allies",
        "enemies",
        "hp",
        "cooldown",
        "target_hp",
        "target_distance",
        "nearest_enemy",
        "others_on_target",
    ):
        state.append(mean(f[key] for f in features))
    for ally in (True, False):
        units = [u for f in features for u in f["neighbors"] or [] if u["ally"] == ally]
        history = [u for u in units if u["motion"] is not None]
        state.extend(
            [
                len(history) / max(len(units), 1),
                mean(u["motion"][0] for u in history) if history else 0,
                mean(u["hp_change"] for u in history) if history else 0,
            ]
        )
    return state


def study(data, horizon):
    import numpy as np

    examples = []
    excluded = Counter()
    for path, row in data.items():
        if not row["changed"]:
            excluded["unchanged"] += 1
            continue
        a, b = (row["outcomes"][k][horizon] for k in ("hold", "first"))
        if any(v is None or v["net"] is None for v in (a, b)):
            excluded["unknown"] += 1
            continue
        examples.append(
            (row["formation"], path, vector(row["features"]), b["net"] - a["net"])
        )
    counts = Counter(g for g, *_ in examples)
    if len(counts) < 2:
        raise ValueError("need at least two independent formations")
    groups, paths, x, y = zip(*examples)
    x, y = np.array(x, dtype=float), np.array(y)
    weights = np.array([1 / counts[g] for g in groups])
    predicted = np.zeros(len(y))
    for group in sorted(counts):
        test = np.array([g == group for g in groups])
        train = ~test
        w = weights[train]
        center = np.average(x[train], axis=0, weights=w)
        scale = np.sqrt(np.average((x[train] - center) ** 2, axis=0, weights=w))
        z = (x - center) / np.where(scale > 1e-8, scale, 1)
        z[:, scale <= 1e-8] = 0
        base = np.average(y[train], weights=w)
        # One unit of ridge penalty per standardized feature. A formation has total weight one.
        lhs = z[train].T * w
        coef = np.linalg.solve(
            lhs @ z[train] + np.eye(z.shape[1]), lhs @ (y[train] - base)
        )
        predicted[test] = base + z[test] @ coef

    def avg(values):
        return float(np.average(values, weights=weights))

    return {
        "formations": len(counts),
        "fights": len(examples),
        "excluded": excluded,
        "zero_mae": avg(abs(y)),
        "model_mae": avg(abs(predicted - y)),
        "always_filter_once": avg(y),
        "predicted_filter_once": avg(y * (predicted > 0)),
        "cases": [
            {"path": p, "formation": g, "predicted": float(q), "observed": float(v)}
            for p, g, q, v in zip(paths, groups, predicted, y, strict=True)
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    data = json.loads(args.input.read_bytes())
    save(
        args.output,
        json.dumps({h: study(data, h) for h in ("16", "48", "final")}, indent=2),
    )
