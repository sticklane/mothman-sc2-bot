"""Test trade estimates on entire unseen drill categories. Offline only.

An example is a realized eight-second trade under the recorded policy.
Nothing here estimates what would have happened under a different order.
"""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

import numpy as np
from fight_benchmark import SIDES, forecasts, observed, score


def side_features(units, profiles, opposition, targets):
    # Available weapon damage is an upper bound. Speed and gap represent
    # approach costs separately. All geometry comes from the opening sample.
    hp = sum(p["hp"] for p in profiles)
    value = sum(p["value"] for p in profiles)
    target_value = sum(p["value"] for p in targets)
    fire = ready = mobile = area = exposed = 0
    gaps = []
    for u, p in zip(units, profiles, strict=True):
        best = in_reach = 0
        gap = float("inf")
        for v, q in zip(opposition, targets, strict=True):
            layer = "air" if q["flying"] else "ground"
            dps = p[layer + "_dps"]
            if dps <= 0:
                continue
            dist = ((u["x"] - v["x"]) ** 2 + (u["y"] - v["y"]) ** 2) ** 0.5
            delta = dist - p[layer + "_range"]
            gap = min(gap, max(0, delta))
            best = max(best, dps)
            if delta <= 0:
                in_reach = max(in_reach, dps)
        fire += best
        ready += in_reach
        if best:
            mobile += p["value"]
            gaps.append(gap)
        area += p["splash_radius"] * best
    for q in targets:
        layer = "air" if q["flying"] else "ground"
        if any(p[layer + "_dps"] > 0 for p in profiles):
            exposed += q["value"]
    positions = np.array([[u["x"], u["y"]] for u in units], dtype=float)
    width = np.sqrt(positions.var(axis=0).sum())
    return np.array(
        [
            np.log1p(len(units)),
            np.log1p(value),
            np.log1p(hp),
            sum(p["value"] for p in profiles if p["flying"]) / value,
            max(p["speed"] for p in profiles),
            sum(u.get("energy", 0) for u in units) / value,
            float(any(p["detector"] for p in profiles)),
            float(any(p["cloak"] for p in profiles)),
            mobile / value,
            exposed / target_value,
            np.log1p(fire),
            np.log1p(ready),
            np.log1p(area),
            np.mean(gaps) if gaps else 0,
            width,
            fire / sum(q["hp"] for q in targets),
        ]
    )


def features(row, pred):
    a = side_features(row["p1"], pred["p1_profiles"], row["p2"], pred["p2_profiles"])
    b = side_features(row["p2"], pred["p2_profiles"], row["p1"], pred["p1_profiles"])
    return np.r_[a - b, (a + b) / 2]


def first_orders(row, pred):
    """Describe only the first order per starting tag, with no firing assumption."""
    allies = {
        u["id"]: (u, p) for u, p in zip(row["p1"], pred["p1_profiles"], strict=True)
    }
    enemies = {
        u["id"]: (u, p) for u, p in zip(row["p2"], pred["p2_profiles"], strict=True)
    }
    center = np.mean([[u["x"], u["y"]] for u in row["p2"]], axis=0)
    budget = sum(p["value"] for _, p in allies.values())
    allocated = Counter()
    seen = set()
    move = advance = attack = direct = other = target_hp = 0
    for order in row["opening"]:
        # Replay ability links in the local build, separate from API IDs.
        for tag in order["tags"]:
            if tag in seen:
                continue
            seen.add(tag)
            u, p = allies[tag]
            share = p["value"] / budget
            if order["ability"] == 45:
                attack += share
                if order["target"] in enemies:
                    allocated[order["target"]] += share
                    direct += share
                    target_hp += share * enemies[order["target"]][1]["hp"]
            elif order["ability"] == 42:
                move += share
                if order["point"] is not None:
                    origin = np.array([u["x"], u["y"]])
                    toward = center - origin
                    direction = np.array(order["point"]) - origin
                    length = np.linalg.norm(direction) * np.linalg.norm(toward)
                    if length:
                        advance += share * (direction @ toward) / length
            else:
                other += share
    return np.array(
        [
            move,
            advance,
            attack,
            direct,
            max(allocated.values(), default=0),
            np.log1p(target_hp),
            other,
        ]
    )


