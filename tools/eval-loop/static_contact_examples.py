"""Export pre-command local static-contact examples from saved player observations."""

import argparse
import json
from collections import deque
from math import dist
from pathlib import Path

from cannon_pockets import neighbors
from drill_orders import blocked_cell, observation, start_pathing
from guard_focus import load_capture
from map_orders import MOBILE, normalize_unit
from route_exposure import STATIC, tile_visibility, update_memory, xy

RADIUS = 12
ORDER_WINDOW = 90


def cell(unit):
    return int(unit.pos.x), int(unit.pos.y)


def ground_routes(grid, group):
    """Bounded terrain reachability. Dynamic blockers and unit radii are unknown."""
    if grid is None or grid.bits_per_pixel not in (1, 8):
        return None
    if len(grid.data) * 8 < grid.size.x * grid.size.y * grid.bits_per_pixel:
        return None
    steps = {cell(unit): 0 for unit in group.values() if not unit.is_flying}
    if not steps:
        return None
    queue = deque(steps)
    while queue:
        point = queue.popleft()
        if steps[point] == RADIUS:
            continue
        for candidate in neighbors(point):
            if candidate not in steps and blocked_cell(grid, *candidate) is False:
                steps[candidate] = steps[point] + 1
                queue.append(candidate)
    return steps


def health(unit):
    return {
        field: getattr(unit, field) if unit.HasField(field) else None
        for field in ("health", "health_max", "shield", "shield_max")
    }


def prior_input(commands, tag, tick):
    """An acquired attack can hide the last accepted unqueued command."""
    for at, ability, code, tags, target, *rest in reversed(commands):
        if code == 1 and at < tick and tag in tags:
            return {
                "loop": at,
                "ability": ability,
                "target": target,
                "queued": bool(rest[0]) if rest else None,
            }
    return None


def actor(unit, names, commands, tick):
    return {
        "tag": unit.tag,
        "type": names[unit.unit_type],
        "position": xy(unit.pos),
        **health(unit),
        "weapon_cooldown": unit.weapon_cooldown
        if unit.HasField("weapon_cooldown")
        else None,
        "last_accepted": prior_input(commands, unit.tag, tick),
        "orders": [
            {
                "ability": order.ability_id,
                "target_tag": order.target_unit_tag or None,
                "target_point": xy(order.target_world_space_pos)
                if order.HasField("target_world_space_pos")
                else None,
            }
            for order in unit.orders
        ],
    }


def support(raw, names, group, grid):
    steps = ground_routes(grid, group)
    result = []
    for unit in raw.units:
        if (
            unit.tag in group
            or unit.alliance not in (1, 4)
            or names.get(unit.unit_type) not in MOBILE
            or (unit.alliance == 4 and unit.display_type != 1)
        ):
            continue
        nearest = min(dist(xy(unit.pos), xy(ally.pos)) for ally in group.values())
        if nearest <= RADIUS:
            routes = (
                [steps[point] + 1 for point in neighbors(cell(unit)) if point in steps]
                if steps is not None
                else []
            )
            if steps is not None and cell(unit) in steps:
                routes.append(steps[cell(unit)])
            route = min(routes, default=None)
            result.append(
                {
                    "tag": unit.tag,
                    "type": names[unit.unit_type],
                    "alliance": unit.alliance,
                    "position": xy(unit.pos),
                    **health(unit),
                    "distance": nearest,
                    "terrain_steps": route
                    if not unit.is_flying and route is not None and route <= RADIUS
                    else None,
                    "reachability": "air_distance"
                    if unit.is_flying
                    else "unknown"
                    if steps is None
                    else "terrain_reachable"
                    if route is not None and route <= RADIUS
                    else "no_terrain_route_within_budget",
                }
            )
    return result


