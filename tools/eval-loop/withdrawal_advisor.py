"""Learn when exposed units receive orders away from a contact threat."""

import argparse
import json
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from itertools import combinations
from math import dist, exp
from pathlib import Path

from formation_advisor import (
    decode_game,
    outcomes,
    verified_trials,
    withdrawal_metadata,
    withdrawal_report,
)
from pair_events import tag
from study_formations import net_trade, sha, write_json
from withdrawal_pairs import encounters, match, native_start


def features(actors, threats, actor):
    """Same local geometry from pro tracker samples and observed SC2 starts."""
    kind, point = actors[actor]
    nearest = min(threats, key=lambda p: (dist(point, p), p))
    gap = dist(point, nearest)
    peers = [p for k, (_, p) in actors.items() if k != actor and dist(point, p) <= 6]
    return {
        "unit": kind,
        "gap": gap,
        "threats": sum(dist(point, p) <= 6 for p in threats),
        "nearby": len(peers),
        "packed": sum(dist(point, p) <= 2.2 for p in peers),
        "ahead": sum(dist(nearest, p) < gap for p in peers),
    }


def examples(actors, threats, actions, lost):
    # One label per unit. No order gives no evidence of the intended direction.
    seen = set()
    for action in match(actors, threats, actions, lost)["actions"]:
        for actor in action["local"]:
            if actor not in seen:
                seen.add(actor)
                yield {
                    "features": features(actors, threats, actor),
                    "order": action["kind"],
                    "away": actor in action["away"],
                }


def extract(path):
    header, tracker, commands, data = decode_game(path)
    deaths = {
        tag(e): e["_gameloop"]
        for e in tracker
        if e["_event"].endswith(".SUnitDiedEvent")
    }
    rows = []
    for tick, side, actors, threats, actions, lost in encounters(
        data, commands, deaths, header["m_elapsedGameLoops"], "Baneling"
    ):
        rows.extend(
            {"tick": tick, "side": side, **r}
            for r in examples(actors, threats, actions, lost)
        )
    return sha(path), rows


def corpus(paths, jobs):
    with ProcessPoolExecutor(jobs) as pool:
        games = dict(pool.map(extract, paths))
    if not games or len(games) != len(paths):
        raise ValueError("expected distinct pro games")
    return games


NUMERIC = ("gap", "threats", "nearby", "packed", "ahead")


def vector(row, units):
    return [row[k] for k in NUMERIC] + [int(row["unit"] == u) for u in units]


def fit(games, excluded):
    """Ridge logistic regression with one total weight per replay."""
    import numpy as np

    train = {k: v for k, v in games.items() if k not in excluded and v}
    rows = [r for group in train.values() for r in group]
    units = sorted({r["features"]["unit"] for r in rows})
    if len({r["away"] for r in rows}) != 2:
        raise ValueError("need both order classes outside the drill sources")
    x = np.array([vector(r["features"], units) for r in rows], dtype=float)
    y = np.array([r["away"] for r in rows], dtype=float)
    w = np.array([1 / len(group) for group in train.values() for _ in group])
    mean = np.average(x, axis=0, weights=w)
    scale = np.sqrt(np.average((x - mean) ** 2, axis=0, weights=w)).clip(min=1.0)
    x = np.column_stack([np.ones(len(x)), (x - mean) / scale])
    penalty = np.eye(x.shape[1])
    penalty[0, 0] = 0
    beta = np.zeros(x.shape[1])
    for _ in range(30):
        p = 1 / (1 + np.exp(-x @ beta))
        gradient = x.T @ (w * (p - y)) + penalty @ beta
        hessian = (x.T * (w * p * (1 - p))) @ x + penalty
        step = np.linalg.solve(hessian, gradient)
        beta -= step
        if np.linalg.norm(step) < 1e-8:
            break
    else:
        raise ValueError("withdrawal fit failed to converge")
    coefficients = beta[1:] / scale
    return {
        "train_games": sorted(train),
        "orders": len(rows),
        "base_rate": float(np.average(y, weights=w)),
        "units": units,
        "coefficients": coefficients.tolist(),
        "intercept": float(beta[0] - mean @ coefficients),
    }


def predict(model, row):

    logit = model["intercept"] + sum(
        a * b
        for a, b in zip(model["coefficients"], vector(row, model["units"]), strict=True)
    )
    if logit < 0:
        return exp(logit) / (1 + exp(logit))
    return 1 / (1 + exp(-logit))


