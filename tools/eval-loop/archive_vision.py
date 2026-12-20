"""Stage compatible replays privately and observe each bot through the final loop."""

import argparse
import json
import shutil
import sqlite3
import time
from collections import Counter, defaultdict
from pathlib import Path
from types import SimpleNamespace

from observe_workers import BUILD, capture

STEP = 16


def inspect_game(path, maps):
    from clips import _streams
    from play_review import clean

    with _streams(path) as (archive, header, protocol):
        if header["m_version"]["m_baseBuild"] != BUILD:
            raise ValueError("unsupported engine build")
        meta = json.loads(archive.read_file("replay.gamemetadata.json"))
        if meta["BaseBuild"] != f"Base{BUILD}":
            raise ValueError("metadata build mismatch")
        if not (maps / Path(meta["MapName"]).name).is_file():
            raise ValueError("map unavailable")
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        names = [
            clean(p["m_name"]).split("<sp/>")[-1]
            for p in details["m_playerList"]
            if not p["m_observe"]
        ]
        end = header["m_elapsedGameLoops"]
        if len(names) != 2 or not end:
            raise ValueError("expected two players and a positive duration")
        return names, end


def perspectives(names):
    return [
        i for i, name in enumerate(names, 1) if name.lower().startswith("mothman")
    ] or [1, 2]


def source_copy(key, paths):
    """The inventory retains old paths even after a trial has been rotated."""
    from replay_archive import digest

    for path in reversed(paths):
        try:
            if digest(path) == key:
                return path
        except OSError:
            continue
    raise FileNotFoundError("no readable copy with the indexed digest")


def stage(work, maps):
    from play_review import save
    from replay_archive import digest

    dest = work / "vision/in"
    dest.mkdir(parents=True, exist_ok=True)
    (work / "vision/out").mkdir(exist_ok=True)
    # Keep staged sources current for worker launches after an upgrade.
    for script in ("observe_workers.py", "archive_vision.py"):
        source = Path(__file__).with_name(script).read_text()
        if not (dest / script).exists() or (dest / script).read_text() != source:
            save(dest / script, source)
    with sqlite3.connect(f"file:{work}/archive.sqlite?mode=ro", uri=True) as db:
        paths = defaultdict(list)
        for key, path in db.execute("select sha,path from files"):
            paths[key].append(path)
    queue = dest / "queue.json"
    existing = json.loads(queue.read_text()) if queue.exists() else []
    seen = {g["sha"] for g in existing}
    errors = {}

    def publish():
        save(queue, json.dumps(existing, separators=(",", ":")))
        save(work / "vision/excluded.json", json.dumps(errors))
        save(
            work / "vision/staged.json",
            json.dumps(
                {
                    "games": len(seen),
                    "sides": len(existing),
                    "excluded": Counter(errors.values()),
                },
                indent=2,
            ),
        )

    for key, copies in paths.items():
        if key in seen:
            continue
        try:
            path = source_copy(key, [Path(p) for p in copies])
            names, end = inspect_game(path, maps)
            jobs = []
            for side in perspectives(names):
                mid = f"{key}-{side}"
                destfile = dest / (mid + ".SC2Replay")
                if not destfile.exists():
                    tmp = destfile.with_suffix(".part")
                    shutil.copyfile(path, tmp)
                    if digest(tmp) != key:
                        raise ValueError("file changed")
                    tmp.replace(destfile)
                jobs.append(
                    {
                        "mid": mid,
                        "sha": key,
                        "side": side,
                        "name": names[side - 1],
                        "end": end,
                    }
                )
            existing.extend(jobs)
            seen.add(key)
        except Exception as exc:  # noqa: BLE001 - retain each exclusion
            errors[key] = str(exc)[:100]
        if (len(seen) + len(errors)) % 1000 == 0:
            publish()
    publish()


def capture_job(args, job, *, retry_failed=False):
    mid = job["mid"]
    target = args.out / f"{mid}.json.gz"
    error = args.out / f"{mid}.error"
    if target.exists() or error.exists() != retry_failed:
        return
    game = dict(
        job,
        capture_forces=True,
        capture_pairs=True,
        sample_ticks=list(range(0, job["end"], STEP)),
    )
    try:
        capture(args, game)
        if retry_failed:
            error.unlink(missing_ok=True)
    except Exception as exc:  # noqa: BLE001 - isolate engine failures
        if not target.exists():
            error.write_text(repr(exc)[:500])


def study_queue(queue, games):
    """Prioritize full observations for the exact sides in an opening study."""
    wanted = {(g["sha"], g["side"]) for g in games}
    jobs = [g for g in queue if (g["sha"], g["side"]) in wanted]
    found = {(g["sha"], g["side"]) for g in jobs}
    if wanted != found or len(jobs) != len(found):
        raise ValueError(f"archive queue mismatch, {len(wanted - found)} missing sides")
    return jobs


def run(shard, workers, *, retry_failed=False, study=None):
    args = SimpleNamespace(
        input=Path("/input"),
        maps=Path("/maps"),
        out=Path("/out"),
        home=Path("/root/StarCraftII"),
        wire=False,
    )
    while True:
        queue = json.loads((args.input / "queue.json").read_text())
        if study:
            queue = study_queue(queue, json.loads(study.read_text())["games"])
        for job in queue[shard::workers]:
            capture_job(args, job, retry_failed=retry_failed)
        if retry_failed or study:
            return
        time.sleep(300)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--stage", type=Path)
    modes.add_argument("--shard", type=int)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument(
        "--retry-failed",
        action="store_true",
        help="Run one pass over failed captures only",
    )
    parser.add_argument(
        "--study", type=Path, help="Run once for the sides in a contacts.json file"
    )
    parser.add_argument("--maps", type=Path)
    parser.add_argument("--watch", type=int, default=0)
    params = parser.parse_args()
    if params.stage:
        if params.retry_failed or params.study:
            parser.error("--retry-failed and --study require --shard")
        if not params.maps or not params.maps.is_dir():
            parser.error("--stage requires --maps")
        while True:
            stage(params.stage, params.maps)
            if not params.watch:
                break
            time.sleep(params.watch)
    elif 0 <= params.shard < params.workers:
        run(
            params.shard,
            params.workers,
            retry_failed=params.retry_failed,
            study=params.study,
        )
    else:
        parser.error("invalid shard")
