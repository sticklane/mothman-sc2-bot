"""Compare fixed-clock native solo and cohesion runs from the same binary."""

import argparse
import json
import math
import statistics
from pathlib import Path

from assault_study import frames, replay, score
from duel_review import lobby_seed

MATCH_KEYS = (
    "requested",
    "race",
    "opponent",
    "difficulty",
    "seed",
    "map_sha256",
    "binary_sha256",
    "player_id",
    "caps",
    "loop_limit",
)
POLICY_KEYS = (
    "gas",
    "expand",
    "counterattack",
    "detachment",
    "neural",
    "model_sha256",
    "mode",
    "opponent_binary_sha256",
)
PRODUCTION_SOURCE = 1
ARMY_SOURCE = 2
COOLDOWN_RISE = 0.5


def actor_orders(frame, source=ARMY_SOURCE):
    # The rendered action keeps point coordinates that are absent from target.
    sources = source if isinstance(source, tuple) else (source,)
    orders = {}
    for c in frame["commands"]:
        if c["source"] not in sources:
            continue
        for tag in c["tags"]:
            order = {
                "ability": c["ability"],
                "target": c["target"],
                "action": c["action"].split(", tags:", 1)[0],
            }
            if len(sources) > 1:
                if tag in orders or c.get("queue"):
                    raise ValueError(
                        f"ambiguous intervention for {tag} at {frame['tick']}"
                    )
                order.update(source=c["source"], point=c.get("point"))
            orders[tag] = order
    return orders


def first_change(solo, group, start, *, source=ARMY_SOURCE):
    sources = source if isinstance(source, tuple) else (source,)
    churn = 0
    for a, b in zip(solo, group, strict=True):
        tick = a["tick"]
        churn += a["neutral_tags"] != b["neutral_tags"]
        if a["digest"] != b["digest"] or a.get("units") != b.get("units"):
            raise ValueError(f"observation changed before command at {tick}")
        if a["commands"] == b["commands"]:
            continue
        if tick < start or any(
            c["code"] != 1
            for f in (a, b)
            for c in f["commands"]
            if c["source"] in sources
        ):
            raise ValueError(f"premature or rejected intervention at {tick}")
        if [c for c in a["commands"] if c["source"] not in sources] != [
            c for c in b["commands"] if c["source"] not in sources
        ]:
            raise ValueError(
                f"first change also changed commands outside source {source} at {tick}"
            )
        old, new = actor_orders(a, source), actor_orders(b, source)
        units = {u[0]: u for u in a["units"] if not u[1]}
        actors = [
            {
                "tag": tag,
                "unit": units.get(tag),
                "solo": old.get(tag),
                "group": new.get(tag),
            }
            for tag in sorted(old.keys() | new.keys())
            if old.get(tag) != new.get(tag)
        ]
        if not actors or any(a["unit"] is None for a in actors):
            raise ValueError(
                f"first change had no observed actor for source {source} at {tick}"
            )
        return {"tick": tick, "neutral_tag_differences": churn, "actors": actors}
    return {"tick": None, "neutral_tag_differences": churn, "actors": []}


def combat_metrics(samples, fast_kinds, support_kinds):
    prev = {}
    fast_shots = []
    support_ticks = []
    for sample in samples:
        if "units" not in sample:
            continue
        units = sample["units"]
        fast = [u for u in units if not u[1] and u[2] in fast_kinds]
        support = [u for u in units if not u[1] and u[2] in support_kinds]
        enemies = {u[0]: u for u in units if u[1]}
        for u in fast + support:
            if u[0] not in prev or u[6] <= prev[u[0]] + COOLDOWN_RISE:
                continue
            tick = sample["tick"]
            if u[2] in support_kinds:
                support_ticks.append(tick)
                continue
            nearest_support = min(
                ((math.dist(u[3:5], s[3:5]), s[0]) for s in support),
                default=(None, None),
            )
            nearest_enemy = min(
                ((math.dist(u[3:5], e[3:5]), e[0]) for e in enemies.values()),
                default=(None, None),
            )
            target = enemies.get(u[7])
            fast_shots.append(
                {
                    "tick": tick,
                    "tag": u[0],
                    "kind": u[2],
                    "support_distance": nearest_support[0],
                    "support_tag": nearest_support[1],
                    "nearest_enemy_distance": nearest_enemy[0],
                    "nearest_enemy_tag": nearest_enemy[1],
                    "observed_order_target": u[7],
                    "visible_order_target_distance": math.dist(u[3:5], target[3:5])
                    if target
                    else None,
                }
            )
        prev = {u[0]: u[6] for u in fast + support}
    gaps = [
        s["support_distance"] for s in fast_shots if s["support_distance"] is not None
    ]
    return {
        "fast_shot_count": len(fast_shots),
        "fast_shots": fast_shots,
        "support_shot_count": len(support_ticks),
        "first_support_shot_tick": support_ticks[0] if support_ticks else None,
        "fast_shots_without_sampled_support": len(fast_shots) - len(gaps),
        "median_support_distance_at_fast_shot": statistics.median(gaps)
        if gaps
        else None,
        "max_support_distance_at_fast_shot": max(gaps, default=None),
    }


