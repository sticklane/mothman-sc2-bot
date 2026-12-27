"""Run or review the replay-derived PylonAIE natural approach drills."""

from collections import Counter

from clips import WORKERS
from front_drill import checked_front, run_cases

SETTINGS = {"arena": "PylonAIE_v4.SC2Map", "seed": 5239786, "race": "Protoss"}
HOME = (175.5, 76.5)
CASES = (
    "east",
    "east-workers",
    "east-close-workers",
    "east-workers-heavy",
    "north-kite",
    "short-kite",
)
ARMY = {"Marine", "Zealot", "Stalker"}


def scenario(key):
    if key not in CASES:
        raise ValueError(f"unknown natural approach case: {key}")
    front = []

    def place(ally, kind, x, y, tick=40):
        front.append(
            {
                "kind": kind,
                "tick": tick,
                "ally": ally,
                "count": 1,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    place(True, 74, 102.2, 163.4)
    for x, y in ((101.3, 164.8), (102.3, 164.6), (103.1, 164.1)):
        place(True, 73, x, y)

    place(False, 48, 97.6, 165.7)
    offset = 3.2 if key == "east-close-workers" else 0.0
    arrivals = (
        (92.2, 168.3, 64),
        (91.2, 168.6, 64),
        (91.5, 168, 64),
        (90.6, 168.2, 64),
        (91, 167.6, 72),
        (90.2, 167.6, 72),
        (92, 168.6, 148),
        (90, 167.5, 172),
    )
    for x, y, tick in arrivals:
        place(False, 48, x + offset, y, tick)
    if key == "east-workers-heavy":
        for x, y, tick in (
            (92.7, 166.6, 72),
            (92.7, 167.6, 72),
            (92.7, 169.4, 72),
            (91, 170.4, 88),
        ):
            place(False, 48, x, y, tick)
    if "workers" in key:
        for x, y in (
            (98.4, 166.4),
            (99.2, 167.6),
            (100, 168.4),
            (99.7, 170.5),
            (99, 172),
        ):
            place(False, 45, x, y, 52)

    kite = key.endswith("kite")
    anchor = {"short-kite": [88, 169], "north-kite": [91, 177]}.get(key, [98, 166])
    return {
        "home": list(HOME),
        "natural": anchor,
        "front": front,
        "focus": False,
        "kite": kite,
        "advance": not kite,
        "waves": [],
    }


def outcomes(kills, side):
    losses = Counter(kind for _, owner, kind, *_ in kills if owner == side)
    return {
        "army_lost": {kind: n for kind, n in losses.items() if kind in ARMY},
        "workers_lost": {kind: n for kind, n in losses.items() if kind in WORKERS},
    }


def review(path, limit, hashes):
    host, game, frames, guest = checked_front(
        path, limit, hashes, scenario(path.stem), **SETTINGS
    )
    if any(cmd["code"] != 1 for frame in frames for cmd in frame["commands"]):
        raise ValueError("unaccepted host command in captured observations")
    side = host["player_id"]
    change = (host.get("shadow") or {}).get("first_difference")
    kills = game["kills"]
    return {
        "case": path.stem,
        "end": game["end"],
        "result": host["result"],
        "first_change": change["tick"] if change else None,
        "host": outcomes(kills, side),
        "guest": outcomes(kills, 3 - side),
        "host_charged_events": host["stats"]["charged_events"],
        "guest_orders_issued": guest["issued"],
        "army_deaths": [row[:5] for row in kills if row[2] in ARMY],
    }


if __name__ == "__main__":
    run_cases(__doc__, scenario, review, **SETTINGS, cases=CASES, limits=[536, 672])
