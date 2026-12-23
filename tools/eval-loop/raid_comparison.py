"""Compare matched mineral-line defenses with or without continued production."""

import argparse
import json
import math
from itertools import pairwise
from pathlib import Path


def support_count(report, tick, raiders):
    raid = report["raid"]
    count = raid.get("support_commands", 0)
    orders = raid.get("support_orders", [])
    if (
        type(count) is not int
        or not isinstance(orders, list)
        or count != len(orders)
        or (report["policy"] != "assist" and count)
        or (
            report["policy"] == "assist"
            and not {"support_commands", "support_orders"} <= raid.keys()
        )
    ):
        raise ValueError("unverified support command count or trace")

    worker_key = (
        "workers_completed" if "raid_production" in report else "workers_at_start"
    )
    workers = set(raid[worker_key])
    guards = set(raid["guards_completed"])
    previous = tick
    for order in orders:
        if not isinstance(order, list) or len(order) != 5:
            raise ValueError("malformed support order")
        frame, ability, tags, target, queue = order
        if (
            type(frame) is not int
            or not previous <= frame < report["end_tick"]
            or (frame - tick) % 4
            or type(ability) is not int
            or ability not in (23, 3666)
            or not isinstance(tags, list)
            or not tags
            or any(type(tag) is not int or tag <= 0 for tag in tags)
            or len(tags) != len(set(tags))
            or not set(tags) <= workers - guards
            or type(target) is not int
            or target <= 0
            or (ability == 23 and target not in raiders)
            or (ability == 3666 and target in workers | guards | raiders)
            or queue is not False
        ):
            raise ValueError("unverified support order")
        previous = frame
    return count


def initial_samples(report):
    raid = report["raid"]
    if "samples" not in raid:
        return None
    samples = raid["samples"]
    if (
        not isinstance(samples, list)
        or len(samples) < 2
        or any(not isinstance(row, list) or len(row) != 4 for row in samples[:2])
        or [row[0] for row in samples[:2]]
        != [raid["started_tick"], raid["first_contact"]]
    ):
        raise ValueError("unverified initial raid samples")
    return samples[:2]


def tags(value):
    if (
        not isinstance(value, list)
        or any(type(tag) is not int or tag <= 0 for tag in value)
        or len(set(value)) != len(value)
    ):
        raise ValueError("malformed completed unit roster")
    return set(value)


def supply_completion(supply, earliest, latest):
    if supply is None:
        return None
    if not isinstance(supply, dict):
        raise TypeError("unverified raid supply timeline")
    accepted, observed, completed = (
        supply.get(stage) for stage in ("accepted", "observed", "completed")
    )
    for tick in (accepted, observed, completed):
        if tick is not None and (
            type(tick) is not int or not earliest <= tick <= latest
        ):
            raise ValueError("unverified raid supply timeline")
    if (observed is not None and (accepted is None or accepted > observed)) or (
        completed is not None and (observed is None or observed > completed)
    ):
        raise ValueError("nonchronological raid supply timeline")
    return completed


