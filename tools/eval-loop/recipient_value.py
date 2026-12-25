"""Can the observed squad state predict the effect of changing a single step?"""

import argparse
import json
from collections import Counter
from pathlib import Path
from statistics import mean

from play_review import save

MIN_WEAPON_FORMATIONS = 3


def vector(features):
    """Pool all omitted actors into a single example for the shared decision."""
    state = [len(features)]
    for key in (
        "allies",
        "enemies",
        "hp",
        "cooldown",
        "target_hp",
        "target_distance",
        "nearest_enemy",
        "others_on_target",
    ):
        state.append(mean(f[key] for f in features))
    for ally in (True, False):
        units = [u for f in features for u in f["neighbors"] or [] if u["ally"] == ally]
        history = [u for u in units if u["motion"] is not None]
        state.extend(
            [
                len(history) / max(len(units), 1),
                mean(u["motion"][0] for u in history) if history else 0,
                mean(u["hp_change"] for u in history) if history else 0,
            ]
        )
    return state


def mean_known(values):
    known = [value for value in values if value is not None]
    return [len(known) / len(values), mean(known) if known else 0.0]


def weapon_vector(state):
    """Pool observed weapon geometry without identity, outcome or clock features."""
    actors = state["actors"]
    result = []

    def nominal_volley(weapon):
        return (weapon["base_damage"] + weapon["base_bonus"]) * weapon["attacks"]

    for key in ("attack", "return_weapon"):
        selected = [
            max(row[key], key=lambda w: (w["range_margin"], nominal_volley(w)))
            if row[key]
            else None
            for row in actors
        ]
        result.extend(mean_known([w["range_margin"] if w else None for w in selected]))
        result.append(mean(nominal_volley(w) if w else 0 for w in selected))
    for key in ("own_cooldown_rose", "own_engaged_on_target"):
        result.extend(mean_known([row[key] for row in actors]))
    result.extend(
        mean((row["tank_splash"] or {}).get(key, 0) for row in actors)
        for key in ("friendly_quarters", "other_hostile_quarters")
    )
    for key, radius in (
        ("area_effects", "radius"),
        ("visible_projectiles", "current_radius_proxy"),
    ):
        result.append(mean(len(row[key]) for row in actors))
        result.extend(
            mean(
                sum(
                    hazard[radius] is not None
                    and hazard[gap] is not None
                    and hazard[gap] <= hazard[radius]
                    for hazard in row[key]
                )
                for row in actors
            )
            for gap in ("actor_gap", "target_gap")
        )
    return result


def examples_for(data, horizon, *, weapons):
    examples = []
    excluded = Counter()
    for path, row in data.items():
        if not row["changed"]:
            excluded["unchanged"] += 1
            continue
        a, b = (row["outcomes"][k][horizon] for k in ("hold", "first"))
        if any(v is None or v["net"] is None for v in (a, b)):
            excluded["unknown"] += 1
            continue
        if weapons:
            state = row.get("weapon_state")
            if not state or not state.get("actors"):
                excluded["missing_weapon_state"] += 1
                continue
            previous = state["previous_tick"]
            if state["tick"] != row["tick"] or (
                previous is not None and previous >= row["tick"]
            ):
                raise ValueError(
                    f"weapon observation does not precede the action in {path}"
                )
        examples.append(
            (row["formation"], path, vector(row["features"]), b["net"] - a["net"])
        )
    return examples, excluded


def held_out(examples, *, excluded=None, bounded=False):
    import numpy as np

    counts = Counter(g for g, *_ in examples)
    if len(counts) < 2:
        raise ValueError("need at least two independent formations")
    groups, paths, x, y = zip(*examples)
    x, y = np.array(x, dtype=float), np.array(y)
    weights = np.array([1 / counts[g] for g in groups])
    predicted = np.zeros(len(y))
    out_of_range = np.zeros(len(y), dtype=int)
    for group in sorted(counts):
        test = np.array([g == group for g in groups])
        train = ~test
        w = weights[train]
        center = np.average(x[train], axis=0, weights=w)
        scale = np.sqrt(np.average((x[train] - center) ** 2, axis=0, weights=w))
        z = (x - center) / np.where(scale > 1e-8, scale, 1)
        z[:, scale <= 1e-8] = 0
        base = np.average(y[train], weights=w)
        # One unit of ridge penalty per standardized feature. A formation has total weight one.
        lhs = z[train].T * w
        coef = np.linalg.solve(
            lhs @ z[train] + np.eye(z.shape[1]), lhs @ (y[train] - base)
        )
        test_x = z[test]
        if bounded:
            # Keep the evaluation in the feature and outcome ranges supported by
            # the training formations. A zero outcome is always an option.
            low, high = z[train].min(axis=0), z[train].max(axis=0)
            out_of_range[test] = (
                (x[test] < x[train].min(axis=0)) | (x[test] > x[train].max(axis=0))
            ).sum(axis=1)
            test_x = test_x.clip(low, high)
        estimate = base + test_x @ coef
        if bounded:
            estimate = estimate.clip(min(0, y[train].min()), max(0, y[train].max()))
        predicted[test] = estimate

    def avg(values):
        return float(np.average(values, weights=weights))

    return {
        "formations": len(counts),
        "fights": len(examples),
        **({"excluded": excluded} if excluded is not None else {}),
        "zero_mae": avg(abs(y)),
        "model_mae": avg(abs(predicted - y)),
        "always_filter_once": avg(y),
        "predicted_filter_once": avg(y * (predicted > 0)),
        "cases": [
            {
                "path": p,
                "formation": g,
                "predicted": float(q),
                "observed": float(v),
                **({"features_outside_training_range": int(n)} if bounded else {}),
            }
            for p, g, q, v, n in zip(
                paths, groups, predicted, y, out_of_range, strict=True
            )
        ],
    }


def study(data, horizon, *, weapons=False):
    examples, excluded = examples_for(data, horizon, weapons=weapons)
    if not weapons:
        return held_out(examples, excluded=excluded)

    formations = len({g for g, *_ in examples})
    report = {"formations": formations, "fights": len(examples), "excluded": excluded}
    if formations < MIN_WEAPON_FORMATIONS:
        return {
            **report,
            "abstained": "need at least three formations so each training fold has two",
        }
    states = {path: data[path]["weapon_state"] for _, path, _, _ in examples}
    augmented = [
        (g, path, x + weapon_vector(states[path]), y) for g, path, x, y in examples
    ]
    actors = [row for state in states.values() for row in state["actors"]]
    return {
        **report,
        "evidence": {
            "actor_rows": len(actors),
            "tank_splash_rows": sum(row["tank_splash"] is not None for row in actors),
            "area_effect_rows": sum(bool(row["area_effects"]) for row in actors),
            "visible_projectile_rows": sum(
                bool(row["visible_projectiles"]) for row in actors
            ),
        },
        "baseline": held_out(examples),
        "weapons": held_out(augmented),
        "bounded_baseline": held_out(examples, bounded=True),
        "bounded_weapons": held_out(augmented, bounded=True),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--weapons",
        action="store_true",
        help="compare the baseline and weapon models on the same weapon-captured examples",
    )
    args = parser.parse_args()
    data = json.loads(args.input.read_bytes())
    save(
        args.output,
        json.dumps(
            {h: study(data, h, weapons=args.weapons) for h in ("16", "48", "final")},
            indent=2,
        ),
    )
