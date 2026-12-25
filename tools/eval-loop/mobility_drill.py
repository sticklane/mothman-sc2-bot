"""Pair Protoss openings or full games and verify research against SC2 replays."""

import argparse
import json
import math
from concurrent.futures import ThreadPoolExecutor
from itertools import zip_longest
from pathlib import Path

from assault_study import frames, replay
from assault_study import score as losses
from native_match import run_match
from native_opening import sha256

CASES = ("t1", "t2", "t3", "p1", "z1", "z2")
CAPS = [540, 260, 900]
LONG = {
    "t4": "PersephoneAIE_v4.SC2Map",
    "t5": "TorchesAIE_v4.SC2Map",
    "t6": "IncorporealAIE_v4.SC2Map",
    "p7": "LeyLinesAIE_v3.SC2Map",
    "z8": "UltraloveAIE_v2.SC2Map",
}


def limit(key):
    return 30000 if key in LONG else 11200


def settings(key):
    opponent = {"p": "Protoss", "t": "Terran", "z": "Zerg"}[key[0]]
    arena = "PylonAIE_v4.SC2Map" if key[1] == "1" else "AcropolisAIE.SC2Map"
    return opponent, LONG.get(key, arena), 6791 + int(key[1])


def research(stats, samples, game, side):
    orders = [
        f["tick"]
        for f in samples
        for c in f["commands"]
        if c["source"] == 1 and c["ability"] == 1592 and c["code"] == 1
    ]
    completed = [t for t, p, name in game["upgrades"] if p == side and name == "Charge"]
    if (
        orders != ([] if stats.get("charge_order") is None else [stats["charge_order"]])
        or completed
        != ([] if stats.get("charge_complete") is None else [stats["charge_complete"]])
        or (completed and (not orders or completed[0] <= orders[0]))
    ):
        raise ValueError("Charge receipt, completion and replay disagree")
    return stats.get("charge_complete")


def zealot_support(trace, kills, side):
    """Count nearby friendly army at the death location about two seconds earlier."""
    counts = dict.fromkeys(("none", "1-3", "4-7", "8+", "unknown"), 0)
    for tick, player, name, x, y, *_ in kills:
        if name != "Zealot" or player != side:
            continue
        index = (tick - 44) // 4
        if index < 0 or trace[index].get("units") is None:
            counts["unknown"] += 1
            continue
        nearby = sum(
            not enemy
            and kind in (73, 74, 83)
            and hp > 0
            and math.hypot(px - x, py - y) <= 10
            for _, enemy, kind, px, py, hp, *_ in trace[index]["units"]
        )
        bucket = (
            "none"
            if not nearby
            else "1-3"
            if nearby <= 3
            else "4-7"
            if nearby <= 7
            else "8+"
        )
        counts[bucket] += 1
    return counts


def departure_delays(trace, kinds=(73, 74, 83)):
    """Flag units still near their initial position 30 seconds after a distant order."""
    origins, ordered, finished = {}, {}, set()
    delays = []
    for frame in trace:
        tick = frame["tick"]
        allies = {u[0]: u for u in frame.get("units", []) if not u[1] and u[5] > 0}
        for tag, unit in allies.items():
            if unit[2] not in kinds or tag in finished:
                continue
            origin = origins.setdefault(tag, unit[3:5])
            if math.dist(origin, unit[3:5]) > 4:
                finished.add(tag)
            elif tag in ordered and tick - ordered[tag] >= 672:
                delays.append(
                    {"tick": tick, "tag": tag, "kind": unit[2], "order": ordered[tag]}
                )
                finished.add(tag)
        for cmd in frame["commands"]:
            if cmd["code"] != 1 or cmd["queue"] or cmd["ability"] not in (16, 23):
                continue
            point = cmd.get("point")
            if not point and cmd["target"] in allies:
                point = allies[cmd["target"]][3:5]
            if not point:
                continue
            for tag in cmd["tags"]:
                if (
                    tag in origins
                    and tag in allies
                    and tag not in finished
                    and math.dist(allies[tag][3:5], point) > 8
                ):
                    ordered.setdefault(tag, tick)
    return delays


