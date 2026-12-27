"""Check target selection and retries after a lifted Orbital escapes in 5239143.

The case name describes the initial ground approach. The guest can move
after reveal. A ground objective kill and finishing the game are separate.
"""

from math import dist

from front_drill import checked_front, losses, run_cases
from route_stalls import routes
from rust_outcome import action_rates

HOME = [38.5, 141.5]
DEPOT = (142.0, 45.0)
ORBITALS = {"unreachable": (102.91, 152.0), "reachable": (96.5, 134.5)}
REVEAL = 2400
CASES = ("unreachable", "reachable", "absent", "pocket")
SETTINGS = {"arena": "MagannathaAIE_v2.SC2Map", "seed": 5239143, "race": "Terran"}


def scenario(case):
    if case not in CASES:
        raise ValueError(f"unknown cleanup case {case}")
    front = []

    def spawn(kind, point, ally=False, count=1):
        x, y = point
        front.append(
            {
                "tick": REVEAL,
                "kind": kind,
                "count": count,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
                "ally": ally,
            }
        )

    spawn(19, DEPOT)
    spawn(48, (96.5, 146.5), ally=True)
    spawn(48, (95.5, 147.5), ally=True)
    # One Marine can repeatedly stall on the inside of the eastern cliff.
    spawn(48, (54.55, 130.0) if case == "pocket" else (91.5, 136.5), ally=True)
    spawn(48, (133.5, 44.5), ally=True)
    spawn(48, (39.0, 136.0), ally=True, count=4)
    if case in ORBITALS:
        spawn(134, ORBITALS[case])
    return {
        "home": HOME,
        "natural": list(DEPOT),
        "front": front,
        "focus": False,
        "waves": [],
    }


def score_orders(frames, case):
    first_seen = {}
    approaches = {"orbital": [], "depot": []}
    army_attacks = 0
    for frame in frames[REVEAL // 4 :]:
        enemies = {
            unit[0]: unit
            for unit in frame["units"]
            if unit[1] and unit[2] in (19, 134) and unit[5] > 0
        }
        for unit in enemies.values():
            first_seen.setdefault(
                "orbital" if unit[2] == 134 else "depot", frame["tick"]
            )
        for command in frame["commands"]:
            if (
                command["source"] != 2
                or command["ability"] != 23
                or command["code"] != 1
                or command["queue"]
            ):
                continue
            army_attacks += 1
            unit = enemies.get(command["target"])
            point = command.get("point")
            for name, target in (("orbital", ORBITALS.get(case)), ("depot", DEPOT)):
                kind = 134 if name == "orbital" else 19
                if (unit and unit[2] == kind) or (
                    target is not None
                    and point is not None
                    and dist(point, target) <= 6
                ):
                    approaches[name].append(
                        {
                            "tick": frame["tick"],
                            "tags": command["tags"],
                            "point": point,
                            "target": command["target"],
                        }
                    )
    return {
        "first_seen": first_seen,
        "army_attacks_after_spawn": army_attacks,
        "target_orders": approaches,
    }


def check_reveal(frames, spec):
    snapshot = next((f for f in frames if f["tick"] == REVEAL + 4), None)
    if not snapshot:
        raise ValueError("missing reveal frame")
    units = list(snapshot["units"])
    for wave in spec["front"]:
        pos = HOME[0] + wave["dx"], HOME[1] + wave["dy"]
        for _ in range(wave["count"]):
            unit = next(
                (
                    u
                    for u in units
                    if u[1] != wave["ally"]
                    and u[2] == wave["kind"]
                    and dist(u[3:5], pos) <= 1.5
                ),
                None,
            )
            if unit is None:
                raise ValueError(
                    f"missing or displaced spawn {wave['kind']} near {pos}"
                )
            units.remove(unit)


def review(path, limit, hashes):
    case = path.stem
    spec = scenario(case)
    host, game, frames, _ = checked_front(
        path,
        limit,
        hashes,
        spec,
        allow_terminal=True,
        **SETTINGS,
    )
    side = host["player_id"]
    check_reveal(frames, spec)
    movement = routes(frames)
    return {
        "case": case,
        "result": host["result"],
        "end": host["end_tick"],
        "first_change": host.get("shadow", {}).get("first_difference"),
        **score_orders(frames, case),
        "actions": action_rates(host),
        "repeated_unit_orders": movement["repeated_unit_orders"],
        "entirely_repeated_commands": movement["entirely_repeated_commands"],
        "epm_omissions": movement["epm_omissions"],
        "losses": losses(game["kills"], side),
        "enemy_building_kills": [
            row for row in game["kills"] if row[1] != side and row[-1]
        ],
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        cases=CASES,
        limits=(6048, 8064),
        host_support=True,
        **SETTINGS,
    )
