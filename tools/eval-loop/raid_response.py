"""Measure local kills around the first Queen group order targeting an Oracle."""

import argparse
import hashlib
import json
from math import dist
from pathlib import Path

from clips import ReplayCueError, _streams
from replay_archive import load
from volley_timing import COMMAND, change, expand_commands, inventory, tracker_events

FIRST = 6720  # Oracle before 5:00
STOP = 8064  # response before 6:00
WINDOW = 112  # five game seconds either side


def first_response(events, users, types, defender, halls):
    groups = [set() for _ in range(11)]
    for event in events:
        tick = event["_gameloop"]
        if tick >= STOP:
            break
        if users.get((event.get("_userid") or {}).get("m_userId")) != defender:
            continue
        if event["_event"].endswith((".SSelectionDeltaEvent", ".SControlGroupUpdateEvent")):
            change(groups, event)
            continue
        selected = groups[10]
        if event["_event"] != COMMAND or not selected or len(selected) < 2:
            continue
        target = event["m_data"].get("TargetUnit") or {}
        if types.get(target.get("m_tag")) != "Oracle" or any(types.get(tag) != "Queen" for tag in selected):
            continue
        point = target.get("m_snapshotPoint")
        if not point:
            continue
        xy = [point[k] / 4096 for k in ("x", "y")]
        # Use sites already started by the order, including a subsequently lost base.
        if any(start <= tick and dist(xy, site) <= 17 for start, site in halls):
            return dict(tick=tick, point=xy, selected=len(selected), target=target["m_tag"],
                        ability=(event.get("m_abil") or {}).get("m_abilLink"))
    return None


def outcomes(game, defender, contact):
    tick = contact["tick"]
    if game["end"] < tick + WINDOW:
        return None
    # Preserve same-loop deaths separately. Order timing cannot show which
    # Queens fired or whether a specific order caused a death.
    hits = []
    for when, side, kind, x, y, killer, *_ in game["kills"]:
        if abs(when - tick) > WINDOW or dist((x, y), contact["point"]) > 14:
            continue
        if ((side == defender and kind == "Drone" and killer == "Oracle")
                or (side == 3 - defender and kind == "Oracle")):
            hits.append([when - tick, kind, killer, x, y])
    return hits


def study(player, path, game):
    defender = 3 - player["side"]
    halls = [(tick, (x, y)) for tick, side, kind, x, y, *_ in game["buildings"]
             if side == defender and kind == "Hatchery"]
    if not path or hashlib.sha256(path.read_bytes()).hexdigest() != player["key"][3:]:
        raise ReplayCueError("missing or changed replay")
    with _streams(path) as (archive, _, protocol):
        tracker = list(protocol.decode_replay_tracker_events(archive.read_file("replay.tracker.events")))
        users, _ = tracker_events(tracker, protocol.unit_tag)
        if defender not in users.values():
            raise ReplayCueError("missing defender")
        types = {protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"]): e["m_unitTypeName"].decode()
                 for e in tracker if e.get("m_unitTypeName") and "m_unitTagIndex" in e}
        commands = protocol.decode_replay_game_events(archive.read_file("replay.game.events"))
        contact = first_response(expand_commands(commands), users, types, defender, halls)
    if contact:
        contact["hits"] = outcomes(game, defender, contact)
    return contact


def scan(root, year):
    paths = {sha: path for sha, _, path in inventory(root)}
    for p in json.loads((root / "players.json").read_text())["rows"]:
        if p["match"] != "PvZ" or p["opening"] != "Hatchery first" or p["year"] < year:
            continue
        if p["key"][3:] not in paths:
            continue
        game = load(root, p["key"])
        if not any(t < FIRST and s == p["side"] and kind == "Oracle" for t, s, kind, *_ in game["born"]):
            continue
        row = {k: p[k] for k in ("key", "side", "name", "opp", "year", "patch", "map")}
        try:
            row["contact"] = study(p, paths[p["key"][3:]], game)
        except ReplayCueError as exc:
            row["error"] = str(exc)
        yield row


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--since", type=int, default=2025)
    args = parser.parse_args()
    for result in scan(args.root, args.since):
        print(json.dumps(result))
