"""Decode capture fixtures independently with the installed SC2 API descriptors."""

import json
import sys
from pathlib import Path

from s2clientprotocol import data_pb2 as data
from s2clientprotocol import raw_pb2 as raw
from s2clientprotocol import sc2api_pb2 as sc2


def response(path):
    return sc2.Response.FromString(path.read_bytes())


def xy(point):
    return [point.x, point.y]


def unit(u):
    orders = [
        [order.ability_id, order.target_unit_tag,
         xy(order.target_world_space_pos) if order.HasField("target_world_space_pos") else None]
        for order in u.orders
    ]
    return [
        u.tag, u.unit_type, u.pos.x, u.pos.y, u.radius, u.health, u.health_max, u.shield,
        u.shield_max, u.energy, u.build_progress, u.weapon_cooldown, u.is_powered, u.is_flying,
        u.is_hallucination, u.cloak, list(u.buff_ids), u.mineral_contents, u.vespene_contents, orders,
    ]


def frame(path, owner):
    obs = response(path).observation.observation
    player = obs.player_common
    units = [u for u in obs.raw_data.units if u.HasField("pos")]
    return {
        "tick": obs.game_loop,
        "resources": [player.minerals, player.vespene, player.food_cap, player.food_used],
        "allies": {u.tag: unit(u) for u in units if u.owner == owner},
        "enemies": {
            u.tag: unit(u) for u in units
            if u.alliance == raw.Enemy and u.display_type == raw.Visible and not u.is_blip
        },
        "neutral": {u.tag: unit(u) for u in units if u.alliance == raw.Neutral},
        "effects": [
            [e.effect_id, [xy(p) for p in e.pos], e.owner, e.alliance, e.radius]
            for e in obs.raw_data.effects
        ],
        "dead": list(obs.raw_data.event.dead_units),
    }


def unit_table(path):
    table = {}
    for u in response(path).data.units:
        ground = max((w.range for w in u.weapons if w.type in (w.Ground, w.Any)), default=0.0)
        air = max((w.range for w in u.weapons if w.type in (w.Air, w.Any)), default=0.0)
        table[u.unit_id] = [
            u.mineral_cost, u.vespene_cost, ground, air, u.food_required, u.food_provided,
            u.ability_id, u.movement_speed, data.Structure in u.attributes,
        ]
    return table


def main():
    games = json.loads(Path(sys.argv[1]).read_text())["games"]
    captures = []
    for g in games:
        path = Path(g["path"])
        owner = g["side"]
        # Include the beginning, lead-up, first contact, later combat and last frame.
        start = g["start"]
        ticks = sorted({g["ticks"][0], g["ticks"][-1], *(
            t for t in g["ticks"] if start - 20 <= t < start + 160
        )})
        captures.append({
            "path": str(path), "owner": owner,
            "frames": [frame(path / f"{tick}.pb", owner) for tick in ticks],
        })
    path = Path(games[0]["path"])
    grid = response(path / "info.pb").game_info.start_raw.pathing_grid
    width, height = grid.size.x, grid.size.y
    if grid.bits_per_pixel == 1:
        cells = "".join(f"{byte:08b}" for byte in grid.data)
    else:
        cells = "".join(str(int(byte != 0)) for byte in grid.data)
    print(json.dumps({
        "captures": captures, "units": unit_table(path / "data.pb"), "size": [width, height],
        "pathing": [cells[y * width:(y + 1) * width] for y in range(height)],
    }))


if __name__ == "__main__":
    main()
