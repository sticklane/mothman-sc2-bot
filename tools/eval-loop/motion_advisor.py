"""Train on pro replays only. Evaluate frozen next-order and arrival heads on drills."""

import argparse
import json
from pathlib import Path

from map_orders import BASE_RADIUS, HISTORY, read_jobs
from play_review import save
from support_features import FIELDS


def example(split, digest, row, motion, *, contact):
    mu, name, _, _, _, _, _, previous, goal, nearby, y = row
    context = (
        mu,
        name,
        previous,
        goal,
        nearby,
        *(y["contact"] if contact else ()),
        y["location"],
    )
    order = None if y.get("incompatible_target") else y.get("order")
    return split, digest, context, motion, order, y.get("arrival")


def travel_label(vector, delta):
    """Quantize a training outcome. Both axes use the player's spawn frame."""
    if delta is None:
        return None
    # Eight-tile bins in each direction, with longer trips in the outer bins.
    scale = (BASE_RADIUS / 8) / vector[8]
    return tuple(max(-6, min(6, round(v * scale))) for v in delta)


def examples(
    runtime, *, contact=False, worker_orders=False, lanes=False, with_support=False
):
    for split, digest, rows in read_jobs(
        runtime,
        None,
        with_motion=True,
        worker_orders=worker_orders,
        spawn_only=lanes,
        with_support=with_support,
    ):
        for row, motion in rows:
            sample = example(split, digest, row, motion, contact=contact)
            if sample[4:] != (None, None):
                if lanes and split == "train":
                    # Displacement is a training label only, never an input.
                    sample = (*sample, travel_label(motion, row[-1].get("travel")))
                yield sample


def drill_rows(games, *, contact=False, with_support=False):
    seen = set()
    for game in games:
        digest = game["replay"]
        if digest in seen:
            raise ValueError("duplicate duel replay")
        seen.add(digest)
        for row in game["samples"]:
            if contact and len(row.get("contact", ())) != 4:
                raise ValueError(
                    "recapture drill features with duel_advisor for contact model"
                )
            vector = row["motion"]
            if with_support:
                if len(row.get("support", ())) != len(FIELDS):
                    raise ValueError("recapture ally features with duel_advisor")
                vector = (*vector, *row["support"])
            context = (
                game["matchup"],
                row["unit"],
                row["previous"],
                row["prior_goal"],
                row["nearby"],
                *(row["contact"] if contact else ()),
                row["zone"],
            )
            yield (
                "drill",
                digest,
                context,
                vector,
                row["actual"],
                row["spatial"].get("arrival", {}).get("actual"),
            )


def attack_counts(rows):
    """Pool attacks with the same local opponent, irrespective of map and group size."""
    from collections import Counter, defaultdict

    counts = defaultdict(Counter)
    games = defaultdict(set)
    for _, digest, context, _, order, *_ in rows:
        matchup, actor, previous, _, _, nearest, band, _, _, _ = context
        if nearest is None or order not in ("attack", "target"):
            continue
        key = (matchup, actor, previous, nearest, band)
        games[key].add(digest)
        counts[key][order] += 1
    return {
        key: {"games": len(games[key]), "attacks": c.total(), "direct": c["target"]}
        for key, c in counts.items()
    }


def contact_matches(rows, reference):
    drills = attack_counts(rows)
    matches = []
    for key, pro in reference:
        if tuple(key) not in drills or pro["games"] < 5:
            continue
        matchup, unit, previous, nearest, band = key
        matches.append(
            {
                "matchup": matchup,
                "unit": unit,
                "previous": previous,
                "nearest": nearest,
                "distance_upper": 2 * (band + 1),
                "pro": pro,
                "drill": drills[tuple(key)],
            }
        )
    return sorted(matches, key=lambda m: -m["drill"]["attacks"])


def encode(rows, vocabulary):
    import torch

    # Expand each categorical field independently. Unknown fields have all zeros.
    if not rows:
        raise ValueError("no samples to encode")
    width = len(rows[0][3])
    x = torch.zeros((len(rows), len(vocabulary) + width))
    columns = {(i, v): k for k, (i, v) in enumerate(vocabulary)}
    ri, ci = [], []
    for j, (_, _, context, *_) in enumerate(rows):
        for i, value in enumerate(context):
            col = columns.get((i, value))
            if col is not None:
                ri.append(j)
                ci.append(col)
    x[ri, ci] = 1
    x[:, -width:] = torch.tensor([r[3] for r in rows]) * torch.tensor(
        [2, 4, 1, 4, 4, 1, 2, 2, 10] + [1] * (width - 9)
    )
    return x


