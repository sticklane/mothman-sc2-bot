"""Forecast enemy-credited worker deaths within 240 loops of observed contact."""

import argparse
import json
from collections import Counter
from math import dist, exp, log1p
from pathlib import Path

from map_orders import MOBILE, landmarks, positions, pro_games, zone
from map_orders import contact as local_contact
from motion_advisor import binary_scores, split_pro
from native_opening import sha256
from play_review import save

HORIZON = 240
WORKERS = {"scv", "probe", "drone", "droneburrowed"}
UNIT_TYPES = sorted(MOBILE)
COUNTS = (
    "distance",
    *(
        f"{team}_{role}_{radius}"
        for team in ("ally", "enemy")
        for radius in (4, 12)
        for role in ("workers", "others")
    ),
    *UNIT_TYPES,
)


def neighborhood(point, tag, allies, enemies):
    """Only current mobile units. An ally other than a worker need not be armed."""
    friends = [
        (name, d)
        for other, name, pos in allies
        if other != tag and (d := dist(point, pos)) <= 12
    ]
    foes = [(name, d) for name, pos in enemies if (d := dist(point, pos)) <= 12]
    if not foes:
        return None
    types = Counter(name for name, _ in foes)
    counts = [
        sum(d <= radius and (name in WORKERS) == worker for name, d in units)
        for units in (friends, foes)
        for radius in (4, 12)
        for worker in (True, False)
    ]
    return {"distance": min(d for _, d in foes), "counts": counts, "types": types}


def continuous(local):
    if not local:
        raise ValueError("rebuild drill observations with worker neighborhoods")
    values = [
        local["distance"],
        *local["counts"],
        *(local["types"].get(k, 0) for k in UNIT_TYPES),
    ]
    if len(values) != len(COUNTS):
        raise ValueError("wrong worker neighborhood dimension")
    return tuple(map(log1p, values))


def deaths(events):
    return {victim: tick for tick, kind, _, _, victim, *_ in events if kind == "kill"}


def outcome(tick, end, death):
    if tick + HORIZON > end or (death is not None and death <= tick):
        return None
    return death is not None and death <= tick + HORIZON


def features(matchup, worker, contact):
    # The same fields are available before an order in replays and live drills.
    enemy, band, friends, foes = contact
    return (band, worker, matchup, enemy, friends, foes)


def examples(root, *, context=False):
    for digest, group, data, _ in pro_games(root):
        killed = deaths(data["events"])
        sites = landmarks(data["units"])
        if (
            any(not a or a[0][0] != 0 for a in sites.values())
            or sites[1][0][1] == sites[2][0][1]
        ):
            continue
        frames = positions(data)
        for side, matchup, split, end in group:
            for tick, frame in frames.items():
                if tick + HORIZON > end:
                    continue
                enemies = [
                    (v[1], v[2:])
                    for v in frame.values()
                    if v[0] == 3 - side and v[1] in MOBILE
                ]
                if not enemies:
                    continue
                allies = [
                    (tag, v[1], v[2:])
                    for tag, v in frame.items()
                    if v[0] == side and v[1] in MOBILE
                ]
                friends = [(tag, pos) for tag, _, pos in allies]
                for tag, name, point in allies:
                    if name not in ("scv", "probe", "drone") or not zone(
                        point, side, tick, sites
                    ).startswith("own base "):
                        continue
                    last = data["units"][str(tag)][5]
                    if last is not None and last <= tick:
                        continue
                    contact = local_contact(point, tag, friends, enemies)
                    label = outcome(tick, end, killed.get(tag))
                    if contact[0] and label is not None:
                        values = features(matchup, name, contact)
                        if context:
                            values += continuous(
                                neighborhood(point, tag, allies, enemies)
                            )
                        yield split, digest, values, label


