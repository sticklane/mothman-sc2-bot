"""Compare first-wave trades and reinforcements in two saved native Zerg rushes."""

import argparse
import json
import math
import re
from collections import Counter
from functools import partial
from pathlib import Path

from assault_study import frames
from native_opening import sha256
from opening_pairs import changes, opening
from trial_openings import compare_starts, early_starts
from wall_pressure import first_differences, launch
from wave_review import (
    ARMY,
    ARMY_TYPES,
    ATTACK,
    HOME_RADIUS,
    LIVE_TAG_MASK,
    WORKER,
    own_units,
    replay_evidence,
)

SETTINGS = (
    "map",
    "map_sha256",
    "seed",
    "race",
    "opponent",
    "opponent_requested",
    "difficulty",
    "caps",
    "gas",
    "expand",
    "twelve_pool",
    "rush_goal",
)


def load_receipt(path):
    row = json.loads(path.read_bytes())
    replay = path.with_suffix(".SC2Replay")
    if not replay.is_file():
        replay = Path(row["replay_path"])
    if sha256(replay) != row["replay_sha256"]:
        raise ValueError(f"replay hash differs from receipt: {replay}")
    samples = frames(row, allow_terminal=True)
    if row["player_id"] != 1 or row["race"] != "Zerg":
        raise ValueError("expected the Zerg rush on player slot 1")
    game = replay_evidence(replay)
    if sha256(replay) != row["replay_sha256"]:
        raise ValueError(f"replay changed during decode: {replay}")
    if {slot: base[0] for slot, base in game["bases"].items()} != {
        "1": row["race"][0],
        "2": row["opponent"][0],
    }:
        raise ValueError("replay races differ from receipt")
    home = game["bases"]["1"][1:]
    if not any(
        u[2] == 86 and list(map(math.floor, u[3:5])) == home
        for u in own_units(samples[row["study"]["start"] // 4]).values()
    ):
        raise ValueError("replay starting Hatchery differs from observation")
    return row, replay.resolve(), game


def verified_opening(left, right):
    a, _, first = left
    b, _, second = right
    different = [k for k in SETTINGS if a.get(k) != b.get(k)]
    if (a.get("rush") or {}).get("goal") != (b.get("rush") or {}).get("goal"):
        different.append("rush goal")
    if different:
        raise ValueError("different receipt settings: " + ", ".join(different))
    if any(first[k] != second[k] for k in ("build", "map", "bases")):
        raise ValueError("different replay map, build or starting bases")
    opener = opening(first)
    if changes(opener, opening(second)) != []:
        raise ValueError("different or unclassified opponent opening")
    construction = compare_starts(early_starts(first), early_starts(second))
    if not construction or not construction.get("same_tiles"):
        raise ValueError("different or unverified opponent construction order or sites")
    return {"opponent": opener, "construction": construction}


def reinforcements(samples, launch_tick, wave_tags, main, radius, cutoff):
    orders, arrivals = {}, {}
    nearest = None
    for frame in samples:
        tick = frame["tick"]
        if not launch_tick <= tick <= cutoff:
            continue
        actors = {
            tag: (u, math.dist(main, u[3:5]))
            for tag, u in own_units(frame).items()
            if tag not in wave_tags and u[2] in ARMY_TYPES
        }
        for tag, (unit, distance) in actors.items():
            if nearest is None or distance < nearest["distance"]:
                nearest = {
                    "loop": tick,
                    "tag": tag,
                    "position": unit[3:5],
                    "distance": distance,
                }
            if distance <= radius:
                arrivals.setdefault(
                    tag,
                    {
                        "tag": tag,
                        "kind": ARMY_TYPES[unit[2]],
                        "loop": tick,
                        "position": unit[3:5],
                        "distance": distance,
                    },
                )
        if not launch_tick < tick < cutoff:
            continue
        for command in frame["commands"]:
            point = command.get("point")
            if (
                command["code"] != 1
                or command.get("queue")
                or command.get("source") != ARMY
                or command.get("ability") not in ATTACK
                or point is None
                or math.dist(main, point) > radius
            ):
                continue
            for tag in command["tags"]:
                if tag not in actors or tag in orders:
                    continue
                unit, distance = actors[tag]
                orders[tag] = {
                    "tag": tag,
                    "kind": ARMY_TYPES[unit[2]],
                    "loop": tick,
                    "position": unit[3:5],
                    "distance": distance,
                    "target": point,
                    "observed_previous_target_tag": unit[7],
                }
    order_loops = Counter(row["loop"] for row in orders.values())
    first_order = min(order_loops, default=None)
    for tag, arrival in arrivals.items():
        order = orders.get(tag)
        arrival["after_first_accepted_main_order"] = (
            arrival["loop"] > order["loop"] if order else None
        )
    return {
        "first_order_loop": first_order,
        "first_order_count": order_loops[first_order],
        "first_order_counts_by_loop": dict(order_loops),
        "first_orders": list(orders.values()),
        "ordered_by_type": dict(Counter(row["kind"] for row in orders.values())),
        "main_access": {
            "radius": radius,
            "last_observation_loop": max(
                f["tick"] for f in samples if f["tick"] <= cutoff
            ),
            "first_loop": min((row["loop"] for row in arrivals.values()), default=None),
            "count": len(arrivals),
            "reached_by_type": dict(Counter(row["kind"] for row in arrivals.values())),
            "arrivals": list(arrivals.values()),
            "closest": nearest,
        },
    }


def trades(first, last, *, events, launch_tick, tags, opponent):
    phases = (
        "before_launch",
        "first_wave",
        "other_after_launch",
        "unknown_after_launch",
    )
    counts = {phase: {"ours": Counter(), "opponent": Counter()} for phase in phases}
    deaths = []
    for row in events:
        if not first <= row["loop"] <= last or row["kind"] == "Broodling":
            continue
        ours = row["side"] == 1
        tag = row["tag"] if ours else row["killer_tag"]
        if row["loop"] < launch_tick:
            phase = "before_launch"
        elif tag is None:
            phase = "unknown_after_launch"
        else:
            phase = "first_wave" if tag in tags else "other_after_launch"
        victim = "ours" if ours else "opponent"
        counts[phase][victim][row["kind"]] += 1
        deaths.append({"phase": phase, "victim": victim, **row})
    worker_types = {"ours": WORKER["Zerg"], "opponent": WORKER[opponent]}
    return {
        "from_loop_inclusive": first,
        "through_loop": last,
        "losses": {
            phase: {
                role: {"by_type": dict(types), "workers": types[worker_types[role]]}
                for role, types in sides.items()
            }
            for phase, sides in counts.items()
        },
        "deaths": deaths,
    }


def compare(baseline, candidate, *, cutoff=None, radius=HOME_RADIUS, profile=None):
    left, right = load_receipt(baseline), load_receipt(candidate)
    verified = verified_opening(left, right)
    ends = [min(row["end_tick"], game["end"]) for row, _, game in (left, right)]
    common_end = min(ends)
    if cutoff is None:
        cutoff = common_end
    if not 0 < cutoff <= common_end or not math.isfinite(radius) or radius <= 0:
        raise ValueError("positive radius and cutoff within both saved games required")
    row, _, game = left
    main = [v + 0.5 for v in game["bases"]["2"][1:]]
    inferred = {
        receipt["profile"] for receipt in (left[0], right[0]) if receipt.get("profile")
    }
    if not inferred:
        inferred = {
            re.sub(r"-\d+$", "", path.parent.name)
            for path in (baseline, candidate)
            if path.parent.name.startswith("Mothman-")
        }
    result = {
        "profile": profile or (next(iter(inferred)) if len(inferred) == 1 else None),
        "matchup": row["race"][0] + "v" + row["opponent"][0],
        "seed": row["seed"],
        "map": row["map"],
        "opponent_main": main,
        "opening": verified,
        "through_loop": cutoff,
        "both_observed_through_loop": common_end,
        "first_differences": first_differences(left[0], right[0], cutoff),
    }
    for arm, (receipt, replay, played), end in zip(
        ("baseline", "candidate"), (left, right), ends, strict=True
    ):
        launched, wave_tags = launch(receipt, played, main)
        if not launched or launched["tick"] >= cutoff:
            raise ValueError(f"no confirmed first wave before cutoff in {arm}")
        tick = launched["tick"]
        samples = receipt["study"]["frames"]
        tags = {tag & LIVE_TAG_MASK for tag in wave_tags}
        score = partial(
            trades,
            events=played["unit_deaths"],
            launch_tick=tick,
            tags=tags,
            opponent=receipt["opponent"],
        )
        result[arm] = {
            "receipt": str((baseline if arm == "baseline" else candidate).resolve()),
            "replay": str(replay),
            "replay_sha256": receipt["replay_sha256"],
            "result": receipt["result"],
            "observed_end_loop": end,
            "launch": {**launched, "tags": sorted(wave_tags)},
            "reinforcements": reinforcements(
                samples, tick, wave_tags, main, radius, cutoff
            ),
            "shared_trades": score(0, cutoff),
            "later_shared_trades": score(cutoff + 1, common_end)
            if cutoff < common_end
            else None,
            "unmatched_tail_trades": score(common_end + 1, end)
            if common_end < end
            else None,
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "baseline", type=Path, help="baseline native_match JSON receipt"
    )
    parser.add_argument(
        "candidate", type=Path, help="candidate native_match JSON receipt"
    )
    parser.add_argument(
        "--until", type=int, help="common cutoff, defaults to the shorter replay"
    )
    parser.add_argument(
        "--radius", type=float, default=HOME_RADIUS, help="main access radius in tiles"
    )
    parser.add_argument("--profile", help="override the account label")
    args = parser.parse_args()
    try:
        result = compare(
            args.baseline,
            args.candidate,
            cutoff=args.until,
            radius=args.radius,
            profile=args.profile,
        )
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