def first_crossings(trace, bases):
    """Classify each army tag once, on first reaching the enemy half."""
    home, away = (b[1:3] for b in bases)
    seen = set()
    crossings = []
    for f in trace:
        army = [
            u
            for u in f.get("units", [])
            if not u[1] and u[2] in (73, 74, 83) and u[5] > 0
        ]
        for unit in army:
            tag, xy = unit[0], unit[3:5]
            if tag in seen or math.dist(xy, home) < math.dist(xy, away):
                continue
            seen.add(tag)
            peers = {u[2] for u in army if u[0] != tag and math.dist(xy, u[3:5]) <= 10}
            group = "solo" if not peers else "same" if peers == {unit[2]} else "mixed"
            crossings.append((f["tick"], group))
    return crossings


def arrivals(events, tick):
    groups = dict.fromkeys(("solo", "same", "mixed"), 0)
    for t, group in events:
        if t <= tick:
            groups[group] += 1
    return groups


def report(match, key, binary, maps, *, cutoff=None, cohesion=False):
    enemy, name, seed = settings(key)
    stats = match["stats"]
    if (
        match["race"] != "Protoss"
        or match["opponent"] != enemy
        or match["seed"] != seed
        or match["map"] != name
        or match["map_sha256"] != sha256(maps / name)
        or match["binary_sha256"] != sha256(binary)
        or match["caps"] != CAPS
        or match["difficulty"] != 4
        or match["loop_limit"] != (cutoff or limit(key))
        or match["cohesion"] is not cohesion
        or not all(
            match[k] for k in ("expand", "gas", "wait_for_support", "support_tech")
        )
        or match["study"]["start"] != 4
        or (key not in LONG and (stats["rejected"] or stats["delayed_errors"]))
    ):
        raise ValueError(
            f"{key} has unexpected settings, binary, map or command errors"
        )
    game = replay(match)
    side = match["player_id"]
    trace = frames(match, allow_terminal=key in LONG)
    charge = research(stats, trace, game, side)
    score = match["score"]

    def value(kind):
        return sum(sum(score[kind + "_" + r].values()) for r in ("minerals", "vespene"))

    bases = [game["bases"][str(p)] for p in (side, 3 - side)]
    crossings = first_crossings(trace, bases)
    events = [
        (f["tick"], c["action"])
        for f in trace
        for c in f["commands"]
        if c["ability"] is not None
    ]
    return (
        bases,
        events,
        {
            "result": match["result"],
            "crossings": arrivals(crossings, match["end_tick"]),
            "departure_delays": departure_delays(trace),
            "army_follow_orders": sum(
                c["source"] == 2
                and c["ability"] == 16
                and bool(c["target"])
                and c["code"] == 1
                for f in trace
                for c in f["commands"]
            ),
            "cohesion": cohesion,
            "rejected": stats["rejected"],
            "delayed_errors": stats["delayed_errors"],
            "end_tick": match["end_tick"],
            "first_immortal": match["support_tech"]["first_unit"],
            "charge_order": stats.get("charge_order"),
            "charge_complete": charge,
            "expansion_orders": stats["expansion_ticks"],
            "army_near_zealot_deaths": zealot_support(trace, game["kills"], side),
            "capacity_frames": stats.get("capacity_frames"),
            "gateway_starts": [
                [t, x, y]
                for t, p, n, x, y, *_ in game["buildings"]
                if p == side and n == "Gateway"
            ],
            "probe_losses": sum(
                p == side and name == "Probe" for _, p, name, *_ in game["kills"]
            ),
            "trade": value("killed") - value("lost"),
            "collected": score["collected_minerals"] + score["collected_vespene"],
            "binary": match["binary_sha256"],
            "replay": match["replay_sha256"],
        },
        game["kills"],
        side,
        crossings,
    )