def fit(train, *, dropout=0.0):
    import torch
    from torch import nn

    torch.manual_seed(42)
    vocab = sorted({(i, v) for r in train for i, v in enumerate(r[2])}, key=str)
    x = encode(train, vocab)
    labels = [
        sorted({r[i] for r in train if r[i] is not None})
        for i in range(4, len(train[0]))
    ]
    indices = [{value: i for i, value in enumerate(group)} for group in labels]
    y = torch.tensor(
        [
            [
                classes[v] if v is not None else -100
                for v, classes in zip(r[4:], indices, strict=True)
            ]
            for r in train
        ]
    )
    sizes = list(map(len, labels))
    net = nn.Sequential(nn.Linear(x.size(1), 64), nn.ReLU(), nn.Linear(64, sum(sizes)))
    opt = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(10):
        for batch in torch.randperm(len(x)).split(1024):
            hidden = net[1](net[0](x[batch]))
            heads = net[2](nn.functional.dropout(hidden, p=dropout)).split(sizes, dim=1)
            loss = sum(
                nn.functional.cross_entropy(h, y[batch, i], reduction="sum")
                / max(1, int((y[batch, i] != -100).sum()))
                for i, h in enumerate(heads)
            )
            opt.zero_grad()
            loss.backward()
            opt.step()
    # The displacement loss shapes the shared layer. Only the order and
    # destination classifiers are needed at inference time.
    weights = net.state_dict()
    for key in ("2.weight", "2.bias"):
        weights[key] = weights[key][: sum(sizes[:2])]
    return {
        "vocabulary": vocab,
        "labels": labels[:2],
        "weights": {k: v.tolist() for k, v in weights.items()},
    }


def head_logits(model, rows):
    import torch
    from torch.nn.functional import linear

    fields = tuple(model.get("support", ()))
    if fields and fields != FIELDS:
        raise ValueError("unknown ally features")
    history = tuple(model.get("history", ()))
    if history and (history != HISTORY or not fields):
        raise ValueError("unknown order history")
    width = 9 + len(fields) + len(history)
    if not fields and rows and len(rows[0][3]) == 9 + len(FIELDS):
        # Paired evaluations supply the same rich observation to both models.
        rows = [(*r[:3], r[3][:9]) for r in rows]
    if any(len(r[3]) != width for r in rows):
        raise ValueError("missing or incompatible motion features")
    x = encode(rows, model["vocabulary"])
    w = {k: torch.tensor(v) for k, v in model["weights"].items()}
    h = linear(x, w["0.weight"], w["0.bias"]).relu()
    logits = linear(h, w["2.weight"], w["2.bias"])
    return logits.split(list(map(len, model["labels"])), dim=1)


def infer(model, rows):
    heads = head_logits(model, rows)
    predictions = list(
        zip(
            *[
                [classes[i] for i in head.argmax(1).tolist()]
                for classes, head in zip(model["labels"], heads, strict=True)
            ],
            strict=True,
        )
    )

    # Condition on the two attack labels without feeding the true order to the net.
    labels = model["labels"][0]
    if not {"target", "attack"}.issubset(labels):
        return predictions, None
    direct, point = labels.index("target"), labels.index("attack")
    attack = heads[0].softmax(1)[:, [direct, point]].sum(1)
    target = (heads[0][:, direct] - heads[0][:, point]).sigmoid()
    return predictions, list(zip(attack.tolist(), target.tolist(), strict=True))


def predict(model, rows):
    return infer(model, rows)[0]


def binary_scores(cases):
    """Average precision with equal scores grouped, so input order cannot break ties."""
    from collections import Counter

    total = Counter(p for p, _ in cases)
    positive = Counter(p for p, yes in cases if yes)
    hits = n = 0
    area = 0.0
    for p in sorted(total, reverse=True):
        hits += positive[p]
        n += total[p]
        area += positive[p] * hits / n
    return {
        "samples": n,
        "positive": hits,
        "expected": sum(p for p, _ in cases),
        "predicted": sum(p >= 0.5 for p, _ in cases),
        "true_positive": sum(p >= 0.5 and yes for p, yes in cases),
        "average_precision": area / hits if hits else None,
        "brier": sum((p - yes) ** 2 for p, yes in cases) / n if n else None,
    }


def decisions(rows, probabilities):
    attacks, targets = [], []
    for row, (attack, direct) in zip(rows, probabilities, strict=True):
        order = row[4]
        if order is None:
            continue
        attacking = order in ("attack", "target")
        attacks.append((attack, attacking))
        if attacking:
            targets.append((direct, order == "target"))
    return {
        "attack": binary_scores(attacks),
        "direct_given_attack": binary_scores(targets),
    }


