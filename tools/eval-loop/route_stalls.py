"""Check production exits, repeated attack moves and lost budget on matched openings."""

import argparse
import json
from collections import Counter
from math import dist
from pathlib import Path

from assault_study import frames, replay, score
from mobility_drill import departure_delays
from native_opening import sha256
from pro_advisor_drills import movement

GROUND = {32, 33, 48, 49, 51, 73, 74, 83, 105, 107, 110}


def routes(trace, *, repeated_orders=None):
    delays = departure_delays(trace, GROUND)
    active = {d["tag"]: d for d in delays}
    changes = set()
    previous = {}
    repeats = Counter()
    orders = Counter()
    receipts = Counter()
    omissions = Counter()
    rejected = Counter()
    repeated_groups = 0
    for frame in trace:
        here = {
            u[0]: u[3:5]
            for u in frame.get("units", [])
            if not u[1] and u[2] in GROUND and u[5] > 0
        }
        for tag in active.keys() & here.keys():
            d = active[tag]
            if d["order"] <= frame["tick"] <= d["tick"] and any(
                u[0] == tag and u[2] != d["kind"] for u in frame["units"]
            ):
                changes.add(tag)
        for row in frame.get("omissions", []):
            if row["tag"] in here and "epm: true" in row["reason"]:
                omissions[row["tag"]] += 1
        for cmd in frame["commands"]:
            if cmd["code"] != 1:
                rejected[f"{cmd['ability']}/{cmd['code']}"] += 1
                continue
            if cmd["queue"]:
                continue
            if cmd["ability"] in (3673, 556, 558):
                receipts[cmd["ability"]] += 1
            repeated = 0
            for tag in cmd["tags"]:
                last = previous.pop(tag, None)
                if tag not in here or cmd["ability"] != 23 or not cmd.get("point"):
                    continue
                orders[tag] += 1
                if last and last[0] == cmd["point"] and dist(last[1], here[tag]) < 0.5:
                    if repeated_orders is not None:
                        repeated_orders.add((tag & 0xFFFFFFFF, frame["tick"]))
                    repeats[tag] += 1
                    repeated += 1
                previous[tag] = (cmd["point"], here[tag])
            if repeated and repeated == len(cmd["tags"]):
                repeated_groups += 1
    return {
        "departure_delays": delays,
        "changed_form_during_delay": sorted(changes),
        "repeated_unit_orders": repeats.total(),
        "entirely_repeated_commands": repeated_groups,
        "most_repeated": repeats.most_common(5),
        "max_attack_moves": max(orders.values(), default=0),
        "epm_omissions": omissions.total(),
        "most_omitted": omissions.most_common(5),
        "rejections": rejected,
        "rallies": receipts[3673],
        "lower": receipts[556],
        "raise": receipts[558],
    }


def agreement(samples, delays, end, repeated_orders=frozenset()):
    """Require a full observation window on both arms, even for early commands."""
    orders = [r for r in samples if r["order"] and r["tick"] + 90 <= end]
    repeats = [
        r
        for r in orders
        if r["order"] == "attack" and (r["tag"], r["order_tick"]) in repeated_orders
    ]
    arrivals = [r for r in samples if r["arrival"] and r["tick"] + 240 <= end]
    crossings = [r for r in arrivals if r["zone"] != r["arrival"]]
    # map_orders.drill uses the tracker portion of each SC2 unit tag.
    covered = [
        d["tag"]
        for d in delays
        if any(
            r["tag"] == (d["tag"] & 0xFFFFFFFF)
            and d["order"] <= r["order_tick"] <= d["tick"]
            for r in orders
        )
    ]
    delayed_positions = [
        d["tag"]
        for d in delays
        if any(
            r["tag"] == (d["tag"] & 0xFFFFFFFF)
            and d["order"] <= r["tick"]
            and r["tick"] + 240 <= d["tick"]
            for r in arrivals
        )
    ]
    matched = sum(r["predicted_order"] == r["order"] for r in orders)
    matched_repeats = sum(r["predicted_order"] == r["order"] for r in repeats)
    return {
        "repeats": len(repeats),
        "repeat_matches": matched_repeats,
        "other_orders": len(orders) - len(repeats),
        "other_matches": matched - matched_repeats,
        "delays_with_position_pair": delayed_positions,
        "orders": len(orders),
        "order_matches": matched,
        "direct_attacks": sum(r["order"] == "target" for r in orders),
        "predicted_direct": sum(r["predicted_order"] == "target" for r in orders),
        "arrivals": len(arrivals),
        "arrival_matches": sum(
            r["predicted_arrival"] == r["arrival"] for r in arrivals
        ),
        "same_zone_baseline": len(arrivals) - len(crossings),
        "crossings": len(crossings),
        "crossing_matches": sum(
            r["predicted_arrival"] == r["arrival"] for r in crossings
        ),
        "delays_with_sampled_order": covered,
    }


