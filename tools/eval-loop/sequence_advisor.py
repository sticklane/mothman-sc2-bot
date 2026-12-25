"""Compare current selection with recent orders on replay and map holdouts."""

import argparse
import gzip
import json
import re
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path

from clips import _streams
from duel_advisor import classified
from motion_advisor import binary_scores
from native_opening import sha256
from order_sequence import ACTIONS, LABELS, LENGTH, WINDOW, decisions
from pair_events import extract
from play_review import save
from pro_advisor_drills import player_run

WIDTH = len(ACTIONS) + 5
# Treat tournament and ladder versions of the same map as one family.
HELD_OUT = {"alcyone", "oceanborn", "site delta"}


def family(name):
    return re.sub(r" le$", "", re.sub(r"^\[[^]]+\]\s*", "", name.strip().lower()))


def partitions(games, maps=None):
    splits = {"train": [], "validation": []}
    seen = {}
    for game in games:
        key, split = game["digest"], game["split"]
        if split not in splits or seen.setdefault(key, split) != split:
            raise ValueError("Expected disjoint professional replay splits")
        if maps is not None and (family(maps[key]) in HELD_OUT) != (
            split == "validation"
        ):
            continue
        splits[split].append(game)
    return splits["train"], splits["validation"]


def examples(games):
    for game in games:
        for tick, actor, enemy, steps, label in game["rows"]:
            yield (game["matchup"], actor, enemy), steps, label, game["digest"], tick


def features(context, steps, vocab, depth, timing=False):
    x = [0.0] * (len(vocab) + WIDTH * LENGTH)
    for token in enumerate(context):
        if token in vocab:
            x[vocab[token]] = 1.0
    for i, step in enumerate(reversed(steps[-depth:])):
        start = len(vocab) + WIDTH * i
        x[start : start + WIDTH] = step
    if timing:
        # Contrast rapid bursts with the same order sequence spread over several seconds.
        for span in (4, WINDOW, 3 * WINDOW):
            recent = [s for s in steps[-depth:-1] if s[-1] * 240 <= span]
            x.extend(
                [
                    len(recent) / LENGTH,
                    sum(s[5] for s in recent) / LENGTH,
                    sum(s[2] for s in recent) / LENGTH,
                ]
            )
    return x


def fit(train, depth, seed, timing=False):
    import torch
    from torch import nn

    vocab = {
        k: i
        for i, k in enumerate(sorted({k for row in train for k in enumerate(row[0])}))
    }
    x = torch.tensor([features(c, s, vocab, depth, timing) for c, s, *_ in train])
    y = torch.tensor([LABELS.index(row[2]) for row in train])
    torch.manual_seed(seed)
    net = nn.Sequential(
        nn.Linear(x.size(1), 64),
        nn.ReLU(),
        nn.Dropout(0.15),
        nn.Linear(64, len(LABELS)),
    )
    opt = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(10):
        for idx in torch.randperm(len(y)).split(512):
            opt.zero_grad()
            loss = nn.functional.cross_entropy(net(x[idx]), y[idx])
            loss.backward()
            opt.step()
    return {
        "vocab": list(vocab),
        "depth": depth,
        "timing": timing,
        "seed": seed,
        "weights": [p.tolist() for p in net.parameters()],
    }


def predict(model, rows):
    import torch
    from torch.nn.functional import linear

    vocab = {tuple(key): i for i, key in enumerate(model["vocab"])}
    x = torch.tensor(
        [
            features(c, s, vocab, model["depth"], model.get("timing", False))
            for c, s, *_ in rows
        ]
    )
    a, b, c, d = map(torch.tensor, model["weights"])
    return linear(linear(x, a, b).relu(), c, d).softmax(1)


