"""Publish the replay evidence, engine practice set and offline damage forecast."""

import argparse
import fcntl
import json
import logging
import os
import re
import sqlite3
import time
from collections import defaultdict
from contextlib import closing
from pathlib import Path

from decision_mining import connect, ingest
from decision_pairs import compare
from decision_risk import train
from play_library import DRILLS, OFFENSE
from play_review import BASE, FPS, encode, save
from replay_archive import OUTPUT, load

CATALOG = Path(__file__).resolve().parent.parent / "arena-scenarios.json"
if not CATALOG.exists():
    CATALOG = Path.home() / "repos/mothman-sc2-bot/tools/arena-scenarios.json"


def practice(db, folder, catalog):
    # One vote per game. Holdouts, self-play and incomplete windows cannot vote.
    rows = db.execute("""select sha,side,seq,tick,matchup,role,threat,result,gap,refs
       from pairs join cases using(sha,side,seq) join sides using(sha,side)
       join games using(sha) where gap>0 and split='train' and bot
       and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
       and (role in ('defend','raid') or role='field' and gap>=3 or role='economy' and gap>=2)
       order by modified desc,seq""")
    groups = defaultdict(dict)
    for sha, side, seq, t, match, role, threat, result, gap, refs in rows:
        phase = "opening" if t < 240 * FPS else "later"
        groups[match, role, threat, phase].setdefault(
            sha, (sha, side, t, seq, result, gap, refs)
        )
    queue = []
    picks = {}
    templates = {s["id"]: s for s in json.loads(catalog.read_text())["scenarios"]}
    for (match, role, threat, phase), games in sorted(
        groups.items(), key=lambda x: -len(x[1])
    ):
        if len(games) < 3:
            continue
        routes = {"defend": DRILLS, "raid": OFFENSE}.get(role, {})
        ids = []
        examples = []
        for win in (True, False):
            case = next((v for v in games.values() if (v[4] == 1) == win), None)
            if case:
                examples.append([*case[:6], json.loads(case[6])])
        for name in routes.get((match, threat), []):
            if name not in templates:
                continue
            if phase == "later" and ("12pool" in name or "wall" in name):
                continue
            ids.append(name)
            picks.setdefault(
                name,
                {
                    "games": len(games),
                    "match": match,
                    "threat": threat,
                    "phase": phase,
                    "example": examples[0][:3],
                    "refs": examples[0][-1],
                },
            )
        queue.append(
            {
                "match": match,
                "role": role,
                "threat": threat,
                "phase": phase,
                "games": len(games),
                "wins": sum(v[4] == 1 for v in games.values()),
                "examples": examples,
                "ids": ids,
            }
        )
    save(folder / "practice.json", encode(picks))
    save(
        folder / "arena.json",
        encode(
            {
                "schema_version": 3,
                "notes": "Existing tactical fixtures selected by recurring matched deficits.",
                "scenarios": [templates[k] for k in picks],
            }
        ),
    )
    return queue


SCHEDULE = re.compile(r"\[SCBOT_STATE\] f=(\d+) .*?sched=\(([^)]*)\)")
ORDERS = {"P": "nexus", "Z": "hatchery", "T": "command-center"}


def expansion_delays(game, lines):
    """Pair repeated schedule entries with the next foundation, never infer a cause."""
    order = ORDERS[game["bases"]["1"][0]]
    plans = [
        int(t)
        for line in lines
        if (m := SCHEDULE.search(line))
        for t, actions in [m.groups()]
        if order in actions.split()
    ]
    starts = [r[0] for r in game["buildings"] if r[0] and r[1] == 1 and r[2] in BASE]
    previous = 0
    for i, start in enumerate([*sorted(starts), None], 2):
        times = [t for t in plans if previous < t <= (start or game["end"])]
        if times:
            yield [i, times[0], start, len(times)]
        previous = start


