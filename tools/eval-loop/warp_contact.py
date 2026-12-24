"""Measure Cannon denial before completion and the mining cost on Ultralove."""

from collections import Counter

import cannon_contact
from front_drill import checked_front, run_cases

# Vary position and firepower independently of the Cannon orders.
ESCORTS = {
    "guard": [(74, 44, 57)],
    "near": [(74, 43, 53)],
    "back": [(74, 45, 59)],
    "twice": [(74, 44, 57), (74, 39, 57)],
    "marine": [(48, 44, 57)],
    "pack": [(48, 44, 57), (48, 40, 57), (48, 41, 56)],
}
CASES = ["site", "single", "pair", "flank", "double", *ESCORTS]


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown construction case")
    raid = cannon_contact.scenario("decoy")
    x0, y0 = raid["home"]

    def place(kind, x, y, tick):
        raid["front"].append(
            {
                "kind": kind,
                "count": 1,
                "ally": False,
                "tick": tick,
                "dx": x - x0,
                "dy": y - y0,
            }
        )

    # The guest mines normally. Supply the tech away from the host and
    # use real build orders so SC2 handles payment, pathing and growth.
    place(60, 131, 131, 8)
    place(63, 133.5, 131.5, 48)
    place(84, 42.6, 56.8, 1812)
    raid["warp"] = [[1816, 46 if key == "flank" else 43, 55]]
    if key != "single":
        place(84, 39, 59.5, 1812 if key == "double" else 2008)
        raid["warp"].append([1816 if key == "double" else 2016, 38, 58])
    if key == "site":
        place(84, 32.6, 57.1, 2220)
        raid["warp"].append([2224, 34, 57])
    for kind, x, y in ESCORTS.get(key, ()):
        place(kind, x, y, 1804)
    return raid


def foundations(planned, orders, game, side):
    """Require a real start per order. A placement failure is not a kill."""
    starts = [
        (t, x, y, done, dead)
        for t, s, k, x, y, done, dead, *_ in game["buildings"]
        if s != side and k == "PhotonCannon"
    ]
    if len(orders) != len(planned) or len(starts) != len(planned):
        raise ValueError("missing or extra Cannon orders or foundations")
    used = set()
    rows = []
    for command, (issued, tag, x, y) in zip(planned, orders, strict=True):
        if command != [issued, x, y] or not tag or (issued, tag) in used:
            raise ValueError("unexpected order or reused builder")
        used.add((issued, tag))
        matches = [r for r in starts if r[1:3] == (x, y)]
        if len(matches) != 1:
            raise ValueError("Cannon site differs from the plan")
        start, _, _, done, dead = matches[0]
        if (
            not issued <= start < game["end"]
            or not start
            <= (done if done is not None else start)
            <= (dead if dead is not None else game["end"])
            <= game["end"]
        ):
            raise ValueError("invalid Cannon timing")
        state = (
            "completed"
            if done is not None
            else "denied"
            if dead is not None
            else "unfinished"
        )
        rows.append(
            {
                "site": [x, y],
                "start": start,
                "completed": done,
                "died": dead,
                "state": state,
            }
        )
    return rows


def pulls(frames):
    for frame in frames:
        units = {u[0]: u for u in frame.get("units", [])}
        for c in frame["commands"]:
            target = units.get(c.get("target"))
            if (
                c["code"] != 1
                or c["ability"] != 23
                or not target
                or not target[1]
                or target[2] != 66
            ):
                continue
            workers = [
                tag
                for tag in c["tags"]
                if (u := units.get(tag)) and not u[1] and u[2] in (45, 84, 104)
            ]
            if workers:
                yield [frame["tick"], c["target"], workers]


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, frames, guest = checked_front(
        path, limit, hashes, spec, rush=True, **cannon_contact.SETTINGS
    )
    side = host["player_id"]
    sites = foundations(spec["warp"], guest.get("warp_orders", []), game, side)
    diff = host.get("shadow", {}).get("first_difference")
    last = host["checkpoints"][-1] if host["checkpoints"] else None
    return {
        "case": path.stem,
        "first_change": diff["tick"] if diff else None,
        "end": game["end"],
        "sites": sites,
        "pulls": list(pulls(frames)),
        "lost": dict(Counter(k for _, s, k, *_ in game["kills"] if s == side)),
        "minerals": host["score"]["collected_minerals"],
        "assignments": [b["assigned"] for b in last["bases"]]
        if last and last["tick"] == game["end"]
        else None,
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        **cannon_contact.SETTINGS,
        cases=CASES,
        limits=[5600, 3200],
        rush=True,
    )
