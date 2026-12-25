"""Compare a forecast using only earlier commands from the same player and the current order."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict, deque
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import torch
from sequence_forecast import (
    LABELS,
    design,
    ensemble,
    examples,
    intervals,
    measures,
    net_for,
    partitions,
    predict,
    train,
)

KINDS = ("target", "attack", "move", "other", "mineral")
PRIOR = ("quiet", "repeat", "switch", "move", "attack", "other")


def logdelay(t):
    return math.log1p(min(t, 240)) / math.log1p(240)


def _kind(k):
    return k if k in KINDS else "other"


def tempo_features(commands):
    """Emit at each direct click. A profile is empty at the start of every player-game."""
    recent = deque(maxlen=160)
    history = deque(maxlen=96)
    pending = deque()
    previous_tick = None
    for tick, side, group, kind, target, point, queued, pos in commands:
        if previous_tick is not None and tick < previous_tick:
            raise ValueError("Expected chronological command stream")
        previous_tick = tick
        # Commit a past example only after the entire response window has
        # elapsed. Keep every prior click, including ones with no follow-up.
        while pending and pending[0][0] + 16 < tick:
            _, _, _, y = pending.popleft()
            history.append(y)
        chosen = set(group)
        if kind == "target":
            fs = [float(queued), math.log1p(len(group)) / 5]
            prev = list(reversed(recent))
            for depth in (8, 32, 96):
                freq = Counter(list(history)[-depth:])
                fs.extend(freq[c] / depth for c in PRIOR)
            for span in (8, 32, 128, 672):
                events = [x for x in prev if tick - x[0] <= span]
                n = max(1, len(events))
                freq = Counter(_kind(x[3]) for x in events)
                fs.extend(
                    [
                        math.log1p(n) / 4,
                        sum(x[6] for x in events) / n,
                        sum(bool(chosen.intersection(x[2])) for x in events) / n,
                    ]
                )
                fs.extend(freq[k] / n for k in KINDS)
            for j in range(3):
                if len(prev) <= j:
                    fs.extend([0.0] * 12)
                    continue
                at, _, tags, k, tgt, pt, q, xy = prev[j]
                loc = pt or xy
                dist = math.dist(loc, pos) if loc and pos else None
                fs.extend(float(k0 == _kind(k)) for k0 in KINDS)
                fs.extend(
                    [
                        logdelay(tick - at),
                        float(q),
                        float(tgt == target),
                        float(chosen == set(tags)),
                        float(bool(chosen.intersection(tags))),
                        float(dist is not None),
                        math.log1p(min(dist or 0, 128)) / 5,
                    ]
                )
            yield tick, fs
        for i, (t, tags, dest, answer) in enumerate(pending):
            if answer == "quiet" and tags.intersection(chosen):
                if kind == "target":
                    answer = "repeat" if dest == target else "switch"
                else:
                    answer = kind if kind in PRIOR else "other"
                pending[i] = (t, tags, dest, answer)
        if kind == "target":
            pending.append((tick, chosen, target, "quiet"))
        recent.append((tick, side, group, kind, target, point, queued, pos))


def extract(raw):
    game = json.loads(raw)
    return [
        (
            game["sha"],
            side,
            list(tempo_features(cmd for cmd in game["orders"] if cmd[1] == side)),
        )
        for side, *_ in game["sides"]
    ]


def compute(games, source, jobs):
    annotations = {}
    with gzip.open(source) as stream, ProcessPoolExecutor(jobs) as pool:
        for group in pool.map(extract, stream, chunksize=4):
            for digest, side, features in group:
                per_tick = defaultdict(list)
                for tick, x in features:
                    per_tick[tick].append(x)
                annotations[digest, side] = per_tick
    result = []
    ambiguous = 0
    for game in games:
        lookup = annotations[game["digest"], game["side"]]
        for tick, *_ in game["rows"]:
            fs = lookup[tick]
            if len(fs) != 1:
                ambiguous += 1
            # Use only the first command if several have an identical clock.
            # This prevents seeing any later click in the same observation.
            result.append(fs[0])
    print("Multiple anchors on same loop", ambiguous, flush=True)
    return torch.tensor(result, dtype=torch.float32)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ("corpus", "orders", "installed", "checkpoint", "output"):
        p.add_argument(arg, type=Path)
    p.add_argument("--jobs", type=int, default=6)
    p.add_argument(
        "--reload", type=Path, help="Evaluate a previously fitted tempo checkpoint"
    )
    args = p.parse_args()
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    args.output.mkdir()
    with gzip.open(args.corpus) as f:
        tr, va = partitions(json.load(f))
    x = compute(tr + va, args.orders, args.jobs)
    print("Context", x.shape, flush=True)
    trainrows, valid = list(examples(tr)), list(examples(va))
    ck = torch.load(args.checkpoint, weights_only=True)
    vocab = {
        p: i
        for i, p in enumerate(
            sorted({p for row in trainrows for p in enumerate(row[0])})
        )
    }
    if vocab != ck["vocab"] or tuple(ck["labels"]) != LABELS:
        raise ValueError("checkpoint mismatch")
    xx = design(trainrows + valid, vocab)
    n = len(trainrows)
    y = torch.tensor([LABELS.index(r[2]) for r in trainrows + valid])
    pred = torch.stack(
        [
            predict(net, valid)
            for net in json.loads(args.installed.read_bytes())["networks"]
        ]
    ).mean(0)
    frozen = []
    for weights in ck["weights"]:
        model = net_for(xx.size(1)).eval()
        model.load_state_dict(weights)
        frozen.append(model)
    blend = (pred + ensemble(frozen, xx[n:], ck["temperature"])) / 2
    print(
        "Installed", measures(pred, y[n:]), "blend", measures(blend, y[n:]), flush=True
    )
    inputs = torch.cat((xx, x), 1)
    if args.reload:
        saved = torch.load(args.reload, weights_only=True)
        if saved["vocab"] != vocab or tuple(saved["labels"]) != LABELS:
            raise ValueError("incompatible tempo checkpoint")
        nets = []
        for weights in saved["weights"]:
            model = net_for(inputs.size(1)).eval()
            model.load_state_dict(weights)
            nets.append(model)
    else:
        nets = [train(inputs[:n], y[:n], seed) for seed in (17, 42)]
    tempo = ensemble(nets, inputs[n:], 1)
    forecasts = {
        "installed": pred,
        "blend": blend,
        "tempo": tempo,
        "equal_tempo_installed": (tempo + pred) / 2,
        "equal_tempo_blend": (tempo + blend) / 2,
    }
    report = {}
    for name, v in forecasts.items():
        metrics = measures(v, y[n:])
        metrics["vs_blend"] = intervals(v, blend, y[n:], [r[3] for r in valid])
        report[name] = metrics
        print(name, metrics, flush=True)
    (args.output / "metrics.json").write_text(json.dumps(report, indent=2))
    torch.save(
        {
            "vocab": vocab,
            "labels": LABELS,
            "weights": [net.state_dict() for net in nets],
        },
        args.output / "candidate.pt",
    )


if __name__ == "__main__":
    main()
