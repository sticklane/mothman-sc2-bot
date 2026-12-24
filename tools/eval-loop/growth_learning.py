"""Offline benchmark for one-minute economic growth risk."""

from collections import defaultdict
from hashlib import sha256
from math import copysign, isfinite, log1p
from statistics import mean

import decision_risk as risk

OWN_RACES = "PTZ"
GROUPS = (
    "Rust standard",
    "Rust cheese",
    "Racket v2",
    "Earlier standard",
    "Racket cheese",
)
BEFORE_SCALES = {
    "workers": 25,
    "supply": 50,
    "cap": 50,
    "army": 20,
    "minerals": 500,
    "gas": 200,
    "income": 1000,
    "bases": 2,
    "extractors": 2,
    "lost": 5,
    "production": 4,
}
FEATURE_NAMES = (
    "minute / 6",
    *(f"own race {race}" for race in OWN_RACES),
    *(f"group {group}" for group in GROUPS),
    *(f"signed log1p({name} / {scale})" for name, scale in BEFORE_SCALES.items()),
    *(f"{name} missing" for name in BEFORE_SCALES),
)
SEED = 1700
PRIOR_STRENGTH = 10


def external_rust_standard(row):
    return row["group"] == "Rust standard" and not row["self"]


def condition(row):
    return row["mu"][0], row["group"], row["minute"]


def features(row):
    race, group, minute = condition(row)
    before = row["before"]
    amounts = []
    missing = []
    for name, scale in BEFORE_SCALES.items():
        value = before.get(name)
        if value is not None and not isfinite(value):
            raise ValueError(f"Nonfinite {name} in replay {row['id']}")
        missing.append(value is None)
        scaled = 0 if value is None else value / scale
        amounts.append(copysign(log1p(abs(scaled)), scaled))
    return [
        minute / 6,
        *(race == name for name in OWN_RACES),
        *(group == name for name in GROUPS),
        *amounts,
        *missing,
    ]


def split(rows):
    """Select about one fifth of replay IDs within each target-coverage group."""
    all_ids = {row["id"] for row in rows}
    target = {row["id"] for row in rows if external_rust_standard(row)}
    held = set()
    for cohort in (target, all_ids - target):
        # A single game cannot provide both train and held examples.
        if len(cohort) < 2:
            continue
        order = sorted(
            cohort, key=lambda mid: sha256(f"{SEED}:{mid}".encode()).digest()
        )
        held.update(order[: max(1, len(order) // 5)])
    return (
        [row for row in rows if row["id"] not in held],
        [row for row in rows if row["id"] in held],
    )


def score(examples):
    by_game = defaultdict(list)
    for row in examples:
        by_game[row["id"]].append(row)
    report = {
        "games": len(by_game),
        "windows": len(examples),
        "positive_windows": sum(row["label"] for row in examples),
        "brier": {},
        "window_brier": {},
    }
    for method in ("neural", "train_frequency", "conditioned"):
        if not examples or any(row[method] is None for row in examples):
            report["brier"][method] = None
            report["window_brier"][method] = None
            continue
        games = [
            [(row[method] - row["label"]) ** 2 for row in game]
            for game in by_game.values()
        ]
        report["brier"][method] = mean(mean(game) for game in games)
        report["window_brier"][method] = mean(e for game in games for e in game)
    return report


def _fit(x, y, held):
    import torch

    tensors = [torch.tensor(values, dtype=torch.float32) for values in (x, y, held)]
    _, weights = risk.fit(*tensors, seed=SEED)
    return weights


def train(rows):
    """Return a JSON-compatible offline checkpoint and replay-level validation."""
    rows = sorted(rows, key=lambda row: (row["id"], row["side"], row["minute"]))
    if any(row["label"] not in (0, 1) for row in rows):
        raise ValueError("Growth labels must be binary")
    training, held = split(rows)
    y = [row["label"] for row in training]
    prior = mean(y) if y else None
    bins = defaultdict(list)
    for row in training:
        bins[condition(row)].append(row["label"])

    weights = None
    status = "ok"
    held_x = [features(row) for row in held]
    if not held:
        status = "no held games"
    elif len(set(y)) < 2:
        status = "training needs both labels"
    else:
        weights = _fit([features(row) for row in training], y, held_x)

    examples = []
    target = []
    for row, values in zip(held, held_x, strict=True):
        bucket = bins[condition(row)]
        example = {
            **{key: row[key] for key in ("id", "side", "minute", "label")},
            "external_rust_standard": external_rust_standard(row),
            "neural": risk.predict_values(weights, values) if weights else None,
            "train_frequency": prior,
            "conditioned": (
                (sum(bucket) + PRIOR_STRENGTH * prior) / (len(bucket) + PRIOR_STRENGTH)
                if prior is not None
                else None
            ),
        }
        examples.append(example)
        if example["external_rust_standard"]:
            target.append(example)

    return {
        "status": status,
        "seed": SEED,
        "feature_names": list(FEATURE_NAMES),
        "weights": weights,
        "training": {
            "game_ids": sorted({row["id"] for row in training}),
            "windows": len(training),
            "positive_windows": sum(y),
        },
        "held": {
            "game_ids": sorted({row["id"] for row in held}),
            "all": score(examples),
            "external_rust_standard": score(target),
            "examples": examples,
        },
    }
