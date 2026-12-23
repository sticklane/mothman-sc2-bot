"""Check both native participants against one replay before comparing games."""

import argparse
import json
from pathlib import Path

from assault_study import replay, score
from clips import _streams
from native_match_review import review as completed_review


def lobby_seed(path):
    with _streams(Path(path)) as (archive, _, protocol):
        data = protocol.decode_replay_initdata(archive.read_file("replay.initData"))
        return data["m_syncLobbyState"]["m_lobbyState"]["m_randomSeed"]


def review(duel):
    host, guest = duel["host"], duel["guest"]
    if (
        host["mode"] != "host"
        or guest["mode"] != "join"
        or {host["player_id"], guest["player_id"]} != {1, 2}
        or host["end_tick"] != guest["end_tick"]
        or host["binary_sha256"] != duel["binary_sha256"]
        or any(
            host[k] != guest[k] or host[k] != duel[k]
            for k in ("replay_sha256", "replay_path", "seed", "map_sha256")
        )
    ):
        raise ValueError("inconsistent duel metadata")
    if host["result"] == guest["result"] == "Limit":
        if any(a["end_tick"] != a["loop_limit"] for a in (host, guest)):
            raise ValueError("partial duel before limit")
    else:
        completed_review(host)
        completed_review(guest)
    game = replay(host)
    result = {
        "requested_seed": duel["seed"],
        "lobby_seed": lobby_seed(duel["replay_path"]),
        "patch": game["patch"],
        "through": game["end"],
        "replay_sha256": duel["replay_sha256"],
    }
    for name, actor, other in (("host", host, guest), ("guest", guest, host)):
        if (
            actor["opponent"] != other["race"]
            or actor["opponent_binary_sha256"] != other["binary_sha256"]
        ):
            raise ValueError("duel participant mismatch")
        stats = actor["stats"]
        side = actor["player_id"]
        result[name] = {
            "race": actor["race"],
            "start": game["bases"][str(side)],
            "result": actor["result"],
            "first_contact": stats["first_contact"],
            "army_orders": stats["army_orders"],
            "charged_events": stats["charged_events"],
            "rejected": stats["rejected"],
            "delayed_errors": stats["delayed_errors"],
            "cohesion": actor["cohesion"],
            "losses": score(game["kills"], side),
        }
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    try:
        print(
            json.dumps(
                [
                    review(json.loads(p.read_text()))
                    for p in parser.parse_args().reports
                ],
                indent=2,
            )
        )
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))
