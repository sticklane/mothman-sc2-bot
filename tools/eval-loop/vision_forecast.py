"""Test how much player vision adds to defense forecasts in AI Arena replays."""

import argparse
import json
from collections import Counter, defaultdict
from math import dist, log1p
from pathlib import Path
from statistics import mean

import decision_risk as risk
from decision_mining import contact_type
from defense_vision import LOOKBACK, samples
from loop import digest, read
from play_review import FLYING_HALLS, HALLS
from situations import RADIUS, SCOUTS, STATIC, WORKERS

# Support and transports stay in the force. Do not count resource collectors,
# production intermediates or scouts as a combat group.
EXCLUDE = SCOUTS | {"MULE", "Larva", "Egg"}
ARMS = ("tracker", "workers", "vision")


def included(name):
    return contact_type(name) not in EXCLUDE and not name.endswith("Cocoon")


def other_sites(units, center):
    """Require exclusive sight of different units around distinct, live halls."""
    halls = {
        (int(x), int(y)): (x, y)
        for _, enemy, name, x, y, _, air, ready, *_ in units
        if not enemy and ready and not air and name in HALLS - FLYING_HALLS
    }
    here = tuple(map(int, center))
    if here not in halls or len(halls) < 2:
        return []
    forces = defaultdict(Counter)
    for _, enemy, name, x, y, building, _, ready, *_ in units:
        if not enemy or building or not ready or not included(name):
            continue
        sites = [key for key, xy in halls.items() if dist(xy, (x, y)) <= RADIUS]
        if len(sites) == 1:
            forces[sites[0]][contact_type(name)] += 1
    if here not in forces:
        return []
    return [
        {"xy": list(k), "types": dict(v)}
        for k, v in sorted(forces.items())
        if k != here
    ]


def local(units, center):
    hall = False
    workers = []
    force = [[], []]
    static = [[], []]
    for u in units:
        _, enemy, name, x, y, building, _, ready, *_ = u
        if dist((x, y), center) > RADIUS or not ready:
            continue
        if (
            not enemy
            and name in HALLS - FLYING_HALLS
            and not u[6]
            and (int(x), int(y)) == tuple(map(int, center))
        ):
            hall = True
        if not enemy and name in WORKERS:
            workers.append(u)
        elif building:
            if name in STATIC:
                static[enemy].append(name)
        elif included(name):
            force[enemy].append(u)

    def group(team):
        nearest = min(
            (dist(u[3:5], w[3:5]) for u in team for w in workers), default=None
        )
        return {
            "types": dict(Counter(contact_type(u[2]) for u in team)),
            "air": sum(u[6] for u in team),
            "hp": sum(u[8] for u in team),
            "worker_distance": nearest,
        }

    return {
        "hall": hall,
        "workers": len(workers),
        "hurt": sum(w[8] < w[9] for w in workers),
        "ours": group(force[0]),
        "theirs": group(force[1]),
        "static": static,
        "other_sites": other_sites(units, center),
    }


def features(site, threat):
    values = {"workers": log1p(site["workers"]), "hurt": log1p(site["hurt"])}
    for i, k in enumerate(("ours", "theirs")):
        group = site[k]
        d = group["worker_distance"]
        values.update(
            {
                k + "_units": log1p(sum(group["types"].values())),
                k + "_air": log1p(group["air"]),
                k + "_health": log1p(group["hp"] / 100),
                k + "_static": log1p(len(site["static"][i])),
                k + "_proximity": 0 if d is None else 1 - d / (2 * RADIUS),
            }
        )
    values["other_sites"] = log1p(len(site["other_sites"]))
    values["lead"] = log1p(site["theirs"]["types"].get(threat, 0))
    return values


def hall_deaths(kills, side, tick, center):
    """Only enemy-credited deaths at this site, strictly after contact."""
    return [
        t
        for t, s, n, x, y, *_ in kills
        if s == side
        and n in HALLS - FLYING_HALLS
        and (x, y) == tuple(center)
        and tick < t <= tick + risk.WINDOW
    ]