def evaluate_orders(model, games, sources):
    if set(model["train_games"]) & sources:
        raise ValueError("drill source used in training")
    scores = []
    labels = Counter()
    for digest in sorted(sources):
        group = games[digest]
        if not group:
            continue
        errors = []
        for row in group:
            prob = predict(model, row["features"])
            away = row["away"]
            labels[("away" if away else "other", prob > 0.5)] += 1
            errors.append(((prob - away) ** 2, (model["base_rate"] - away) ** 2))
        scores.append([sum(vals) / len(group) for vals in zip(*errors)])
    return {
        "sources": len(sources),
        "labeled_games": len(scores),
        "orders": labels.total(),
        "away": labels["away", True] + labels["away", False],
        "true_positive": labels["away", True],
        "false_positive": labels["other", True],
        "brier": sum(e[0] for e in scores) / len(scores) if scores else None,
        "constant_brier": sum(e[1] for e in scores) / len(scores) if scores else None,
    }


def exposed_pair(model, actors, threats):
    """Two nearby defenders exposed to the same threat must predict a pullback."""

    scores = {
        k: predict(model, features(actors, threats, k)) if model is not None else 1.0
        for k in actors
    }
    for threat in threats:
        close = [k for k in actors if dist(actors[k][1], threat) <= 6]
        for a, b in combinations(close, 2):
            if (
                min(scores[a], scores[b]) > 0.5
                and dist(actors[a][1], actors[b][1]) <= 4
            ):
                return [a, b]
    return []


def decision(model, fronts):
    return [exposed_pair(model, *native_start(f, "Baneling")) for f in fronts]


def score(model, games, studies):
    failures = []
    choices = []
    keys = set()
    for f, trial, config, delta in verified_trials(studies, failures):
        arm = config["alternative"]
        if arm != "covered-withdrawal" or not f["key"].startswith("pro"):
            raise ValueError("expected pro covered withdrawal study")
        digest = f["key"][3:]
        keys.add(digest)
        base = trial["defend"]["fronts"]
        meta = withdrawal_metadata(f, trial, config)
        pairs = decision(model, base)
        trade = net_trade(delta["score"], include_friendly_fire=True)
        if trade is None:
            raise ValueError("missing paired score")
        choices.append(
            {
                "key": f["key"],
                "tick": f["tick"],
                "anchor": f["contact"]["anchor"],
                **meta,
                "pairs": pairs,
                "picked": any(pairs),
                "alternative_trade": trade,
                "alternative_deaths": delta["totals"]["guard_deaths"],
                "geometry_only": any(decision(None, base)),
            }
        )
    report = withdrawal_report(choices, "exposed_pair")
    report["geometry_only"] = outcomes([c for c in choices if c["geometry_only"]])
    return {
        "orders": evaluate_orders(model, games, keys),
        "outcomes": report,
        "unpaired": failures,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode", required=True)
    extract_cmd = sub.add_parser("extract")
    extract_cmd.add_argument("manifest", type=Path)
    extract_cmd.add_argument("samples", type=Path)
    extract_cmd.add_argument("--jobs", type=int, default=3)
    train = sub.add_parser("train")
    train.add_argument("samples", type=Path)
    train.add_argument("model", type=Path)
    train.add_argument("fixtures", nargs="+", type=Path)
    test = sub.add_parser("score")
    test.add_argument("samples", type=Path)
    test.add_argument("model", type=Path)
    test.add_argument("out", type=Path)
    test.add_argument("studies", nargs="+", type=Path)
    args = parser.parse_args()
    if args.mode == "extract":
        games = corpus(
            list(map(Path, json.loads(args.manifest.read_bytes()))), args.jobs
        )
        write_json(args.samples, games)
    elif args.mode == "train":
        excluded = set()
        for path in args.fixtures:
            key = json.loads(path.read_bytes())["key"]
            if not key.startswith("pro"):
                parser.error("expected pro fixture")
            excluded.add(key[3:])
        games = json.loads(args.samples.read_bytes())
        if not excluded.issubset(games):
            parser.error("drill replay missing from manifest")
        model = fit(games, excluded)
        model["sample_sha256"] = sha(args.samples)
        write_json(args.model, model)
        print(len(model["train_games"]), "training games,", model["orders"], "orders")
    else:
        model = json.loads(args.model.read_bytes())
        if model["sample_sha256"] != sha(args.samples):
            parser.error("changed pro samples")
        result = score(
            model,
            json.loads(args.samples.read_bytes()),
            args.studies,
        )
        write_json(
            args.out,
            dict(
                result, weights=sha(args.model), studies=[sha(p) for p in args.studies]
            ),
        )
        print(result["orders"], result["outcomes"]["exposed_pair"])
