"""Measure explicit early worker defense orders in cached pro replay streams."""

import argparse
import gzip
import json
import sqlite3
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from itertools import takewhile
from math import dist
from pathlib import Path

from choice_contacts import decode
from interactions import form
from pair_events import tag
from replay_commands import COMMAND, expand_commands, record_player

WORKERS = {"Drone", "Probe", "SCV"}
MAIN = {"Hatchery", "Nexus", "CommandCenter"}
TPS = 22.4
EARLY = round(120 * TPS)
NEARBY = round(2 * TPS)
RESPONSE = round(5 * TPS)
OUTCOME = round(10 * TPS)


def snapshot(event):
    point = (event.get("m_data", {}).get("TargetUnit") or {}).get("m_snapshotPoint")
    return (point["x"] / 4096, point["y"] / 4096) if point else None


def decode_opening(tracker, events, build):
    users = {}
    for event in tracker:
        if event["_event"].endswith(".SPlayerSetupEvent"):
            record_player(users, event)
    orders = decode(tracker, events, build)
    if orders is None:
        return None
    commands = (
        event
        for event in expand_commands(events)
        if event["_event"] == COMMAND
        and (event.get("_userid") or {}).get("m_userId") in users
    )
    return [
        (tick, side, group, kind, target, point or snapshot(event))
        for (tick, side, group, kind, target, point), event in zip(
            orders, commands, strict=True
        )
    ]


def name(units, tag_id, side, tick):
    row = units.get(tag_id)
    if row and row[0] == side and row[1] <= tick and (row[5] is None or tick < row[5]):
        return form(row, tick)
    return None


def report_response(commands, units, minerals, game_end, index, intruder):
    tick, side, _, _, victim, point = commands[index]
    workers = set()
    first_counter = first_other = None
    missing_counter = missing_context = 0
    victim_moves = []
    counter_orders = []
    point_attacks = []
    mineral_returns = {}
    for at, owner, group, kind, target, destination in commands[index + 1 :]:
        if at > tick + OUTCOME:
            break
        if owner == side:
            continue
        if (
            kind == "mineral"
            and target in minerals
            and dist(minerals[target], point) <= 8
        ):
            for worker in workers.intersection(group):
                mineral_returns.setdefault(worker, at - tick)
        if at > tick + RESPONSE:
            continue
        if kind == "target" and target == intruder:
            if not group:
                missing_counter += 1
                continue
            selected = {k for k in group if name(units, k, owner, at) in WORKERS}
            if selected:
                workers.update(selected)
                counter_orders.append([at - tick, sorted(selected)])
                if first_counter is None:
                    first_counter = at - tick
            if first_other is None and any(
                name(units, k, owner, at) not in WORKERS | {None} for k in group
            ):
                first_other = at - tick
        elif kind == "attack" and destination and dist(destination, point) <= 6:
            if not group:
                missing_context += 1
            selected = [k for k in group if name(units, k, owner, at) in WORKERS]
            if selected:
                point_attacks.append([at - tick, sorted(selected)])
        elif (
            kind in {"move", "mineral"}
            and destination
            and dist(destination, point) >= 3
        ):
            if victim in group and (kind == "move" or target in minerals):
                victim_moves.append([at - tick, kind])
            elif not group and dist(destination, point) <= 8:
                missing_context += 1
    if first_counter is not None:
        status = "counter_order"
    elif missing_counter:
        status = "unresolved_counter_selection"
    elif first_other is not None:
        status = "nonworker_counter_order"
    elif victim_moves:
        status = "victim_redirect_order"
    elif point_attacks:
        status = "worker_attack_move_order_nearby"
    elif missing_context:
        status = "unresolved_nearby_selection"
    elif game_end < tick + RESPONSE:
        status = "truncated"
    else:
        status = "no_observed_direct_counter_order"
    return {
        "response": status,
        "worker_tags": sorted(workers),
        "worker_counter_loop": first_counter,
        "worker_counter_orders": counter_orders,
        "worker_attack_move_orders": point_attacks,
        "worker_local_mineral_return_orders": sorted(mineral_returns.items()),
        "victim_countered": victim in workers,
        "nonworker_counter_loop": first_other,
        "victim_redirect_orders": victim_moves,
        "unknown_counter_orders": missing_counter,
        "unknown_nearby_orders": missing_context,
    }


