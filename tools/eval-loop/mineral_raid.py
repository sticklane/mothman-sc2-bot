"""Defend the natural against Reaper approaches based on Arena game 5229646."""

import math

from front_drill import checked_front, run_cases

SETTINGS = {
    "race": "Protoss",
    "guest_race": "Terran",
    "seed": 6791,
    "arena": "IncorporealAIE_v4.SC2Map",
}
HOME, NATURAL = [32.5, 139.5], [59.5, 138.5]
CONTACT = 5096
CASES = [
    f"{mode}-{count}" for mode in ("base", "workers", "approach") for count in (3, 6, 8)
]


def scenario(case):
    mode, size = case.split("-")
    # The close starts remove most of the warning the original group had.
    dx, dy = (27, -12.5) if mode == "approach" else (24, -6.5)
    wave = {
        "tick": CONTACT,
        "kind": 49,
        "count": int(size),
        "dx": dx,
        "dy": dy,
        "ally": False,
    }
    return {
        "home": HOME,
        "natural": NATURAL,
        "focus": True,
        "worker_first": mode != "base",
        "waves": [wave],
    }


def outcome(host, game, frames):
    def hall(frame):
        return next(
            (
                u[0]
                for u in frame["units"]
                if not u[1] and u[2] == 59 and math.dist(u[3:5], NATURAL) < 1
            ),
            None,
        )

    original = hall(frames[CONTACT // 4])
    if original is None:
        raise ValueError("missing natural at contact")
    staffing = []
    for point in host["checkpoints"]:
        if point["tick"] < CONTACT:
            continue
        assigned = next(
            (b["assigned"] for b in point["bases"] if b["base"] == original), None
        )
        staffing.append([point["tick"], assigned])
    losses = [
        q[0]
        for q in game["kills"]
        if q[1] == host["player_id"] and q[2] == "Probe" and q[0] >= CONTACT
    ]
    return {
        "first_change": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
        "probe_loss_ticks": losses,
        "natural_survived": hall(frames[-1]) == original,
        "assigned": staffing,
    }


def review(path, limit, hashes):
    host, game, frames, _ = checked_front(
        path, limit, hashes, scenario(path.stem), **SETTINGS
    )
    return dict(case=path.stem, **outcome(host, game, frames))


if __name__ == "__main__":
    run_cases(__doc__, scenario, review, cases=CASES, limits=[6720, 8064], **SETTINGS)
