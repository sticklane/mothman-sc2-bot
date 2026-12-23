"""Extract a local player-vision fixture from one or more native study traces."""

import argparse
import json
import math
from pathlib import Path

from reinforcement_review import trace

MISSING_EVIDENCE = (
    "Enemy orders are unavailable. Enemy order fields are left null.",
    "Unit samples merge health and shields. Only new town hall samples record progress and separate vitals. Armor is unavailable.",
    "Allied first-order ability is reported only for recorded multi-order queues. First target can be null for a point order, no target or no order.",
    "Queued abilities are observed for multi-order queues only. Further queued targets and observed point destinations are unavailable.",
    "Nearby units are local observations. Neutral units, pathing, fogged enemies and off-site unit states are unavailable.",
    "Command rows are the native batch and acknowledgement for this loop, after the recorded observation.",
)


def extract(reports, *, objective_tag, start, end, radius=14):
    if (
        type(objective_tag) is not int
        or objective_tag <= 0
        or start < 0
        or start > end
        or start % 4
        or end % 4
        or not math.isfinite(radius)
        or radius <= 0
    ):
        raise ValueError(
            "expected a positive objective tag and radius and an on-grid window"
        )
    if not reports:
        raise ValueError("at least one native report is required")
    center = None
    captures = []
    for label, report in reports.items():
        frames = trace(report)
        if start < report["study"]["start"] or end > report["end_tick"]:
            raise ValueError(f"{label} does not cover the requested study window")
        window = frames[start // 4 : end // 4 + 1]
        objectives = [
            unit
            for frame in window
            for unit in frame["units"]
            if unit[0] == objective_tag and unit[1]
        ]
        if not objectives:
            raise ValueError(
                f"{label} has no visible enemy objective in the requested window"
            )
        center = center if center is not None else objectives[0][3:5]
        if any(unit[3:5] != center for unit in objectives):
            raise ValueError(
                f"{label} objective moved or differs from the other captures"
            )
        samples = []
        for frame in window:
            halls = {entry[0]: entry[1:] for entry in frame.get("town_halls", ())}
            queues = dict(frame.get("queued", ()))
            units = []
            for tag, enemy, kind, x, y, vitals, cooldown, target in frame["units"]:
                if math.dist(center, (x, y)) > radius:
                    continue
                abilities = queues.get(tag) if not enemy else None
                units.append(
                    {
                        "tag": tag,
                        "enemy": enemy,
                        "kind": kind,
                        "x": x,
                        "y": y,
                        "health_plus_shields": vitals,
                        "cooldown": cooldown,
                        "observed_first_target": target if not enemy else None,
                        "observed_queued_abilities": abilities,
                        "observed_order_ability": abilities[0] if abilities else None,
                    }
                )
            samples.append(
                {
                    "tick": frame["tick"],
                    "digest": frame["digest"],
                    "neutral_tags": frame["neutral_tags"],
                    "units": units,
                    "town_hall": dict(
                        zip(
                            (
                                "progress",
                                "health",
                                "health_max",
                                "shield",
                                "shield_max",
                            ),
                            halls[objective_tag],
                            strict=True,
                        )
                    )
                    if objective_tag in halls
                    else None,
                    "maintained": [
                        u["tag"]
                        for u in units
                        if not u["enemy"]
                        and u["tag"] in frame.get("maintained", ())
                        and u["observed_first_target"] == objective_tag
                    ],
                    "commands": frame["commands"],
                }
            )
        captures.append(
            {
                "label": label,
                "source": {
                    key: report.get(key)
                    for key in (
                        "binary_sha256",
                        "map",
                        "map_sha256",
                        "seed",
                        "player_id",
                        "replay_sha256",
                    )
                },
                "frames": samples,
            }
        )
    return {
        "schema_version": 1,
        "objective_tag": objective_tag,
        "center": center,
        "radius": radius,
        "missing_evidence": MISSING_EVIDENCE,
        "captures": captures,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--objective-tag", type=int, required=True)
    parser.add_argument("--from-tick", type=int, required=True)
    parser.add_argument("--through-tick", type=int, required=True)
    parser.add_argument("--radius", type=float, default=14)
    args = parser.parse_args()
    try:
        reports = {path.stem: json.loads(path.read_text()) for path in args.reports}
        if len(reports) != len(args.reports):
            raise ValueError("native reports must have distinct filename stems")
        fixture = extract(
            reports,
            objective_tag=args.objective_tag,
            start=args.from_tick,
            end=args.through_tick,
            radius=args.radius,
        )
        print(json.dumps(fixture, allow_nan=False, separators=(",", ":")))
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
