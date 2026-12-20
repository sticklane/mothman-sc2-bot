"""Compare two micro policies on identical defender observations."""

import argparse
import gzip
import hashlib
import json
import math
import shutil
import subprocess
from collections import Counter
from pathlib import Path

from play_review import save


def stage(dest, sources, start, stop):
    """Reuse the validated side-one manifests without modifying the original capture."""
    if not sources or not 0 <= start <= stop:
        raise ValueError("need defender captures and a valid window")
    games = []
    replays = []
    seen = set()
    for folder in sources:
        for game in json.loads((folder / "in/contacts.json").read_text())["games"]:
            replay = folder / f"in/{game['mid']}.SC2Replay"
            sha = hashlib.sha256(replay.read_bytes()).hexdigest()
            if game["side"] != 1 or sha != game["sha"] or sha in seen:
                raise ValueError(f"duplicate or mismatched defender replay at {folder}")
            seen.add(sha)
            ticks = [t for t in game["sample_ticks"] if start <= t <= stop]
            if not ticks:
                raise ValueError(f"no samples for {replay}")
            games.append(
                dict(game, mid=len(games), sample_ticks=ticks, wire_ticks=ticks)
            )
            replays.append(replay)
    if not games:
        raise ValueError("empty defender study")
    target = dest / "in"
    target.mkdir(parents=True)
    (dest / "out").mkdir()
    for mid, replay in enumerate(replays):
        shutil.copy(replay, target / f"{mid}.SC2Replay")
    shutil.copy(Path(__file__).with_name("observe_workers.py"), target)
    save(target / "contacts.json", json.dumps({"games": games}))


def compare(before, after, expected):
    changes = []
    frames = 0
    observed = 0
    for a, b, key in zip(before, after, expected, strict=True):
        folder, tick, sha = key
        if any((x["folder"], x["tick"]) != (folder, tick) for x in (a, b)):
            raise ValueError("different replay or frame")
        units = []
        for row in (a, b):
            tagged = {u["tag"]: u for u in row["units"]}
            if len(tagged) != len(row["units"]):
                raise ValueError("ambiguous defender tag")
            units.append(tagged)
        if units[0].keys() != units[1].keys():
            raise ValueError("different defenders")
        observed += bool(units[0])
        frames += 1
        for tag in sorted(units[0]):
            x, y = (dict(side[tag]) for side in units)
            old, new = x.pop("actions"), y.pop("actions")
            if x != y:
                raise ValueError("different unit state")
            if old != new:
                changes.append(dict(x, sha=sha, tick=tick, before=old, after=new))
    if not observed:
        raise ValueError("no matching defenders")
    return {
        "frames": frames,
        "with_defenders": observed,
        "changed_frames": len({(c["sha"], c["tick"]) for c in changes}),
        "changes": changes,
    }


def review(dest, builds, unit):
    games = json.loads((dest / "in/contacts.json").read_text())["games"]
    folders = [dest / "out" / str(g["mid"]) for g in games]
    for g, folder in zip(games, folders, strict=True):
        with gzip.open(folder.with_suffix(".json.gz")) as f:
            captured = json.load(f)
        if g["side"] != 1 or captured["game"] != g:
            raise ValueError(f"wrong defender capture at {folder}")
    expected = [
        (str(folder), t, g["sha"])
        for g, folder in zip(games, folders, strict=True)
        for t in g["wire_ticks"]
    ]
    driver = Path(__file__).with_name("defender-orders.rkt")
    for name, root in zip(("baseline", "candidate"), builds, strict=True):
        with (dest / f"{name}.jsonl").open("w") as f:
            subprocess.run(
                ["racket", "-S", root.resolve(), driver, unit, *folders],
                check=True,
                stdout=f,
            )
    with (dest / "baseline.jsonl").open() as a, (dest / "candidate.jsonl").open() as b:
        report = compare(map(json.loads, a), map(json.loads, b), expected)
    report.update(
        unit=unit,
        builds=[b.resolve().name for b in builds],
        replays=[g["sha"] for g in games],
    )
    save(dest / "orders.json", json.dumps(report, indent=2))
    print(
        report["changed_frames"],
        "changed frames of",
        report["with_defenders"],
        "with defenders",
    )

    def kinds(actions):
        return tuple(a[0] for a in actions)

    print(Counter((kinds(c["before"]), kinds(c["after"])) for c in report["changes"]))


