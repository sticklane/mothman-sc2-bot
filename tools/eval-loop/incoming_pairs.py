"""Recover the defender's view before enemy unit targets and credited kills."""

import json
import math
from collections import Counter
from concurrent.futures import ProcessPoolExecutor

from archive_review import read, validated_frames
from archive_scenarios import write_compressed
from drill_comparison import RADIUS, perspective, unit
from interactions import STRIDE, windows
from pair_audit import STEP, active, matchup, on_screen, outcome, visible_context

CACHE_VERSION = 1


def contacts(frames, side, stop, events, counts):
    """One setup per directed pair, event kind and first shared sample.

    The event selects what to investigate. Only the visible frame supplies
    the armies and location. Later orders and casualties are separate labels.
    """
    deaths = {e["tags"][1]: e["loop"] for e in events if e["kind"] == "kill"}
    seen = set()
    orders = {}
    for e in events:
        t, kind = e["loop"], e["kind"]
        if e["side"] == side or kind not in ("target", "kill") or not 0 < t <= stop:
            continue
        counts[kind + "_events"] += 1
        source, target = e["tags"]
        low = max(0, t - STRIDE)
        ticks = range((low + STEP - 1) // STEP * STEP, t, STEP)
        for tick in ticks:
            frame = frames[tick]
            if not on_screen(e, frame, side):
                continue
            a, b = frame[source], frame[target]
            if math.dist(a[3:5], b[3:5]) <= 2 * RADIUS:
                break
        else:
            continue
        counts[kind + "_visible"] += 1
        identity = (source, target, kind, tick)
        if identity in seen:
            continue
        seen.add(identity)
        xy = [(x + y) / 2 for x, y in zip(a[3:5], b[3:5])]
        armies, bases = visible_context(frame, side, xy)
        # A morph after this observation cannot change the decision inputs.
        row = perspective(
            {"loop": tick, "xy": xy, "armies": armies, "bases": bases}, side
        )
        row.update(tags=[target, source], pair=[unit(b[2]), unit(a[2])])
        reply = None
        for sample in range(tick, t, STEP):
            if sample not in orders:
                orders[sample] = {(i, j) for i, j, _ in active(frames[sample])}
            if (target, source) in orders[sample]:
                reply = sample
                break
        yield {
            "loop": tick,
            "xy": xy,
            "pair": row["pair"],
            "tags": row["tags"],
            "our": row["our"],
            "enemy": row["enemy"],
            "role": row["role"],
            "event": t,
            "kind": kind,
            "return_order": reply,
            "loss": outcome(row, deaths, stop),
        }


def inputs(work, job):
    key = job["sha"]
    return (
        work / "vision/out" / (job["mid"] + ".json.gz"),
        work / "sites" / (key + ".json.gz"),
        work / "pairs" / (key + ".json"),
    )


def extract(task):
    work, dest, job = task
    capture, site, index = paths = inputs(work, job)
    path = dest / capture.name
    stamp = [CACHE_VERSION, job, *[p.stat().st_mtime_ns for p in paths]]
    if path.exists() and read(path)["stamp"] == stamp:
        return path
    game = read(site)
    side = job["side"]
    if game["year"] or set(game["bases"]) != {"1", "2"}:
        return None
    data = json.loads(index.read_text())
    frames, stop = validated_frames(job, read(capture), game, data)
    # windows checks attribution, birth times and owners. Proximity estimates
    # from sparse tracker positions are not used to construct this view.
    events = list(windows(dict(data, positions=[]), RADIUS))
    counts = Counter()
    rows = list(contacts(frames, side, stop, events, counts))
    payload = {
        "stamp": stamp,
        "mid": job["mid"],
        "matchup": matchup(game, side),
        "player": job["name"],
        "opponent": game["players"][2 - side],
        "result": game["result"][side - 1],
        "truncated": stop < job["end"],
        "counts": counts,
        "rows": rows,
    }
    write_compressed(path, payload)
    return path


def collect(work, dest, jobs):
    dest.mkdir(parents=True, exist_ok=True)
    queue = json.loads((work / "vision/in/queue.json").read_text())
    todo = [
        (work, dest, job)
        for job in queue
        if all(p.is_file() for p in inputs(work, job))
    ]
    print(f"{len(todo)} captured views with tracker data", flush=True)
    with ProcessPoolExecutor(jobs) as pool:
        for path in pool.map(extract, todo):
            if path:
                yield read(path)
