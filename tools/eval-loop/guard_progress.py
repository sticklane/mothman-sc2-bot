"""Report two-base guard progression from verified player-one captures."""

import argparse
import json
from collections import Counter
from itertools import chain, pairwise
from math import dist, gcd
from pathlib import Path

from micro_receipts import capture_games, observation
from recipient_weapons import catalogue, visible, xy

WORKERS = {45, 84, 104, 116}  # SCV, Probe, Drone, burrowed Drone
WINDOW_LOOPS = 112


def by_type(tags, kinds, names):
    return [
        {"unit_type": kind, "name": names.get(kind), "count": count}
        for kind, count in sorted(Counter(kinds[tag] for tag in tags).items())
    ]


def progress(row, frames, unit_types, structure, *, step):
    """Use release cohorts and report event times at the ending sample offset.

    A cooldown rise marks an inferred discharge. A worker hit includes an
    observed health or shield loss, or a death between observations.
    """
    frames = iter(frames)
    first = next(frames, None)
    start, end = row["start_loop"], row["end_loop"]
    if first is None or first[0] != start:
        raise ValueError("capture does not include the release observation")
    first_tick, opening = first
    if end < start:
        raise ValueError("scenario ended before release")
    centers = {
        front: tuple(site["xy"])
        for front, site in (row.get("two_base_setup") or {}).items()
        if front in ("main", "natural") and site.get("xy") is not None
    }
    fronts = list(centers) or ["all"]

    def front_of(unit):
        return (
            min(centers, key=lambda side: dist(centers[side], xy(unit.pos)))
            if centers
            else "all"
        )

    initial = {
        tag: u
        for tag, u in visible(opening).items()
        if u.alliance == 1 and not u.is_hallucination and u.health > 0
    }
    cohort = set(row.get("p1_start_tags") or initial)
    kinds = {tag: u.unit_type for tag, u in initial.items()}
    names = {kind: u.name for kind, u in unit_types.items()}
    unknown = {kinds[tag] for tag in cohort & initial.keys()} - unit_types.keys()
    if unknown:
        raise ValueError(
            f"starting unit types missing from data catalogue: {sorted(unknown)}"
        )

    workers, guards = {}, {}
    for tag in cohort & initial.keys():
        unit = initial[tag]
        if unit.unit_type in WORKERS:
            workers[tag] = front_of(unit)
        elif structure not in unit_types[unit.unit_type].attributes:
            guards[tag] = front_of(unit)

    deadline = start + WINDOW_LOOPS
    early = {front: Counter() for front in fronts}
    first_shot, first_hit, dead = {}, {}, {}
    threats, threat_kinds = {}, {}
    previous = {}
    early_alive = set()
    early_tick = start
    prior_tick = None
    for tick, obs in chain(((first_tick, opening),), frames):
        if tick > end:
            break
        if prior_tick is not None and tick <= prior_tick:
            raise ValueError("capture observations are not in increasing order")
        units = visible(obs)
        own = {tag: u for tag, u in units.items() if u.alliance == 1 and u.health > 0}
        alive = own.keys() | {p.tag for u in own.values() for p in u.passengers}
        for tag, u in units.items():
            if u.alliance == 4 and not u.is_hallucination and tag not in threats:
                threats[tag] = front_of(u)
                threat_kinds[tag] = u.unit_type
        for tag in obs.raw_data.event.dead_units:
            if tick > start and (tag in guards or tag in workers):
                dead.setdefault(tag, tick)
                if tag in workers:
                    first_hit.setdefault(workers[tag], tick - start)

        if prior_tick is not None and tick - prior_tick == step:
            for tag in own.keys() & previous.keys() & guards.keys():
                unit, last = own[tag], previous[tag]
                if (
                    unit.unit_type == last.unit_type
                    and unit.HasField("weapon_cooldown")
                    and last.HasField("weapon_cooldown")
                    and unit.weapon_cooldown > last.weapon_cooldown
                ):
                    front = guards[tag]
                    first_shot.setdefault(front, tick - start)
                    if tick <= deadline:
                        early[front][unit.unit_type] += 1
        for tag in own.keys() & previous.keys() & workers.keys():
            unit, last = own[tag], previous[tag]
            if unit.health < last.health or unit.shield < last.shield:
                first_hit.setdefault(workers[tag], tick - start)

        if tick <= deadline:
            early_tick, early_alive = tick, alive
        previous, prior_tick = own, tick

    result = {}
    for front in fronts:
        roster = {tag for tag, assigned in guards.items() if assigned == front}
        observed_dead = roster & dead.keys()
        line = (row.get("two_base") or {}).get(front, {})
        result[front] = {
            "guards_at_release": by_type(roster, kinds, names),
            "first_guard_shot_loop": first_shot.get(front),
            "early_cooldown_resets": early[front].total(),
            "early_resets_by_shooter_type": [
                {"unit_type": kind, "name": names.get(kind), "count": count}
                for kind, count in sorted(early[front].items())
            ],
            "guard_deaths_by_early_sample": by_type(
                {tag for tag in observed_dead if dead[tag] <= early_tick}, kinds, names
            ),
            "guard_deaths": by_type(observed_dead, kinds, names),
            "surviving_guards_at_early_sample": by_type(
                roster & early_alive, kinds, names
            ),
            "surviving_guards": by_type(roster & alive, kinds, names),
            "unaccounted_guards": by_type(roster - observed_dead - alive, kinds, names),
            "visible_threat_types": by_type(
                {tag for tag, assigned in threats.items() if assigned == front},
                threat_kinds,
                names,
            ),
            "first_worker_hit_loop": first_hit.get(front),
            "workers_lost": row.get("workers_lost")
            if front == "all"
            else line.get("workers_lost"),
            "mining_uptime_pct": (
                row.get("mining_uptime_pct")
                if front == "all"
                else line.get("mining_uptime_pct")
            ),
            "local_deposits": line.get("local_deposits"),
        }
    return {
        "id": row["id"],
        "start_loop": start,
        "end_loop": end,
        "last_observed_offset": prior_tick - start,
        "early_sample_offset": early_tick - start,
        "early_window_loops": WINDOW_LOOPS,
        "missing_starting_tags": sorted(cohort - initial.keys()),
        "workers_lost": row.get("workers_lost"),
        "minerals_gathered": row.get("minerals_gathered"),
        "fronts": result,
    }


def capture_progress(row, game, folder):
    from s2clientprotocol import data_pb2, sc2api_pb2

    response = sc2api_pb2.Response.FromString((folder / "data.pb").read_bytes())
    unit_types, _ = catalogue(response.data)
    ticks = game["wire_ticks"]
    step = gcd(*(later - earlier for earlier, later in pairwise(ticks)))
    frames = (
        (tick, observation(folder / f"{tick}.pb", tick))
        for tick in ticks
        if row["start_loop"] <= tick <= row["end_loop"]
    )
    result = progress(row, frames, unit_types, data_pb2.Structure, step=step)
    result["replay_sha256"] = game["sha"]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "folder", type=Path, help="arena attempt directory or parent of attempts"
    )
    args = parser.parse_args()
    attempts = (
        [args.folder]
        if (args.folder / "arena.json").is_file()
        else sorted(p.parent for p in args.folder.glob("*/arena.json"))
    )
    if not attempts:
        parser.error("no arena attempts found")
    reports = []
    for attempt in attempts:
        captures = list(capture_games(attempt))
        if not captures:
            parser.error(f"no verified replay capture in {attempt}")
        for _, row, game, folder in captures:
            reports.append(capture_progress(row, game, folder))
    print(json.dumps(reports, indent=2))


if __name__ == "__main__":
    main()
