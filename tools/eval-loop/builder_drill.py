"""Measure an expansion attempt under site pressure and simultaneous raids."""

from math import dist

HOME = (142.5, 33.5)
SITE = (143.5, 86.5)
BLOCKED = "Some(318)/Some(ActionResult(44))"
# Acropolis, Random as Terran against Z2 in package run 008 at 7dd2efa6.
# Keep the original approach, then vary whether the Zergling arrives before
# placement or while building. The computer controls it after the spawn.
CASES = {
    "approach": (5980, 1, 140, 83),
    "blocked": (6008, 1, 143, 86),
    "second": (6036, 1, 143, 86),
    "three": (6024, 3, 143, 84),
    "late": (6200, 2, 143, 84),
    "both": (5980, 1, 140, 83),
    "natural": (5980, 1, 60, 139),
}


def seed(key):
    return 5229229 if key == "second" else 6791


def scenario(key):
    def lings(tick, count, x, y):
        return {
            "tick": tick,
            "count": count,
            "kind": 105,
            "ally": False,
            "dx": x - HOME[0],
            "dy": y - HOME[1],
        }

    waves = [lings(*CASES[key])]
    if key in ("both", "natural"):
        waves.append(lings(5972, 4, 143.5, 53.5))
    return waves


def measure(game, frames, errors):
    attempts = []
    escorts = []
    for frame in frames:
        for c in frame["commands"]:
            if c["code"] != 1 or not c.get("point") or dist(c["point"], SITE) > 1:
                continue
            if c["ability"] == 318:
                attempts.append([frame["tick"], c["tags"][0]])
            if c["source"] == 2 and c["ability"] == 23:
                escorts.append([frame["tick"], c["tags"]])
    if not attempts:
        raise ValueError("third base never attempted at the expected site")
    halls = [
        u
        for u in frames[-1]["units"]
        if not u[1] and u[2] == 18 and dist(u[3:5], SITE) < 1
    ]
    return {
        "orders": attempts,
        "escorts": escorts,
        "placement_errors": errors.get(BLOCKED, 0),
        "starts": [
            t
            for t, side, k, x, y, *_ in game["buildings"]
            if side == 1 and k == "CommandCenter" and dist((x, y), SITE) < 1
        ],
        "hp_at_end": round(halls[0][5]) if halls else None,
        "site_losses": [
            r
            for r in game["kills"]
            if r[0] >= attempts[0][0] and dist(r[3:5], SITE) <= 15
        ],
    }
