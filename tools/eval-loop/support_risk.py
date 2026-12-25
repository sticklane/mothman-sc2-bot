"""Estimate near-term casualty risk at contact from professional replay snapshots."""

import argparse
import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from map_orders import pro_games
from motion_advisor import binary_scores, fit, head_logits, split_pro
from native_opening import sha256
from play_review import save
from support_features import FIELDS
from support_training import snapshots

WINDOW = 90


def killed(tick, end, credited):
    """Owner changes and unexplained removals do not establish a casualty."""
    if end is None or end > tick + WINDOW:
        return False
    if tick < end and end == credited:
        return True
    return None


def samples(job):
    data = job[2]
    deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
    batch = []
    for obs, row in snapshots(job):
        tick, tag = row[3], row[5]
        if row[9]:
            label = killed(tick, data["units"][str(tag)][5], deaths.get(tag))
            if label is not None:
                batch.append((*obs[:4], label))
    return batch


def mask(rows):
    return [(*r[:3], (*r[3][:9], *([0] * len(FIELDS))), *r[4:]) for r in rows]


def risk(model, rows):
    if model.get("horizon") != WINDOW or model["labels"] != [[False, True]]:
        raise ValueError("expected casualty model")
    (logits,) = head_logits(model, rows if model["allies"] else mask(rows))
    return logits.softmax(1)[:, 1].tolist()


def train(runtime, out, jobs):
    import torch

    out.mkdir(parents=True, exist_ok=True)
    with ProcessPoolExecutor(jobs) as pool:
        a, b = split_pro(
            r for batch in pool.map(samples, pro_games(runtime)) for r in batch
        )
    torch.set_num_threads(3)
    result = {}
    print(len(a), len(b), flush=True)
    for allies in (False, True):
        model = fit(a if allies else mask(a), dropout=0.35)
        model.update(
            train_games=sorted({r[1] for r in a}),
            allies=allies,
            horizon=WINDOW,
            support=FIELDS,
            dropout=0.35,
        )
        name = "support" if allies else "masked"
        path = out / (name + ".json")
        save(path, json.dumps(model))
        scores = binary_scores(
            [(p, r[4]) for p, r in zip(risk(model, b), b, strict=True)]
        )
        result[name] = {
            "validation": scores,
            "training_games": len(model["train_games"]),
            "validation_games": len({r[1] for r in b}),
            "sha256": sha256(path),
        }
        print(name, result[name], flush=True)
    save(out / "validation.json", json.dumps(result, indent=2))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--jobs", type=int, default=6)
    args = p.parse_args()
    train(args.runtime, args.out, args.jobs)
