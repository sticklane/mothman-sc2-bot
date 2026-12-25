"""Offline two-decision fitted Q iteration for matched SC2 reload branches.

Terminal reward is enemy durability lost minus allied durability lost, from
the original decision through fight end. Learn advantages over the observed
continuation, then back up their maximum once. No intermediate damage is
added twice. All branches and seeds of a source formation leave together.
"""

import argparse
import json
from collections import Counter
from pathlib import Path

import numpy as np
from play_review import save
from recipient_policy import COSTS, OUTCOMES, design, encode, fit_heads, weights

OPTIONS = ("hold", "step", "switch")
FIRST = ("controller", *OPTIONS)
SECOND = ("default", *OPTIONS)


def terminal(entry, metrics):
    end = entry.get("final")
    if not end or end["net"] is None or end["taken"] is None:
        return None
    values = [
        end["net"] + end["taken"] if key == "dealt" else end[key] for key in metrics
    ]
    if not np.isfinite(values).all():
        raise ValueError("invalid terminal measurement")
    return np.array(values, dtype=float)


def second_state(row, branch, first, spec):
    elapsed = branch["tick"] - row["tick"]
    if elapsed < 12 or first not in OPTIONS:
        raise ValueError("ineligible second decision")
    return encode(branch, spec) + [elapsed, *[a == first for a in OPTIONS]]


def episode(row, spec):
    """Missing second opportunities follow the originally recorded controller."""
    next_states = {}
    branches = row["continuations"]
    if not branches.keys() <= set(OPTIONS) or set(row["outcomes"]) != set(OPTIONS):
        raise ValueError("unexpected decision tree")
    control = terminal(row["controller"], spec["metrics"])
    if control is None:
        return None
    effects = np.zeros((len(FIRST), len(SECOND), len(control)))
    for i, a in enumerate(OPTIONS, 1):
        value = terminal(row["outcomes"][a], spec["metrics"])
        if value is None:
            return None
        # A fixed plan with no second opportunity falls back to the
        # original continuation. These are not training examples for Q2.
        effects[i] = value - control
        if a not in branches:
            continue
        branch = branches[a]
        if set(branch["outcomes"]) != set(OPTIONS):
            raise ValueError("unmatched continuation actions")
        next_states[i] = second_state(row, branch, a, spec)
        for j, b in enumerate(OPTIONS, 1):
            value = terminal(branch["outcomes"][b], spec["metrics"])
            if value is None:
                return None
            effects[i, j] = value - control
    return encode(row, spec), next_states, effects


def q_values(heads, x):
    return design(np.asarray(x, dtype=float), heads["bounds"]) @ heads["estimate"]


def fit(x, transitions, net, groups):
    """Use terminal gain relative to each branch's own default continuation."""
    starts, arms, states = [], [], []
    for index, options in enumerate(transitions):
        for arm, state in options.items():
            starts.append(index)
            arms.append(arm)
            states.append(state)
    second = None
    targets = net[:, :, 0].copy()
    # No extra intervention for unsupported continuations.
    if len(set(groups[starts])) >= 2:
        y = net[starts, arms, :] - net[starts, arms, 0, None]
        states = np.asarray(states, dtype=float)
        second = fit_heads(states, y, groups[starts])
        targets[starts, arms] += q_values(second, states).max(axis=1)
    return {
        "first": fit_heads(x, targets, groups),
        "second": second,
        "one_step": fit_heads(x, net[:, :, 0], groups),
        "second_formations": len(set(groups[starts])),
    }


def choose(model, state, *, second=False):
    actions = SECOND if second else FIRST
    heads = model["second" if second else "first"]
    values = q_values(heads, [state])[0] if heads else np.zeros(len(actions))
    return int(values.argmax()), dict(zip(actions, values.tolist(), strict=True))


