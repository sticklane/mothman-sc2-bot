"""Evaluate the same pro motion tasks with local ally movement and orders."""

import argparse
import gzip
import json
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from map_orders import pro_games, records
from motion_advisor import example, fit, predict, split_pro, travel_label
from native_opening import sha256
from play_review import save
from support_features import FIELDS


def snapshots(job):
    digest, group, data, path = job
    with gzip.open(path) as stream:
        commands = json.load(stream)
    for side, mu, split, duration in group:
        for row, vector in records(
            data,
            commands,
            side,
            duration,
            mu,
            with_motion=True,
            spawn_only=True,
            with_support=True,
        ):
            yield example(split, digest, row, vector, contact=True), row


def samples(job):
    batch = []
    for obs, row in snapshots(job):
        if obs[4:] == (None, None):
            continue
        y = row[-1]
        travel = travel_label(obs[3], y.get("travel")) if obs[0] == "train" else None
        batch.append((*obs, travel, y.get("click_direction")))
    return batch


def task(rows, direction):
    if direction:
        return [(*r[:4], r[-1]) for r in rows if r[-1]]
    return [r[:-1] for r in rows]


def paired(rows, old, new, labels):
    result = {}
    for index, label in enumerate(labels):
        counts = Counter()
        games = Counter()
        for row, before, after in zip(rows, old, new, strict=True):
            actual = row[4 + index]
            if actual is None:
                continue
            a, b = before[index] == actual, after[index] == actual
            counts.update(
                samples=1,
                baseline=int(a),
                candidate=int(b),
                gained=int(b and not a),
                lost=int(a and not b),
            )
            games[row[1]] += b - a
        counts.update(
            games=len(games),
            better=sum(x > 0 for x in games.values()),
            worse=sum(x < 0 for x in games.values()),
        )
        result[label] = counts
    return result


def train(runtime, out, baseline, jobs):
    import torch

    out.mkdir(parents=True, exist_ok=True)
    with ProcessPoolExecutor(jobs) as pool:
        training, valid = split_pro(
            r for batch in pool.map(samples, pro_games(runtime)) for r in batch
        )
    print(len(training), len(valid), flush=True)
    torch.set_num_threads(3)
    result = {}
    for name, path, labels in (
        ("direction", baseline[1], ["direction"]),
        ("motion", baseline[0], ["order", "arrival"]),
    ):
        reference = json.loads(path.read_bytes())
        a, b = (task(x, name == "direction") for x in (training, valid))
        games = sorted({r[1] for r in a})
        if (
            games != sorted(reference["train_games"])
            or not reference.get("spawn_only")
            or not reference.get("contact")
            or reference.get("support")
        ):
            raise ValueError(
                "expected original lane and direction networks on the same games"
            )
        old = predict(reference, [(*r[:3], r[3][:9]) for r in b])
        model = fit(a, dropout=0.35)
        model.update(
            train_games=games,
            contact=True,
            spawn_only=True,
            support=FIELDS,
            dropout=0.35,
        )
        target = out / (name + ".json")
        save(target, json.dumps(model))
        new = predict(model, b)
        scores = paired(b, old, new, labels)
        print(name, scores, flush=True)
        result[name] = {
            "baseline": sha256(path),
            "candidate": sha256(target),
            "training_games": len(games),
            "validation_games": len({r[1] for r in b}),
            "scores": scores,
        }
    save(out / "validation.json", json.dumps(result, indent=2))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for field in ("runtime", "out", "motion", "direction"):
        p.add_argument(field, type=Path)
    p.add_argument("--jobs", type=int, default=6)
    args = p.parse_args()
    train(args.runtime, args.out, [args.motion, args.direction], args.jobs)
