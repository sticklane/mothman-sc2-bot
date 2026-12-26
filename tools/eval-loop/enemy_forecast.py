"""Train a player-view opponent estimator. Export numeric weights for prefix inference."""

import argparse
import copy
import json
import shutil
from collections import Counter
from pathlib import Path

import numpy as np
from enemy_labels import ARMY, UPGRADES
from enemy_vision import STEP, observations

HORIZONS = (0, 15, 30, 45, 60)
ECON = ("minerals", "gas", "workers", "extractors")
SCALE = np.array([1600.0, 600.0, 45.0, 4.0], dtype=np.float32)
UNITS = tuple(sorted(ARMY))
TECH = tuple(sorted(UPGRADES.values()))
ARMY_END = len(ECON) + len(UNITS)
N = ARMY_END + len(TECH)


def vector(features, columns):
    # Keep an explicit 'seen' feature through positive ages even at contact.
    vec = np.zeros(len(columns), dtype=np.float32)
    for k, value in features.items():
        if k in columns:
            vec[columns[k]] = value
    return np.log1p(vec)


def target(row):
    return (
        [row[k] for k in ECON]
        + [row["army"].get(k, 0) for k in UNITS]
        + [int(k in row["upgrades"]) for k in TECH]
    )


def examples(game, columns):
    targets = {int(k): target(v) for k, v in game["targets"].items()}
    for tick, features in game["features"]:
        future = [targets.get(tick + i * STEP) for i in range(len(HORIZONS))]
        if any(future):
            yield (
                vector(features, columns),
                [t or [0] * N for t in future],
                [t is not None for t in future],
            )


def load(path):
    seen, keys, counts, opponents = set(), Counter(), Counter(), {}
    for line in path.open():
        game = json.loads(line)
        split = game["split"]
        if game["sha"] in seen:
            raise ValueError("replay present more than once")
        seen.add(game["sha"])
        counts[split] += 1
        opponents.setdefault(split, set()).add(game["opponent"].casefold())
        if split == "train":
            for _, f in game["features"]:
                keys.update(f.keys())
    columns = {k: i for i, k in enumerate(sorted(keys))}
    data = {}
    for line in path.open():
        game = json.loads(line)
        arrays = list(examples(game, columns))
        if not arrays:
            continue
        arrays = tuple(
            np.asarray(z, dtype=np.float32) for z in zip(*arrays, strict=True)
        )
        data.setdefault(game["split"], []).append(arrays)
    batches = {
        k: tuple(np.concatenate(a) for a in zip(*v, strict=True))
        for k, v in data.items()
    }
    info = {
        "games": counts,
        "opponents": {k: len(v) for k, v in opponents.items()},
        "test_opponents_also_in_training": len(opponents["train"] & opponents["test"]),
    }
    return columns, batches, info


def train(data, selected, epochs, seed):
    import torch
    from torch import nn
    from torch.nn import functional as F

    torch.manual_seed(seed)
    scale = torch.as_tensor(SCALE)
    model = nn.Sequential(
        nn.Linear(len(selected), 192),
        nn.ReLU(),
        nn.Dropout(0.12),
        nn.Linear(192, 128),
        nn.ReLU(),
        nn.Linear(128, len(HORIZONS) * N),
    )
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.002)

    def tensors(key):
        x, y, m = data[key]
        return (
            torch.from_numpy(x[:, selected].copy()),
            torch.from_numpy(y),
            torch.from_numpy(m),
        )

    x, y, mask = tensors("train")
    val = tensors("validation")

    def loss(x, y, mask):
        raw = model(x).reshape(len(x), len(HORIZONS), N)
        economy = (F.softplus(raw[:, :, :4]) - y[:, :, :4] / scale).abs().mean(dim=2)
        # Log counts preserve rare casters alongside large groups of cheap units.
        army = F.smooth_l1_loss(
            F.softplus(raw[:, :, 4:ARMY_END]),
            y[:, :, 4:ARMY_END].log1p(),
            reduction="none",
        ).sum(dim=2)
        research = F.binary_cross_entropy_with_logits(
            raw[:, :, ARMY_END:], y[:, :, ARMY_END:], reduction="none"
        ).sum(dim=2)
        return ((economy + army / 20 + research / 60) * mask).sum() / mask.sum()

    history = []
    for epoch in range(epochs):
        model.train()
        for batch in torch.randperm(len(x)).split(768):
            optimizer.zero_grad()
            value = loss(x[batch], y[batch], mask[batch])
            value.backward()
            optimizer.step()
        model.eval()
        with torch.no_grad():
            score = float(loss(*val))
        if not history or score < min(history):
            best = copy.deepcopy(model)
        history.append(score)
        print(
            f"{len(selected)} features, epoch {epoch + 1}, validation loss {score:.5f}",
            flush=True,
        )
    return best, history


