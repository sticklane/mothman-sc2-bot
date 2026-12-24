"""Estimate overlapping weapon contacts from player-visible SC2 frames."""

import argparse
import json
import math
from collections import defaultdict
from pathlib import Path


def ready_in(actor, target, kind):
    """Earliest game loop offset if the target holds still and the path is clear."""
    domain = 2 if target.is_flying else 1
    reach = max(
        (weapon.range for weapon in kind.weapons if weapon.type in (domain, 3)),
        default=None,
    )
    if reach is None:
        return math.inf
    gap = math.hypot(actor.pos.x - target.pos.x, actor.pos.y - target.pos.y)
    walk = max(0, gap - actor.radius - target.radius - reach)
    if walk and kind.movement_speed <= 0:
        return math.inf
    # SC2 movement speed is per 16 simulation loops. Reload overlaps travel.
    travel = 16 * walk / kind.movement_speed if walk else 0
    return math.ceil(max(travel, actor.weapon_cooldown))


def groups(units, kinds, horizon):
    if horizon < 0:
        raise ValueError("negative lookahead")
    sides = {1: [], 4: []}
    for u in units:
        if (
            u.alliance in sides
            and u.display_type == 1
            and u.health > 0
            and u.build_progress >= 1
            and not u.is_hallucination
            and u.unit_type in kinds
            and kinds[u.unit_type].weapons
            and u.unit_type not in (45, 84, 104)
        ):
            sides[u.alliance].append(u)
    links = defaultdict(set)
    ready = set()
    for ours in sides[1]:
        for theirs in sides[4]:
            a = ready_in(ours, theirs, kinds[ours.unit_type])
            b = ready_in(theirs, ours, kinds[theirs.unit_type])
            if min(a, b) > horizon:
                continue
            links[ours.tag].add(theirs.tag)
            links[theirs.tag].add(ours.tag)
            if a == 0:
                ready.add(ours.tag)
            if b == 0:
                ready.add(theirs.tag)
    result = []
    while links:
        todo = [min(links)]
        tags = set()
        while todo:
            tag = todo.pop()
            if tag in tags:
                continue
            tags.add(tag)
            todo.extend(links.pop(tag))
        result.append(
            {
                "ours": sorted(u.tag for u in sides[1] if u.tag in tags),
                "theirs": sorted(u.tag for u in sides[4] if u.tag in tags),
                "ready": sorted(tags & ready),
            }
        )
    return result


def inspect(directory, ticks, horizon):
    from s2clientprotocol import sc2api_pb2 as sc

    def response(name):
        return sc.Response.FromString((directory / f"{name}.pb").read_bytes())

    kinds = {u.unit_id: u for u in response("data").data.units}
    for tick in ticks:
        frame = response(tick).observation.observation
        if frame.game_loop != tick:
            raise ValueError(f"wrong observation at {tick}")
        yield {"tick": tick, "groups": groups(frame.raw_data.units, kinds, horizon)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wire", type=Path)
    parser.add_argument("ticks", type=int, nargs="+")
    parser.add_argument("--loops", type=int, required=True)
    args = parser.parse_args()
    for row in inspect(args.wire, args.ticks, args.loops):
        print(json.dumps(row))
