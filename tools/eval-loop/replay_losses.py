"""Rank enemy last hits in saved 1v1 replays and captured tactical duels."""

import argparse
import hashlib
import json
from pathlib import Path

from friendly_fire import Tracker
from loss_sources import UNITS, loss_sources
from play_review import FPS, HALLS, parse


def parse_losses(path):
    """Share the tracker stream, keeping self-detonations out of enemy kills."""
    tracker = Tracker()
    detonations = []

    def observe(event):
        tracker.observe(event)
        if not event["_event"].endswith(".SUnitDiedEvent"):
            return
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        source = event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle")
        if source != tag:
            return
        owner, unit = tracker.dead.get(tag, (None, None))
        if owner == event.get("m_killerPlayerId") and unit in (
            "Baneling",
            "BanelingBurrowed",
        ):
            detonations.append((event["_gameloop"], owner))

    game = parse(path, on_tracker_event=observe)
    game["detonations"] = detonations
    return game


def report(game, side, start=0, end=None):
    """Keep both ends of the playable interval. Ignore drill setup and cleanup."""
    stop = game["end"] if end is None else end
    if not 0 <= start <= stop <= game["end"]:
        raise ValueError(f"Invalid replay interval {start}..{stop} of {game['end']}")
    halls = [
        {"tick": lost, "ours": True, "phase": "main" if born == 0 else "expansion"}
        for born, owner, name, _, _, done, lost, *_ in game["buildings"]
        if owner == side
        and name in HALLS
        and done is not None
        and lost is not None
        and start <= lost <= stop
    ]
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
    for stats in losses["sources"].values():
        stats["kills"] = stats["units"] + stats["buildings"]
    known = {k: v for k, v in losses["sources"].items() if k != "?"}
    leaders = {}
    for key in ("kills", "units", "value", "workers", "early"):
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
