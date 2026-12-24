"""Pair Protoss openings or full games and verify research against SC2 replays."""

import argparse
import json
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


def report(match, key, binary, maps):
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
        or match["loop_limit"] != limit(key)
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
            "rejected": stats["rejected"],
            "delayed_errors": stats["delayed_errors"],
            "end_tick": match["end_tick"],
            "first_immortal": match["support_tech"]["first_unit"],
            "charge_order": stats.get("charge_order"),
            "charge_complete": charge,
            "expansion_orders": stats["expansion_ticks"],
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
    )


def at_tick(arm, tick):
    rows = [row for row in arm[3] if row[0] <= tick]
    own = losses(rows, arm[4])
    enemy = losses(rows, 3 - arm[4])
    return {
        "probe_losses": own["worker_losses"],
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
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--cases", nargs="+", choices=(*CASES, *LONG), default=CASES)
    args = parser.parse_args()
    if len(set(args.cases)) != len(args.cases):
        parser.error("duplicate case")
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
                limit(key),
                timeout=380,
                replay=path.with_suffix(".SC2Replay"),
                gas=True,
                expand=True,
                support_tech=True,
                wait_for_support=True,
                study_from=4,
            )
            path.write_text(json.dumps(h))
        current = report(json.loads(path.read_bytes()), key, binary, maps)
        if not args.baseline:
            return current[2]
        old, folder = args.baseline
        return compare(
            report(json.loads((folder / path.name).read_bytes()), key, old, maps),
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
