"""Compare matched mineral-line defenses with or without continued production."""

import argparse
import json
import math
from collections import Counter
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
        or (report["policy"] not in ("assist", "assist-skirmish") and count)
        or (
            report["policy"] in ("assist", "assist-skirmish")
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


def worker_attack_evidence(raid, end):
    """Count a cooldown rise once per ordered worker, without assuming damage."""
    orders = raid.get("support_orders", [])
    attempts = sum(
        len(members) for _, ability, members, _, _ in orders if ability == 23
    )
    if not attempts:
        return 0, 0
    samples = raid.get("samples", [])
    if [row[0] for row in samples] != list(range(raid["started_tick"], end + 1, 4)):
        return attempts, None
    commands = {}
    for tick, ability, members, target, _ in orders:
        for tag in members:
            current = commands.setdefault(tick, {})
            if tag in current:
                raise ValueError("multiple primary orders for the same worker")
            current[tag] = target if ability == 23 else None

    rises = 0
    watching = {}
    for tick, _, _, workers in samples:
        observed = {unit[0]: unit for unit in workers}
        # Samples precede this frame's commands. First settle the last interval,
        # then start watching any attacks accepted on this frame.
        for tag, (target, previous) in list(watching.items()):
            worker = observed.get(tag)
            if worker is None:
                del watching[tag]
                continue
            if len(worker) < 7:
                return attempts, None
            cooldown, order = worker[5:7]
            if cooldown > 0 and cooldown > previous:
                rises += 1
                del watching[tag]
            elif not order or order[0] not in (23, 3674) or order[1] != target:
                del watching[tag]
            else:
                watching[tag] = (target, cooldown)
        for tag, target in commands.get(tick, {}).items():
            if target is None:
                watching.pop(tag, None)
            elif tag not in observed or len(observed[tag]) < 7:
                return attempts, None
            else:
                watching[tag] = (target, observed[tag][5])
    return attempts, rises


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


def validate_queen(report):
    queen = report["queen"]
    if not isinstance(queen, dict):
        raise TypeError("unverified initial Queen batch")
    raid, initial = report["raid"], report["raid_initial"]
    accepted, observed, completed = (
        queen[key] for key in ("accepted", "observed", "completed")
    )
    if (
        report["race"] != "Zerg"
        or report["requested"] != "Zerg"
        or "raid_production" not in report
        or type(queen["kind"]) is not int
        or queen["kind"] != 126
        or type(queen["count"]) is not int
        or queen["count"] != 1
        or any(
            type(queen[field]) is not int or queen[field] <= 0
            for field in ("minerals", "supply_halves", "producer")
        )
        or any(type(tick) is not int for tick in (accepted, observed, completed))
        or not 0 <= accepted < observed <= completed <= report["end_tick"]
    ):
        raise ValueError("unverified initial Queen batch")
    if completed > initial["tick"]:
        new = tags(queen.get("completed_tags"))
        if (
            not isinstance(report.get("raid_at"), int)
            or len(new) != 1
            or new & tags(raid["guards_at_start"])
        ):
            raise ValueError("unverified initial Queen or raid samples")
        tag = next(iter(new))
        first_seen = next(
            (
                tick
                for tick, guards, _, _ in raid.get("samples", [])
                if any(unit[0] == tag and unit[3] > 0 for unit in guards)
            ),
            None,
        )
        if (
            first_seen != completed
            or not new <= tags(raid["guards_completed"])
            or str(tag) in initial["allies"]
        ):
            raise ValueError("unverified completed Queen in raid samples")
        return new

    observed_tags = {
        tag
        for tag in tags(raid["guards_at_start"])
        if (unit := initial["allies"].get(str(tag)))
        and unit[0] == 126
        and unit[3] > 0
        and unit[6] >= 1
    }
    if len(observed_tags) != queen["count"] or (
        "completed_tags" in queen and tags(queen["completed_tags"]) != observed_tags
    ):
        raise ValueError("unverified completed Queen in initial guards")
    return observed_tags


def first_order_change(control, treatment, order_key, treatment_label):
    by_frame = []
    for report in (control, treatment):
        frames = {}
        for order in report["raid"].get(order_key, []):
            frames.setdefault(order[0], []).append(order)
        by_frame.append(frames)
    before, after = by_frame
    for tick in sorted(before.keys() | after.keys()):
        left, right = before.get(tick, []), after.get(tick, [])
        if left != right:
            return {"tick": tick, "assist": left, treatment_label: right}
    return None


def first_support_order_change(control, treatment):
    return first_order_change(control, treatment, "support_orders", "contact_assist")


def validate_guard_orders(report):
    raid = report["raid"]
    start = raid["started_tick"]
    guards = tags(raid["guards_completed"])
    orders = raid["orders"]
    if (
        not isinstance(orders, list)
        or type(raid["commands"]) is not int
        or raid["commands"] != len(orders)
    ):
        raise ValueError("unverified guard command count")
    previous = start
    for order in orders:
        if not isinstance(order, list) or len(order) != 5:
            raise ValueError("malformed guard order")
        tick, ability, members, target, queue = order
        point = (
            isinstance(target, list)
            and len(target) == 2
            and all(
                type(value) in (int, float) and math.isfinite(value) for value in target
            )
        )
        if (
            type(tick) is not int
            or not previous <= tick < report["end_tick"]
            or (tick - start) % 4
            or type(ability) is not int
            or ability <= 0
            or not members
            or not tags(members) <= guards
            or not (target is None or (type(target) is int and target > 0) or point)
            or type(queue) is not bool
        ):
            raise ValueError("unverified guard order")
        previous = tick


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


def deficit_batches(report, initial_guards, normal_army):
    extra = report.get("deficit_reinforcements", [])
    if not isinstance(extra, list):
        raise TypeError("unverified deficit reinforcement list")
    if not extra:
        return set(), 0, 0
    raid = report["raid"]
    start, end = raid["started_tick"], report["end_tick"]
    rows = report.get("shadow")
    if not isinstance(rows, list):
        raise TypeError("missing reinforcement shadow decisions")
    approvals = {}
    for row in rows:
        tick = row["tick"]
        if type(tick) is not int or tick in approvals:
            raise ValueError("ambiguous reinforcement shadow decisions")
        approvals[tick] = row

    first_seen = {}
    for tick, guards, _, _ in raid["samples"]:
        for unit in guards:
            first_seen.setdefault(unit[0], tick)
    roster = initial_guards | tags(normal_army["completed_tags"])
    additions = set()
    previous_completion = normal_army["completed"]
    accepted_count = completed_count = 0
    for batch in extra:
        if not isinstance(batch, dict):
            raise TypeError("unverified deficit reinforcement")
        if any(
            type(batch[key]) is not int or batch[key] != normal_army[key]
            for key in ("kind", "count", "minerals", "supply_halves")
        ):
            raise ValueError("inconsistent deficit reinforcement batch")
        observed, completed, accepted = (
            batch[key] for key in ("observed", "completed", "accepted")
        )
        producer = batch["producer"]
        new = tags(batch["completed_tags"])
        if (
            previous_completion is None
            or new & (roster | additions)
            or len(new) > batch["count"]
            or (len(new) == batch["count"]) != (completed is not None)
            or any(
                type(tick) is not int or not start <= tick <= end or (tick - start) % 4
                for tick in (accepted, observed, completed)
                if tick is not None
            )
            or (accepted is not None and not previous_completion <= accepted < end)
            or (observed is not None and (accepted is None or observed <= accepted))
            or (completed is not None and (observed is None or completed < observed))
            or (accepted is None and producer is not None)
            or (observed is None and new)
        ):
            raise ValueError("nonchronological deficit reinforcement or reused tags")
        if accepted is not None:
            approval = approvals.get(accepted, {})
            workers = approval.get("observed_workers")
            minimum = report.get("shadow_scope", {}).get("guard_minimum")
            larva = approval.get("larva", {})
            ally_supply, safe_supply = (
                larva.get("ally_supply"),
                larva.get("safe_supply"),
            )
            if (
                type(producer) is not int
                or producer <= 0
                or approval.get("guard_candidate") is not True
                or approval.get("requested_guard") is not True
                or (
                    minimum is not None
                    and (
                        minimum != "one mineral line of live Drones"
                        or type(workers) is not int
                        or workers < 16
                    )
                )
                or approval.get("purchase") != "army"
                or approval.get("accepted_producers") != [producer]
                or producer not in approval.get("open_producers", [])
                or not tags(approval.get("unrestricted"))
                or any(
                    type(n) not in (int, float) or not math.isfinite(n) or n < 0
                    for n in (ally_supply, safe_supply)
                )
                or ally_supply >= safe_supply
                or larva.get("early_survival_deficit") is not True
                or larva.get("proposal") != []
            ):
                raise ValueError(
                    "missing or inconsistent deficit reinforcement approval"
                )
            accepted_count += 1
        if any(
            not observed <= first_seen.get(tag, 0) <= (completed or end) for tag in new
        ):
            raise ValueError("unobserved deficit reinforcement tags")
        if completed is not None:
            if max(first_seen[tag] for tag in new) != completed:
                raise ValueError("nonchronological deficit reinforcement completion")
            completed_count += 1
        additions.update(new)
        previous_completion = completed
    return additions, accepted_count, completed_count


def check_army_receipts(report):
    production = report["raid_production"]
    batches = [production["army"], *report.get("deficit_reinforcements", [])]
    expected = [
        (batch["accepted"], [batch["producer"]])
        for batch in batches
        if batch["accepted"] is not None
    ]
    actual = [
        (row["tick"], row["accepted_producers"])
        for row in report["shadow"]
        if row.get("purchase") == "army" and row.get("accepted_producers")
    ]
    if actual != expected:
        raise ValueError("shadow army receipts disagree with serial batches")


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
    extra_guards, extra_orders, extra_completed = deficit_batches(
        report, initial_guards, army
    )
    queen_guards = (
        (validate_queen(report) - initial_guards) if "queen" in report else set()
    )
    if queen_guards & (new_guards | extra_guards):
        raise ValueError("Queen tag reused as an army completion")
    all_new_guards = new_guards | extra_guards | queen_guards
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
        or initial_guards | all_new_guards != guards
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
        "reinforcements_lost": len(
            all_new_guards & set(map(int, raid["guard_deaths"]))
        ),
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
        "new_guards_completed": len(all_new_guards),
        **(
            {
                "deficit_army_orders": extra_orders,
                "deficit_batches_completed": extra_completed,
                "deficit_guards_completed": len(extra_guards),
            }
            if "deficit_reinforcements" in report
            else {}
        ),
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


def queen_losses(report):
    """Classify by observed Queen lifetime. Only samples confirm presence."""
    if "queen" not in report:
        return {}
    raid = report["raid"]
    start, end = raid["started_tick"], report["end_tick"]
    (tag,) = validate_queen(report)
    completed = report["queen"]["completed"]
    deaths = raid["guard_deaths"]
    died = deaths.get(str(tag), deaths.get(tag, None))
    if (str(tag) in deaths or tag in deaths) and (
        type(died) is not int
        or not max(start, completed) < died <= end
        or (died - start) % 4
    ):
        raise ValueError("invalid Queen death time")
    present = {
        tick
        for tick, guards, _, _ in raid.get("samples", [])
        if any(unit[0] == tag and unit[3] > 0 for unit in guards)
    }
    if any(t < completed or (died is not None and t >= died) for t in present):
        raise ValueError("Queen samples contradict lifetime")
    losses = Counter()
    for tick in raid["worker_deaths"].values():
        if type(tick) is not int or not start < tick <= end or (tick - start) % 4:
            raise ValueError("invalid worker casualty time")
        if tick < completed:
            losses["before"] += 1
        elif died is not None and tick > died:
            losses["after"] += 1
        elif tick in (completed, died) or tick not in present:
            losses["unknown"] += 1
        else:
            losses["alive"] += 1
    return {
        "queen_death_tick": died,
        "workers_lost_before_queen": losses["before"],
        "workers_lost_with_queen_alive": losses["alive"],
        "workers_lost_after_queen_death": losses["after"],
        "workers_lost_queen_status_unknown": losses["unknown"],
    }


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
    ordered_workers, cooldown_rises = worker_attack_evidence(raid, report["end_tick"])
    worker_commands = Counter(o[1] for o in raid.get("support_orders", []))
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
        or (
            "raiders_visible_at_end" in raid
            and (
                type(raid["raiders_visible_at_end"]) is not int
                or not 0
                <= raid["raiders_visible_at_end"]
                <= len(seen) - len(raid["known_raider_kills"])
            )
        )
        or len(seen) != raid["requested_raiders"]
        or len(seen) != report["raid_spec"][1]
        or not set(map(int, raid["known_raider_kills"])) <= seen
        or not set(map(int, raid["worker_deaths"])) <= set(raid[worker_key])
        or not set(map(int, raid["guard_deaths"])) <= set(raid["guards_completed"])
    ):
        raise ValueError("unverified raid, exposure or contact")
    return {
        **production,
        **queen_losses(report),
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
        "worker_attack_commands": worker_commands[23],
        "worker_attack_assignments": ordered_workers,
        "worker_attacks_with_cooldown_rise": cooldown_rises,
        "raiders_visible_at_end": raid.get("raiders_visible_at_end"),
        "raiders_unaccounted_for": len(seen)
        - len(raid["known_raider_kills"])
        - raid["raiders_visible_at_end"]
        if "raiders_visible_at_end" in raid
        else None,
        "worker_gather_commands": worker_commands[3666],
        "loops_to_first_shot": (
            raid["first_guard_shot"] - tick
            if raid["first_guard_shot"] is not None
            else None
        ),
    }