def fit(train, *, extra=0, penalty=1):
    """Regularized logistic regression. Store just the coefficients for scoring."""
    import torch
    from torch.nn.functional import binary_cross_entropy_with_logits

    columns = sorted(
        {key for _, _, values, _ in train for key in enumerate(values[:6])}
    )
    index = {key: i for i, key in enumerate(columns)}
    x = torch.zeros(len(train), len(columns) + extra, dtype=torch.float64)
    for i, (_, _, values, _) in enumerate(train):
        x[i, [index[key] for key in enumerate(values[:6])]] = 1
    if extra:
        x[:, len(columns) :] = torch.tensor(
            [row[2][6 : 6 + extra] for row in train], dtype=x.dtype
        )
    y = torch.tensor([r[-1] for r in train], dtype=x.dtype)
    w = torch.zeros(x.size(1) + 1, dtype=x.dtype, requires_grad=True)
    optimizer = torch.optim.LBFGS([w], max_iter=80, line_search_fn="strong_wolfe")

    def loss():
        optimizer.zero_grad()
        error = binary_cross_entropy_with_logits(x @ w[1:] + w[0], y, reduction="sum")
        total = error + 0.5 * penalty * w[1:].square().sum()
        total.backward()
        return total

    optimizer.step(loss)
    bias, *weights = w.detach().tolist()
    return {
        "bias": bias,
        "terms": [
            (*key, v) for key, v in zip(columns, weights[: len(columns)], strict=True)
        ],
        **(
            {"numeric": weights[len(columns) :], "columns": COUNTS[:extra]}
            if extra
            else {}
        ),
    }


def predict(model, values):
    numeric = model.get("numeric", ())
    if numeric and tuple(model["columns"]) != COUNTS[: len(numeric)]:
        raise ValueError("incompatible worker model columns")
    offset = sum(
        a * b for a, b in zip(numeric, values[6 : 6 + len(numeric)], strict=True)
    )
    return 1 / (
        1
        + exp(
            -model["bias"]
            - offset
            - sum(w for i, key, w in model["terms"] if values[i] == key)
        )
    )


def report(model, rows):
    return {
        "games": len({r[1] for r in rows}),
        **{
            key: binary_scores(
                [(predict(model[key], values), label) for _, _, values, label in rows]
            )
            for key in ("risk", "distance", "context")
            if key in model
        },
    }


def train_model(rows):
    train, valid = split_pro(rows)
    model = {
        "train_games": sorted({r[1] for r in train}),
        "training_samples": len(train),
        "training_deaths": sum(r[-1] for r in train),
        "risk": fit(train),
        "distance": fit([(s, h, values[:1], label) for s, h, values, label in train]),
    }
    if len(train[0][2]) > 6:
        model["context"] = fit(train, extra=len(COUNTS), penalty=10)
    model["validation"] = report(model, valid)
    model["nearest_enemy"] = Counter(r[2][3] for r in train)
    return model


def on_drills(model, games):
    rows, cases = [], []
    training = set(model["train_games"])
    seen = set()
    for game in games:
        digest = game["replay"]
        if digest in training or digest in seen:
            raise ValueError("duplicate or training replay")
        seen.add(digest)
        first = []
        for s in game["samples"]:
            if (
                s["tick"] != game["start"]
                or s["role"] != "miner"
                or not s["zone"].startswith("own base ")
                or not s["contact"][0]
                or s["killed"] is None
            ):
                continue
            values = features(game["matchup"], s["unit"], s["contact"])
            if "context" in model:
                values += continuous(s.get("neighborhood"))
            rows.append(("drill", digest, values, s["killed"]))
            first.append(
                {
                    "tag": s["tag"],
                    "contact": s["contact"],
                    "risk": predict(model["risk"], values),
                    "distance": predict(model["distance"], values),
                    "killed": s["killed"],
                    **(
                        {"context": predict(model["context"], values)}
                        if "context" in model
                        else {}
                    ),
                }
            )
        cases.append(
            {
                "case": game["case"],
                "replay": digest,
                "tick": game["start"],
                "exposures": first,
            }
        )
    return {"scores": report(model, rows), "games": cases}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    train = commands.add_parser("train")
    train.add_argument("runtime", type=Path)
    train.add_argument("model", type=Path)
    train.add_argument("--context", action="store_true")
    score = commands.add_parser("score")
    score.add_argument("model", type=Path)
    score.add_argument("drills", type=Path)
    score.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.action == "train":
        save(
            args.model,
            json.dumps(
                train_model(examples(args.runtime, context=args.context)), indent=2
            ),
        )
    else:
        result = on_drills(
            json.loads(args.model.read_bytes()),
            json.loads(args.drills.read_bytes())["games"],
        )
        result.update(weights=sha256(args.model), drills=sha256(args.drills))
        save(args.output, json.dumps(result, indent=2))
