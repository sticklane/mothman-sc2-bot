"""Check target selection and retries after a lifted Orbital escapes in 5239143.

The case name describes the initial ground approach. The guest can move
after reveal. A ground objective kill and finishing the game are separate.
"""

import argparse
from functools import partial
from math import dist
from pathlib import Path

from clips import _streams
from friendly_fire import Tracker
from front_drill import checked_front, losses, run_cases
from route_stalls import routes
from rust_outcome import action_rates

HOME = [38.5, 141.5]
DEPOT = (142.0, 45.0)
ORBITALS = {"unreachable": (102.91, 152.0), "reachable": (96.5, 134.5)}
REVEAL = 2400
CASES = ("unreachable", "reachable", "absent", "pocket")
SETTINGS = {"arena": "MagannathaAIE_v2.SC2Map", "seed": 5239143, "race": "Terran"}
FORCES = {"Terran": 48, "Protoss": 74, "Zerg": 110}
LIMITS = (6048, 8064, 12096, 16128, 20160)
# Raw train abilities for mobile units that can attack the lifted Orbital.
FIGHTER_TRAIN = {
    "Terran": {
        560: "Marine",
        594: "Thor",
        597: "Cyclone",
        623: "Battlecruiser",
        624: "VikingFighter",
    },
    "Protoss": {
        917: "Stalker",
        1414: "Stalker",
        946: "Phoenix",
        948: "Carrier",
        950: "VoidRay",
        955: "Tempest",
    },
    "Zerg": {1345: "Hydralisk", 1346: "Mutalisk", 1353: "Corruptor", 1632: "Queen"},
}


def scenario(case, race=SETTINGS["race"]):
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

    fighter = FORCES[race]
    spawn(19, DEPOT)
    spawn(fighter, (96.5, 146.5), ally=True)
    spawn(fighter, (95.5, 147.5), ally=True)
    # One ground fighter can repeatedly stall on the inside of the eastern cliff.
    spawn(fighter, (54.55, 130.0) if case == "pocket" else (91.5, 136.5), ally=True)
    spawn(fighter, (133.5, 44.5), ally=True)
    spawn(fighter, (39.0, 136.0), ally=True, count=4)
    if case in ORBITALS:
        spawn(134, ORBITALS[case])
    return {
        "home": HOME,
        "natural": list(DEPOT),
        "front": front,
        "focus": False,
        "waves": [],
    }


def score_orders(frames, case, race=SETTINGS["race"]):
    first_seen = {}
    first_direct_attack = {}
    first_observed_orbital_damage = None
    approaches = {"orbital": [], "depot": []}
    army_attacks = 0
    production = []
    for frame in frames:
        if frame.get("tick", 0) < REVEAL:
            continue
        tick = frame["tick"]
        enemies = {
            unit[0]: unit
            for unit in frame["units"]
            if unit[1] and unit[2] in (19, 134) and unit[5] > 0
        }
        for unit in enemies.values():
            first_seen.setdefault("orbital" if unit[2] == 134 else "depot", tick)
            # A debug-spawned Orbital begins with 1500 health.
            if (
                unit[2] == 134
                and unit[5] < 1500
                and first_observed_orbital_damage is None
            ):
                first_observed_orbital_damage = tick
        for command in frame["commands"]:
            fighter = FIGHTER_TRAIN[race].get(command["ability"])
            if command["source"] == 1 and command["code"] == 1 and fighter:
                production.append(
                    {
                        "tick": tick,
                        "unit": fighter,
                        "ability": command["ability"],
                        "tags": command["tags"],
                    }
                )
            if (
                command["source"] != 2
                or command["ability"] != 23
                or command["code"] != 1
                or command["queue"]
            ):
                continue
            army_attacks += 1
            unit = enemies.get(command["target"])
            if unit:
                first_direct_attack.setdefault(
                    "orbital" if unit[2] == 134 else "depot", tick
                )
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
        "first_direct_attack": first_direct_attack,
        "first_observed_orbital_damage": first_observed_orbital_damage,
        "army_attacks_after_spawn": army_attacks,
        "target_orders": approaches,
        "fighter_production_orders": production,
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


def enemy_orbital_kills(kills, side):
    return [
        row for row in kills if row[1] == 3 - side and row[2] == "OrbitalCommandFlying"
    ]


def enemy_orbital_deaths(events, side):
    tracker = Tracker()
    deaths = []
    for event in events:
        tracker.observe(event)
        if not event["_event"].endswith(".SUnitDiedEvent"):
            continue
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        if tracker.dead.get(tag) == (3 - side, "OrbitalCommandFlying"):
            deaths.append(
                {
                    "tick": event["_gameloop"],
                    "point": [event.get("m_x"), event.get("m_y")],
                    "killer_player": event.get("m_killerPlayerId"),
                }
            )
    return deaths


def review(path, limit, hashes, race=SETTINGS["race"]):
    case = path.stem
    spec = scenario(case, race)
    host, game, frames, _ = checked_front(
        path,
        limit,
        hashes,
        spec,
        allow_terminal=True,
        **(SETTINGS | {"race": race}),
    )
    side = host["player_id"]
    check_reveal(frames, spec)
    movement = routes(frames)
    orbital_deaths = []
    if case in ORBITALS:
        with _streams(Path(host["replay_path"])) as (archive, _, protocol):
            events = protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
            orbital_deaths = enemy_orbital_deaths(events, side)
    return {
        "case": case,
        "race": race,
        "result": host["result"],
        "end": host["end_tick"],
        "first_change": host.get("shadow", {}).get("first_difference"),
        **score_orders(frames, case, race),
        "actions": action_rates(host),
        "repeated_unit_orders": movement["repeated_unit_orders"],
        "entirely_repeated_commands": movement["entirely_repeated_commands"],
        "epm_omissions": movement["epm_omissions"],
        "losses": losses(game["kills"], side),
        "enemy_orbital_kills": enemy_orbital_kills(game["kills"], side),
        "enemy_orbital_deaths": orbital_deaths,
        "enemy_building_kills": [
            row for row in game["kills"] if row[1] != side and row[-1]
        ],
    }


def main(argv=None):
    # The shared runner parses the other drill options.
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--race", choices=FORCES, default=SETTINGS["race"])
    args, remaining = parser.parse_known_args(argv)
    run_cases(
        __doc__
        + " Use --race {Terran,Protoss,Zerg} to select the host (default: Terran).",
        partial(scenario, race=args.race),
        partial(review, race=args.race),
        cases=CASES,
        limits=LIMITS,
        host_support=args.race == "Terran",
        argv=remaining,
        **(SETTINGS | {"race": args.race}),
    )


if __name__ == "__main__":
    main()