def scores(rows, probs):
    guesses = [LABELS[p.index(max(p))] for p in probs]
    ys = [r[2] for r in rows]
    confusion = defaultdict(Counter)
    for y, g in zip(ys, guesses):
        confusion[y][g] += 1

    def binary(labels):
        return binary_scores(
            [
                (sum(v for k, v in zip(LABELS, p) if k in labels), y in labels)
                for p, y in zip(probs, ys)
            ]
        )

    return {
        "samples": len(ys),
        "correct": sum(g == y for y, g in zip(ys, guesses)),
        "observed": Counter(ys),
        "predicted": Counter(guesses),
        "confusion": confusion,
        "changed": binary(set(LABELS) - {"quiet", "repeat"}),
        "switch": binary({"switch"}),
        "quiet": binary({"quiet"}),
    }


def repeated_targets(games):
    groups = defaultdict(Counter)
    for game in games:
        for _, actor, enemy, membership in game["repeats"]:
            groups[game["matchup"], actor, enemy][membership] += 1
    return [{"context": k, "selection": v} for k, v in sorted(groups.items())]


def compare(models, games):
    rows = list(examples(games))
    if not rows:
        return {"samples": 0}
    report = {
        "samples": len(rows),
        "games": len({r[3] for r in rows}),
        "repeats": repeated_targets(games),
    }
    deltas = defaultdict(Counter)
    baseline = []
    for key, networks in models.items():
        trials = [predict(m, rows) for m in networks]
        probs = (sum(trials) / len(trials)).tolist()
        matchups = defaultdict(list)
        for i, (r, p) in enumerate(zip(rows, probs)):
            matchups[r[0][0]].append((r, p))
            correct = LABELS[p.index(max(p))] == r[2]
            if key == "current":
                baseline.append(correct)
            else:
                deltas[key][r[3]] += int(correct) - int(baseline[i])
        report[key] = dict(
            scores(rows, probs),
            by_matchup={mu: scores(*zip(*pairs)) for mu, pairs in matchups.items()},
            seed_correct=[scores(rows, t.tolist())["correct"] for t in trials],
        )
    report["game_delta"] = {
        key: {
            "better": sum(v > 0 for v in delta.values()),
            "worse": sum(v < 0 for v in delta.values()),
            "tied": sum(v == 0 for v in delta.values()),
        }
        for key, delta in deltas.items()
    }
    return report


def drill(path, expected=None):
    raw = json.loads(path.read_bytes())
    if expected:
        (replay,) = (path.parent / "replays").glob("*.SC2Replay")
        (game,) = raw["scenarios"]
        digest = sha256(replay)
        if digest != expected:
            raise ValueError("Duel replay mismatch")
        side, end = 1, game["end_loop"]
        mu = game["race"][0] + "v" + game["enemy_race"][0]
        log = game["p1_command_log"]
    else:
        replay = path.with_suffix(".SC2Replay")
        digest = sha256(replay)
        host = player_run(raw, digest)
        side, end = host["player_id"], host["end_tick"]
        mu = host["race"][0] + "v" + host["opponent"][0]
        log = [
            (
                f["tick"],
                c["ability"],
                c["code"],
                c["tags"],
                c.get("target") or c.get("point"),
            )
            for f in host["study"]["frames"]
            for c in f["commands"]
            if c.get("tags")
        ]
    with _streams(replay) as (archive, _, proto):
        data = extract(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            (),
        )
    # Tracker IDs are the low 32 bits of SC2 API tags. Normalize both fields together.
    enemies = {tag for tag, u in data["units"].items() if u[0] == 3 - side}
    normalized = [
        (
            t,
            a,
            code,
            [k & 0xFFFFFFFF for k in tags],
            target & 0xFFFFFFFF if isinstance(target, int) else target,
        )
        for t, a, code, tags, target, *_ in log
    ]
    orders = [
        (t, side, *fields)
        for t, _, *fields in classified(
            normalized, lambda _: enemies, include_other=True
        )
    ]
    return dict(
        decisions(data, orders, side, mu, end),
        digest=digest,
        split="drill",
        path=str(path),
    )


