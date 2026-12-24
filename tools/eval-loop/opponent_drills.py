"""Generate matched economy and combat tests for drill_league.py."""

import argparse
import json
from copy import deepcopy
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "arena-scenarios.json"
RAID = "sc2-runby-ro15-zvp-speedling-runby-probes"
TRANSFER = "sc2-runby-ro16-zvt-speedling-runby-scvs"
CHARGE_Z = "sc2-runby-ro21-pvz-chargelot-runby-drones"
CHARGE_T = "sc2-runby-ro22-pvt-chargelot-runby-scvs"
RUSH = "sc2-reg-r16-pvp-full-lifecycle-vs-15-kiting-probes"
DEFENSE = "sc2-def-rd13-tvz-speedling-runby-defense"
LING = "sc2-econ-e04-6ling-runby-mineral-defense"


def catalog(source=SOURCE):
    rows = {row["id"]: row for row in json.loads(source.read_bytes())["scenarios"]}
    cases = [rows[k] for k in (RAID, TRANSFER, RUSH, DEFENSE, LING)]
    parents = {}

    def vary(parent, key, description):
        row = deepcopy(rows[parent])
        row.update(id=key, source="local-opponent-review", description=description)
        cases.append(row)
        parents[key] = parent
        return row

    light = vary(
        RAID, "raidlight", "10 Speedlings face a lone Zealot beside 16 miners."
    )
    light["p2_units"] = light["p2_units"][:2]
    heavy = vary(
        RAID, "raidheavy", "Add a second Zealot to the Zealot and Stalker screen."
    )
    heavy["p2_units"][1][1] = 2
    wide = vary(
        RAID,
        "raidwide",
        "Offset the Speedling approach by five tiles along the mineral line.",
    )
    wide["p1_units"][0][3] = 5.0
    # A second building lets the raid continue after a town hall kill.
    for parent, key, building, change in (
        (RAID, "secondp", "pylon", "Raid the guarded Probe line"),
        (TRANSFER, "secondt", "supply-depot", "Raid the guarded SCV line"),
        (RAID, "screen", "pylon", "Face a second Zealot"),
        (TRANSFER, "marines", "supply-depot", "Face a fourth Marine"),
        (RAID, "flanking", "pylon", "Flank the Probe line"),
        (TRANSFER, "detour", "supply-depot", "Flank the SCV line"),
        (
            CHARGE_Z,
            "chargez",
            "evolution-chamber",
            "Send Charge Zealots against Queens and Zerglings",
        ),
        (CHARGE_T, "charget", "supply-depot", "Send Charge Zealots against Marines"),
    ):
        row = vary(
            parent,
            key,
            change + ". Track worker kills, income and town hall survival together.",
        )
        row.update(
            fixed_runby_window=True,
            max_loops=960 if key in ("secondp", "secondt") else 672,
        )
        if key in ("screen", "marines"):
            row["p2_units"][1][1] += 1
        if key in ("flanking", "detour"):
            row["p1_units"][0][3] = 5.0
        row["p2_units"].append([building, 1, 1.5, 10.5])
    for key, count, minerals in (
        ("soloscout", 1, 100),
        ("smallraid", 4, 100),
        ("holdbudget", 8, 100),
        ("holdshort", 8, 75),
    ):
        attackers = "one attacking Probe" if count == 1 else f"{count} attacking Probes"
        row = vary(
            RUSH,
            key,
            f"Defend against {attackers} with a powered Gateway and {minerals} minerals.",
        )
        row["p2_units"][0][1] = count
        row["p1_minerals"] = minerals
        if count >= 4:
            row["measure_recovery"] = True
        else:
            # A lone attacker uses ordinary combat orders and already runs to time.
            row["p2_worker_micro"] = "brawl"

    for key, macro in (("gatefixed", False), ("rushgate", True)):
        choice = "Enable reinforcements" if macro else "Block reinforcements"
        row = vary(
            LING,
            key,
            f"{choice} while a Zealot defends mining against six Speedlings at a funded Gateway.",
        )
        row.update(
            allow_macro=macro,
            use_main_base=True,
            p1_minerals=100,
            p1_starter_buildings=deepcopy(rows[RUSH]["p1_starter_buildings"]),
        )
    late = vary(
        DEFENSE,
        "latehellions",
        "Start both Hellions farther from the Speedlings. Can Marines protect mining until help arrives?",
    )
    late["p1_units"][1][3] += 9.0
    # ZvZ2, seed 5229046. Isolate the support distance from the size of
    # the defense. Both groups are controllable from the first observation.
    for key, roaches, hydras in (("edge", 3, 2), ("mass", 5, 4), ("nest", 7, 6)):
        for form, x in (("line", -5.0), ("rear", -19.0)):
            cases.append(
                {
                    "id": f"sc2-real-zvz-waves-{key}{form}",
                    "our_race": "Zerg",
                    "enemy_race": "Zerg",
                    "description": (
                        "ZvZ2 waves. Support four Roaches against Roach and Hydralisk fire."
                    ),
                    "p1_units": [["roach", 4, -5.0, 0.0], ["zergling", 27, x, 2.5]],
                    "p2_units": [
                        ["roach", roaches, 4.0, 0.0],
                        ["hydralisk", hydras, 6.5, 0.0],
                    ],
                    "max_loops": 896,
                    "tier": "canonical",
                    "category": "kiting-concave",
                    "fast_core": False,
                }
            )
        transfer = deepcopy(cases[-1])
        transfer.update(
            id=f"sc2-real-pvz-waves-pro{key}rear",
            our_race="Protoss",
            p1_units=[["stalker", 4, -5.0, 0.0], ["zealot", 7, -19.0, 2.5]],
            description="Can melee join the first ranged fight?",
        )
        cases.append(transfer)
    # Some controllers use the worker line as a retreat destination. Keep
    # the arena site selector identical in the workerless comparison.
    seed_groups = {}
    for original in list(cases):
        if not original["id"].startswith("sc2-real-zvz-waves-") or not original[
            "id"
        ].endswith("line"):
            continue
        for home in (True, False):
            row = deepcopy(original)
            key = original["id"].removesuffix("line") + ("home" if home else "bare")
            row.update(
                id=key,
                home_workers=home,
                fights=[
                    {
                        "source": {"drill_id": original["id"]},
                        "p1_units": row.pop("p1_units"),
                        "p2_units": row.pop("p2_units"),
                    }
                ],
            )
            cases.append(row)
            parents[key] = original["id"]
            seed_groups[key] = original["id"]
            if home and "edge" not in key:
                for suffix, wings in (
                    ("front", [[27, -2.5, 0.0]]),
                    ("stack", [[27, -7.5, 0.0]]),
                    ("split", [[13, -5.0, -4.0], [14, -5.0, 4.0]]),
                ):
                    variant = deepcopy(row)
                    name = key.removesuffix("home") + suffix
                    variant["id"] = name
                    variant["description"] = {
                        "front": "Can Zerglings screen the Roaches without outrunning them?",
                        "stack": "Can Zerglings starting behind the Roaches reach the front?",
                        "split": "Can two Zergling groups close from opposite flanks?",
                    }[suffix]
                    variant["fights"][0]["p1_units"][1:] = [
                        ["zergling", *part] for part in wings
                    ]
                    cases.append(variant)
                    parents[name] = key
                    seed_groups[name] = original["id"]
    return {
        "schema_version": 3,
        "parents": parents,
        "seed_groups": seed_groups,
        "scenarios": cases,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.write_text(json.dumps(catalog(), indent=2) + "\n")
