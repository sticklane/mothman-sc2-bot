"""Read the first frame of orders issued by our bot in local SC2 drills.

Run from the repository with the SC2 replay libraries on PYTHONPATH. Only
the verified drill build uses the ability links below. No later selections
or commands, outcomes or enemy orders enter the decision features.
"""

import argparse
import json
import sys
from collections import Counter
from pathlib import Path

from clips import _streams

if str(Path(__file__).resolve().parents[1]) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from replay_commands import expand_commands


def opening(events, user, tick, own):
    selected = ()
    commands = []
    for e in expand_commands(events):
        if e["_gameloop"] > tick:
            break
        if (e.get("_userid") or {}).get("m_userId") != user:
            continue
        kind = e["_event"].rsplit(".", 1)[-1]
        if kind == "SSelectionDeltaEvent" and e["m_controlGroupId"] == 10:
            delta = e["m_delta"]
            # The raw API often appends to an empty selection, issues its
            # order, then clears all tags in the very same game loop.
            mask = delta["m_removeMask"]
            if mask == {"ZeroIndices": []}:
                selected = tuple(delta["m_addUnitTags"])
            elif mask == {"None": None} and selected is not None:
                selected += tuple(delta["m_addUnitTags"])
            else:
                selected = None
        elif kind == "SControlGroupUpdateEvent":
            selected = None
        elif e["_gameloop"] == tick:
            if kind in ("SCmdUpdateTargetPointEvent", "SCmdUpdateTargetUnitEvent"):
                return "compressed"
            if kind != "SCmdEvent":
                continue
            if not selected or not set(selected) <= own:
                return "unverified selection"
            data = e["m_data"]
            target = data.get("TargetUnit", {}).get("m_tag")
            if "TargetUnit" in data and not target:
                return "missing target tag"
            xy = data.get("TargetPoint")
            point = [xy["x"] / 4096, xy["y"] / 4096] if xy else None
            ability = (e.get("m_abil") or {}).get("m_abilLink")
            commands.append(
                {"tags": selected, "ability": ability, "target": target, "point": point}
            )
    return commands or "no opening command"


def read(row):
    with _streams(Path(row["replay"])) as (archive, header, protocol):
        if header["m_version"]["m_baseBuild"] != 75689:
            return "other build"
        users = set()
        for e in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            if e["_gameloop"] > 0:
                break
            if (
                e["_event"].endswith(".SPlayerSetupEvent")
                and e.get("m_playerId") == 1
                and isinstance(e.get("m_userId"), int)
            ):
                users.add(e["m_userId"])
        if len(users) != 1:
            return "no player"
        events = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        return opening(
            events, users.pop(), row["start_loop"] + 1, {u["id"] for u in row["p1"]}
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("history", type=Path)
    args = parser.parse_args()
    stats = Counter()
    with args.history.open() as stream:
        for line in stream:
            row = json.loads(line)
            commands = read(row)
            if isinstance(commands, str):
                stats[commands] += 1
                continue
            stats["accepted"] += 1
            print(json.dumps(dict(row, opening=commands), separators=(",", ":")))
    print(json.dumps(stats), file=sys.stderr)
