"""Compare whole-game worker redirects on both sides of a frozen release trial.

Use only the fixed promotion sample. An undecodable replay removes its
whole pair from redirect totals, without replacing it or changing the trial.
These local games do not use the ladder contact filter.
"""

import argparse
import json
import math
import struct
import zlib
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import promotion
import worker_redirects as workers
from loop import read, sha
from progress import ARMS, LADDER
from rollout import SAMPLE

ERRORS = (
    OSError,
    ValueError,
    KeyError,
    IndexError,
    TypeError,
    OverflowError,
    AttributeError,
)


DECODE_ERRORS = (*ERRORS, EOFError, RuntimeError, zlib.error, struct.error)


def selected(runtime, pins, fixtures):
    """Recover replay paths in the same event order as promotion.evaluate."""
    remaining = set(fixtures)
    seen, runs = set(), set()
    for line in (runtime / "events.jsonl").read_text().splitlines():
        if not remaining:
            break
        try:
            event = json.loads(line)
            if (
                event.get("event") != "completed"
                or event.get("exit_code") != 0
                or event.get("lane") not in LADDER
                or any(event.get(k) != v for k, v in pins.items())
            ):
                continue
            folder = Path(event["path"]).resolve()
            if folder.parent != (runtime / "runs").resolve() or folder in runs:
                continue
            runs.add(folder)
            games = list(promotion._games(folder, dict(pins, lane=event["lane"])))
            planned = read(folder / "fixtures.json")["matches"]
            if len(planned) < len(games):
                raise ValueError("inconsistent fixture count")
        except ERRORS:
            continue
        for key, race, delta, hashes in games:
            if key not in remaining or len(hashes) != 2 or seen & hashes:
                continue
            row = {"fixture": key, "race": race, "delta": delta, "run": folder.name}
            for arm in ARMS:
                matches = read(folder / arm / "summary.json")["matches"]
                (game,) = (
                    m for m in matches if tuple(m[k] for k in promotion.FIXTURE) == key
                )
                path = Path(game["replay_path"])
                row[arm] = {
                    "entry": key[0],
                    "side": 1,
                    "replay": str(path),
                    "sha": sha(path),
                    "result": game.get("outcome") or game["raw_result"],
                }
            if {row[a]["sha"] for a in ARMS} != hashes:
                raise ValueError("trial replay changed during selection")
            remaining.remove(key)
            seen.update(hashes)
            yield row
    if remaining:
        raise ValueError("release sample changed during selection")


def decode(game):
    path = Path(game["replay"])
    with workers._streams(path) as (_, header, _):
        end = header["m_elapsedGameLoops"]
    # Tiling the full game keeps the same group and follow-up rules without
    # inventing ladder contacts. Discard window indices from the evidence.
    spans = [
        {"tick": t, "seq": i} for i, t in enumerate(range(0, end + 1, workers.WINDOW))
    ]
    evidence = workers.analyze(path, dict(game, contacts=spans))
    if sha(path) != game["sha"] or end != evidence["end"]:
        raise ValueError("replay changed during decode")
    for move in evidence["moves"]:
        del move["contacts"]
    return {**game, **evidence}


def analyze(pair):
    output = pair.copy()
    for arm in ARMS:
        try:
            output[arm] = decode(pair[arm])
        except Exception as exc:
            # s2protocol is loaded lazily by the archive reader. Preserve
            # decode failures but let programming errors escape.
            if (
                not isinstance(exc, DECODE_ERRORS)
                and type(exc).__module__ != "s2protocol.decoders"
            ):
                raise
            return None, {**pair, "arm": arm, "reason": f"{type(exc).__name__}: {exc}"}
    return output, None


def totals(rows, arm):
    result = {
        "games": len(rows),
        "incomplete_moves": sum(r[arm]["incomplete_moves"] for r in rows),
    }
    for name in ("groups", "redirects"):
        counts = Counter(workers.counts([], {}))
        for row in rows:
            counts.update(row[arm][name])
        result[name] = dict(counts)
        result[name]["games"] = sum(r[arm][name]["workers"] > 0 for r in rows)
    return result


def common_horizon(rows):
    """Recount only redirects with complete follow-up by the earlier game end."""
    summary = {arm: Counter(workers.counts([], {})) for arm in ARMS}
    changes = {
        name: Counter(fewer=0, same=0, more=0) for name in ("lost_after_first", "lost")
    }
    for row in rows:
        stop = min(row[a]["end"] for a in ARMS)
        scores = {}
        for arm in ARMS:
            visits, deaths = [], {}
            for move in row[arm]["moves"]:
                if not move["redirects"] or move["tick"] + workers.WINDOW > stop:
                    continue
                tags = [
                    tag for redirect in move["redirects"] for tag in redirect["tags"]
                ]
                visits.append((move["tick"], tags))
                deaths.update(
                    (victim["tag"], victim["tick"]) for victim in move["deaths"]
                )
            scores[arm] = workers.counts(visits, deaths)
            summary[arm].update(scores[arm])
        for field, tally in changes.items():
            delta = scores["candidate"][field] - scores["baseline"][field]
            tally["fewer" if delta < 0 else "more" if delta > 0 else "same"] += 1
    return {"redirects": summary, "candidate_vs_baseline_pairs": changes}


