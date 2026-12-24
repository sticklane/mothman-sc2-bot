"""Paired late gas and defense drills. Seeds identify the inspiring ladder games."""

import argparse
import json
from itertools import zip_longest
from pathlib import Path
from statistics import mean

from assault_study import replay, score
from breakoff_review import SETTINGS
from native_match import resolve_map, run_match
from native_opening import sha256
from play_review import parse

# Offsets are relative to the initial town hall. Each group arrives on one tick.
CASES = {
    5229413: (
        "LeyLinesAIE_v3",
        "Terran",
        "Zerg",
        False,
        10560,
        [(105, 10, 6, -29), (110, 3, -5, 2)],
    ),
    5230256: (
        "UltraloveAIE_v2",
        "Protoss",
        "Terran",
        False,
        10960,
        [(48, 6, 22, -4), (51, 2, 22, -4)],
    ),
    5230724: (
        "TorchesAIE_v4",
        "Zerg",
        "Terran",
        False,
        10480,
        [(48, 6, -6, 0), (48, 4, -25, -2)],
    ),
    5231300: ("PylonAIE_v4", "Zerg", "Protoss", True, 11520, [(74, 4, -22, -2)]),
}


def trial(arena, binary, folder, seed):
    level, race, opponent, rush, tick, groups = CASES[seed]
    waves = [
        {"tick": tick, "kind": kind, "count": n, "dx": x, "dy": y, "ally": False}
        for kind, n, x, y in groups
    ]
    level = resolve_map(arena, level + ".SC2Map")
    path = folder / f"{seed}.json"
    if path.is_file():
        m = json.loads(path.read_bytes())
    else:
        folder.mkdir(parents=True, exist_ok=True)
        m = run_match(
            binary,
            level,
            race,
            seed,
            [540, 260, 900],
            opponent,
            3,
            14784,
            timeout=250,
            gas=True,
            expand=True,
            rush_goal=rush,
            support_tech=race != "Zerg",
            wait_for_support=not rush,
            waves=waves,
            study_from=2600,
            replay=path.with_suffix(".SC2Replay"),
        )
        path.write_text(json.dumps(m))
    if (
        m["binary_sha256"] != sha256(binary)
        or m["map_sha256"] != sha256(level)
        or m["seed"] != seed
        or m["race"] != race
        or m["opponent"] != opponent
        or m["siege"]["waves"] != waves
        or m["loop_limit"] != 14784
        or m["difficulty"] != 3
        or not m["gas"]
        or not m["expand"]
        or m["caps"] != [540, 260, 900]
        or bool(m.get("rush_goal")) != rush
        or ("support_tech" in m) != (race != "Zerg")
        or bool(m.get("wait_for_support")) == rush
        or m["study"]["start"] != 2600
    ):
        raise ValueError(f"Stale settings in {path}")
    return m


def tracker(match):
    stats = {}

    def record(e):
        if (
            e["_event"].endswith("SPlayerStatsEvent")
            and e["m_playerId"] == match["player_id"]
        ):
            s = e["m_stats"]
            stats[e["_gameloop"]] = {
                "used": s["m_scoreValueFoodUsed"] / 4096,
                "cap": s["m_scoreValueFoodMade"] / 4096,
                "workers": s["m_scoreValueWorkersActiveCount"],
                "army": s["m_scoreValueMineralsUsedCurrentArmy"]
                + s["m_scoreValueVespeneUsedCurrentArmy"],
                "minerals": s["m_scoreValueMineralsCurrent"],
                "gas": s["m_scoreValueVespeneCurrent"],
            }

    parse(Path(match["replay_path"]), on_tracker_event=record)
    return stats


def orders(match):
    for frame in match["study"]["frames"]:
        for command in frame["commands"]:
            if command["code"] == 1 and command["ability"] is not None:
                yield {**command, "tick": frame["tick"]}


def spending(samples):
    capped = [s for s in samples if s["used"] >= s["cap"] and s["cap"] < 200]
    return {
        "samples": len(samples),
        "capped": len(capped),
        "mean_minerals": mean(s["minerals"] for s in samples),
        "mean_army": mean(s["army"] for s in samples),
    }


def compare(before, after):
    if before["binary_sha256"] == after["binary_sha256"] or any(
        before.get(k) != after.get(k)
        for k in (*SETTINGS, "siege", "wait_for_support", "rush_goal")
    ):
        raise ValueError("Expected different binaries under matching conditions")
    games = [replay(m) for m in (before, after)]
    if any(games[0][k] != games[1][k] for k in ("map", "patch", "bases", "build")):
        raise ValueError("Unmatched replay starts")
    left, right = map(tracker, (before, after))
    attack = before["siege"]["waves"][0]["tick"]
    ticks = left.keys() & right.keys()
    t0 = max(t for t in ticks if t < attack)
    t1 = max(t for t in ticks if t > attack and t <= min(g["end"] for g in games))

    # Fix the observation window independently of how early the treatment acts.
    shared = sorted(t for t in ticks if attack - 2688 <= t <= t1)
    changed = next(
        ((a, b) for a, b in zip_longest(orders(before), orders(after)) if a != b),
        None,
    )

    def result(m, g, stats):
        lost = score([k for k in g["kills"] if k[0] <= t1], m["player_id"])
        return {
            "spending": spending([stats[t] for t in shared]),
            "before": stats[t0],
            "after": stats[t1],
            "workers_lost_through_sample": lost["worker_losses"],
            "end": g["end"],
            "result": m["result"],
            "peak_gas_workers": m["stats"]["peak_gas_workers"],
            "rejected": m["stats"]["rejected"],
            "delayed_errors": m["stats"]["delayed_errors"],
        }

    return {
        "seed": before["seed"],
        "ticks": [t0, t1],
        "first_changed_commands": changed,
        "spending_ticks": shared,
        "baseline": result(before, games[0], left),
        "candidate": result(after, games[1], right),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    p.add_argument("--seed", type=int, choices=CASES)
    args = p.parse_args()
    for seed in [args.seed] if args.seed else CASES:
        a, b = [
            trial(args.arena, getattr(args, k), args.output / k, seed)
            for k in ("baseline", "candidate")
        ]
        print(json.dumps(compare(a, b)), flush=True)


if __name__ == "__main__":
    main()