def export(model, columns, path):
    weights = {
        "columns": list(columns),
        "units": UNITS,
        "upgrades": TECH,
        "horizons": HORIZONS,
    }
    for i, layer in enumerate((model[0], model[3], model[5])):
        weights[f"w{i}"] = layer.weight.detach().numpy()
        weights[f"b{i}"] = layer.bias.detach().numpy()
    np.savez_compressed(path, **weights)


def forward(weights, x):
    for i in range(3):
        x = x @ weights[f"w{i}"].T + weights[f"b{i}"]
        if i < 2:
            x = np.maximum(x, 0)
    out = x.reshape(len(x), len(HORIZONS), N)
    out[:, :, :4] = np.logaddexp(0, out[:, :, :4]) * SCALE
    # expm1(softplus(logit)) = exp(logit)
    out[:, :, 4:ARMY_END] = np.exp(np.clip(out[:, :, 4:ARMY_END], -40, 6))
    out[:, :, ARMY_END:] = 1 / (1 + np.exp(-np.clip(out[:, :, ARMY_END:], -40, 40)))
    return out


def restore(path):
    with np.load(path, allow_pickle=False) as archive:
        weights = dict(archive)
    for key, expected in (("units", UNITS), ("upgrades", TECH), ("horizons", HORIZONS)):
        if tuple(weights[key]) != expected:
            raise ValueError("forecast schema mismatch")
    return weights


def predict(weights, features):
    """One causal feature record in, five forecasts out. No replay path needed."""
    columns = {name: i for i, name in enumerate(weights["columns"])}
    forecast = forward(weights, vector(features, columns)[None, :])[0]
    return {
        h: {
            **dict(zip(ECON, map(float, r[:4]), strict=True)),
            "army": dict(zip(UNITS, map(float, r[4:ARMY_END]), strict=True)),
            "upgrades": dict(zip(TECH, map(float, r[ARMY_END:]), strict=True)),
        }
        for h, r in zip(HORIZONS, forecast, strict=True)
    }


def scores(y, p, mask):
    metrics = {}
    for i, h in enumerate(HORIZONS):
        valid = mask[:, i].astype(bool)
        a, b = y[valid, i], p[valid, i]
        if not len(a):
            continue
        row = dict(
            zip(ECON, map(float, np.abs(a[:, :4] - b[:, :4]).mean(axis=0)), strict=True)
        )
        army = np.abs(a[:, 4:ARMY_END] - b[:, 4:ARMY_END]).sum(axis=1)
        actual, guess = a[:, ARMY_END:], b[:, ARMY_END:]
        hits = float((actual * (guess >= 0.5)).sum())
        row.update(
            n=len(a),
            army=float(army.mean()),
            upgrade_brier=float(np.square(actual - guess).mean()),
            upgrade_f1=2 * hits / max(1, float(actual.sum() + (guess >= 0.5).sum())),
        )
        metrics[h] = row
    return metrics


def combine(base, spatial, choose):
    """Export both hidden stacks as one network, routing entire output families."""
    result = dict(spatial)
    cols = list(spatial["columns"])
    order = [cols.index(k) for k in base["columns"]]
    aligned = np.zeros((len(base["b0"]), len(cols)), dtype=np.float32)
    aligned[:, order] = base["w0"]
    result["w0"] = np.vstack([aligned, spatial["w0"]])
    for key in ("b0", "b1"):
        result[key] = np.concatenate([base[key], spatial[key]])
    a, b = base["w1"], spatial["w1"]
    result["w1"] = np.zeros((len(a) + len(b), len(result["b0"])), dtype=np.float32)
    result["w1"][: len(a), : a.shape[1]] = a
    result["w1"][len(a) :, a.shape[1] :] = b
    groups = [*ECON, *(["army"] * len(UNITS)), *(["upgrade_brier"] * len(TECH))]
    use = np.tile([choose[k] for k in groups], len(HORIZONS))
    result["w2"] = np.hstack([base["w2"] * ~use[:, None], spatial["w2"] * use[:, None]])
    result["b2"] = np.where(use, spatial["b2"], base["b2"])
    return result


