"""Measure how worker risk transfers to a drill map excluded from calibration."""

import argparse
import json
from collections import defaultdict
from math import exp, log
from pathlib import Path

from motion_advisor import binary_scores
from native_opening import sha256
from play_review import save
from worker_risk import on_drills


def log_odds(p):
    p = min(1 - 1e-12, max(1e-12, p))
    return log(p / (1 - p))


def calibrate(scores, rate):
    """Fit one intercept to the smoothed event rate, preserving the ranking."""
    odds = [log_odds(p) for p in scores]
    low, high = -60, 60
    for _ in range(50):
        mid = (low + high) / 2
        if sum(1 / (1 + exp(-v - mid)) for v in odds) < len(odds) * rate:
            low = mid
        else:
            high = mid
    return (low + high) / 2


def transfer(model, games):
    result = on_drills(model, games)
    models = [k for k in ("distance", "risk", "context") if k in model]
    groups = defaultdict(list)
    names = defaultdict(set)
    for game, case in zip(games, result["games"], strict=True):
        key = game.get("map_sha256")
        if not key:
            raise ValueError("rebuild drill observations with map hashes")
        names[key].add(game["map"])
        groups[key].extend(case["exposures"])
    if len(groups) < 2 or not all(groups.values()):
        raise ValueError("need labeled worker contacts on at least two maps")

    pooled = defaultdict(list)
    folds = {}
    for key, test in groups.items():
        train = [s for other, rows in groups.items() if other != key for s in rows]
        rate = (sum(s["killed"] for s in train) + 0.5) / (len(train) + 1)
        shifts = {k: calibrate([s[k] for s in train], rate) for k in models}
        pairs = {"constant": [(rate, s["killed"]) for s in test]}
        for k, shift in shifts.items():
            pairs[k] = [(s[k], s["killed"]) for s in test]
            pairs[k + "_adjusted"] = [
                (1 / (1 + exp(-log_odds(p) - shift)), y) for p, y in pairs[k]
            ]
        folds[key] = {
            "maps": sorted(names[key]),
            "calibration_samples": len(train),
            "rate": rate,
            "intercepts": shifts,
            "scores": {k: binary_scores(v) for k, v in pairs.items()},
        }
        for k, rows in pairs.items():
            pooled[k].extend(rows)
    return {
        "recordings": len(games),
        "folds": folds,
        "pooled": {k: binary_scores(v) for k, v in pooled.items()},
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("drills", type=Path, nargs="+")
    args = parser.parse_args()
    games = [g for path in args.drills for g in json.loads(path.read_bytes())["games"]]
    report = transfer(json.loads(args.model.read_bytes()), games)
    report.update(weights=sha256(args.model), drills=[sha256(p) for p in args.drills])
    save(args.output, json.dumps(report, indent=2))
