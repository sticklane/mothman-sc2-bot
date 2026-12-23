"""Compare a matched native 12 Pool reinforcement trial and its shadow control."""

import argparse
import json
import re
from collections import Counter
from pathlib import Path

from loss_sources import BUILDINGS, FREE, UNITS
from native_opening import sha256
from play_review import parse
from pool_review import tracker_evidence
from strategy_review import verify_replay

SETTINGS = (
    "binary_sha256",
    "model_sha256",
    "map_sha256",
    "map",
    "seed",
    "player_id",
    "loop_limit",
    "difficulty",
    "caps",
    "race",
    "requested",
    "opponent",
    "twelve_pool",
    "expand",
    "gas",
    "neural",
    "cohesion",
    "counterattack",
    "detachment",
    "intercept",
    "batch_waves",
)
DRONE, LING = 1342, 1343
ORDERS = {
    DRONE: "Drone",
    LING: "Zergling",
    1344: "Overlord",
    1632: "Queen",
    1152: "Hatchery",
    1154: "Extractor",
    1253: "ZerglingSpeed",
}


def check_pair(shadow, reinforce):
    for match, enabled, disabled in (
        (shadow, "shadow_models", "reinforce_models"),
        (reinforce, "reinforce_models", "shadow_models"),
    ):
        if match.get(enabled) is not True or match.get(disabled, False) is not False:
            raise ValueError(f"expected {enabled} alone")
        expected = {
            "race": "Zerg",
            "requested": "Zerg",
            "opponent": "Protoss",
            "twelve_pool": True,
            "gas": True,
            "expand": True,
            "neural": False,
        }
        if any(match.get(key) != value for key, value in expected.items()):
            raise ValueError("expected a native ZvP 12 Pool with gas and expansion")
        for name in ("rejected", "delayed_errors"):
            if match["stats"][name] != {}:
                raise ValueError(f"{enabled} has {name}")
        models = match["model_sha256"]
        if (
            not isinstance(models, dict)
            or set(models) not in ({"neural", "owm"}, {"neural", "owm", "potential"})
            or any(
                not isinstance(value, str) or not re.fullmatch("[0-9a-f]{64}", value)
                for value in (
                    *models.values(),
                    match["binary_sha256"],
                    match["map_sha256"],
                )
            )
        ):
            raise ValueError("invalid binary, map or model hash")
        if (
            "potential" in models
            and match.get("potential_model") is not True
            or "potential" not in models
            and "potential_model" in match
        ):
            raise ValueError("potential model marker differs from verified hashes")
    for key in SETTINGS:
        if shadow.get(key) != reinforce.get(key):
            raise ValueError(f"paired settings differ at {key}")
    if shadow["study"]["start"] != reinforce["study"]["start"]:
        raise ValueError("paired study start differs")


def trace(match):
    frames = match["study"]["frames"]
    end = match["end_tick"]
    if [frame["tick"] for frame in frames] != list(range(0, end + 1, 4)):
        raise ValueError("missing, duplicated or off-grid study frames")
    if frames[-1]["tick"] != end:
        raise ValueError("study omits the terminal observation")
    return frames


def first_change(shadow, reinforce, a_frames, b_frames):
    first_neutral_churn = None
    for a, b in zip(a_frames, b_frames):
        tick = a["tick"]
        if a["digest"] != b["digest"]:
            raise ValueError(
                f"observations diverged before a matched command change at {tick}"
            )
        if a["neutral_tags"] != b["neutral_tags"] and first_neutral_churn is None:
            first_neutral_churn = tick
        if a["commands"] == b["commands"]:
            continue
        old, new = a["commands"], b["commands"]
        changed = [(x, y) for x, y in zip(old, new) if x != y]
        if len(old) != len(new) or len(changed) != 1:
            raise ValueError(f"expected one changed command at {tick}")
        drone, lings = changed[0]
        if (
            (drone["ability"], lings["ability"]) != (DRONE, LING)
            or any(
                row["source"] != 1 or row["code"] != 1 or row["target"] is not None
                for row in (drone, lings)
            )
            or len(drone["tags"]) != 1
            or drone["tags"] != lings["tags"]
        ):
            raise ValueError(
                f"expected an accepted Drone-to-Zergling order on the same Larva at {tick}"
            )
        before, after = (
            next((row for row in match["strategy"] if row["tick"] == tick), {})
            for match in (shadow, reinforce)
        )
        if (
            before.get("prefer_army") is not False
            or after.get("prefer_army") is not True
        ):
            raise ValueError(
                f"strategy receipts disagree with the changed command at {tick}"
            )
        return {
            "tick": tick,
            "shadow": drone,
            "reinforce": lings,
            "flow": after["flow"],
            "commitment_workers": after["commitment_workers"],
        }, first_neutral_churn
    return None, first_neutral_churn


