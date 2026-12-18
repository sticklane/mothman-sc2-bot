"""Collect same-build AI Arena defense frames with fog of war enabled."""

import argparse
import fcntl
import gzip
import json
import shutil
import sqlite3
from contextlib import closing, contextmanager
from pathlib import Path

import observe_workers
from loop import read, sha
from replay_archive import load
from situation_exposure import ladder_replays

LOOKBACK = 45  # Approximately two seconds at 22.4 game loops per second.


@contextmanager
def database(arena):
    folder = arena.resolve() / "eval-loop/runtime/play/decisions"
    with (folder / "sync.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        if (folder / "pending").exists():
            raise ValueError("unfinished decision review")
        url = (folder / "decisions.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(url, uri=True)) as db:
            db.row_factory = sqlite3.Row
            db.execute("begin")
            yield db, folder.parent


def cases(db, replay):
    return list(
        db.execute(
            """
        select c.side,c.seq,tick,x,y,context,outcome,name,matchup,split,result
        from cases c join sides using(sha,side) join games using(sha)
        join game_builds using(sha)
        where sha=? and role='defend' and json_extract(context,'$.site')!='fallen base'
        and complete and split in ('train','validation') and source='archive'
        and error='' and bot and baseBuild=? and not exists (
            select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot
        ) order by tick,seq
    """,
            (replay, observe_workers.BUILD),
        )
    )


def request(mid, replay, rows):
    sides = {r["side"] for r in rows}
    if len(sides) != 1 or not sides <= {1, 2}:
        raise ValueError("expected one defending player")
    ticks = sorted({max(0, r["tick"] - lag) for r in rows for lag in (0, LOOKBACK)})
    return {
        "mid": mid,
        "side": sides.pop(),
        "sha": replay,
        "capture_forces": True,
        "sample_ticks": ticks,
    }


def verified(path, game, expected_map):
    with gzip.open(path) as stream:
        capture = json.load(stream)
    if (
        capture["game"] != game
        or capture["build"] != observe_workers.BUILD
        or capture["map_sha256"] != expected_map
    ):
        raise ValueError(f"wrong replay, player, build or map in {path}")
    frames = capture["frames"]
    if [r["tick"] for r in frames] != game["sample_ticks"] or any(
        "units" not in r for r in frames
    ):
        raise ValueError(f"incomplete observation schedule in {path}")
    return {r["tick"]: r["units"] for r in frames}


def map_hashes(arena):
    return {p.name: sha(p) for p in (arena / "maps").glob("*.SC2Map")}


def replay_map(folder, game, maps):
    import mpyq

    path = folder / "in" / f"{game['mid']}.SC2Replay"
    if sha(path) != game["sha"]:
        raise ValueError(f"replay bytes changed in {path}")
    raw = mpyq.MPQArchive(str(path)).read_file("replay.gamemetadata.json")
    name = Path(json.loads(raw)["MapName"]).name
    return maps[name]


def stage(arena, folder, reuse=None):
    games = []
    with database(arena) as (db, play):
        for mid, replay in ladder_replays(play):
            rows = cases(db, replay)
            if rows:
                games.append(request(mid, replay, rows))
    if not games:
        raise ValueError("no supported ladder defense replays")
    folder.mkdir()
    (folder / "contacts.json").write_text(json.dumps({"games": games}))
    observe_workers.stage(folder, arena, folder / "in")
    out = folder / "out"
    out.mkdir()
    if reuse:
        maps = map_hashes(arena)
        for game in games:
            name = f"{game['mid']}.json.gz"
            path = reuse / "out" / name
            if path.exists():
                verified(path, game, replay_map(folder, game, maps))
                shutil.copyfile(path, out / name)
    return games


def samples(arena, folder):
    """Reject missing games rather than silently changing the evaluation population."""
    games = read(folder / "in/contacts.json")["games"]
    if not games or any(
        len({g[k] for g in games}) != len(games) for k in ("mid", "sha")
    ):
        raise ValueError("empty or duplicate games")
    maps = map_hashes(arena)
    with database(arena) as (db, play):
        ids = dict(ladder_replays(play))
        for game in games:
            mid = game["mid"]
            replay = ids.get(mid)
            rows = cases(db, replay)
            if game != request(mid, replay, rows):
                raise ValueError(f"restage changed replay {mid}")
            frames = verified(
                folder / "out" / f"{mid}.json.gz", game, replay_map(folder, game, maps)
            )
            kills = load(play, replay)["kills"]
            for row in rows:
                tick = row["tick"]
                yield (
                    mid,
                    replay,
                    row,
                    frames[max(0, tick - LOOKBACK)],
                    frames[tick],
                    kills,
                )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--reuse", type=Path)
    args = parser.parse_args()
    jobs = stage(args.arena, args.folder, args.reuse)
    remaining = [
        g["mid"]
        for g in jobs
        if not (args.folder / "out" / f"{g['mid']}.json.gz").exists()
    ]
    print(f"{len(jobs)} replays, {len(remaining)} to capture")
    (args.folder / "remaining.txt").write_text("".join(f"{mid}\n" for mid in remaining))
