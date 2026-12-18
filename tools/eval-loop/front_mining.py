"""Follow the same workers after simultaneous threats, including in wins."""

import argparse
import gzip
import json
from collections import defaultdict
from math import dist
from pathlib import Path

import observe_workers
from defense_vision import map_hashes, replay_map
from front_orders import RESPONSE, nearest
from loop import digest, read
from mining_return import GATHER, RETURN, local
from situations import RADIUS, WINDOW

# Gather and return abilities for SCV, Probe, Drone and generic harvest.
HARVEST = GATHER | RETURN
OFFSETS = tuple(range(0, WINDOW, RESPONSE))


def requests(rows):
    table = {}
    for r in rows:
        mid = r["mid"]
        game = table.setdefault(
            mid, {"mid": mid, "side": r["side"], "sha": r["sha"], "sample_ticks": set()}
        )
        if game["side"] != r["side"] or game["sha"] != r["sha"]:
            raise ValueError("conflicting replay")
        game["sample_ticks"].update(r["tick"] + offset for offset in OFFSETS)
    return [
        dict(game, sample_ticks=sorted(game["sample_ticks"])) for game in table.values()
    ]


def stage(arena, rows, dest):
    games = requests(rows)
    if not games:
        raise ValueError("no multi-site contacts")
    dest.mkdir()
    (dest / "out").mkdir()
    (dest / "contacts.json").write_text(json.dumps({"games": games}))
    observe_workers.stage(dest, arena, dest / "in")
    print(len(games), "games staged")


def follow(row, frames):
    """Reassign no worker after contact. Missing observations never count as idle."""
    ticks = [row["tick"] + d for d in OFFSETS]
    first = frames[ticks[0]]
    sites = {(int(x), int(y)): (x, y) for _, x, y, *_ in first["halls"]}
    xy = tuple(row["xy"])
    if xy not in sites:
        raise ValueError("missing hall at contact")
    tags = {w[0] for w in first["workers"] if nearest(w[1:3], sites) == xy}
    quiet = tags.copy()
    idle = tags.copy()
    samples = []
    # A review cue only. The last two samples may miss a passing threat.
    waiting = tags.copy()
    spare = []

    for t in ticks:
        workers = frames[t]["workers"]
        by_tag = {w[0]: w[3] for w in workers if w[0] in tags}
        if len({w[0] for w in workers}) != len(workers):
            raise ValueError("ambiguous worker tag")
        gathering = {k for k, v in by_tag.items() if v in HARVEST}
        empty = {k for k, v in by_tag.items() if v == 0}
        quiet &= by_tag.keys() - gathering
        idle &= empty
        samples.append([len(by_tag), len(gathering), len(empty)])
        if t in ticks[-2:]:
            room = sum(
                max(0, ideal - active)
                for _, x, y, active, ideal in frames[t]["halls"]
                if (int(x), int(y)) == xy
            )
            spare.append(room)
            if room and all(
                dist(u[1:3], sites[xy]) > RADIUS for u in frames[t]["enemies"]
            ):
                waiting &= {
                    w[0] for w in workers if w[0] in empty and local(w, sites[xy])
                }
            else:
                waiting.clear()

    return {
        "mid": row["mid"],
        "tick": row["tick"],
        "xy": row["xy"],
        "sampled": len(tags),
        "waiting": len(waiting),
        "spare": spare,
        "no_harvest": len(quiet),
        "idle": len(idle),
        "samples": samples,
    }


def measure(arena, data, folder):
    maps = map_hashes(arena)
    rows = data["parallel"]
    grouped = defaultdict(list)
    for row in rows:
        grouped[row["mid"]].append(row)
    tracks = []
    for game in requests(rows):
        mid = game["mid"]
        with gzip.open(folder / "out" / f"{mid}.json.gz") as f:
            capture = json.load(f)
        if (
            capture["game"] != game
            or capture["build"] != observe_workers.BUILD
            or capture["map_sha256"] != replay_map(folder, game, maps)
            or [f["tick"] for f in capture["frames"]] != game["sample_ticks"]
        ):
            raise ValueError(f"invalid worker observation for {mid}")
        frames = {f["tick"]: f for f in capture["frames"]}
        tracks.extend(follow(r, frames) for r in grouped[mid])
    return {"input_sha256": digest(data), "offsets": OFFSETS, "tracks": tracks}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("practice", type=Path)
    parser.add_argument("--stage", action="store_true")
    args = parser.parse_args()
    data = read(args.practice / "sites.json")
    folder = args.practice / "mining"
    if args.stage:
        stage(args.arena, data["parallel"], folder)
    else:
        report = measure(args.arena, data, folder)
        with (args.practice / "workers.json").open("x") as out:
            json.dump(report, out, allow_nan=False)
        print(len(report["tracks"]), "sites scored")
