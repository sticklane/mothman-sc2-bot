"""Offline, single-decision learning from matched SC2 branches.

Use independently replayed actions at the same observed state. The reward is
enemy durability lost minus allied durability lost, relative to the hold arm.
Every eligible start has all potential outcomes, so the policy gradient can
sum over the action distribution directly. No importance sampling, rollout
bootstrapping, or credit for future unobserved commands.
"""

import argparse
import json
from collections import Counter
from pathlib import Path
from statistics import mean

import numpy as np
from play_review import save
from recipient_value import mean_known, vector, weapon_vector

OUTCOMES = ("net", "dealt", "taken", "kills", "lost")
# Catalog prices of confirmed casualties. These omit mining and production.
COSTS = ("minerals_lost", "gas_lost", "minerals_killed", "gas_killed")
ALTERNATIVE = ("alternative_hp", "alternative_distance", "step_size")


def step_vector(actors):
    """Describe exactly the straight reload step tried in SC2, not the best side."""
    options = [
        next((s for s in a.get("steps", []) if s["side"] == 0), {}) for a in actors
    ]
    values = []
    for key in ("visible_blockers", "terrain_blocked", "target_in_base_reach"):
        values.extend(mean_known([s.get(key) for s in options]))
    values.extend(
        mean_known(
            [
                s["enemies_in_base_reach"] - a["visible_enemies_in_base_reach"]
                if s
                else None
                for a, s in zip(actors, options, strict=True)
            ]
        )
    )
    return values


def encode(row, spec):
    """Only pre-command observations. No IDs, paths, outcomes, map or scenario."""
    actors = row["features"]
    values = vector(actors)
    if spec["alternative"]:
        values.extend(mean(r[key] for r in actors) for key in ALTERNATIVE)
    if spec["context"]:
        from recipient_context import vector as context_vector

        if any(not a.get("context") for a in actors):
            raise ValueError("missing pre-command context")
        values.extend(context_vector(actors))
    if spec["weapons"]:
        state = row["weapon_state"]
        previous = state["previous_tick"]
        if state["tick"] != row["tick"] or (
            previous is not None and previous >= row["tick"]
        ):
            raise ValueError("invalid weapon observation time")
        values.extend(weapon_vector(state))
        if "step" in spec["actions"]:
            values.extend(step_vector(state["actors"]))
    if not np.isfinite(values).all():
        raise ValueError("non-finite observation")
    return values


def weights(groups):
    counts = Counter(groups)
    return np.array([1 / counts[g] for g in groups])


def design(x, bounds):
    # Bound test states to training support. Normalize by informative feature
    # count to avoid making the penalty depend on the length of the vector.
    low, high = np.asarray(bounds)
    width = high - low
    active = width > 1e-8
    z = 2 * (x.clip(low, high) - low) / np.where(active, width, 1) - 1
    z[:, ~active] = 0
    z /= np.sqrt(max(1, active.sum()))
    return np.column_stack((np.ones(len(z)), z))


def policy_gradient(x, reward, w):
    """Full-information contextual bandit with L2-regularized softmax logits."""
    theta = np.zeros((x.shape[1], reward.shape[1]))
    # A positive shared rescaling keeps step sizes stable across horizons.
    r = reward / max(1, np.average(abs(reward).mean(axis=1), weights=w))
    for _ in range(200):
        prob = softmax(x @ theta)
        advantage = r - (prob * r).sum(axis=1, keepdims=True)
        grad = x.T @ ((w / w.sum())[:, None] * prob * advantage)
        theta += 0.25 * (grad - 0.05 * theta)
    return theta


def softmax(scores):
    prob = np.exp(scores - scores.max(axis=1, keepdims=True))
    return prob / prob.sum(axis=1, keepdims=True)


def fit_heads(x, y, groups):
    """Formation-balanced ridge regression with train-only support bounds."""
    w = weights(groups)
    bounds = [x.min(axis=0).tolist(), x.max(axis=0).tolist()]
    state = design(x, bounds)
    effects = y.reshape(len(y), -1)
    weighted = state.T * w
    # Zero is a plausible effect. Penalize the intercept as well.
    coef = np.linalg.solve(
        weighted @ state + np.eye(state.shape[1]), weighted @ effects
    )
    return {"bounds": bounds, "estimate": coef.tolist()}


def fit(x, y, groups, spec):
    """Fit independent paired consequence heads and a direct reward policy."""
    heads = fit_heads(x, y, groups)
    state = design(x, heads["bounds"])
    theta = policy_gradient(state, y[:, :, 0], weights(groups))
    return {
        **spec,
        "advisory_only": True,
        "reward": "net durability change relative to hold",
        **heads,
        "policy": theta.tolist(),
        "formations": len(set(groups)),
        "starts": len(x),
        "training_formations": sorted(set(groups.tolist())),
    }


def predict(model, x):
    state = design(x, model["bounds"])
    probs = softmax(state @ model["policy"])
    delta = (state @ model["estimate"]).reshape(len(x), len(model["actions"]), -1)
    return probs, delta


def recommend(model, row):
    """Advisory use on a matched decision with all trained actions available."""
    p, delta = predict(model, np.array([encode(row, model)], dtype=float))
    return {
        "choice": model["actions"][p[0].argmax()],
        "probabilities": dict(zip(model["actions"], p[0].tolist(), strict=True)),
        "effects": {
            a: dict(zip(model["metrics"], d, strict=True))
            for a, d in zip(model["actions"], delta[0].tolist(), strict=True)
        },
    }


