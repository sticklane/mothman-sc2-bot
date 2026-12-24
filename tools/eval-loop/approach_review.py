"""Audit strategic attack moves near recently seen defenders in SC2 study logs."""

import argparse
import csv
import json
import math
from collections import Counter
from pathlib import Path


def ground_combatants(path):
    from s2clientprotocol import sc2api_pb2 as sc

    data = sc.Response.FromString(path.read_bytes()).data
    return {
        unit.unit_id: unit.name
        for unit in data.units
        if unit.unit_id not in (45, 84, 104)
        and unit.movement_speed > 0
        and any(w.type in (1, 3) for w in unit.weapons)
    }


def approaches(frames, kinds, *, memory=64, horizon=224, radius=14.5, minimum=3):
    """Count the first qualifying approach per actor in each outcome window."""
    if min(memory, horizon, radius, minimum) <= 0:
        raise ValueError("windows, radius and minimum must be positive")
    by_tick = {f["tick"]: f for f in frames}
    if list(by_tick) != sorted(by_tick) or len(by_tick) != len(frames):
        raise ValueError("expected strictly increasing observation loops")
    seen = {}
    available = {}
    for f in frames:
        if "units" not in f:
            continue
        tick = f["tick"]
        cells = dict(f.get("enemy_cells", []))
        if any(u[1] and u[0] not in cells for u in f["units"]):
            raise ValueError("missing enemy visibility cells")
        allies = {}
        seen = {tag: r for tag, r in seen.items() if tick - r[0] <= memory}
        for tag, enemy, kind, x, y, hp, *_ in f["units"]:
            if not enemy:
                allies[tag] = (kind, (x, y), hp)
            elif cells[tag] == 2:
                if kind in kinds and hp > 0:
                    seen[tag] = (tick, (x, y))
                else:
                    seen.pop(tag, None)
        if len(seen) < minimum:
            continue
        for cmd in f["commands"]:
            if (
                cmd["source"] != 2
                or cmd["code"] != 1
                or cmd["ability"] != 23
                or not cmd.get("point")
                or cmd.get("queue")
            ):
                continue
            for tag in cmd["tags"]:
                if tag not in allies or tick < available.get(tag, 0):
                    continue
                kind, point, hp = allies[tag]
                if kind not in kinds or hp <= 0:
                    continue
                goal = cmd["point"]
                distance = math.dist(point, goal)
                contacts = {
                    enemy: tick - t
                    for enemy, (t, pos) in seen.items()
                    if math.dist(point, pos) <= radius
                    and math.dist(pos, goal) < distance
                }
                if len(contacts) < minimum:
                    continue
                current = sum(age == 0 for age in contacts.values())
                end = by_tick.get(tick + horizon)
                outcome = "unknown"
                if end is not None and "units" in end:
                    present = any(
                        v[0] == tag and not v[1] and v[5] > 0 for v in end["units"]
                    )
                    outcome = "present" if present else "absent"
                yield {
                    "tick": tick,
                    "actor": tag,
                    "unit": kinds[kind],
                    "hp": hp,
                    "x": point[0],
                    "y": point[1],
                    "goal_x": goal[0],
                    "goal_y": goal[1],
                    "group": len(cmd["tags"]),
                    "visible": current,
                    "recent": len(contacts) - current,
                    "youngest": min(contacts.values()),
                    "oldest": max(contacts.values()),
                    "visibility": "current"
                    if current == len(contacts)
                    else "mixed"
                    if current
                    else "lost",
                    "end": tick + horizon,
                    "outcome": outcome,
                }
                available[tag] = tick + horizon


def casualties(path, digest):
    from battery_review import tracker_identity
    from native_opening import sha256
    from play_review import parse

    if sha256(path) != digest:
        raise ValueError(f"replay hash mismatch for {path}")
    deaths = {}

    def record(event):
        if event["_event"].endswith(".SUnitDiedEvent"):
            deaths[tracker_identity(event)] = event["_gameloop"]

    parse(path, on_tracker_event=record)
    return deaths


def outcome(row, deaths):
    # The API adds a generation prefix above the tracker's index and recycle bits.
    died = deaths.get(row["actor"] & 0xFFFFFFFF)
    if row["outcome"] == "unknown":
        return "truncated"
    if died is not None and row["tick"] < died <= row["end"]:
        if row["outcome"] == "present":
            raise ValueError("dead actor present at horizon")
        return "dead"
    return "alive" if row["outcome"] == "present" else "unresolved"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("data", type=Path, help="data.pb from the same game build")
    p.add_argument("output", type=Path)
    p.add_argument("captures", nargs="+", type=Path)
    p.add_argument("--memory", type=int, default=64)
    p.add_argument("--horizon", type=int, default=224)
    p.add_argument("--minimum", type=int, default=3)
    p.add_argument("--radius", type=float, default=14.5)
    args = p.parse_args()
    kinds = ground_combatants(args.data)
    rows = []
    replays = set()
    for path in args.captures:
        h = json.loads(path.read_bytes())
        digest = h["replay_sha256"]
        if not digest or digest in replays:
            p.error(f"missing or duplicate replay digest in {path}")
        replays.add(digest)
        deaths = casualties(path.with_suffix(".SC2Replay"), digest)
        for row in approaches(
            h["study"]["frames"],
            kinds,
            memory=args.memory,
            horizon=args.horizon,
            radius=args.radius,
            minimum=args.minimum,
        ):
            rows.append(
                {
                    "file": str(path),
                    "matchup": h["race"][0] + "v" + h["opponent"][0],
                    "seed": h["seed"],
                    "replay": digest,
                    "result": outcome(row, deaths),
                    **row,
                }
            )
    with args.output.open("w", newline="") as file:
        if rows:
            writer = csv.DictWriter(file, fieldnames=rows[0])
            writer.writeheader()
            writer.writerows(rows)
    print(len(replays), "replays", len(rows), "approaches")
    print(Counter((r["visibility"], r["result"]) for r in rows))


if __name__ == "__main__":
    main()
