"""Read one parallel_practice guard arm. Times are loops since setup.

An origin is the closest hall at birth. Targets on units use that unit's
origin, not its later position. The overlap ends at the first wave's last
death. Surviving attackers may already have left the line.
"""

import argparse
import hashlib
import json
import math
from collections import Counter
from pathlib import Path

from clips import RENDERER_BUILD, _streams
from production_commands import describe, read_tracker, selected_orders

GUARDS = {"Marine", "Stalker", "Queen"}
ATTACKERS = {"Zergling", "Stalker", "Adept", "Zealot"}


def trace(row, births, deaths, orders):
    setup = row["two_base_setup"]
    if not row["two_base_valid"] or set(setup) != {"main", "natural"}:
        raise ValueError("expected a valid two-base start")
    start, end = row["start_loop"], row["end_loop"]

    def line(point):
        return min(setup, key=lambda k: math.dist(point, setup[k]["xy"]))

    origins = {tag: line(point) for tag, (_, point) in births.items()}
    # A Stalker can be either the guard or the attacker.
    guards = {tag for tag, (owner, _) in births.items() if owner == 1}
    clear = {}
    for k, data in setup.items():
        attackers = [tag for tag in births if origins[tag] == k and tag not in guards]
        if (
            len(attackers) != data["attackers"]
            or not attackers
            or sum(origins[t] == k for t in guards) != data["defenders"]
        ):
            raise ValueError(f"unexpected {k} spawns")
        last = max(deaths.get(t, end + 1) for t in attackers)
        clear[k] = last - start if last <= end else None
    stop = min([end + 1 - start] + [x for x in clear.values() if x is not None])
    local = {k: set() for k in setup}
    commands = []
    for tick, selected, event in orders:
        tags = sorted(selected & guards)
        if not tags or not start <= tick < start + stop:
            continue
        action, target = describe(event)
        data = event["m_data"]
        dest = origins.get(data.get("TargetUnit", {}).get("m_tag"))
        if "TargetPoint" in data:
            pt = data["TargetPoint"]
            dest = line([pt["x"] / 4096, pt["y"] / 4096])
        source = Counter(origins[tag] for tag in tags)
        if set(source) == {dest} and action in ("Attack", "Move"):
            local[dest].add(tick - start)
        commands.append(
            {
                "loop": tick - start,
                "tags": tags,
                "origin": source,
                "action": action,
                "target": target,
                "target_line": dest,
            }
        )
    return {
        "start_loop": start,
        "clear": clear,
        "overlap_stop_exclusive": stop,
        "first_local": {k: min(ticks, default=None) for k, ticks in local.items()},
        "simultaneous": sorted(set.intersection(*local.values())),
        "joint_orders": sum(len(c["origin"]) > 1 for c in commands),
        "orders": commands,
    }


def review(arm):
    report = arm / "arena.json"
    if not report.exists():
        report = arm / "duel.json"
    (row,) = json.loads(report.read_text())["scenarios"]
    (path,) = arm.rglob("*.SC2Replay")
    if not row["id"].startswith("sc2-def-dual-") or row["id"] not in path.name:
        raise ValueError(f"expected one matching guard replay in {arm}")
    with _streams(path) as (archive, header, protocol):
        if (
            header["m_version"]["m_baseBuild"] != RENDERER_BUILD
            or row["end_loop"] > header["m_elapsedGameLoops"]
        ):
            raise ValueError("unexpected replay build or duration")
        tracker = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        user, facts = read_tracker(tracker, 1, protocol.unit_tag)
        births, deaths = {}, {}
        for e in tracker:
            if "m_unitTagIndex" not in e:
                continue
            tag = protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
            if e["_event"].endswith("SUnitDiedEvent"):
                deaths[tag] = e["_gameloop"]
            if not e["_event"].endswith("SUnitBornEvent"):
                continue
            owner, kind = facts.unit_at(tag, row["start_loop"])
            if (owner == 1 and kind in GUARDS) or (owner == 2 and kind in ATTACKERS):
                births[tag] = (owner, (e["m_x"], e["m_y"]))
        events = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        result = trace(row, births, deaths, selected_orders(events, user, []))
    return dict(
        replay=str(path),
        sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
        scenario=row["id"],
        seed=row["duel_seed"],
        outcomes=row["two_base"],
        **result,
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("arm", type=Path, nargs="+", help="baseline or candidate directory")
    for arm in p.parse_args().arm:
        print(json.dumps(review(arm), sort_keys=True))


if __name__ == "__main__":
    main()