def evaluate(x, y, groups, paths, spec):
    """All shifts, seeds and intervention times for a formation leave together."""
    actions = spec["actions"]
    metrics = spec["metrics"]
    w = weights(groups)
    probs, estimates = np.zeros(y.shape[:2]), np.zeros_like(y)
    fixed = np.zeros(len(y), dtype=int)
    for group in sorted(set(groups)):
        test = groups == group
        train = ~test
        model = fit(x[train], y[train], groups[train], spec)
        probs[test], estimates[test] = predict(model, x[test])
        fixed[test] = np.average(y[train, :, 0], axis=0, weights=w[train]).argmax()

    def aggregate(values):
        return dict(
            zip(metrics, np.average(values, axis=0, weights=w).tolist(), strict=True)
        )

    def policy(choice):
        effect = y[np.arange(len(y)), choice]
        by_group = {
            g: float(effect[groups == g, 0].mean()) for g in sorted(set(groups))
        }
        return {
            "choices": Counter(actions[c] for c in choice),
            "effects": aggregate(effect),
            "net_by_formation": by_group,
        }

    choices = probs.argmax(axis=1)
    # Exclude the control action from prediction accuracy. Its delta is zero by construction.
    return {
        "always": {a: aggregate(y[:, i]) for i, a in enumerate(actions)},
        "no_change_mae": aggregate(abs(y[:, 1:]).mean(axis=1)),
        "model_mae": aggregate(abs(estimates[:, 1:] - y[:, 1:]).mean(axis=1)),
        "by_action": {
            a: {
                "no_change_mae": aggregate(abs(y[:, i])),
                "model_mae": aggregate(abs(estimates[:, i] - y[:, i])),
            }
            for i, a in enumerate(actions)
            if i
        },
        "best_fixed_on_train": policy(fixed),
        "choose_by_estimate": policy(estimates[:, :, 0].argmax(axis=1)),
        "bandit_greedy": policy(choices),
        "bandit_expected": aggregate((probs[:, :, None] * y).sum(axis=1)),
        "held_out": [
            {
                "path": path,
                "formation": str(groups[i]),
                "choice": actions[choices[i]],
                "probabilities": probs[i].tolist(),
                "predicted": estimates[i].tolist(),
                "observed": y[i].tolist(),
            }
            for i, path in enumerate(paths)
        ],
    }


def study(data, horizon, *, context=False, weapons=False):
    """Use only matched outcomes at this horizon. Report coverage separately."""
    excluded = Counter()
    groups, paths, states, outcomes = [], [], [], []
    spec = None
    for path, row in sorted(data.items()):
        if not row["changed"]:
            excluded["unchanged"] += 1
            continue
        arms = row["outcomes"]
        if "hold" not in arms or len(arms) < 2:
            raise ValueError("need hold and at least one matched alternative")
        actions = ["hold", *sorted(set(arms) - {"hold"})]
        observed = [arms[a].get(horizon) for a in actions]
        if any(o is None or o["net"] is None for o in observed):
            excluded["incomplete"] += 1
            continue
        if weapons and not (row.get("weapon_state") or {}).get("actors"):
            excluded["missing_weapon_state"] += 1
            continue
        use_costs = any(k in o for o in observed for k in COSTS)
        metrics = list(OUTCOMES + (COSTS if use_costs else ()))
        settings = {
            "actions": actions,
            "metrics": metrics,
            "horizon": horizon,
            "context": context,
            "weapons": weapons,
            "alternative": any(k in r for r in row["features"] for k in ALTERNATIVE),
        }
        if spec is not None and settings != spec:
            raise ValueError("incompatible actions or features across paired starts")
        spec = settings
        effects = np.array(
            [
                [o["net"] + o["taken"] if k == "dealt" else o[k] for k in metrics]
                for o in observed
            ],
            dtype=float,
        )
        if not np.isfinite(effects).all() or not row["formation"]:
            raise ValueError("invalid outcome or formation")
        groups.append(row["formation"])
        paths.append(path)
        states.append(encode(row, spec))
        outcomes.append(effects - effects[0])
    report = {
        "starts": len(states),
        "formations": len(set(groups)),
        "excluded": excluded,
    }
    if len(set(groups)) < 3:
        return {**report, "abstained": "need at least three source formations"}, None
    x, y, g = np.array(states, dtype=float), np.array(outcomes), np.array(groups)
    results = evaluate(x, y, g, paths, spec)
    return {**spec, **report, **results}, fit(x, y, g, spec)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "input",
        type=Path,
        help="Verified paired examples from recipient_exchange or equivalent",
    )
    parser.add_argument(
        "output",
        type=Path,
        help="Directory for the validation report and advisory models",
    )
    parser.add_argument("--context", action="store_true")
    parser.add_argument("--weapons", action="store_true")
    args = parser.parse_args()
    data = json.loads(args.input.read_bytes())
    reports, models = {}, {}
    for horizon in ("16", "48", "final"):
        report, model = study(data, horizon, context=args.context, weapons=args.weapons)
        reports[horizon] = report
        if model is not None:
            models[horizon] = model
    args.output.mkdir(parents=True, exist_ok=True)
    for name, payload in (("report", reports), ("policy", models)):
        save(
            args.output / (name + ".json"),
            json.dumps(payload, allow_nan=False, indent=2),
        )


if __name__ == "__main__":
    main()