def production_outcomes(report):
    raid, production = report["raid"], report["raid_production"]
    army = production["army"]
    workers, guards = tags(raid["workers_completed"]), tags(raid["guards_completed"])
    initial_workers = tags(raid["workers_at_start"])
    initial_guards = tags(raid["guards_at_start"])
    new_workers, new_guards = (
        tags(production["worker_tags"]),
        tags(army["completed_tags"]),
    )
    target_workers, target_guards = production_targets(report)
    worker_orders = production["worker_orders"]
    start, end = raid["started_tick"], report["end_tick"]
    accepted, completed = army["accepted"], army["completed"]
    if (
        not initial_guards
        or target_workers != len(initial_workers) + 1
        or target_guards != army["count"]
        or len(new_guards) > target_guards
        or army["kind"] != report["first_army"]["kind"]
        or (len(new_guards) == target_guards) != (completed is not None)
        or initial_workers | new_workers != workers
        or initial_guards | new_guards != guards
        or initial_workers & new_workers
        or initial_guards & new_guards
        or workers & guards
        or type(worker_orders) is not int
        or worker_orders < len(new_workers)
        or (
            "worker_deaths" in production
            and (
                type(production["worker_deaths"]) is not int
                or production["worker_deaths"] != len(raid["worker_deaths"])
            )
        )
        or type(army["count"]) is not int
        or army["count"] < 1
        or type(army["kind"]) is not int
        or army["kind"] < 1
        or any(
            type(t) is not int or not start <= t <= end
            for t in (accepted, completed)
            if t is not None
        )
        or (new_guards and accepted is None)
        or (
            completed is not None
            and (
                accepted is None
                or accepted > completed
                or len(new_guards) < target_guards
            )
        )
    ):
        raise ValueError("unverified raid production or completed unit rosters")
    if worker_orders or "worker_receipts" in production:
        receipts = production.get("worker_receipts")
        if (
            not isinstance(receipts, list)
            or any(
                not isinstance(row, list)
                or len(row) != 2
                or type(row[0]) is not int
                or not start <= row[0] < end
                or (row[0] - start) % 4
                or type(row[1]) is not int
                or row[1] <= 0
                for row in receipts
            )
            or sum(row[1] for row in receipts) != worker_orders
        ):
            raise ValueError("unverified post-raid worker receipts")
        if any(a[0] > b[0] for a, b in pairwise(receipts)):
            raise ValueError("unordered post-raid worker receipts")
        losses = list(raid["worker_deaths"].values())
        if any(
            type(t) is not int or not start < t <= end or (t - start) % 4
            for t in losses
        ):
            raise ValueError("invalid worker casualty time")
        # An order cannot retroactively replace a worker who was still
        # alive when the command went out.
        ordered = len(initial_workers)
        for tick, count in receipts:
            ordered += count
            if ordered > target_workers + sum(death <= tick for death in losses):
                raise ValueError(
                    "worker receipts exceed demand before confirmed losses"
                )
    counts = {}
    for name, roster in (("workers", workers), ("guards", guards)):
        deaths = raid["worker_deaths" if name == "workers" else "guard_deaths"]
        unconfirmed = len(roster - set(map(int, deaths)))
        visible = raid.get(f"{name}_visible_at_end")
        if visible is not None and (
            type(visible) is not int or not 0 <= visible <= unconfirmed
        ):
            raise ValueError(f"unverified remaining {name}")
        counts[f"{name}_remaining"] = visible
    supply = production.get("supply")
    supply_completion(report["first_supply"], 0, start)
    supply_tick = supply_completion(
        supply, 0 if report.get("forecast_supply", False) else start, end
    )
    remaining = counts["workers_remaining"]
    return {
        **counts,
        "worker_shortfall": max(0, target_workers - remaining)
        if remaining is not None
        else None,
        "initial_workers_lost": len(
            initial_workers & set(map(int, raid["worker_deaths"]))
        ),
        "reinforcements_lost": len(new_guards & set(map(int, raid["guard_deaths"]))),
        "loops_to_reinforcement": completed - start if completed is not None else None,
        "loops_to_army_order_accepted": accepted - start
        if accepted is not None
        else None,
        "production_completed": (
            int(
                remaining >= target_workers
                and len(new_guards) >= target_guards
                and (supply is None or supply_tick is not None)
            )
            if remaining is not None
            else None
        ),
        "supply_production_completed": int(supply_tick is not None)
        if supply is not None
        else None,
        "post_raid_worker_orders": worker_orders,
        "new_workers_completed": len(new_workers),
        "new_guards_completed": len(new_guards),
        "army_order_accepted": int(accepted is not None),
        "army_production_completed": int(completed is not None),
    }


def production_targets(report):
    if "raid_production" not in report:
        return None
    production = report["raid_production"]
    targets = production["target_workers"], production["target_guards"]
    if any(type(n) is not int or n <= 0 for n in targets):
        raise ValueError("invalid raid production targets")
    return targets