def metrics(rows, predictions, probabilities=None):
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
    if probabilities is not None:
        result.update(decisions(rows, probabilities))
        result["direct_top_choice"] = sum(
            r[4] == "target" and p[0] == "target"
            for r, p in zip(rows, predictions, strict=True)
        )
    return result


def grouped_metrics(rows, predictions, probabilities, *, field):
    """Split already frozen predictions by matchup or unit type."""
    groups = {}
    for i, row in enumerate(rows):
        groups.setdefault(row[2][field], []).append(i)
    result = {}
    for name, indices in sorted(groups.items()):
        scores = metrics(
            [rows[i] for i in indices],
            [predictions[i] for i in indices],
            [probabilities[i] for i in indices] if probabilities is not None else None,
        )
        scores["games"] = len({rows[i][1] for i in indices})
        result[name] = scores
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


def crossing_routes(review):
    """Group observed zone changes separately from staying in the same zone."""
    groups = {}
    for r in review:
        dest = r["actual_arrival"]
        if dest is not None and dest != r["zone"]:
            groups.setdefault((r["matchup"], r["zone"], dest), []).append(r)
    routes = []
    for (matchup, origin, dest), rows in sorted(groups.items()):
        misses = [r for r in rows if r["predicted_arrival"] != dest]
        routes.append(
            {
                "matchup": matchup,
                "from": origin,
                "to": dest,
                "games": len({r["replay"] for r in rows}),
                "windows": len({(r["replay"], r["tick"]) for r in rows}),
                "samples": len(rows),
                "correct": len(rows) - len(misses),
                "predicted_stay": sum(r["predicted_arrival"] == origin for r in misses),
                "example_miss": misses[0] if misses else None,
            }
        )
    return sorted(routes, key=lambda r: r["correct"] - r["samples"])


def evaluate_drills(model, games, out):
    rows = list(
        drill_rows(
            games,
            contact=model.get("contact", False),
            with_support=bool(model.get("support")),
        )
    )
    if set(model["train_games"]) & {g["replay"] for g in games}:
        raise ValueError("drill overlaps training")
    predictions, probabilities = infer(model, rows)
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
                "matchup": row[2][0],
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
    if probabilities is not None:
        for item, (attack, direct) in zip(review, probabilities, strict=True):
            item.update(p_attack=attack, p_direct_given_attack=direct)
    if "contact_counts" in model:
        matches = contact_matches(rows, model["contact_counts"])
        save(out / "contacts.json", json.dumps(matches, indent=2))
    save(out / "routes.json", json.dumps(crossing_routes(review), indent=2))
    save(out / "predictions.json", json.dumps(review))
    return {
        "games": len(games),
        "drills": metrics(rows, predictions, probabilities),
        "matched": metrics(supported, predictions),
        "by_matchup": grouped_metrics(rows, predictions, probabilities, field=0),
        "by_unit": grouped_metrics(rows, predictions, probabilities, field=1),
    }


def run(runtime, out, drills, frozen=None, *, contact=False, dropout=0.0, lanes=False):
    import torch
    from native_opening import sha256

    out.mkdir(parents=True, exist_ok=True)
    torch.set_num_threads(3)
    result = {}
    if frozen:
        model = json.loads(frozen.read_bytes())
    else:
        train, valid = split_pro(examples(runtime, contact=contact, lanes=lanes))
        model = fit(train, dropout=dropout)
        model["dropout"] = dropout
        model["contact"] = contact
        if lanes:
            model["spawn_only"] = True
        if contact:
            model["contact_counts"] = list(attack_counts(train).items())
        model["train_games"] = sorted({r[1] for r in train})
        frozen = out / "motion.json"
        save(frozen, json.dumps(model))
        result.update(
            validation_games=len({r[1] for r in valid}),
            validation=metrics(valid, *infer(model, valid)),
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
    p.add_argument(
        "--lanes",
        action="store_true",
        help="train with starting bases only and an auxiliary travel loss",
    )
    p.add_argument(
        "--contact", action="store_true", help="add local unit context during training"
    )
    p.add_argument(
        "--dropout",
        type=float,
        default=0.0,
        help="drop hidden activations during training",
    )
    args = p.parse_args()
    if not 0 <= args.dropout < 1:
        p.error("--dropout must be in [0, 1)")
    if args.frozen and args.dropout:
        p.error("--dropout applies only to training")
    if args.frozen and args.lanes:
        p.error("--lanes applies only to training")
    if args.frozen and args.contact:
        p.error("frozen models determine their own contact features")
    if args.frozen and not args.drills:
        p.error("--frozen needs --drills")
    run(
        args.runtime,
        args.out,
        args.drills,
        args.frozen,
        contact=args.contact,
        dropout=args.dropout,
        lanes=args.lanes,
    )