def diagnostics(out, db):
    rows = {}
    root = out.parent / "runs"
    with closing(
        sqlite3.connect(f"file:{out / 'archive.sqlite'}?mode=ro", uri=True)
    ) as archive:
        for summary in sorted(root.glob("*/*/summary.json")):
            for m in json.loads(summary.read_text()).get("matches", []):
                if not m.get("our_log_path") or not m.get("replay_path"):
                    continue
                log = Path(m["our_log_path"]).resolve()
                if (
                    not log.is_relative_to(summary.parent.resolve())
                    or not log.is_file()
                ):
                    continue
                key = archive.execute(
                    "select sha from files where path=?", (m["replay_path"],)
                ).fetchone()
                if (
                    not key
                    or not db.execute(
                        """select 1 from games join sides using(sha)
                       where sha=? and side=1 and name=? and bot and split='train'""",
                        (key[0], m["bot1"]),
                    ).fetchone()
                ):
                    continue
                with log.open(errors="replace") as f:
                    delays = list(expansion_delays(load(out, key[0]), f))
                if delays:
                    rows[key[0]] = delays
    return rows


def report(db):
    stats = dict(
        db.execute("""select case when error!='' then 'unreadable' else source end k,count(*)
        from games group by k""")
    )
    stats["references"] = db.execute(
        "select count(*) from games where source='pro' and split='train' and error=''"
    ).fetchone()[0]
    stats["windows"] = db.execute("select count(*) from cases").fetchone()[0]
    stats["scored"] = db.execute("select count(gap) from pairs").fetchone()[0]
    stats["simultaneous"] = (
        db.execute("""select count(distinct sha) from cases where role='defend'
           and json_extract(context,'$.parallel[0]')>0""").fetchone()[0]
    )
    featured = db.execute("""select sha,side,seq from pairs join cases using(sha,side,seq)
        join games using(sha) join sides using(sha,side)
        where gap>=3 and result=1 and bot and split='train' and source='loop'
        and role='defend' and json_extract(context,'$.parallel[0]')>0
        and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by modified desc,gap desc,seq limit 1""").fetchone()
    stats["featured"] = list(featured) if featured else None
    return stats


def sync(out=OUTPUT, force=False):
    folder = out / "decisions"
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "sync.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        db = connect(folder)
        try:
            dirty = folder / "pending"
            retry = dirty.exists()
            dirty.touch()
            updates = ingest(db, out)
            matches = compare(db, folder)
            inputs = folder / "inputs.json"
            stamp = encode(
                [
                    CATALOG.stat().st_mtime_ns,
                    [
                        [str(p.relative_to(out.parent)), p.stat().st_mtime_ns]
                        for p in sorted((out.parent / "runs").glob("*/*/summary.json"))
                    ],
                ]
            )
            if (
                force
                or not inputs.exists()
                or inputs.read_text() != stamp
                or retry
                or updates
                or matches
                or not (folder / "review.js").exists()
            ):
                queue = practice(db, folder, CATALOG)
                logs = diagnostics(out, db)
                stats = report(db)
                try:
                    risk = train(db, folder)
                except ModuleNotFoundError as exc:
                    if exc.name != "torch":
                        raise
                    logging.getLogger(__name__).warning(
                        "Install PyTorch for offline forecasts"
                    )
                    risk = {}
                save(
                    folder / "review.js",
                    "const REVIEW="
                    + encode(
                        {"queue": queue, "logs": logs, "stats": stats, "risk": risk}
                    ),
                )
                save(inputs, stamp)
                print(stats, risk.get("validation"), flush=True)
            save(
                folder / "index.html",
                Path(__file__).with_name("decision_review.html").read_text(),
            )
            dirty.unlink()
        finally:
            db.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    os.nice(10)
    while True:
        try:
            sync(force=not args.watch)
        except Exception:
            if not args.watch:
                raise
            logging.getLogger(__name__).exception("Decision review failed")
        if not args.watch:
            break
        time.sleep(120)
