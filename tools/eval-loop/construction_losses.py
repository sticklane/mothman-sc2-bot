"""Count retries of structures killed before completion in local 1v1 replays."""

import argparse
import hashlib
import json
import math
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import asdict, dataclass
from itertools import groupby
from pathlib import Path

from loss_sources import BUILDINGS
from play_review import FPS, clean, parse


@dataclass
class Foundation:
    tag: tuple[int, int]
    side: int
    unit: str
    xy: tuple[int, int]
    start: int
    done: int | None = None
    death: int | None = None
    credit: str | None = None
    source: tuple[int, int] | None = None
    attacker: str | None = None


class Foundations:
    """Join construction and kill credit by the full tracker unit tag."""

    def __init__(self):
        self.units = {}
        self.rows = {}

    def observe(self, event):
        kind = event["_event"].rsplit(".", 1)[-1]
        index = event.get("m_unitTagIndex")
        if index is None:
            return
        tag = index, event["m_unitTagRecycle"]
        tick = event["_gameloop"]
        row = self.rows.get(tag)
        if kind in ("SUnitInitEvent", "SUnitBornEvent", "SUnitTypeChangeEvent"):
            unit = clean(event["m_unitTypeName"])
            self.units[tag] = unit
            side = event.get("m_controlPlayerId")
            if kind == "SUnitInitEvent" and side in (1, 2) and unit in BUILDINGS:
                self.rows[tag] = Foundation(
                    tag, side, unit, (event["m_x"], event["m_y"]), tick
                )
        elif row is not None and kind == "SUnitDoneEvent":
            row.done = tick
        elif row is not None and kind == "SUnitDiedEvent":
            row.death = tick
            killer = event.get("m_killerPlayerId")
            if killer == 3 - row.side:
                row.credit = "enemy"
                index = event.get("m_killerUnitTagIndex")
                recycle = event.get("m_killerUnitTagRecycle")
                if index is not None and recycle is not None:
                    row.source = index, recycle
                    row.attacker = self.units.get(row.source)
            elif killer == row.side:
                row.credit = "own"
            else:
                row.credit = "uncredited"


def retry_links(rows, radius, window):
    """Find sequential enemy kills near the same site and within a short gap."""

    def local(first, second):
        return math.dist(first.xy, second.xy) <= radius

    links = []
    key = lambda row: (row.side, row.unit)
    for _, group in groupby(sorted(rows, key=lambda row: (*key(row), row.start)), key):
        attempts = list(group)
        for index, second in enumerate(attempts):
            if second.credit != "enemy" or second.done is not None:
                continue
            # The nearest preceding local start can interrupt a retry chain,
            # including a completed foundation or a parallel construction.
            first = next(
                (row for row in reversed(attempts[:index]) if local(row, second)),
                None,
            )
            if (
                first is not None
                and first.credit == "enemy"
                and first.done is None
                and 0 <= second.start - first.death <= window
                and second.death - first.death <= window
            ):
                links.append(
                    {
                        "first": first.tag,
                        "retry": second.tag,
                        "unit": second.unit,
                        "same_attacker_type": bool(
                            first.attacker and first.attacker == second.attacker
                        ),
                        "same_attacker_tag": bool(
                            first.source and first.source == second.source
                        ),
                    }
                )
    return links


def review(path, radius, window):
    tracker = Foundations()
    game = parse(path, on_tracker_event=tracker.observe)
    sides = []
    rows = list(tracker.rows.values())
    for side, name in enumerate(game["names"], 1):
        outcome = {1: "win", 2: "loss"}.get(game["result"][side - 1])
        race = game["bases"].get(str(side), [None])[0]
        own = [row for row in rows if row.side == side]
        failures = [row for row in own if row.death is not None and row.done is None]
        sides.append(
            {
                "side": side,
                "name": name,
                "race": race,
                "outcome": outcome,
                "started": len(own),
                "failed": [asdict(row) for row in failures],
                "retries": retry_links(own, radius, window),
            }
        )
    return {"path": str(path), "map": game["map"], "end": game["end"], "sides": sides}


def analyze(args):
    path, radius, window = args
    try:
        return review(path, radius, window)
    except (OSError, ValueError, KeyError, IndexError, TypeError) as error:
        return {"path": str(path), "error": f"{type(error).__name__}: {error}"}


def summarize(games, prefix):
    counts = defaultdict(Counter)
    for game in games:
        for side in game.get("sides", ()):
            if side["outcome"] is None or side["race"] is None:
                continue
            if prefix and not side["name"].casefold().startswith(prefix.casefold()):
                continue
            groups = [
                counts[key]
                for key in (
                    "all",
                    side["race"],
                    side["outcome"],
                    f"{side['race']} {side['outcome']}",
                )
            ]
            failed = Counter(row["credit"] for row in side["failed"])
            retries = side["retries"]
            freestanding = [
                row
                for row in retries
                if not row["unit"].endswith(("TechLab", "Reactor"))
            ]
            for group in groups:
                group.update(
                    {
                        "sides": 1,
                        "started": side["started"],
                        "enemy_kills": failed["enemy"],
                        "own_credit": failed["own"],
                        "uncredited": failed["uncredited"],
                        "sides_with_kill": int(failed["enemy"] > 0),
                        "sides_with_retry": int(bool(retries)),
                        "retry_links": len(retries),
                        "sides_with_freestanding_retry": int(bool(freestanding)),
                        "freestanding_retry_links": len(freestanding),
                        "sides_with_freestanding_same_attacker_type": int(
                            any(r["same_attacker_type"] for r in freestanding)
                        ),
                        "sides_with_same_attacker_type": int(
                            any(r["same_attacker_type"] for r in retries)
                        ),
                        "sides_with_same_attacker_tag": int(
                            any(r["same_attacker_tag"] for r in retries)
                        ),
                    }
                )
    return dict(counts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "replays", type=Path, nargs="+", help="Replay files or flat cache folders"
    )
    parser.add_argument(
        "--radius", type=float, default=6, help="Maximum distance in map tiles"
    )
    parser.add_argument(
        "--seconds", type=float, default=20, help="Maximum gap between kills"
    )
    parser.add_argument(
        "--prefix", default="", help="Restrict summary to named player prefix"
    )
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()
    if args.jobs < 1 or any(
        not math.isfinite(value) or value <= 0 for value in (args.radius, args.seconds)
    ):
        parser.error("Radius, seconds and jobs must be positive")
    unique = {}
    for path in args.replays:
        for replay in sorted(path.iterdir()) if path.is_dir() else [path]:
            if replay.is_file() and replay.suffix.lower() == ".sc2replay":
                unique.setdefault(hashlib.sha256(replay.read_bytes()).digest(), replay)
    if not unique:
        parser.error("No local replays found")
    work = [(path, args.radius, round(args.seconds * FPS)) for path in unique.values()]
    if args.jobs == 1:
        games = list(map(analyze, work))
    else:
        with ProcessPoolExecutor(max_workers=args.jobs) as pool:
            games = list(pool.map(analyze, work, chunksize=8))
    print(
        json.dumps(
            {
                "radius": args.radius,
                "seconds": args.seconds,
                "prefix": args.prefix,
                "replays": len(games),
                "parse_failures": sum("error" in game for game in games),
                "summary": summarize(games, args.prefix),
                "all_sides": summarize(games, ""),
                "games": games,
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
