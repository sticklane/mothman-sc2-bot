"""Compare a real opening's player-visible mineral-line defense to passive SC2."""

import argparse
import json
import math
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

    workers = set(raid["workers_at_start"])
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
    support = support_count(report, tick, seen)
    if (
        report["status"] != "verified"
        or report["completed"] != tick
        or report["raid_initial"]["tick"] != tick
        or report["raid_contact"]["tick"] != tick + 4
        or report["end_tick"] != tick + 448
        or mining["start_tick"] != tick
        or mining["end_tick"] != report["end_tick"]
        or not mining["initial_workers"]
        or sum(mining["worker_loops"].values()) != mining["initial_workers"] * 448
        or not raid["guards_completed"]
        or raid["commands"] != len(raid["orders"])
        or raid["first_contact"] != tick + 4
        or len(seen) != raid["requested_raiders"]
        or len(seen) != report["raid_spec"][1]
        or not set(map(int, raid["known_raider_kills"])) <= seen
        or not set(map(int, raid["worker_deaths"])) <= set(raid["workers_at_start"])
        or not set(map(int, raid["guard_deaths"])) <= set(raid["guards_completed"])
    ):
        raise ValueError("unverified raid, exposure or contact")
    return {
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
    for key in ("center", "workers_at_start", "guards_completed", "raiders_seen"):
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
        **map_metadata,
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
