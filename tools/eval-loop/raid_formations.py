"""Export observed Stalker and Reaper positions at a natural expansion."""

import argparse
import json
from pathlib import Path

from fortified_formations import NEXUS, STALKER, Unit
from study_formations import sha, write_json

REAPER = 49
RADIUS = 14
MAX_OFFSET = 12
MAX_SIDE = 64


def contact(report, tick):
    frames = sorted(report["study"]["frames"], key=lambda frame: frame["tick"])
    for frame in frames:
        if tick is not None and frame["tick"] != tick:
            continue
        units = [Unit(*row) for row in frame.get("units", ())]
        anchor = next(
            (
                unit
                for unit in units
                if unit.tag == report["expansion_base"]
                and not unit.enemy
                and unit.kind == NEXUS
                and unit.health_shield > 0
            ),
            None,
        )
        if anchor is None:
            continue
        stalkers, reapers = [], []
        for unit in units:
            if unit.health_shield <= 0 or unit.distance(anchor) > RADIUS:
                continue
            if not unit.enemy and unit.kind == STALKER:
                stalkers.append(unit)
            elif unit.enemy and unit.kind == REAPER:
                reapers.append(unit)
        minimums = (2, 3) if tick is None else (1, 1)
        if len(stalkers) >= minimums[0] and len(reapers) >= minimums[1]:
            if max(len(stalkers), len(reapers)) > MAX_SIDE:
                raise ValueError("native formation supports at most 64 units per side")
            roster = sorted(stalkers + reapers, key=lambda unit: (unit.enemy, unit.tag))
            if len({unit.tag for unit in roster}) != len(roster):
                raise ValueError(f"duplicate contact unit tag at tick {frame['tick']}")
            return frame, anchor, roster
    if tick is not None:
        raise ValueError(f"no natural contact with both sides at recorded tick {tick}")
    raise ValueError("no natural contact with at least two Stalkers and three Reapers")


def formation(report, provenance, patch, tick=None):
    side = report["player_id"]
    if (
        report["race"] != "Protoss"
        or report.get("opponent", report.get("opponent_requested")) != "Terran"
        or side not in (1, 2)
        or not patch
    ):
        raise ValueError("expected a Protoss player report against Terran and a patch")
    frame, anchor, roster = contact(report, tick)
    tags = {unit.tag for unit in roster}
    xs, ys = zip(*((unit.x, unit.y) for unit in roster), strict=True)
    origin_x = (min(xs) + max(xs)) / 2
    origin_y = (min(ys) + max(ys)) / 2
    positions = [
        [2 if unit.enemy else 1, unit.kind, unit.x - origin_x, unit.y - origin_y]
        for unit in roster
    ]
    if any(max(abs(dx), abs(dy)) > MAX_OFFSET for _, _, dx, dy in positions):
        raise ValueError(
            f"contact at tick {frame['tick']} exceeds native offset limits"
        )
    source = {
        **provenance,
        **{
            key: report[key]
            for key in (
                "binary_sha256",
                "opponent_binary_sha256",
                "caps",
                "map",
                "map_sha256",
                "raid_sha256",
                "replay_path",
                "replay_sha256",
                "seed",
            )
            if key in report
        },
    }
    return {
        "key": f"raid-{frame['tick']}-{provenance['report_sha256'][:16]}",
        "tick": frame["tick"],
        "side": side,
        "patch": patch,
        "matchup": "PvT",
        "units": positions,
        "contact": {
            "provenance": source,
            "selection": "first qualifying observation"
            if tick is None
            else "exact tick",
            "frame_digest": frame.get("digest"),
            "anchor": {
                **anchor.observed(),
                "type_id": NEXUS,
            },
            "radius": RADIUS,
            "origin_xy": [origin_x, origin_y],
            "geometry": "Unscaled offsets from the center of the combat units' bounding box.",
            "live_setup": (
                "Fresh Stalkers and Reapers on level terrain. The source Nexus, "
                "other units and structures, and the original terrain are omitted. "
                "Upgrades use the study defaults. "
                "Observed vitals, cooldowns and orders are metadata only."
            ),
            "observation_limits": (
                "Protoss player observation. Vitals combine health and shield. "
                "Orders record the first unit target when present, plus any "
                "captured allied ability queues and commands for selected units. "
                "Enemy orders and cooldowns may be hidden. Null targets and zero "
                "cooldowns do not establish idle units or ready enemy weapons."
            ),
            "roster": [unit.observed() for unit in roster],
            "observed_queues": [
                row for row in frame.get("queued", ()) if row[0] in tags
            ],
            "observed_commands": [
                command
                for command in frame.get("commands", ())
                if tags.intersection(command["tags"])
            ],
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--patch", default="4.10.0", help="source observation patch")
    parser.add_argument(
        "--tick", type=int, help="exact recorded tick with both sides near the natural"
    )
    args = parser.parse_args()
    try:
        fixtures = []
        for source in args.reports:
            source = source.resolve()
            report = json.loads(source.read_text())
            provenance = {"report": str(source), "report_sha256": sha(source)}
            fixtures.append(formation(report, provenance, args.patch, args.tick))
        args.output.mkdir(parents=True, exist_ok=True)
        for fixture in fixtures:
            write_json(args.output / f"{fixture['key']}.json", fixture)
    except (OSError, TypeError, ValueError, KeyError) as exc:
        parser.error(str(exc))
    print(f"Wrote {len(fixtures)} formations to {args.output}")


if __name__ == "__main__":
    main()
