"""Replay-derived worker mineral walking during the Probe defense from 5238463."""

import json
from collections import Counter

import probe_defense
from assault_study import frames, replay
from front_drill import run_cases
from worker_rush_economy import measure

# Two Drones first appear at 1622 and 1649. Round their mineral and attack
# commands up to the next sampled loop. Each cycle ends at the named Gateway
# or at the closest visible replacement target to its location.
CYCLES = {
    1620: [(2016, 2028), (2040, 2052), (2064, 2076), (2088, 2100)],
    1648: [(2028, 2044), (2056, 2068), (2080, 2092)],
}
CASES = (
    "shared",
    "nearest",
    "mineral-walk",
    "mineral-walk-nearest",
    "contact",
    "mineral-walk-contact",
)
# Recorded attacker positions at the first Gather exchange. This pair
# reconstructs the contact directly when the defender clears the earlier wave.
CONTACT = {1620: (2008, 123.89, 156.41), 1648: (2020, 123.83, 156.39)}


def scenario(case):
    control = {"mineral-walk": "shared", "mineral-walk-nearest": "nearest"}
    contact = case in ("contact", "mineral-walk-contact")
    raid = probe_defense.scenario("nearest" if contact else control.get(case, case))
    if contact:
        x, y = raid["home"]
        for wave in raid["front"]:
            if wave["tick"] in CONTACT:
                tick, px, py = CONTACT[wave["tick"]]
                wave.update(tick=tick, dx=round(px - x, 2), dy=round(py - y, 2))
    if case in control or case == "mineral-walk-contact":
        raid["worker_walk"] = [
            {
                "spawn": CONTACT[spawn][0] if contact else spawn,
                "mineral": [131.0, 159.5],
                "approach": [124.5, 154.5],
                "cycles": [list(pair) for pair in cycles],
            }
            for spawn, cycles in CYCLES.items()
        ]
    return raid


def review(path, limit, hashes):
    result = probe_defense.review(path, limit, hashes, scenario_builder=scenario)
    match = json.loads(path.read_bytes())
    host = match["host"]
    raid = match["guest"]["raid"]
    orders = {
        (tick + 4, actor): (ability, target)
        for tick, _, actor, ability, target in raid.get("worker_walk_orders", [])
    }
    started = Counter(ability for ability, _ in orders.values())
    observed = Counter()
    moved = Counter()
    for tick, actor, ability, target, distance in raid.get("worker_walk_observed", []):
        issued, expected = orders[tick, actor]
        equivalent = (1, 1183, 3666) if issued == 3666 else (23, 3674)
        if target == expected and ability in equivalent:
            observed[issued] += 1
            if distance > 0:
                moved[issued] += 1
    return result | {
        "rush_economy": measure(host, replay(host), frames(host), scenario(path.stem)),
        "gather_orders": started[3666],
        "gather_observed": observed[3666],
        "gather_moved": moved[3666],
        "resumed_attacks": started[23],
        "resumed_attacks_observed": observed[23],
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        cases=CASES,
        limits=[4032, 4480],
        **probe_defense.SETTINGS,
    )
