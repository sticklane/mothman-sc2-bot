"""Train a shared SC2 micro encoder and three race-specific command heads."""

import argparse
import copy
import gzip
import json
from collections import Counter, defaultdict
from pathlib import Path

import numpy as np
import torch
from micro_imitation import ACTIONS, PREVIOUS, RADIUS, vocabulary
from torch import nn

RACES = "TPZ"
HIDDEN = 32


def read(paths):
    seen = {}
    records = []
    for source, path in enumerate(paths):
        with gzip.open(path) as src:
            for line in src:
                r = json.loads(line)
                if seen.setdefault(r[0], (r[1], source)) != (r[1], source):
                    raise ValueError("Duplicate replay or split overlap")
                if r[1] not in ("train", "validation", "test", "ladder"):
                    raise ValueError("unknown split")
                records.append(r)
    return records


def encode(rows, types):
    length = len(types)
    index = {k: i for i, k in enumerate(types)}
    m = 2 * length + len(PREVIOUS)
    x = np.zeros((len(rows), m + 10), np.float32)
    for i, r in enumerate(rows):
        x[i, index[r[6]]] = 1.0
        x[i, length + index[r[7]]] = 1.0
        x[i, 2 * length + r[8]] = 1.0
        x[i, m:] = r[9]
    return torch.from_numpy(x)


def model(width):
    return nn.Sequential(
        nn.Linear(width, HIDDEN), nn.ReLU(), nn.Linear(HIDDEN, len(ACTIONS))
    )


def fit(net, x, y, w, train, valid, epochs, *, adapt=False):
    opt = torch.optim.AdamW(
        net.parameters(), lr=0.001 if adapt else 0.007, weight_decay=0.04
    )
    best = None
    curve = []
    for epoch in range(epochs):
        net.train()
        for batch in train[torch.randperm(len(train))].split(1024):
            z = x[batch].clone()
            # Sometimes no recent order is available at inference.
            mask = torch.rand(len(z)) < 0.20
            z[mask, -10 - len(PREVIOUS) : -10] = 0.0
            z[mask, -10 - len(PREVIOUS)] = 1.0
            loss = nn.functional.cross_entropy(net(z), y[batch], reduction="none")
            opt.zero_grad()
            ((loss * w[batch]).sum() / w[batch].sum()).backward()
            opt.step()
        with torch.no_grad():
            score = (
                nn.functional.cross_entropy(net(x[valid]), y[valid], reduction="none")
                * w[valid]
            ).sum() / w[valid].sum()
        curve.append(float(score))
        if best is None or score < best[0]:
            best = (float(score), copy.deepcopy(net.state_dict()), epoch)
        if epoch - best[2] >= 5:
            break
    net.load_state_dict(best[1])
    return {"epoch": best[2] + 1, "loss": curve}


def summarize(scores, y, w):
    p = scores.softmax(1)
    picked = p.argmax(1)
    truth = nn.functional.one_hot(y, len(ACTIONS))
    avg = lambda a: float((a * w).sum() / w.sum())
    confusion = np.zeros((len(ACTIONS), len(ACTIONS)))
    np.add.at(confusion, (y.numpy(), picked.numpy()), w.numpy())
    return {
        "accuracy": avg(picked == y),
        "log_loss": avg(nn.functional.cross_entropy(scores, y, reduction="none")),
        "brier": avg((p - truth).square().sum(1)),
        "confusion": confusion.round(3).tolist(),
        "observed": (confusion.sum(1) / float(w.sum())).tolist(),
        "predicted": ((p * w[:, None]).sum(0) / w.sum()).tolist(),
    }


def layer(layer):
    return {
        "w": layer.weight.detach().numpy().astype(float).round(7).tolist(),
        "b": layer.bias.detach().numpy().astype(float).round(7).tolist(),
    }


def coverage_weights(rows, weights, power):
    """Reduce dominance by common matchup/actor pairs. Cap the boost for rare groups."""
    if not 0 <= power <= 1:
        raise ValueError("balance must be between zero and one")
    if not power:
        return weights
    counts = Counter()
    for row in rows:
        if row[1] == "train":
            counts[row[2], row[6]] += row[11]
    # Apply the same floor as the minimum actor support used at inference.
    factors = [
        max(10, counts[row[2], row[6]]) ** -power if row[1] == "train" else 1
        for row in rows
    ]
    return weights * weights.new_tensor(factors)


def actor_scores(rows, scores, y, w):
    """Keep game support and unit-level loss visible behind pooled metrics."""
    groups = defaultdict(list)
    for i, row in enumerate(rows):
        groups[row[6]].append(i)
    loss = nn.functional.cross_entropy(scores, y, reduction="none")
    hits = scores.argmax(1) == y
    result = {}
    for actor, group in sorted(groups.items()):
        weight = w[group]
        result[actor] = {
            "games": len({rows[i][0] for i in group}),
            "weight": float(weight.sum()),
            "accuracy": float((hits[group] * weight).sum() / weight.sum()),
            "log_loss": float((loss[group] * weight).sum() / weight.sum()),
        }
    return result


