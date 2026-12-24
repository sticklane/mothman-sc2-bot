"""Test a Terran rush against the Stalker screen seen on Torches in 5228954."""

from collections import Counter
from math import dist

from front_drill import checked_front, run_cases

SETTINGS = {
    "race": "Terran",
    "rush": True,
    "seed": 6791,
    "arena": "TorchesAIE_v4.SC2Map",
}
HOME = [124.5, 48.5]
CASES = ["pair", "single", "still", "late", "third", "wide"]


def scenario(case):
    def squad(tick, count, x, y):
        return {
            "tick": tick,
            "kind": 74,
            "count": count,
            "dx": x - HOME[0],
            "dy": y - HOME[1],
            "ally": False,
        }

    # Have defenders present before either opening can reach the contact.
    count = {"single": 1, "third": 3}.get(case, 2)
    front = [squad(3296, count, 97 if case == "wide" else 92, 151)]
    if case == "late":
        front.append(squad(4600, 1, 115, 155))
    return {
        "home": HOME,
        "natural": [124.5, 159.5],
        "focus": False,
        "kite": case != "still",
        "waves": [],
        "front": front,
    }


def contact(samples):
    """Use distance as a proximity measure. It cannot confirm a shot."""
    for frame in samples:
        if frame["tick"] < 3296:
            continue
        marines = [
            u[3:5] for u in frame["units"] if not u[1] and u[2] == 48 and u[5] > 0
        ]
        guards = [u[3:5] for u in frame["units"] if u[1] and u[2] == 74 and u[5] > 0]
        nearest = min(((dist(m, s), s) for m in marines for s in guards), default=None)
        if nearest and nearest[0] <= 6:
            return frame["tick"], sum(dist(m, nearest[1]) <= 10 for m in marines)
    raise ValueError("no Marine reached the Stalker screen")


def review(path, limit, hashes):
    host, game, frames, guest = checked_front(
        path, limit, hashes, scenario(path.stem), allow_terminal=True, **SETTINGS
    )
    side = host["player_id"]
    tick, arrived = contact(frames)
    losses = Counter((u[1], u[2]) for u in game["kills"])
    change = host.get("shadow", {}).get("first_difference")
    return {
        "case": path.stem,
        "end": host["end_tick"],
        "result": host["result"],
        "first_change": change["tick"] if change else None,
        "barracks": [
            [b[0], b[5]]
            for b in game["buildings"]
            if b[1] == side and b[2] == "Barracks" and b[0] < tick
        ],
        "exit": host["rush"]["exit"],
        "contact": tick,
        "marines_nearby": arrived,
        "kite_orders": len(guest.get("kite_orders", [])),
        "marines_lost": losses[side, "Marine"],
        "stalkers_killed": losses[3 - side, "Stalker"],
        "base_killed": losses[3 - side, "Hatchery"],
    }


if __name__ == "__main__":
    run_cases(__doc__, scenario, review, **SETTINGS, cases=CASES, limits=[6048, 6720])
