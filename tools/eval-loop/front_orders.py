"""Reconstruct simultaneous base threats and the bot's response from player vision."""

import argparse
import json
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from clips import RENDERER_BUILD, _streams
from defense_vision import samples
from loop import digest
from production_commands import describe, read_tracker, selected_orders
from situations import WINDOW
from vision_forecast import FLYING_HALLS, HALLS, RADIUS, WORKERS, included, local

RESPONSE = 112  # First five seconds after contact.


def halls(units):
    return {
        (int(u[3]), int(u[4])): u[3:5]
        for u in units
        if not u[1] and u[7] and not u[6] and u[2] in HALLS - FLYING_HALLS
    }


def nearest(point, sites):
    near = sorted((dist(point, xy), k) for k, xy in sites.items())
    return near[0][1] if near and near[0][0] <= RADIUS else None


def visible(units, sites):
    # Shared attackers cannot establish a second front on their own.
    groups = defaultdict(set)
    for tag, enemy, name, x, y, building, _, ready, *_ in units:
        if enemy and ready and not building and included(name):
            around = [k for k, pt in sites.items() if dist(pt, (x, y)) <= RADIUS]
            if len(around) == 1:
                groups[around[0]].add(tag)
    return groups


def snapshot(mid, sha, row, prior, current, kills):
    sites = halls(current)
    groups = visible(current, sites)
    center = (row["x"], row["y"])
    if center not in groups:
        return []
    before = visible(prior, sites)
    t = row["tick"]
    losses = defaultdict(list)
    for tick, side, name, x, y, *_ in kills:
        if side == row["side"] and t < tick <= t + WINDOW and name in WORKERS:
            losses[nearest((x, y), sites)].append(tick)
    result = []
    for xy in sorted(groups):
        # Attribute overlapping observations to one base, including workers
        # and defenders. Keep each site fixed over the short lookback.
        def assigned(units, xy=xy):
            return [u for u in units if nearest(u[3:5], sites) == xy]

        now = assigned(current)
        hp, maximum = next(
            u[8:10]
            for u in now
            if u[2] in HALLS - FLYING_HALLS
            and not u[1]
            and u[7]
            and not u[6]
            and tuple(u[3:5]) == tuple(sites[xy])
        )
        result.append(
            {
                "mid": mid,
                "sha": sha,
                "side": row["side"],
                "tick": t,
                "match": row["matchup"],
                "entry": row["name"],
                "split": row["split"],
                "result": row["result"],
                "xy": list(xy),
                "prior": local(assigned(prior), sites[xy]),
                "current": local(now, sites[xy]),
                "health": hp / maximum,
                "persisted": len(groups[xy] & before[xy]),
                "lost": losses[xy],
                "hall_deaths": [
                    tick
                    for tick, side, name, x, y, *_ in kills
                    if side == row["side"]
                    and name in HALLS - FLYING_HALLS
                    and (x, y) == xy
                    and t < tick <= t + WINDOW
                ],
            }
        )
    return result


def commands(path, side, end):
    with _streams(path) as (archive, header, protocol):
        if header["m_version"]["m_baseBuild"] != RENDERER_BUILD:
            raise ValueError("unsupported command build")
        tracker = protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        )
        user, _ = read_tracker(tracker, side, protocol.unit_tag)
        events = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        for tick, tags, event in selected_orders(events, user, []):
            if tick > end:
                break
            action, _ = describe(event)
            if action in ("Attack", "Move", "Smart"):
                data = event["m_data"]
                pt = data.get("TargetPoint")
                target = data.get("TargetUnit", {}).get("m_tag")
                yield (
                    tick,
                    tags,
                    action,
                    [pt["x"] / 4096, pt["y"] / 4096] if pt else None,
                    target,
                )


def response(fronts, units, orders):
    """Count each known combat unit's first traceable destination in the response."""
    t = fronts[0]["tick"]
    sites = halls(units)
    roster = {u[0] & 0xFFFFFFFF: u for u in units}
    if len(roster) != len(units):
        raise ValueError("ambiguous low tag bits")
    moves = defaultdict(list)
    arrivals = defaultdict(dict)
    seen = set()
    for tick, tags, action, point, target in orders:
        if not t < tick <= t + RESPONSE:
            continue
        # For unit orders, infer the destination from its contact position.
        if point is None:
            if target not in roster:
                continue
            point = roster[target][3:5]
        dest = nearest(point, sites)
        for tag in sorted(tags):
            unit = roster.get(tag)
            if not unit or unit[1] or unit[5] or not unit[7] or not included(unit[2]):
                continue
            arrivals[dest].setdefault(tag, tick - t)
            if tag in seen:
                continue
            seen.add(tag)
            origin = nearest(unit[3:5], sites)
            moves[dest].append([tick - t, tag, unit[2], action, origin, target])
    for front in fronts:
        xy = tuple(front["xy"])
        front["orders"] = moves[xy]
        front["first_target"] = min(arrivals[xy].values(), default=None)
        front["targeted_units"] = len(arrivals[xy])
        front["departures"] = sum(
            m[4] == xy for dest, group in moves.items() if dest != xy for m in group
        )


def trace(task):
    path, frames = task
    orders = list(
        commands(path, frames[0][0][0]["side"], frames[-1][0][0]["tick"] + RESPONSE)
    )
    for fronts, units in frames:
        response(fronts, units, orders)
    return [f for fronts, _ in frames for f in fronts]


def collect(arena, folder, workers):
    # Sample at most once per horizon per game for each evaluation cohort.
    # A single-site contact must never suppress a later multi-site opportunity.
    groups = defaultdict(list)
    last = {}
    for sample in samples(arena, folder):
        mid, _, row, _, current, _ = sample
        fronts = snapshot(*sample)
        cohort = (mid, len(fronts) > 1)
        if not fronts or row["tick"] <= last.get(cohort, -WINDOW - 1) + WINDOW:
            continue
        last[cohort] = row["tick"]
        groups[mid].append((fronts, current if len(fronts) > 1 else None))
    singles = [
        fs[0] for frames in groups.values() for fs, units in frames if units is None
    ]
    tasks = [
        (folder / "in" / f"{mid}.SC2Replay", [(fs, u) for fs, u in frames if u])
        for mid, frames in groups.items()
        if any(u for _, u in frames)
    ]
    with ProcessPoolExecutor(workers) as pool:
        parallel = [f for game in pool.map(trace, tasks) for f in game]
    return {"single": singles, "parallel": parallel}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for k in ("arena", "folder", "output"):
        parser.add_argument(k, type=Path)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    result = collect(args.arena, args.folder, args.workers)
    with args.output.open("x") as out:
        json.dump(result, out, allow_nan=False)
    print({k: len(v) for k, v in result.items()}, digest(result))
