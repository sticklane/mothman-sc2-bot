"""Estimate direct attack probability and rank local enemy types given a direct attack."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from map_orders import AIRBORNE
from motion_advisor import binary_scores
from native_opening import sha256
from play_review import save
from target_context import FIXED, FRESH, RADIUS, catalog, mine


def fields(row):
    return [row[k] for k in ("matchup", "actor", "previous")]


def encode(rows, vocab, geometry, history):
    import torch

    slots = max(len(r["options"]) for r in rows)
    index = {(i, x): k for k, (i, x) in enumerate(vocab)}
    width = len(index) + (9 if geometry else 2) + int(history)
    X = torch.zeros(len(rows), slots, width)
    mask = torch.zeros(len(rows), slots, dtype=torch.bool)
    indices = []
    features = []
    for i, r in enumerate(rows):
        size = r["size"]
        for j, (name, distance, support, count) in enumerate(r["options"]):
            for field, value in enumerate([*fields(r), name]):
                if (col := index.get((field, value))) is not None:
                    indices.append((i, j, col))
            values = [name in FIXED, name in AIRBORNE]
            if geometry:
                values.extend(
                    [
                        math.log1p(size) / 4,
                        math.log1p(count) / 4,
                        distance / RADIUS,
                        support / size,
                        math.log1p(support) / 4,
                        support > 0,
                        support == size,
                    ]
                )
            if history:
                values.append(r["prior_target"] == name)
            features.append((i, j, values))
    if indices:
        X[tuple(zip(*indices))] = 1
    ii, jj, values = zip(*features)
    mask[ii, jj] = True
    X[ii, jj, len(index) :] = torch.tensor(values, dtype=torch.float32)
    return X, mask


def network(width):
    from torch import nn

    class Options(nn.Module):
        def __init__(self):
            super().__init__()
            self.local = nn.Sequential(nn.Linear(width, 32), nn.ReLU(), nn.Dropout(0.2))
            self.direct = nn.Linear(32, 1)
            self.rank = nn.Linear(32, 1)

        def forward(self, x, valid):
            h = self.local(x).masked_fill(~valid.unsqueeze(-1), 0)
            pooled = h.max(dim=1).values
            return self.direct(pooled).squeeze(-1), self.rank(h).squeeze(
                -1
            ).masked_fill(~valid, -math.inf)

    return Options()


def truth(r):
    return next((i for i, o in enumerate(r["options"]) if o[0] == r["choice"]), -1)


def fit(rows, geometry, history=False):
    import torch
    from torch.nn import functional as f

    if not rows or any(r["split"] != "train" for r in rows):
        raise ValueError("training replays only")
    vocab = sorted(
        {(i, v) for r in rows for i, v in enumerate(fields(r))}
        | {(3, o[0]) for r in rows for o in r["options"]}
    )
    x, mask = encode(rows, vocab, geometry, history)
    y = torch.tensor([float(r["choice"] != "point") for r in rows])
    z = torch.tensor([truth(r) if len(r["options"]) >= 2 else -1 for r in rows])
    torch.manual_seed(42)
    net = network(x.shape[-1])
    opt = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(12):
        for idx in torch.randperm(len(y)).split(256):
            width = int(mask[idx].sum(dim=1).max())
            direct, rank = net(x[idx, :width], mask[idx, :width])
            loss = f.binary_cross_entropy_with_logits(direct, y[idx])
            # A direct click outside the observed set still trains the direct
            # head. It supplies no label for which of the alternatives to pick.
            eligible = z[idx] >= 0
            if eligible.any():
                loss = loss + f.cross_entropy(rank[eligible], z[idx][eligible])
            opt.zero_grad()
            loss.backward()
            opt.step()
    return {
        "history": history,
        "geometry": geometry,
        "vocab": vocab,
        "weights": {k: v.tolist() for k, v in net.state_dict().items()},
    }


def predict(model, rows):
    import torch

    x, mask = encode(rows, model["vocab"], model["geometry"], model["history"])
    net = network(x.shape[-1])
    net.load_state_dict({k: torch.tensor(v) for k, v in model["weights"].items()})
    net.eval()
    with torch.no_grad():
        direct, scores = net(x, mask)
        return [
            {
                "direct": p,
                "target": dict(
                    zip(
                        (o[0] for o in r["options"]),
                        v[: len(r["options"])],
                        strict=True,
                    )
                ),
            }
            for r, p, v in zip(
                rows,
                direct.sigmoid().tolist(),
                scores.softmax(-1).tolist(),
                strict=True,
            )
        ]


def recommend(row, model, *, immediate=False):
    """Rank types with estimated support. This is an offline review cue."""
    eligible = [o[0] for o in row["options"] if not immediate or o[2] > 0]
    return min(eligible, key=lambda n: (-row[model]["target"][n], n), default=None)


def disagreements(rows):
    """Group comparable direct orders. Require an alternative with an estimated shot."""
    pairs = defaultdict(list)
    for r in rows:
        if truth(r) < 0 or len(r["options"]) < 2:
            continue
        candidate = recommend(r, "history", immediate=True)
        if candidate and candidate != r["choice"]:
            pairs[(r["matchup"], r["actor"], r["choice"], candidate)].append(r)
    return [
        {
            "matchup": mu,
            "actor": actor,
            "actual": actual,
            "alternative": suggested,
            "orders": len(cases),
            "games": len({r["replay"] for r in cases}),
            "example": [cases[0]["replay"], cases[0]["tick"]],
        }
        for (mu, actor, actual, suggested), cases in sorted(
            pairs.items(), key=lambda kv: -len(kv[1])
        )
    ]


def summarize(rows):
    direct = [r for r in rows if r["choice"] != "point"]
    found = [r for r in direct if truth(r) >= 0]
    mixed = [r for r in found if len(r["options"]) >= 2]

    def correct(key):
        return sum(
            min(r["options"], key=lambda o: key(r, o))[0] == r["choice"] for r in mixed
        )

    result = {
        "attacks": len(rows),
        "games": len({r["replay"] for r in rows}),
        "direct": len(direct),
        "represented": len(found),
        "ranked": len(mixed),
        "ranked_games": len({r["replay"] for r in mixed}),
        "nearest": correct(lambda _, o: (o[1], o[0])),
        "support": correct(lambda _, o: (-o[2], o[1], o[0])),
    }
    # Multiple clicks on the same structure can dominate per-order accuracy.
    result["repeat_or_support"] = correct(
        lambda r, o: (o[0] != r["prior_target"], -o[2], o[1], o[0])
    )
    first = {}
    for r in sorted(mixed, key=lambda r: r["tick"]):
        first.setdefault(r["replay"], r)
    for model in ("types", "geometry", "history"):
        outcomes = defaultdict(list)
        for r in mixed:
            outcomes[r["replay"]].append(recommend(r, model) == r["choice"])
        result[model] = {
            "correct": sum(sum(v) for v in outcomes.values()),
            "first_per_game": sum(
                recommend(r, model) == r["choice"] for r in first.values()
            ),
            "mean_game_accuracy": sum(sum(v) / len(v) for v in outcomes.values())
            / len(outcomes)
            if outcomes
            else None,
            "binary": binary_scores(
                [(r[model]["direct"], r["choice"] != "point") for r in rows]
            ),
            "log_loss": -sum(
                math.log(max(r[model]["target"][r["choice"]], 1.0e-12)) for r in mixed
            )
            / len(mixed)
            if mixed
            else None,
        }
    return result


def assess(rows, models):
    if not rows or any(r["split"] not in ("validation", "drill") for r in rows):
        raise ValueError("expected evaluation samples")
    if set(models["train_games"]).intersection(r["replay"] for r in rows):
        raise ValueError("training replay in evaluation")
    for name, model in models["networks"].items():
        for row, pred in zip(rows, predict(model, rows), strict=True):
            row[name] = pred
    groups = defaultdict(list)
    for r in rows:
        groups["all"].append(r)
        groups[r["matchup"]].append(r)
        if r["prior_target"] is None:
            groups["no_prior_target"].append(r)
        else:
            groups["prior_target"].append(r)
        if r["previous"] == "unknown":
            groups["no_recent_command"].append(r)
        if r["previous"] == "blink":
            groups["after_blink"].append(r)
        if r["age"] <= FRESH:
            groups["fresh"].append(r)
        if sum(o[2] > 0 for o in r["options"]) >= 2:
            groups["multiple_in_range"].append(r)
    return {k: summarize(v) for k, v in groups.items()}


def train(path, out):
    import torch

    torch.set_num_threads(3)
    with gzip.open(path) as f:
        rows = list(map(json.loads, f))
    training = [r for r in rows if r["split"] == "train"]
    valid = [r for r in rows if r["split"] == "validation"]
    models = {
        "train_games": sorted({r["replay"] for r in training}),
        "networks": {
            "types": fit(training, False),
            "geometry": fit(training, True),
            "history": fit(training, True, True),
        },
    }
    scores = assess(valid, models)
    save(out / "targets.json", json.dumps(models))
    report = {
        "source_sha256": sha256(path),
        "model_sha256": sha256(out / "targets.json"),
        "train_attacks": len(training),
        "train_games": len(models["train_games"]),
        "scores": scores,
    }
    save(out / "validation.json", json.dumps(report, indent=2))
    with gzip.open(out / "validation.gz", "wt") as f:
        for row in valid:
            print(json.dumps(row), file=f)
    print(len(training), len(valid))


def supported(row, types):
    return set(types) <= {o[0] for o in row["options"] if o[2] > 0}


def evidence(source, rows, types):
    """Show what pros actually did when both types appeared within reach."""
    contexts = {(r["matchup"], r["actor"]) for r in rows if supported(r, types)}
    games = defaultdict(set)
    choices = defaultdict(Counter)
    for r in source:
        key = (r["matchup"], r["actor"])
        if key in contexts and supported(r, types):
            k = (*key, r["split"])
            games[k].add(r["replay"])
            choices[k][r["choice"]] += 1
    return [
        {
            "matchup": mu,
            "actor": actor,
            "split": split,
            "games": len(games[mu, actor, split]),
            "choices": choices[mu, actor, split],
        }
        for mu, actor in sorted(contexts)
        for split in ("train", "validation")
    ]


def contrast(inputs, rows, arms, types):
    """Compare observed preferences under each controller, retaining mismatches."""
    from league_practice import comparable

    groups = defaultdict(dict)
    by_game = defaultdict(list)
    a, b = types
    if a == b or arms[0] == arms[1]:
        raise ValueError("distinct types and controllers required")
    for r in rows:
        if r["choice"] in types and supported(r, types):
            by_game[r["replay"]].append(r)
    for digest, meta in inputs.items():
        if meta["bot"] not in arms:
            continue
        (run,) = json.loads(Path(meta["path"]).read_bytes())["scenarios"]
        pair = groups[(run["id"], run["duel_seed"])]
        if meta["bot"] in pair:
            raise ValueError("duplicate controller for scenario and seed")
        pair[meta["bot"]] = digest, run
    if not groups:
        raise ValueError("no matching controllers")
    result = []
    for (scenario, seed), pair in groups.items():
        status = (
            comparable(*(pair[n][1] for n in arms)) if len(pair) == 2 else "missing arm"
        )
        item = {"scenario": scenario, "seed": seed, "status": status}
        for n, (digest, _) in pair.items():
            orders = sorted(by_game[digest], key=lambda r: r["tick"])
            item[n] = {
                "replay": digest,
                "orders": len(orders),
                "chosen": sum(r["choice"] == b for r in orders),
                "suggested": sum(
                    recommend(r, "history", immediate=True) == b for r in orders
                ),
                "first": recommend(orders[0], "history", immediate=True)
                if orders
                else None,
            }
        if status == "paired":
            item["trade_change"] = (
                inputs[pair[arms[1]][0]]["trade"] - inputs[pair[arms[0]][0]]["trade"]
            )
        result.append(item)
    return {"controllers": arms, "types": types, "pairs": result}


def review(folder, paths, out, comparison=None):
    import torch
    from target_context import drill

    torch.set_num_threads(3)
    weights = folder / "targets.json"
    report = json.loads((folder / "validation.json").read_bytes())
    if sha256(weights) != report["model_sha256"]:
        raise ValueError("model differs from validation")
    models = json.loads(weights.read_bytes())
    inputs = {}
    rows = []
    for path in paths:
        digest, meta, cases = drill(path)
        if digest in inputs:
            raise ValueError("duplicate replay")
        inputs[digest] = meta
        rows.extend(cases)
    if set(inputs).intersection(models["train_games"]):
        raise ValueError("training replay in drills")
    scores = assess(rows, models)
    result = None
    if comparison:
        result = contrast(inputs, rows, comparison[:2], comparison[2:])
        source = folder / "groups.gz"
        if sha256(source) != report["source_sha256"]:
            raise ValueError("source differs from validation")
        paired = {
            p[n]["replay"]
            for p in result["pairs"]
            if p["status"] == "paired"
            for n in comparison[:2]
        }
        with gzip.open(source) as f:
            result["pro_evidence"] = evidence(
                map(json.loads, f),
                (r for r in rows if r["replay"] in paired),
                comparison[2:],
            )
    save(
        out,
        json.dumps(
            {
                "model_sha256": report["model_sha256"],
                "scores": scores,
                "games": inputs,
                "orders": rows,
                "review": disagreements(rows),
                "comparison": result,
            }
        ),
    )
    print(len(inputs), len(rows))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="mode", required=True)
    t = sub.add_parser("train")
    t.add_argument("runtime", type=Path)
    t.add_argument("data", type=Path, help="ResponseData data.pb from a captured duel")
    t.add_argument("folder", type=Path)
    r = sub.add_parser("review")
    r.add_argument("folder", type=Path)
    r.add_argument("out", type=Path)
    r.add_argument(
        "--compare", nargs=4, metavar=("CONTROL", "TRIAL", "FROM_TYPE", "TO_TYPE")
    )
    r.add_argument("duels", nargs="+", type=Path)
    args = p.parse_args()
    if args.mode == "review":
        review(args.folder, args.duels, args.out, args.compare)
    else:
        args.folder.mkdir(parents=True, exist_ok=False)
        path = args.folder / "groups.gz"
        counts = mine(args.runtime, catalog(args.data)[1], path)
        save(
            args.folder / "coverage.json",
            json.dumps({"data_sha256": sha256(args.data), "counts": counts}, indent=2),
        )
        train(path, args.folder)


if __name__ == "__main__":
    main()
