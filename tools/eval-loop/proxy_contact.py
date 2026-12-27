"""Run or review the fixed Pylon AIE proxy Cannon contact drills."""

from collections import Counter
from math import dist

from clips import WORKERS
from front_drill import checked_front, run_cases
from front_response import WORKER_TYPES
from warp_contact import foundations

SETTINGS = {
    "arena": "PylonAIE_v4.SC2Map",
    "seed": 5239187,
    "race": "Protoss",
    "rush": True,
}
HOME = (72.5, 171.5)
CASES = ("stack", "pair", "lone", "triple", "early", "late", "near", "far")
CANNON_COUNT = {"lone": 1, "pair": 2, "triple": 3}
TIMING_SHIFT = {"early": -320, "late": 160, "near": -120, "far": 80}
CANNON_SITES = ((1984, 95, 173), (2016, 98, 170), (2792, 94, 170), (3064, 96, 169))


def scenario(case):
    if case not in CASES:
        raise ValueError("unknown proxy contact case")
    front = []

    def place(kind, x, y, tick):
        front.append(
            {
                "kind": kind,
                "tick": tick,
                "ally": False,
                "count": 1,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    place(60, 98, 173, 1192)
    place(60, 96, 171, 1224)
    place(63, 101.5, 175.5, 1952)
    warp = []
    for i, (tick, x, y) in enumerate(CANNON_SITES[: CANNON_COUNT.get(case, 4)]):
        if i >= 2:
            tick += TIMING_SHIFT.get(case, 0)
        place(84, x - 1.5, y, tick - 4)
        warp.append([tick, x, y])
    return {
        "home": list(HOME),
        "natural": [97, 170],
        "front": front,
        "focus": False,
        "waves": [],
        "warp": warp,
    }


def live_zealots(frame):
    return [u for u in frame.get("units", ()) if not u[1] and u[2] == 73 and u[5] > 0]


def cannon_exposure(frames):
    """Find the first visible frame per Cannon and first observed Zealot damage.

    Distances are center to center. Vitality is combined health and shields.
    Damage with a Cannon visible establishes timing, not weapon attribution.
    """
    exposures = {}
    previous = {}
    first_damage = None
    for frame in frames:
        tick = frame["tick"]
        cells = dict(frame.get("enemy_cells", ()))
        cannons = [
            u
            for u in frame.get("units", ())
            if u[1] and u[2] == 66 and u[5] > 0 and cells.get(u[0]) == 2
        ]
        zealots = live_zealots(frame)
        for cannon in cannons:
            tag = cannon[0]
            if tag in exposures:
                continue
            point = cannon[3:5]
            front = min(
                zealots, key=lambda u: (dist(u[3:5], point), u[0]), default=None
            )
            exposures[tag] = {
                "tick": tick,
                "site": point,
                "vitality": cannon[5],
                "nearest_zealot": None
                if front is None
                else {
                    "tag": front[0],
                    "point": front[3:5],
                    "vitality": front[5],
                    "distance": round(dist(front[3:5], point), 3),
                },
            }
        if cannons and first_damage is None:
            hits = [
                {"tag": u[0], "point": u[3:5], "before": previous[u[0]], "after": u[5]}
                for u in zealots
                if u[0] in previous and u[5] < previous[u[0]]
            ]
            if hits:
                first_damage = {
                    "tick": tick,
                    "zealots": hits,
                    "visible_cannons": len(cannons),
                }
        previous = {u[0]: u[5] for u in zealots}
    return {
        "first_visible": list(exposures.values()),
        "first_damage_with_visible_cannon": first_damage,
    }


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, frames, guest = checked_front(
        path, limit, hashes, spec, allow_terminal=True, **SETTINGS
    )
    side = host["player_id"]
    sites = foundations(spec["warp"], guest["warp_orders"], game, side)
    cleared = [site["died"] for site in sites if site["died"] is not None]
    lost = Counter(k for _, owner, k, *_ in game["kills"] if owner == side)
    kills = Counter(k for _, owner, k, *_ in game["kills"] if owner == 3 - side)
    end = game["end"]
    checkpoint = next(
        (p for p in reversed(host["checkpoints"]) if p["tick"] == end), {}
    )
    shadow = host.get("shadow") or {}
    first = shadow.get("first_difference")
    launch = (host["rush"]["exit"] or {}).get("launched")
    return {
        "case": path.stem,
        "player_id": side,
        "result": host["result"],
        "end": end,
        "first": first["tick"] if first else None,
        "first_difference": first,
        "sites": sites,
        "sites_cleared": len(cleared),
        "all_sites_cleared_tick": max(cleared) if len(cleared) == len(sites) else None,
        "lost": lost,
        "kills": kills,
        "casualties": game["kills"],
        "workers": {
            "lost": sum(lost[k] for k in WORKERS),
            "killed": sum(kills[k] for k in WORKERS),
            "ours_at_end": checkpoint.get("workers"),
            "ours_observed_at_end": sum(
                not u[1] and u[2] in WORKER_TYPES and u[5] > 0
                for u in frames[-1]["units"]
            ),
        },
        "births": [
            t for t, owner, k, *_ in game["born"] if owner == side and k == "Zealot"
        ],
        # No allied Zealots are spawned in these drills.
        "trained_zealots_surviving": len(live_zealots(frames[-1])),
        "cannon_exposure": cannon_exposure(frames),
        "charged": host["stats"]["charged_events"],
        "launch_tick": launch["tick"] if launch else None,
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        **SETTINGS,
        cases=CASES,
        limits=[5600, 4200, 6720, 8064],
    )
