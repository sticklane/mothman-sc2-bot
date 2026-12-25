"""Forecast enemy-credited worker deaths within 240 loops of observed contact."""

import argparse
import json
from collections import Counter
from math import exp
from pathlib import Path

from map_orders import pro_games, records
from motion_advisor import binary_scores, split_pro
from native_opening import sha256
from play_review import save

HORIZON = 240


def deaths(events):
    return {victim: tick for tick, kind, _, _, victim, *_ in events if kind == "kill"}


def outcome(tick, end, death):
    if tick + HORIZON > end or (death is not None and death <= tick):
        return None
    return death is not None and death <= tick + HORIZON


def features(matchup, worker, contact):
    # The same fields are available before an order in replays and live drills.
    enemy, band, friends, foes = contact
    return (band, worker, matchup, enemy, friends, foes)


def examples(root):
    for digest, group, data, _ in pro_games(root):
        killed = deaths(data["events"])
        for side, matchup, split, end in group:
            # Include victims even if no later position or order was recorded.
            for row, _ in records(data, (), side, end, matchup, with_motion=True):
                _, name, _, tick, _, tag, *_, labels = row
                if (
                    name not in ("scv", "probe", "drone")
                    or not labels["location"].startswith("own base ")
                    or not labels["contact"][0]
                ):
                    continue
                last = data["units"][str(tag)][5]
                if last is not None and last <= tick:
                    continue
                label = outcome(tick, end, killed.get(tag))
                if label is not None:
                    yield (
                        split,
                        digest,
                        features(matchup, name, labels["contact"]),
                        label,
                    )


def fit(train):
    """Regularized logistic regression. Store just the coefficients for scoring."""
    import torch
    from torch.nn.functional import binary_cross_entropy_with_logits

    columns = sorted({key for _, _, values, _ in train for key in enumerate(values)})
    index = {key: i for i, key in enumerate(columns)}
    x = torch.zeros(len(train), len(columns), dtype=torch.float64)
    for i, (_, _, values, _) in enumerate(train):
        x[i, [index[key] for key in enumerate(values)]] = 1
    y = torch.tensor([r[-1] for r in train], dtype=x.dtype)
    w = torch.zeros(x.size(1) + 1, dtype=x.dtype, requires_grad=True)
    optimizer = torch.optim.LBFGS([w], max_iter=80, line_search_fn="strong_wolfe")

    def loss():
        optimizer.zero_grad()
        error = binary_cross_entropy_with_logits(x @ w[1:] + w[0], y, reduction="sum")
        total = error + 0.5 * w[1:].square().sum()
        total.backward()
        return total

    optimizer.step(loss)
    bias, *weights = w.detach().tolist()
    return {
        "bias": bias,
        "terms": [(*key, v) for key, v in zip(columns, weights, strict=True)],
    }


def predict(model, values):
    return 1 / (
        1
        + exp(
            -model["bias"] - sum(w for i, key, w in model["terms"] if values[i] == key)
        )
    )


def report(model, rows):
    return {
        "games": len({r[1] for r in rows}),
        **{
            key: binary_scores(
                [(predict(model[key], values), label) for _, _, values, label in rows]
            )
            for key in ("risk", "distance")
        },
    }


def train_model(rows):
    train, valid = split_pro(rows)
    model = {
        "train_games": sorted({r[1] for r in train}),
        "training_samples": len(train),
        "training_deaths": sum(r[-1] for r in train),
        "risk": fit(train),
        "distance": fit([(s, h, values[:1], label) for s, h, values, label in train]),
    }
    model["validation"] = report(model, valid)
    model["nearest_enemy"] = Counter(r[2][3] for r in train)
    return model


def on_drills(model, games):
    rows, cases = [], []
    training = set(model["train_games"])
    seen = set()
    for game in games:
        digest = game["replay"]
        if digest in training or digest in seen:
            raise ValueError("duplicate or training replay")
        seen.add(digest)
        first = []
        for s in game["samples"]:
            if (
                s["tick"] != game["start"]
                or s["role"] != "miner"
                or not s["zone"].startswith("own base ")
                or not s["contact"][0]
                or s["killed"] is None
            ):
                continue
            values = features(game["matchup"], s["unit"], s["contact"])
            rows.append(("drill", digest, values, s["killed"]))
            first.append(
                {
                    "tag": s["tag"],
                    "contact": s["contact"],
                    "risk": predict(model["risk"], values),
                    "killed": s["killed"],
                }
            )
        cases.append(
            {
                "case": game["case"],
                "replay": digest,
                "tick": game["start"],
                "exposures": first,
            }
        )
    return {"scores": report(model, rows), "games": cases}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    train = commands.add_parser("train")
    train.add_argument("runtime", type=Path)
    train.add_argument("model", type=Path)
    score = commands.add_parser("score")
    score.add_argument("model", type=Path)
    score.add_argument("drills", type=Path)
    score.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.action == "train":
        save(args.model, json.dumps(train_model(examples(args.runtime)), indent=2))
    else:
        result = on_drills(
            json.loads(args.model.read_bytes()),
            json.loads(args.drills.read_bytes())["games"],
        )
        result.update(weights=sha256(args.model), drills=sha256(args.drills))
        save(args.output, json.dumps(result, indent=2))
