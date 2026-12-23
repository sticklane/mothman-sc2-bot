"""Recreate a screened Tank and measure losses using the replay tracker."""

import math
from collections import Counter

# Mothman-TR vs Mothman-TC on Acropolis, loop 6960. Tracker positions
# are integer cells. SC2 separates the two overlapping Marine spawns.
CASES = {"gunpair", "gunopen", "gunwave", "gunrelief"}


def setup(name, place):
    # The replay was from the southeast. Supply northwest coordinates
    # to the shared placement helper, which mirrors for southeast starts.
    if name != "gunopen":
        place(False, 32, 1, 135, 64)
    place(False, 48, 1, 136, 68)
    place(True, 48, 2, 131, 71)
    # Vary the amount and timing of support.
    place(True, 48, 12 if name == "gunwave" else 2, 117, 79)
    if name == "gunrelief":
        place(True, 48, 2, 116, 79, 128)


def volleys(kills, side):
    """One group per firing unit and loop, including single casualties."""
    hits = Counter(
        (tick, tag)
        for tick, victim, _, _, _, killer, tag in kills
        if victim == side and killer == 3 - side
    )
    return [
        {"tick": tick, "tank": tag, "losses": count}
        for (tick, tag), count in sorted(hits.items())
    ]


def review(samples, spec, game, side):
    """Keep raw contact, terrain visibility and damage attribution separate."""
    start = spec["front"][0]["tick"]
    troops = set()
    waves = Counter()
    defenders = {}
    for wave in spec["front"]:
        if wave["ally"]:
            waves[wave["tick"], wave["kind"]] += wave["count"]
        else:
            defenders[wave["kind"]] = wave
    for (tick, kind), count in waves.items():
        t = tick // 4
        before = {u[0] for u in samples[t]["units"]}
        new = {
            u[0]
            for u in samples[t + 1]["units"]
            if u[0] not in before and not u[1] and u[2] == kind
        }
        if len(new) != count or troops & new:
            raise ValueError(f"wrong reinforcement count at {tick}")
        troops.update(new)
    for kind, unit in ((32, "SiegeTankSieged"), (48, "Marine")):
        spawned = [
            (t, x, y)
            for t, owner, name, x, y, *_ in game["born"]
            if owner == 3 - side and name == unit
        ]
        if kind not in defenders:
            if spawned:
                raise ValueError(f"unexpected {unit} in the control")
            continue
        wave = defenders[kind]
        x, y = spec["home"]
        expected = x + wave["dx"], y + wave["dy"]
        if (
            len(spawned) != 1
            or not start <= spawned[0][0] <= start + 4
            or math.dist(spawned[0][1:], expected) > 1.5
        ):
            raise ValueError(f"missing or displaced {unit}")
    contacts = [
        (frame["tick"], dict(frame.get("enemy_cells", ())).get(u[0]))
        for frame in samples[start // 4 + 1 :]
        for u in frame["units"]
        if u[1] and u[2] == 32
    ]
    groups = volleys(game["siege_fire"], side)
    return troops, {
        "first_contact": contacts[0][0] if contacts else None,
        "first_visible_cell": next((t for t, cell in contacts if cell == 2), None),
        "tank_lost_at": next(
            (
                t
                for t, owner, name, *_ in game["kills"]
                if owner == 3 - side and name == "SiegeTankSieged"
            ),
            None,
        ),
        "lethal_volleys": groups,
        "tank_kills": sum(g["losses"] for g in groups),
        "largest_volley": max((g["losses"] for g in groups), default=0),
    }