def opening_key(raw):
    # Tracker positions are quantized. This verifies matching recorded armies,
    # not identical engine state or random seeds.
    start = [raw["terrain"], raw.get("engine")]
    for s in SIDES:
        start.append(
            sorted(
                (
                    u["type"],
                    u["x"],
                    u["y"],
                    u.get("energy", 0),
                    u.get("hp", 0),
                    u.get("shield", 0),
                )
                for u in raw[s]
            )
        )
        start.append(sorted(raw[s + "_upgrades"]))
    return hashlib.sha256(json.dumps(start).encode()).hexdigest()


def paired_predictions(rows, pairs, actual, deltas):
    """Train symmetric comparisons. Reversing the two policies negates a trade."""
    summaries = []
    inputs = []
    for a, b in pairs:
        lhs, rhs = rows[a], rows[b]
        # Only opening state and recorded orders enter the comparison. Player
        # identity, arm, version, rewards and later decisions are unavailable.
        delta = rhs["order"] - lhs["order"]
        context = (lhs["x"] + rhs["x"]) / 2
        inputs.append(np.r_[delta, context, (rhs["order"] + lhs["order"]) / 2])
        summaries.append(dict(lhs, other_replay=rhs["replay"]))
    x = np.stack(inputs)
    flipped = x.copy()
    flipped[:, : len(rows[pairs[0][0]]["order"])] *= -1
    if len({r["category"] for r in summaries}) < 2:
        return {}
    pair_pred = np.zeros(len(pairs))
    for _, train, test in splits(summaries):
        w = weights([summaries[i]["id"] for i in train])
        out = fit(
            np.vstack((x[train], flipped[train])),
            np.r_[actual[train], -actual[train]],
            np.r_[w, w] / 2,
            np.vstack((x[test], flipped[test])),
            True,
        )
        positive, negative = np.split(out, 2)
        pair_pred[test] = (positive - negative) / 2
    mask = (actual != 0) & np.any(abs(x - flipped) > 1e-8, axis=1)
    idx = np.flatnonzero(mask)
    if not len(idx):
        return {}
    report = {}
    reference = np.ones(len(pairs))
    by_policy = {
        "candidate": reference,
        "baseline": -reference,
        "separate": deltas,
        "paired": pair_pred,
    }
    w = weights([summaries[i]["id"] for i in idx])
    for name, pred in by_policy.items():
        correct = pred[idx] * actual[idx] > 0
        report[name] = {
            "correct": int(correct.sum()),
            "weighted": float(w @ correct),
            "ties": int(np.count_nonzero(pred[idx] == 0)),
        }
    return {
        "comparisons": len(idx),
        "distinct": len({summaries[i]["id"] for i in idx}),
        "scores": report,
        "details": [
            {
                "id": summaries[i]["id"],
                "run": summaries[i]["run"],
                "category": summaries[i]["category"],
                "observed": float(actual[i]),
                "paired": float(pair_pred[i]),
                "separate": float(deltas[i]),
            }
            for i in idx
        ],
    }


def matched(rows, models):
    """Test if the first orders discriminate pairs with the same recorded start."""
    groups = defaultdict(dict)
    for i, row in enumerate(rows):
        key = (row["run"], row["id"], row["start"])
        if row["arm"] in groups[key]:
            raise ValueError("repeated trial")
        groups[key][row["arm"]] = i
    pairs = [
        (g["baseline"], g["candidate"])
        for g in groups.values()
        if "baseline" in g and "candidate" in g
    ]
    result = {"pairs": len(pairs), "scenarios": len({rows[i]["id"] for i, _ in pairs})}
    if not pairs:
        return result
    actual = np.array([rows[b]["trade"] - rows[a]["trade"] for a, b in pairs])
    result.update(
        changed=int(np.count_nonzero(actual)),
        both_win=sum(rows[a]["winner"] == rows[b]["winner"] == "win" for a, b in pairs),
        both_loss=sum(
            rows[a]["winner"] == rows[b]["winner"] == "loss" for a, b in pairs
        ),
        changed_same_result=sum(
            rows[a]["winner"] == rows[b]["winner"]
            and rows[a]["trade"] != rows[b]["trade"]
            for a, b in pairs
        ),
    )
    if "with_orders" in models:
        deltas = np.array(
            [models["with_orders"][b] - models["with_orders"][a] for a, b in pairs]
        )
        if all("order" in row for row in rows):
            result["ranking"] = paired_predictions(rows, pairs, actual, deltas)
        keep = (abs(deltas) > 1e-8) & (actual != 0)
        result.update(
            calls=int(keep.sum()), correct=int((deltas[keep] * actual[keep] > 0).sum())
        )
    return result


