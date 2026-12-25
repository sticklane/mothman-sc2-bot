"""Learn explicit worker orders and base or lane arrivals from pro replays."""

import argparse
import json
from collections import Counter
from pathlib import Path

from motion_advisor import drill_rows, examples, fit, infer, metrics, split_pro
from native_opening import sha256
from play_review import save


def summarize(rows, predictions):
    return {
        "games": len({r[1] for r in rows}),
        "windows": len(rows),
        "observed": Counter(r[4] for r in rows if r[4]),
        "predicted": Counter(
            p[0] for r, p in zip(rows, predictions, strict=True) if r[4]
        ),
        "correct_by_order": Counter(
            r[4] for r, p in zip(rows, predictions, strict=True) if r[4] == p[0]
        ),
        **metrics(rows, predictions),
    }


def train_model(rows):
    train, valid = split_pro(rows)
    model = fit(train)
    predictions, _ = infer(model, valid)
    model.update(
        worker_orders=True,
        contact=True,
        train_games=sorted({r[1] for r in train}),
        training_orders=Counter(r[4] for r in train if r[4]),
        validation=summarize(valid, predictions),
    )
    return model


def score(model, games):
    if not model.get("worker_orders"):
        raise ValueError("expected worker order weights")
    if set(model["train_games"]) & {g["replay"] for g in games}:
        raise ValueError("training replay in drills")
    cases = []
    for game in games:
        workers = []
        for s in game["samples"]:
            if s["role"] == "miner" and s["tick"] == game["start"]:
                if "worker_command" not in s:
                    raise ValueError("rebuild drill observations with mineral orders")
                workers.append(s | s["worker_command"])
        cases.append(game | {"samples": workers})
    rows = list(drill_rows(cases, contact=True))
    predictions, _ = infer(model, rows)
    samples = [s for g in cases for s in g["samples"]]
    return {
        "first_contact": summarize(rows, predictions),
        "predictions": [
            {
                "replay": row[1],
                "tick": s["tick"],
                "tag": s["tag"],
                "unit": s["unit"],
                "zone": s["zone"],
                "order_tick": s["order_tick"],
                "actual": row[4],
                "predicted": order,
                "arrival": row[5],
                "predicted_arrival": arrival,
            }
            for s, row, (order, arrival) in zip(samples, rows, predictions, strict=True)
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    train = actions.add_parser("train")
    train.add_argument("runtime", type=Path)
    train.add_argument("model", type=Path)
    evaluate = actions.add_parser("score")
    evaluate.add_argument("model", type=Path)
    evaluate.add_argument("output", type=Path)
    evaluate.add_argument("drills", type=Path, nargs="+")
    args = parser.parse_args()
    if args.action == "train":
        model = train_model(examples(args.runtime, contact=True, worker_orders=True))
        save(args.model, json.dumps(model))
    else:
        games = [g for p in args.drills for g in json.loads(p.read_bytes())["games"]]
        result = score(json.loads(args.model.read_bytes()), games)
        result.update(
            weights=sha256(args.model), drills=[sha256(p) for p in args.drills]
        )
        save(args.output, json.dumps(result, indent=2))
