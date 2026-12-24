"""Test when to leave a defended position and when to return with support."""

from collections import Counter
from math import dist

from front_drill import checked_front, run_cases

SETTINGS = {"arena": "UltraloveAIE_v2.SC2Map", "seed": 6791, "race": "Terran"}
HOME = [141.5, 137.5]
POST = [72, 50]
# Player vision from 5231294. Marine positions at loop 4600 and the
# defenders seen at 4704. Approximate the two Roaches with a single spawn.
COLUMN = [
    (90.1, 67.6),
    (88.1, 65.5),
    (87.6, 65),
    (88.9, 66.4),
    (89.6, 67.1),
    (86.9, 64.3),
]
ROACHES = {
    "spine": 2,
    "plain": 2,
    "solo": 0,
    "one": 1,
    "three": 3,
    "heavy": 4,
    "weak": 2,
    "strong": 2,
    "relief": 2,
}


def scenario(key):
    front = []

    def add(t, k, n, x, y, ally=False):
        front.append(
            {
                "tick": t,
                "kind": k,
                "count": n,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
                "ally": ally,
            }
        )

    # Grow creep on both arms, including the no-Spine control.
    add(4, 137, 1, 71.5, 47.5)
    if key != "plain":
        add(428, 98, 1, *POST)
    if count := ROACHES[key]:
        add(500, 110, count, 75, 51)
    for x, y in COLUMN[: 4 if key == "weak" else 6]:
        add(500, 48, 1, x, y, True)
    if key in ("relief", "strong"):
        for x, y in COLUMN:
            add(824 if key == "relief" else 500, 48, 1, x + 1, y - 1, True)
    return {"home": HOME, "natural": POST, "focus": False, "waves": [], "front": front}


def production(key):
    """Keep defenders and terrain. Let the host build and send its army."""
    spec = scenario(key)
    spec["front"] = [w for w in spec["front"] if not w["ally"]]
    for w in spec["front"]:
        w["tick"] += {137: 3000, 98: 3900, 110: 4000}[w["kind"]]
    return spec


def score(key, side, game, samples, *, opening=False):
    first = None
    spine = None
    for frame in samples:
        if frame["tick"] < 504:
            continue
        for u in frame["units"]:
            if u[1] and u[2] in (98, 110) and u[5] > 0:
                if first is None:
                    first = frame["tick"]
                if u[2] == 98 and spine is None:
                    if dist(u[3:5], POST) > 1 or u[5] != 300:
                        raise ValueError("Spine misplaced or damaged before contact")
                    spine = frame["tick"]
    if first is None or (spine is None) != (key == "plain"):
        raise ValueError("missing contact or unexpected defense")
    deaths = Counter((r[1], r[2]) for r in game["kills"])
    marines = [u for u in samples[-1]["units"] if not u[1] and u[2] == 48]
    if opening:
        expected = sum(s == side and k == "Marine" for _, s, k, *_ in game["born"])
    else:
        expected = sum(w["count"] for w in scenario(key)["front"] if w["ally"])
    if not expected or len(marines) + deaths[side, "Marine"] != expected:
        raise ValueError("incomplete Marine accounting")
    return {
        "case": key,
        "contact": first,
        "spine_seen": spine,
        "marines_lost": deaths[side, "Marine"],
        "marine_hp": sum(u[5] for u in marines),
        "roaches_killed": deaths[3 - side, "Roach"],
        "spine_killed": deaths[3 - side, "SpineCrawler"],
    }


def review(path, limit, hashes, *, opening=False):
    host, game, samples, _ = checked_front(
        path,
        limit,
        hashes,
        (production if opening else scenario)(path.stem),
        **SETTINGS,
        rush=opening,
        allow_terminal=opening,
    )
    result = score(path.stem, host["player_id"], game, samples, opening=opening)
    result.update(end=host["end_tick"], outcome=host["result"])
    if opening:
        result["rush"] = host["rush"]["exit"]
    diff = host.get("shadow", {}).get("first_difference")
    result["first_change"] = diff["tick"] if diff else None
    return result


if __name__ == "__main__":
    import argparse
    from functools import partial

    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--opening", action="store_true")
    args, remaining = parser.parse_known_args()
    run_cases(
        __doc__ + " Use --opening to build the Marines in a real rush.",
        production if args.opening else scenario,
        partial(review, opening=args.opening),
        **SETTINGS,
        rush=args.opening,
        argv=remaining,
        cases=["spine", "plain", "one"] if args.opening else list(ROACHES),
        limits=[6272] if args.opening else [1568, 1120],
    )