def raid_start_mode(report):
    fixed = report.get("raid_at")
    if "raid_at" in report and (
        type(fixed) is not int
        or not 0 < fixed <= 4096
        or fixed % 4
        or fixed != report["completed"]
    ):
        raise ValueError("unverified fixed raid_at")
    return fixed


def pool_first_mode(report):
    if "pool_first" not in report:
        return False
    if report["pool_first"] is not True or "queen" not in report:
        raise ValueError("pool_first requires a Queen opening")
    return True


def check_queen_build(report, fixed):
    hatchery, pool = report["first_production"], report["spawning_pool"]
    hatch_start, pool_start, pool_complete = (
        hatchery["started"],
        pool["started"],
        pool["completed"],
    )
    if (
        hatchery["kind"] != 86
        or pool["kind"] != 89
        or any(
            type(tick) is not int for tick in (hatch_start, pool_start, pool_complete)
        )
        or not 0 <= hatch_start <= fixed
        or not 0 <= pool_start < pool_complete <= fixed
        or not (
            pool_start < hatch_start
            if pool_first_mode(report)
            else hatch_start < pool_start
        )
    ):
        raise ValueError("unverified Hatchery and Spawning Pool opening order")
    return pool_complete


def compare_queen(control, treatment):
    arms = (control, treatment)
    compare_build_order = "queen" in control
    if (
        pool_first_mode(control)
        or compare_build_order != pool_first_mode(treatment)
        or "queen" not in treatment
        or any(
            arm["race"] != "Zerg"
            or arm["requested"] != "Zerg"
            or "raid_production" not in arm
            or "deficit_reinforcements" in arm
            or arm.get("forecast_supply", False) is not False
            for arm in arms
        )
    ):
        raise ValueError(
            "expected a fixed Zerg opening versus a Queen purchase or earlier Pool without forecast or deficit"
        )
    fixed = raid_start_mode(control)
    if fixed is None or fixed != raid_start_mode(treatment):
        raise ValueError("unmatched fixed raid_at")
    for key in (
        "binary_sha256",
        "map",
        "map_sha256",
        "seed",
        "caps",
        "policy",
        "recover_workers",
        "raid_spec",
        "gap",
        "forces",
    ):
        if (
            key in ("binary_sha256", "map", "map_sha256") and not control.get(key)
        ) or control.get(key) != treatment.get(key):
            raise ValueError(f"unmatched {key}")
    if control["policy"] not in ("passive", "defend", "assist"):
        raise ValueError("unsupported Queen comparison tactics")
    for key in ("approach", "contact_assist", "model_sha256"):
        if control.get(key, False) != treatment.get(key, False):
            raise ValueError(f"unmatched {key}")
    pool_first = pool_first_mode(treatment)
    metrics = []
    for arm in arms:
        raid, initial = arm["raid"], arm["raid_initial"]
        first = arm["first_army"]
        pool_complete = check_queen_build(arm, fixed)
        accepted, observed, completed = (
            first[key] for key in ("accepted", "observed", "completed")
        )
        initial_guards = tags(raid["guards_at_start"])
        ling_tags = {
            tag
            for tag in initial_guards
            if (unit := initial["allies"].get(str(tag)))
            and unit[0] == 105
            and unit[3] > 0
            and unit[6] >= 1
        }
        if "queen" in arm and "completed_tags" not in arm["queen"]:
            raise ValueError("missing Queen completion tags")
        expected_queen = (
            validate_queen(arm) & initial_guards if "queen" in arm else set()
        )
        if (
            first["kind"] != 105
            or first["count"] != 2
            or any(type(tick) is not int for tick in (accepted, observed, completed))
            or not pool_complete <= accepted < observed <= completed <= fixed
            or (
                "queen" in arm and not pool_complete <= arm["queen"]["accepted"] < fixed
            )
            or len(ling_tags) != 2
            or ling_tags | expected_queen != initial_guards
            or (arm["policy"] == "passive" and raid["commands"])
            or (
                "queen" not in arm
                and any(unit[0] == 126 for unit in initial["allies"].values())
            )
            or arm["mining_disruption"]["initial_workers"]
            != len(tags(raid["workers_at_start"]))
        ):
            raise ValueError("unverified initial Zerg army or worker roster")
        metrics.append(
            {
                **outcomes(arm),
                "workers_at_start": len(raid["workers_at_start"]),
                "guards_at_start": len(initial_guards),
                "minerals_at_start": initial["minerals"],
                "minerals_at_end": arm["minerals"],
                "first_army_completed": completed,
                "hatchery_started": arm["first_production"]["started"],
                "hatchery_completed": arm["first_production"].get("completed"),
                "pool_completed": pool_complete,
                "queen_completed": arm.get("queen", {}).get("completed"),
            }
        )
    before, after = metrics
    left, right = (
        ("hatch_first", "pool_before_hatch")
        if compare_build_order
        else ("no_queen", "queen")
    )
    return {
        "raid_at": fixed,
        "race": "Zerg",
        "seed": treatment["seed"],
        "map": treatment["map"],
        "map_sha256": treatment["map_sha256"],
        "tactics_policy": treatment["policy"],
        "attackers": treatment["raid_spec"],
        "approach": treatment.get("approach", False),
        "queen_timing": treatment["queen"],
        "pool_first": pool_first,
        left: before,
        right: after,
        f"{right}_minus_{left}": {
            key: after[key] - value
            if value is not None and after[key] is not None
            else None
            for key, value in before.items()
        },
    }


