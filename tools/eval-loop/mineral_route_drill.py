"""Replay the approach to a mineral line with just one other base."""

from assault_study import score
from evacuation_drill import line
from expansion_guard_drill import START, rebuilds, response
from front_drill import checked_front, run_cases

HOME = [123.5, 24.5]
BASE = [96.5, 25.5]
MAP = "IncorporealAIE_v4.SC2Map"
SEED = 6797
# Relative approach and guard placement from the t6 fight. The third
# was still under construction, so only the main can receive miners.
CASES = {
    "open": (0, 10, 0),
    "guard": (2, 10, 0),
    "left": (2, 10, -4),
    "right": (2, 10, 4),
    "light": (2, 4, 0),
    "small": (0, 2, 0),
}


def scenario(key):
    guards, marines, offset = CASES[key]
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

    add(8, True, 59, 1, *BASE)
    add(12, True, 84, 16, 100, 22)
    if guards:
        add(START - 4, True, 73, guards, 102, 29)
    add(START, False, 48, marines, 95 + offset, 36)
    add(START, False, 51, 2, 96 + offset, 37)
    return {
        "home": HOME,
        "natural": [100, 22],
        "focus": False,
        "advance": True,
        "front": front,
        "waves": [],
    }


def review(path, limit, hashes):
    key = path.stem
    host, game, samples, _ = checked_front(
        path, limit, hashes, scenario(key), arena=MAP, seed=SEED, race="Protoss"
    )
    guards = CASES[key][0]
    return {
        "case": key,
        "limit": limit,
        "response": response(
            samples[START // 4 :], {73: guards} if guards else {}, BASE
        ),
        "line": line(samples, BASE),
        "rebuilds": rebuilds(samples[START // 4 :], BASE),
        "losses": score(game["kills"], host["player_id"]),
        "kills": score(game["kills"], 3 - host["player_id"]),
        "minerals": host["score"]["collected_minerals"],
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Protoss",
        cases=tuple(CASES),
        limits=(2016, 2688),
    )