def train(rows, out, *, balance=0.0):
    torch.set_num_threads(3)
    torch.manual_seed(1700)
    types = sorted(set(vocabulary().values()))
    x = encode(rows, types)
    y = torch.tensor([r[10] for r in rows])
    w = torch.tensor([r[11] for r in rows], dtype=torch.float32)
    training_weights = coverage_weights(rows, w, balance)
    races = np.array([r[2][0] for r in rows])
    folds = np.array([r[1] for r in rows])

    def subset(split, race=None):
        sel = folds == split
        if race:
            sel &= races == race
        return torch.from_numpy(np.flatnonzero(sel))

    t, v = subset("train"), subset("validation")
    base = model(x.shape[1])
    summary = {
        "balance": balance,
        "actions": ACTIONS,
        "folds": {},
        "fits": {"pooled": fit(base, x, y, training_weights, t, v, 45)},
    }
    out.mkdir(exist_ok=False, parents=True)
    stats = defaultdict(Counter)
    for i in t.tolist():
        row = rows[i]
        stats[row[6]][row[2][0]] += row[-1]
    bundle = {
        "schema": 1,
        "radius": RADIUS,
        "actions": ACTIONS,
        "previous": PREVIOUS,
        "kinds": types,
        "race": [
            RACES.index(stats[k].most_common(1)[0][0])
            if sum(stats[k].values()) >= 10
            else -1
            for k in types
        ],
        "encoder": layer(base[0]),
        "heads": [],
    }
    with torch.no_grad():
        z = base[:2](x)
    heads = {}
    for race in RACES:
        specialized = copy.deepcopy(base)
        specialized[0].requires_grad_(False)
        summary["fits"][race] = fit(
            specialized,
            x,
            y,
            training_weights,
            subset("train", race),
            subset("validation", race),
            22,
            adapt=True,
        )
        bundle["heads"].append(layer(specialized[-1]))
        heads[race] = specialized[-1]
    (out / "policy.json").write_text(
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    )
    with torch.no_grad():
        for fold in sorted(set(folds)):
            part = summary["folds"][fold] = {}
            for race in RACES:
                ix = subset(fold, race)
                if not len(ix):
                    continue
                by_race = subset("train", race)
                prior = (
                    torch.bincount(
                        y[by_race], weights=w[by_race], minlength=len(ACTIONS)
                    )
                    + 0.5
                )
                shared = base[-1](z[ix])
                scores = heads[race](z[ix])
                actual = y[ix]
                weights = w[ix]
                example_list = ix.tolist()
                ids = {rows[i][0] for i in example_list}
                cmds = {(rows[i][0], rows[i][5]) for i in example_list}
                masked = x[ix].clone()
                masked[:, -10 - len(PREVIOUS) : -10] = 0
                masked[:, -10 - len(PREVIOUS)] = 1
                no_order = heads[race](base[:2](masked))
                record = part[race] = {
                    "samples": len(ix),
                    "games": len(ids),
                    "commands": len(cmds),
                    "race_prior": summarize(
                        prior.log().expand_as(scores), actual, weights
                    ),
                    "pooled": summarize(shared, actual, weights),
                    "policy": summarize(scores, actual, weights),
                    "masked": summarize(no_order, actual, weights),
                    "matchups": {},
                }
                for mu in sorted({rows[i][2] for i in example_list}):
                    idx = torch.tensor([rows[i][2] == mu for i in example_list])
                    record["matchups"][mu] = {
                        "samples": int(idx.sum()),
                        "policy": summarize(scores[idx], actual[idx], weights[idx]),
                        "actors": actor_scores(
                            [rows[i] for i in example_list if rows[i][2] == mu],
                            scores[idx],
                            actual[idx],
                            weights[idx],
                        ),
                    }
                print(
                    fold,
                    race,
                    len(ix),
                    len(cmds),
                    *[
                        f"{record[k]['accuracy']:.3f}/{record[k]['log_loss']:.3f}"
                        for k in ("race_prior", "pooled", "policy", "masked")
                    ],
                    flush=True,
                )
    (out / "evaluation.json").write_text(json.dumps(summary, indent=1, allow_nan=False))
    (out / "splits.json").write_text(
        json.dumps({r[0]: r[1] for r in rows}, indent=1, sort_keys=True)
    )


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=Path)
    p.add_argument("samples", type=Path, nargs="+")
    p.add_argument(
        "--balance",
        type=float,
        default=0.0,
        help="inverse frequency exponent for training matchup and actor weights (0 to 1)",
    )
    a = p.parse_args()
    train(read(a.samples), a.out, balance=a.balance)
