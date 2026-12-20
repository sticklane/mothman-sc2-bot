"""Incremental local replay archive. Only tracker data is decoded."""

import hashlib
import json
import os
import sqlite3
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from play_review import TRACKER_VERSION, encode, parse, save, separate_warp_ins

HOME = Path.home()
OUTPUT = HOME / "sc2-local-arena/eval-loop/runtime/play"
VERSION = TRACKER_VERSION


def paths(roots):
    for root in roots:
        for parent, dirs, files in os.walk(root):
            dirs[:] = sorted(
                d
                for d in dirs
                if d not in {".jj", ".git", ".ssh", ".aws", "node_modules"}
            )
            for name in files:
                if name.lower().endswith(".sc2replay"):
                    p = Path(parent) / name
                    if not p.is_symlink():
                        yield p


def digest(p):
    with p.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def cache_game(path, key, out):
    game = parse(path)
    save(out / (key + ".js"), f"storeGame({encode(key)},{encode(game)})")
    return game


def unpack(task):
    path, key, out = task
    try:
        game = cache_game(path, key, out)
        return key, "ready" if len(game["bases"]) == 2 else "scenario", ""
    except Exception as exc:  # noqa: BLE001 - keep a record for every unreadable replay
        return key, "error", f"{type(exc).__name__} {str(exc)[:130]}"


def connect(out):
    out.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(out / "archive.sqlite", timeout=60)
    db.executescript("""
    pragma journal_mode=wal;
    create table if not exists files(path text primary key,size integer,mtime integer,sha text);
    create table if not exists games(sha text primary key,status text,error text,version integer);
    create index if not exists by_sha on files(sha);
    """)
    return db


def inventory(db, roots):
    cache = {
        name: (size, stamp, key)
        for name, size, stamp, key in db.execute("select * from files")
    }
    seen = {}
    for path in paths(roots):
        try:
            s = path.stat()
            row = cache.get(str(path))
            key = (
                row[2]
                if row and row[:2] == (s.st_size, s.st_mtime_ns)
                else digest(path)
            )
            if not row or key != row[2] or s.st_mtime_ns != row[1]:
                db.execute(
                    "insert or replace into files values(?,?,?,?)",
                    (str(path), s.st_size, s.st_mtime_ns, key),
                )
            if key not in seen or "/eval-loop/runtime/runs/" in str(path):
                seen[key] = path
        except OSError as exc:
            print("Read error", path, exc, flush=True)
    db.commit()
    return seen


def migrate_warp_ins(db, out):
    # Version 1 already stored the completion loop and death flag, so the
    # archive can be repaired without decoding each source replay again.
    updated = 0
    rows = db.execute("select sha,status from games where version=1").fetchall()
    for key, status in rows:
        if status != "error":
            try:
                game = load(out, key)
            except (OSError, ValueError, IndexError):
                continue  # Schedule a fresh decode below.
            if separate_warp_ins(game):
                save(out / (key + ".js"), f"storeGame({encode(key)},{encode(game)})")
                updated += 1
        db.execute("update games set version=2 where sha=?", (key,))
    db.commit()
    if rows:
        print(updated, "replays with warp-ins corrected", flush=True)


def scan(out=OUTPUT, roots=(HOME,), workers=6):
    db = connect(out)
    migrate_warp_ins(db, out)
    index = inventory(db, roots)
    # An arena directory can move between inventory and decode. If the same
    # replay is available again, retry it without reprocessing invalid games.
    known = {
        k: status
        for k, status in db.execute(
            """select sha,status from games where version=?
               and not (status='error' and coalesce(error,'') like 'FileNotFoundError %')""",
            (VERSION,),
        )
    }
    tasks = [
        (path, k, out)
        for k, path in index.items()
        if k not in known or (known[k] != "error" and not (out / (k + ".js")).exists())
    ]
    tasks.sort(
        key=lambda t: (
            "/eval-loop/runtime/runs/" not in str(t[0]),
            "pro_corpus" not in str(t[0]),
            str(t[0]),
        )
    )
    print(len(index), "unique", len(tasks), "new", flush=True)
    if tasks:
        with ProcessPoolExecutor(max_workers=workers) as pool:
            for i, result in enumerate(pool.map(unpack, tasks, chunksize=4)):
                db.execute(
                    "insert or replace into games values(?,?,?,?)", (*result, VERSION)
                )
                if i % 50 == 0:
                    db.commit()
                if i % 1000 == 0:
                    print(i, result[1], flush=True)
        db.commit()
    print(
        db.execute("select status,count(*) from games group by status").fetchall(),
        flush=True,
    )
    db.close()


def load(out, key):
    return json.loads((out / (key + ".js")).read_text().split(",", 1)[1][:-1])


if __name__ == "__main__":
    os.nice(10)
    scan()
