"""Follow the miners present when a visible aircraft approaches their line."""

import argparse
import json
import math
import time
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from archive_review import read, validated_frames
from clips import WORKERS
from line_support import STEP, WINDOW, near, worker_state
from pair_audit import active
from pair_vision import visible
from play_review import FLYING_HALLS, HALLS, save

# A screening radius is not weapon range. Include only types that can attack
# ground units. An Oracle may not have energy and a Liberator must deploy.
AIR = {
    "Banshee",
    "Battlecruiser",
    "Liberator",
    "LiberatorAG",
    "Oracle",
    "VoidRay",
    "Carrier",
    "Tempest",
    "Mothership",
    "Mutalisk",
    "BroodLord",
}
GROUND_HALLS = HALLS - FLYING_HALLS


def bases(frame):
    return [
        u
        for u in frame.values()
        if not u[1] and u[2] in GROUND_HALLS and u[7] and not u[6]
    ]


def closest(worker, halls):
    return min(
        (h for h in halls if near(worker, h)),
        key=lambda h: (math.dist(worker[3:5], h[3:5]), h[0]),
        default=None,
    )


def follow(frames, tick, stop, hall, miners, deaths):
    """Keep missing workers and incomplete intervals separate from losses."""
    end = tick + WINDOW
    if end > stop or end not in frames:
        return None
    peak = idle_samples = 0
    ever_idle = set()
    for t in range(tick, end, STEP):
        idle = {
            i for i, tag in miners.items() if worker_state(frames[t], i, tag) == "idle"
        }
        ever_idle.update(idle)
        idle_samples += len(idle)
        peak = max(peak, len(idle))
    frame = frames[end]
    halls = bases(frame)
    states = Counter()
    for i, tag in miners.items():
        state = worker_state(frame, i, tag)
        if tick < deaths.get(i, -1) <= end:
            state = "lost"
        elif state == "mining":
            base = closest(frame[i], halls)
            if base is None:
                state = "mining_away"
            elif base[0] == hall[0]:
                state = "mining_here"
            else:
                state = "mining_elsewhere"
        states[state] += 1
    return {
        "end": end,
        "hall_lost": tick < deaths.get(hall[0] & 0xFFFFFFFF, -1) <= end,
        "idle_samples": idle_samples,
        "ever_idle": len(ever_idle),
        "peak_idle": peak,
        "workers": states,
    }


def intercept(frames, tick, pairs, stop):
    """Follow the original flyers while visible around the contacted miners."""
    start = frames[tick]
    origins = {tag: start[worker & 0xFFFFFFFF] for _, tag, worker, _ in pairs}
    first = None
    samples = 0
    for t in range(tick, min(stop, tick + WINDOW), STEP):
        frame = frames[t]
        for tag, origin in list(origins.items()):
            u = frame.get(tag & 0xFFFFFFFF)
            if not (visible(u) and u[0] == tag and u[1] and u[6] and near(u, origin)):
                del origins[tag]
        if not origins:
            break
        samples += 1
        if first is not None:
            continue
        for actor, target, _ in active(frame):
            a, b = frame[actor], frame[target]
            if b[0] in origins and a[14][0][1] == b[0]:
                first = {
                    "tick": t,
                    "actor": a[0],
                    "type": a[2],
                    "target": b[0],
                }
                break
    return {"samples": samples, "first": first}


def contacts(frames, deaths, stop):
    """Track arrivals and group moves separately. A response can come much later."""
    last = {}
    moved = {}
    for tick, frame in frames.items():
        if tick >= stop:
            break
        before = frames.get(tick - STEP)
        if before is None:
            continue
        air = [
            u
            for u in frame.values()
            if u[1] and u[6] and u[7] and u[2] in AIR and visible(u)
        ]
        if not air:
            continue
        halls = bases(frame)
        miners = defaultdict(dict)
        for i, w in frame.items():
            if w[1] or w[2] not in WORKERS:
                continue
            if worker_state(before, i, w[0]) != "mining":
                continue
            h = closest(w, halls)
            if h:
                miners[h[0]][i] = w[0]
        for h in halls:
            tag = h[0]
            local = miners[tag]
            if not local:
                continue
            pairs = []
            for enemy in air:
                distance, i = min(
                    (math.dist(enemy[3:5], frame[i][3:5]), i) for i in local
                )
                if near(enemy, frame[i]):
                    pairs.append([enemy[2], enemy[0], local[i], distance])
            if not pairs:
                continue
            previous = last.get(tag)
            last[tag] = tick
            groups = {}
            if previous is None or tick - previous > WINDOW:
                groups["arrival"] = local
            leaving = {
                i: full
                for i, full in local.items()
                if frame[i][14] and frame[i][14][0][0] == 16
            }
            if len(leaving) >= 2 and tick >= moved.get(tag, -WINDOW) + WINDOW:
                groups["move"] = leaving
                moved[tag] = tick
            for kind, workers in groups.items():
                event = {
                    "kind": kind,
                    "tick": tick,
                    "hall": tag,
                    "xy": h[3:5],
                    "pairs": pairs,
                    "prior_miners": len(local),
                    "miners": list(workers.values()),
                    "outcome": follow(frames, tick, stop, h, workers, deaths),
                }
                if kind == "arrival":
                    event["intercept"] = intercept(frames, tick, pairs, stop)
                yield event