def window(mid, replay, row, prior, current, kills):
    ctx = json.loads(row["context"])
    outcome = json.loads(row["outcome"])
    t = row["tick"]
    center = [row["x"], row["y"]]
    return {
        "mid": mid,
        "key": [replay, row["side"], row["seq"]],
        "split": row["split"],
        "entry": row["name"],
        "match": row["matchup"],
        "tick": t,
        "xy": center,
        "site": ctx["site"],
        "threat": ctx["threat"],
        "parallel": ctx["parallel"],
        "busy": not ctx["scout"] and any(ctx["parallel"]),
        "sample": ctx["sample"],
        "tracker": risk.features(row["matchup"], t, ctx),
        "prior": local(prior, center),
        "current": local(current, center),
        "lost": outcome["worker"][0],
        "hit": ctx["hit"],
        "buildings_lost": outcome["building"][0],
        "units_lost": outcome["unit"],
        "hall_deaths": hall_deaths(kills, row["side"], t, center),
        "result": row["result"],
    }


def inputs(row, arm):
    # Mask channels instead of changing the network width. Shared inputs
    # receive identical initial weights in every arm of the same seed.
    values = list(row["tracker"])
    for moment in ("prior", "current"):
        for name, v in features(row[moment], row["threat"]).items():
            use = arm == "vision" or (arm == "workers" and name in ("workers", "hurt"))
            values.append(v if use else 0.0)
    return values


def coverage(rows):
    empty = [r for r in rows if not r["sample"][1]]

    def enemy(r, moment):
        return bool(r[moment]["theirs"]["types"])

    return {
        "games": len({r["key"][0] for r in rows}),
        "windows": len(rows),
        "tracker_empty": len(empty),
        "visible_despite_empty": sum(enemy(r, "current") for r in empty),
        "prior_only_despite_empty": sum(
            enemy(r, "prior") and not enemy(r, "current") for r in empty
        ),
        "visible": sum(enemy(r, "current") for r in rows),
        "distinct_sites": sum(bool(r["current"]["other_sites"]) for r in rows),
        "staffed": sum(bool(r["current"]["workers"]) for r in rows),
    }


def impact(rows):
    """Do not credit a defense just because the worker line survived."""
    losses = {(r["key"][0], t, *r["xy"]): r for r in rows for t in r["hall_deaths"]}
    quiet = [r for r in losses.values() if not r["lost"] and not r["hit"]]
    return {
        "hall_deaths": len(losses),
        "without_worker_loss": len(quiet),
        "in_wins": sum(r["result"] == 1 for r in quiet),
        "examples": [r["key"] for r in quiet],
    }


def measure(held, predictions, target):
    errors = defaultdict(list)
    for row, p in zip(held, predictions, strict=True):
        errors[row["key"][0]].append((p - int(bool(row[target]))) ** 2)
    return {k: mean(v) for k, v in errors.items()}


def compare(rows, seeds, target="lost"):
    import torch

    train = [r for r in rows if r["split"] == "train"]
    held = [r for r in rows if r["split"] == "validation"]
    if not held or len({bool(r[target]) for r in train}) < 2:
        raise ValueError("need held-out games and both training labels")
    if {r["key"][0] for r in train} & {r["key"][0] for r in held}:
        raise ValueError("overlapping replays")
    if not seeds or len(seeds) != len(set(seeds)):
        raise ValueError("need distinct seeds")
    torch.set_num_threads(1)
    slices = defaultdict(list)
    for i, r in enumerate(held):
        slices["all"].append(i)
        if r["busy"]:
            slices["busy"].append(i)
            if r["current"]["workers"]:
                slices["busy_staffed"].append(i)
            if not r["sample"][1]:
                slices["busy_empty_tracker"].append(i)
        else:
            slices["other"].append(i)
        if r["current"]["other_sites"]:
            slices["distinct_sites"].append(i)
    scores = defaultdict(lambda: defaultdict(list))
    weights = defaultdict(list)
    pooled = defaultdict(lambda: defaultdict(list))
    y = torch.tensor([bool(r[target]) for r in train], dtype=torch.float32)
    for arm in ARMS:
        x, v = [
            torch.tensor([inputs(r, arm) for r in group], dtype=torch.float32)
            for group in (train, held)
        ]
        for seed in seeds:
            pred, checkpoint = risk.fit(x, y, v, seed=seed)
            weights[arm].append(checkpoint)
            values = pred.tolist()
            for name, indices in slices.items():
                pooled[name][arm].append(
                    mean((values[i] - int(bool(held[i][target]))) ** 2 for i in indices)
                )
                scores[name][arm].append(
                    measure(
                        [held[i] for i in indices], [values[i] for i in indices], target
                    )
                )
    summary = {}
    for name, arms in scores.items():
        by_seed = {
            k: [mean(game.values()) for game in runs] for k, runs in arms.items()
        }
        summary[name] = {
            "games": len(arms["tracker"][0]),
            "windows": len(slices[name]),
            "game_brier": {k: mean(v) for k, v in by_seed.items()},
            "window_brier": {k: mean(v) for k, v in pooled[name].items()},
            "better_seeds": {
                k: sum(
                    a < b for a, b in zip(by_seed["vision"], by_seed[k], strict=True)
                )
                for k in ("tracker", "workers")
            },
        }
    return {
        "seeds": seeds,
        "summary": summary,
        "scores": scores,
        "weights": weights,
        "target": target,
    }