def study(data, commands, mineral_points, game_end):
    units = {int(k): row for k, row in data["units"].items()}
    mains = {
        row[0]: (row[3] + 0.5, row[4] + 0.5)
        for row in units.values()
        if row[1] == 0 and row[2] in MAIN
    }
    excluded = Counter()
    rows = []
    if set(mains) != {1, 2}:
        excluded["missing_main_replays"] += 1
        return rows, excluded
    patches = {
        side: [point for point in mineral_points.values() if dist(point, main) <= 12]
        for side, main in mains.items()
    }
    seen_defenders = set()
    last_worker_orders = {}
    for index, (tick, side, group, kind, victim, point) in enumerate(commands):
        for actor in group:
            if name(units, actor, side, tick) in WORKERS:
                last_worker_orders[actor] = (tick, kind, victim)
        defender = 3 - side
        victim_kind = name(units, victim, defender, tick)
        if kind != "target" or tick > EARLY or victim_kind not in WORKERS:
            continue
        excluded["early_worker_target_orders"] += 1
        if point is None or not patches[defender]:
            excluded["unknown_target_position_or_minerals"] += 1
            continue
        if (
            dist(point, mains[defender]) > 12
            or min(dist(point, patch) for patch in patches[defender]) > 4
        ):
            excluded["away_from_starting_minerals"] += 1
            continue
        if not group:
            excluded["unknown_attacker_selection"] += 1
            continue
        if len(group) != 1:
            excluded["multiple_selected_attackers"] += 1
            continue
        intruder = group[0]
        attacker_kind = name(units, intruder, side, tick)
        if attacker_kind not in WORKERS:
            excluded["nonworker_or_unknown_attacker"] += 1
            continue
        if defender in seen_defenders:
            excluded["repeat_defender_order"] += 1
            continue
        nearby = [
            other_group
            for at, owner, other_group, action, _, goal in commands
            if abs(at - tick) <= NEARBY
            and owner == side
            and action in {"target", "attack"}
            and goal
            and dist(goal, point) <= 8
        ]
        if any(set(other_group) - {intruder} for other_group in nearby):
            excluded["other_ordered_attacker_nearby"] += 1
            continue
        if any(not other_group for other_group in nearby):
            excluded["unknown_nearby_attacker_selection"] += 1
            continue
        seen_defenders.add(defender)
        previous = last_worker_orders.get(victim)
        kills = [
            [at - tick, killer, dead]
            for at, event, _, killer, dead, *_ in data["events"]
            if event == "kill"
            and tick <= at <= tick + OUTCOME
            and (killer == intruder or dead in {intruder, victim})
        ]
        rows.append(
            {
                "tick": tick,
                "attacker_side": side,
                "intruder": intruder,
                "victim": victim,
                "attacker_kind": attacker_kind,
                "victim_kind": victim_kind,
                "point": point,
                "victim_last_resolved_order": previous,
                "victim_mining_order": bool(previous and previous[1] == "mineral"),
                **report_response(
                    commands, units, mineral_points, game_end, index, intruder
                ),
                "tracker_kills": kills,
                "outcome_truncated": game_end < tick + OUTCOME,
            }
        )
    return rows, excluded


def parse(task):
    command_file, pair_dir, metadata = task
    digest = command_file.stem
    pair = pair_dir / f"{digest}.json"
    if not pair.is_file() or metadata is None:
        return [], Counter({"missing_replay_metadata": 1})
    data = json.loads(pair.read_bytes())
    with gzip.open(command_file) as stream:
        tracker, events = json.load(stream)
    commands = decode_opening(
        tracker,
        list(takewhile(lambda e: e["_gameloop"] <= EARLY + OUTCOME, events)),
        data["build"],
    )
    if commands is None:
        return [], Counter({"unknown_protocol_replays": 1})
    map_name, duration, split, sides = metadata
    minerals = {
        tag(event): (event["m_x"] + 0.5, event["m_y"] + 0.5)
        for event in tracker
        if "MineralField" in event.get("m_unitTypeName", "") and event["_gameloop"] == 0
    }
    rows, counts = study(data, commands, minerals, duration)
    counts["replays_analyzed"] += 1
    return [
        dict(row, digest=digest, map=map_name, split=split, sides=sides) for row in rows
    ], counts


def extract(runtime, output, jobs):
    metadata = {}
    database = runtime / "play/decisions/decisions.sqlite"
    with closing(
        sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True)
    ) as conn:
        for sha, arena, duration, split, side, name_, matchup, result in conn.execute(
            "select sha,map,duration,split,side,name,matchup,result from games join sides using(sha) "
            "where source='pro' and error='' order by sha,side"
        ):
            entry = metadata.setdefault(sha, (arena, duration, split, {}))
            entry[3][side] = {"name": name_, "matchup": matchup, "result": result}
    root = runtime / "checks"
    events = sorted((root / "route-0722/events").glob("*.gz"))
    pairs = root / "archive-2028/pairs"
    counts = Counter({"cached_replays": len(events)})
    contacts = []
    with ProcessPoolExecutor(jobs) as pool:
        tasks = ((path, pairs, metadata.get(path.stem)) for path in events)
        for rows, exclusions in pool.map(parse, tasks, chunksize=2):
            contacts.extend(rows)
            counts.update(exclusions)
    output.parent.mkdir(exist_ok=True, parents=True)
    output.write_text(
        json.dumps({"counts": counts, "contacts": contacts}, indent=2) + "\n"
    )
    print(counts)
    print(Counter((row["response"], len(row["worker_tags"])) for row in contacts))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--jobs", type=int, default=6)
    arguments = parser.parse_args()
    extract(arguments.runtime, arguments.output, arguments.jobs)
