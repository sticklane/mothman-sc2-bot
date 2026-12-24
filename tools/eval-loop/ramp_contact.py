"""Compare the first assault with the follow-up at a defended ramp."""

import argparse
import math
from collections import Counter
from functools import partial

from front_drill import checked_front, run_cases

SETTINGS = {"arena": "IncorporealAIE_v4.SC2Map", "seed": 6791, "race": "Terran"}
HOME = [32.5, 139.5]
# Player vision in 5228832. The six leading Marines at loop 4800 and
# the defenders first seen at 4848. Both Pylons start complete here.
SQUAD = [
    (97.5, 35.1),
    (96.6, 36.2),
    (96.9, 35.6),
    (98.3, 34.5),
    (101.2, 32.3),
    (101.8, 31.8),
]
BATTERIES = [(115, 27), (114, 25), (113, 27)]
STALKERS = [(113, 28.7), (113.4, 31.1), (116.3, 25.5)]
BASE_CASES = ["site", "pylons", "open", "even"]


def scenario(key, *, opening=False):
    if key not in BASE_CASES and (opening or key not in ("mass", "delay")):
        raise ValueError("unknown ramp case")
    front = []

    def add(ally, kind, x, y, tick=204):
        front.append(
            {
                "ally": ally,
                "kind": kind,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
                "count": 1,
                "tick": tick + (4000 if opening else 0),
            }
        )

    if key not in ("open", "even"):
        add(False, 60, 116, 33, 4)
        add(False, 60, 113, 21, 4)
        if key != "pylons":
            for x, y in BATTERIES:
                add(False, 1910, x, y, 100)
    for x, y in STALKERS[: 1 if key == "even" else 3]:
        add(False, 74, x, y)
    if key != "even":
        add(False, 73, 113.4, 30)
    if not opening:
        for x, y in SQUAD:
            add(True, 48, x, y)
        if key in ("mass", "delay"):
            for x, y in SQUAD:
                add(True, 48, x + 1, y + 0.5, 204 if key == "mass" else 440)
    return {
        "home": HOME,
        "natural": [113, 27],
        "focus": False,
        "waves": [],
        "front": front,
    }


def score(spec, side, game, frames, evidence, *, opening=False):
    batteries = evidence.get("batteries", {})
    expected = sum(w["count"] for w in spec["front"] if w["kind"] == 1910)
    if len(batteries) != expected or any(
        b["powered_frames"] <= 0
        or not math.isfinite(b["energy_spent"])
        or b["energy_spent"] < 0
        for b in batteries.values()
    ):
        raise ValueError("missing or unpowered Shield Battery")
    contact = next(
        (
            f["tick"]
            for f in frames
            if any(
                u[1] and u[2] == 74 and math.dist(u[3:5], spec["natural"]) <= 10
                for u in f.get("units", [])
            )
        ),
        None,
    )
    if contact is None:
        raise ValueError("no Stalker contact at the ramp")
    deaths = Counter((s, k) for _, s, k, *_ in game["kills"])
    survivors = [u for u in frames[-1].get("units", []) if not u[1] and u[2] == 48]
    total = (
        sum(s == side and k == "Marine" for _, s, k, *_ in game["born"])
        if opening
        else sum(w["count"] for w in spec["front"] if w["ally"])
    )
    if not total or len(survivors) + deaths[side, "Marine"] != total:
        raise ValueError("incomplete Marine accounting")
    # The rear of the replay column was about 20 tiles from this site.
    # Count each Marine once, even if it repeatedly crosses the perimeter.
    arrived = {
        u[0]
        for frame in frames
        for u in frame.get("units", [])
        if not u[1] and u[2] == 48 and math.dist(u[3:5], spec["natural"]) <= 20
    }
    return {
        "contact": contact,
        "arrived": len(arrived),
        "marines": total,
        "first_10s_lost": sum(
            s == side and k == "Marine" and contact <= t < contact + 224
            for t, s, k, *_ in game["kills"]
        ),
        "marines_lost": deaths[side, "Marine"],
        "reapers_lost": deaths[side, "Reaper"],
        "marine_hp": sum(u[5] for u in survivors),
        "defenders_lost": {
            k: deaths[3 - side, k]
            for k in ("Zealot", "Stalker", "ShieldBattery", "Pylon")
        },
        "battery_energy_drop": sum(b["energy_spent"] for b in batteries.values()),
    }


def review(path, limit, hashes, *, opening=False):
    spec = scenario(path.stem, opening=opening)
    host, game, frames, evidence = checked_front(
        path, limit, hashes, spec, allow_terminal=True, rush=opening, **SETTINGS
    )
    result = score(spec, host["player_id"], game, frames, evidence, opening=opening)
    diff = host.get("shadow", {}).get("first_difference")
    result.update(
        case=path.stem,
        first_change=diff["tick"] if diff else None,
        end=host["end_tick"],
        outcome=host["result"],
    )
    if opening:
        result["rush"] = host["rush"]["exit"]
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--opening", action="store_true")
    args, rest = parser.parse_known_args()
    run_cases(
        __doc__ + " Use --opening to train the attackers from a normal start.",
        partial(scenario, opening=args.opening),
        partial(review, opening=args.opening),
        **SETTINGS,
        rush=args.opening,
        argv=rest,
        cases=BASE_CASES if args.opening else BASE_CASES + ["mass", "delay"],
        limits=[8736, 6720] if args.opening else [2016, 1120],
    )
