"""Review worker production and losses during mixed ground raids."""

import argparse
import sys
from collections import Counter
from functools import partial
from math import dist

from evacuation_drill import HOME, MAP, NORTH, SEED, SOUTH, WEST, line, mineral_jobs
from front_drill import checked_front, run_cases
from line_pressure import TURN_RAIDS
from line_pressure import scenario as line_scenario
from replay_losses import completed_hall_losses

CASES = ("side", *TURN_RAIDS)
LIMITS = (1408, 2016)
MINERAL_RADIUS = 11.5
SITES = {"main": HOME, "north": NORTH, "south": SOUTH, "west": WEST}
# Hall, worker, replay worker name, train ability, producer types.
RACES = {
    "Terran": (18, 45, "SCV", 524, (18, 130, 132)),
    "Protoss": (59, 84, "Probe", 1006, (59,)),
    "Zerg": (86, 104, "Drone", 1342, (151,)),
}


def scenario(key, race):
    raid = line_scenario(key)
    hall, worker, *_ = RACES[race]
    replacements = {18: hall, 45: worker}
    for entry in raid["front"]:
        if entry["ally"]:
            entry["kind"] = replacements[entry["kind"]]
    return raid


def site_at(point):
    site = min(SITES, key=lambda site: dist(point, SITES[site]))
    return site if dist(point, SITES[site]) <= MINERAL_RADIUS else "outside"


def threatened_trains(samples, race, raider_types):
    """Return accepted train requests with local pressure at their producers."""
    *_, train, producer_types = RACES[race]
    orders = []
    for sample in samples:
        commands = [
            c for c in sample["commands"] if c["code"] == 1 and c["ability"] == train
        ]
        if not commands:
            continue
        units = [u for u in sample.get("units", []) if u[5] > 0]
        raiders = [u for u in units if u[1] and u[2] in raider_types]
        producers = {u[0]: u for u in units if not u[1] and u[2] in producer_types}
        for command in commands:
            actors = []
            for actor in command["tags"]:
                if actor not in producers:
                    continue
                point = producers[actor][3:5]
                nearby = [
                    u[0] for u in raiders if dist(u[3:5], point) <= MINERAL_RADIUS
                ]
                if len(nearby) >= 2:
                    actors.append(
                        {"tag": actor, "site": site_at(point), "raiders": nearby}
                    )
            if actors:
                orders.append({"tick": sample["tick"], "producers": actors})
    return orders


def review(path, limit, hashes, *, race, rush):
    raid = scenario(path.stem, race)
    host, game, samples, _ = checked_front(
        path, limit, hashes, raid, arena=MAP, seed=SEED, race=race, rush=rush
    )
    hall, worker, worker_name, *_ = RACES[race]
    losses = Counter(
        site_at(row[3:5])
        for row in game["kills"]
        if row[1] == host["player_id"] and row[2] == worker_name
    )
    orders = threatened_trains(
        samples, race, {entry["kind"] for entry in raid["front"] if not entry["ally"]}
    )
    threatened = Counter(
        site for order in orders for site in {p["site"] for p in order["producers"]}
    )
    return {
        "case": path.stem,
        "race": race,
        "rush": rush,
        "limit": limit,
        "north": line(samples, NORTH, worker=worker, hall=hall),
        "south": line(samples, SOUTH, worker=worker, hall=hall),
        "minerals": host["score"]["collected_minerals"],
        "mineral_jobs": mineral_jobs(host),
        "completed_halls_lost": len(completed_hall_losses(game, host["player_id"])),
        "charged": host["stats"]["charged_events"],
        "first_change": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
        "worker_losses": losses.total(),
        "worker_losses_by_site": {site: losses[site] for site in (*SITES, "outside")},
        "threatened_train_commands": len(orders),
        "threatened_train_commands_by_site": {
            site: threatened[site] for site in (*SITES, "outside")
        },
        "threatened_train_evidence": orders,
    }


def main(argv=None):
    selector = argparse.ArgumentParser(add_help=False)
    selector.add_argument("--race", choices=tuple(RACES), default="Terran")
    selector.add_argument("--rush", action="store_true")
    args, remaining = selector.parse_known_args(sys.argv[1:] if argv is None else argv)
    run_cases(
        f"{__doc__} Choose --race Terran, Protoss or Zerg and optionally --rush.",
        partial(scenario, race=args.race),
        partial(review, race=args.race, rush=args.rush),
        arena=MAP,
        seed=SEED,
        race=args.race,
        cases=CASES,
        limits=LIMITS,
        rush=args.rush,
        argv=remaining,
    )


if __name__ == "__main__":
    main()
