"""Measure whether melee raiders survive pursuit and still threaten the opponent."""

import math
from collections import Counter

from front_drill import checked_front, run_cases

MAP = "UltraloveAIE_v2.SC2Map"
SEED = 6792
CASES = (
    "contact",
    "near",
    "far",
    "straight",
    "support",
    "still",
    "marine",
    "reaper",
    "stalker",
)
# Rust Z vs Racket T2, Ultralove, loop 4280. Recreate positions only.
PACK = (
    (125.58, 112.06),
    (126.20, 112.39),
    (126.86, 112.59),
    (126.16, 111.81),
    (126.73, 111.81),
    (127.33, 112.08),
)


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown pursuit case")
    home = [42.5, 46.5]
    front = []

    def unit(ally, kind, x, y, count=1, tick=40):
        front.append(
            {
                "tick": tick,
                "kind": kind,
                "ally": ally,
                "dx": x - home[0],
                "dy": y - home[1],
                "count": count,
            }
        )

    for x, y in PACK:
        unit(True, 105, x, y)
    # Keep the rest of the army separate from the six original pursuers.
    unit(True, 105, 79, 57, 2)
    kind = {"marine": 48, "stalker": 74, "reaper": 49}.get(key, 53)
    unit(False, kind, 119.3 + {"near": 2, "far": -1}.get(key, 0), 114.73)
    if key == "support":
        unit(True, 110, 112, 117, 2, tick=184)
    return {
        "home": home,
        "natural": [102, 121] if key == "straight" else [105, 134],
        "front": front,
        "kite": key != "still",
        "focus": False,
        "waves": [],
    }


def identify(samples, spec):
    old = {u[0] for u in samples[10]["units"]}
    fresh = [u for u in samples[11]["units"] if u[0] not in old]
    pack = {
        u[0]
        for u in fresh
        if not u[1] and u[2] == 105 and any(math.dist(u[3:5], p) < 4 for p in PACK)
    }
    foe = next(w for w in spec["front"] if not w["ally"])
    point = [spec["home"][0] + foe["dx"], spec["home"][1] + foe["dy"]]
    enemies = [
        u[0]
        for u in fresh
        if u[1] and u[2] == foe["kind"] and math.dist(u[3:5], point) < 2
    ]
    if len(pack) != len(PACK) or len(enemies) != 1:
        raise ValueError("missing pursuit participants")
    if any(w["tick"] == 184 for w in spec["front"]):
        prev = {u[0] for u in samples[46]["units"]}
        if (
            sum(
                1
                for u in samples[47]["units"]
                if not u[1] and u[2] == 110 and u[0] not in prev
            )
            != 2
        ):
            raise ValueError("missing support pair")
    return pack, enemies[0]


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, samples, evidence = checked_front(
        path, limit, hashes, spec, arena=MAP, seed=SEED, race="Zerg"
    )
    side = host["player_id"]
    pack, enemy = identify(samples, spec)
    steps = evidence.get("kite_orders", [])
    if any(actor != enemy or not 44 <= tick < limit for tick, actor, _ in steps):
        raise ValueError("unexpected kiting unit or time")
    base = game["bases"][str(3 - side)][1:]
    seen = [
        (s["tick"], u[5]) for s in samples[11:] for u in s["units"] if u[0] == enemy
    ]
    reached = {
        u[0]
        for s in samples[11:]
        for u in s["units"]
        if u[0] in pack and math.dist(u[3:5], base) <= 10
    }
    kills = Counter(k[2] for k in game["kills"] if k[1] != side)
    return {
        "case": path.stem,
        "limit": limit,
        "survivors": sum(u[0] in pack and u[5] > 0 for u in samples[-1]["units"]),
        "own_losses": dict(Counter(k[2] for k in game["kills"] if k[1] == side)),
        "enemy_losses": dict(kills),
        "worker_kills": kills["Drone"],
        "reached_main": len(reached),
        "last_visible_tick": seen[-1][0],
        "last_visible_hp": seen[-1][1],
        "kite_orders": len(steps),
        "first_difference": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


def main():
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Zerg",
        cases=CASES,
        limits=(480, 960),
    )


if __name__ == "__main__":
    main()
