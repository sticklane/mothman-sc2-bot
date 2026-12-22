"""Compare captured mineral defense drills and trace the first response to damage.

Movement is displacement in map tiles. A request is not evidence of intent or
of a successful escape. Count each original worker once per drill, even if
it takes damage repeatedly. Use one unchanged scenario catalog for both runs.
"""

import argparse
import json
from math import dist
from pathlib import Path

from drill_orders import observation
from observe_workers import WORKERS

GATHER = {295, 298, 1183, 3666}
HARVEST = GATHER | {296, 299, 1184, 3667}
RESPONSE = 24
FOLLOW = 20


def trace(frames, sent):
    """Track health plus shields, position, order and optional (shield, maximum)."""
    start, previous = next(frames)
    cohort = set(previous)
    affected = {}
    last_exit = {}

    # Match the observed approach without relying on tags or enumeration
    # order. Include the first hit, before the worker can react to it.
    def sample(workers):
        return sorted(workers[tag] for tag in workers.keys() & cohort)

    approach = {0: sample(previous)}
    end = start
    for tick, current in frames:
        if tick <= end:
            raise ValueError("worker observations out of order")
        end = tick
        if not affected:
            approach[tick - start] = sample(current)
        for tag in sorted(previous.keys() & cohort):
            before = previous[tag]
            now = current.get(tag)
            if tag not in affected and (not now or now[0] < before[0]):
                affected[tag] = {
                    "tag": tag,
                    "hit": tick,
                    "response": None,
                    "previous_order": before[2],
                    "order_at_hit": now[2] if now else None,
                    "hit_position": now[1] if now else None,
                    "health_at_hit": now[0] if now else None,
                }
            if tag not in affected:
                continue
            item = affected[tag]
            if not now:
                item["lost"] = tick
                continue
            if item["response"] and tick == item["issued"] + FOLLOW:
                item["displacement"] = round(dist(item["origin"], now[1]), 3)
                item["observed_order"] = now[2]
        for cmd in sent.get(str(tick), []):
            ability = cmd["ability"]
            for tag in set(cmd["units"]) & affected.keys() & current.keys():
                item = affected[tag]
                if cmd.get("result") != 1:
                    continue
                # An attack can arrive long after the first response window.
                # The recorded request establishes an order, not a hit.
                if ability in GATHER | {16}:
                    last_exit[tag] = tick
                if ability == 23 and tag in last_exit and tick > last_exit[tag]:
                    hp, xy, order, *extra = current[tag]
                    shield, maximum = extra[0] if extra else (None, None)
                    attack = {
                        "tick": tick,
                        "last_exit": last_exit[tag],
                        "health": hp,
                        "position": xy,
                        "order_at_attack": order,
                        "shield": shield,
                        "max_shield": maximum,
                    }
                    item.setdefault("first_attack_after_exit", attack)
                    if maximum and shield == 0:
                        item.setdefault("attack_without_shields", attack)
                if item["response"]:
                    if item["issued"] < tick <= item["issued"] + FOLLOW:
                        item.setdefault("next_command", [tick, ability])
                elif tick - item["hit"] <= RESPONSE and ability in GATHER | {16}:
                    item.update(
                        response="move" if ability == 16 else "gather",
                        issued=tick,
                        origin=current[tag][1],
                        health=current[tag][0],
                    )
        previous = current
    for tag, item in affected.items():
        item["alive"] = tag in previous
        if not item["response"]:
            item["response"] = (
                "incomplete"
                if end < item["hit"] + RESPONSE and item["alive"]
                else "none"
            )
    return {
        "start": start,
        "end": end,
        "workers": len(cohort),
        "approach": approach,
        "first_hit_elapsed": min(
            (v["hit"] - start for v in affected.values()), default=None
        ),
        "alive": len(cohort & previous.keys()),
        "harvesting": sum(previous[t][2] in HARVEST for t in cohort & previous.keys()),
        "first_damage": list(affected.values()),
        "workers_ordered_back_to_attack": sum(
            "first_attack_after_exit" in item for item in affected.values()
        ),
        "workers_ordered_back_without_shields": sum(
            "attack_without_shields" in item for item in affected.values()
        ),
    }


def return_context(units, position):
    """Report visible proximity. Distance alone cannot identify an attack target."""
    nearest = None
    battery = None
    for unit in units:
        if unit.display_type != 1 or unit.is_hallucination:
            continue
        gap = dist(position, (unit.pos.x, unit.pos.y))
        if unit.alliance == 4 and (nearest is None or gap < nearest["distance"]):
            nearest = {"type": unit.unit_type, "distance": gap}
        if (
            unit.alliance == 1
            and unit.unit_type == 1910  # Shield Battery
            and unit.is_powered
            and unit.build_progress >= 1
            and unit.energy > 0
            and (battery is None or gap < battery["distance"])
        ):
            battery = {"distance": gap, "energy": unit.energy}
    return {"nearest_visible_enemy": nearest, "nearest_powered_battery": battery}