def compare(control, treatment):
    fixed = raid_start_mode(control)
    if fixed != raid_start_mode(treatment):
        raise ValueError("unmatched raid_at mode")
    baseline, policy = control["policy"], treatment["policy"]
    deficit = "deficit_reinforcements" in treatment
    contact = "contact_assist" in treatment
    queen = "queen" in treatment
    if "contact_assist" in control or (
        contact
        and (
            treatment["contact_assist"] is not True
            or (baseline, policy) != ("assist", "assist")
            or deficit
        )
    ):
        raise ValueError(
            "contact assist requires an assist control and no deficit response"
        )
    if ("queen" in control) != queen or (
        queen and (deficit or control["queen"] != treatment["queen"])
    ):
        raise ValueError("unmatched Queen batch or mode")
    pool_first = pool_first_mode(control)
    if pool_first != pool_first_mode(treatment):
        raise ValueError("unmatched pool_first mode")
    if queen:
        for arm in (control, treatment):
            validate_queen(arm)
            if pool_first:
                check_queen_build(arm, arm["completed"])
    if "deficit_reinforcements" in control or (
        deficit
        and (
            baseline != policy
            or baseline not in ("defend", "assist")
            or any(
                r["race"] != "Zerg"
                or r["requested"] != "Zerg"
                or "raid_production" not in r
                for r in (control, treatment)
            )
        )
    ):
        raise ValueError(
            "deficit reinforcement requires a same-policy Zerg production raid"
        )
    if not (deficit or contact) and (
        (baseline, policy)
        not in (
            ("passive", "defend"),
            ("passive", "assist"),
            ("defend", "assist"),
            ("assist", "assist-skirmish"),
        )
        or (baseline == "passive" and control["raid"]["commands"])
    ):
        raise ValueError(
            "expected passive vs defend, passive vs assist, defend vs assist, or assist vs assist-skirmish"
        )
    models = control.get("model_sha256")
    if models != treatment.get("model_sha256") or (
        (deficit or (contact and models is not None))
        and (
            not isinstance(models, dict)
            or set(models) not in ({"neural", "owm"}, {"neural", "owm", "potential"})
            or any(
                not isinstance(value, str)
                or len(value) != 64
                or any(c not in "0123456789abcdef" for c in value)
                for value in models.values()
            )
            or not control.get("shadow")
            or not treatment.get("shadow")
            or control.get("shadow_scope") != treatment.get("shadow_scope")
        )
    ):
        raise ValueError("unmatched shadow models or scope")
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
    skirmish = (baseline, policy) == ("assist", "assist-skirmish")
    if skirmish:
        for key in ("gap", "forces", "fixture", "active_site", "shadow_scope"):
            if control.get(key) != treatment.get(key):
                raise ValueError(f"unmatched {key}")
        for arm in (control, treatment):
            validate_guard_orders(arm)
    before, after = outcomes(control), outcomes(treatment)
    if contact:
        baseline, policy = "assist", "contact_assist"
    if deficit:
        check_army_receipts(control)
        check_army_receipts(treatment)
        for key in (
            "deficit_army_orders",
            "deficit_batches_completed",
            "deficit_guards_completed",
        ):
            before[key] = 0
        baseline, policy = "shadow", "respond_to_deficit"
    return {
        **(
            {
                "first_support_order_change": first_support_order_change(
                    control, treatment
                )
            }
            if contact
            else {}
        ),
        **(
            {
                "first_guard_order_change": first_order_change(
                    control,
                    treatment,
                    "orders",
                    "assist-skirmish",
                )
            }
            if skirmish
            else {}
        ),
        **({"queen": treatment["queen"]} if queen else {}),
        **(
            {"tactics_policy": treatment["policy"], "model_sha256": models}
            if deficit or contact
            else {}
        ),
        "race": treatment["race"],
        "seed": treatment["seed"],
        "attackers": treatment["raid_spec"],
        "approach": approach,
        "forecast_supply": forecast,
        **({"raid_at": fixed} if fixed is not None else {}),
        **({"pool_first": True} if pool_first else {}),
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
    parser.add_argument(
        "--compare-queen",
        action="store_true",
        help="Compare buying a Queen, or compare Hatchery first against Pool first with a Queen in both openings",
    )
    parser.add_argument("control", type=Path)
    parser.add_argument("treatment", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                (compare_queen if args.compare_queen else compare)(
                    json.loads(args.control.read_text()),
                    json.loads(args.treatment.read_text()),
                )
            )
        )
    except (ValueError, KeyError, TypeError, IndexError, OSError) as error:
        parser.error(str(error))