def choose_heads(args):
    models = [restore(path / "vision.npz") for path in (args.base, args.spatial)]
    columns = {name: i for i, name in enumerate(models[1]["columns"])}
    with args.input.open() as stream:
        rows = [
            row
            for g in map(json.loads, stream)
            if g["split"] == "validation"
            for row in examples(g, columns)
        ]
    x, y, mask = (np.asarray(a, dtype=np.float32) for a in zip(*rows, strict=True))
    errors = []
    for model in models:
        p = forward(model, x[:, [columns[k] for k in model["columns"]]])
        results = scores(y, p, mask).values()
        errors.append(
            {
                k: sum(r[k] * r["n"] for r in results) / sum(r["n"] for r in results)
                for k in (*ECON, "army", "upgrade_brier")
            }
        )
    choose = {k: errors[1][k] < v for k, v in errors[0].items()}
    args.output.mkdir(exist_ok=True, parents=True)
    np.savez_compressed(args.output / "vision.npz", **combine(*models, choose))
    shutil.copyfile(args.base / "own.npz", args.output / "own.npz")
    evidence = {
        "count_errors": errors[0],
        "spatial_errors": errors[1],
        "use_spatial": choose,
    }
    (args.output / "selection.json").write_text(json.dumps(evidence, indent=2) + "\n")


def fit(args):
    import torch

    if args.fast:
        # On hosts with BF16 matrix support this avoids the generic CPU BLAS.
        # Inputs, loss calculation, parameters and exported weights stay FP32.
        torch.set_float32_matmul_precision("medium")
    columns, data, report = load(args.input)
    report.update(fast=args.fast, seed=args.seed)
    print(report, flush=True)
    args.output.mkdir(exist_ok=True, parents=True)
    for mode in ("vision", "own"):
        keys = [
            k
            for k in columns
            if (
                mode == "vision"
                or k == "seconds"
                or k.startswith(("own/", "building/"))
            )
            and not (args.without_location and k.startswith(("workers/", "workers15/")))
        ]
        selected = [columns[k] for k in keys]
        model, curve = train(data, selected, args.epochs, args.seed)
        dest = args.output / (mode + ".npz")
        export(model, keys, dest)
        weights = restore(dest)
        report[mode] = {"curve": curve}
        for split in ("validation", "test"):
            x, y, mask = data[split]
            report[mode][split] = scores(y, forward(weights, x[:, selected]), mask)
        (args.output / "metrics.json").write_text(json.dumps(report, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    fit_args = sub.add_parser("train")
    fit_args.add_argument("input", type=Path)
    fit_args.add_argument("output", type=Path)
    fit_args.add_argument("--epochs", type=int, default=18)
    fit_args.add_argument("--seed", type=int, default=7331)
    fit_args.add_argument("--fast", action="store_true")
    fit_args.add_argument("--without-location", action="store_true")
    select_args = sub.add_parser(
        "select", help="Choose each output family on the same validation games"
    )
    for key in ("input", "base", "spatial", "output"):
        select_args.add_argument(key, type=Path)
    run = sub.add_parser("predict")
    run.add_argument("weights", type=Path)
    run.add_argument("view", type=Path, help="one capture .json.gz")
    run.add_argument("seconds", type=int, help="15-second sample boundary")
    args = parser.parse_args()
    if args.cmd == "select":
        choose_heads(args)
        return
    if args.cmd == "train":
        fit(args)
        return
    import gzip

    with gzip.open(args.view) as stream:
        frames = json.load(stream)["frames"]
    stop = round(args.seconds * 22.4)
    features = next((x for tick, x in observations(frames) if tick == stop), None)
    if features is None:
        parser.error("no observation at this 15-second boundary")
    print(json.dumps(predict(restore(args.weights), features), indent=2))


if __name__ == "__main__":
    main()