def evaluate(paths, groups, x, transitions, effects):
    """Evaluate by reading the measured terminal state for each chosen branch."""
    net = effects[:, :, :, 0]
    w = weights(groups)
    results = {
        k: []
        for k in (
            "one_step",
            "best_fixed_on_train",
            "two_step",
            "same_first_without_followup",
        )
    }
    cases = []
    for group in sorted(set(groups)):
        test = groups == group
        train = ~test
        model = fit(x[train], transitions[train], net[train], groups[train])
        fixed = np.average(net[train], axis=0, weights=w[train])
        pair = np.unravel_index(fixed.argmax(), fixed.shape)
        for k in np.flatnonzero(test):
            simple = int(q_values(model["one_step"], x[[k]])[0].argmax())
            i, q1 = choose(model, x[k])
            # Nothing about the later state is visible to the first action.
            j, q2 = 0, None
            if i in transitions[k]:
                j, q2 = choose(model, transitions[k][i], second=True)
            results["one_step"].append((k, simple, 0))
            results["best_fixed_on_train"].append((k, *pair))
            results["two_step"].append((k, i, j))
            results["same_first_without_followup"].append((k, i, 0))
            cases.append(
                {
                    "path": paths[k],
                    "formation": str(group),
                    "first": FIRST[i],
                    "second": SECOND[j] if q2 else None,
                    "q1_vs_controller": q1,
                    "q2_vs_default": q2,
                    "second_train_formations": model["second_formations"],
                    "net_vs_controller": float(net[k, i, j]),
                    "second_gain": float(net[k, i, j] - net[k, i, 0]),
                }
            )
    return results, cases


def study(data, *, context=True, weapons=True, costs=True):
    """Require all recorded branches at a start to have observable outcomes."""
    spec = {
        "context": context,
        "weapons": weapons,
        "alternative": True,
        "actions": list(OPTIONS),
        "metrics": list(OUTCOMES + (COSTS if costs else ())),
    }
    paths, groups, episodes = [], [], []
    excluded = Counter()
    for path, row in sorted(data.items()):
        if not row["changed"]:
            excluded["unchanged"] += 1
            continue
        if not row["formation"]:
            raise ValueError("missing source formation")
        item = episode(row, spec)
        if item is None:
            excluded["incomplete"] += 1
            continue
        paths.append(path)
        groups.append(row["formation"])
        episodes.append(item)
    report = {
        "starts": len(paths),
        "formations": len(set(groups)),
        "excluded": excluded,
        "eligible_second_states": sum(len(m) for _, m, _ in episodes),
    }
    if len(set(groups)) < 3:
        return {**report, "abstained": "need at least three source formations"}, None
    x, transitions, effects = zip(*episodes, strict=True)
    x = np.asarray(x, dtype=float)
    transitions = np.array(transitions, dtype=object)
    effects = np.array(effects)
    groups = np.array(groups)
    w = weights(groups)
    results, cases = evaluate(paths, groups, x, transitions, effects)

    def avg(values):
        return dict(
            zip(
                spec["metrics"],
                np.average(values, axis=0, weights=w).tolist(),
                strict=True,
            )
        )

    def summarize(rows):
        values = np.array([effects[k, i, j] for k, i, j in sorted(rows)])
        return {
            "effects": avg(values),
            "net_by_formation": {
                str(g): float(values[groups == g, 0].mean())
                for g in sorted(set(groups))
            },
        }

    fixed = {
        a: {b: avg(effects[:, i, j]) for j, b in enumerate(SECOND) if i or not j}
        for i, a in enumerate(FIRST)
    }
    model = fit(x, transitions, effects[:, :, :, 0], groups)
    return {
        **report,
        "fixed": fixed,
        **{name: summarize(plan) for name, plan in results.items()},
        "held_out": cases,
    }, {
        **spec,
        **model,
        "advisory_only": True,
        "first_actions": list(FIRST),
        "second_actions": list(SECOND),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("input", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    report, model = study(json.loads(args.input.read_bytes()))
    args.output.mkdir(parents=True, exist_ok=True)
    for name, payload in (("report", report), ("policy", model)):
        save(
            args.output / (name + ".json"),
            json.dumps(payload, indent=2, allow_nan=False),
        )


if __name__ == "__main__":
    main()
