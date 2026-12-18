"""Compare equally sized practice sets for defending multiple bases."""

import argparse
import json
import random
from collections import Counter, defaultdict
from math import log1p
from pathlib import Path
from statistics import mean

from decision_risk import fit
from loop import digest
from vision_forecast import features


def frames(rows):
    groups = defaultdict(list)
    for r in rows:
        groups[r["sha"], r["tick"]].append(r)
    return list(groups.values())


def vector(row):
    values = [row["health"], log1p(row["persisted"])]
    for key in ("prior", "current"):
        site = row[key]
        enemy = site["theirs"]["types"]
        # The leading type is derived from vision, never from a later kill.
        lead = max(enemy, key=lambda k: (enemy[k], k), default=None)
        values.extend(features(site, lead).values())
    return values


def distance(a, b):
    gap = sum(abs(x - y) for x, y in zip(vector(a), vector(b), strict=True))
    for side in ("ours", "theirs"):
        x, y = (r["current"][side]["types"] for r in (a, b))
        gap += sum(
            abs(log1p(x.get(k, 0)) - log1p(y.get(k, 0)))
            for k in sorted(x.keys() | y.keys())
        )
    return gap


def paired_distance(a, b):
    # Swapping main and natural should still find the same local fight.
    return min(distance(a[0], b[i]) + distance(a[1], b[1 - i]) for i in (0, 1))


def cover(anchors, candidates):
    """Greedily reduce distance to other training games in one matchup."""
    games = Counter(pair[0]["sha"] for pair in candidates)
    # A long replay gets one vote. No pair can earn credit from other
    # frames of its own game, even if those frames are nearly identical.
    best = [min(paired_distance(p, a) for a in anchors) for p in candidates]
    gaps = {
        i: [
            (j, paired_distance(p, q))
            for j, q in enumerate(candidates)
            if p[0]["sha"] != q[0]["sha"]
        ]
        for i, p in enumerate(candidates)
    }

    def gain(i):
        return sum(
            max(0, best[j] - d) / games[candidates[j][0]["sha"]] for j, d in gaps[i]
        )

    while gaps:
        # Input order was randomized for ties and exhausted coverage.
        i = max(gaps, key=gain)
        benefit = gain(i)
        improved = set()
        closest = None
        for j, d in gaps.pop(i):
            if d < best[j]:
                best[j] = d
                other = candidates[j][0]
                improved.add(other["sha"])
                if closest is None or d < closest["distance"]:
                    closest = {
                        "mid": other["mid"],
                        "tick": other["tick"],
                        "distance": d,
                    }
        yield (
            candidates[i],
            {
                "gain": benefit / len(games),
                "other_games": len(improved),
                "closest_improved": closest,
            },
        )


def exposure(base, arms, validation):
    """Audit complete pairs after selection. Never send these rows to draw."""
    reference = defaultdict(list)
    for pair in frames(base):
        if len(pair) == 2:
            reference[pair[0]["match"]].append(pair)
    # Uniform draws independent sites. Two sites sampled from a three-base
    # fight would look like a complete pair if we grouped that arm here.
    extras = {k: frames(v) for k, v in arms.items() if k != "uniform"}
    audit = []
    for pair in frames(validation):
        if len(pair) != 2:
            continue
        row = pair[0]
        match = row["match"]
        before = min((paired_distance(pair, p) for p in reference[match]), default=None)
        nearest = {}
        for name, pairs in extras.items():
            distances = [
                paired_distance(pair, p) for p in pairs if p[0]["match"] == match
            ]
            if before is not None:
                distances.append(before)
            nearest[name] = min(distances, default=None)
        audit.append(
            {
                "mid": row["mid"],
                "tick": row["tick"],
                "match": match,
                "before": before,
                "after": nearest,
            }
        )
    return audit


def draw(base, pool, seed, budget):
    """Use only historical training anchors and reserve whole games for practice."""
    if budget < 1 or any(r["split"] != "train" for r in base + pool):
        raise ValueError("positive budget and training examples required")
    if {r["sha"] for r in base} & {r["sha"] for r in pool}:
        raise ValueError("practice overlaps base games")
    rng = random.Random(seed)
    anchors = [g for g in frames(base) if len(g) == 2]
    rng.shuffle(anchors)
    options = defaultdict(list)
    for pair in frames(pool):
        if len(pair) == 2:
            options[pair[0]["match"]].append(pair)
    arms = {
        "uniform": random.Random(seed).sample(pool, budget * 2),
        "paired": [],
        "matched": [],
        "coverage": [],
    }
    picks = []
    shuffled = {k: rng.sample(v, len(v)) for k, v in options.items()}
    by_match = defaultdict(list)
    for anchor in anchors:
        by_match[anchor[0]["match"]].append(anchor)
    queues = {k: cover(by_match[k], list(reversed(v))) for k, v in shuffled.items()}
    for anchor in anchors:
        match = anchor[0]["match"]
        if not options[match]:
            continue
        matched = min(options[match], key=lambda pair: paired_distance(anchor, pair))
        options[match].remove(matched)
        control = shuffled[match].pop()
        chosen, support = next(queues[match])
        arms["coverage"].extend(chosen)
        arms["matched"].extend(matched)
        arms["paired"].extend(control)
        picks.append(
            {
                "match": match,
                "games_ticks": [
                    [pair[0]["mid"], pair[0]["tick"]]
                    for pair in (anchor, control, matched)
                ],
                "coverage": dict(
                    mid=chosen[0]["mid"], tick=chosen[0]["tick"], **support
                ),
                "random_distance": paired_distance(anchor, control),
                "matched_distance": paired_distance(anchor, matched),
            }
        )
        if len(picks) == budget:
            return arms, picks
    raise ValueError("insufficient same-matchup pairs for fixed practice budget")


