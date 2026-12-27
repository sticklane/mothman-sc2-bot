"""Replay-inspired drills for repeated attacks into a defended position."""

import argparse
from collections import Counter
from dataclasses import dataclass
from functools import partial
from math import dist

from front_drill import checked_front, losses, run_cases
from rust_outcome import action_rates

MATCHES = {
    "spine": ("LeyLinesAIE_v3.SC2Map", 5239762, "Zerg", [155.5, 133.5], [40.5, 69.5]),
    "battery": (
        "IncorporealAIE_v4.SC2Map",
        5238104,
        "Protoss",
        [32.5, 139.5],
        [114.5, 32.5],
    ),
    "cannon": ("PylonAIE_v4.SC2Map", 5239440, "Protoss", [72.5, 171.5], [96.0, 172.0]),
}
CASES = ("post", "thin", "late", "static", "open")
SPAWN_TYPES = {
    60: "Pylon",
    62: "Gateway",
    66: "PhotonCannon",
    73: "Zealot",
    74: "Stalker",
    86: "Hatchery",
    98: "SpineCrawler",
    105: "Zergling",
    110: "Roach",
    126: "Queen",
    1910: "ShieldBattery",
}
ARMY = {
    48: "Marine",
    49: "Reaper",
    73: "Zealot",
    74: "Stalker",
    105: "Zergling",
    110: "Roach",
}
ARMY_SOURCE = 2
MOVE = 16
ATTACK = 23
STUDY_STEP = 4
# Use the tactical contact scan distance to bound which orders belong to the front.
LOCAL_RADIUS = 28
BASE_RADIUS = 8


def settings(front):
    arena, seed, race, _, _ = MATCHES[front]
    return {
        "arena": arena,
        "seed": seed,
        "race": race,
        "rush": race == "Protoss",
        "host_wait_for_support": race == "Zerg",
    }


def scenario(case, front):
    home, target = MATCHES[front][3:]
    waves = []

    def add(tick, kind, x, y, count=1):
        waves.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "dx": x - home[0],
                "dy": y - home[1],
                "ally": False,
            }
        )

    if front == "spine":
        add(2784, 105, 42, 43, 8)
        add(3420, 126, 41, 37)
        add(3664, 86, 40.5, 69.5)
        add(4620, 105, 49, 73, 7)
        add(4960, 126, 47, 70)
        add(5268, 126, 40, 66)
        if case != "open":
            add(5480, 98, 45.5, 71.5)
        if case not in ("open", "thin"):
            add(5760, 98, 47.5, 73.5)
        if case != "static":
            for i, tick in enumerate((6132, 6328, 6408, 6472, 6544, 6628, 6700, 6792)):
                add(tick + (400 if case == "late" else 0), 110, 42 + i % 3, 65 - i % 2)
    elif front == "battery":
        add(1920, 60, 116, 30)
        add(2076, 62, 114.5, 32.5)
        add(3064, 62, 118.5, 32.5)
        for tick, x, y in ((3316, 114, 30), (3472, 118, 26), (3676, 118, 30)):
            add(tick, 73, x, y)
        if case != "open":
            add(4092, 1910, 116, 34)
        if case not in ("open", "thin"):
            add(4296, 1910, 116, 32)
        for i, tick in enumerate((4372, 4544, 4796, 5188, 5368, 5520, 5660, 5800)):
            if case != "static" or i == 0:
                add(tick + (400 if case == "late" else 0), 74, 114 + i % 2, 34 + i % 4)
    else:
        add(1188, 60, 98, 173)
        add(1204, 60, 98, 171)
        add(2292, 62, 103.5, 172.5)
        if case != "open":
            add(2628, 66, 96, 172)
        if case not in ("open", "thin"):
            add(2644, 66, 95, 174)
            add(3484, 66, 94, 170)
            if case != "static":
                add(3892 + (400 if case == "late" else 0), 66, 94, 172)
                add(4300, 66, 99, 169)
                add(4576, 66, 95, 170)
    return {
        "home": home,
        "natural": target,
        "focus": False,
        "waves": [],
        "front": sorted(waves, key=lambda wave: wave["tick"]),
    }


