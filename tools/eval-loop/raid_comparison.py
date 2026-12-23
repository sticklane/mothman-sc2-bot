"""Compare a real opening's player-visible mineral-line defense to passive SC2."""

import argparse
import json
from pathlib import Path


def outcomes(report):
    raid = report["raid"]
    mining = report["mining_disruption"]
    tick = raid["started_tick"]
    seen = set(raid["raiders_seen"])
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
        "loops_to_first_shot": (
            raid["first_guard_shot"] - tick
            if raid["first_guard_shot"] is not None
            else None
        ),
    }


def compare(passive, defend):
    if (
        passive["policy"] != "passive"
        or defend["policy"] != "defend"
        or passive["raid"]["commands"]
    ):
        raise ValueError("expected a passive control followed by defense")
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
        if passive[key] != defend[key]:
            raise ValueError(f"unmatched {key}")
    for key in ("center", "workers_at_start", "guards_completed", "raiders_seen"):
        if passive["raid"][key] != defend["raid"][key]:
            raise ValueError(f"unmatched {key}")
    before, after = outcomes(passive), outcomes(defend)
    return {
        "race": defend["race"],
        "seed": defend["seed"],
        "attackers": defend["raid_spec"],
        "passive": before,
        "defend": after,
        "defend_minus_passive": {
            key: after[key] - value
            if value is not None and after[key] is not None
            else None
            for key, value in before.items()
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("passive", type=Path)
    parser.add_argument("defend", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                compare(
                    json.loads(args.passive.read_text()),
                    json.loads(args.defend.read_text()),
                )
            )
        )
    except (ValueError, KeyError, TypeError, IndexError, OSError) as error:
        parser.error(str(error))
