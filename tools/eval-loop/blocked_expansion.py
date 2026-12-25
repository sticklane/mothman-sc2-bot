"""Reproduce the blocked third Hatchery from AI Arena game 5232825."""

import argparse
import json
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from assault_study import replay
from expansion_review import tracker_index
from native_match import resolve_map, run_match
from pro_advisor_drills import score
from route_stalls import compare

# Seed, game loop, relative position. Only the local siege executable sees the
# obstacle. The replay did not identify what was blocking the original order.
CASES = {
    7233541: (7100, 11, -24),
    7233542: (5300, 10, -24),
    7233543: (5200, 10, -24),
    7233544: (5280, 10, -25),
}


def wave(seed):
    tick, x, y = CASES[seed]
    return [{"tick": tick, "kind": 137, "count": 1, "ally": False, "dx": x, "dy": y}]


def capture(arena, binary, seed, path, enabled):
    result = run_match(
        binary,
        resolve_map(arena, "IncorporealAIE_v4.SC2Map"),
        "Zerg",
        seed,
        [540, 260, 900],
        "Zerg",
        4,
        17920,
        gas=True,
        expand=True,
        wait_for_support=True,
        study_from=4,
        waves=wave(seed),
        avoid_blocked_sites=enabled,
        timeout=320,
        replay=path.with_suffix(".SC2Replay"),
    )
    path.write_text(json.dumps(result))


def third(sites, checkpoints, side, until):
    """A started or completed expansion can still have no local workers."""
    halls = sorted(
        (r for r in sites if r[1] == side and r[2] == "Hatchery" and r[0] <= until),
        key=lambda r: r[0],
    )
    if len(halls) < 3:
        return None
    start, _, _, x, y, done, lost, index = halls[2]
    done = done if done is not None and done <= until else None
    first = None
    for c in checkpoints:
        t = c["tick"]
        if done is None or not done <= t <= until or (lost is not None and lost <= t):
            continue
        if any(
            tracker_index(b["base"]) == index and b["assigned"] > b["in_transit"]
            for b in c["bases"]
        ):
            first = t
            break
    return {
        "point": [x, y],
        "started": start,
        "completed": done,
        "first_local_workers": first,
    }


def motion_summary(motion):
    """Preserve matched contacts and both forecast denominators."""
    result = {"scores": motion["scores"], "contacts": motion.get("contacts", [])}
    samples = motion["samples"]
    orders = Counter(
        (r["unit"], r["order"], r["predicted_order"]) for r in samples if r["order"]
    )
    result["by_order"] = [
        {"unit": unit, "actual": actual, "predicted": predicted, "count": n}
        for (unit, actual, predicted), n in orders.most_common()
    ]
    return result


def review(seed, paths, models=None):
    pair = compare(*paths)
    runs = [json.loads(p.read_bytes()) for p in paths]
    control, trial = runs
    if (
        control["binary_sha256"] != trial["binary_sha256"]
        or control["siege"].get("avoid_blocked_sites", False) is not False
        or trial["siege"] != dict(control["siege"], avoid_blocked_sites=True)
    ):
        raise ValueError("expected one frozen binary and only site avoidance changed")
    at = min(pair["until"], 10752)
    times = set.intersection(
        *({c["tick"] for c in r["checkpoints"] if c["tick"] <= at} for r in runs)
    )
    checkpoint = max(times)
    summary = {"seed": seed, "through": at, "checkpoint": checkpoint}
    for key, r in zip(("before", "after"), runs, strict=True):
        if (
            r["seed"] != seed
            or r["siege"]["waves"] != wave(seed)
            or r["map"] != "IncorporealAIE_v4.SC2Map"
            or not r["expand"]
            or r["race"] != "Zerg"
            or r["opponent"] != "Zerg"
        ):
            raise ValueError("unexpected blocked expansion setup")
        g = replay(r)
        c = next(c for c in r["checkpoints"] if c["tick"] == checkpoint)
        orders = [
            cmd
            for f in r["study"]["frames"]
            if f["tick"] < at
            for cmd in f["commands"]
            if cmd["ability"] == 1152 and cmd["code"] == 1
        ]
        summary[key] = {
            "third": third(g["buildings"], r["checkpoints"], r["player_id"], at),
            "used": c["used"],
            "workers": c["workers"] + c["hidden_workers"],
            "army": c["army"],
            "hatchery_orders": len(orders),
            "result": r["result"],
            "end": r["end_tick"],
            "all_delayed_errors": r["stats"]["delayed_errors"],
            "failed_sites": r["stats"].get("failed_sites", []),
            "replay": r["replay_sha256"],
            "binary": r["binary_sha256"],
        }
    if models:
        construction, motion = models
        scored = score(construction, paths, motion, until=at, observed=True)
        summary["construction_weights"] = scored["weights"]
        summary["motion_weights"] = scored["motion_weights"]
        for key, game in zip(("before", "after"), scored["games"], strict=True):
            summary[key]["construction"] = {
                k: game[k] for k in ("windows", "model", "baseline")
            }
            summary[key]["motion"] = motion_summary(game["motion"])
    return summary


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output", type=Path)
    p.add_argument("--run", nargs=2, type=Path, metavar=("ARENA", "SIEGE"))
    p.add_argument(
        "--models", nargs=2, type=Path, metavar=("ADVISOR_DIR", "MOTION_WEIGHTS")
    )
    p.add_argument("--jobs", type=int, default=4)
    a = p.parse_args()
    paths = {
        seed: [a.output / f"{seed}-{name}.json" for name in ("before", "after")]
        for seed in CASES
    }
    if a.run:
        a.output.mkdir(parents=True)
        arena, binary = a.run
        with ThreadPoolExecutor(a.jobs) as pool:
            jobs = [
                pool.submit(capture, arena, binary, seed, path, enabled)
                for seed, pair in paths.items()
                for enabled, path in zip((False, True), pair, strict=True)
            ]
            for job in jobs:
                job.result()
    results = [review(seed, pair, a.models) for seed, pair in paths.items()]
    (a.output / "overview.json").write_text(json.dumps(results, indent=2) + "\n")
    for r in results:
        print(
            r["seed"],
            r["checkpoint"],
            [
                (
                    r[k]["hatchery_orders"],
                    r[k]["used"],
                    r[k]["third"],
                    r[k]["result"],
                    r[k]["end"],
                )
                for k in ("before", "after")
            ],
        )


if __name__ == "__main__":
    main()
