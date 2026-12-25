"""Given an attack, predict direct targeting versus attack-move from prior observations."""

import argparse
import gzip
import json
from collections import Counter, defaultdict
from pathlib import Path

from choice_contacts import positions
from focus_features import ATTACKS, history, neighborhood, past_orders
from map_orders import pro_games, records
from motion_advisor import binary_scores, encode, example, infer
from native_opening import sha256
from play_review import save


def samples(data, actions, side, mu, end, split, digest):
    past = history(actions, side)
    frames = positions(data)
    for record, vector in records(data, actions, side, end, mu, with_motion=True):
        if record[-1].get("order") not in ATTACKS:
            continue
        base = example(split, digest, record, vector, contact=True)
        if base[4] is None:
            continue
        tick, _, tag, at = record[3:7]
        local = neighborhood(frames[tick], side, tag)
        extra = (*local, *past_orders(past[tag], tick))
        # Identity and label fields are separate from the feature vector.
        yield [*base[:5], None, extra, side, tick, tag, at]


def corpus(root):
    for digest, sides, data, path in pro_games(root):
        with gzip.open(path) as src:
            actions = json.load(src)
        for side, mu, split, end in sides:
            yield from samples(data, actions, side, mu, end, split, digest)


def extract(root, output):
    counts = Counter()
    with gzip.open(output, "xt") as f:
        for row in corpus(root):
            print(json.dumps(row, separators=(",", ":")), file=f)
            counts[row[0], row[4]] += 1
    return counts


def features(rows, extended):
    return [(None, None, (*r[2], *r[6]) if extended else r[2], r[3]) for r in rows]


def fit(rows, extended=True):
    import torch
    from torch import nn

    if not rows or any(r[0] != "train" or r[4] not in ATTACKS for r in rows):
        raise ValueError("training pro samples only")
    torch.manual_seed(42)
    feats = features(rows, extended)
    vocab = sorted({(i, v) for r in feats for i, v in enumerate(r[2])}, key=str)
    x = encode(feats, vocab)
    y = torch.tensor([float(r[4] == "target") for r in rows])
    net = nn.Sequential(
        nn.Linear(x.size(1), 32), nn.ReLU(), nn.Dropout(0.35), nn.Linear(32, 1)
    )
    opt = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(10):
        for batch in torch.randperm(len(rows)).split(512):
            loss = nn.functional.binary_cross_entropy_with_logits(
                net(x[batch]).flatten(), y[batch]
            )
            opt.zero_grad()
            loss.backward()
            opt.step()
    return {
        "vocabulary": vocab,
        "extended": extended,
        "train_games": sorted({r[1] for r in rows}),
        "weights": {k: v.tolist() for k, v in net.state_dict().items()},
    }


def predict(model, rows):
    import torch
    from torch.nn.functional import linear

    if not rows:
        return []
    x = encode(features(rows, model["extended"]), model["vocabulary"])
    w = {k: torch.tensor(v) for k, v in model["weights"].items()}
    hidden = linear(x, w["0.weight"], w["0.bias"]).relu()
    return linear(hidden, w["3.weight"], w["3.bias"]).flatten().sigmoid().tolist()


def assessments(rows, probs):
    pooled = defaultdict(list)
    actual = []
    for r, p in zip(rows, probs, strict=True):
        direct = r[4] == "target"
        actual.append((p, direct))
        pooled[r[1], r[7], r[10]].append((p, direct))
    # A player can issue several commands at the same loop. Only pool
    # homogeneous choices and disclose the number of ambiguous loops.
    events = [
        (sum(p for p, _ in g) / len(g), g[0][1])
        for g in pooled.values()
        if all(d == g[0][1] for _, d in g)
    ]
    return {
        "units": binary_scores(actual),
        "player_loops": binary_scores(events),
        "mixed_loops": len(pooled) - len(events),
    }


def compare(rows, models, motion):
    if not rows or not motion.get("contact"):
        raise ValueError("expected contact model and comparable attacks")
    games = {r[1] for r in rows}
    if any(games.intersection(m["train_games"]) for m in [motion, *models.values()]):
        raise ValueError("training replay in evaluation")
    probabilities = {"motion": [p[1] for p in infer(motion, [r[:6] for r in rows])[1]]}
    probabilities.update({k: predict(m, rows) for k, m in models.items()})

    def scores(indices):
        subset = [rows[i] for i in indices]
        return {
            k: assessments(subset, [pred[i] for i in indices])
            for k, pred in probabilities.items()
        }

    groups = defaultdict(list)
    replays = defaultdict(list)
    for i, r in enumerate(rows):
        groups[r[2][0]].append(i)
        replays[r[1]].append(i)
    by_game = {k: scores(v) for k, v in sorted(replays.items())}
    changes = {}
    for name in models:
        changes[name] = {}
        for level in ("units", "player_loops"):
            diffs = [
                g[name][level]["brier"] - g["motion"][level]["brier"]
                for g in by_game.values()
                if g[name][level]["samples"]
            ]
            changes[name][level] = {
                "lower": sum(d < 0 for d in diffs),
                "higher": sum(d > 0 for d in diffs),
                "games": len(diffs),
                "mean_change": sum(diffs) / len(diffs) if diffs else None,
            }
    return {
        "games": len(games),
        "brier_vs_motion": changes,
        "overall": scores(range(len(rows))),
        "matchups": {k: scores(v) for k, v in sorted(groups.items())},
    }, probabilities


def train(path, baseline, out):
    import torch

    from motion_advisor import split_pro

    torch.set_num_threads(3)
    with gzip.open(path) as f:
        training, valid = split_pro(map(json.loads, f))
    digest = sha256(baseline)
    motion = json.loads(baseline.read_bytes())
    if not {r[1] for r in training} <= set(motion["train_games"]):
        raise ValueError("baseline training corpus differs")
    models = {
        name: fit(training, extended)
        for name, extended in (("attack_only", False), ("context", True))
    }
    report, _ = compare(valid, models, motion)
    if digest != sha256(baseline):
        raise ValueError("motion weights changed during training")
    out.mkdir(parents=True, exist_ok=True)
    for name, m in models.items():
        save(out / (name + ".json"), json.dumps(m))
    report.update(
        weights={name: sha256(out / (name + ".json")) for name in models},
        train_games=len(models["context"]["train_games"]),
        train_samples=len(training),
        baseline_sha256=digest,
        examples_sha256=sha256(path),
    )
    save(out / "validation.json", json.dumps(report, indent=2))
    for name, s in report["overall"].items():
        print(name, s["units"], s["player_loops"])


def frozen(folder, baseline):
    report = json.loads((folder / "validation.json").read_bytes())
    if sha256(baseline) != report["baseline_sha256"]:
        raise ValueError("motion weights differ from the validation run")
    models = {}
    for name, digest in report["weights"].items():
        path = folder / (name + ".json")
        if sha256(path) != digest:
            raise ValueError("specialist weights differ from the validation run")
        models[name] = json.loads(path.read_bytes())
    return models, json.loads(baseline.read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("motion", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=False)
    path = args.out / "contacts.gz"
    extract(args.runtime, path)
    train(path, args.motion, args.out)


if __name__ == "__main__":
    main()
