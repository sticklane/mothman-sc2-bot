"""Find simultaneous visible attack orders throughout every captured player view."""

import argparse
import hashlib
import json
import multiprocessing
import time
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from archive_pairs import separated
from archive_review import read, reference_keys, references, validated_frames
from drill_comparison import perspective, unit
from pair_audit import active, matchup, outcome, visible_context
from play_review import HALLS, save
from situations import STATIC


def simultaneous_orders(frames, side, mu, matchers, deaths, stop):
    """Search again on each frame, even if all the orders were seen earlier."""
    for tick, frame in frames.items():
        if tick >= stop:
            break
        orders = [{"tags": [a, b], "xy": xy} for a, b, xy in active(frame)]
        if len(orders) < 2 or len(separated(orders, 2)) < 2:
            continue
        # Use the same building filter as the tracker setup visibility check.
        nearby = {
            i: u
            for i, u in frame.items()
            if not u[5] or u[2] in STATIC or u[2] in HALLS
        }
        for order in orders:
            a, b = order["tags"]
            armies, bases = visible_context(nearby, side, order["xy"])
            row = perspective(
                {
                    "armies": armies,
                    "bases": bases,
                    "pair": [unit(frame[i][2]) for i in (a, b)],
                },
                side,
            )
            order.update(
                pair=row["pair"],
                role=row["role"],
                armies=armies,
                loss=outcome({"loop": tick, "tags": order["tags"]}, deaths, stop),
                peers={},
            )
            if mu:
                for cohort, find in matchers.items():
                    peer = find(mu, row).get("direct")
                    if peer:
                        order["peers"][cohort] = peer
        # Select separately. A central unmatched order can hide two matched flanks.
        pools = {
            "all": orders,
            "recent": [o for o in orders if "recent" in o["peers"]],
            "either": [o for o in orders if o["peers"]],
        }
        sites = {k: separated(rows, 5) for k, rows in pools.items()}
        yield tick, {k: v for k, v in sites.items() if len(v) >= 2}


def measure(frames, side, mu, matchers, deaths, stop):
    counts = Counter()
    examples = {}
    for tick, groups in simultaneous_orders(frames, side, mu, matchers, deaths, stop):
        for label, group in groups.items():
            n = len(group)
            for i in range(2, n + 1):
                counts[f"{label}_{i}"] += 1
            # One reproducible witness per maximum, selected independently of loss.
            if label not in examples or len(examples[label]["sites"]) < n:
                examples[label] = {"tick": tick, "sites": group}
    return counts, examples


def category(job, game):
    side = job["side"]
    return player_group(job["name"], game["players"][2 - side], game["result"][side - 1])


def player_group(name, opponent, result):
    if not name.lower().startswith("mothman"):
        return "other"
    if opponent.lower().startswith("mothman"):
        return "self"
    if opponent == "MicroDummy":
        return "dummy"
    return {1: "win", 2: "loss", 3: "tie"}.get(result, "unknown")


def analyze(task):
    root, job, stamp = task
    key, mid, side = job["sha"], job["mid"], job["side"]
    try:
        game = read(root / "sites" / (key + ".json.gz"))
        data = json.loads((root / "pairs" / (key + ".json")).read_text())
        capture = read(root / "vision/out" / (mid + ".json.gz"))
        frames, stop = validated_frames(job, capture, game, data)
        mu = None
        if not game["year"] and set(game["bases"]) == {"1", "2"}:
            mu = matchup(game, side)
        deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
        counts, examples = measure(frames, side, mu, MATCHERS, deaths, stop)
        return {
            "job": job,
            "stamp": stamp,
            "group": category(job, game),
            "stop": stop,
            "matchup": mu,
            "counts": counts,
            "examples": examples,
        }
    except Exception as exc:  # noqa: BLE001 - retry individual failures next pass
        return {"job": job, "error": repr(exc)[:180]}


def summarize(rows):
    views = defaultdict(Counter)
    games = defaultdict(set)
    frames = Counter()
    errors = {}
    for row in rows:
        job = row["job"]
        if "error" in row:
            errors[job["mid"]] = row["error"]
            continue
        frames.update(row["counts"])
        for label in ("total", row["group"]):
            c = views[label]
            c["views"] += 1
            c["truncated"] += row["stop"] < job["end"]
            c["comparable"] += bool(row["matchup"])
            c.update(row["counts"].keys())
        for metric in ("reviewed", *row["counts"]):
            games[metric].add(job["sha"])
    return {
        "views": views,
        "games": {k: len(s) for k, s in games.items()},
        "frames": frames,
        "errors": errors,
    }


def scan(root, out, workers):
    global MATCHERS
    queue = json.loads((root / "vision/in/queue.json").read_text())
    keys = reference_keys(root)
    revision = hashlib.sha256(json.dumps([1, keys]).encode()).hexdigest()
    cache = out / "views"
    cache.mkdir(parents=True, exist_ok=True)
    rows, todo = [], []
    failed = pending = 0
    for job in queue:
        mid = job["mid"]
        capture = root / "vision/out" / (mid + ".json.gz")
        if not capture.is_file():
            if (root / "vision/out" / (mid + ".error")).exists():
                failed += 1
            else:
                pending += 1
            continue
        site = root / "sites" / (job["sha"] + ".json.gz")
        stamp = [
            revision,
            capture.stat().st_mtime_ns,
            site.stat().st_mtime_ns if site.exists() else None,
        ]
        path = cache / (mid + ".json")
        if path.is_file():
            row = json.loads(path.read_text())
            if row["job"] == job and row.get("stamp") == stamp:
                rows.append(row)
                continue
        todo.append((root, job, stamp))

    def publish():
        summary = dict(
            summarize(rows),
            requested=len(queue),
            pending=pending,
            capture_errors=failed,
            unscored=len(queue) - pending - failed - len(rows),
            revision=revision,
            updated=time.time(),
        )
        save(out / "progress.json", json.dumps(summary, indent=2))
        print(
            len(rows), "views attempted,", len(summary["errors"]), "errors", flush=True
        )

    if todo:
        # Fork once to share the reference index across readers.
        MATCHERS = references(root, keys)
        with ProcessPoolExecutor(
            workers, mp_context=multiprocessing.get_context("fork")
        ) as pool:
            for i, row in enumerate(pool.map(analyze, todo), 1):
                save(cache / (row["job"]["mid"] + ".json"), json.dumps(row))
                rows.append(row)
                if i % 100 == 0:
                    publish()
    publish()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=3)
    parser.add_argument("--watch", type=int, default=0)
    args = parser.parse_args()
    while True:
        scan(args.archive, args.output, args.workers)
        if not args.watch:
            break
        time.sleep(args.watch)
