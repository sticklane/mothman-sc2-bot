"""Index same-side deaths independently of enemy combat scores and tracker cache versions."""

import argparse
import hashlib
import json
import os
import sqlite3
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


class Tracker:
    """Share one event stream with the game parser, including retired casters."""

    def __init__(self):
        self.live, self.dead = {}, {}
        self.seen = {1: set(), 2: set()}
        self.friendly, self.enemy = [], {}

    def observe(self, event):
        if "m_unitTagIndex" not in event:
            return
        kind = event["_event"].rsplit(".", 1)[-1]
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        if kind in ("SUnitInitEvent", "SUnitBornEvent"):
            if hallucinated(event):
                return
            owner = event["m_controlPlayerId"]
            name = event["m_unitTypeName"].decode("utf-8", "replace")
            self.live[tag] = owner, name
        elif tag not in self.live:
            return
        elif kind == "SUnitTypeChangeEvent":
            owner = self.live[tag][0]
            name = event["m_unitTypeName"].decode("utf-8", "replace")
            self.live[tag] = owner, name
        elif kind == "SUnitOwnerChangeEvent":
            owner, name = event["m_controlPlayerId"], self.live[tag][1]
            self.live[tag] = owner, name
        elif kind == "SUnitDiedEvent":
            self.dead[tag] = self.live.pop(tag)
            owner, name = self.dead[tag]
            killer = event.get("m_killerPlayerId")
            source = event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle")
            unit = self.live.get(source) or self.dead.get(source)
            if (owner not in self.seen or killer not in self.seen or name in OMIT or tag == source
                    or not unit or unit[0] != killer or name.endswith("Dummy")):
                return
            t = event["_gameloop"]
            if owner == killer:
                self.friendly.append([t, owner, name, event.get("m_x"), event.get("m_y"), unit[1],
                                 f"{source[0]}.{source[1]}", f"{tag[0]}.{tag[1]}"])
            else:
                key = t, killer, f"{source[0]}.{source[1]}"
                if key not in self.enemy:
                    self.enemy[key] = dict(weapon=unit[1], casualties=[])
                self.enemy[key]["casualties"].append(
                    [name, f"{tag[0]}.{tag[1]}", event.get("m_x"), event.get("m_y")]
                )
            return
        else:
            return
        if owner in self.seen:
            self.seen[owner].add(name)

    def multikills(self):
        """Opposing kills credited to one unit on one loop, regardless of friendly fire."""
        return [
            dict(tick=tick, killer=killer, source=source, **group)
            for (tick, killer, source), group in self.enemy.items()
            if len(group["casualties"]) > 1
        ]

    def result(self):
        if not any(self.seen.values()):
            raise ValueError("No player units in tracker")
        rows = []
        for row in self.friendly:
            group = self.enemy.get((row[0], row[1], row[6]))
            rows.append(row + [len(group["casualties"]) if group else 0])
        return [sorted(self.seen[1]), sorted(self.seen[2]), rows]


def track(events):
    tracker = Tracker()
    for event in events:
        tracker.observe(event)
    return tracker.result()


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