def outcomes(report):
    raid = report["raid"]
    mining = report["mining_disruption"]
    approach = report.get("approach", False)
    clearance = raid.get("minimum_worker_clearance")
    if type(approach) is not bool or (
        approach
        and (
            type(clearance) not in (int, float)
            or not math.isfinite(clearance)
            or clearance <= 0
        )
    ):
        raise ValueError("unverified raid approach or worker clearance")
    tick = raid["started_tick"]
    seen = set(raid["raiders_seen"])
    extended = "raid_production" in report
    horizon = 1344 if extended else 448
    production = production_outcomes(report) if extended else {}
    worker_key = "workers_completed" if extended else "workers_at_start"
    support = support_count(report, tick, seen)
    if (
        report["status"] != "verified"
        or report["completed"] != tick
        or report["raid_initial"]["tick"] != tick
        or report["raid_contact"]["tick"] != tick + 4
        or report["end_tick"] != tick + horizon
        or mining["start_tick"] != tick
        or mining["end_tick"] != report["end_tick"]
        or not mining["initial_workers"]
        or sum(mining["worker_loops"].values()) != mining["initial_workers"] * horizon
        or not raid["guards_completed"]
        or raid["commands"] != len(raid["orders"])
        or raid["first_contact"] != tick + 4
        or len(seen) != raid["requested_raiders"]
        or len(seen) != report["raid_spec"][1]
        or not set(map(int, raid["known_raider_kills"])) <= seen
        or not set(map(int, raid["worker_deaths"])) <= set(raid[worker_key])
        or not set(map(int, raid["guard_deaths"])) <= set(raid["guards_completed"])
    ):
        raise ValueError("unverified raid, exposure or contact")
    return {
        **production,
        "workers_lost": len(raid["worker_deaths"]),
        "guards_lost": len(raid["guard_deaths"]),
        "raiders_confirmed_dead": len(raid["known_raider_kills"]),
        "idle_worker_loops": mining["worker_loops"]["idle"],
        "missing_worker_loops": mining["worker_loops"]["missing"],
        "dead_worker_loops": mining["worker_loops"]["confirmed_dead"],
        "collected_minerals": mining["collected_minerals_delta"],
        "net_mineral_bank_change": mining["net_mineral_bank_change"],
        "combat_commands": raid["commands"],
        "support_commands": support,
        "loops_to_first_shot": (
            raid["first_guard_shot"] - tick
            if raid["first_guard_shot"] is not None
            else None
        ),
    }


def compare(control, treatment):
    baseline, policy = control["policy"], treatment["policy"]
    if (baseline, policy) not in (
        ("passive", "defend"),
        ("passive", "assist"),
        ("defend", "assist"),
    ) or (baseline == "passive" and control["raid"]["commands"]):
        raise ValueError(
            "expected passive vs defend, passive vs assist, or defend vs assist"
        )
    approach = control.get("approach", False)
    if approach != treatment.get("approach", False):
        raise ValueError("unmatched approach")
    forecast = control.get("forecast_supply", False)
    other_forecast = treatment.get("forecast_supply", False)
    if type(forecast) is not bool or type(other_forecast) is not bool:
        raise ValueError("invalid forecast_supply mode")
    if forecast != other_forecast:
        raise ValueError("unmatched forecast_supply mode")
    map_keys = ("map", "map_sha256")
    map_metadata = {key: control[key] for key in map_keys if key in control}
    if (
        (map_metadata and set(map_metadata) != set(map_keys))
        or any(
            not isinstance(value, str) or not value for value in map_metadata.values()
        )
        or map_metadata != {key: treatment[key] for key in map_keys if key in treatment}
    ):
        raise ValueError("unmatched map identity")
    for key in (
        "binary_sha256",
        "seed",
        "caps",
        "race",
        "requested",
        "recover_workers",
        "raid_spec",
        "raid_initial",
        "raid_contact",
        "first_army",
        "first_production",
        "spawning_pool",
    ):
        if control[key] != treatment[key]:
            raise ValueError(f"unmatched {key}")
    targets = production_targets(control)
    if targets != production_targets(treatment):
        raise ValueError("unmatched raid production targets or horizon")
    if targets is not None and control["first_supply"] != treatment["first_supply"]:
        raise ValueError("unmatched first_supply")
    guard_key = "guards_at_start" if targets is not None else "guards_completed"
    for key in ("center", "workers_at_start", guard_key, "raiders_seen"):
        if control["raid"][key] != treatment["raid"][key]:
            raise ValueError(f"unmatched {key}")
    if initial_samples(control) != initial_samples(treatment):
        raise ValueError("unmatched initial raid samples")
    if control["raid"].get("minimum_worker_clearance") != treatment["raid"].get(
        "minimum_worker_clearance"
    ):
        raise ValueError("unmatched initial worker clearance")
    before, after = outcomes(control), outcomes(treatment)
    return {
        "race": treatment["race"],
        "seed": treatment["seed"],
        "attackers": treatment["raid_spec"],
        "approach": approach,
        "forecast_supply": forecast,
        **map_metadata,
        **(dict(zip(("target_workers", "target_guards"), targets)) if targets else {}),
        baseline: before,
        policy: after,
        f"{policy}_minus_{baseline}": {
            key: after[key] - value
            if value is not None and after[key] is not None
            else None
            for key, value in before.items()
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("treatment", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                compare(
                    json.loads(args.control.read_text()),
                    json.loads(args.treatment.read_text()),
                )
            )
        )
    except (ValueError, KeyError, TypeError, IndexError, OSError) as error:
        parser.error(str(error))