def path_inputs(dest, report):
    """Pair only unambiguous changes from one point move to another."""
    sources = json.loads((dest / "in/contacts.json").read_text())["games"]
    if [g["sha"] for g in sources] != report["replays"]:
        raise ValueError("comparison belongs to a different replay study")
    games = []
    by_sha = {}
    for change in report["changes"]:
        commands = [change[s] for s in ("before", "after")]
        if any(len(c) != 1 or c[0][0] != "batch-move" for c in commands):
            continue
        moves = by_sha.setdefault(change["sha"], {})
        pair = moves.setdefault(str(change["tick"]), [])
        for key, cmd in zip(("before", "after"), commands, strict=True):
            pair.append([key, change["tag"], cmd[0][2:4]])
    for source in sources:
        moves = by_sha.pop(source["sha"], {})
        if not moves:
            continue
        ticks = sorted(map(int, moves))
        if source["side"] != 1 or not set(ticks).issubset(source["wire_ticks"]):
            raise ValueError("move outside defender observations")
        games.append(
            {
                "mid": source["mid"],
                "sha": source["sha"],
                "side": 1,
                "capture_forces": True,
                "moves": moves,
                "sample_ticks": ticks,
            }
        )
    if by_sha or not games:
        raise ValueError("need paired move changes in the selected replays")
    return games


def stage_paths(dest, root):
    games = path_inputs(dest, json.loads((dest / "orders.json").read_text()))
    src = root / "in"
    src.mkdir(parents=True)
    (root / "out").mkdir()
    for game in games:
        shutil.copy(dest / "in" / f"{game['mid']}.SC2Replay", src)
    shutil.copy(Path(__file__).with_name("observe_workers.py"), src)
    save(src / "contacts.json", json.dumps({"games": games}))


def read_paths(dest, root):
    from observe_workers import BUILD

    report = json.loads((dest / "orders.json").read_text())
    changes = {(c["sha"], c["tick"], c["tag"]): c for c in report["changes"]}
    if len(changes) != len(report["changes"]):
        raise ValueError("duplicate defender decision")
    counts = Counter()
    for game in path_inputs(dest, report):
        with gzip.open(root / "out" / f"{game['mid']}.json.gz") as f:
            doc = json.load(f)
        if (
            doc["game"] != game
            or doc["build"] != BUILD
            or [f["tick"] for f in doc["frames"]] != game["sample_ticks"]
        ):
            raise ValueError("different path queries or missing observations")
        for frame in doc["frames"]:
            tick = frame["tick"]
            commands = game["moves"][str(tick)]
            for (key, tag, _), d in zip(commands, frame["distances"], strict=True):
                if type(d) not in (int, float) or not math.isfinite(d) or d < 0:
                    raise ValueError("invalid path distance")
                change = changes[game["sha"], tick, tag]
                change[key + "_path"] = d
                if key == "after":
                    counts[change["before_path"] > 0, d > 0] += 1
    save(dest / "orders.json", json.dumps(report, indent=2))
    print("Positive path before and after", counts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dest", type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--stage", nargs="+", type=Path)
    mode.add_argument(
        "--compare", nargs=2, type=Path, metavar=("BASELINE", "CANDIDATE")
    )
    mode.add_argument("--stage-paths", type=Path)
    mode.add_argument("--paths", type=Path)
    parser.add_argument("--loops", nargs=2, type=int)
    parser.add_argument("--unit", default="stalker")
    args = parser.parse_args()
    if args.stage_paths:
        stage_paths(args.dest, args.stage_paths)
    elif args.paths:
        read_paths(args.dest, args.paths)
    elif args.stage:
        if not args.loops:
            parser.error("supply --loops START STOP for staging")
        stage(args.dest, args.stage, *args.loops)
    else:
        review(args.dest, args.compare, args.unit)


if __name__ == "__main__":
    main()
