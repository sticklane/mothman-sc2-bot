"""Trace accepted point moves during cooldown and the next visible combat contact."""

import argparse
import json
import math
import re
from pathlib import Path

from pull_review import orders, trace

MOVE, ATTACK = 16, {23, 3674}
POINT = re.compile(r"Point \{ x: ([^,]+), y: ([^ }]+)")


def appended(command):
    # Older captures store queue state inside the Rust action description.
    return command.get("queue", "queue: true" in command.get("action", ""))


def lookup(frames):
    return [
        (frame, {unit[0]: unit for unit in frame.get("units", ())}) for frame in frames
    ]


def contact(tick, unit, units, radius):
    def distance(other):
        return math.dist(unit[3:5], other[3:5])

    target = units.get(unit[7])
    support = [
        other
        for other in units.values()
        if not other[1]
        and unit[0] != other[0]
        and other[2] == unit[2]
        and distance(other) <= radius
    ]
    threats = [
        {"tag": other[0], "kind": other[2], "distance": round(distance(other), 3)}
        for other in units.values()
        if other[1] and distance(other) <= radius
    ]
    return {
        "tick": tick,
        "position": unit[3:5],
        "health_plus_shields": unit[5],
        "cooldown": unit[6],
        "unit_target": unit[7],
        "visible_target_kind": target[2] if target and target[1] else None,
        "visible_target_distance": round(distance(target), 3)
        if target and target[1]
        else None,
        "nearby_same_kind_allies": len(support),
        "nearest_same_kind_ally": round(min(map(distance, support)), 3)
        if support
        else None,
        "visible_enemies": sorted(threats, key=lambda other: other["distance"]),
    }


def follow(frames, index, tag, *, horizon, radius, endpoint=None):
    initial, initial_units = frames[index]
    start = initial["tick"]
    result = {"start": contact(start, initial_units[tag], initial_units, radius)}
    nearest = None
    previous = initial_units[tag][6]
    attacks = {}
    for frame, units in frames[index + 1 : index + 1 + horizon // 4]:
        tick = frame["tick"]
        if tick > start + horizon or "units" not in frame:
            break
        unit = units.get(tag)
        if unit is None:
            result["first_missing_tick"] = tick
            break
        row = contact(tick, unit, units, radius)
        if endpoint is not None:
            distance = round(math.dist(endpoint, unit[3:5]), 3)
            if nearest is None or distance < nearest["distance"]:
                nearest = {"tick": tick, "distance": distance}
                result["closest_endpoint_before_next_command"] = nearest
        if unit[7] is not None and row["visible_target_kind"] is not None:
            result.setdefault(
                "first_observed_enemy_target",
                {
                    **row,
                    "earlier_accepted_attack_loop": attacks.get(unit[7]),
                    "matches_initial_target": unit[7] == initial_units[tag][7],
                },
            )
        if unit[6] > max(previous, 0) + 0.05:
            result.setdefault("first_observed_cooldown_reset", row)
        previous = unit[6]
        accepted = [
            command
            for command in orders(frame)
            if tag in command["tags"] and command["code"] == 1 and not appended(command)
        ]
        for command in accepted:
            if endpoint is not None and "next_accepted_command" not in result:
                result["next_accepted_command"] = {
                    "tick": tick,
                    "command": command,
                    "distance_to_endpoint": distance,
                    "endpoint_seen_within_tolerance": nearest["distance"] <= 0.15,
                }
                endpoint = None
            if command["ability"] in ATTACK:
                attacks[command["target"]] = tick
                result.setdefault(
                    "first_accepted_attack", {"tick": tick, "command": command}
                )
            if command["ability"] == MOVE:
                result["next_move_tick"] = tick
                return result
    return result


def analyze(control, candidate, *, start=0, end=None, kind=105, horizon=80, radius=4):
    if horizon < 4 or not math.isfinite(radius) or radius <= 0:
        raise ValueError(
            "horizon must be at least four loops and radius must be positive"
        )
    before, after = (lookup(trace(match)) for match in (control, candidate))
    end = candidate["end_tick"] if end is None else end
    moves = []
    for index, (frame, units) in enumerate(after):
        tick = frame["tick"]
        if not start <= tick <= end:
            continue
        for cmd in frame["commands"]:
            if (
                cmd["ability"] != MOVE
                or cmd["code"] != 1
                or cmd.get("source") != 2
                or appended(cmd)
            ):
                continue
            endpoint = cmd.get("point")
            if endpoint is None:
                point = POINT.search(cmd.get("action", ""))
                if point is None:
                    continue
                endpoint = list(map(float, point.groups()))
            for tag in cmd["tags"]:
                unit = units.get(tag)
                if unit is None or unit[1] or unit[2] != kind or unit[6] <= 0:
                    continue
                baseline = None
                if index < len(before) and tag in before[index][1]:
                    baseline = follow(
                        before, index, tag, horizon=horizon, radius=radius
                    )
                moves.append(
                    {
                        "tag": tag,
                        "tick": tick,
                        "endpoint": endpoint,
                        "control": baseline,
                        "candidate": follow(
                            after,
                            index,
                            tag,
                            horizon=horizon,
                            radius=radius,
                            endpoint=endpoint,
                        ),
                    }
                )
    return {
        "moves": moves,
        "totals": {
            "accepted_moves_during_cooldown": len(moves),
            "next_command_before_endpoint": sum(
                row["candidate"]
                .get("next_accepted_command", {})
                .get("endpoint_seen_within_tolerance")
                is False
                for row in moves
            ),
            "observed_cooldown_resets": sum(
                "first_observed_cooldown_reset" in row["candidate"] for row in moves
            ),
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--from-tick", type=int, default=0)
    parser.add_argument("--through-tick", type=int)
    parser.add_argument("--kind", type=int, default=105)
    parser.add_argument("--horizon", type=int, default=80)
    parser.add_argument("--radius", type=float, default=4)
    parser.add_argument("--details", action="store_true")
    args = parser.parse_args()
    try:
        result = analyze(
            json.loads(args.control.read_text()),
            json.loads(args.candidate.read_text()),
            start=args.from_tick,
            end=args.through_tick,
            kind=args.kind,
            horizon=args.horizon,
            radius=args.radius,
        )
        print(json.dumps(result if args.details else result["totals"], indent=2))
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
