"""Learn where a pro move click goes relative to the nearest contact."""

import argparse
import gzip
import json
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from map_orders import pro_games, records
from motion_advisor import example, fit, predict, split_pro
from native_opening import sha256
from play_review import save


def sample(job):
    digest, group, data, path = job
    with gzip.open(path) as f:
        commands = json.load(f)
    batch = []
    for side, mu, split, duration in group:
        for row, vector in records(
            data, commands, side, duration, mu, with_motion=True, spawn_only=True
        ):
            label = row[-1].get("click_direction")
            if label:
                obs = example(split, digest, row, vector, contact=True)
                batch.append((*obs[:4], label))
    return batch


def train(runtime, out, jobs):
    import torch

    out.mkdir(parents=True, exist_ok=True)
    with ProcessPoolExecutor(jobs) as pool:
        training, validation = split_pro(
            r for batch in pool.map(sample, pro_games(runtime)) for r in batch
        )
    torch.set_num_threads(3)
    model = fit(training, dropout=0.35)
    model["train_games"] = sorted({r[1] for r in training})
    model["contact"] = model["spawn_only"] = True
    path = out / "direction.json"
    save(path, json.dumps(model))
    guesses = predict(model, validation)
    common = Counter(r[4] for r in training).most_common(1)[0][0]
    counts = Counter()
    by_unit = {}
    for r, (guess,) in zip(validation, guesses, strict=True):
        scores = by_unit.setdefault(" ".join(r[2][:2]), Counter())
        for c in (counts, scores):
            c["samples"] += 1
            c["correct"] += guess == r[4]
            c["majority"] += common == r[4]
            c[r[4] + "_as_" + guess] += 1
    result = {
        "sha256": sha256(path),
        "training_games": len(model["train_games"]),
        "validation_games": len({r[1] for r in validation}),
        "majority": common,
        "train": Counter(r[4] for r in training),
        "validation": counts,
        "by_unit": by_unit,
    }
    save(out / "direction_validation.json", json.dumps(result, indent=2))
    print(result["training_games"], result["validation_games"], counts)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--jobs", type=int, default=4)
    args = p.parse_args()
    train(args.runtime, args.out, args.jobs)
