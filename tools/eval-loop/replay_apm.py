"""Measure replay action rates using the local Arena replay archive and listing."""

import argparse
import json
import mmap
import re
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from statistics import median

from clips import _streams

# The compact tracker export starts each row with these scalar listing fields.
# Read just that prefix and skip the much larger tracker payload.
LISTING_PREFIX = re.compile(
    rb'\{"id":\d+,"name":"[^"]+","version":"[^"]+",'
    rb'"time":"[^"]+","reason":(?:null|"[^"]*"),"outcome":"[^"]+"(?=,"delta":)'
)
EVENTS = {
    "SCmdEvent": "command",
    "SCmdUpdateTargetPointEvent": "target_update",
    "SCmdUpdateTargetUnitEvent": "target_update",
    "SCameraUpdateEvent": "camera",
    "SSelectionDeltaEvent": "selection",
    "SControlGroupUpdateEvent": "control",
}


def peak(ticks, width):
    best = i = 0
    for j, t in enumerate(ticks):
        while t - ticks[i] >= width:
            i += 1
        best = max(best, j - i + 1)
    return best


def measure(task):
    path, rows = task
    with _streams(path) as (archive, header, protocol):
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        players = details["m_playerList"]
        if len(players) != 2:
            raise ValueError(f"{path}: expected two competitors")
        if details["m_gameSpeed"] != 4:
            raise ValueError(f"{path}: expected Faster game speed")
        names = {side: p["m_name"].decode() for side, p in enumerate(players, 1)}
        players_by_id = {
            p["PlayerID"]: p
            for p in json.loads(archive.read_file("replay.gamemetadata.json"))[
                "Players"
            ]
        }
        if len(set(names.values())) != 2 or set(players_by_id) != set(names):
            raise ValueError(f"{path}: ambiguous metadata player mapping")
        metadata = {name: players_by_id[pid] for pid, name in names.items()}
        users = {}
        tracker = archive.read_file("replay.tracker.events")
        for event in protocol.decode_replay_tracker_events(tracker):
            if event["_event"].endswith(".SPlayerSetupEvent"):
                uid, pid = event.get("m_userId"), event["m_playerId"]
                if pid in names and isinstance(uid, int):
                    users[uid] = names[pid]
        if set(users.values()) != set(names.values()) or len(users) != 2:
            raise ValueError(f"{path}: incomplete tracker user mapping")
        loops = header["m_elapsedGameLoops"]
        if not loops:
            raise ValueError(f"{path}: zero duration")
        raw = archive.read_file("replay.game.events")
        if not raw:
            raise ValueError(f"{path}: missing game-event stream")
        ticks = defaultdict(list)
        counts = defaultdict(Counter)
        counts_by_other_event = Counter()
        for event in protocol.decode_replay_game_events(raw):
            name = users.get(event["_userid"]["m_userId"])
            if name is None:
                continue
            kind = event["_event"].rsplit(".", 1)[-1]
            if kind in EVENTS:
                counts[name][EVENTS[kind]] += 1
                if EVENTS[kind] in ("command", "target_update"):
                    ticks[name].append(event["_gameloop"])
            else:
                counts_by_other_event[kind] += 1
        result = []
        for row in rows:
            name = row["name"]
            if name not in names.values():
                raise ValueError(f"{path}: listing player {name} missing")
            result.append(
                dict(
                    row,
                    loops=loops,
                    peak5=peak(ticks[name], 112),
                    peak60=peak(ticks[name], 1344),
                    apm=metadata[name]["APM"],
                    race=metadata[name]["AssignedRace"],
                    replay_build=header["m_version"]["m_baseBuild"],
                    events=dict(counts[name]),
                    replay=path.name,
                )
            )
        return result, counts_by_other_event


def summary(rows):
    if not rows:
        return {"games": 0}
    minutes = sum(r["loops"] for r in rows) / 1344
    events = sum((Counter(r["events"]) for r in rows), Counter())
    return {
        "games": len(rows),
        "median_sc2_apm": median(r["apm"] for r in rows),
        "orders_per_minute": (events["command"] + events["target_update"]) / minutes,
        "camera_per_minute": events["camera"] / minutes,
        "peak_orders_5s": max(r["peak5"] for r in rows),
        "peak_orders_60s": max(r["peak60"] for r in rows),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument(
        "--archive",
        action="store_true",
        help="Include games before the most recent upload of each bot",
    )
    args = parser.parse_args()
    coverage = json.loads((args.root / "coverage.json").read_bytes())
    by_match = defaultdict(list)
    seen = set()
    selected = []
    exclusions = Counter()
    eligible = defaultdict(list)
    with (
        (args.root / "all-events.json").open("rb") as source,
        mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data,
    ):
        for match in LISTING_PREFIX.finditer(data):
            row = json.loads(match.group() + b"}")
            name = row["name"]
            key = (row["id"], name)
            if key in seen:
                raise ValueError(f"Duplicate listing key {key}")
            seen.add(key)
            bot = coverage["bots"][name]
            pre_upload = row["time"] < bot["uploaded_at"]
            if pre_upload and not args.archive:
                continue
            if row["reason"] not in {"PLAYER1WIN", "PLAYER2WIN", "TIE"} or row[
                "outcome"
            ] not in {"WIN", "LOSS", "TIE"}:
                exclusions[name, "other result cause"] += 1
                continue
            path = args.root / f"{row['id']}.SC2Replay"
            if not path.is_file():
                exclusions[name, "replay file missing"] += 1
                continue
            eligible[name].append((path, row))
    if len(seen) != coverage["perspectives"]:
        raise ValueError(
            f"Expected {coverage['perspectives']} perspectives, parsed {len(seen)}"
        )
    for group in eligible.values():
        group.sort(key=lambda item: (item[1]["time"], item[1]["id"]))
        for path, row in group:
            by_match[path].append(row)
            selected.append(row)
    print(
        f"Selected {len(selected)} player-games in {len(by_match)} replays", flush=True
    )
    print(dict(sorted(Counter(r["name"] for r in selected).items())), flush=True)
    games = []
    other_events = Counter()
    with ProcessPoolExecutor(max_workers=args.workers) as pool:
        for rows, kinds in pool.map(measure, by_match.items(), chunksize=2):
            games.extend(rows)
            other_events.update(kinds)
    data = {
        "as_of": coverage["updated_at"],
        "bots": coverage["bots"],
        "games": games,
        "archive": args.archive,
        "summary": {
            name: summary([g for g in games if g["name"] == name])
            for name in coverage["bots"]
        },
        "other_event_types": other_events,
        "excluded": [
            {"name": name, "reason": reason, "count": n}
            for (name, reason), n in sorted(exclusions.items())
        ],
    }
    args.output.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
