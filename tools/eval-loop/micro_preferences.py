"""Fit a small direct-attack correction from paired drill audit rows."""

import math
from collections import Counter, defaultdict


def fit(pairs, splits):
    """Return contexts with at least two net independent votes for direct attack."""
    votes = defaultdict(set)
    for pair in pairs:
        origin = pair.get("origin")
        if not origin or splits.get(origin) != "train" or pair.get("skip"):
            continue
        rewards = pair.get("line_rewards")
        if not rewards or len(rewards) != 2:
            continue

        by_front = defaultdict(list)
        for switch in pair.get("switches", ()):
            by_front[switch["front"]].append(switch)

        for front in pair.get("credited_fronts", ()):
            switches = by_front[front]
            contexts = {(s["actor"], s["nearest"]) for s in switches}
            if len(contexts) != 1:
                continue
            (context,) = contexts
            if any(type(kind) is not int or kind <= 0 for kind in context):
                continue
            left, right = (arm.get(front, {}).get("score") for arm in rewards)
            if any(
                type(score) not in (int, float) or not math.isfinite(score)
                for score in (left, right)
            ):
                continue
            if left == right:
                continue
            better = "left" if left > right else "right"
            for switch in switches:
                # The audit emits a shared offset only for reciprocal changes
                # to the same context on both recorded transcripts.
                if switch["offset"] == 0 and {switch["left"], switch["right"]} == {
                    "attack",
                    "target",
                }:
                    votes[origin, context].add(1 if switch[better] == "target" else -1)

    totals = Counter()
    for (_, context), directions in votes.items():
        if len(directions) == 1:
            totals[context] += next(iter(directions))
    return [
        [actor, foe, count]
        for (actor, foe), count in sorted(totals.items())
        if count >= 2
    ]
