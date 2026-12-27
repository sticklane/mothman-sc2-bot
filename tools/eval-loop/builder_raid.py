"""Measure synthetic Reaper pressure on the Terran expansion builder.

The guest can prioritize workers in weapon range. It does not cast grenades.
Use --reinforced to continue through ten attackers and --seed to vary starts.
"""

import argparse
import math
from collections import Counter
from functools import partial

from front_drill import checked_front, run_cases

MAP = "TorchesAIE_v4.SC2Map"
LIMIT = 5000
REINFORCED = 6800
CASES = ("first", "main", "inside", "flank", "pair", "auto")
LONG_CASES = ("first", "early", "late", "west")
HOME = (124.5, 48.5)
NATURAL = (95.5, 50.5)
REAPER = 49


def scenario(case, *, limit=LIMIT):
    if limit not in (LIMIT, REINFORCED) or case not in (
        LONG_CASES if limit == REINFORCED else CASES
    ):
        raise ValueError(f"unknown builder raid {case}")
    # Match 5239402 first shows a Reaper near (106.26, 61.67) at loop 2884.
    # The other starts test whether an escort leaves the main exposed.
    waves = [(2880, 106.25, 61.75, 2 if case == "pair" else 1)]
    if case == "main":
        waves = [(2880, 118, 39, 2)]
    if case == "inside":
        waves = [(2880, 119, 44, 2)]
    if case == "flank":
        waves.append((2960, 118, 39, 1))
    if case == "early":
        waves = [(2672, 106.25, 61.75, 1)]
    if case == "late":
        waves = [(3200, 106.25, 61.75, 1)]
    if case == "west":
        waves = [(2880, 87, 61, 1)]
    waves.extend([(3912, 103, 62, 1), (4016, 106, 61, 1)])
    if limit == REINFORCED:
        waves.extend(
            [
                (4660, 103, 62, 2),
                (4860, 106, 61, 1),
                (5416, 104, 62, 2),
                (5600, 106, 61, 2),
            ]
        )
    focus = case != "auto"
    return {
        "home": list(HOME),
        # The raid's fallback direction is independent of the host's actual expansion.
        "natural": [125.5, 43.5] if case in ("main", "inside") else list(NATURAL),
        "waves": [
            {
                "tick": tick,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
                "kind": REAPER,
                "count": count,
                "ally": False,
            }
            for tick, x, y, count in waves
        ],
        "focus": focus,
        "worker_first": focus,
    }


def check_births(born, spec, guest):
    # The debug spawn scheduled at tick t is recorded by the tracker at t + 2.
    # Pair placement and the integer tracker coordinates can shift the recorded point.
    waves = {wave["tick"] + 2: wave for wave in spec["waves"]}
    counts = Counter()
    for tick, owner, unit, x, y, *_ in born:
        if owner != guest:
            continue
        if tick not in waves and unit != "Reaper":
            continue
        wave = waves.get(tick)
        if (
            wave is None
            or unit != "Reaper"
            or math.dist((x, y), (HOME[0] + wave["dx"], HOME[1] + wave["dy"])) > 1.5
        ):
            raise ValueError("unexpected guest raid birth")
        counts[tick] += 1
    if counts != {tick: wave["count"] for tick, wave in waves.items()}:
        raise ValueError("missing or extra guest raid births")


def support_gathers(samples):
    """Count accepted support orders per worker, including grouped clicks."""
    previous = {}
    workers = set()
    assignments = repeats = 0
    for frame in samples:
        for command in frame["commands"]:
            if command["code"] != 1:
                continue
            for tag in command["tags"]:
                last = previous.pop(tag, None)
                if command["source"] != 7 or command["ability"] != 3666:
                    continue
                tick, patch = frame["tick"], command["target"]
                if last and patch == last[1] and tick - last[0] <= 8:
                    repeats += 1
                previous[tag] = tick, patch
                workers.add(tag)
                assignments += 1
    return {
        "workers_redirected": len(workers),
        "support_gather_assignments": assignments,
        "same_patch_repeats_within_8_loops": repeats,
    }


def review(path, limit, hashes, *, seed):
    case = path.stem
    spec = scenario(case, limit=limit)
    host, game, samples, evidence = checked_front(
        path,
        limit,
        hashes,
        spec,
        arena=MAP,
        seed=seed,
        race="Terran",
        guest_race="Terran",
    )
    if (
        not isinstance(host.get("support_tech"), dict)
        or host.get("wait_for_support") is not True
    ):
        raise ValueError("missing host support policy")

    side = host["player_id"]
    check_births(game["born"], spec, 3 - side)
    deaths = Counter((owner, name) for _, owner, name, *_ in game["kills"])
    naturals = [
        (done, lost)
        for born, owner, name, x, y, done, lost, *_ in game["buildings"]
        if born
        and owner == side
        and name == "CommandCenter"
        and done is not None
        and math.dist((x, y), NATURAL) <= 1
    ]
    diff = (host.get("shadow") or {}).get("first_difference") or {}
    return {
        "case": case,
        "seed": seed,
        "synthetic": True,
        "worker_first": spec["worker_first"],
        "guest_reapers": evidence["spawned"],
        "scv_deaths": deaths[side, "SCV"],
        "scvs_observed_at_end": sum(
            not enemy and kind == 45 for _, enemy, kind, *_ in samples[-1]["units"]
        ),
        "marine_deaths": deaths[side, "Marine"],
        "attacker_reaper_deaths": deaths[3 - side, "Reaper"],
        "natural_complete_tick": min((done for done, _ in naturals), default=None),
        "natural_intact": any(lost is None for _, lost in naturals),
        "collected_minerals": host["score"]["collected_minerals"],
        "collected_vespene": host["score"]["collected_vespene"],
        **support_gathers(samples),
        "charged_actions": host["stats"]["charged_events"],
        "first_difference_tick": diff.get("tick"),
    }


def main(argv=None):
    seed_options = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    seed_options.add_argument("--seed", type=int, default=789)
    seed_options.add_argument("--reinforced", action="store_true")
    args, rest = seed_options.parse_known_args(argv)
    limit = REINFORCED if args.reinforced else LIMIT
    run_cases(
        __doc__,
        partial(scenario, limit=limit),
        partial(review, seed=args.seed),
        arena=MAP,
        seed=args.seed,
        race="Terran",
        cases=LONG_CASES if args.reinforced else CASES,
        limits=(limit,),
        guest_race="Terran",
        host_support=True,
        argv=rest,
    )


if __name__ == "__main__":
    main()
