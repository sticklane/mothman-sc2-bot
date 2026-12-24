"""Measure the strength that actually arrives at the first defended position."""

from collections import Counter
from math import dist

from expansion_contact import HOME, MAP
from front_drill import checked_front, run_cases

SETTINGS = {"arena": MAP, "seed": 6791, "race": "Protoss", "rush": True}
POST = [41, 108]
# Player vision in game 5231043 showed a Zergling near (129, 37) at
# loop 3536, withdrawing past (113, 30). Approximate the path. The fixed
# Zergling defense is a stress test, not the replay's Queens and Zerglings.
SCOUTS = {
    "scout": (3548, 1, 129, 37),
    "early": (3504, 1, 129, 37),
    "late": (3600, 1, 129, 37),
    "near": (3548, 1, 128, 35),
    "south": (3548, 1, 129, 31),
}
RAIDS = {"raid": (3512, 6, 134, 39), "line": (3512, 6, 144, 40)}
CASES = {"clear": None, **SCOUTS, **RAIDS}


def scenario(key):
    first = CASES[key]
    waves = ([first] if first else []) + [(4256, 12, *POST)]
    spec = {
        "home": HOME,
        "natural": POST,
        "focus": False,
        "advance": key not in RAIDS,
        "waves": [],
        "front": [
            {
                "tick": t,
                "ally": False,
                "kind": 105,
                "count": n,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
            for t, n, x, y in waves
        ],
    }
    if key in SCOUTS:
        spec["withdraw"] = [99, 28]
    return spec


def first_contact(samples):
    """Count nearby support when a Zealot reaches melee distance at the post."""
    for frame in samples:
        if frame["tick"] < 4256:
            continue
        zealots = [
            u[3:5] for u in frame["units"] if not u[1] and u[2] == 73 and u[5] > 0
        ]
        guards = [
            u[3:5]
            for u in frame["units"]
            if u[1] and u[2] == 105 and u[5] > 0 and dist(u[3:5], POST) <= 12
        ]
        closest = min(((dist(z, g), z) for z in zealots for g in guards), default=None)
        if closest and closest[0] <= 2:
            return frame["tick"], sum(dist(z, closest[1]) <= 8 for z in zealots)
    return None, 0


def review(path, limit, hashes):
    host, game, samples, _ = checked_front(
        path, limit, hashes, scenario(path.stem), **SETTINGS, allow_terminal=True
    )
    tick, strength = first_contact(samples)
    side = host["player_id"]
    deaths = Counter((row[1], row[2]) for row in game["kills"])
    diff = host.get("shadow", {}).get("first_difference")
    return {
        "case": path.stem,
        "result": host["result"],
        "end": host["end_tick"],
        "first_change": diff["tick"] if diff else None,
        "exit": host["rush"]["exit"],
        "contact": tick,
        "zealots_at_contact": strength,
        "zealots_lost": deaths[side, "Zealot"],
        "probes_lost": deaths[side, "Probe"],
        "nexus_lost": deaths[side, "Nexus"],
        "drones_killed": deaths[3 - side, "Drone"],
        "hatchery_killed": deaths[3 - side, "Hatchery"],
        "first_new_probe": min(
            (
                t
                for t, s, k, *_ in game["born"]
                if s == side and k == "Probe" and t >= 3504
            ),
            default=None,
        ),
    }


if __name__ == "__main__":
    run_cases(__doc__, scenario, review, **SETTINGS, cases=list(CASES), limits=[6048])
