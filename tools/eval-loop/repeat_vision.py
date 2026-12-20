"""Follow workers sent repeatedly to the same area in a paired release trial."""

import argparse
import gzip
import hashlib
import json
import math
import shutil
import subprocess
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from clips import WORKERS
from freeze import index
from loop import digest
from mine_exposure import MINING, frame_units
from observe_workers import BUILD
from pair_vision import visible
from trial_redirects import LOCAL_RADIUS, REPEAT_RADIUS, repeated_destinations
from worker_redirects import LOOKBACK, WINDOW, WORKER_GROUP_SIZE
from worker_routes import HALLS


def ticks(tick):
    # The last frame precedes the endpoint. The tracker handles death on it.
    return range(tick - 1, tick + WINDOW, 4)


def jobs(report, *, wire=False):
    rows = report["pairs"]
    for mid, game in enumerate(repeated_destinations(rows)["games"]):
        if not game["visits"]:
            continue
        arm = game["arm"]
        source = rows[mid // 2][arm]
        if source["base_build"] != BUILD:
            raise ValueError("unsupported replay build")
        samples = {t for v in game["visits"] for t in ticks(v["tick"])}
        if wire:
            # The opening supplies terrain. Include a motion sample before
            # each decision, even when the review windows do not overlap.
            for v in game["visits"]:
                if v["previous"] < 1:
                    raise ValueError("no observation before the first order")
                samples.update(range(v["previous"] - 1, v["tick"], 4))
                samples.update(max(0, v[k] - 5) for k in ("previous", "tick"))
            samples.add(0)
        yield (
            {
                "mid": mid,
                "fixture": game["fixture"],
                "arm": arm,
                "sha": source["sha"],
                "side": source["side"],
                "capture_forces": True,
                "capture_pairs": True,
                "sample_ticks": sorted(samples),
                **({"wire_ticks": sorted(samples)} if wire else {}),
            },
            Path(source["replay"]),
            game,
        )


def stage(folder, report, *, wire=False):
    dest = folder / "in"
    dest.mkdir(parents=True)
    (folder / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    games = []
    for job, replay, _ in jobs(report, wire=wire):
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


def route_input(folder, job, visits, frames):
    """Keep deaths and later targets out of the two decision windows."""
    windows = []
    for v in visits:
        for tick, target, end in (
            (v["previous"], v["previous_target"], v["tick"] - 1),
            (v["tick"], v["target"], v["tick"] + WINDOW),
        ):
            w = worker(frames[tick - 1], v["worker"])
            if not w:
                raise ValueError("selected worker absent before move")
            windows.append(
                {
                    "worker": v["worker"],
                    "tick": tick,
                    "end": end,
                    "target": target,
                    "start": w[3:5],
                }
            )
    return {
        "folder": str((folder / "out" / str(job["mid"])).resolve()),
        "side": job["side"],
        "visits": windows,
    }


def check_endpoint(answer, frames, end):
    """Can the original threat already reach the proposed end at nominal arrival?"""
    if not answer["alternative"]:
        return None
    start = answer["loop"]
    tag = answer["enemy_tag"]
    unit = frames[start][tag]
    at = start + answer["travel"]
    if at >= end or answer["travel"] <= 0:
        return {"loop": at, "status": "unknown"}
    # Losing sight, even briefly, leaves this comparison unresolved.
    for t in range(start + 4, at + 1, 4):
        later = frames.get(t, {}).get(tag)
        if not visible(later) or not later[1] or later[2] != unit[2]:
            return {"loop": at, "status": "unknown"}
    first, second = answer["alternative"]
    reach = math.dist(answer["worker_xy"], answer["enemy_xy"]) - answer["margin"]
    margin = math.dist(second or first, later[3:5]) - reach
    return {
        "loop": at,
        "status": "covered" if margin <= 0 else "outside",
        "margin": margin,
    }


def check_routes(folder, job, game, capture, snapshot):
    frames = {f["tick"]: frame_units(f["units"]) for f in capture["frames"]}
    request = route_input(folder, job, game["visits"], frames)
    probe = Path(__file__).resolve().with_name("escape-options.rktl")
    run = subprocess.run(
        ["racket", "-f", str(probe)],
        input=json.dumps(request),
        cwd=snapshot,
        text=True,
        check=True,
        stdout=subprocess.PIPE,
    )
    answers = json.loads(run.stdout)
    for i, (window, answer) in enumerate(zip(request["visits"], answers, strict=True)):
        if not answer:
            continue
        t = answer["loop"]
        if t not in range(window["tick"] - 1, window["end"], 4):
            raise ValueError("unexpected contact time")
        w = worker(frames[t], window["worker"])
        e = frames[t].get(answer["enemy_tag"])
        if (
            not w
            or w[3:5] != answer["worker_xy"]
            or not visible(e)
            or not e[1]
            or e[3:5] != answer["enemy_xy"]
        ):
            raise ValueError(f"contact mismatch in {job['mid']} at {t}")
        answer["endpoint"] = check_endpoint(
            answer, frames, game["visits"][i // 2]["tick"] + WINDOW
        )
    for v, early, late in zip(game["visits"], answers[::2], answers[1::2], strict=True):
        v["prior_pressure"] = early
        v["pressure"] = late


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--stage", action="store_true")
    parser.add_argument(
        "--wire",
        action="store_true",
        help="include raw observations for terrain and route checks",
    )
    parser.add_argument(
        "--snapshot", type=Path, help="compiled bot to check both arms under --wire"
    )
    parser.add_argument("--jobs", type=int, default=2)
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
        stage(args.folder, data, wire=args.wire)
        return
    if args.wire != bool(args.snapshot):
        parser.error("route review requires both --wire and --snapshot")
    if args.snapshot:
        identity = json.loads((args.snapshot / "identity.json").read_bytes())
        if (
            args.snapshot.name != "candidate-" + digest(identity)[:20]
            or index(args.snapshot) != identity
        ):
            parser.error("route review needs an unchanged candidate snapshot")

    def score(work):
        job, _, game = work
        with gzip.open(args.folder / "out" / f"{job['mid']}.json.gz") as stream:
            capture = json.load(stream)
            result = review(job, game, capture)
        if args.wire:
            check_routes(args.folder, job, result, capture, args.snapshot)
        return result

    with ThreadPoolExecutor(args.jobs) as pool:
        games = list(pool.map(score, jobs(data, wire=args.wire)))
    results = {
        **({"route_snapshot": args.snapshot.name} if args.wire else {}),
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
