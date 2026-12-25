"""Inspect exact repeat orders in the first busy windows identified by replay_apm."""

import argparse
import json
from collections import Counter
from pathlib import Path

from choice_contacts import decode
from clips import _streams
from formation_trial import release_caps


def window(orders, span, limit):
    """Orders are one player's decoded replay events in chronological order."""
    if limit < 1:
        raise ValueError("expected a positive budget")
    end = next(
        (
            r[0]
            for i, r in enumerate(orders)
            if i + 1 >= limit and r[0] - orders[i + 1 - limit][0] < span
        ),
        None,
    )
    if end is None:
        return None
    last = {}
    counts, repeats, partial, recipients = Counter(), Counter(), Counter(), Counter()
    missing = 0
    for tick, _, tags, kind, victim, point in orders:
        if tick > end:
            break
        action = (kind, victim, point)
        if tick > end - span:
            counts[kind] += 1
            if not tags:
                missing += 1
            elif kind in ("attack", "move", "target"):
                n = sum(
                    1
                    for tag in tags
                    if tag in last
                    and last[tag][1] == action
                    and 0 < tick - last[tag][0] <= 16
                )
                if n == len(tags):
                    repeats[kind] += 1
                    recipients.update(tags)
                elif n:
                    partial[kind] += 1
        if not tags:
            last.clear()
        for tag in tags:
            last[tag] = tick, action
    return {
        "end": end,
        "span": span,
        "orders": counts,
        "repeated": repeats,
        "partial": partial,
        "unknown_selections": missing,
        "top_repeat_recipients": recipients.most_common(5),
    }


def measure(root, game, limits):
    with _streams(root / f"{int(game['id'])}.SC2Replay") as (archive, header, protocol):
        players = protocol.decode_replay_details(archive.read_file("replay.details"))[
            "m_playerList"
        ]
        names = [p["m_name"].decode() for p in players]
        if len(names) != 2 or names.count(game["name"]) != 1:
            raise ValueError("ambiguous player")
        pid = names.index(game["name"]) + 1
        meta = json.loads(archive.read_file("replay.gamemetadata.json"))
        tracker = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        events = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        rows = decode(tracker, events, header["m_version"]["m_baseBuild"])
    if rows is None:
        raise ValueError(f"unknown protocol or players in {game['id']}")
    orders = [r for r in rows if r[1] == pid]
    if len(orders) != sum(
        game["events"].get(k, 0) for k in ("command", "target_update")
    ):
        raise ValueError(f"order count mismatch in {game['id']}")
    return {
        "id": game["id"],
        "name": game["name"],
        "race": game["race"],
        "outcome": game["outcome"],
        "map": meta["MapName"],
        "windows": [window(orders, span, cap) for span, cap in limits],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("apm", type=Path)
    args = parser.parse_args()
    data = json.loads(args.apm.read_bytes())
    apm, epm, burst = release_caps()
    limits = [("peak5", 112, int(burst / 12)), ("peak60", 1344, int(min(apm, epm)))]
    profiles = {name: 0 for name in data["bots"]}
    matches = []
    for game in data["games"]:
        profiles[game["name"]] += 1
        busy = [(span, cap) for key, span, cap in limits if game[key] >= cap]
        if busy:
            matches.append(measure(args.root, game, busy))
    print(
        json.dumps(
            {
                "as_of": data["as_of"],
                "profiles": profiles,
                "limits": limits,
                "matches": matches,
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
