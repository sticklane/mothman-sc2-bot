"""Compare dated ladder appearances to the decision library without changing its splits."""

import argparse
import hashlib
import json
import os
import sqlite3
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from pathlib import Path
from statistics import median

from build_paths import BuildPaths, difference, steps
from decision_mining import extract
from decision_pairs import References, contact_history, distance, grade, signature
from local_comparison import Comparisons, inventory, opening_at, worker_intervals
from play_review import encode, parse, profile, save, standard_start
from production_review import snapshot
from replay_archive import load
from scorecard import ENGINES, utc_time
from situation_exposure import shape
from situations import WINDOW


def roster(snapshot):
    games = defaultdict(list)
    for name, account in snapshot["bots"].items():
        seen = set()
        for g in account["games"]:
            if g["id"] in seen or utc_time(g["started"]) < utc_time(account["since"]):
                raise ValueError(f"Duplicate or pre-switch game for {name}")
            seen.add(g["id"])
            games[g["id"]].append(
                dict(
                    g,
                    bot=name,
                    engine=ENGINES[name],
                    rush=name.endswith(("R", "C")),
                    upload=account["updated"],
                )
            )
    return games


def versions(games, folder, at):
    """Label the last verified upload by game start, even for inherited accounts."""
    releases = defaultdict(dict)
    for path in folder.glob("[0-9]*.json"):
        check = json.loads(path.read_bytes())
        if utc_time(check["at"]) > utc_time(at):
            continue
        for b in check["bots"]:
            if b.get("md5") and b.get("updated"):
                releases[b["name"]][utc_time(b["updated"])] = b["md5"]
    for group in games.values():
        for g in group:
            start = utc_time(g["started"])
            uploads = releases[g["bot"]]
            t = max((v for v in uploads if v <= start), default=None)
            g["archive"] = uploads.get(t)
            g["version_start"] = t.isoformat() if t else None


def openings(game, side):
    return opening_at(game, side, 6 * WINDOW)


def gases(game, side):
    names = {
        "Extractor",
        "Assimilator",
        "Refinery",
        "ExtractorRich",
        "AssimilatorRich",
        "RefineryRich",
    }
    return [
        (done, death)
        for _, s, name, _, _, done, death, *_ in game["buildings"]
        if s == side and name in names and done is not None
    ]


def active(sites, t):
    return sum(start <= t and (end is None or t < end) for start, end in sites)


def lead_up(stream, tick, game, side):
    """Samples and tracker events strictly before a large loss. No effect on matching."""
    start = tick - 2 * WINDOW
    workers = {"Drone", "Probe", "SCV"}
    births = Counter(
        name
        for t, s, name, *_ in game["born"]
        if s == side and start <= t < tick and name not in workers
    )
    return {
        "samples": [v for v in stream if start <= v[0] < tick],
        "type_events": births,
        "ready": Counter(
            name
            for _, s, name, _, _, done, death, *_ in game["buildings"]
            if s == side
            and done is not None
            and done <= start
            and (death is None or death >= tick)
        ),
    }