def check_spawns(spec, game, side, evidence):
    expected = Counter()
    for wave in spec["front"]:
        expected[wave["tick"], SPAWN_TYPES[wave["kind"]]] += wave["count"]
    # Debug spawns appear by the next observation. Town halls have their
    # own replay stream. SC2 can relocate units to clear occupied cells.
    placements = sorted(
        (tick, kind, x, y)
        for stream in ("born", "buildings")
        for tick, owner, kind, x, y, *_ in game[stream]
        if owner == 3 - side and tick > 0
        if (kind == "Hatchery") == (stream == "buildings")
    )
    seen = Counter(
        ((tick - 1) // STUDY_STEP * STUDY_STEP, kind) for tick, kind, _, _ in placements
    )
    if seen != expected:
        raise ValueError(
            f"front spawns differ: missing {expected - seen}, extra {seen - expected}"
        )
    batteries = evidence.get("batteries", {})
    expected_batteries = sum(
        count for (_, kind), count in expected.items() if kind == "ShieldBattery"
    )
    if len(batteries) != expected_batteries or any(
        battery["powered_frames"] <= 0 for battery in batteries.values()
    ):
        raise ValueError("expected powered batteries")
    return placements, sum(battery["energy_spent"] for battery in batteries.values())


@dataclass
class Withdrawal:
    tick: int
    distance: float
    returned: int | None = None


def unfired_returns(frames, front):
    """Count accepted Move/Attack/Move sequences independently for each tag."""
    withdrawals = {}
    previous = {}
    previous_tick = None
    for frame in frames:
        tick = frame["tick"]
        units = {
            unit[0]: unit
            for unit in (frame.get("units") or ())
            if not unit[1] and unit[2] in ARMY and unit[5] > 0
        }
        if previous_tick is None or tick != previous_tick + STUDY_STEP:
            previous = {}
        # Only continuous observations can exclude an intervening shot.
        withdrawals = {
            tag: state
            for tag, state in withdrawals.items()
            if tag in units and tag in previous and units[tag][6] <= previous[tag][6]
        }
        previous = units
        previous_tick = tick
        for order in frame["commands"]:
            if order["code"] != 1:
                continue
            point = order.get("point")
            for tag in order["tags"]:
                if tag not in units:
                    continue
                unit = units[tag]
                x, y = unit[3:5]
                distance = dist((x, y), front)
                if (
                    order["source"] != ARMY_SOURCE
                    or order["queue"]
                    or point is None
                    or distance > LOCAL_RADIUS
                ):
                    withdrawals.pop(tag, None)
                    continue
                heading = (point[0] - x) * (front[0] - x) + (point[1] - y) * (
                    front[1] - y
                )
                state = withdrawals.get(tag)
                if (
                    order["ability"] == MOVE
                    and heading <= 0
                    and dist(point, front) > distance
                ):
                    if state and state.returned is not None and state.returned < tick:
                        yield {
                            "tag": tag,
                            "kind": ARMY[unit[2]],
                            "withdraw": state.tick,
                            "attack": state.returned,
                            "withdraw_again": tick,
                        }
                    if state is None or state.returned is not None:
                        withdrawals[tag] = Withdrawal(tick, distance)
                elif (
                    order["ability"] == ATTACK
                    and order["target"] is None
                    and heading > 0
                ):
                    if (
                        state
                        and state.returned is None
                        and state.tick < tick
                        and distance > state.distance
                    ):
                        state.returned = tick
                else:
                    # A direct attack, including a shot that never fired,
                    # interrupts the sequence. So does a different order.
                    withdrawals.pop(tag, None)


def bases(game, side, target):
    # The fixture's tactical goal can be a position with no town hall.
    halls = {
        "Hatchery",
        "Lair",
        "Hive",
        "Nexus",
        "CommandCenter",
        "OrbitalCommand",
        "PlanetaryFortress",
    }
    return [
        {
            "side": "own" if owner == side else "enemy",
            "kind": kind,
            "point": [x, y],
            "at_front": owner != side and dist((x, y), target) <= BASE_RADIUS,
            "started": tick,
            "completed": done,
            "lost": died,
        }
        for tick, owner, kind, x, y, done, died, *_ in game["buildings"]
        if kind in halls
    ]


def review(path, limit, hashes, *, front):
    spec = scenario(path.stem, front)
    host, game, frames, evidence = checked_front(
        path, limit, hashes, spec, allow_terminal=True, **settings(front)
    )
    side = host["player_id"]
    point = spec["natural"]
    placements, energy = check_spawns(spec, game, side, evidence)
    restarts = list(unfired_returns(frames, point))
    return {
        "front": front,
        "case": path.stem,
        "target": point,
        "end": host["end_tick"],
        "result": host["result"],
        "first_change": host.get("shadow", {}).get("first_difference"),
        "launch": (host.get("rush") or {}).get("exit"),
        "losses": losses(game["kills"], side),
        "bases": bases(game, side, point),
        "spawns": placements,
        "battery_energy_spent": energy,
        "unfired_returns_by_tag": dict(Counter(row["tag"] for row in restarts)),
        "unfired_returns": restarts,
        "actions": action_rates(host),
        "charged_events": host["stats"]["charged_events"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--front", choices=MATCHES, required=True)
    args, remaining = parser.parse_known_args()
    run_cases(
        __doc__ + " Choose --front spine, battery or cannon.",
        partial(scenario, front=args.front),
        partial(review, front=args.front),
        cases=CASES,
        limits=(8064, 9856, 10080),
        argv=remaining,
        **settings(args.front),
    )
