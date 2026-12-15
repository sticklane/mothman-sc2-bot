"""Read unit targets from raw API bot replays, including compressed commands.

Raw API selections persist across target updates until changed. Only attribute
orders after a full replacement. Ignore partial selections and group recalls.
"""

import argparse
import csv
import sys
from pathlib import Path
from typing import NamedTuple

from clips import ReplayCueError, _streams


class Order(NamedTuple):
    loop: int
    ability_link: int | None
    units: tuple[int, ...]
    target: int
    update: bool


def unit_orders(events, user):
    selected = ()
    ability = None
    for e in events:
        if e.get("_userid", {}).get("m_userId") != user:
            continue
        kind = e["_event"].rsplit(".", 1)[-1]
        loop = e["_gameloop"]
        if kind == "SSelectionDeltaEvent" and e["m_controlGroupId"] == 10:
            delta = e["m_delta"]
            selected = ()
            if delta["m_removeMask"] == {"ZeroIndices": []}:
                selected = tuple(delta["m_addUnitTags"])
        elif kind == "SControlGroupUpdateEvent":
            selected = ()
        elif kind in ("SCmdEvent", "SCmdUpdateTargetUnitEvent"):
            update = kind == "SCmdUpdateTargetUnitEvent"
            if update:
                target = e["m_target"]
            else:
                ability = (e.get("m_abil") or {}).get("m_abilLink")
                target = e["m_data"].get("TargetUnit")
            if target and target.get("m_tag"):
                yield Order(loop, ability, selected, target["m_tag"], update)


def replay_orders(path, player):
    with _streams(path) as (archive, _, protocol):
        users = set()
        for e in protocol.decode_replay_tracker_events(archive.read_file("replay.tracker.events")):
            if e["_gameloop"] > 0:
                break
            if e["_event"].endswith(".SPlayerSetupEvent") and e.get("m_playerId") == player:
                if type(e.get("m_userId")) is int:
                    users.add(e["m_userId"])
        if len(users) != 1:
            raise ReplayCueError(f"No unique replay user for player {player}")
        events = protocol.decode_replay_game_events(archive.read_file("replay.game.events"))
        yield from unit_orders(events, users.pop())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("replay", type=Path)
    parser.add_argument("--player", type=int, choices=[1, 2], default=1)
    args = parser.parse_args()
    writer = csv.writer(sys.stdout)
    writer.writerow(Order._fields)
    for row in replay_orders(args.replay, args.player):
        writer.writerow(row)
