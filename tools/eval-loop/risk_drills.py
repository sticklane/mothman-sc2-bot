"""Compare short-horizon pro casualty models in captured SC2 fights."""

import argparse
import json
from collections import defaultdict
from pathlib import Path

from motion_advisor import binary_scores, drill_rows
from native_opening import sha256
from play_review import save
from support_risk import killed, risk


def ranking(groups):
    """Within one observation and unit type, rank later deaths above survivors."""
    pairs = wins = ties = 0
    frames = []
    for group in groups.values():
        died = [p for p, y in group if y]
        survived = [p for p, y in group if not y]
        if died and survived:
            n = len(died) * len(survived)
            better = sum(p > q for p in died for q in survived)
            equal = sum(p == q for p in died for q in survived)
            frames.append((better + 0.5 * equal) / n)
            pairs += n
            wins += better
            ties += equal
    return {
        "groups": len(frames),
        "pairs": pairs,
        "higher": wins,
        "tied": ties,
        "mean": sum(frames) / len(frames) if frames else None,
    }


def observations(games):
    rows = []
    info = []
    damage = []
    skipped = 0
    for game in games:
        for r, s in zip(
            drill_rows([game], contact=True, with_support=True),
            game["samples"],
            strict=True,
        ):
            if not s["nearby"]:
                continue
            end = s["tracker_end"]
            label = killed(s["tick"], *end) if end else None
            if label is None:
                skipped += 1
                continue
            rows.append(r[:4])
            info.append((game["matchup"], (r[1], s["tick"], s["unit"]), label))
            damage.append(s["damage"])
    if not info:
        raise ValueError("no contact outcomes")
    return rows, info, damage, skipped


def summarize(info, predictions):
    groups = defaultdict(lambda: defaultdict(list))
    for (mu, key, label), prob in zip(info, predictions, strict=True):
        for group in ("all", mu):
            groups[group][key].append((prob, label))
    return {
        group: {
            **binary_scores([pair for frame in g.values() for pair in frame]),
            "within_type": ranking(g),
        }
        for group, g in groups.items()
    }


def features(prob, damage):
    import math

    p = min(1 - 1e-6, max(1e-6, prob))
    missing, recent = damage
    return [1.0, math.log(p / (1 - p)), missing, recent or 0.0, float(recent is None)]


COLUMNS = {"adjusted": [0, 1], "damage": [0, 2, 3, 4], "combined": [0, 1, 2, 3, 4]}


def calibrate(model, games):
    import torch

    rows, info, damage, _ = observations(games)
    x = torch.tensor(
        [features(p, d) for p, d in zip(risk(model, rows), damage, strict=True)],
        dtype=torch.float64,
    )
    y = torch.tensor([r[-1] for r in info], dtype=torch.float64)
    weights = {}
    for key, cols in COLUMNS.items():
        inputs = x[:, cols]
        w = torch.zeros(len(cols), dtype=x.dtype)
        for _ in range(25):
            p = (inputs @ w).sigmoid()
            # Ridge penalty on the slopes only.
            reg = torch.eye(len(cols), dtype=x.dtype)
            reg[0, 0] = 0
            h = inputs.T @ (inputs * (p * (1 - p))[:, None]) + reg
            step = torch.linalg.solve(h, inputs.T @ (p - y) + reg @ w)
            w -= step
            if step.abs().max() < 1e-7:
                break
        else:
            raise ValueError("calibration did not converge")
        weights[key] = w.tolist()
    return weights


def compare(models, games, weights=None):
    import torch

    rows, info, damage, skipped = observations(games)
    result = {"games": len(games), "unresolved": skipped}
    for model in models:
        probs = risk(model, rows)
        result["support" if model["allies"] else "masked"] = summarize(info, probs)
        if weights and model["allies"]:
            x = torch.tensor(
                [features(p, d) for p, d in zip(probs, damage, strict=True)]
            )
            for key, cols in COLUMNS.items():
                values = (x[:, cols] @ torch.tensor(weights[key])).sigmoid()
                result[key] = summarize(info, values.tolist())
    return result


def separate(source, evaluation):
    excluded = {g["scenario"] for g in evaluation}
    selected = [g for g in source if g["scenario"] not in excluded]
    if not selected:
        raise ValueError("no separate calibration scenarios")
    return selected


def evaluate(folder, paths, calibration=None):
    files = [folder / (key + ".json") for key in ("masked", "support")]
    models = [json.loads(path.read_bytes()) for path in files]
    seen = set(models[0]["train_games"])
    if [m["allies"] for m in models] != [False, True] or seen != set(
        models[1]["train_games"]
    ):
        raise ValueError("expected paired risk models")
    result = {"models": [sha256(f) for f in files], "scores": {}}
    batches = {}
    for path in paths:
        games = json.loads(path.read_bytes())["duels"]
        ids = {g["replay"] for g in games}
        if len(ids) != len(games) or ids & seen or path.stem in batches:
            raise ValueError("duplicate drill or overlapping samples")
        seen.update(ids)
        batches[path.stem] = games
    weights = None
    if calibration:
        source = json.loads(calibration.read_bytes())["duels"]
        ids = {g["replay"] for g in source}
        if len(ids) != len(source) or ids & seen:
            raise ValueError("overlapping calibration games")
        selected = separate(source, (g for games in batches.values() for g in games))
        weights = calibrate(models[1], selected)
        result["calibration"] = {
            "weights": weights,
            "scenarios": sorted({g["scenario"] for g in selected}),
            "replays": sorted(g["replay"] for g in selected),
        }
    for name, games in batches.items():
        result["scores"][name] = compare(models, games, weights)
    return result


if __name__ == "__main__":
    import torch

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("models", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("drills", type=Path, nargs="+")
    p.add_argument("--calibrate-on", type=Path)
    args = p.parse_args()
    torch.set_num_threads(3)
    save(
        args.output,
        json.dumps(evaluate(args.models, args.drills, args.calibrate_on), indent=2),
    )