# Same-area repeats use a tighter radius than the local replay review.
REPEAT_RADIUS = 5
LOCAL_RADIUS = 11


def repeated_destinations(rows):
    """Review the first nearby repeat per worker even if the worker survives.

    Only group Move selections are compared. Other orders may intervene.
    Keep a fixed outcome window and the earlier end of each pair.
    """
    games = []
    for row in rows:
        stop = min(row[a]["end"] for a in ARMS)
        for arm in ARMS:
            previous, seen = {}, set()
            examples = []
            for move in row[arm]["moves"]:
                tick = move["tick"]
                if not move["group"] or tick + workers.WINDOW > stop:
                    continue
                xy = move["target"]
                deaths = {v["tag"]: v for v in move["deaths"]}
                for tag in move["tags"]:
                    prior = previous.get(tag)
                    previous[tag] = tick, xy
                    if tag in seen or not prior:
                        continue
                    last, point = prior
                    if (
                        not 0 < tick - last <= workers.LOOKBACK
                        or math.dist(point, xy) > REPEAT_RADIUS
                    ):
                        continue
                    seen.add(tag)
                    death = deaths.get(tag)
                    distance = (
                        math.dist(death["xy"], xy)
                        if death and death["xy"] is not None
                        else None
                    )
                    examples.append(
                        {
                            "worker": tag,
                            "previous": last,
                            "previous_target": point,
                            "tick": tick,
                            "target": xy,
                            "death": death,
                            "death_near_target": distance <= LOCAL_RADIUS
                            if distance is not None
                            else None,
                        }
                    )
            games.append(
                {
                    "arm": arm,
                    "fixture": row["fixture"],
                    "through": stop,
                    "result": row[arm]["result"],
                    "visits": examples,
                }
            )
    totals = {}
    for arm in ARMS:
        sample = [g for g in games if g["arm"] == arm]
        visits = [v for g in sample for v in g["visits"]]
        totals[arm] = {
            "games": len(sample),
            "with_repeat": sum(bool(g["visits"]) for g in sample),
            "workers": len(visits),
            "lost": sum(v["death"] is not None for v in visits),
            "lost_near_target": sum(v["death_near_target"] is True for v in visits),
            "missing_location": sum(
                v["death"] is not None and v["death_near_target"] is None
                for v in visits
            ),
        }
    return {
        "radius": REPEAT_RADIUS,
        "nearby": LOCAL_RADIUS,
        "games": games,
        "totals": totals,
    }


def sample(arena, candidate=None, baseline=None, first=None):
    """Select the same pinned pairs before any diagnostic decoding."""
    root = arena.resolve() / "eval-loop/runtime/release"
    if (candidate is None) != (baseline is None):
        raise ValueError("supply both snapshot names or neither")
    if candidate is None:
        trial = read(root / "trial.json")
        candidate, baseline = trial["candidate"], trial["baseline"]
    if not candidate or not baseline or candidate == baseline:
        raise ValueError("need distinct snapshots")
    if first is not None and not 1 <= first <= SAMPLE:
        raise ValueError(f"expected 1 to {SAMPLE} pairs")
    pins = {"candidate": candidate, "baseline": baseline}
    runtime = root / "trials"
    release = promotion.evaluate(
        runtime,
        **pins,
        min_pairs=SAMPLE,
        limit=first or SAMPLE,
        min_per_entry=4,
        include_fixtures=True,
    )
    if first is not None and len(release["fixtures"]) != first:
        raise ValueError("requested more pairs than available")
    pairs = list(selected(runtime, pins, release["fixtures"]))
    if [[r["fixture"][0], r["race"], r["delta"]] for r in pairs] != release["sample"]:
        raise ValueError("release scores changed during selection")
    return pins, release["excluded"], pairs


def report(arena, candidate=None, baseline=None, jobs=1, first=None):
    if jobs < 1:
        raise ValueError("need at least one worker")
    pins, excluded, pairs = sample(arena, candidate, baseline, first)
    if jobs == 1 or not pairs:
        results = list(map(analyze, pairs))
    else:
        with ProcessPoolExecutor(max_workers=min(jobs, len(pairs))) as pool:
            results = list(pool.map(analyze, pairs))
    rows = [row for row, _ in results if row]
    return {
        **pins,
        "scope": "local release trial, whole games",
        "release_pairs": len(pairs),
        "release_excluded": excluded,
        "decode_excluded": [error for _, error in results if error],
        "min_workers": workers.WORKER_GROUP_SIZE,
        "max_redirect_loops": workers.LOOKBACK,
        "min_destination_distance": workers.RADIUS,
        "follow_up_loops": workers.WINDOW,
        "totals": {arm: totals(rows, arm) for arm in ARMS},
        "common_horizon": common_horizon(rows),
        "repeated_destinations": repeated_destinations(rows),
        "pairs": rows,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("--candidate")
    parser.add_argument("--baseline")
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument(
        "--first",
        type=int,
        help="reproduce the first N accepted pairs of a growing trial",
    )
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    try:
        data = report(args.arena, args.candidate, args.baseline, args.jobs, args.first)
        text = json.dumps(data, sort_keys=True, allow_nan=False)
        if args.out:
            args.out.write_text(text + "\n")
        else:
            print(text)
    except ERRORS as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
