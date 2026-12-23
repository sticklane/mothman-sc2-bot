"""Print a scenario file for sc2-tactics-arena.py --mode duel --opponent dummy.

Run at step four with a shared duel seed and start. Compare verified opening
positions, Probe losses and mineral deliveries, including in passing defenses.
"""

import argparse
import json

# The guards from AI Arena games 5213826 and 5223703, then the corresponding
# same-supply Adept alternatives. This does not simulate production costs.
GUARDS = {
    "sz": [["stalker", 1, 3, -1], ["zealot", 1, 3, 1]],
    "aa": [["adept", 2, 3, 0]],
    "ssa": [["stalker", 2, 3, -1], ["adept", 1, 3, 1]],
    "aaa": [["adept", 3, 3, 0]],
}


def scenarios():
    for wave in (6, 8):
        for key, army in GUARDS.items():
            for battery in (True, False):
                variant = "bat" if battery else "bare"
                guards = [["probe", 18, -4, 0], ["pylon", 1, 0, 5], *army]
                if battery:
                    guards.append(["shield-battery", 1, -2, 4])
                units = " and ".join(f"{n} {name}" + ("s" if n > 1 else "") for name, n, *_ in army)
                yield {
                    "id": f"sc2-def-home-pvt-{wave}r-{key}-{variant}",
                    "our_race": "Protoss",
                    "enemy_race": "Terran",
                    "description": f"Defend 18 mining Probes against {wave} Reapers with {units}"
                    + (" and a Shield Battery." if battery else "."),
                    "tier": "econ-harass",
                    "category": "runby-defense",
                    "fast_core": False,
                    "source": "replay-review",
                    "terrain": "mineral-line-harass",
                    "scoring_mode": "mineral-defense",
                    "use_main_base": True,
                    "paired_mining": True,
                    # Let opening worker assignments expire before the raid.
                    "mining_setup_loop": 352,
                    "patterns": ["mineral-defense-uptime", "reaper-defense"],
                    "p1_units": guards,
                    "p2_units": [["reaper", wave, 11, 0]],
                    "max_loops": 560,
                }


def reload_scenarios():
    """Add two attack bearings and Marine controls to the original grid."""
    for case in scenarios():
        yield case
        army = case["p1_units"]
        if not (any(unit == "adept" for unit, *_ in army)
                and any(unit == "shield-battery" for unit, *_ in army)):
            continue
        _, count, _, _ = case["p2_units"][0]
        # Offsets are local to the resource line. Keep guards and power fixed.
        for suffix, dy in (("cw", -6), ("ccw", 6)):
            yield dict(case, id=f"{case['id']}-{suffix}", p2_units=[["reaper", count, 9, dy]])
        # Match the two-Adept defense against six and three against eight.
        if (count, sum(n for unit, n, *_ in army if unit == "adept")) in ((6, 2), (8, 3)):
            yield dict(
                case,
                id=case["id"].replace(f"{count}r-", f"{count}m-"),
                description=case["description"].replace("Reapers", "Marines"),
                patterns=["mineral-defense-uptime"],
                p2_units=[["marine", count, 11, 0]],
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reload", action="store_true", help="include flanks and Marine controls")
    rows = reload_scenarios() if parser.parse_args().reload else scenarios()
    print(json.dumps({"schema_version": 3, "scenarios": list(rows)}, indent=2))
