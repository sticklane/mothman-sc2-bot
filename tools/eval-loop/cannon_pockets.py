"""Search offline for three-Pylon worker pockets using SC2 wire map captures."""

import argparse
import json
import math
from collections import deque
from itertools import permutations
from pathlib import Path
from xml.etree import ElementTree

SCALE = 2
PROBE_RADIUS = 0.375
BUILD_REACH = 1.75
ATTACK_REACH = 0.5
POWER_RADIUS = 6.5


def neighbors(point):
    x, y = point
    return ((x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1))


def xy(cell):
    return tuple((coordinate + 0.5) / SCALE for coordinate in cell)


def grid_reader(image, flip, little):
    width, height = image.size.x, image.size.y
    data = image.data

    def read(x, y):
        if not (0 <= x < width and 0 <= y < height):
            return False
        index = (height - 1 - y if flip else y) * width + x
        if image.bits_per_pixel == 8:
            return data[index] != 0
        return bool(data[index // 8] & (1 << (index % 8 if little else 7 - index % 8)))

    return read


def calibrated(start_raw, anchors):
    def score(orientation):
        read = grid_reader(start_raw.placement_grid, *orientation)
        return sum(
            read(int(x) + dx, int(y) + dy)
            for x, y in anchors
            for dx in range(-2, 3)
            for dy in range(-2, 3)
        )

    orientation = max(
        ((flip, little) for flip in (False, True) for little in (False, True)),
        key=score,
    )
    return (
        grid_reader(start_raw.pathing_grid, *orientation),
        grid_reader(start_raw.placement_grid, *orientation),
        orientation,
    )


def distance_to_box(point, center, half_x, half_y):
    return math.hypot(
        max(0, abs(point[0] - center[0]) - half_x),
        max(0, abs(point[1] - center[1]) - half_y),
    )


def footprint(center, half_x=1, half_y=1, inflate=PROBE_RADIUS):
    cx, cy = center
    return frozenset(
        (x, y)
        for x in range(
            math.floor((cx - half_x - inflate) * SCALE),
            math.ceil((cx + half_x + inflate) * SCALE),
        )
        for y in range(
            math.floor((cy - half_y - inflate) * SCALE),
            math.ceil((cy + half_y + inflate) * SCALE),
        )
        if distance_to_box(xy((x, y)), center, half_x, half_y) < inflate + 1e-9
    )


def flood(seeds, allowed, stop=frozenset()):
    """Return a parent map and the first reachable destination if requested."""
    parent = {seed: None for seed in sorted(seeds & allowed)}
    queue = deque(parent)
    while queue:
        point = queue.popleft()
        if point in stop:
            return parent, point
        for nxt in neighbors(point):
            if nxt in allowed and nxt not in parent:
                parent[nxt] = point
                queue.append(nxt)
    return parent, None


def route(parent, point):
    path = []
    while point is not None:
        path.append(xy(point))
        point = parent[point]
    return path[::-1]


def disjoint(a, b):
    return abs(a[0] - b[0]) >= 2 or abs(a[1] - b[1]) >= 2


def stand_cells(available, center, reach):
    candidates = footprint(center, inflate=reach) - footprint(center)
    return candidates & available


def powers(pylon, cannon):
    return all(
        math.dist(pylon, (cannon[0] + dx, cannon[1] + dy)) <= POWER_RADIUS
        for dx in (-1, 1)
        for dy in (-1, 1)
    )


def build_order(ground, outside, cannon, cannon_mask, pylons, masks, inside):
    for sequence in permutations(pylons):
        if not any(powers(pylon, cannon) for pylon in sequence[:2]):
            continue
        available = ground
        stands = []
        prior = None
        for index, pylon in enumerate(sequence):
            seeds = outside if prior is None else {prior}
            walk, _ = flood(seeds, available)
            remain = available - masks[pylon]
            options = stand_cells(remain & walk.keys(), pylon, BUILD_REACH)
            if index < 2:
                # Keep the recorded path on the exterior for the next build.
                reachable, _ = flood(outside, remain)
                options &= reachable.keys()
            else:
                options &= inside
            if not options:
                break
            prior = min(options, key=lambda p: (math.dist(xy(p), cannon), p))
            stands.append(
                {"pylon": pylon, "stand": xy(prior), "approach": route(walk, prior)}
            )
            available = remain
        if len(stands) != 3:
            continue
        inside_walk, _ = flood({prior}, available)
        safe_after_cannon = available - cannon_mask
        release = (ground - masks[sequence[0]] - masks[sequence[1]]) - cannon_mask
        for stand in sorted(
            stand_cells(safe_after_cannon & inside_walk.keys(), cannon, BUILD_REACH)
        ):
            exit_walk, exit_cell = flood({stand}, release, outside)
            if exit_cell is not None:
                return {
                    "pylons": stands,
                    "cannon_stand": xy(stand),
                    "cannon_approach": route(inside_walk, stand),
                    "release_after_cancel_last": route(exit_walk, exit_cell),
                }
    return None


def pockets(ground, outside, centers, cannon_centers, limit):
    masks = {center: footprint(center) for center in centers}
    found = []

    def search_cannon(cannon):
        cannon_mask = masks[cannon]
        walkable = ground - cannon_mask
        attack_ring = stand_cells(walkable, cannon, ATTACK_REACH + PROBE_RADIUS)
        if not attack_ring:
            return
        candidates = {
            p
            for p in centers
            if disjoint(p, cannon)
            and math.dist(p, cannon) <= 5.1
            and masks[p] & walkable
        }
        seen = set()

        def search(chosen, available):
            if chosen in seen:
                return
            seen.add(chosen)
            inside, exit_cell = flood(attack_ring, available, outside)
            if exit_cell is None:
                if len(chosen) == 3 and inside:
                    # The recursion only guarantees each prefix leaks. Check
                    # every two-Pylon subset before reporting necessity.
                    necessity = []
                    for removed in sorted(chosen):
                        reopened = available | (masks[removed] & walkable)
                        for remaining in chosen - {removed}:
                            reopened -= masks[remaining]
                        leak_route, leak = flood(attack_ring, reopened, outside)
                        if leak is None:
                            return
                        necessity.append(
                            {
                                "removed_pylon": removed,
                                "leak": route(leak_route, leak)[::-1],
                            }
                        )
                    plan = build_order(
                        ground,
                        outside,
                        cannon,
                        cannon_mask,
                        sorted(chosen),
                        masks,
                        inside.keys(),
                    )
                    if plan:
                        found.append({"cannon": cannon, **plan, "necessity": necessity})
                return
            if len(chosen) == 3:
                return
            leak = {exit_cell}
            while inside[exit_cell] is not None:
                exit_cell = inside[exit_cell]
                leak.add(exit_cell)
            for next_pylon in sorted(candidates - chosen):
                if masks[next_pylon] & leak and all(
                    disjoint(next_pylon, p) for p in chosen
                ):
                    search(chosen | {next_pylon}, available - masks[next_pylon])
                    if len(found) >= limit:
                        return

        search(frozenset(), walkable)

    for cannon in cannon_centers:
        search_cannon(cannon)
        if len(found) >= limit:
            break
    return found


def map_resources(directory, map_name):
    import mpyq

    # GameInfo often drops the filename's version suffix and spaces.
    stem = map_name.replace(" ", "").casefold()
    matches = sorted(
        p
        for p in directory.glob("*.SC2Map")
        if p.stem.casefold().split("_v")[0] == stem
    )
    if len(matches) != 1:
        raise ValueError(f"expected exactly one archive for {map_name}, got {matches}")
    archive = mpyq.MPQArchive(str(matches[0]))
    objects = ElementTree.fromstring(archive.read_file("Objects"))
    resources = {}
    for obj in objects.findall("ObjectUnit"):
        kind = obj.get("UnitType", "")
        if "MineralField" in kind or "Geyser" in kind:
            x, y, *_ = map(float, obj.get("Position").split(","))
            resources[(x, y)] = (1.5, 1.5) if "Geyser" in kind else (1, 0.5)
    return matches[0], resources


def load_capture(directory, radius, map_dir):
    from s2clientprotocol.sc2api_pb2 import Response

    info = Response.FromString((directory / "info.pb").read_bytes()).game_info
    obs = Response.FromString((directory / "0.pb").read_bytes()).observation.observation
    units = obs.raw_data.units
    halls = {18, 59, 86, 100, 101, 130, 132}
    ally_halls = [
        (u.pos.x, u.pos.y) for u in units if u.unit_type in halls and u.alliance == 1
    ]
    starts = [(point.x, point.y) for point in info.start_raw.start_locations]
    enemies = [
        start
        for start in starts
        if all(math.dist(start, hall) > 5 for hall in ally_halls)
    ]
    if len(enemies) != 1:
        raise ValueError(f"expected one enemy start, got {enemies}")
    enemy = enemies[0]
    pathable, buildable, orientation = calibrated(info.start_raw, starts + ally_halls)
    x_lo, y_lo = (math.floor(coordinate) - radius for coordinate in enemy)
    x_hi, y_hi = (math.floor(coordinate) + radius + 1 for coordinate in enemy)
    ground = {
        (x, y)
        for x in range(SCALE * x_lo, SCALE * x_hi)
        for y in range(SCALE * y_lo, SCALE * y_hi)
        if pathable(x // SCALE, y // SCALE)
    }
    blocked = set(footprint(enemy, 2.5, 2.5))
    pad = set(footprint(enemy, 2.5, 2.5, inflate=0))
    map_file, resources = map_resources(map_dir, info.map_name)
    for unit in units:
        if unit.alliance != 3 or not (unit.mineral_contents or unit.vespene_contents):
            continue
        position = (unit.pos.x, unit.pos.y)
        resources[position] = (1.5, 1.5) if unit.vespene_contents else (1, 0.5)
    nearby_resources = {
        p: size for p, size in resources.items() if math.dist(p, enemy) <= radius + 4
    }
    if not nearby_resources:
        raise ValueError(
            f"resource geometry missing near {info.map_name} start {enemy}"
        )
    for position, (half_x, half_y) in nearby_resources.items():
        blocked.update(footprint(position, half_x, half_y))
        pad.update(footprint(position, half_x, half_y, inflate=0))
    ground -= blocked
    outside = {
        (x, y)
        for x, y in ground
        if x in (SCALE * x_lo, SCALE * x_hi - 1)
        or y in (SCALE * y_lo, SCALE * y_hi - 1)
    }
    centers = {
        (x, y)
        for x in range(x_lo + 1, x_hi)
        for y in range(y_lo + 1, y_hi)
        if all(buildable(a, b) for a in (x - 1, x) for b in (y - 1, y))
        and not (footprint((x, y), inflate=0) & pad)
    }
    return (
        info.map_name,
        enemy,
        orientation,
        len(nearby_resources),
        map_file,
        ground,
        outside,
        centers,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("captures", nargs="+", type=Path)
    parser.add_argument("--map-dir", required=True, type=Path)
    parser.add_argument("--radius", type=int, default=15)
    parser.add_argument("--limit", type=int, default=2)
    args = parser.parse_args()
    for capture in args.captures:
        name, enemy, orient, resources, map_file, ground, outside, centers = (
            load_capture(capture, args.radius, args.map_dir)
        )
        cannons = sorted(
            (p for p in centers if math.dist(p, enemy) <= args.radius - 6),
            key=lambda p: (math.dist(p, enemy), p),
        )
        results = pockets(ground, outside, centers, cannons, args.limit)
        print(
            json.dumps(
                {
                    "capture": str(capture),
                    "map": name,
                    "enemy_start": enemy,
                    "orientation_flip_lsb": orient,
                    "resources_loaded": resources,
                    "map_file": str(map_file),
                    "cannon_candidates": len(cannons),
                    "pockets": results,
                }
            ),
            flush=True,
        )


if __name__ == "__main__":
    main()
