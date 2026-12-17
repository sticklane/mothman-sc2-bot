"""Index same-side deaths independently of enemy combat scores and tracker cache versions."""

import argparse
import hashlib
import json
import os
import sqlite3
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from functools import cache
from pathlib import Path

from clips import WORKERS, hallucinated
from pro import _replay_tools
from play_review import OMIT, encode, save

VERSION = 1
# The tracker also credits timed summons and invisible impact markers to their
# creator. Limit the combat report to these attributable sources of splash.
SOURCES = {
    "Ravager": "Ravager",
    "SiegeTankSieged": "Sieged Tank",
    "WidowMineBurrowed": "Burrowed Widow Mine",
    "HighTemplar": "High Templar",
    "Disruptor": "Disruptor",
}


def track(events):
    """Keep the last known owner and form for projectiles that outlive their caster."""
    live, dead = {}, {}
    seen = {1: set(), 2: set()}
    friendly, enemy = [], Counter()
    for event in events:
        if "m_unitTagIndex" not in event:
            continue
        kind = event["_event"].rsplit(".", 1)[-1]
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        if kind in ("SUnitInitEvent", "SUnitBornEvent"):
            if hallucinated(event):
                continue
            owner = event["m_controlPlayerId"]
            name = event["m_unitTypeName"].decode("utf-8", "replace")
            live[tag] = owner, name
        elif tag not in live:
            continue
        elif kind == "SUnitTypeChangeEvent":
            owner = live[tag][0]
            name = event["m_unitTypeName"].decode("utf-8", "replace")
            live[tag] = owner, name
        elif kind == "SUnitOwnerChangeEvent":
            owner, name = event["m_controlPlayerId"], live[tag][1]
            live[tag] = owner, name
        elif kind == "SUnitDiedEvent":
            dead[tag] = live.pop(tag)
            owner, name = dead[tag]
            killer = event.get("m_killerPlayerId")
            source = event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle")
            unit = live.get(source) or dead.get(source)
            if (owner not in seen or killer not in seen or name in OMIT or tag == source
                    or not unit or unit[0] != killer or name.endswith("Dummy")):
                continue
            t = event["_gameloop"]
            if owner == killer:
                friendly.append([t, owner, name, event.get("m_x"), event.get("m_y"), unit[1],
                                 f"{source[0]}.{source[1]}", f"{tag[0]}.{tag[1]}"])
            else:
                enemy[t, killer, f"{source[0]}.{source[1]}"] += 1
            continue
        else:
            continue
        if owner in seen:
            seen[owner].add(name)
    for row in friendly:
        row.append(enemy[row[0], row[1], row[6]])
    if not any(seen.values()):
        raise ValueError("No player units in tracker")
    return [sorted(seen[1]), sorted(seen[2]), friendly]


@cache
def tracker_tools():
    return _replay_tools()


def decode(task):
    key, paths = task
    error = "Replay unavailable"
    for path in paths:
        try:
            p = Path(path)
            with p.open("rb") as f:
                if hashlib.file_digest(f, "sha256").hexdigest() != key:
                    error = "Replay contents changed"
                    continue
            tools = tracker_tools()
            raw = tools.StdlibMPQArchive(str(p)).read_file("replay.tracker.events")
            if not raw:
                raise ValueError("Missing tracker events")
            result = track(tools.StdlibS2Protocol.decode_replay_tracker_events(raw))
            return key, VERSION, encode(result), ""
        except Exception as exc:
            error = type(exc).__name__ + " " + str(exc)[:120]
    return key, VERSION, None, error


def connect(out):
    db = sqlite3.connect(out / "friendly.sqlite", timeout=60)
    db.execute("pragma journal_mode=wal")
    db.execute("create table if not exists records(sha text primary key, version integer, data text, error text)")
    return db


def pending(out, db, retry=False):
    known = {key for key, error in db.execute("select sha,error from records where version=?", (VERSION,))
             if not retry or not error}
    with closing(sqlite3.connect((out / "archive.sqlite").as_uri() + "?mode=ro", uri=True)) as archive:
        tasks = {key: [] for key, in archive.execute("select sha from games where status in ('ready','scenario')")
                 if key not in known}
        if not tasks:
            return []
        for key, path in archive.execute("select sha,path from files order by mtime desc"):
            if key in tasks:
                tasks[key].append(out.parent.parent / path)
    def priority(task):
        paths = task[1]
        return 0 if any("/runtime/runs/" in str(p) for p in paths) else 1 if any("pro" in str(p) for p in paths) else 2
    return sorted(tasks.items(), key=priority)


def refresh(out, workers=2, limit=None, retry=False):
    with closing(connect(out)) as db:
        tasks = pending(out, db, retry)[:limit]
        if not tasks:
            return 0
        print(len(tasks), "friendly fire reviews queued", flush=True)
        with ProcessPoolExecutor(max_workers=workers) as pool:
            for i, row in enumerate(pool.map(decode, tasks, chunksize=4), 1):
                db.execute("insert or replace into records values(?,?,?,?)", row)
                if i % 32 == 0:
                    db.commit()
                if i % 1000 == 0:
                    print(i, "friendly fire reviews processed", flush=True)
        db.commit()
        return len(tasks)


def report(data):
    one, two, rows = data
    return [
        sorted(SOURCES.keys() & set(one)),
        sorted(SOURCES.keys() & set(two)),
        [r for r in rows if r[5] in SOURCES and not r[2].endswith("Dummy")],
    ]


def publish(out):
    """Key every result by replay hash. Absence means unreviewed, never zero."""
    with closing(connect(out)) as db:
        items = {}
        errors = 0
        for key, data in db.execute("select sha,data from records where version=?", (VERSION,)):
            if data is None:
                errors += 1
            else:
                items[key] = report(json.loads(data))
    payload = dict(sources=SOURCES, workers=sorted(WORKERS), games=items, errors=errors)
    save(out / "friendly.js", "window.FIRE=" + encode(payload) + ";")
    return len(items), errors


if __name__ == "__main__":
    from replay_archive import OUTPUT

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=OUTPUT)
    parser.add_argument("--workers", type=int, default=2)
    parser.add_argument("--retry", action="store_true")
    args = parser.parse_args()
    os.nice(10)
    print(refresh(args.out.resolve(), args.workers, retry=args.retry))
    print("Indexed and unavailable", publish(args.out.resolve()))