def review(path, row):
    root = path.parent / "replays" / row["duel_inputs"]
    (game,) = json.loads((root / "contacts.json").read_text())["games"]
    game["path"] = root / game["mid"]
    sent = json.loads((game["path"] / "sent.json").read_text())

    def frames():
        for tick in game["wire_ticks"]:
            if row["start_loop"] <= tick <= row["end_loop"]:
                units = observation(game, tick).observation.raw_data.units
                yield (
                    tick,
                    {
                        u.tag: (
                            u.health + u.shield,
                            (u.pos.x, u.pos.y),
                            u.orders[0].ability_id if u.orders else 0,
                            (u.shield, u.shield_max),
                        )
                        for u in units
                        if u.alliance == 1 and u.unit_type in WORKERS
                    },
                )

    result = trace(frames(), sent)
    if (
        result["start"] != row["start_loop"]
        or result["end"] != row["end_loop"]
        or not result["workers"]
        or result["workers"] - result["alive"] != row["workers_lost"]
    ):
        raise ValueError(f"{root}: incomplete worker capture or losses disagree")
    # Read only the few relevant snapshots again. Keep the first return
    # and the first shieldless return separately if they occur on different ticks.
    returns = {}
    for item in result["first_damage"]:
        for key in ("first_attack_after_exit", "attack_without_shields"):
            if key in item:
                event = item[key]
                returns.setdefault(event["tick"], {})[item["tag"]] = event
    for tick, workers in returns.items():
        units = observation(game, tick).observation.raw_data.units
        for event in workers.values():
            event.update(return_context(units, event["position"]))
    return dict(
        result,
        source=str(path),
        minerals=row["minerals_gathered"],
        passed=row["win_type"] == "econ_pass",
    )


def index(paths):
    rows = {}
    for path in paths:
        run = json.loads(path.read_text())
        for row in run["scenarios"]:
            if row.get("scoring_mode") != "mineral-defense":
                continue
            key = row["id"], row["duel_seed"]
            if key in rows or key[1] is None:
                raise ValueError(f"duplicate or unseeded drill {key}")
            rows[key] = run, path, row
    return rows


def approach_difference(left, right):
    """Flag drift before a reactive escape could account for a changed outcome."""
    reasons = {}
    if left["start"] != right["start"]:
        reasons["release_loop"] = [left["start"], right["start"]]
    if left["first_hit_elapsed"] != right["first_hit_elapsed"]:
        reasons["first_hit_timing"] = [
            left["first_hit_elapsed"],
            right["first_hit_elapsed"],
        ]
    a, b = left["approach"], right["approach"]
    for elapsed in sorted(a.keys() | b.keys()):
        if elapsed not in a or elapsed not in b:
            # The earlier hit ends that side's sample.
            if elapsed <= min(max(a), max(b)):
                reasons["missing_sample_at"] = elapsed
            break
        if a[elapsed] != b[elapsed]:
            reasons["worker_state_at"] = elapsed
            break
    return reasons


def compare(before, after):
    pairs, skipped = [], []
    for key in sorted(before.keys() | after.keys()):
        if key not in before or key not in after:
            skipped.append([key, "missing arm"])
            continue
        a, b = before[key], after[key]
        fields = ("map", "engine", "opponent_mode")
        setup = (
            "p1_start_xy",
            "p1_start_types",
            "p2_start_types",
            "allow_macro",
            "pass_net_econ_min",
        )
        diff = [k for k in fields if a[0][k] != b[0][k]]
        diff.extend(k for k in setup if a[2][k] != b[2][k])
        if diff or not a[2]["p1_start_xy"]:
            skipped.append([key, diff or ["unknown start"]])
            continue
        mining = [side[2].get("mining_setup") for side in (a, b)]
        if (mining[0] is None) != (mining[1] is None):
            skipped.append([key, ["different mining protocols"]])
            continue
        left, right = review(*a[1:]), review(*b[1:])
        differences = approach_difference(left, right)
        if mining[0] is not None:
            x, y = mining
            if x["errors"] or y["errors"]:
                differences["setup_errors"] = [x["errors"], y["errors"]]
            fields = sorted(k for k in x.keys() | y.keys() if x.get(k) != y.get(k))
            if fields:
                differences["mining_setup"] = fields
        del left["approach"], right["approach"]
        pairs.append(
            {
                "id": key[0],
                "seed": key[1],
                "spawn": a[2]["p1_start_xy"],
                "before": left,
                "after": right,
                "approach_differences": differences,
            }
        )
    totals = {
        arm: {
            k: sum(p[arm][k] for p in pairs)
            for k in (
                "workers",
                "alive",
                "harvesting",
                "minerals",
                "passed",
                "workers_ordered_back_to_attack",
                "workers_ordered_back_without_shields",
            )
        }
        for arm in ("before", "after")
    }
    return {
        "totals": totals,
        "skipped": skipped,
        "pairs": pairs,
        "pairs_with_approach_differences": sum(
            bool(p["approach_differences"]) for p in pairs
        ),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("--before", "--after"):
        parser.add_argument(
            flag, type=Path, nargs="+", required=True, help="arena.json files"
        )
    args = parser.parse_args()
    print(json.dumps(compare(index(args.before), index(args.after)), indent=2))