def lineup(row):
    # Ignore quantities, positions and player order for the duplicate check.
    return tuple(sorted(tuple(sorted({u["type"] for u in row[s]})) for s in SIDES))


def weights(ids):
    counts = Counter(ids)
    return np.array([1 / (len(counts) * counts[i]) for i in ids])


def splits(rows):
    """Hold out a whole family and purge repeated IDs, games and lineups."""
    for category in sorted({r["category"] for r in rows}):
        test = [i for i, r in enumerate(rows) if r["category"] == category]
        keys = ("id", "lineup", "replay", "other_replay")
        seen = {k: {rows[i][k] for i in test if rows[i].get(k)} for k in keys}
        shared = seen["replay"] | seen["other_replay"]
        seen["replay"] = seen["other_replay"] = shared
        train = [
            i
            for i, r in enumerate(rows)
            if all(r.get(k) not in seen[k] for k in keys) and r["category"] != category
        ]
        if not train:
            raise ValueError("no independent training data for " + category)
        yield category, train, test


def fit(x, y, w, test, neural):
    center = w @ x
    scale = np.maximum(np.sqrt(w @ (x - center) ** 2), 1e-6)
    x = np.clip((x - center) / scale, -4, 4)
    test = np.clip((test - center) / scale, -4, 4)
    offset = w @ y
    y = y - offset
    if not neural:
        # Ridge and neural inputs share the training-only scaling above.
        gram = x.T @ (w[:, None] * x)
        coef = np.linalg.solve(gram + 0.1 * np.eye(x.shape[1]), x.T @ (w * y))
        return offset + test @ coef

    # Fixed size, epochs and seeds. No validation labels enter optimization.
    outputs = []
    for seed in (7, 19, 41):
        rng = np.random.default_rng(seed)
        a = rng.normal(size=(x.shape[1], 8)) / np.sqrt(x.shape[1])
        b = np.zeros(8)
        v = np.zeros(8)
        for _ in range(100):
            h = np.tanh(x @ a + b)
            error = w * (h @ v - y)
            grad = (1 - h * h) * (error[:, None] * v)
            a -= 0.3 * (x.T @ grad + 0.002 * a)
            b -= 0.3 * grad.sum(axis=0)
            v -= 0.3 * (h.T @ error + 0.05 * v)
        outputs.append(np.tanh(test @ a + b) @ v)
    return offset + np.mean(outputs, axis=0)


def compare(rows):
    x = np.stack([r["x"] for r in rows])
    y = np.array([r["trade"] for r in rows])
    sim = np.array([r["sim"] for r in rows])
    both = np.column_stack([x, sim])
    models = {
        "zero": np.zeros(len(rows)),
        "simulator": sim,
        "value": np.array([r["value"] for r in rows]),
    }
    learned = {
        "calibrated": (sim[:, None], False),
        "ridge": (x, False),
        "neural": (x, True),
        "combined": (both, True),
    }
    if any("order" in r for r in rows):
        orders = np.stack([r["order"] for r in rows])
        learned["with_orders"] = (np.column_stack([both, orders]), True)
    for k in [*learned, "mean"]:
        models[k] = np.full(len(rows), np.nan)
    folds = {}
    for category, train, test in splits(rows):
        w = weights([rows[i]["id"] for i in train])
        folds[category] = {
            "train": len(train),
            "test": len(test),
            "train_ids": len({rows[i]["id"] for i in train}),
            "test_ids": len({rows[i]["id"] for i in test}),
        }
        models["mean"][test] = w @ y[train]
        for name, (data, neural) in learned.items():
            models[name][test] = fit(data[train], y[train], w, data[test], neural)
    if not np.isfinite(list(models.values())).all():
        raise ValueError("invalid prediction")
    return models, folds


