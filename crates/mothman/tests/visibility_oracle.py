"""Decode SC2 visibility bytes and self-unit locations from saved captures."""

import json
import sys
from pathlib import Path

from s2clientprotocol import raw_pb2 as raw
from s2clientprotocol import sc2api_pb2 as sc2

samples = []
for game in json.loads(Path(sys.argv[1]).read_text())["games"]:
    for tick in sorted({game["ticks"][0], game["start"], game["ticks"][-1]}):
        path = Path(game["path"]) / f"{tick}.pb"
        obs = sc2.Response.FromString(path.read_bytes()).observation.observation
        grid = obs.raw_data.map_state.visibility
        assert grid.bits_per_pixel == 8
        width, height = grid.size.x, grid.size.y
        # At the starting observation every owned unit is at its base with
        # ordinary ground vision. These positions pin the image orientation.
        anchors = [
            (u.pos.x, u.pos.y)
            for u in obs.raw_data.units
            if (
                tick == game["ticks"][0]
                and u.display_type == raw.Visible
                and u.alliance == raw.Self
                and u.HasField("pos")
            )
        ]
        samples.append(
            {
                "path": str(path),
                "width": width,
                "height": height,
                "cells": "".join(map(str, grid.data)),
                "anchors": anchors,
            }
        )
print(json.dumps(samples))