def read_game(task):
    path, entries = task
    streams = defaultdict(list)

    def record(e):
        if e["_event"].endswith("SPlayerStatsEvent"):
            scores = e["m_stats"]
            streams[e["m_playerId"]].append(
                (
                    e["_gameloop"],
                    scores["m_scoreValueWorkersActiveCount"],
                    scores["m_scoreValueMineralsUsedCurrentArmy"]
                    + scores["m_scoreValueVespeneUsedCurrentArmy"],
                    scores["m_scoreValueMineralsCurrent"],
                    scores["m_scoreValueVespeneCurrent"],
                    (scores["m_scoreValueFoodMade"] - scores["m_scoreValueFoodUsed"])
                    / 4096,
                )
            )

    game = parse(path, on_tracker_event=record)
    sha = hashlib.sha256(path.read_bytes()).hexdigest()
    if not standard_start(game) or game["speed"] != 4:
        raise ValueError(f"Unsupported start in {path}")
    cases = list(extract(game, full_game=True))
    for g in entries:
        side = game["names"].index(g["bot"]) + 1
        if game["names"][2 - side] != g["opponent"]:
            raise ValueError(f"Roster mismatch in {path}")
        g.update(
            sha=sha,
            side=side,
            baseBuild=game["build"],
            map=game["map"],
            matchup=profile(game, side)["match"],
            end=game["end"],
            openings=openings(game, side),
            paths=list(steps(game, side)),
            windows=[],
        )
        sites = gases(game, side)
        for seq, (s, tick, x, y, ctx, outcome) in enumerate(cases):
            if s == side:
                if ctx["role"] == "economy":
                    ctx["stock"] = inventory(game, side, tick)
                    ctx["opening"] = (
                        opening_at(game, side, tick)
                        if tick < 6 * WINDOW
                        else g["openings"]
                    )
                g["windows"].append(
                    {
                        "sha": sha,
                        "side": s,
                        "seq": seq,
                        "tick": tick,
                        "x": x,
                        "y": y,
                        "role": ctx["role"],
                        "threat": ctx["threat"],
                        "matchup": g["matchup"],
                        "baseBuild": game["build"],
                        "context": encode(ctx),
                        "outcome": outcome,
                        "lead": lead_up(streams[side], tick, game, side)
                        if ctx["role"] == "defend" and outcome["worker"][0] >= 8
                        else None,
                        "gas_sites": active(sites, tick),
                        "prior": [
                            snapshot(streams[player], tick - 2 * WINDOW)
                            for player in (side, 3 - side)
                        ],
                        "states": [
                            [
                                snapshot(streams[player], t)
                                for player in (side, 3 - side)
                            ]
                            for t in (tick - 1, min(game["end"], tick + WINDOW))
                        ],
                        "complete": tick + WINDOW <= game["end"],
                    }
                )
        g["windows"] = list(
            contact_history(sorted(g["windows"], key=lambda r: r["tick"]))
        )
    return entries


def library(play):
    db_path = play / "decisions/decisions.sqlite"
    with closing(
        sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True)
    ) as db:
        db.row_factory = sqlite3.Row
        refs = References(
            contact_history(
                db.execute("""
            select c.*,s.matchup,b.baseBuild,b.year from cases c
            join sides s using(sha,side) join game_builds b using(sha)
            join games g using(sha)
            where g.source='pro' and g.split='train' and g.error='' and c.complete=1
            order by c.sha,c.tick,c.seq""")
            )
        )
    keys = {p[1]: p[-2]["year"] for rows in refs.index.values() for p in rows}
    local = Comparisons()
    paths = BuildPaths()
    builds = {}
    for key in sorted(keys):
        game = load(play, key)
        paths.add(key, game)
        local.add(key, dict(game, year=keys[key]))
        for side in (1, 2):
            builds[key, side] = openings(game, side), gases(game, side)
    return refs, builds, local, paths


def structural(refs, builds, g, row, ctx):
    """Cross-patch worker output is descriptive only. Never pass it to grade()."""
    t = row["tick"]
    if t < 6 * WINDOW or "Unknown" in g["openings"]:
        return
    key = signature(g["matchup"], t, ctx)
    choices = []
    for _, sha, side, _, other, result in refs.index.get(key, []):
        if sha == g["sha"] or builds[sha, side][0] != g["openings"]:
            continue
        d = distance(ctx, other)
        if d is not None:
            choices.append((d, -other["year"], sha, side, result["workers"]))
    peers = {}
    for _, year, sha, side, workers in sorted(choices):
        peers.setdefault(sha, [side, -year, workers, active(builds[sha, side][1], t)])
        if len(peers) == 8:
            break
    if len(peers) >= 3:
        return {
            "peers": peers,
            "gas_sites": median(p[3] for p in peers.values()),
            "workers": median(p[2] for p in peers.values()),
        }


