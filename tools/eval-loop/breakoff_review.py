"""Compare two siege builds through the last shared game loop."""

import argparse
import json
import math
from pathlib import Path

from assault_study import frames, nearby, replay, score
from cohesion_review import (
    ARMY_SOURCE,
    MATCH_KEYS,
    POLICY_KEYS,
    PRODUCTION_SOURCE,
    first_change,
)
from departure_review import trade

SETTINGS = (
    *(key for key in MATCH_KEYS if key != "binary_sha256"),
    *POLICY_KEYS,
    "map",
    "cohesion",
    "twelve_pool",
    "opponent_requested",
    "batch_waves",
    "auto_opening",
    "book_gas",
    "mineral_support",
    "potential_model",
    "shadow_models",
    "reinforce_models",
    "guard_expansion",
    "pylon_only",
    "pair_budget",
    "pair_supply",
    "escort_battery",
    "natural_battery",
    "guard_step",
    "early_pair",
    "boost_pair",
    "finish_site",
    "break_chase",
    "yield_ground",
    "pursue_worker",
    "split_fire",
    "intercept",
)


def siege_settings(match):
    setup = dict(match["siege"])
    if "wait_for_support" in setup and "wait_for_support" in match:
        raise ValueError("ambiguous departure setting")
    wait = match.get("wait_for_support", setup.pop("wait_for_support", False))
    return setup, wait


def trace_until_end(match):
    if match["result"] == "Limit":
        return frames(match)
    # A natural finish must still contain every scheduled observation.
    if (
        match["result"] not in ("Victory", "Defeat")
        or not 0 < match["end_tick"] <= match["loop_limit"]
    ):
        raise ValueError("invalid siege endpoint")
    return frames({**match, "result": "Limit", "loop_limit": match["end_tick"]})


def compare(baseline, trial, *, radius=18, window=224, production=False):
    if (
        not 0 < radius < math.inf
        or type(window) is not int
        or window <= 0
        or window % 4
    ):
        raise ValueError(
            "expected positive radius and window in multiples of four loops"
        )
    setup, wait = siege_settings(baseline)
    start = baseline["study"]["start"]
    if (
        not baseline["binary_sha256"]
        or not trial["binary_sha256"]
        or baseline["binary_sha256"] == trial["binary_sha256"]
        or not baseline["map"]
        or not baseline["map_sha256"]
        or (setup, wait) != siege_settings(trial)
        or setup.get("at_opponent") is not True
        or not any(not w["ally"] and not w.get("home") for w in setup["waves"])
        or any(
            m["result"] == "Limit" and m["end_tick"] != m["loop_limit"]
            for m in (baseline, trial)
        )
        or start != trial["study"]["start"]
        or any(baseline.get(k) != trial.get(k) for k in SETTINGS)
        or ("support_tech" in baseline) != ("support_tech" in trial)
    ):
        raise ValueError("expected matched siege settings and different binaries")

    end = min(baseline["end_tick"], trial["end_tick"])
    samples = [trace_until_end(m)[: end // 4 + 1] for m in (baseline, trial)]
    source = PRODUCTION_SOURCE if production else ARMY_SOURCE
    change = first_change(*samples, start, source=source)
    actors = {
        actor["tag"]: {
            "baseline": actor["solo"],
            "trial": actor["group"],
            "unit": actor["unit"],
        }
        for actor in change["actors"]
    }
    games = [replay(m) for m in (baseline, trial)]
    if any(games[0][k] != games[1][k] for k in ("map", "patch", "build", "bases")):
        raise ValueError("different replay map, patch or starting positions")

    for match, game in zip((baseline, trial), games, strict=True):
        if match["result"] != "Limit":
            expected = 1 if match["result"] == "Victory" else 2
            if game["result"][match["player_id"] - 1] != expected:
                raise ValueError("replay outcome differs")
    if change["tick"] is None and (baseline["end_tick"], baseline["result"]) != (
        trial["end_tick"],
        trial["result"],
    ):
        raise ValueError("endpoint changed without an order change")
    tick = change["tick"]
    stop = end if tick is None else tick
    if [r for r in games[0]["kills"] if r[0] <= stop] != [
        r for r in games[1]["kills"] if r[0] <= stop
    ]:
        raise ValueError("replay losses changed before command")
    follow_tick = None if tick is None else min(end, tick + window)
    side = baseline["player_id"]
    result = {}
    for name, match, trace, game in zip(
        ("baseline", "trial"), (baseline, trial), samples, games, strict=True
    ):
        rows = [r for r in game["kills"] if r[0] <= end]
        home = nearby(rows, setup["home"], radius, -1, end)
        total = trade(rows, side)
        result[name] = {
            "result": match["result"],
            "end_tick": match["end_tick"],
            "binary_sha256": match["binary_sha256"],
            "replay_sha256": match["replay_sha256"],
            "surviving_actor_tags": None
            if follow_tick is None
            else sorted(
                u[0]
                for u in trace[follow_tick // 4]["units"]
                if not u[1] and u[0] in actors
            ),
            "home_worker_losses": score(home, side)["worker_losses"],
            "enemy_worker_kills": total["enemy"]["worker_losses"],
            "known_net_trade": total["known_net"],
        }
        if production:
            # Only compare milestones reached during the shared interval.
            milestones = {}
            for key in ("facility_complete", "lab_complete", "first_unit"):
                milestone = match["support_tech"][key]
                if milestone is not None and (
                    type(milestone) is not int
                    or not 0 <= milestone <= match["end_tick"]
                ):
                    raise ValueError(f"invalid production milestone {key}")
                milestones[key] = (
                    milestone if milestone is not None and milestone <= end else None
                )
            result[name]["support_tech"] = milestones
    return {
        "end_tick": end,
        "first_change": {
            "tick": tick,
            "source": source if tick is not None else None,
            "neutral_tag_differences": change["neutral_tag_differences"],
            "actors": [{"tag": tag, **data} for tag, data in actors.items()],
        },
        "home_radius": radius,
        "requested_follow_loops": window,
        "follow_tick": follow_tick,
        **result,
        "trial_minus_baseline": {
            k: result["trial"][k] - result["baseline"][k]
            for k in ("home_worker_losses", "enemy_worker_kills", "known_net_trade")
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("trial", type=Path)
    parser.add_argument("--radius", type=float, default=18)
    parser.add_argument("--window", type=int, default=224)
    parser.add_argument(
        "--production",
        action="store_true",
        help="Require a production decision as the first changed order",
    )
    args = parser.parse_args()
    try:
        result = compare(
            json.loads(args.baseline.read_text()),
            json.loads(args.trial.read_text()),
            radius=args.radius,
            window=args.window,
            production=args.production,
        )
    except (KeyError, ValueError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
