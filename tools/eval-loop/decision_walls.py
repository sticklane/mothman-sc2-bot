"""Compare opening Terran building spacing independently of combat scores."""

import json
import sqlite3
from collections import defaultdict
from contextlib import closing
from math import dist
from pathlib import Path
from statistics import median

from play_review import FPS, encode, peer_priority, save
from replay_archive import load

VERSION = 1
CUTOFF = round(180 * FPS)


def spacing(game, side):
    """Measure the smallest gap needed to connect the first three footprints."""
    if game["end"] < CUTOFF:
        return {"status": "Short replay"}
    base = game["bases"][str(side)]
    home = [v + 0.5 for v in base[1:]]
    ours = [b for b in game["buildings"] if b[1] == side and b[0] <= CUTOFF]
    depots = [b for b in ours if b[2] == "SupplyDepot"][:2]
    barracks = next((b for b in ours if b[2] == "Barracks"), None)
    if not barracks or len(depots) != 2:
        return {"status": "Missing start"}
    pieces = [depots[0], barracks, depots[1]]
    # Tracker drops the half tile from odd building centers. Use the original
    # placements only while all three sites coexist, including construction.
    t = max(b[0] for b in pieces)
    if any(b[6] is not None and b[6] <= t for b in pieces) or any(
        tick <= t and player == side and change == "Barracks → BarracksFlying"
        for tick, player, change in game["upgrades"]
    ):
        return {"status": "Lost or lifted"}
    points = [
        [b[3] + r % 1, b[4] + r % 1, r, b[0]] for b, r in zip(pieces, [1, 1.5, 1])
    ]
    gaps = sorted(
        max(abs(x - X), abs(y - Y)) - a - b
        for i, (x, y, a, _) in enumerate(points)
        for X, Y, b, _ in points[:i]
    )
    if gaps[0] < 0:
        return {"status": "Conflicting footprints"}
    opening = ""
    if game["bases"][str(3 - side)][0] == "Z":

        def start(kind):
            return min(
                (
                    b[0]
                    for b in game["buildings"]
                    if b[1] != side and b[2] == kind and 0 < b[0] <= t
                ),
                default=t + 1,
            )

        pool, hatch = start("SpawningPool"), start("Hatchery")
        if pool < hatch:
            opening = "Early pool" if pool <= 30 * FPS else "Pool first"
        elif hatch <= t:
            opening = "Hatch first"
        else:
            opening = "Unknown"
    return {
        "status": "Placed",
        "points": points,
        "tick": t,
        "gap": gaps[1],
        "home": home,
        "remote": dist(home, points[1][:2]) > 28,
        "opening": opening,
    }


def collect(db, out, folder):
    with closing(sqlite3.connect(folder / "walls.sqlite", timeout=30)) as cache:
        cache.execute(
            "create table if not exists walls(sha text primary key,stamp text,body text)"
        )
        games = db.execute("""select sha,stamp,source,split,map,year,baseBuild,modified
          from games join game_builds using(sha)
          where error='' and split in ('train','validation') and source in ('loop','archive','pro')
          and exists(select 1 from sides where sides.sha=games.sha and matchup like 'Tv%')
          order by modified desc""")
        for i, (sha, stamp, src, split, map_name, year, build, modified) in enumerate(
            games
        ):
            token = f"{VERSION}:{stamp}"
            row = cache.execute(
                "select body from walls where sha=? and stamp=?", (sha, token)
            ).fetchone()
            if not row:
                g = load(out, sha)
                body = {
                    s: spacing(g, int(s)) for s, b in g["bases"].items() if b[0] == "T"
                }
                cache.execute(
                    "insert or replace into walls values(?,?,?)",
                    (sha, token, encode(body)),
                )
                if i % 200 == 0:
                    cache.commit()
            else:
                body = json.loads(row[0])
            for s, name, match, result, bot, other in db.execute(
                """select a.side,a.name,a.matchup,a.result,a.bot,b.bot
                from sides a join sides b using(sha) where a.sha=? and a.side!=b.side and a.matchup like 'Tv%'""",
                (sha,),
            ):
                yield dict(
                    **body[str(s)],
                    sha=sha,
                    side=s,
                    name=name,
                    match=match,
                    result=result,
                    outside=bool(bot and not other),
                    source=src,
                    split=split,
                    map=map_name,
                    year=year,
                    baseBuild=build,
                    modified=modified,
                )
        cache.commit()


def compare(rows):
    def key(r):
        return r["match"], r["opening"], r["remote"]

    pool = defaultdict(list)
    for r in rows:
        if r["source"] == "pro" and r["split"] == "train" and r["status"] == "Placed":
            pool[key(r)].append(r)
    for r in rows:
        if r["source"] == "pro" or r["status"] != "Placed":
            continue
        candidates = sorted(
            pool[key(r)],
            key=lambda p: (
                *peer_priority(r["baseBuild"], p),
                abs(p["tick"] - r["tick"]),
                p["sha"],
                p["side"],
            ),
        )
        peers = {}
        for p in candidates:
            peers.setdefault(p["sha"], p)
        refs = list(peers.values())
        exact = [p for p in refs if p["baseBuild"] == r["baseBuild"]]
        refs = (exact if len(exact) >= 3 else refs)[:8]
        if len(refs) >= 3:
            r["median"] = median(p["gap"] for p in refs)
            r["refs"] = [[p["sha"], p["side"]] for p in refs]


def versions(out):
    """Label evaluation builds from immutable job records, never a moving bookmark."""
    archive = out / "archive.sqlite"
    if not archive.exists():
        return {}
    revisions = {}
    with closing(sqlite3.connect(f"file:{archive}?mode=ro", uri=True)) as src:
        for sha, path in src.execute(
            "select sha,path from files where path like '%/eval-loop/runtime/runs/%' order by mtime"
        ):
            rel = path.split("/eval-loop/runtime/runs/", 1)[1].split("/")
            if len(rel) < 3 or rel[1] not in ("baseline", "candidate"):
                continue
            job = out.parent / "runs" / rel[0] / "job.json"
            if job.is_file():
                record = json.loads(job.read_text())
                revisions[sha] = [rel[1], record.get(rel[1], "unknown")]
    return revisions


def publish(db, out, folder):
    rows = list(collect(db, out, folder))
    compare(rows)
    jobs = versions(out)
    for r in rows:
        if r["source"] == "loop":
            r["lane"], r["revision"] = jobs.get(r["sha"], ["unknown", "unknown"])
    save(folder / "walls.json", encode(rows))
    public = [
        r
        for r in rows
        if r["source"] == "loop"
        and r["outside"]
        or r["source"] == "pro"
        and r["split"] == "train"
        and r["status"] == "Placed"
    ]
    template = Path(__file__).with_name("decision_walls.html").read_text()
    save(folder / "walls.html", template.replace("/*OPENINGS*/", encode(public)))
    return rows
