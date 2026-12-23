"""Compare saved native player observations, commands and replay outcomes around one base.

Use the same site and loop window in both traces. Unit kinds are SC2 IDs. Native
observations supply allied unit targets and visible enemies. Replay tracker
samples supply gamewide collection rates and enemy-credited casualties. A
command divergence describes the logged batches, including acknowledgements.
"""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from reinforcement_review import SETTINGS, casualties, replay, trace

HALLS = {18, 59, 86, 100, 101, 130, 132}


def orders(frame):
    units = {unit[0]: unit for unit in frame.get("units", ())}
    queues = dict(frame.get("queued", ()))
    return [
        {
            **command,
            "prior_targets": [
                units[tag][7] if tag in units else None for tag in command["tags"]
            ],
            "observed_queues": [queues.get(tag) for tag in command["tags"]],
            "unit_kinds": [
                units[tag][2] if tag in units else None for tag in command["tags"]
            ],
            "target_kind": units[command["target"]][2]
            if command["target"] in units
            else None,
        }
        for command in frame["commands"]
    ]


def differences(before, after):
    result = {}
    for left, right in zip(before, after):
        tick = left["tick"]
        for key in ("digest", "neutral_tags"):
            if key not in result and left[key] != right[key]:
                result[key] = tick
        if "commands" not in result and left["commands"] != right["commands"]:
            result["commands"] = {
                "tick": tick,
                "before": orders(left),
                "after": orders(right),
            }
    return result


def engagement(frames, center, radius):
    samples = []
    for frame in frames:
        if "units" not in frame:
            continue
        all_units = {unit[0]: unit for unit in frame["units"]}
        nearby = [
            unit
            for unit in all_units.values()
            if math.dist(center, unit[3:5]) <= radius
        ]
        targets = Counter(
            (unit[2], all_units[unit[7]][2] if unit[7] in all_units else None)
            for unit in nearby
            if not unit[1]
        )
        samples.append(
            {
                "tick": frame["tick"],
                "allied_by_kind": dict(Counter(u[2] for u in nearby if not u[1])),
                "visible_enemy_by_kind": dict(Counter(u[2] for u in nearby if u[1])),
                "allied_unit_targets": [
                    {"kind": kind, "target_kind": target, "count": count}
                    for (kind, target), count in targets.items()
                ],
                "town_halls": [
                    {
                        "tag": u[0],
                        "enemy": u[1],
                        "kind": u[2],
                        "health_plus_shields": u[5],
                    }
                    for u in nearby
                    if u[2] in HALLS
                ],
            }
        )
    return samples


def replay_outcomes(match, start, end, center, radius):
    if not match.get("replay_path"):
        return None
    game, events = replay(match)
    player = match["player_id"]
    income = {"allied": [], "opponent": []}
    for event in events:
        tick = event["_gameloop"]
        if not start <= tick <= end or not event["_event"].endswith(
            ".SPlayerStatsEvent"
        ):
            continue
        side = event["m_playerId"]
        if side not in (player, 3 - player):
            continue
        stats = event["m_stats"]
        income["allied" if side == player else "opponent"].append(
            {
                "tick": tick,
                "mineral_collection_rate": stats.get(
                    "m_scoreValueMineralsCollectionRate"
                ),
                "vespene_collection_rate": stats.get(
                    "m_scoreValueVespeneCollectionRate"
                ),
            }
        )
    lost, inflicted = (
        casualties(game, side, start, end) for side in (player, 3 - player)
    )
    local = {
        "kills": [
            row
            for row in game["kills"]
            if row[3] is not None
            and row[4] is not None
            and math.dist(center, row[3:5]) <= radius
        ]
    }
    return {
        "collection_rates_gamewide": income,
        "lost_near_base": casualties(local, player, start, end),
        "inflicted_near_base": casualties(local, 3 - player, start, end),
        "lost_gamewide": lost,
        "inflicted_gamewide": inflicted,
        "net_known_replacement_value_gamewide": (
            inflicted["known_replacement_value"] - lost["known_replacement_value"]
        ),
    }


def review(before, after, *, center, radius=14, start=None, end=None):
    # Silent changes to setup, production or model mode invalidate a
    # targeting comparison even if both policies initially stay idle.
    for key in (*SETTINGS, "siege", "shadow_models", "reinforce_models"):
        if before.get(key) != after.get(key):
            raise ValueError(f"paired settings differ at {key}")
    if before["study"]["start"] != after["study"]["start"]:
        raise ValueError("paired study start differs")
    left, right = map(trace, (before, after))
    if (
        len(center) != 2
        or not all(map(math.isfinite, center))
        or not math.isfinite(radius)
        or radius <= 0
    ):
        raise ValueError("center must be finite and radius must be positive")
    first_sample = max(match["study"]["start"] for match in (before, after))
    last_common = min(match["end_tick"] for match in (before, after))
    start = first_sample if start is None else start
    end = last_common if end is None else end
    if not first_sample <= start <= end <= last_common:
        raise ValueError("window must be inside both sampled traces")
    changes = differences(left, right)
    change = changes.get("commands")
    return {
        "window": {
            "from_tick": start,
            "through_tick": end,
            "center": center,
            "radius": radius,
        },
        "policies": [
            {
                "pursue_worker": m.get("pursue_worker", False),
                "yield_ground": m.get("yield_ground", False),
                "break_chase": m.get("break_chase", False),
                "finish_site": m.get("finish_site", False),
            }
            for m in (before, after)
        ],
        "first_differences": changes,
        "matched_through_first_command_change": (
            all(
                changes.get(key, change["tick"] + 1) > change["tick"]
                for key in ("digest", "neutral_tags")
            )
            if change
            else None
        ),
        "first_unpaired_tick": min(len(left), len(right)) * 4
        if len(left) != len(right)
        else None,
        "before": {
            "player_vision": engagement(
                (f for f in left if start <= f["tick"] <= end), center, radius
            ),
            "replay_tracker": replay_outcomes(before, start, end, center, radius),
        },
        "after": {
            "player_vision": engagement(
                (f for f in right if start <= f["tick"] <= end), center, radius
            ),
            "replay_tracker": replay_outcomes(after, start, end, center, radius),
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument(
        "--center", type=float, nargs=2, required=True, metavar=("X", "Y")
    )
    parser.add_argument("--radius", default=14, type=float)
    parser.add_argument("--from-tick", type=int)
    parser.add_argument("--through-tick", type=int)
    args = parser.parse_args()
    try:
        result = review(
            json.loads(args.before.read_text()),
            json.loads(args.after.read_text()),
            center=args.center,
            radius=args.radius,
            start=args.from_tick,
            end=args.through_tick,
        )
        print(json.dumps(result, indent=2))
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
