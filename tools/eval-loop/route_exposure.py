"""Inspect player-observed static defenses before accepted ground-route commands."""

import argparse
import json
import sys
from collections import defaultdict
from itertools import pairwise
from math import dist
from pathlib import Path

from drill_orders import observation
from guard_focus import load_capture

STATIC = {"Bunker", "PhotonCannon", "SpineCrawler", "PlanetaryFortress", "AutoTurret"}
POINT_ABILITIES = {16: "move", 23: "attack", 3674: "attack"}


def xy(point):
    return point.x, point.y


def clearance(origin, destination, obstacle):
    dx, dy = destination[0] - origin[0], destination[1] - origin[1]
    squared_length = dx * dx + dy * dy
    if squared_length == 0:
        return dist(origin, obstacle)
    projection = (obstacle[0] - origin[0]) * dx + (obstacle[1] - origin[1]) * dy
    fraction = min(1, max(0, projection / squared_length))
    return dist((origin[0] + dx * fraction, origin[1] + dy * fraction), obstacle)


def tile_visibility(grid, position):
    x, y = map(int, position)
    width, height = grid.size.x, grid.size.y
    if grid.bits_per_pixel != 8 or len(grid.data) != width * height:
        return None
    if 0 <= x < width and 0 <= y < height:
        return grid.data[y * width + x] == 2
    return None


def update_memory(memory, raw, names, tick):
    grid = raw.map_state.visibility
    visible = {
        unit.tag: unit
        for unit in raw.units
        if unit.alliance == 4
        and unit.display_type == 1
        and tile_visibility(grid, xy(unit.pos)) is not False
    }
    for tag, defense in list(memory.items()):
        if tag in raw.event.dead_units or (
            tag not in visible and tile_visibility(grid, defense["position"]) is True
        ):
            del memory[tag]
    for tag, unit in visible.items():
        name = names.get(unit.unit_type)
        if name in STATIC and unit.build_progress >= 1:
            memory[tag] = {
                "tag": tag,
                "type": name,
                "position": xy(unit.pos),
                "last_seen_loop": tick,
                "garrison": "unknown" if name == "Bunker" else None,
            }
        else:
            memory.pop(tag, None)


def acquired(frames, actor, tick, boundary, known, destination):
    """Check a new active target before another accepted command can explain it."""
    before = frames.get(tick, {}).get(actor)
    initial_target = (
        before.orders[0].target_unit_tag if before and before.orders else None
    )
    previous_target = initial_target
    sampled = 0
    for at, frame in frames.items():
        # The observation at the next command loop precedes that command.
        if not tick < at <= boundary or actor not in frame:
            continue
        sampled += 1
        orders = frame[actor].orders
        active = orders[0] if orders else None
        target = (
            active.target_unit_tag
            if active and active.ability_id in (23, 3674)
            else None
        )
        if target in known and target != previous_target:
            retained = any(
                order.ability_id in (23, 3674)
                and order.HasField("target_world_space_pos")
                and xy(order.target_world_space_pos) == destination
                for order in orders[1:]
            )
            return {
                "status": "acquired",
                "defense_tag": target,
                "loop": at,
                "point_attack_retained": retained,
                "observations": sampled,
            }
        previous_target = target
    return {
        "status": "not_observed" if sampled and known else "unknown",
        "observations": sampled,
        "initial_defense_target": (initial_target if initial_target in known else None),
    }


def evidence(path, step):
    from s2clientprotocol import sc2api_pb2 as sc

    (run,) = json.loads(path.read_bytes())["scenarios"]
    wire, samples, _ = load_capture(path, step)
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    names = {unit.unit_id: unit.name for unit in catalog.units}
    commands = defaultdict(list)
    for tick, ability, code, tags, target, queued, *_ in run["p1_command_log"]:
        if code == 1:
            for tag in tags:
                commands[tag].append((tick, ability, target, queued))
    pending = defaultdict(list)
    for tag, orders in commands.items():
        end = (run["end_loop"], None, None, None)
        for (tick, ability, target, queued), (next_tick, *_) in pairwise(
            [*orders, end]
        ):
            if (
                ability in POINT_ABILITIES
                and isinstance(target, list)
                and len(target) == 2
            ):
                pending[tick].append((tag, ability, tuple(target), queued, next_tick))

    memory = {}
    frames = {}
    rows = []
    for tick in sorted(samples):
        raw = observation({"path": wire, "side": 1}, tick).observation.raw_data
        update_memory(memory, raw, names, tick)
        frames[tick] = {
            unit.tag: unit
            for unit in raw.units
            if unit.alliance == 1 and unit.tag in commands
        }
        for tag, ability, destination, queued, next_tick in pending.pop(tick, ()):
            actor = frames[tick].get(tag)
            origin = xy(actor.pos) if actor is not None else None
            defenses = [
                dict(
                    defense,
                    age_loops=tick - defense["last_seen_loop"],
                    chord_clearance=clearance(origin, destination, defense["position"])
                    if origin
                    else None,
                    endpoint_gap=dist(destination, defense["position"]),
                )
                for defense in sorted(memory.values(), key=lambda d: d["tag"])
            ]
            rows.append(
                {
                    "replay": wire.name.removesuffix("-1"),
                    "arena": str(path),
                    "tag": tag,
                    "loop": tick,
                    "command": POINT_ABILITIES[ability],
                    "queued": queued,
                    "destination": destination,
                    "origin": origin,
                    "observed_defenses": defenses,
                    "observation": "available"
                    if actor is not None
                    else "actor_missing",
                    "outcome_through_loop": next_tick,
                }
            )
    for tick, entries in pending.items():
        for tag, ability, destination, queued, next_tick in entries:
            rows.append(
                {
                    "replay": wire.name.removesuffix("-1"),
                    "arena": str(path),
                    "tag": tag,
                    "loop": tick,
                    "command": POINT_ABILITIES[ability],
                    "queued": queued,
                    "destination": destination,
                    "origin": None,
                    "observed_defenses": [],
                    "observation": "missing",
                    "outcome_through_loop": next_tick,
                }
            )
    for row in sorted(rows, key=lambda row: (row["loop"], row["tag"])):
        known = {defense["tag"] for defense in row["observed_defenses"]}
        boundary = row.pop("outcome_through_loop")
        row["later_outcome"] = dict(
            acquired(
                frames, row["tag"], row["loop"], boundary, known, row["destination"]
            ),
            through_loop=boundary,
        )
        yield row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path, nargs="+")
    parser.add_argument(
        "--step", type=int, default=4, help="capture step in game loops"
    )
    args = parser.parse_args()
    if args.step <= 0:
        parser.error("--step must be positive")
    try:
        for path in args.arena:
            for row in evidence(path, args.step):
                print(json.dumps(row, separators=(",", ":")))
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