def input_names():
    example = local([], (0, 0))
    return risk.FEATURES + [
        f"{moment}_{key}"
        for moment in ("prior", "current")
        for key in features(example, "Unknown")
    ]


def unseen(rows, frozen, original):
    """Score only replays absent from every part of the frozen study."""
    if (
        frozen["inputs_sha256"] != digest(original)
        or frozen["features"] != input_names()
        or frozen["build"] != risk.ARENA_BUILD
        or frozen["horizon"] != risk.WINDOW
        or frozen["lookback"] != LOOKBACK
    ):
        raise ValueError("mismatched forecast or observations")
    known = {r["key"][0] for r in original}
    ids = {r["mid"] for r in original}
    fresh = [r for r in rows if r["key"][0] not in known and r["mid"] not in ids]
    if not fresh:
        raise ValueError("no new games to score")
    answer = {
        "frozen_sha256": digest(frozen),
        "games": sorted({r["mid"] for r in fresh}),
    }
    for model in (frozen, frozen["halls"]):
        target = model["target"]
        cohort = [r for r in fresh if target == "lost" or r["current"]["hall"]]
        if not cohort:
            continue
        scores = {}
        for arm, checkpoints in model["weights"].items():
            scores[arm] = [
                mean(
                    measure(
                        cohort,
                        [risk.predict_values(w, inputs(r, arm)) for r in cohort],
                        target,
                    ).values()
                )
                for w in checkpoints
            ]
        answer[target] = {
            "windows": len(cohort),
            "games": len({r["mid"] for r in cohort}),
            "game_brier": {k: mean(v) for k, v in scores.items()},
        }
    return answer


def study(arena, folder, dest, frozen=None):
    rows = [window(*sample) for sample in samples(arena, folder)]
    if frozen:
        checks = unseen(
            rows, read(frozen / "forecast.json"), read(frozen / "windows.json")
        )
        dest.mkdir()
        (dest / "unseen.json").write_text(json.dumps(checks, allow_nan=False))
        print(checks)
        return
    seeds = list(range(1700, 1705))
    report = compare(rows, seeds)
    # A standing town hall is observed at the decision tick. Do not score
    # an empty pad as a successful hold.
    halls = [r for r in rows if r["current"]["hall"]]
    report["halls"] = compare(halls, seeds, "hall_deaths")
    report.update(
        build=risk.ARENA_BUILD,
        lookback=LOOKBACK,
        horizon=risk.WINDOW,
        inputs_sha256=digest(rows),
        features=input_names(),
        impact=impact(rows),
        coverage={
            s: coverage([r for r in rows if r["busy"] and r["split"] == s])
            for s in ("train", "validation")
        },
    )
    dest.mkdir()
    for name, data in (("windows", rows), ("forecast", report)):
        (dest / f"{name}.json").write_text(json.dumps(data, allow_nan=False))
    for split, counts in report["coverage"].items():
        print(split, counts)
    for model in (report, report["halls"]):
        for name, score in model["summary"].items():
            print(
                model["target"],
                name,
                score["games"],
                "games",
                {k: round(v, 5) for k, v in score["game_brier"].items()},
                "seeds with lower game error",
                score["better_seeds"],
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("folder", type=Path)
    parser.add_argument("dest", type=Path)
    parser.add_argument(
        "--frozen",
        type=Path,
        help="only score new games using saved weights from an earlier study",
    )
    args = parser.parse_args()
    study(args.arena, args.folder, args.dest, args.frozen)