def compare(g, refs, builds, local, paths):
    by_time = defaultdict(list)
    for step in g.pop("paths"):
        step["peers"] = paths.find(g["sha"], g["matchup"], g["baseBuild"], step)
        step["difference"] = difference(step, step["peers"])
        by_time[step["tick"] // WINDOW].append(step)
    for r in g["windows"]:
        if r["role"] == "economy" and r["tick"] // WINDOW in by_time:
            r["paths"] = by_time[r["tick"] // WINDOW]
        ctx = json.loads(r["context"])
        role = r["role"]
        if r["complete"] and role != "loss":
            r["local"] = local.find(
                g["sha"], g["matchup"], r["tick"], ctx, g["baseBuild"]
            )
            r["worker_intervals"] = worker_intervals(role, r["outcome"])
            peers = refs.choose(r)
            r["grade"] = grade(role, r["threat"], r["outcome"], peers, g["baseBuild"])
            detail = shape(g["matchup"], r["tick"], ctx)
            r["peers"] = [
                {
                    "sha": sha,
                    "side": side,
                    "tick": t,
                    "year": c["year"],
                    "build": c["baseBuild"],
                    "exact": detail == shape(g["matchup"], t, c),
                    "context": c,
                    "outcome": y,
                }
                for _, sha, side, t, _, c, y in peers
            ]
            if role == "economy" and not r["grade"]:
                r["structural"] = structural(refs, builds, g, r, ctx)
        r["context"] = ctx
        for key in ("sha", "side", "matchup", "baseBuild"):
            del r[key]
    return g


def render(data, output, review=None):
    """Keep reference IDs and outcomes in the page, full evidence in JSON."""
    games = []
    for g in data["games"]:
        link = f"https://aiarena.net/matches/{g['id']}/"
        if review:
            local = review / f"{g['id']}-{g['side']}.html"
            if local.is_file():
                link = os.path.relpath(local, output.parent)
        rows = []
        for w in g["windows"]:
            peers = [
                {k: v for k, v in p.items() if k != "context"}
                for p in w.get("peers", [])
            ]
            rows.append(dict(w, peers=peers))
        games.append(dict(g, windows=rows, review=link))
    template = Path(__file__).with_suffix(".html").read_text()
    save(output, template.replace("__REPORT__", encode(dict(data, games=games))))


def partition(games):
    """Keep confirmed pregame failures separate. Missing played games still fail."""
    failed = []
    played = {}
    for mid, entries in games.items():
        if all(
            g.get("cause") == "INITIALIZATION_FAILURE"
            and g.get("result") == "NONE"
            and g.get("delta") == 0
            for g in entries
        ):
            failed.append(entries)
        else:
            played[mid] = entries
    return played, failed


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("ratings", "replays", "play", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--html", type=Path)
    p.add_argument("--review", type=Path)
    args = p.parse_args()
    snapshot = json.loads(args.ratings.read_bytes())
    games = roster(snapshot)
    versions(games, args.play.parent / "ratings", snapshot["at"])
    games, failures = partition(games)
    tasks = [(args.replays / f"{i}.SC2Replay", entries) for i, entries in games.items()]
    with ProcessPoolExecutor(args.jobs) as pool:
        views = [g for group in pool.map(read_game, tasks) for g in group]
    refs, builds, local, paths = library(args.play)
    data = {
        "at": snapshot["at"],
        "baseline": snapshot["baseline"],
        "pro_games": len(builds) // 2,
        "failed_starts": failures,
        "games": [compare(g, refs, builds, local, paths) for g in views],
    }
    save(args.output, encode(data))
    if args.html:
        render(data, args.html, args.review)
    print(
        len(games), "games,", len(views), "appearances,", data["pro_games"], "pro games"
    )


if __name__ == "__main__":
    main()