def at_tick(arm, tick):
    rows = [row for row in arm[3] if row[0] <= tick]
    own = losses(rows, arm[4])
    enemy = losses(rows, 3 - arm[4])
    return {
        "probe_losses": own["worker_losses"],
        "crossings": arrivals(arm[5], tick),
        "departure_delays": sum(d["tick"] <= tick for d in arm[2]["departure_delays"]),
        "gateways_started": sum(t <= tick for t, *_ in arm[2]["gateway_starts"]),
        "enemy_workers_lost": enemy["worker_losses"],
        "known_trade": enemy["known_value"] - own["known_value"],
        "unpriced_losses": dict(own["unpriced"] + enemy["unpriced"]),
    }


def compare(before, after):
    if before[0] != after[0]:
        raise ValueError("different starting positions")
    change = next(
        (
            min(e[0] for e in pair if e is not None)
            for pair in zip_longest(before[1], after[1])
            if pair[0] != pair[1]
        ),
        None,
    )
    tick = min(before[2]["end_tick"], after[2]["end_tick"])
    return {
        "baseline": before[2],
        "candidate": after[2],
        "first_changed_order": change,
        "trade_delta": after[2]["trade"] - before[2]["trade"]
        if before[2]["end_tick"] == after[2]["end_tick"]
        else None,
        "common_tick": tick,
        "baseline_at_tick": at_tick(before, tick),
        "candidate_at_tick": at_tick(after, tick),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--arena-dir", required=True, type=Path)
    parser.add_argument(
        "--baseline", nargs=2, type=Path, metavar=("BINARY", "REPORT_DIR")
    )
    parser.add_argument("--review", action="store_true")
    parser.add_argument(
        "--cutoff", type=int, help="Stop both arms at this earlier loop"
    )
    parser.add_argument(
        "--cohesion",
        action="store_true",
        help="Enable the existing formation controller for the candidate only",
    )
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--cases", nargs="+", choices=(*CASES, *LONG), default=CASES)
    args = parser.parse_args()
    if len(set(args.cases)) != len(args.cases):
        parser.error("duplicate case")
    if args.cutoff is not None and (
        args.cutoff <= 4
        or args.cutoff % 4
        or any(args.cutoff > limit(k) for k in args.cases)
    ):
        parser.error("cutoff must be a multiple of four above 4 within each case")
    maps = args.arena_dir.resolve() / "maps"
    out = args.output.resolve()
    binary = args.binary.resolve()
    if not args.review:
        out.mkdir(parents=True, exist_ok=False)

    def run(key):
        path = out / (key + ".json")
        enemy, name, seed = settings(key)
        if not args.review:
            h = run_match(
                binary,
                maps / name,
                "Protoss",
                seed,
                CAPS,
                enemy,
                4,
                args.cutoff or limit(key),
                cohesion=args.cohesion,
                timeout=380,
                replay=path.with_suffix(".SC2Replay"),
                gas=True,
                expand=True,
                support_tech=True,
                wait_for_support=True,
                study_from=4,
            )
            path.write_text(json.dumps(h))
        current = report(
            json.loads(path.read_bytes()),
            key,
            binary,
            maps,
            cutoff=args.cutoff,
            cohesion=args.cohesion,
        )
        if not args.baseline:
            return current[2]
        old, folder = args.baseline
        return compare(
            report(
                json.loads((folder / path.name).read_bytes()),
                key,
                old,
                maps,
                cutoff=args.cutoff,
            ),
            current,
        )

    with ThreadPoolExecutor(args.jobs) as executor:
        print(
            json.dumps(
                dict(zip(args.cases, executor.map(run, args.cases), strict=True)),
                indent=2,
            )
        )


if __name__ == "__main__":
    main()
