"""Follow workers sent repeatedly to the same area in a paired release trial."""

import argparse
import gzip
import hashlib
import json
import math
import shutil
from collections import Counter
from pathlib import Path

from clips import WORKERS
from mine_exposure import MINING, frame_units
from observe_workers import BUILD
from pair_vision import visible
from trial_redirects import LOCAL_RADIUS, REPEAT_RADIUS, repeated_destinations
from worker_redirects import LOOKBACK, WINDOW, WORKER_GROUP_SIZE
from worker_routes import HALLS


def ticks(tick):
    # The last frame precedes the endpoint. The tracker handles death on it.
    return range(tick - 1, tick + WINDOW, 4)


def jobs(report):
    rows = report["pairs"]
    for mid, game in enumerate(repeated_destinations(rows)["games"]):
        if not game["visits"]:
            continue
        arm = game["arm"]
        source = rows[mid // 2][arm]
        if source["base_build"] != BUILD:
            raise ValueError("unsupported replay build")
        yield (
            {
                "mid": mid,
                "fixture": game["fixture"],
                "arm": arm,
                "sha": source["sha"],
                "side": source["side"],
                "capture_forces": True,
                "capture_pairs": True,
                "sample_ticks": sorted(
                    {t for v in game["visits"] for t in ticks(v["tick"])}
                ),
            },
            Path(source["replay"]),
            game,
        )


def stage(folder, report):
    dest = folder / "in"
    dest.mkdir(parents=True)
    (folder / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    games = []
    for job, replay, _ in jobs(report):
        data = replay.read_bytes()
        if hashlib.sha256(data).hexdigest() != job["sha"]:
            raise ValueError(f"replay changed at {replay}")
        games.append(job)
        (dest / f"{job['mid']}.SC2Replay").write_bytes(data)
    (dest / "contacts.json").write_text(json.dumps({"games": games}))
    print(
        len(games),
        "replays",
        sum(len(g["sample_ticks"]) for g in games),
        "observations",
    )


def worker(units, tag):
    w = units.get(tag)
    return w if w and not w[1] and w[2] in WORKERS else None


def sight(units, xy):
    """The nearest enemy under team vision. This does not imply weapon range."""
    enemy = min(
        (
            (math.dist(xy, u[3:5]), tag, u[2])
            for tag, u in units.items()
            if u[1] and visible(u)
        ),
        default=None,
    )
    if enemy and enemy[0] <= LOCAL_RADIUS:
        return {"distance": round(enemy[0], 2), "tag": enemy[1], "name": enemy[2]}
    return None


def follow(visit, frames):
    tag, target = visit["worker"], visit["target"]
    samples = ticks(visit["tick"])
    start = frames[samples[0]]
    w = worker(start, tag)
    halls = [
        u for u in start.values() if not u[1] and u[2] in HALLS and not u[6] and u[7]
    ]
    around = sum(
        not u[1] and u[2] in WORKERS and math.dist(target, u[3:5]) <= REPEAT_RADIUS
        for u in start.values()
    )
    before = {
        "worker_xy": w[3:5] if w else None,
        "worker_order": w[14][0][0] if w and w[14] else None,
        "enemy_at_worker": sight(start, w[3:5]) if w else None,
        "enemy_at_target": sight(start, target),
        "workers_at_target": around,
        "halls": [u[3:5] for u in halls],
    }
    arrival, contact, exit_tick = None, None, None
    first_enemy, first_damage = None, None
    previous = None
    death = visit["death"]
    for t in samples:
        if death and t >= death["tick"]:
            break
        u = worker(frames[t], tag)
        if first_enemy is None:
            enemy = sight(frames[t], target)
            if enemy:
                first_enemy = {"tick": t, **enemy}
        if u and previous and u[8] < previous[8] and first_damage is None:
            first_damage = t
        previous = u
        if not u:
            continue
        if math.dist(target, u[3:5]) > REPEAT_RADIUS:
            if arrival is not None and exit_tick is None:
                exit_tick = t
            continue
        if arrival is None:
            arrival = t
        if contact is None:
            nearby = sight(frames[t], u[3:5])
            if nearby:
                contact = {"tick": t, **nearby}
    last = worker(frames[samples[-1]], tag)
    if death:
        outcome = "lost"
    elif not last:
        outcome = "unknown"
    elif last[14] and last[14][0][0] in MINING:
        outcome = "mining_order"
    else:
        outcome = "other"
    return {
        **visit,
        "before": before,
        "first_enemy_at_target": first_enemy,
        "first_damage": first_damage,
        "first_at_target": arrival,
        "first_exit": exit_tick,
        "nearby_enemy": contact,
        "outcome": outcome,
    }


def clips(visits, frames):
    """Share one local player-view sequence per repeated group destination."""
    groups = {}
    for visit in visits:
        key = (visit["tick"], tuple(visit["target"]))
        groups.setdefault(key, set()).add(visit["worker"])
    for (tick, (x, y)), cohort in groups.items():
        samples = ticks(tick)
        sequence = []
        names = {}
        for t in [*samples[::4], samples[-1]]:
            points = []
            for tag, u in frames[t].items():
                if u[1] and not visible(u):
                    continue
                dx, dy = u[3] - x, u[4] - y
                if max(abs(dx), abs(dy)) > 16:
                    continue
                style = (
                    "enemy"
                    if u[1]
                    else "selected"
                    if tag in cohort and u[2] in WORKERS
                    else "worker"
                    if u[2] in WORKERS
                    else "base"
                    if u[2] in HALLS
                    else "ally"
                )
                key = names.setdefault((style, u[2]), len(names))
                points.append([round(10 * dx), round(10 * dy), key])
            sequence.append([t, points])
        yield {
            "tick": tick,
            "xy": [x, y],
            "cohort": sorted(cohort),
            "names": list(names),
            "frames": sequence,
        }


def review(job, game, capture):
    raw = capture["frames"]
    if (
        capture["build"] != BUILD
        or capture["game"] != job
        or [f["tick"] for f in raw] != job["sample_ticks"]
    ):
        raise ValueError(f"incorrect player capture for {job['mid']}")
    frames = {f["tick"]: frame_units(f["units"]) for f in raw}
    return {
        **game,
        "mid": job["mid"],
        "sha": job["sha"],
        "visits": [follow(v, frames) for v in game["visits"]],
        "clips": list(clips(game["visits"], frames)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--stage", action="store_true")
    args = parser.parse_args()
    raw = args.report.read_bytes()
    data = json.loads(raw)
    if (
        data["follow_up_loops"] != WINDOW
        or data["max_redirect_loops"] != LOOKBACK
        or data["min_workers"] != WORKER_GROUP_SIZE
    ):
        parser.error("incompatible movement sample")
    if args.stage:
        stage(args.folder, data)
        return
    games = []
    for job, _, game in jobs(data):
        with gzip.open(args.folder / "out" / f"{job['mid']}.json.gz") as stream:
            games.append(review(job, game, json.load(stream)))
    results = {
        "source_sha256": hashlib.sha256(raw).hexdigest(),
        "baseline": data["baseline"],
        "candidate": data["candidate"],
        "pairs": len(data["pairs"]),
        "games": games,
    }
    (args.folder / "repeated.json").write_text(json.dumps(results, allow_nan=False))
    for arm in ("baseline", "candidate"):
        sample = [g for g in games if g["arm"] == arm]
        visits = [v for g in sample for v in g["visits"]]
        print(
            arm,
            len(sample),
            "games",
            len(visits),
            "workers",
            dict(Counter(v["outcome"] for v in visits)),
        )


if __name__ == "__main__":
    main()
