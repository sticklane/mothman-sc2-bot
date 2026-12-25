"""Read per-player score counters through the official Python SC2 descriptors."""

import json
import sys
from pathlib import Path

from s2clientprotocol import sc2api_pb2 as sc2


def field(message, name):
    return getattr(message, name) if message.HasField(name) else None


def breakdown(message, name):
    group = field(message, name)
    if group is None:
        return None
    return {f.name: field(group, f.name) for f in group.DESCRIPTOR.fields}


def score(obs):
    msg = field(obs, "score")
    if msg is None:
        return None
    details = msg.score_details
    return {
        "player_id": obs.player_common.player_id or None,
        "score_type": field(msg, "score_type"),
        "total": field(msg, "score"),
        **{name: field(details, name) for name in ("killed_value_units", "killed_value_structures", "collected_minerals", "collected_vespene")},
        **{
            name: breakdown(details, name)
            for name in (
                "killed_minerals", "killed_vespene", "lost_minerals", "lost_vespene",
                "friendly_fire_minerals", "friendly_fire_vespene",
                "total_damage_dealt", "total_damage_taken", "total_healed",
            )
        },
    }


records = []
for game in json.loads(Path(sys.argv[1]).read_text())["games"]:
    ticks = game["ticks"]
    for tick in sorted({ticks[0], game["start"], ticks[-1], *ticks[::20]}):
        path = Path(game["path"]) / f"{tick}.pb"
        obs = sc2.Response.FromString(path.read_bytes()).observation.observation
        records.append({"path": str(path), "score": score(obs)})
print(json.dumps(records))
