"""Local attack context shared by replay and drill observations."""

import math
from bisect import bisect_right
from collections import Counter, defaultdict

from map_orders import MOBILE

ATTACKS = ("target", "attack")


def history(actions, side):
    result = defaultdict(list)
    for tick, owner, tags, order, _, _ in sorted(actions, key=lambda a: a[0]):
        if owner == side and order in (*ATTACKS, "move", "hold"):
            for tag in tags:
                result[tag].append((tick, order, len(tags)))
    return result


def past_orders(log, tick):
    # Only previously issued commands. The next selection size, destination
    # and time are all unknown when deciding what to do.
    end = bisect_right(log, tick, key=lambda r: r[0])
    start = bisect_right(log, tick - 336, key=lambda r: r[0])
    recent = log[start:end]
    if not recent:
        return ("unknown", None, None, None, 0, 0, 0)
    last, order, size = recent[-1]
    counts = Counter(c for _, c, _ in recent)
    return (
        order,
        min(5, size.bit_length()),
        min(5, (tick - last) // 16),
        recent[-2][1] if len(recent) > 1 else None,
        *(min(4, counts[k]) for k in ("move", "attack", "target")),
    )


def neighborhood(frame, side, tag):
    origin = frame[tag][2:]
    near = [
        (owner, name, distance)
        for k, (owner, name, x, y) in frame.items()
        if k != tag and name in MOBILE and (distance := math.dist(origin, (x, y))) <= 12
    ]
    # Density at two scales plus the number of distinct opponent types.
    return (
        *(
            sum(o == s and d <= r for o, _, d in near).bit_length()
            for s in (side, 3 - side)
            for r in (2, 6)
        ),
        min(4, len({name for o, name, _ in near if o != side})),
        min(4, sum(o != side and n == frame[tag][1] for o, n, _ in near)),
    )
