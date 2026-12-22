"""Cache the eligible pro archive with the same loss accounting as ladder games."""

import hashlib
import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import WORKERS, ReplayCueError, _streams
from pro import _replay_tools
from loss_sources import loss_sources, production, source_type
from loss_tracker import tracker
from play_review import FPS, encode, save
from volley_timing import inventory


def sides(path, sha, players):
    if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
        raise ValueError("Replay changed")
    try:
        with _streams(path) as (archive, _, protocol):
            events = protocol.decode_replay_tracker_events(archive.read_file("replay.tracker.events"))
            game = tracker(events, 1)
    except ReplayCueError:
        # New builds can precede the generated protocols. Use the same
        # versioned tracker reader as the professional replay library.
        tools = _replay_tools()
        stream = tools.StdlibMPQArchive(str(path)).read_file("replay.tracker.events")
        game = tracker(tools.StdlibS2Protocol.decode_replay_tracker_events(stream), 1)
    result = []
    for p in players:
        side = p["side"]
        deaths = ((t, ours == (side == 1), unit, source)
                  for t, ours, unit, source, *_ in game["deaths"])
        sources = loss_sources(deaths, [])["sources"]
        # Keep a location for replay links. Prefer a worker when one shot
        # killed several units on the same loop.
        points = {}
        for sec, ours, unit, source, x, y, *_ in game["deaths"]:
            if ours == (side == 1):
                key = source_type(source), round(sec * FPS)
                if key not in points or unit in WORKERS:
                    points[key] = (x, y)
        for name, stats in sources.items():
            for hit in stats["timeline"]:
                hit.extend(points[name, hit[0]])
        result.append({
            "key": sha, "side": side, "name": p["name"], "enemy": p["opp"],
            "year": p["year"], "patch": p["patch"], "map": p["map"],
            "matchup": p["match"], "opening": p["opening"], "end": p["end"],
            "seen": production(game["births"], ours=side == 2),
            "events": {k: v["timeline"] for k, v in sources.items()},
        })
    if {g["side"] for g in result} != {1, 2} or len(result) != 2:
        raise ValueError("Incomplete professional match")
    return result


def read_job(job):
    path, sha, players, cache, stamp = job
    try:
        target = cache / (sha + ".json")
        digest = hashlib.sha256((stamp + encode(players)).encode()).hexdigest()
        if target.exists():
            try:
                cached = json.loads(target.read_text())
                if cached["digest"] == digest:
                    return cached["rows"], None
            except (KeyError, ValueError):
                pass
        rows = sides(path, sha, players)
        save(target, encode({"digest": digest, "rows": rows}))
        return rows, None
    except Exception as exc:
        return [], [sha, str(exc)]


def attacks(row):
    deaths = ((t, not ours, unit, source) for t, ours, unit, source, *_ in row["deaths"])
    sources = loss_sources(deaths, [])["sources"]
    return {
        "seen": production(row.get("births", []), ours=True),
        "events": {k: v["timeline"] for k, v in sources.items()},
    }


def references(root, cache):
    if not (root / "players.json").exists() or not (root / "archive.sqlite").exists():
        return {"games": [], "missing": 0, "errors": []}
    cache.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    for name in ("loss_tracker", "loss_sources", "pro_losses", "clips"):
        digest.update(Path(__file__).with_name(name + ".py").read_bytes())
    profiles = {}
    for p in json.loads((root / "players.json").read_text())["rows"]:
        profiles.setdefault(p["key"][3:], []).append(p)
    files = inventory(root)
    jobs = [(path, sha, profiles[sha], cache, digest.hexdigest())
            for sha, _, path in files if path]
    report = {"games": [], "missing": len(files) - len(jobs), "errors": []}
    with ProcessPoolExecutor(max_workers=3) as pool:
        for rows, error in pool.map(read_job, jobs, chunksize=8):
            report["games"].extend(rows)
            if error:
                report["errors"].append(error)
    return report
