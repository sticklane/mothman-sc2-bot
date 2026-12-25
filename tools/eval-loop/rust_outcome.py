"""Score paired studies of two frozen Rust matchplay releases."""

import json
from pathlib import Path

from clips import _streams
from opening_resilience import MINUTE, common_checkpoint
from play_review import FPS
from route_stalls import compare


def action_rates(game):
    with _streams(Path(game["replay_path"])) as (archive, _, _):
        metadata = archive.read_file("replay.gamemetadata.json")
    replay_apm = next(
        (
            player.get("APM")
            for player in json.loads(metadata or b"{}").get("Players", [])
            if player.get("PlayerID") == game["player_id"]
        ),
        None,
    )
    accepted_orders = sum(
        command.get("source") is not None and command["code"] == 1
        for frame in game["study"]["frames"]
        for command in frame["commands"]
    )
    per_minute = MINUTE / game["end_tick"]
    charged = game["stats"].get("charged_events")
    return {
        "replay_apm": replay_apm,
        "accepted_unit_orders_per_minute": round(accepted_orders * per_minute, 2),
        "charged_events_per_minute": None
        if charged is None
        else round(charged * per_minute, 2),
    }


def compare_pair(before: Path, after: Path) -> dict:
    games = [json.loads(path.read_bytes()) for path in (before, after)]
    for key in ("loop_limit", "map"):
        if games[0][key] != games[1][key]:
            raise ValueError(f"different {key}")
    checkpoint = common_checkpoint(games)
    result = compare(
        before, after, until=checkpoint["comparison_tick"], release_pair=True
    )
    result["prefix_check"] = (
        "units, bank and starting bases"
        if games[0]["binary_sha256"] != games[1]["binary_sha256"]
        else "units and observation digest"
    )
    for arm, game in zip(("before", "after"), games, strict=True):
        first_army = game["stats"].get("first_army")
        result[arm].update(
            first_army_tick=first_army,
            first_army_seconds=None
            if first_army is None
            else round(first_army / FPS, 2),
            rush_exit=(game.get("rush") or {}).get("exit"),
            apm=action_rates(game),
        )
    return {
        **result,
        **checkpoint,
        **{key: games[0][key] for key in ("race", "map_sha256", "caps")},
    }
