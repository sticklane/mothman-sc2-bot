"""Train a time-aware sequence ensemble and compare to the installed film forecast."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path

import numpy as np
import torch
from film_triage import MODEL
from sequence_advisor import LABELS, LENGTH, examples, features, partitions, predict
from torch import nn

SEEDS = (17, 42)
EPOCHS = 12


def design(rows, vocab):
    data = []
    for context, steps, _, _, tick in rows:
        raw = features(context, steps, vocab, LENGTH, timing=True)
        ages = [step[-1] * 240 for step in reversed(steps)]
        gaps = np.diff(ages, prepend=0)
        extra = [np.log1p(v) / np.log(241) for v in (*ages, *gaps)]
        extra += [0.0] * (LENGTH * 2 - len(extra))
        elapsed = tick / (22.4 * 60)
        extra += [min(elapsed / 30, 2), np.log1p(elapsed) / 4]
        for span in (2, 8, 32, 96):
            recent = [s for s in steps[:-1] if s[-1] * 240 <= span]
            extra += [sum(s[k] for s in recent) / LENGTH for k in range(5)]
            extra += [sum(s[6] * s[5] for s in recent) / LENGTH]
        data.append(raw + extra)
    return torch.tensor(data, dtype=torch.float32)


def net_for(width):
    return nn.Sequential(
        nn.Linear(width, 128),
        nn.LayerNorm(128),
        nn.GELU(),
        nn.Dropout(0.18),
        nn.Linear(128, 64),
        nn.GELU(),
        nn.Dropout(0.15),
        nn.Linear(64, len(LABELS)),
    )


def train(x, y, seed):
    torch.manual_seed(seed)
    net = net_for(x.size(1))
    opt = torch.optim.AdamW(net.parameters(), lr=0.002, weight_decay=0.01)
    for epoch in range(EPOCHS):
        opt.param_groups[0]["lr"] = 0.002 * (1 - epoch / EPOCHS) + 0.0002
        for idx in torch.randperm(len(y)).split(512):
            opt.zero_grad(set_to_none=True)
            nn.functional.cross_entropy(net(x[idx]), y[idx]).backward()
            opt.step()
    return net.eval()


@torch.no_grad()
def ensemble(nets, x, temperature):
    return torch.stack([(net(x) / temperature).softmax(1) for net in nets]).mean(0)


def losses(p, y):
    return -p[torch.arange(len(y)), y].clamp_min(1e-8).log()


def measures(p, y):
    changed = p[:, 2:].sum(1)
    return {
        "correct": (p.argmax(1) == y).sum().item(),
        "log_loss": losses(p, y).mean().item(),
        "multiclass_brier": (p - nn.functional.one_hot(y, len(LABELS)))
        .square()
        .sum(1)
        .mean()
        .item(),
        "changed_brier": (changed - (y >= 2).float()).square().mean().item(),
        "by_label_correct": {
            label: [(p.argmax(1)[y == i] == i).sum().item(), (y == i).sum().item()]
            for i, label in enumerate(LABELS)
        },
    }


def intervals(candidate, baseline, y, replay):
    changes = torch.stack(
        [
            (candidate.argmax(1) == y).float() - (baseline.argmax(1) == y).float(),
            losses(baseline, y) - losses(candidate, y),
        ],
        1,
    ).numpy()
    ids = np.unique(replay, return_inverse=True)[1]
    sums = np.zeros((ids.max() + 1, 2))
    np.add.at(sums, ids, changes)
    counts = np.bincount(ids)
    sample = np.random.default_rng(563).integers(0, len(sums), (5000, len(sums)))
    effects = sums[sample].sum(1) / counts[sample].sum(1)[:, None]
    return dict(
        zip(
            ("accuracy", "log_loss"),
            np.quantile(effects, [0.025, 0.975], axis=0).T.tolist(),
        )
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("corpus", type=Path)
    parser.add_argument("--installed", type=Path, default=MODEL)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--checkpoint", type=Path)
    args = parser.parse_args()
    args.output.mkdir()
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    with gzip.open(args.corpus) as stream:
        train_games, validation_games = partitions(json.load(stream))
    train_rows = list(examples(train_games))
    validate_rows = list(examples(validation_games))
    vocab = {
        pair: i
        for i, pair in enumerate(
            sorted({pair for row in train_rows for pair in enumerate(row[0])})
        )
    }
    tr_x, val_x = design(train_rows, vocab), design(validate_rows, vocab)
    tr_y, val_y = (
        torch.tensor([LABELS.index(row[2]) for row in rows])
        for rows in (train_rows, validate_rows)
    )
    # Equal blend, raw neural probabilities and architecture fixed before scoring.
    temperature = 1.0
    if args.checkpoint:
        checkpoint = torch.load(args.checkpoint, weights_only=True)
        if checkpoint["vocab"] != vocab or tuple(checkpoint["labels"]) != LABELS:
            raise ValueError("incompatible checkpoint")
        nets = [net_for(tr_x.size(1)).eval() for _ in SEEDS]
        for net, weights in zip(nets, checkpoint["weights"], strict=True):
            net.load_state_dict(weights)
    else:
        nets = [train(tr_x, tr_y, seed) for seed in SEEDS]
    raw = args.installed.read_bytes()
    installed = json.loads(raw)
    if tuple(installed.get("labels", LABELS)) != LABELS:
        raise ValueError("incompatible baseline")
    networks = (
        installed["networks"]
        if "networks" in installed
        else installed["models"]["timing"]
    )
    baseline = torch.stack([predict(model, validate_rows) for model in networks]).mean(
        0
    )
    candidate = ensemble(nets, val_x, temperature)
    blend = (candidate + baseline) / 2
    reports = {
        name: measures(p, val_y)
        for name, p in [
            ("installed", baseline),
            ("candidate", candidate),
            ("equal_blend", blend),
        ]
    }
    replay = [row[3] for row in validate_rows]
    for name, p in [("candidate", candidate), ("equal_blend", blend)]:
        reports[name]["paired_95_pct_replay_bootstrap_improvement"] = intervals(
            p, baseline, val_y, replay
        )
    report = {
        "train_games": len({g["digest"] for g in train_games}),
        "validation_games": len(set(replay)),
        "train_orders": len(train_rows),
        "validation_orders": len(replay),
        "temperature": temperature,
        "installed_file": str(args.installed),
        "installed_sha256": hashlib.sha256(raw).hexdigest(),
        "results": reports,
    }
    (args.output / "metrics.json").write_text(json.dumps(report, indent=2) + "\n")
    torch.save(
        {
            "vocab": vocab,
            "temperature": temperature,
            "labels": LABELS,
            "weights": [net.state_dict() for net in nets],
        },
        args.output / "candidate.pt",
    )


if __name__ == "__main__":
    main()
