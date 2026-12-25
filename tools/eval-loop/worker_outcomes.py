"""Fit worker loss differences on matched SC2 trials. Hold out whole maps."""

import argparse
import json
from collections import Counter, defaultdict
from math import dist
from pathlib import Path
from statistics import mean

from map_orders import contact
from native_opening import sha256
from play_review import save
from worker_choice import ACTIONS, BANE, BUILD, HORIZON, LING, RELEASE, STEP
from worker_risk import continuous, features, neighborhood, predict

UNITS = {45: "scv", 84: "probe", 104: "drone", LING: "zergling", BANE: "baneling"}


def inputs(context, risk):
    """Use only the visible initial positions and the selected group."""
    positions = context["positions"]
    workers = [
        (tag, UNITS[positions[tag][0]], positions[tag][1:]) for tag in context["slots"]
    ]
    allies = [(tag, pos) for tag, _, pos in workers]
    enemies = [
        (UNITS[kind], pos) for kind, *pos in positions.values() if kind in (LING, BANE)
    ]
    group = set(map(str, context["selected"]))
    selected = [pos for tag, pos in allies if tag in group]
    focus = positions[str(context["orders"]["target"][0][2])][1:]
    patch = positions[str(context["orders"]["mineral"][0][2])][1:]
    unit = workers[0][1]
    values = {
        "scv": unit == "scv",
        "probe": unit == "probe",
        "drone": unit == "drone",
        "banelings": sum(name == "baneling" for name, _ in enemies),
        "zerglings": sum(name == "zergling" for name, _ in enemies),
        "contact_distance": mean(dist(focus, pos) for pos in selected),
        "exit_distance": mean(dist(patch, pos) for pos in selected),
        "nearest_distance": min(dist(pos, e) for pos in selected for _, e in enemies),
    }
    if risk:
        forecasts = []
        matchup = {"scv": "TvZ", "probe": "PvZ", "drone": "ZvZ"}[unit]
        for tag, name, pos in workers:
            if tag not in group:
                continue
            local = neighborhood(pos, tag, workers, enemies)
            if not local:
                raise ValueError("worker outside the pro contact model")
            x = features(
                matchup, name, contact(pos, tag, allies, enemies)
            ) + continuous(local)
            forecasts.append(predict(risk["context"], x))
        values.update(pro_mean=mean(forecasts), pro_max=max(forecasts))
    return values


def check_orders(context, action, result):
    """Require evidence of the command in the next observed order queue."""
    queues = result["first_orders"]
    if set(queues) != set(map(str, context["selected"])):
        raise ValueError("missing worker at first observation")
    gathers = (295, 298, 1183, 3666)
    for queue in queues.values():
        if action == "mine":
            observed = any(
                code in (*gathers, 296, 299, 1184, 3667) for code, _ in queue
            )
        else:
            ((_, ability, target),) = context["orders"][action]
            if action == "mineral":
                observed = any(code in gathers and tag == target for code, tag in queue)
            else:
                tag = target if action == "target" else 0
                observed = [ability, tag] in queue
        if not observed:
            raise ValueError(f"{action} missing from first worker orders")


def paired(paths):
    groups = defaultdict(dict)
    for p in paths:
        data = json.loads(p.read_bytes())
        c = data["context"]
        if (
            data["status"] != "verified"
            or data["build"] != BUILD
            or len(c["prefix"]) != RELEASE // STEP
        ):
            raise ValueError(f"unverified trial {p}")
        case = data["case"]
        key = (data["map_sha256"], c["prefix"][-1])
        pair = groups[key]
        if case["pursue"] in pair:
            raise ValueError(f"duplicate trial {p}")
        if set(data["results"]) != set(ACTIONS):
            raise ValueError("incomplete action set")
        for action, result in data["results"].items():
            check_orders(c, action, result)
            if len(result["losses"]) != final(data, action)["lost"]:
                raise ValueError("worker losses disagree")
            if (
                len(result["states"]) != HORIZON // STEP
                or bool(result["pursuit"]) != case["pursue"]
            ):
                raise ValueError("incomplete follow-up or pursuit")
        pair[case["pursue"]] = data
    rows = []
    for (_, digest), pair in groups.items():
        if set(pair) != {True, False}:
            raise ValueError(f"missing paired attack for {digest}")
        a, b = pair[False], pair[True]
        if a["context"] != b["context"] or a["case"] | {"pursue": True} != b["case"]:
            raise ValueError("different starting conditions")
        rows.append((a, b))
    if not rows:
        raise ValueError("no trials")
    return rows


def final(row, action):
    return row["results"][action]["steps"][str(HORIZON)]


def losses(pair):
    return [mean(final(row, k)["lost"] for row in pair) for k in ACTIONS]


