"""Compare miner survival, continued mining and base defense under sustained raids."""

from collections import Counter

from evacuation_drill import HOME, MAP, NORTH, SEED, SOUTH, WEST, line
from front_drill import checked_front, run_cases

# Pylon 5239779 had repeated Banshee attacks on SCVs. Magannatha 5239775
# had mixed Zergling and Roach attacks on successive lines. These are
# synthetic approaches on Persephone, with a scripted attack move, no
# cloak and no upgrades. Two working lines and a third refuge use SC2
# mineral and gas layouts. The guest can also spawn off-race units.
AIR = [(55, 4, 52, 64)]
PACK = [(105, 12, 75, 55), (110, 5, 72, 52)]
CASES = {
    "air": AIR,
    "far": [(55, 4, 66, 66)],
    "pair": [(55, 2, 49, 56)],
    "solo": [(55, 1, 49, 56)],
    "flank": [(55, 4, 49, 54)],
    "mixed": PACK,
    "side": [(105, 14, 74, 59), (110, 6, 73, 61)],
    "screen": [(105, 10, 47, 54), (110, 6, 48, 57)],
    "guard": AIR,
    "reserve": AIR,
    "thin": PACK,
    "held": PACK,
    "two": AIR + [(105, 12, 75, 29), (110, 5, 73, 30)],
    "both": [(55, 3, 49, 56), (55, 3, 68, 21)],
}


def scenario(key):
    front = []

    def add(tick, ally, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    for base in (NORTH, SOUTH, WEST):
        add(8, True, 18, 1, *base)
    for x, y in (NORTH, SOUTH):
        add(12, True, 45, 16, x - 3, y - 3)
    if key in ("guard", "reserve", "held", "thin"):
        n = {"guard": 16, "reserve": 16, "held": 32, "thin": 1}[key]
        add(260, True, 48, n, 60, 34 if key == "reserve" else 52)
    for wave in CASES[key]:
        add(300, False, *wave)
    return {
        "home": HOME,
        "natural": [57, 53],
        "focus": False,
        "advance": True,
        "front": front,
        "waves": [],
    }


def review(path, limit, hashes):
    h, game, samples, _ = checked_front(
        path, limit, hashes, scenario(path.stem), arena=MAP, seed=SEED, race="Terran"
    )
    return {
        "case": path.stem,
        "limit": limit,
        "north": line(samples, NORTH, worker=45, hall=18),
        "south": line(samples, SOUTH, worker=45, hall=18),
        "losses": Counter(k[2] for k in game["kills"] if k[1] == h["player_id"]),
        "kills": Counter(k[2] for k in game["kills"] if k[1] != h["player_id"]),
        "minerals": h["score"]["collected_minerals"],
        "charged": h["stats"]["charged_events"],
        "first_change": (h.get("shadow", {}).get("first_difference") or {}).get("tick"),
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Terran",
        cases=tuple(CASES),
        limits=(896, 1408, 2016),
    )
