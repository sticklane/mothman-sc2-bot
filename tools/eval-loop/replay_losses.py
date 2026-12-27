"""Rank enemy last hits in saved 1v1 replays and captured tactical duels."""

import argparse
import hashlib
import json
from pathlib import Path

from clips import WORKERS
from friendly_fire import Tracker
from loss_sources import METRICS, UNITS, loss_sources
from play_review import FPS, HALLS, parse


def parse_losses(path):
    """Share the tracker stream, keeping self-detonations out of enemy kills."""
    tracker = Tracker()
    detonations = []
    banes = []

    def observe(event):
        tracker.observe(event)
        if not event["_event"].endswith(".SUnitDiedEvent"):
            return
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        source = event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle")
        owner, unit = tracker.dead.get(tag, (None, None))
        if owner not in (1, 2) or unit not in ("Baneling", "BanelingBurrowed"):
            return
        killer = event.get("m_killerPlayerId")
        cause = "unknown"
        if source == tag and owner == killer:
            detonations.append((event["_gameloop"], owner))
            cause = "self"
        elif killer == 3 - owner:
            cause = "enemy"
        banes.append(
            {
                "tick": event["_gameloop"],
                "side": owner,
                "tag": f"{tag[0]}.{tag[1]}",
                "cause": cause,
                "xy": [event.get("m_x"), event.get("m_y")],
            }
        )

    game = parse(path, on_tracker_event=observe)
    game["detonations"] = detonations
    # Death and splash credit can arrive in either order on the same loop.
    # Join by the full tag so simultaneous explosions stay separate.
    for bane in banes:
        key = bane["tick"], bane["side"], bane["tag"]
        credited = tracker.enemy.get(key, {}).get("casualties", [])
        bane["victims"] = [v[0] for v in credited]
        bane["workers"] = sum(v[0] in WORKERS for v in credited)
    game["baneling_outcomes"] = banes
    return game


def completed_hall_losses(game, side):
    """Count destroyed bases even when the final damage has no enemy credit."""
    return [
        {"tick": lost, "ours": True, "phase": "main" if born == 0 else "expansion"}
        for born, owner, name, _, _, done, lost, *_ in game["buildings"]
        if owner == side and name in HALLS and done is not None and lost is not None
    ]


def report(game, side, start=0, end=None):
    """Keep both ends of the playable interval. Ignore drill setup and cleanup."""
    stop = game["end"] if end is None else end
    if not 0 <= start <= stop <= game["end"]:
        raise ValueError(f"Invalid replay interval {start}..{stop} of {game['end']}")
    halls = [h for h in completed_hall_losses(game, side) if start <= h["tick"] <= stop]
    deaths = (
        (tick / FPS, owner == side, name, attacker)
        for tick, owner, name, _, _, attacker, *_ in game["kills"]
        if start <= tick <= stop
    )
    losses = loss_sources(deaths, halls)
    ticks = [
        t
        for t, owner in game.get("detonations", ())
        if owner == side and start <= t <= stop
    ]
    losses["baneling_detonations"] = {
        "ticks": ticks,
        "value": len(ticks) * UNITS["Baneling"],
    }
    losses["baneling_outcomes"] = [
        dict(b, elapsed=b["tick"] - start)
        for b in game.get("baneling_outcomes", ())
        if b["side"] == side and start <= b["tick"] <= stop
    ]
    for stats in losses["sources"].values():
        stats["kills"] = stats["units"] + stats["buildings"]
    known = {k: v for k, v in losses["sources"].items() if k != "?"}
    leaders = {}
    for key in METRICS:
        high = max((v[key] for v in known.values()), default=0)
        leaders[key] = sorted(k for k, v in known.items() if high and v[key] == high)
    return dict(side=side, player=game["names"][side - 1], leaders=leaders, **losses)


def inputs(path):
    if path.suffix.lower() == ".sc2replay":
        yield path, None, 0, None
        return
    for row in json.loads(path.read_text())["scenarios"]:
        folder = path.parent / "replays" / row["duel_inputs"]
        stem, marker, _ = folder.name.rpartition(".inputs-")
        if not marker or folder.parent != path.parent / "replays":
            raise ValueError(f"Invalid duel capture path {folder}")
        replay = folder.with_name(stem + ".SC2Replay")
        sha = hashlib.sha256(replay.read_bytes()).hexdigest()
        records = json.loads((folder / "contacts.json").read_text())["games"]
        if not any(
            r["sha"] == sha
            and r["name"] == row["id"]
            and r["start"] == row["start_loop"]
            for r in records
        ):
            raise ValueError(f"Replay or start mismatch for {row['id']} in {folder}")
        yield replay, row["id"], row["start_loop"], row["end_loop"]


def playable_ticks(ticks, start, end):
    """Duel proxy files use absolute game loops, including pre-release setup."""
    if (
        not isinstance(ticks, list)
        or any(type(t) is not int or t < 0 for t in ticks)
        or ticks != sorted(set(ticks))
    ):
        raise ValueError("Invalid observation loops")
    playable = [t for t in ticks if start <= t <= end]
    if not playable:
        raise ValueError("No playable observations")
    return playable


def captured_duels(path, side):
    if path.suffix.lower() != ".json":
        raise ValueError("Expected a captured duel result JSON")
    scenarios = json.loads(path.read_text())["scenarios"]
    for row, (replay, drill, start, end) in zip(scenarios, inputs(path), strict=True):
        folder = path.parent / "replays" / row["duel_inputs"]
        records = json.loads((folder / "contacts.json").read_text())["games"]
        sha = hashlib.sha256(replay.read_bytes()).hexdigest()
        captures = [
            g
            for g in records
            if (g["sha"], g["name"], g["start"], g["side"]) == (sha, drill, start, side)
        ]
        if len(captures) != 1:
            raise ValueError(
                f"Expected one matching side {side} observation capture for {drill}"
            )
        capture = captures[0]
        if capture["mid"] != f"{sha}-{side}":
            raise ValueError(f"Unexpected observation directory for {drill}")
        ticks = playable_ticks(capture["wire_ticks"], start, end)
        capture = dict(capture, path=folder / capture["mid"])
        yield replay, drill, start, end, capture, ticks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "paths", nargs="+", type=Path, help="SC2Replay or captured duel result JSON"
    )
    parser.add_argument("--side", type=int, choices=(1, 2), help="default both players")
    args = parser.parse_args()
    for path in args.paths:
        for replay, drill, start, end in inputs(path):
            game = parse_losses(replay)
            for side in (args.side,) if args.side else (1, 2):
                row = report(game, side, start, end)
                print(json.dumps(dict(replay=str(replay), drill=drill, **row)))


if __name__ == "__main__":
    main()
