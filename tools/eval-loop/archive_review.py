"""Check complete player observations against the full replay interaction archive."""

import argparse
import gzip
import hashlib
import json
import sqlite3
import time
from collections import Counter, defaultdict
from pathlib import Path

from archive_pairs import matcher
from drill_comparison import RADIUS
from interactions import windows
from line_support import FOLLOW_UP, contacts
from observe_workers import BUILD
from pair_audit import (
    STEP,
    add_reference,
    attack_pairs,
    compare_kills,
    indexed_frames,
    matchup,
    outcome,
)
from play_review import save


def read(path):
    with gzip.open(path) as stream:
        return json.load(stream)


def reference_keys(work):
    with sqlite3.connect(f"file:{work}/archive.sqlite?mode=ro", uri=True) as db:
        return db.execute(
            "select sha,cohort from results where cohort in ('recent','2024') and error='' order by sha"
        ).fetchall()


def review_revision(keys):
    return hashlib.sha256(json.dumps([4, keys]).encode()).hexdigest()


def references(work, keys):
    groups = defaultdict(lambda: defaultdict(list))
    for key, label in keys:
        game = read(work / "sites" / (key + ".json.gz"))
        for site in game["sites"]:
            site["key"] = "pro" + key
            add_reference(groups[label], game, site)
    return {label: matcher(group) for label, group in groups.items()}


def validated_frames(job, capture, game, data):
    recorded = capture["game"]
    side, end = job["side"], job["end"]
    if (
        any(recorded.get(k) != v for k, v in job.items())
        or game["players"][side - 1] != job["name"]
        or game["sha"] != job["sha"]
        or game["end"] != end
        or {game["build"], capture["build"], data["build"]} != {BUILD}
        or recorded["sample_ticks"] != list(range(0, end, STEP))
    ):
        raise ValueError("capture mismatch")
    frames = indexed_frames(capture["frames"])
    if not frames or max(frames) >= end:
        raise ValueError("invalid observation timeline")
    # A terminal SC2 result can arrive before the recorded replay end.
    stop = min(end, max(frames) + STEP)
    return frames, stop


def review(job, capture, game, data, matchers):
    frames, stop = validated_frames(job, capture, game, data)
    side = job["side"]
    kills = compare_kills(windows(data, RADIUS), frames, side, stop)
    deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
    attacks = list(attack_pairs(frames, side))
    lines = list(contacts(frames, deaths, stop))
    counts = Counter(
        views=1,
        line_visits=len(lines),
        line_prior_pairs=sum(x["prior_pair"] is not None for x in lines),
        line_full=sum(x["lost"] is not None for x in lines),
        line_hall_losses=sum(x["hall_lost"] is True for x in lines),
        parallel_visits=sum(x["parallel"] for x in lines),
        truncated=int(stop < job["end"]),
        kills=len(kills),
        seen_before=sum(e["last_seen"] is not None for e in kills),
        attacks=len(attacks),
    )
    for line in lines:
        follow = line["recovery"]
        if follow is None:
            counts["line_no_prior_sample"] += 1
            continue
        if not follow["miners"]:
            counts["line_no_prior_miners"] += 1
            continue
        for delay in FOLLOW_UP:
            prefix = f"miners_{delay}_"
            states = follow["probes"].get(delay)
            if states is None:
                counts[prefix + "short_visits"] += 1
                continue
            counts[prefix + "visits"] += 1
            counts[prefix + "total"] += len(states)
            counts.update(prefix + state for state in states.values())
            if "idle" in states.values():
                counts[prefix + "idle_visits"] += 1
    for row in attacks:
        row["loss"] = outcome(row, deaths, stop)
        counts["loss_" + row["loss"]] += 1
        counts["parallel"] += int(len(row["centers"]) > 1)
        row["peers"] = {}
        if game["year"] or set(game["bases"]) != {"1", "2"}:
            continue
        for cohort, find in matchers.items():
            hits = find(matchup(game, side), row)
            if hits:
                row["peers"][cohort] = hits
                for kind in hits:
                    counts[cohort + "_" + kind] += 1
    return {
        "job": job,
        "stop": stop,
        "lines": lines,
        "counts": counts,
        "kills": kills,
        "attacks": attacks,
    }


def process(work, matchers, revision):
    root = work / "vision"
    results = root / "reviews"
    results.mkdir(exist_ok=True)
    queue = json.loads((root / "in/queue.json").read_text())
    status = Counter(requested=len(queue))
    with sqlite3.connect(root / "comparisons.sqlite") as db:
        db.execute(
            "create table if not exists reviews(mid text primary key,counts text,error text,revision text)"
        )
        done = set()
        for mid, raw, error in db.execute(
            "select mid,counts,error from reviews where revision=?", (revision,)
        ):
            done.add(mid)
            status.update(json.loads(raw))
            if error:
                status["review_errors"] += 1
        for job in queue:
            mid, key = job["mid"], job["sha"]
            if mid in done:
                continue
            capture = root / "out" / (mid + ".json.gz")
            site = work / "sites" / (key + ".json.gz")
            if not capture.exists() and (root / "out" / (mid + ".error")).exists():
                status["capture_errors"] += 1
                continue
            if not capture.exists():
                continue
            if not site.exists():
                status["waiting_for_tracker"] += 1
                continue
            try:
                result = review(
                    job,
                    read(capture),
                    read(site),
                    json.loads((work / "pairs" / (key + ".json")).read_text()),
                    matchers,
                )
                target = results / capture.name
                tmp = target.with_suffix(".part")
                tmp.write_bytes(
                    gzip.compress(
                        json.dumps(result, separators=(",", ":")).encode(),
                        compresslevel=2,
                    )
                )
                tmp.replace(target)
                counts, error = result["counts"], ""
                status.update(counts)
            except Exception as exc:  # noqa: BLE001 - report individual incomplete or incompatible captures
                counts, error = {}, repr(exc)[:160]
                status["review_errors"] += 1
            db.execute(
                "insert or replace into reviews values(?,?,?,?)",
                (mid, json.dumps(counts), error, revision),
            )
            db.commit()
    save(
        root / "progress.json", json.dumps(dict(status, updated=time.time()), indent=2)
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("--watch", type=int, default=0)
    args = parser.parse_args()
    revision = None
    while True:
        keys = reference_keys(args.work)
        current = review_revision(keys)
        if current != revision:
            indexes = references(args.work, keys)
            revision = current
        process(args.work, indexes, revision)
        if not args.watch:
            break
        time.sleep(args.watch)
