"""Print a scenario file for sc2-tactics-arena.py --mode duel --opponent dummy.

Run at step four with a shared duel seed and start. Compare verified opening
positions, Probe losses and mineral deliveries, including in passing defenses.
"""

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


if __name__ == "__main__":
    print(json.dumps({"schema_version": 3, "scenarios": list(scenarios())}, indent=2))