def analyze(task):
    root, job = task
    key, mid = job["sha"], job["mid"]
    try:
        game = read(root / "sites" / (key + ".json.gz"))
        data = json.loads((root / "pairs" / (key + ".json")).read_text())
        capture = read(root / "vision/out" / (mid + ".json.gz"))
        frames, stop = validated_frames(job, capture, game, data)
        deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
        return {
            "job": job,
            "players": game["players"],
            "result": game["result"][job["side"] - 1],
            "stop": stop,
            "events": list(contacts(frames, deaths, stop)),
        }
    except (OSError, EOFError, ValueError, KeyError, IndexError, TypeError) as exc:
        return {"job": job, "error": repr(exc)[:200]}


def add_event(group, event):
    group["events"] += 1
    outcome = event["outcome"]
    if outcome is None:
        group["short"] += 1
        return
    workers = outcome["workers"]
    group["complete"] += 1
    group["miners"] += len(event["miners"])
    group.update(workers)
    group["idle_samples"] += outcome["idle_samples"]
    group["ever_idle"] += outcome["ever_idle"]
    group["hall_lost"] += outcome["hall_lost"]
    if not outcome["hall_lost"] and not workers.get("lost"):
        group["no_recorded_loss"] += 1
        group["idle_without_loss"] += bool(workers.get("idle"))


def summarize(rows):
    totals = Counter()
    groups = defaultdict(Counter)
    breakdown = defaultdict(Counter)
    arrivals = defaultdict(Counter)
    arrival_games = defaultdict(set)
    by_order = defaultdict(lambda: defaultdict(Counter))
    games = defaultdict(set)
    for row in rows:
        if "error" in row:
            totals["errors"] += 1
            continue
        totals["views"] += 1
        totals["with_contact"] += bool(row["events"])
        totals["truncated"] += row["stop"] < row["job"]["end"]
        for e in row["events"]:
            add_event(groups[e["kind"]], e)
            if not e["outcome"]:
                continue
            job = row["job"]
            opponent = row["players"][2 - job["side"]]
            if not job["name"].lower().startswith("mothman"):
                labels = ["other"]
            elif opponent.lower().startswith("mothman"):
                labels = ["self"]
            elif opponent == "MicroDummy":
                labels = ["dummy"]
            else:
                result = {1: "win", 2: "loss", 3: "tie"}.get(row["result"], "unknown")
                aircraft = "+".join(sorted({pair[0] for pair in e["pairs"]}))
                labels = ["external", "external_" + result, "external_" + aircraft]
            if e["kind"] == "arrival":
                first = e["intercept"]["first"]
                if first is None:
                    timing = "no_target_seen"
                elif first["tick"] == e["tick"]:
                    timing = "at_contact"
                else:
                    timing = "later"
                for label in labels:
                    group = arrivals[label]
                    group[timing] += 1
                    group["single_sample"] += e["intercept"]["samples"] == 1
                    add_event(group, e)
                    add_event(by_order[label][timing], e)
                    arrival_games[label, timing].add(job["sha"])
                    arrival_games[label, None].add(job["sha"])
                continue
            for label in labels:
                add_event(breakdown[label], e)
                games[label].add(job["sha"])
    for label, keys in games.items():
        breakdown[label]["games"] = len(keys)
    for (label, timing), keys in arrival_games.items():
        group = arrivals[label] if timing is None else by_order[label][timing]
        group["games"] = len(keys)
    return dict(
        totals,
        groups=groups,
        completed_moves=breakdown,
        arrivals=arrivals,
        by_order=by_order,
    )


def scan(root, out, workers):
    queue = json.loads((root / "vision/in/queue.json").read_text())
    cache = out / "views"
    cache.mkdir(parents=True, exist_ok=True)
    available = {p.name.split(".")[0] for p in (root / "vision/out").glob("*.json.gz")}
    rows, todo = [], []
    for job in queue:
        if job["mid"] not in available:
            continue
        path = cache / (job["mid"] + ".json")
        if path.exists():
            row = json.loads(path.read_text())
            if row["job"] == job and all(
                e["kind"] != "arrival" or "intercept" in e for e in row["events"]
            ):
                rows.append(row)
                continue
        todo.append((root, job))

    def publish():
        summary = dict(
            summarize(rows),
            requested=len(queue),
            available=len(available),
            updated=time.time(),
        )
        save(out / "progress.json", json.dumps(summary, indent=2))
        print({k: v for k, v in summary.items() if isinstance(v, int)}, flush=True)

    if todo:
        with ProcessPoolExecutor(workers) as pool:
            for i, row in enumerate(pool.map(analyze, todo), 1):
                rows.append(row)
                if "error" not in row:
                    save(cache / (row["job"]["mid"] + ".json"), json.dumps(row))
                if i % 100 == 0:
                    publish()
    save(
        out / "events.jsonl",
        "".join(
            json.dumps(row) + "\n"
            for row in rows
            if row.get("events") or "error" in row
        ),
    )
    publish()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--watch", type=int, default=0)
    args = parser.parse_args()
    while True:
        scan(args.archive, args.output, args.workers)
        if not args.watch:
            break
        time.sleep(args.watch)