def metrics(rows, models, indices):
    actual = np.array([rows[i]["trade"] for i in indices])
    w = weights([rows[i]["id"] for i in indices])

    def fraction(mask, eligible):
        return (
            float(w[mask & eligible].sum() / w[eligible].sum())
            if eligible.any()
            else None
        )

    result = {}
    for model, predictions in models.items():
        pred = predictions[indices]
        gain = fraction(pred > 0, actual > 0)
        loss = fraction(pred < 0, actual < 0)
        result[model] = {
            "mae": float(w @ abs(pred - actual)),
            "bias": float(w @ (pred - actual)),
            "direction": fraction(pred * actual > 0, actual != 0),
            "balanced": (gain + loss) / 2
            if gain is not None and loss is not None
            else None,
            "false_gain": fraction(actual < 0, pred > 0),
            "gain_recall": gain,
            "loss_recall": loss,
        }
    return result


def prepare(inputs, tracker, excluded):
    rows = []
    for raw, pred in forecasts(inputs):
        try:
            r = score(raw, pred, tracker)
            row = {
                k: raw.get(k)
                for k in (
                    "id",
                    "run",
                    "arm",
                    "matchup",
                    "category",
                    "replay",
                    "revision",
                    "terrain",
                    "winner",
                )
            }
            row.update(
                x=features(raw, pred),
                lineup=lineup(raw),
                trade=r["actual"] / r["total_value"],
                sim=r["commit"] / r["total_value"],
                value=r["starting_advantage"] / r["total_value"],
            )
            row["start"] = opening_key(raw)
            if "opening" in raw:
                row["order"] = first_orders(raw, pred)
            rows.append(row)
        except ValueError as error:
            excluded[str(error)] += 1
    return rows


def owner_data(root, excluded):
    for path in sorted(root.glob("*/*/arena.json")):
        doc = json.loads(path.read_text())
        for raw in doc["scenarios"]:
            if "fight_snapshots" not in raw:
                continue
            try:
                r = observed(raw)
            except (KeyError, TypeError, ValueError) as error:
                excluded[str(error)] += 1
                continue
            yield dict(
                r,
                revision=doc["rev_id"],
                run=path.parent.parent.name,
                arm=path.parent.name,
            )


def evaluate(rows):
    models, folds = compare(rows)
    groups = defaultdict(list)
    details = []
    for i, row in enumerate(rows):
        for key in ("category", "arm", "matchup", "winner"):
            groups[key + "/" + str(row[key])].append(i)
        details.append(
            {
                **{k: v for k, v in row.items() if k not in ("lineup", "x", "order")},
                "predictions": {m: float(p[i]) for m, p in models.items()},
            }
        )
    return {
        "n": len(rows),
        "paired": matched(rows, models),
        "scenarios": len({r["id"] for r in rows}),
        "folds": folds,
        "overall": metrics(rows, models, list(range(len(rows)))),
        "groups": {k: metrics(rows, models, ids) for k, ids in groups.items()},
        "held_out": details,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--history", type=Path, help="fight_history.py JSONL")
    source.add_argument("--runs", type=Path, help="evaluation runs with owner samples")
    args = parser.parse_args()
    excluded = Counter()
    if args.history:
        inputs = [json.loads(line) for line in args.history.read_text().splitlines()]
    else:
        inputs = list(owner_data(args.runs, excluded))
    rows = prepare(inputs, bool(args.history), excluded)
    if len({r["category"] for r in rows}) < 2:
        parser.error("need at least two independent categories")
    result = evaluate(rows)
    result.update(
        excluded=excluded,
        measure="tracker deaths" if args.history else "owner HP and shields",
        inputs_sha256=hashlib.sha256(
            json.dumps(inputs, sort_keys=True).encode()
        ).hexdigest(),
    )
    print(json.dumps(result, allow_nan=False))


if __name__ == "__main__":
    main()
