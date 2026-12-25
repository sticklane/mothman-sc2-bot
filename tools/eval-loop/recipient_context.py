"""Local formation and pre-decision history from the acting player's samples."""

import itertools
from math import atan2, dist, hypot, tau
from statistics import fmean

# Measurement windows in map units and game loops. They do not gate orders.
LOCAL = 10.0
LOOKBACK = 32
KEYS = (
    "surround_target",
    "surround_actor",
    "wing_depth",
    "ally_spacing",
    "nearby_allies",
    "nearby_enemies",
    "front_screen",
    "rear_clearance",
    "history_loops",
    "damage_taken",
    "cooldown_rises",
    "loops_since_rise",
    "order_changes",
    "target_persistence",
    "reload_backstep",
    "rejoined",
    "enemy_approach",
    "target_damage",
    "ally_damage",
)


def arc(offsets):
    """Fraction of the circle covered by the narrowest arc containing the bearings."""
    angles = sorted(atan2(y, x) for x, y in offsets if x or y)
    if not angles:
        return None
    gaps = [b - a for a, b in itertools.pairwise(angles)]
    return 1 - max([angles[0] + tau - angles[-1], *gaps]) / tau


def formation(neighbors):
    if not neighbors:
        return {}
    tx, _ = next(u["position"] for u in neighbors if u["target"])
    allies = [u["position"] for u in neighbors if u["ally"]]
    enemies = [u["position"] for u in neighbors if not u["ally"]]
    peers = [
        u["position"]
        for u in neighbors
        if u["ally"] and not u["actor"] and hypot(*u["position"]) <= LOCAL
    ]
    left = [x for x, y in peers if y > 0]
    right = [x for x, y in peers if y < 0]
    # Compare both wings to the actor along its target axis. A single flank
    # gives no evidence of a concave centered on this actor.
    return {
        "surround_target": arc(
            (x - tx, y) for x, y in allies if hypot(x - tx, y) <= LOCAL
        ),
        "surround_actor": arc((x, y) for x, y in enemies if hypot(x, y) <= LOCAL),
        "wing_depth": (fmean(left) + fmean(right)) / 2 if left and right else None,
        "ally_spacing": min((hypot(x, y) for x, y in peers), default=None),
        "nearby_allies": sum(hypot(x, y) <= 2 for x, y in peers),
        "nearby_enemies": sum(hypot(x, y) <= 2 for x, y in enemies),
        "front_screen": sum(0 < x < tx and abs(y) < 1 for x, y in peers),
        # Unit-center clearance at a one-tile pullback, capped at local scale.
        # Body radii, air layers and terrain require the optional raw observation.
        "rear_clearance": min([LOCAL, *(hypot(x + 1, y) for x, y in peers + enemies)]),
    }


def history(hold, at, actor, target, step):
    """Measure contiguous history only. A missing unit breaks its own track."""
    frames = hold["frames"]
    now = frames[at]
    samples = []
    for t in range(at, max(-1, at - LOOKBACK - 1), -step):
        frame = frames.get(t, {})
        if actor not in frame:
            break
        samples.append(frame)
    samples.reverse()
    loops = (len(samples) - 1) * step
    if not loops:
        return {"history_loops": 0}

    def track(tag):
        rows = []
        for frame in reversed(samples):
            if tag not in frame:
                break
            rows.append(frame[tag])
        return rows[::-1]

    def damage(tag):
        rows = track(tag)
        if len(rows) < 2:
            return None
        return sum(max(a[0] - b[0], 0) for a, b in itertools.pairwise(rows))

    units = track(actor)
    target_observed = len(track(target)) == len(samples)
    rises = []
    backward = 0.0
    rejoined = False
    changed = 0
    for i, (prev, cur) in enumerate(itertools.pairwise(units), 1):
        changed += prev[4] != cur[4]
        if cur[1] > prev[1]:
            rises.append(i)
        if not target_observed:
            continue
        # Project the actor's displacement onto its prior line of fire. Target
        # motion alone must never count as an actor pulling back.
        tx, ty = samples[i - 1][target][2:4]
        dx, dy = tx - prev[2], ty - prev[3]
        length = hypot(dx, dy)
        if length:
            forward = ((cur[2] - prev[2]) * dx + (cur[3] - prev[3]) * dy) / length
            if prev[1] > 0 and forward < 0:
                backward -= forward
            elif backward > 0 and forward > 0:
                rejoined = True
    persistence = 0
    for u in reversed(units[:-1]):
        if u[4] != target:
            break
        persistence += step
    allies = [
        v
        for tag in hold["ours"]
        if tag != actor
        and tag in now
        and dist(now[actor][2:4], now[tag][2:4]) <= LOCAL
        and (v := damage(tag)) is not None
    ]
    approaches = []
    for tag in hold["theirs"]:
        rows = track(tag)
        if len(rows) > 1 and dist(now[actor][2:4], rows[-1][2:4]) <= LOCAL:
            origin = units[-len(rows)][2:4]
            approaches.append(dist(origin, rows[0][2:4]) - dist(origin, rows[-1][2:4]))
    return {
        "history_loops": loops,
        "damage_taken": damage(actor),
        "cooldown_rises": len(rises),
        "loops_since_rise": loops - rises[-1] * step if rises else None,
        "order_changes": changed,
        "target_persistence": persistence,
        "reload_backstep": backward if target_observed else None,
        "rejoined": rejoined if backward else None,
        "enemy_approach": max(approaches, default=None),
        "target_damage": damage(target),
        "ally_damage": fmean(allies) if allies else None,
    }


def context(hold, at, actor, target, neighbors, step):
    facts = formation(neighbors) | history(hold, at, actor, target, step)
    return {key: facts.get(key) for key in KEYS}


def vector(features):
    """Per-feature coverage and mean. Do not substitute a known zero for missing history."""
    if not features:
        raise ValueError("expected at least one actor")
    result = []
    for key in KEYS:
        values = [
            row["context"][key] for row in features if row["context"][key] is not None
        ]
        result.extend([len(values) / len(features), fmean(values) if values else 0.0])
    return result