def future_outcome(frames, accepted, tick, group):
    boundary = tick + ORDER_WINDOW
    sampled_through = max(at for at in frames if at <= boundary)
    return {
        "window_end_exclusive": boundary,
        "sampled_through": sampled_through,
        "complete_window": max(frames) >= boundary,
        "accepted_orders": [
            {
                "loop": at,
                "ability": ability,
                "tags": sorted(set(tags) & group),
                "target": target,
                "queued": bool(rest and rest[0]),
            }
            for at, ability, code, tags, target, *rest in accepted
            if code == 1 and tick <= at < boundary and group.intersection(tags)
        ],
        "remaining_tags": sorted(group & frames[sampled_through].keys()),
        "remaining_vitals": {
            tag: health(unit)
            for tag, unit in frames[sampled_through].items()
            if tag in group
        },
    }


def examples(path, step):
    from s2clientprotocol import sc2api_pb2 as sc

    (run,) = json.loads(path.read_bytes())["scenarios"]
    wire, frames, _ = load_capture(path, step)
    game = {"path": wire, "side": 1}
    grid = start_pathing(game)
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    names = {unit.unit_id: unit.name for unit in catalog.units}
    mobile = {kind: normalize_unit(name) for kind, name in names.items()}
    memory = {}
    prior_groups = {}
    observed = set()
    for tick, attackers in sorted(frames.items()):
        raw = observation(game, tick).observation.raw_data
        update_memory(memory, raw, names, tick)
        defenses = {
            u.tag: u
            for u in raw.units
            if u.alliance == 4
            and u.display_type == 1
            and names.get(u.unit_type) in STATIC
        }
        anchors = {tag: row["position"] for tag, row in memory.items()}
        anchors.update({tag: xy(unit.pos) for tag, unit in defenses.items()})
        # Keep one mobile-only baseline group, even if a static anchor appears later.
        enemy_mobile = [
            u
            for u in raw.units
            if u.alliance == 4
            and u.display_type == 1
            and mobile.get(u.unit_type) in MOBILE
        ]
        groups = {
            tag: {
                k: u for k, u in attackers.items() if dist(xy(u.pos), point) <= RADIUS
            }
            for tag, point in anchors.items()
        }
        groups[None] = (
            {
                k: u
                for k, u in attackers.items()
                if any(
                    dist(xy(u.pos), xy(enemy.pos)) <= RADIUS for enemy in enemy_mobile
                )
            }
            if not anchors
            else {}
        )
        for tag, group in groups.items():
            defense = defenses.get(tag)
            position = anchors.get(tag)
            tile = tile_visibility(raw.map_state.visibility, position) if tag else None
            local_losses = prior_groups.get(tag, set()) - attackers.keys()
            prior_groups[tag] = set(group)
            if not group and not local_losses:
                continue
            markers = ["mobile_only"] if tag is None else []
            if defense is not None:
                markers.append("raw_visible")
                if tile is True:
                    markers.append("tile_confirmed")
            reasons = []
            for marker in markers:
                if group and (tag, marker) not in observed:
                    reasons.append(marker)
                    observed.add((tag, marker))
            if local_losses:
                reasons.append("local_casualty")
            if not reasons:
                continue
            yield {
                "replay": wire.name.removesuffix("-1"),
                "scenario": run["id"],
                "loop": tick,
                "reasons": reasons,
                "inputs": {
                    "defense": None
                    if tag is None
                    else {
                        "tag": tag,
                        "position": position,
                        "type": names[defense.unit_type]
                        if defense is not None
                        else memory[tag]["type"],
                        "raw_visible": defense is not None,
                        "tile_visible": tile,
                        "last_known_loop": memory.get(tag, {}).get("last_seen_loop"),
                        "build_progress": defense.build_progress
                        if defense is not None
                        else None,
                        **(health(defense) if defense is not None else {}),
                    },
                    "remaining_attackers": [
                        actor(unit, names, run["p1_command_log"], tick)
                        for unit in group.values()
                    ],
                    "local_casualty_tags": sorted(local_losses),
                    "mobile_support": support(raw, mobile, group, grid)
                    if group
                    else [],
                },
                "outcome": future_outcome(
                    frames, run["p1_command_log"], tick, set(group)
                ),
            }
        prior_groups = {
            tag: tags for tag, tags in prior_groups.items() if tag in groups
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path, nargs="+")
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    for path in args.arena:
        for row in examples(path, args.step):
            print(json.dumps(row, sort_keys=True))


if __name__ == "__main__":
    main()