def compare(before, after, until=None, motion=None, *, release_pair=False):
    a, b = [json.loads(p.read_bytes()) for p in (before, after)]
    for key in (
        "seed",
        "caps",
        "map_sha256",
        "difficulty",
        "race",
        "opponent",
        "player_id",
        "gas",
        "expand",
        "wait_for_support",
        "ranged_volley",
        "requested",
        "opponent_requested",
        "counterattack",
        "auto_opening",
        "cohesion",
        "batch_waves",
        "neural",
        "twelve_pool",
        "detachment",
        "pursue_worker",
        "break_chase",
        "yield_ground",
        "intercept",
        "finish_site",
        "research_stim",
        "research_glial",
        "mineral_support",
        "rush_goal",
        "guard_expansion",
        "early_pair",
        "boost_pair",
        "guard_step",
        "natural_battery",
        "escort_battery",
        "pylon_only",
        "pair_supply",
        "pair_budget",
        "split_fire",
        "shadow_models",
        "reinforce_models",
    ):
        if a.get(key) != b.get(key):
            raise ValueError(f"different {key}")
    if ("support_tech" in a) != ("support_tech" in b):
        raise ValueError("different support tech")
    limit = min(a["end_tick"], b["end_tick"])
    end = limit if until is None else until
    if (
        end < 4
        or end > limit
        or end % 4
        or any(r["study"]["start"] != 4 for r in (a, b))
    ):
        raise ValueError(
            "require complete trace from loop 4 through the common endpoint"
        )
    traces = [frames(r, allow_terminal=True) for r in (a, b)]
    # World::Debug is local to one executable. A new sensor field changes
    # its digest even when the SC2 game and all emitted orders are identical.
    cross_build = release_pair and a["binary_sha256"] != b["binary_sha256"]
    changed = None
    for left, right in zip(*traces):
        if left["tick"] >= (limit if release_pair else end):
            break
        key = "bank" if cross_build else "digest"
        if left[key] != right[key] or left.get("units") != right.get("units"):
            raise ValueError(f"state diverged before order at {left['tick']}")
        if left["commands"] != right["commands"]:
            changed = {
                "tick": left["tick"],
                "before": left["commands"],
                "after": right["commands"],
            }
            break
    digest = sha256(motion) if motion else None
    model = json.loads(motion.read_bytes()) if motion else None
    arms = []
    starting_bases = None
    for path, run, trace in zip((before, after), (a, b), traces, strict=True):
        data = replay(run)
        if cross_build:
            if arms and data["bases"] != starting_bases:
                raise ValueError("different starting bases")
            starting_bases = data["bases"]
        side = run["player_id"]
        events = [r for r in data["kills"] if r[0] <= end]
        us, them = (score(events, owner) for owner in (side, 3 - side))
        repeated_orders = set()
        arms.append(
            {
                "binary": run["binary_sha256"],
                "route_recovery": run.get("route_recovery", False),
                "replay": run["replay_sha256"],
                "end_tick": run["end_tick"],
                "result": run["result"],
                "routes": routes(trace[1 : end // 4], repeated_orders=repeated_orders),
                "ours": us,
                "enemy": them,
                "trade": them["known_value"] - us["known_value"],
                "whole_game_rejections": run["stats"]["rejected"],
                "whole_game_delayed_errors": run["stats"]["delayed_errors"],
            }
        )
        if model is not None:
            if (
                path.with_suffix(".SC2Replay").resolve()
                != Path(run["replay_path"]).resolve()
            ):
                raise ValueError(
                    "motion scoring requires the matching replay beside the log"
                )
            for key, observed in (("motion", False), ("observed_motion", True)):
                samples = movement(path, run, model, observed=observed)["samples"]
                arms[-1][key] = agreement(
                    samples,
                    arms[-1]["routes"]["departure_delays"],
                    end,
                    repeated_orders,
                )
    if motion and sha256(motion) != digest:
        raise ValueError("motion weights changed")
    return {
        "motion_sha256": digest,
        "map": a["map"],
        "opponent": a["opponent"],
        "seed": a["seed"],
        "until": end,
        "change": changed,
        "before": arms[0],
        "after": arms[1],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--until", type=int)
    parser.add_argument("--motion", type=Path, help="Frozen pro motion weights")
    args = parser.parse_args()
    print(
        json.dumps(compare(args.before, args.after, args.until, args.motion), indent=2)
    )
