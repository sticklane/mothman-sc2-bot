"""Report visible enemy health and shield changes around Baneling deaths in captured duels."""

import argparse
import hashlib
import json
from bisect import bisect_left
from collections import defaultdict
from functools import partial
from pathlib import Path

from drill_orders import observation
from observe_workers import WORKERS
from replay_losses import inputs, parse_losses, report

STEP = 4


def enemy_health(capture, tick):
    """Read health and shields from visible enemy units in the captured view."""
    from google.protobuf.message import DecodeError

    try:
        obs = observation(capture, tick).observation
    except DecodeError as exc:
        raise ValueError(
            f"Invalid observation at loop {tick} in {capture['path']}"
        ) from exc
    if not obs.HasField("raw_data"):
        raise ValueError(f"Missing raw observation at loop {tick} in {capture['path']}")
    return {
        unit.tag: (unit.health, unit.shield, unit.unit_type)
        for unit in obs.raw_data.units
        if unit.alliance == 4 and unit.display_type == 1
    }


def measure(deaths, ticks, read_health):
    """Group deaths in (before, after] and compare units visible at both endpoints."""
    groups = defaultdict(list)
    unobserved = []
    for death in deaths:
        index = bisect_left(ticks, death["tick"])
        if 0 < index < len(ticks) and ticks[index] - ticks[index - 1] == STEP:
            groups[ticks[index - 1], ticks[index]].append(death)
        else:
            unobserved.append(death)

    windows = []
    snapshots = {}
    for before, after in sorted(groups):
        for tick in (before, after):
            if tick not in snapshots:
                snapshots[tick] = read_health(tick)
        earlier, later = snapshots[before], snapshots[after]
        matched = earlier.keys() & later.keys()
        changes = []
        for tag in sorted(matched):
            hp_before, shield_before, kind = earlier[tag]
            hp_after, shield_after, _ = later[tag]
            drop = hp_before + shield_before - hp_after - shield_after
            if drop > 0:
                changes.append(
                    {
                        "tag": tag,
                        "unit_type": kind,
                        "health_before": hp_before,
                        "shields_before": shield_before,
                        "health_after": hp_after,
                        "shields_after": shield_after,
                        "observed_drop": drop,
                    }
                )
        windows.append(
            {
                "before_loop": before,
                "after_loop": after,
                "baneling_outcomes": groups[before, after],
                "matched_enemies": len(matched),
                "vanished_enemy_tags": sorted(earlier.keys() - later.keys()),
                "observed_drop": sum(unit["observed_drop"] for unit in changes),
                "worker_drop": sum(
                    unit["observed_drop"]
                    for unit in changes
                    if unit["unit_type"] in WORKERS
                ),
                "enemy_drops": changes,
            }
        )
    return {"windows": windows, "unobserved_baneling_outcomes": unobserved}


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


def captured_windows(path, side):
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
        deaths = report(parse_losses(replay), side, start, end)["baneling_outcomes"]
        yield dict(
            replay=str(replay),
            drill=drill,
            side=side,
            start_loop=start,
            end_loop=end,
            **measure(deaths, ticks, partial(enemy_health, capture)),
        )


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Visible drops can include other combat or regeneration. "
        "Victims within each Baneling outcome are exact replay last hits.",
    )
    parser.add_argument("paths", nargs="+", type=Path, help="captured duel result JSON")
    parser.add_argument(
        "--side", type=int, choices=(1, 2), default=1, help="captured view (default 1)"
    )
    args = parser.parse_args()
    for path in args.paths:
        try:
            for row in captured_windows(path, args.side):
                print(json.dumps(row))
        except (OSError, ValueError, KeyError, TypeError, ImportError) as exc:
            parser.exit(1, f"{path}: {exc}\n")


if __name__ == "__main__":
    main()
