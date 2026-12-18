"""Measure where a group of evacuating workers was sent relative to visible fire."""

import argparse
import hashlib
import json
import math
import shutil
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

import observe_workers

# Cyclone and worker radii, range and speed from sc2-game-constants.rkt.
# This is the tested ground pursuit estimate, without terrain or lock-on.
CYCLONE = 692
REACH = 6 + 0.75 + 0.375 + 4.13 * 2.14


def read(path):
    return json.loads(path.read_text())


def checked(path, digest):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"changed file {path}")
    return data


def stage(dest, folders):
    from escape_review import ARMS, aggregate, compare

    sys.path.append(str(Path.home() / "sc2-local-arena/pylibs"))
    scenarios = defaultdict(list)
    seen = set()
    versions = set()
    for folder in folders:
        pair = compare(folder)
        versions.add(tuple(pair[a]["snapshot"] for a in ARMS))
        for a in ARMS:
            digest = pair[a]["sha256"]
            if digest in seen:
                raise ValueError(f"duplicate replay in {folder}")
            seen.add(digest)
        scenarios[pair["baseline"]["scenario"]].append(pair)
    if len(versions) != 1:
        raise ValueError("use one pair of versions")
    for pairs in scenarios.values():
        aggregate(pairs)
    dest.mkdir()
    for script in (__file__, observe_workers.__file__):
        shutil.copyfile(script, dest / Path(script).name)
    jobs = []
    for pairs in scenarios.values():
        for pair in pairs:
            if not pair["matched"]:
                continue
            for arm in ARMS:
                trace = pair[arm]
                group = trace["first_group_redirect"]
                if not group:
                    continue
                source = Path(trace["replay"])
                arena = read(Path(pair["folder"]) / arm / "arena.json")
                name = trace["sha256"]
                (dest / (name + ".SC2Replay")).write_bytes(checked(source, name))
                jobs.append(
                    {
                        "arm": arm,
                        "folder": pair["folder"],
                        "sha": name,
                        "group": group,
                        "level": Path(arena["map"]).name,
                        "map_sha256": arena["map_sha256"],
                    }
                )
    (dest / "jobs.json").write_text(json.dumps(jobs))
    print(f"{len(jobs)} replays with a group redirect in matched games")


def capture(src, maps, out, shards, index):
    if not 0 <= index < shards:
        raise ValueError("expected a zero-based shard index")
    for job in read(src / "jobs.json")[index::shards]:
        name = job["sha"]
        if len(name) != 64 or any(c not in "0123456789abcdef" for c in name):
            raise ValueError("invalid replay hash")
        replay = src / (name + ".SC2Replay")
        checked(replay, name)
        level = checked(maps / Path(job["level"]).name, job["map_sha256"])
        tick = job["group"]["loop"] - 1
        with (
            tempfile.TemporaryDirectory() as tmp,
            observe_workers.client(Path("/root/StarCraftII"), tmp) as rpc,
        ):
            (frame,) = observe_workers.observe(
                rpc, replay, level, {"side": 1}, sample_ticks=[tick], exact=True
            )
        (out / (name + ".json")).write_text(
            json.dumps(
                {"sha": name, "tick": frame["tick"], "enemies": frame["enemies"]}
            )
        )


def report(jobs, out):
    groups = defaultdict(dict)
    for job in jobs:
        sample = read(out / (job["sha"] + ".json"))
        group = job["group"]
        if sample["sha"] != job["sha"] or sample["tick"] != group["loop"] - 1:
            raise ValueError("wrong replay or observation loop")
        distances = [
            math.dist([x, y], group["point"])
            for kind, x, y, _ in sample["enemies"]
            if kind == CYCLONE
        ]
        if len(distances) == 1:
            groups[job["folder"]][job["arm"]] = distances[0]
    pairs = {k: v for k, v in groups.items() if set(v) == {"baseline", "candidate"}}
    return {
        "replays": len(jobs),
        "both_observed": len(pairs),
        "reach": REACH,
        "beyond": {
            a: sum(p[a] > REACH for p in pairs.values()) if pairs else None
            for a in ("baseline", "candidate")
        },
        "distances": pairs,
    }


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest="mode", required=True)
    for mode in ("stage", "capture", "report"):
        p = sub.add_parser(mode)
        p.add_argument("input", type=Path)
        if mode == "stage":
            p.add_argument("folders", nargs="+", type=Path)
        else:
            p.add_argument("out", type=Path)
            if mode == "capture":
                p.add_argument("maps", type=Path)
                p.add_argument("--shards", type=int, default=1)
                p.add_argument("--index", type=int, default=0)
    args = cli.parse_args()
    if args.mode == "stage":
        stage(args.input, args.folders)
    elif args.mode == "capture":
        capture(args.input, args.maps, args.out, args.shards, args.index)
    else:
        print(json.dumps(report(read(args.input / "jobs.json"), args.out), indent=2))


if __name__ == "__main__":
    main()