def fit(pairs, risk):
    import numpy as np

    contexts = [inputs(a["context"], risk) for a, _ in pairs]
    keys = list(contexts[0])
    x = np.array([[r[k] for k in keys] for r in contexts], dtype=float)
    center = x.mean(axis=0)
    scale = x.std(axis=0)
    scale[scale < 1e-8] = 1
    x = (x - center) / scale
    y = np.array([losses(pair) for pair in pairs], dtype=float)
    # Center within each situation to model the effect of changing the order.
    y -= y.mean(axis=1, keepdims=True)
    penalty = len(x)
    w = np.linalg.solve(
        x.T @ x + np.eye(len(keys)) * penalty, x.T @ (y - y.mean(axis=0))
    )
    return {
        "columns": keys,
        "mean": center.tolist(),
        "scale": scale.tolist(),
        "penalty": penalty,
        "weights": w.tolist(),
        "bias": y.mean(axis=0).tolist(),
        "actions": ACTIONS,
    }


def estimate(model, context, risk):
    values = inputs(context, risk)
    z = [
        (values[key] - center) / scale
        for key, center, scale in zip(
            model["columns"], model["mean"], model["scale"], strict=True
        )
    ]
    return {
        k: b + sum(a * w[i] for a, w in zip(z, model["weights"], strict=True))
        for i, (k, b) in enumerate(zip(model["actions"], model["bias"], strict=True))
    }


def compare(train, test, risk):
    if not risk or "context" not in risk:
        raise ValueError("use the pro risk model trained with --context")
    if {a["map_sha256"] for a, _ in train} & {a["map_sha256"] for a, _ in test}:
        raise ValueError("hold out a separate map")
    if (
        len(
            {
                (a["case"]["resume"], a["case"]["pull"], a["case"].get("defend", False))
                for a, _ in train + test
            }
        )
        != 1
    ):
        raise ValueError("mixed group size or recovery policy")
    models = {"local": fit(train, None), "with_pro": fit(train, risk)}
    fixed = ACTIONS[min(range(len(ACTIONS)), key=models["local"]["bias"].__getitem__)]
    totals = defaultdict(Counter)
    cases = []
    for pair in test:
        a, b = pair
        predictions = {
            key: estimate(m, a["context"], risk if key == "with_pro" else None)
            for key, m in models.items()
        }
        chosen = {k: k for k in ACTIONS}
        chosen["best_fixed"] = fixed
        chosen.update(
            {k: min(scores, key=scores.get) for k, scores in predictions.items()}
        )
        actual = dict(zip(ACTIONS, losses(pair), strict=True))
        for name, k in chosen.items():
            for row in pair:
                t = final(row, k)
                totals[name].update(
                    lost=t["lost"],
                    minerals=t["minerals"],
                    mining=t["mining"],
                    hall_hp=t["hall_hp"],
                )
        cases.append(
            {
                "case": {k: v for k, v in a["case"].items() if k != "pursue"},
                "observation": a["context"]["prefix"][-1],
                "relative_loss_predictions": predictions,
                "chosen": chosen,
                "observed_mean_lost": actual,
                "through": {k: final(a, k) for k in ACTIONS},
                "pursuit": {k: final(b, k) for k in ACTIONS},
            }
        )
    return {
        "training_positions": len(train),
        "test_positions": len(test),
        "models": models,
        "best_fixed": fixed,
        "totals": totals,
        "cases": cases,
    }


def recovery(mining, defense):
    """Allow only the follow-up policy to change after the common prefix."""

    def index(pairs):
        return {(a["map_sha256"], a["context"]["prefix"][-1]): (a, b) for a, b in pairs}

    before, after = index(mining), index(defense)
    if not before or before.keys() != after.keys():
        raise ValueError("different starting positions")
    totals = {k: {"gather": Counter(), "defend": Counter()} for k in ACTIONS}
    for key, pair in before.items():
        for a, b in zip(pair, after[key], strict=True):
            if (
                a["case"].get("defend")
                or a["case"] | {"defend": True} != b["case"]
                or a["context"] != b["context"]
            ):
                raise ValueError("different setup or wrong recovery policy")
            count = a["case"]["resume"] // STEP
            for k in ACTIONS:
                if (
                    a["results"][k]["states"][:count]
                    != b["results"][k]["states"][:count]
                ):
                    raise ValueError("diverged before recovery order")
                for name, row in (("gather", a), ("defend", b)):
                    totals[k][name].update(final(row, k))
    return {
        "positions": len(before),
        "attacks_per_order": 2 * len(before),
        "totals": totals,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    train = commands.add_parser("train")
    train.add_argument("risk", type=Path)
    follow = commands.add_parser("recovery")
    for command, left, right in (
        (train, "train", "test"),
        (follow, "gather", "defend"),
    ):
        command.add_argument("output", type=Path)
        for name in (left, right):
            command.add_argument("--" + name, nargs="+", required=True, type=Path)
    args = parser.parse_args()
    if args.action == "train":
        report = compare(
            paired(args.train), paired(args.test), json.loads(args.risk.read_bytes())
        )
        report["risk"] = sha256(args.risk)
    else:
        report = recovery(paired(args.gather), paired(args.defend))
    for name, paths in vars(args).items():
        if isinstance(paths, list):
            report[name] = [sha256(p) for p in paths]
    save(args.output, json.dumps(report, indent=2))
