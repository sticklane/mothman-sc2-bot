"""Train on pro replays only. Evaluate frozen next-order and arrival heads on drills."""

import argparse
import json
from pathlib import Path

from map_orders import read_jobs
from play_review import save


def examples(runtime):
    for split, digest, rows in read_jobs(runtime, None, with_motion=True):
        for row, motion in rows:
            mu, name, _, _, _, _, _, previous, goal, nearby, y = row
            if "arrival" in y or "order" in y:
                yield (
                    split,
                    digest,
                    (mu, name, previous, goal, nearby, y["location"]),
                    motion,
                    y.get("order"),
                    y.get("arrival"),
                )


def drill_rows(games):
    seen = set()
    for game in games:
        digest = game["replay"]
        if digest in seen:
            raise ValueError("duplicate duel replay")
        seen.add(digest)
        for row in game["samples"]:
            context = (
                game["matchup"],
                row["unit"],
                row["previous"],
                row["prior_goal"],
                row["nearby"],
                row["zone"],
            )
            yield (
                "drill",
                digest,
                context,
                row["motion"],
                row["actual"],
                row["spatial"].get("arrival", {}).get("actual"),
            )


def encode(rows, vocabulary):
    import torch

    # Expand each categorical field independently. Unknown fields have all zeros.
    if not rows:
        raise ValueError("no samples to encode")
    x = torch.zeros((len(rows), len(vocabulary) + 9))
    columns = {(i, v): k for k, (i, v) in enumerate(vocabulary)}
    ri, ci = [], []
    for j, (_, _, context, *_) in enumerate(rows):
        for i, value in enumerate(context):
            col = columns.get((i, value))
            if col is not None:
                ri.append(j)
                ci.append(col)
    x[ri, ci] = 1
    x[:, -9:] = torch.tensor([r[3] for r in rows]) * torch.tensor(
        [2, 4, 1, 4, 4, 1, 2, 2, 10]
    )
    return x


def fit(train):
    import torch
    from torch import nn

    torch.manual_seed(42)
    vocab = sorted({(i, v) for r in train for i, v in enumerate(r[2])}, key=str)
    x = encode(train, vocab)
    labels = [sorted({r[i] for r in train if r[i] is not None}) for i in (4, 5)]
    y = torch.tensor(
        [
            [
                classes.index(v) if v is not None else -100
                for v, classes in zip(r[4:], labels, strict=True)
            ]
            for r in train
        ]
    )
    sizes = list(map(len, labels))
    net = nn.Sequential(nn.Linear(x.size(1), 64), nn.ReLU(), nn.Linear(64, sum(sizes)))
    opt = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(10):
        for batch in torch.randperm(len(x)).split(1024):
            heads = net(x[batch]).split(sizes, dim=1)
            loss = sum(
                nn.functional.cross_entropy(h, y[batch, i], reduction="sum")
                / max(1, int((y[batch, i] != -100).sum()))
                for i, h in enumerate(heads)
            )
            opt.zero_grad()
            loss.backward()
            opt.step()
    return {
        "vocabulary": vocab,
        "labels": labels,
        "weights": {k: v.tolist() for k, v in net.state_dict().items()},
    }


def predict(model, rows):
    import torch
    from torch.nn.functional import linear

    x = encode(rows, model["vocabulary"])
    w = {k: torch.tensor(v) for k, v in model["weights"].items()}
    h = linear(x, w["0.weight"], w["0.bias"]).relu()
    logits = linear(h, w["2.weight"], w["2.bias"])
    heads = logits.split(list(map(len, model["labels"])), dim=1)
    return list(
        zip(
            *[
                [classes[i] for i in head.argmax(1).tolist()]
                for classes, head in zip(model["labels"], heads, strict=True)
            ],
            strict=True,
        )
    )


def metrics(rows, predictions):
    result = {}
    for i, task in enumerate(("order", "arrival")):
        cases = [
            (r[2][-1], r[4 + i], pred[i])
            for r, pred in zip(rows, predictions, strict=True)
            if r[4 + i] is not None
        ]
        stats = {"samples": len(cases), "correct": sum(y == p for _, y, p in cases)}
        if task == "arrival":
            stats.update(
                same_zone=sum(z == y for z, y, _ in cases),
                crossed=sum(z != y for z, y, _ in cases),
                crossed_correct=sum(z != y and p == y for z, y, p in cases),
                false_crossings=sum(z == y and p != z for z, y, p in cases),
            )
        result[task] = stats
    return result


def split_pro(rows):
    train, valid = [], []
    for row in rows:
        if row[0] == "train":
            train.append(row)
        elif row[0] == "validation":
            valid.append(row)
        else:
            raise ValueError("only pro splits are eligible")
    if {r[1] for r in train} & {r[1] for r in valid}:
        raise ValueError("replay overlaps training")
    if not train or not valid:
        raise ValueError("missing pro split")
    return train, valid


def evaluate_drills(model, games, out):
    rows = list(drill_rows(games))
    if set(model["train_games"]) & {g["replay"] for g in games}:
        raise ValueError("drill overlaps training")
    predictions = predict(model, rows)
    cases = [s for g in games for s in g["samples"]]
    supported = []
    review = []
    for row, case, (order, arrival) in zip(rows, cases, predictions, strict=True):
        known = case["spatial"].get("arrival", {}).get("forecast")
        supported.append(
            (*row[:4], row[4] if case["forecast"] else None, row[5] if known else None)
        )
        review.append(
            {
                "replay": row[1],
                "tick": case["tick"],
                "tag": case["tag"],
                "unit": case["unit"],
                "zone": case["zone"],
                "predicted_order": order,
                "actual_order": row[4],
                "predicted_arrival": arrival,
                "actual_arrival": row[5],
            }
        )
    save(out / "predictions.json", json.dumps(review))
    by_matchup = {}
    for mu in sorted({row[2][0] for row in rows}):
        indices = [i for i, row in enumerate(rows) if row[2][0] == mu]
        by_matchup[mu] = metrics(
            [rows[i] for i in indices], [predictions[i] for i in indices]
        )
    return {
        "games": len(games),
        "drills": metrics(rows, predictions),
        "matched": metrics(supported, predictions),
        "by_matchup": by_matchup,
    }


def run(runtime, out, drills, frozen=None):
    import torch
    from native_opening import sha256

    out.mkdir(parents=True, exist_ok=True)
    torch.set_num_threads(3)
    result = {}
    if frozen:
        model = json.loads(frozen.read_bytes())
    else:
        train, valid = split_pro(examples(runtime))
        model = fit(train)
        model["train_games"] = sorted({r[1] for r in train})
        frozen = out / "motion.json"
        save(frozen, json.dumps(model))
        result.update(
            validation_games=len({r[1] for r in valid}),
            validation=metrics(valid, predict(model, valid)),
        )
    result.update(train_games=len(model["train_games"]), weights=sha256(frozen))
    if drills:
        batch = json.loads(drills.read_bytes())
        result["reference_weights"] = batch["weights"]
        result.update(evaluate_drills(model, batch["duels"], out))
    save(out / "evaluation.json", json.dumps(result, indent=2))
    print(result)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--runtime", type=Path)
    source.add_argument("--frozen", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--drills", type=Path)
    args = p.parse_args()
    if args.frozen and not args.drills:
        p.error("--frozen needs --drills")
    run(args.runtime, args.out, args.drills, args.frozen)