def replay(match):
    path = Path(match["replay_path"])
    if sha256(path) != match["replay_sha256"]:
        raise ValueError("replay hash differs from the native match")
    events = []
    game = parse(path, on_tracker_event=events.append)
    verify_replay(match, game, events)
    if match["result"] == "Limit" and match["end_tick"] != match["loop_limit"]:
        raise ValueError("invalid limit result")
    return game, events


def casualties(game, victim, start, end):
    counts = Counter()
    unknown = Counter()
    resources = 0
    for tick, side, unit, _, _, _, structure in game["kills"]:
        if side != victim or not start <= tick <= end:
            continue
        counts[unit] += 1
        price = (BUILDINGS if structure else UNITS).get(unit)
        if price is not None:
            resources += price
        elif unit not in FREE:
            unknown[unit] += 1
    return {
        "counts": dict(sorted(counts.items())),
        "known_replacement_value": resources,
        "unpriced": dict(sorted(unknown.items())),
    }


def outcomes(match, frames, game, events, start, end):
    side = match["player_id"]
    lost = casualties(game, side, start, end)
    inflicted = casualties(game, 3 - side, start, end)
    contacts = match["stats"]
    births, ling_changes, _ = tracker_evidence(events, side, end)
    timeline = [
        {"tick": frame["tick"], "order": ORDERS[cmd["ability"]], "tags": cmd["tags"]}
        for frame in frames
        if start <= frame["tick"] <= end
        for cmd in frame["commands"]
        if cmd["source"] == 1 and cmd["code"] == 1 and cmd["ability"] in ORDERS
    ]
    return {
        "result": match["result"],
        "end_tick": match["end_tick"],
        "first_contact": contacts["first_contact"],
        "natural_order": contacts["expansion_order"],
        "natural_complete": contacts["expansion_complete"],
        "cheese_launch": contacts["cheese_launch"],
        "opening_exit": match["opening_exit"],
        "orders": timeline,
        "produced": [
            row
            for row in births
            if start <= (row["born"] if row["start"] is None else row["start"])
        ],
        "live_lings_at_start": sum(
            delta for tick, delta in ling_changes.items() if tick <= start
        ),
        "live_lings_at_end": sum(ling_changes.values()),
        "lost": lost,
        "inflicted": inflicted,
        "net_known_replacement_value": inflicted["known_replacement_value"]
        - lost["known_replacement_value"],
    }


def review(shadow, reinforce):
    check_pair(shadow, reinforce)
    a_frames, b_frames = trace(shadow), trace(reinforce)
    change, churn = first_change(shadow, reinforce, a_frames, b_frames)
    end = min(shadow["end_tick"], reinforce["end_tick"])
    if change is None and shadow["end_tick"] != reinforce["end_tick"]:
        raise ValueError("unequal endpoints before any matched command change")
    start = change["tick"] if change else 0
    a_game, a_events = replay(shadow)
    b_game, b_events = replay(reinforce)
    if any(a_game[key] != b_game[key] for key in ("map", "build", "bases")):
        raise ValueError("replays use different map, engine build or player spawns")
    return {
        "status": "drone_replaced_by_zerglings" if change else "no_changed_order",
        "first_change": change,
        "first_neutral_tag_difference": churn,
        "from_tick": start,
        "through_tick": end,
        "shadow": outcomes(shadow, a_frames, a_game, a_events, start, end),
        "reinforce": outcomes(reinforce, b_frames, b_game, b_events, start, end),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("shadow", type=Path)
    parser.add_argument("reinforce", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                review(
                    json.loads(args.shadow.read_text()),
                    json.loads(args.reinforce.read_text()),
                ),
                indent=2,
            )
        )
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