def coverage(train, games):
    training = defaultdict(set)
    labels = defaultdict(Counter)
    for context, _, y, digest, _ in train:
        labels[context][y] += 1
        training[context].add(digest)
    counts = defaultdict(Counter)
    for context, _, label, *_ in examples(games):
        counts[context][label] += 1
    return [
        {
            "context": k,
            "training_games": len(training[k]),
            "training_orders": labels[k],
            "observed": v,
        }
        for k, v in sorted(counts.items())
    ]


def archive_games(path):
    duels = json.loads(path.read_bytes())["duels"]
    if len({d["replay"] for d in duels}) != len(duels):
        raise ValueError("Repeated duel replay")
    return [drill(Path(d["path"]), d["replay"]) for d in duels]


def review(networks, games, groups):
    """Rank disagreements within each cohort. Keep unseen combinations out of the queue."""
    rows = list(examples(games))
    if not rows:
        return []
    support = {g["context"]: g["training_games"] for g in groups}
    paths = {g["digest"]: g["path"] for g in games}
    probs = (sum(predict(m, rows) for m in networks) / len(networks)).tolist()
    queue = []
    for (context, _, label, digest, tick), p in zip(rows, probs, strict=True):
        guess = LABELS[p.index(max(p))]
        if label == guess or not support[context]:
            continue
        queue.append(
            {
                "path": paths[digest],
                "replay": digest,
                "tick": tick,
                "context": context,
                "training_games": support[context],
                "observed": label,
                "forecast": guess,
                "probability_gap": max(p) - p[LABELS.index(label)],
            }
        )
    return sorted(
        queue, key=lambda r: (r["training_games"], r["probability_gap"]), reverse=True
    )


def assess(models, rows, paths, archive, out):
    report = {}
    for key, captures in (
        ("drills", [drill(path) for path in paths]),
        ("archive", archive_games(archive) if archive else []),
    ):
        if not captures:
            continue
        if len({g["digest"] for g in captures}) != len(captures):
            raise ValueError("Repeated drill replay")
        result = compare(models, captures)
        result["coverage"] = coverage(rows, captures)
        result["captures"] = [
            {"path": g["path"], "digest": g["digest"], "counts": g["counts"]}
            for g in captures
        ]
        queue = review(models["timing"], captures, result["coverage"])
        save(out / (key + "-review.json"), json.dumps(queue, indent=2))
        report[key] = result
    return report


def run(runtime, source, out, paths, archive):
    import torch

    torch.set_num_threads(2)
    out.mkdir(parents=True, exist_ok=True)
    with gzip.open(source) as f:
        games = json.load(f)
    db = runtime / "play/decisions/decisions.sqlite"
    with closing(sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True)) as conn:
        ids = {
            key: (split, name)
            for key, split, name in conn.execute(
                "select sha,split,map from games where source='pro' and error=''"
            )
        }
    if any(ids[g["digest"]][0] != g["split"] for g in games):
        raise ValueError("Replay split changed")
    report = {}
    for name, maps in (("replay", None), ("map", {k: m for k, (_, m) in ids.items()})):
        train, val = partitions(games, maps)
        rows = list(examples(train))
        models = {
            k: [fit(rows, d, seed, k == "timing") for seed in (17, 42, 91)]
            for k, d in (("current", 1), ("history", LENGTH), ("timing", LENGTH))
        }
        result = compare(models, val)
        result.update(
            train_samples=len(rows),
            training_repeats=repeated_targets(train),
            train_games=len({g["digest"] for g in train}),
            validation_games=len({g["digest"] for g in val}),
        )
        report[name] = result
        print(
            name,
            result["samples"],
            [(k, result[k]["correct"]) for k in models],
            flush=True,
        )
        if name == "replay":
            save(
                out / "model.json",
                json.dumps(
                    {
                        "labels": LABELS,
                        "window": WINDOW,
                        "actions": ACTIONS,
                        "models": models,
                    }
                ),
            )
            report.update(assess(models, rows, paths, archive, out))
    save(out / "validation.json", json.dumps(report, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("runtime", "source", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--drills", type=Path, nargs="+", default=[])
    parser.add_argument("--archive", type=Path)
    args = parser.parse_args()
    run(args.runtime, args.source, args.out, args.drills, args.archive)
