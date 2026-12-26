"""Measure pre-fight investment, credited trades and recovery from full replays."""

import argparse
import json
from bisect import bisect_left, bisect_right
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import WORKERS, hallucinated
from loss_sources import UNITS
from loss_tracker import tracker
from maxout_mechanics import (
    RACES,
    STARTING_HALLS,
    _tracker_data,
    clean,
    played_year,
)
from native_opening import sha256
from scorecard import ENGINES, RUSH_ENTRIES

# Operational definition by prerequisite. Do not count a Hive on its own,
# or turn an ordinary Lurker into a Hive unit until the upgrade finishes.
ADVANCED = {
    "Ultralisk",
    "BroodLord",
    "Viper",
    "Carrier",
    "Tempest",
    "Mothership",
    "Colossus",
    "Disruptor",
    "Battlecruiser",
    "Thor",
}
MODES = {
    "ThorAP": "Thor",
    "UltraliskBurrowed": "Ultralisk",
    "LurkerMPBurrowed": "LurkerMP",
}
EXCLUDED = WORKERS | {
    "Overlord",
    "OverlordTransport",
    "Overseer",
    "OverseerSiegeMode",
    "Interceptor",
}


def inventory(events):
    """Timestamp live composition changes. Keep recycled tags and modes separate."""
    units, pending, illusions = {}, set(), set()
    upgraded = {1: False, 2: False}
    counts = {1: Counter(), 2: Counter()}
    snapshots = {1: [(0, {})], 2: [(0, {})]}
    races = {}

    def record(side, t):
        active = {
            name: n
            for name, n in counts[side].items()
            if n and (name in ADVANCED or (name == "LurkerMP" and upgraded[side]))
        }
        if active != snapshots[side][-1][1]:
            snapshots[side].append((t, active))

    for e in events:
        kind = e["_event"].split(".")[-1]
        t = e["_gameloop"] * 5 / 112
        if kind == "SUpgradeEvent" and clean(e["m_upgradeTypeName"]) in {
            "LurkerRange",
            "DiggingClaws",
        }:
            side = e["m_playerId"]
            upgraded[side] = True
            record(side, t)
        if "m_unitTagIndex" not in e:
            continue
        tag = (e["m_unitTagIndex"], e["m_unitTagRecycle"])
        if kind == "SUnitBornEvent" and hallucinated(e):
            illusions.add(tag)
        if tag in illusions:
            continue
        old_side, old = units.get(tag, (None, None))
        side = e.get("m_controlPlayerId", old_side)
        unit = clean(e["m_unitTypeName"]) if "m_unitTypeName" in e else old
        unit = MODES.get(unit, unit)
        if t == 0 and unit in STARTING_HALLS and side in counts:
            races[side] = RACES[STARTING_HALLS[unit]]
        if old_side in counts and tag not in pending:
            counts[old_side][old] -= 1
        if kind == "SUnitDiedEvent":
            units.pop(tag, None)
            pending.discard(tag)
        else:
            units[tag] = side, unit
            if kind == "SUnitInitEvent":
                pending.add(tag)
            elif kind in ("SUnitBornEvent", "SUnitDoneEvent"):
                pending.discard(tag)
            if side in counts and tag not in pending:
                counts[side][unit] += 1
        for player in {old_side, side} & counts.keys():
            if old in ADVANCED or unit in ADVANCED or "LurkerMP" in (old, unit):
                record(player, t)
    return snapshots, races


def at(snapshots, t):
    return snapshots[bisect_right(snapshots, t, key=lambda s: s[0]) - 1][1]


def battles(deaths):
    """One economy can fund many fronts. Group simultaneous casualties once."""
    groups = []
    for death in deaths:
        if death[2] not in UNITS or death[2] in EXCLUDED:
            continue
        if not groups or death[0] - groups[-1][-1][0] > 8:
            groups.append([])
        groups[-1].append(death)
    for group in groups:
        losses = Counter()
        for d in group:
            losses[1 if d[1] else 2] += UNITS[d[2]]
        if max(losses.values()) >= 1000:
            yield group, losses


def summary(row):
    t, workers, army, minerals, gas, supply, cap, _, fields = row
    return {
        "t": round(t, 3),
        "workers": workers,
        "army": army,
        "minerals": minerals,
        "gas": gas,
        "supply": supply,
        "cap": min(200, cap),
        "training": fields["training"],
        "income": fields["rate"],
    }


