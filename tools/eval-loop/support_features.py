"""Local support visible in a snapshot, recent orders and earlier positions."""

from math import dist

from drill_comparison import unit
from loss_sources import UNITS

VALUE = {unit(name): cost for name, cost in UNITS.items()}
FIELDS = (
    "allies",
    "opponents",
    "friendly_value",
    "opposing_value",
    "rear",
    "closing_order",
    "withdrawing_order",
    "closing_motion",
    "withdrawing_motion",
    "sampled_rear",
    "committed_rear",
    "nearest_rear",
)


def support(tag, kind, point, allies, enemies, orders, past):
    """Measure ally approach to the actor, independent of rotation and spawn."""
    nearby = [name for name, p in enemies if dist(point, p) <= 12]
    friends = rear = inward = outward = closing = leaving = sampled = committed = 0
    value = VALUE.get(kind, 0)
    nearest = 12
    for other, name, pos in allies:
        if other == tag or (gap := dist(point, pos)) > 12:
            continue
        friends += 1
        value += VALUE.get(name, 0)
        if gap <= 4:
            continue
        rear += 1
        nearest = min(nearest, gap)
        order, goal = orders.get(other, ("unknown", None))
        if order in ("move", "attack") and goal is not None:
            # A long order through the fight can finish beyond it.
            toward = (
                sum((a - b) * (c - b) for a, b, c in zip(point, pos, goal, strict=True))
                / gap
            )
            inward += toward > 1
            outward += toward < -1
        committed += order in ("attack", "target")
        if other in past:
            sampled += 1
            change = dist(point, past[other]) - gap
            closing += change > 0.5
            leaving += change < -0.5

    def scale(n):
        return n / (n + 4)

    return (
        scale(friends),
        scale(len(nearby)),
        value / (value + 400),
        scale(sum(VALUE.get(name, 0) for name in nearby) / 100),
        *map(scale, (rear, inward, outward, closing, leaving, sampled, committed)),
        nearest / 12,
    )