def encode(rows):
    # Keep the complete set of visible rival fronts as context even when
    # uniform sampling draws only one site's training label.
    result = {}
    for group in frames(rows):
        for r in group:
            other = [v for v in group if v is not r]
            context = [log1p(len(other))]
            for k in ("ours", "theirs"):
                context.append(log1p(sum(v["current"][k]["hp"] for v in other) / 100))
            context.append(log1p(sum(v["current"]["workers"] for v in other)))
            races = [r["match"][i] == race for i in (0, 2) for race in "PTZ"]
            result[id(r)] = vector(r) + races + context
    return result


def score(held, predictions, target):
    errors = defaultdict(list)
    ranks = defaultdict(list)
    pred = {id(r): p for r, p in zip(held, predictions, strict=True)}
    for group in frames(held):
        for r in group:
            errors[r["sha"]].append((pred[id(r)] - bool(r[target])) ** 2)
            if r[target]:
                for other in group:
                    if not other[target]:
                        x, y = pred[id(r)], pred[id(other)]
                        ranks[r["sha"]].append(float(x > y) + 0.5 * (x == y))
    return {
        "brier": {k: mean(v) for k, v in errors.items()},
        "ranking": {k: mean(v) for k, v in ranks.items()},
    }


def exposure_summary(audit):
    known = [r for r in audit if r["before"] is not None]
    return {
        "pairs": len(audit),
        "missing_matchup": len(audit) - len(known),
        "already_exact": sum(r["before"] == 0 for r in known),
        "arms": {
            name: {
                "closer": sum(r["after"][name] < r["before"] for r in known),
                "first_exact": sum(r["after"][name] == 0 < r["before"] for r in known),
            }
            for name in ("paired", "matched", "coverage")
        },
    }


def summarize(runs, target, cohort):
    scores = [run["scores"][target][cohort] for run in runs]
    result = {}
    for metric in ("brier", "ranking"):
        avg = {
            k: [mean(s[k][metric].values()) for s in scores if s[k][metric]]
            for k in scores[0]
        }
        if not avg["uniform"]:
            continue
        result[metric] = {
            "games": len(scores[0]["uniform"][metric]),
            "mean": {k: mean(v) for k, v in avg.items()},
            "coverage_better_seeds": {
                k: sum(
                    (x < y if metric == "brier" else x > y)
                    for x, y in zip(avg["coverage"], avg[k], strict=True)
                )
                for k in ("uniform", "paired", "matched")
            },
            "matched_better_seeds": {
                k: sum(
                    (x < y if metric == "brier" else x > y)
                    for x, y in zip(avg["matched"], avg[k], strict=True)
                )
                for k in ("uniform", "paired")
            },
        }
    return result


def experiment(data, budget=32, seeds=tuple(range(1700, 1705))):
    import torch

    torch.set_num_threads(1)
    rows = data["single"] + data["parallel"]
    if not seeds or len(set(seeds)) != len(seeds):
        raise ValueError("need distinct seeds")
    splits = {}
    mids = {}
    keys = set()
    for r in rows:
        sha = r["sha"]
        key = (sha, r["tick"], *r["xy"])
        if (
            r["split"] not in ("train", "validation")
            or splits.setdefault(sha, r["split"]) != r["split"]
            or mids.setdefault(r["mid"], sha) != sha
            or key in keys
        ):
            raise ValueError("duplicate or inconsistent split")
        keys.add(key)
    valid = {
        k: [r for r in data[k] if r["split"] == "validation"]
        for k in ("single", "parallel")
    }
    if not all(valid.values()):
        raise ValueError("missing validation cohort")
    inputs = encode(rows)

    def tensor(group):
        return torch.tensor([inputs[id(r)] for r in group], dtype=torch.float32)

    v = tensor(valid["parallel"] + valid["single"])
    n = len(valid["parallel"])
    targets = ("lost", "hall_deaths")
    runs = []
    training = [r for r in rows if r["split"] == "train"]
    for seed in seeds:
        games = sorted({r["sha"] for r in training})
        random.Random(seed).shuffle(games)
        known = set(games[: len(games) // 2])
        base = [r for r in training if r["sha"] in known]
        pool = [r for r in training if r["sha"] not in known]
        arms, picks = draw(base, pool, seed, budget)
        run = {"seed": seed, "base_sites": len(base), "picks": picks, "scores": {}}
        run["exposure"] = exposure(base, arms, valid["parallel"])
        run["coverage"] = exposure_summary(run["exposure"])
        for target in targets:
            scores = {k: {} for k in valid}
            for name, extra in arms.items():
                examples = base + extra
                y = torch.tensor(
                    [bool(r[target]) for r in examples], dtype=torch.float32
                )
                preds, _ = fit(tensor(examples), y, v, seed=seed)
                for k, p in (("parallel", preds[:n]), ("single", preds[n:])):
                    scores[k][name] = score(valid[k], p.tolist(), target)
            run["scores"][target] = scores
        runs.append(run)
    return {
        "input_sha256": digest(data),
        "extra_sites": budget * 2,
        "runs": runs,
        "summary": {t: {k: summarize(runs, t, k) for k in valid} for t in targets},
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sites", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--pairs", type=int, default=32)
    args = parser.parse_args()
    report = experiment(json.loads(args.sites.read_text()), args.pairs)
    with args.output.open("x") as out:
        json.dump(report, out, allow_nan=False)
    print(report["summary"])
