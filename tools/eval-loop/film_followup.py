"""Render paired drill replays for unresolved gallery feedback."""

import argparse
import fcntl
import hashlib
import json
import os
import re
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from itertools import islice
from pathlib import Path
from tempfile import TemporaryDirectory

from drill_gallery import (
    ROOT,
    describe,
    full_rate,
    paired_replays,
    recording,
    render_one,
    replay_index,
    save,
)
from film_feedback import pending

ARMS = ("baseline", "candidate")
MAX_PAIRS = 64
PAIRS_PER_PASS = 2
MAX_LOOKUPS = 32
MAX_LOOPS = 896


def exact_clip(path, job, arm, scenario):
    """Reuse the gallery's hash or unique replay mapping for a completed arm."""
    if not path.is_file():
        return None
    raw = path.read_bytes()
    report = json.loads(raw)
    manifest = path.with_name("manifest.json")
    if manifest.is_file():
        proof = json.loads(manifest.read_bytes())
        if proof.get("report_sha256") != hashlib.sha256(raw).hexdigest():
            return None
    rounds = report["scenarios"]
    matches = [row for row in rounds if row.get("id") == scenario]
    if len(matches) != 1:
        return None
    (row,) = matches
    start, end = row.get("start_loop"), row.get("end_loop")
    if (
        row.get("error")
        or not row.get("race")
        or not row.get("enemy_race")
        or type(start) is not int
        or type(end) is not int
        or not 0 <= start < end
        or end - max(24, start) < 4
    ):
        return None
    folder = path.parent / "replays"
    games = replay_index(folder)
    counts = Counter(
        (r.get("race"), r.get("enemy_race"), r.get("end_loop")) for r in rounds
    )
    replay = recording(row, folder, games, counts)
    if replay is None and not (row.get("fight_replay") or row.get("breach_replay")):
        replay = paired_replays(path, rounds, games, report["map"]).get(scenario)
    if replay is None or replay.resolve().parent != folder.resolve():
        return None

    bounded = dict(row, end_loop=min(end, start + MAX_LOOPS))
    clip = describe(path, report, bounded, replay, set())
    explicit = [
        (Path(row[field]).name, row.get(f"{field}_sha256"))
        for field in ("fight_replay", "breach_replay")
        if row.get(field)
    ]
    if explicit and (replay.name, clip["sha"]) not in explicit:
        return None
    key = hashlib.sha256(f"{job}/{arm}/{clip['key']}".encode()).hexdigest()[:24]
    return dict(clip, key=key, job=job, arm=arm, collection="Review follow-up")


def requested_pairs(notes):
    keys = {}
    for note in notes:
        report = note.get("report") or {}
        job, scenario = report.get("job"), note.get("scenario")
        if (
            isinstance(job, str)
            and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", job)
            and isinstance(scenario, str)
            and scenario
        ):
            keys[job, scenario] = None
    return keys


def publish(root, destination, notes):
    index = destination / "index.json"
    library = json.loads(index.read_bytes()) if index.is_file() else {"clips": []}
    clips = library["clips"]
    existing = {(row["job"], row["name"]) for row in clips}
    available = max(0, (2 * MAX_PAIRS - len(clips)) // 2)
    budget = min(PAIRS_PER_PASS, available)
    media = destination / "media"
    media.mkdir(exist_ok=True)
    rendered = 0
    outstanding = (pair for pair in requested_pairs(notes) if pair not in existing)
    for job, scenario in islice(outstanding, MAX_LOOKUPS):
        if not budget:
            break
        run = root.parent / "runs" / job
        try:
            baseline, candidate = (
                exact_clip(run / arm / "arena.json", job, arm, scenario) for arm in ARMS
            )
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f"Unreadable report for {job} / {scenario}: {error}", flush=True)
            continue
        if (
            baseline is None
            or candidate is None
            or any(
                baseline[field] != candidate[field]
                for field in ("race", "enemy", "map")
            )
        ):
            continue
        pair = (baseline, candidate)
        budget -= 1
        with TemporaryDirectory(dir=destination) as scratch:
            staging = Path(scratch)
            (staging / "media").mkdir()
            with ThreadPoolExecutor(max_workers=2) as pool:
                list(pool.map(partial(render_one, staging), pair))
            if not all(
                full_rate(staging / "media" / f"{row['key']}.json", row) for row in pair
            ):
                print(f"Incomplete render for {job} / {scenario}", flush=True)
                continue
            for path in (staging / "media").iterdir():
                path.replace(media / path.name)
            clips.extend(pair)
            save(index, library)
        rendered += 1
    return rendered


def follow_up(root):
    notes = pending(root)
    if not requested_pairs(notes):
        return 0
    destination = root / "followup"
    destination.mkdir(exist_ok=True)
    with (destination / ".render.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        return publish(root, destination, notes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args()
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    count = follow_up(args.root.resolve())
    print(f"Published {count} paired follow-ups")


if __name__ == "__main__":
    main()
