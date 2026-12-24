"""Cross two expansion guards with different sizes of Marine and Marauder raids."""

import math
from collections import Counter

from assault_study import score
from evacuation_drill import HOME, MAP, SEED, SOUTH, line
from evacuation_drill import scenario as mining_lines
from front_drill import checked_front, run_cases

# The two formations and the 8/12 contacts come from the Incorporeal t6
# comparison. The smaller groups test when it is still possible to hold.
GUARDS = {"two": {73: 2}, "four": {73: 3, 74: 1}}
CASES = {
    f"{formation}{size}": (guards, size)
    for formation, guards in GUARDS.items()
    for size in (4, 6, 8, 12)
}
START = 300
RADIUS = 15


def scenario(key):
    guards, size = CASES[key]
    spec = mining_lines("south")
    waves = spec["front"] = [w for w in spec["front"] if w["ally"]]

    def add(ally, kind, count, x, y):
        waves.append(
            {
                "tick": START - 4 if ally else START,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": SOUTH[0] + x - HOME[0],
                "dy": SOUTH[1] + y - HOME[1],
            }
        )

    add(True, 73, guards[73], -3, 6)
    if 74 in guards:
        add(True, 74, guards[74], -2, 7)
    add(False, 48, size - 2, -4, 13)
    add(False, 51, 2, 0, 13)
    return spec


def response(frames, guards, center=SOUTH):
    """Follow original guards even when reinforcements arrive later."""
    start = frames[0]
    if start["tick"] != START:
        raise ValueError("missing guard departure frame")
    tags = {
        u[0]: u[2]
        for u in start["units"]
        if not u[1] and u[2] in (73, 74) and math.dist(u[3:5], center) <= RADIUS
    }
    if Counter(tags.values()) != guards:
        raise ValueError("unexpected starting guards")
    contact = None
    first_return = None
    redirected = set()
    outgoing = set()
    peak = 0
    for frame in frames:
        seen = sum(
            u[1] and u[2] in (48, 51) and math.dist(u[3:5], center) <= RADIUS
            for u in frame["units"]
        )
        peak = max(peak, seen)
        if seen and contact is None:
            contact = frame["tick"]
        for cmd in frame["commands"]:
            if (
                cmd["code"] != 1
                or cmd["ability"] not in (23, 3674, 16)
                or cmd.get("queue")
                or not cmd.get("point")
            ):
                continue
            selected = tags.keys() & set(cmd["tags"])
            if math.dist(cmd["point"], center) > RADIUS:
                if contact is None:
                    outgoing.update(selected)
            elif contact is not None and selected & outgoing:
                if first_return is None:
                    first_return = frame["tick"]
                redirected.update(selected & outgoing)
    if contact is None:
        raise ValueError("no visible attack on the mineral line")
    alive = {u[0] for u in frames[-1]["units"] if not u[1]}
    return {
        "first_contact": contact,
        "peak_visible": peak,
        "sent_away": len(outgoing),
        "first_return_order": first_return,
        "redirected": len(redirected),
        "guard_survivors": len(tags.keys() & alive),
    }


def rebuilds(frames, center):
    """Track accepted orders and visible foundations separately at this line."""
    if not frames or frames[0]["tick"] != START:
        raise ValueError("missing original expansion")

    def halls(frame):
        return {
            u[0]
            for u in frame["units"]
            if not u[1] and u[2] == 59 and math.dist(u[3:5], center) < 12 and u[5] > 0
        }

    initial = halls(frames[0])
    if len(initial) != 1:
        raise ValueError("expected one original Nexus")
    first_missing = None
    attempts = []
    seen = set()
    for frame in frames:
        present = halls(frame)
        if initial & present:
            continue
        if first_missing is None:
            first_missing = frame["tick"]
        seen.update(present)
        for c in frame["commands"]:
            if (
                c["code"] != 1
                or c["ability"] != 880
                or not c.get("point")
                or math.dist(c["point"], center) >= 12
            ):
                continue
            visible = sum(
                u[1] and u[2] in (48, 51) and math.dist(u[3:5], c["point"]) <= RADIUS
                for u in frame["units"]
            )
            attempts.append({"tick": frame["tick"], "visible_attackers": visible})
    return {
        "first_missing": first_missing,
        "orders": attempts,
        "foundations": len(seen),
        "replacements_lost": len(seen - halls(frames[-1])),
    }


def review(path, limit, hashes):
    key = path.stem
    host, game, samples, _ = checked_front(
        path, limit, hashes, scenario(key), arena=MAP, seed=SEED, race="Protoss"
    )
    side = host["player_id"]
    losses = score(game["kills"], side)
    kills = score(game["kills"], 3 - side)
    return {
        "case": key,
        "limit": limit,
        "response": response(samples[START // 4 :], CASES[key][0]),
        "line": line(samples, SOUTH),
        "rebuilds": rebuilds(samples[START // 4 :], SOUTH),
        "losses": losses,
        "kills": kills,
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