def compare(solo, group, fast_kinds, support_kinds):
    if not fast_kinds or not support_kinds or fast_kinds & support_kinds:
        raise ValueError("fast and support kinds must be nonempty and disjoint")
    if (
        solo.get("cohesion") is not False
        or group.get("cohesion") is not True
        or any(solo[k] != group[k] for k in MATCH_KEYS)
        or any(solo.get(k, False) != group.get(k, False) for k in POLICY_KEYS)
        or solo["study"]["start"] != group["study"]["start"]
    ):
        raise ValueError(
            "expected matched settings with cohesion enabled only in group"
        )
    start, end = solo["study"]["start"], solo["loop_limit"]
    traces = frames(solo), frames(group)
    change = first_change(*traces, start)
    base_game, group_game = replay(solo), replay(group)
    if (base_game["patch"], base_game["bases"]) != (
        group_game["patch"],
        group_game["bases"],
    ):
        raise ValueError("different patch or starting positions")
    stop = change["tick"] if change["tick"] is not None else end
    if [r for r in base_game["kills"] if r[0] <= stop] != [
        r for r in group_game["kills"] if r[0] <= stop
    ]:
        raise ValueError("replay losses changed before command")
    result = {}
    side = solo["player_id"]
    for name, match, game, samples in zip(
        ("solo", "group"), (solo, group), (base_game, group_game), traces, strict=True
    ):
        ours, enemy = (score(game["kills"], i) for i in (side, 3 - side))
        result[name] = {
            "replay_sha256": match["replay_sha256"],
            "ours": ours,
            "enemy": enemy,
            "known_trade_value": enemy["known_value"] - ours["known_value"],
            "charged_events": match["stats"]["charged_events"],
            "combat": combat_metrics(samples, fast_kinds, support_kinds),
        }
    return {
        "study_start": start,
        "end": end,
        "binary_sha256": solo["binary_sha256"],
        "fast_kinds": sorted(fast_kinds),
        "support_kinds": sorted(support_kinds),
        "first_change": change,
        "arms": result,
        "group_minus_solo": {
            k: result["group"][k] - result["solo"][k]
            for k in ("known_trade_value", "charged_events")
        },
    }


def compare_reports(solo, group, fast_kinds, support_kinds):
    if "host" not in solo and "host" not in group:
        return compare(solo, group, fast_kinds, support_kinds)
    seeds = [lobby_seed(arm["host"]["replay_path"]) for arm in (solo, group)]
    if seeds[0] != seeds[1]:
        raise ValueError(f"different actual multiplayer lobby seeds {seeds}")
    # The intervention is on the host only. Require the other controller
    # to have observed and issued the same prefix in the same player slot.
    left, right = solo["guest"], group["guest"]
    if any(
        left.get(k) != right.get(k) for k in (*MATCH_KEYS, *POLICY_KEYS, "cohesion")
    ):
        raise ValueError("guest settings differ between duels")
    for duel in (solo, group):
        host, guest = duel["host"], duel["guest"]
        if (
            host["mode"] != "host"
            or guest["mode"] != "join"
            or host["opponent_binary_sha256"] != guest["binary_sha256"]
            or host["binary_sha256"] != guest["opponent_binary_sha256"]
            or host["player_id"] == guest["player_id"]
            or host["study"]["start"] != guest["study"]["start"]
            or host["replay_sha256"] != guest["replay_sha256"]
        ):
            raise ValueError("guest does not match host")
    result = compare(solo["host"], group["host"], fast_kinds, support_kinds)
    stop = result["first_change"]["tick"] or result["end"]
    for a, b in zip(frames(left), frames(right), strict=True):
        if a["tick"] > stop:
            break
        if any(a.get(k) != b.get(k) for k in ("digest", "units", "commands")):
            raise ValueError(f"guest diverged by {a['tick']}")
    result["opponent_binary_sha256"] = left["binary_sha256"]
    result["guest_verified_through"] = stop
    result["lobby_seed"] = seeds[0]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("solo", type=Path)
    parser.add_argument("group", type=Path)
    parser.add_argument(
        "--fast", action="append", type=int, required=True, help="Fast unit kind"
    )
    parser.add_argument(
        "--support", action="append", type=int, required=True, help="Support kind"
    )
    args = parser.parse_args()
    try:
        output = compare_reports(
            json.loads(args.solo.read_text()),
            json.loads(args.group.read_text()),
            set(args.fast),
            set(args.support),
        )
    except (KeyError, ValueError) as exc:
        parser.error(str(exc))
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