def perspective(stats, combat, side, tech, next_start):
    group, losses = combat
    start, end = group[0][0], group[-1][0]
    i = bisect_left(stats, start, key=lambda s: s[0])
    if not i or start - stats[i - 1][0] > 8:
        return
    before = stats[i - 1]
    if before[5] < 150 or losses[side] < max(1000, before[2] * 0.2):
        return
    own, enemy = tech[side], tech[3 - side]
    pre = at(own, before[0])
    opposing = at(enemy, before[0])

    def contact(d):
        # A direct loss or a credited kill is stronger evidence than presence.
        name = d[2] if d[1] != (side == 1) else d[3]
        return MODES.get(name, name)

    hits = sorted(
        {
            contact(d)
            for d in group
            if contact(d) in ADVANCED
            or (contact(d) == "LurkerMP" and "LurkerMP" in at(enemy, d[0] - 0.001))
        }
    )
    fought = [s for s in stats[i:] if s[0] < next_start]
    post = [s for s in fought if s[0] >= end]
    after = post[0] if post and post[0][0] - end <= 8 else None
    peak = any(s[5] >= 200 for s in stats[:i] if s[0] >= start - 60)
    row = {
        "start": round(start, 3),
        "end": round(end, 3),
        "before": summary(before),
        "after": summary(after) if after else None,
        "loss": losses[side],
        "killed": losses[3 - side],
        "lost_units": dict(Counter(d[2] for d in group if d[1] == (side == 1))),
        "killed_units": dict(Counter(d[2] for d in group if d[1] != (side == 1))),
        "advanced": pre,
        "opponent": opposing,
        "contact": hits,
        "previous_max": peak,
        "advanced_at_end": at(own, end),
        "stopped_by": "game_end" if next_start == float("inf") else "next_fight",
    }
    # A recovery interval starts at the last casualty. Never credit a pre-dip
    # sample, or treat a game ending early as a completed unsuccessful trial.
    if after:

        def delay(metric, target):
            if after[metric] >= target:
                return 0
            return next(
                (round(s[0] - end, 3) for s in post if s[metric] >= target), None
            )

        row["army_s"] = delay(2, before[2])
        if peak and after[5] < 200:
            row["remax_s"] = delay(5, 200)
        row["follow_s"] = round(post[-1][0] - end, 3)
        for seconds in (30, 60, 120):
            point = next((s for s in post if s[0] >= end + seconds), None)
            if point and point[0] < end + seconds + 8:
                row[str(seconds)] = {
                    **summary(point),
                    "advanced": at(own, point[0]),
                    "opponent": at(enemy, point[0]),
                }
    return row


def analyze(pin):
    path = Path(pin["path"])
    if sha256(path) != pin["sha"]:
        raise ValueError(f"replay digest mismatch: {path}")
    header, raw, _, players, stream = _tracker_data(path)
    events = list(stream)
    data = tracker(events, 1)
    tech, races = inventory(events)
    games, rows = [], []
    fights = list(battles(data["deaths"]))
    for side in [pin["side"]] if "side" in pin else [1, 2]:
        match = f"{races[side]}v{races[3 - side]}"
        player = players[side - 1]
        year = played_year(raw.get(5))
        if "side" in pin:
            bot = pin["cohort"]
            if (
                ENGINES.get(bot) != "rust"
                or clean(player["m_name"]) != bot
                or match != pin["matchup"]
                or side not in (1, 2)
            ):
                raise ValueError(f"ladder side mismatch: {path}")
            source = "rush" if bot in RUSH_ENTRIES else "standard"
        else:
            source = "pro" if year and year >= 2025 else "older"
        stats = data["us" if side == 1 else "them"]
        metadata = {
            "sha": pin["sha"],
            "side": side,
            "matchup": match,
            "year": year,
            "source": source,
            "build": header["m_version"]["m_baseBuild"],
            "cohort": pin["cohort"],
            "id": pin.get("id"),
            "outcome": pin.get("outcome")
            or {1: "win", 2: "loss", 3: "tie"}.get(player["m_result"]),
        }
        games.append(
            dict(
                **metadata,
                path=str(path),
                peak=max(s[5] for s in stats),
                advanced=sorted({u for _, c in tech[side] for u in c}),
            )
        )
        for i, fight in enumerate(fights):
            stop = fights[i + 1][0][0][0] if i + 1 < len(fights) else float("inf")
            row = perspective(stats, fight, side, tech, stop)
            if row:
                rows.append(dict(**metadata, **row))
    return games, rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path, help="maxout_production reference.json")
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--ladder", type=Path, nargs="+", required=True, help="pinned Rust replay JSONL"
    )
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    pins = json.loads(args.reference.read_text())
    for path in args.ladder:
        pins.extend(
            json.loads(line) for line in path.read_text().splitlines() if line.strip()
        )
    if len({p["sha"] for p in pins}) != len(pins):
        raise ValueError("duplicate replay in reference or ladder")
    args.output.mkdir(parents=True, exist_ok=True)
    with (
        ProcessPoolExecutor(args.jobs) as pool,
        (args.output / "sides.jsonl").open("w") as games,
        (args.output / "fights.jsonl").open("w") as rows,
    ):
        for batch in pool.map(analyze, pins, chunksize=4):
            for stream, entries in zip((games, rows), batch, strict=True):
                for item in entries:
                    print(json.dumps(item), file=stream)
    print(f"Scanned {len(pins)} games in {args.output}")


if __name__ == "__main__":
    main()
