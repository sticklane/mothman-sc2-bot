"""Compare mining and cleanup after an isolated mine or a supported raid."""

import argparse
import gzip
import hashlib
import json
import shutil
from collections import Counter
from pathlib import Path

from clips import WORKERS
from mix_drills import arena_module
from play_review import parse, save
from tactics import _verdict

DEFENDERS = {
    "Protoss": ("probe", "observer"),
    "Zerg": ("drone", "overseer"),
    "Terran": ("scv", "raven"),
}
MINE = "widow-mine-burrowed"


def scenarios(long=False):
    # The first mine in 5212975 stopped 5.5 tiles from the last Nexus.
    # Rotate the approach away from minerals and vary the second mine's flank.
    rear = [MINE, 1, 7.25, -2] if long else [MINE, 1, 8, 2]
    for race, (worker, detector) in DEFENDERS.items():
        for case, support in (
            ("two", [rear]),
            ("one", []),
            ("guard", [["marine", 3, 4, 2]]),
        ):
            yield {
                "id": f"sc2-def-mine-{race[0].lower()}-{case}",
                "our_race": race,
                "enemy_race": "Terran",
                "description": "Workers defending a single mining base against a mine with or without support.",
                "tier": "econ-harass",
                "category": "runby-defense",
                "fast_core": False,
                "source": "replay-review",
                "terrain": "mineral-line-harass",
                "scoring_mode": "mineral-defense",
                "pass_net_econ_min": 250,
                "use_main_base": True,
                "patterns": ["mineral-defense-uptime"],
                "p1_units": [[worker, 16, -4, 0], [detector, 1, 1, 0]],
                "p2_units": [[MINE, 1, 5.5, 0], *support],
                "max_loops": 1120 if long else 672,
            }


def stage(folder, rows):
    """Use the same player view as pair_vision with one replay per exercise."""
    dest = folder / "in"
    dest.mkdir()
    (folder / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    games = []
    for mid, spec in enumerate(sorted(rows, key=lambda s: s["id"])):
        (replay,) = (folder / spec["id"] / "replays").glob("*.SC2Replay")
        data = replay.read_bytes()
        (dest / f"{mid}.SC2Replay").write_bytes(data)
        games.append(
            {
                "mid": mid,
                "sha": hashlib.sha256(data).hexdigest(),
                "side": 1,
                "capture_forces": True,
                "capture_pairs": True,
                "sample_ticks": list(range(0, spec["max_loops"] + 1, 4)),
            }
        )
    save(dest / "contacts.json", json.dumps({"games": games}))


def worker_orders(folder, replay, build, stop):
    path = folder / "in/contacts.json"
    if not path.exists():
        return None
    sha = hashlib.sha256(replay.read_bytes()).hexdigest()
    (game,) = [g for g in json.loads(path.read_text())["games"] if g["sha"] == sha]
    with gzip.open(folder / "out" / f"{game['mid']}.json.gz") as stream:
        doc = json.load(stream)
    frames = doc["frames"]
    if (
        game["side"] != 1
        or game != doc["game"]
        or doc["build"] != build
        or [f["tick"] for f in frames] != list(range(0, stop + 1, 4))
    ):
        raise ValueError(f"incomplete or mismatched player capture for {replay}")
    workers = [u for u in frames[-1]["units"] if not u[1] and u[2] in WORKERS]
    mining = sum(
        bool(u[14])
        and u[14][0][0] in (166, 167, 295, 296, 298, 299, 1183, 1184, 3666, 3667)
        for u in workers
    )
    return {"loop": stop, "workers": len(workers), "mining_orders": mining}


def trial(folder, spec):
    path = folder / spec["id"]
    (record,) = (path / "stream.jsonl").read_text().splitlines()
    row = json.loads(record)
    verdict, _ = _verdict({"opponent_mode": "dummy"}, row)
    if verdict not in ("win", "loss") or row["id"] != spec["id"] or row["allow_macro"]:
        raise ValueError(f"wrong trial at {path}")
    (replay,) = (path / "replays").glob("*.SC2Replay")
    game = parse(replay)
    if (
        game["names"] != [row["bot"], row["p2_bot"]]
        or game["bases"]["1"][0] != spec["our_race"][0]
    ):
        raise ValueError(f"wrong sides at {path}")
    (start,) = {
        t for t, p, n, *_ in game["born"] if p == 2 and n == "WidowMineBurrowed" and t
    }
    spawns = sorted(
        (t, side, n, x, y)
        for t, side, n, x, y, _ in game["born"]
        if 0 < t <= start and side in (1, 2)
    )
    expected = Counter()
    for side in (1, 2):
        for name, count, *_ in spec[f"p{side}_units"]:
            expected[side, name.replace("-", "")] += count
    if Counter((p, n.lower()) for t, p, n, *_ in spawns) != expected:
        raise ValueError(f"unexpected spawn at {path}")
    end = start + spec["max_loops"]
    if (
        game["end"] < end
        or not spec["max_loops"] <= row["elapsed_frames"] <= spec["max_loops"] + 8
    ):
        raise ValueError(f"wrong duration at {path}")
    deaths = [(p, n) for t, p, n, *_ in game["kills"] if start <= t <= end]
    workers = sum(p == 1 and n in WORKERS for p, n in deaths)
    cleared = sum(p == 2 and n.startswith("WidowMine") for p, n in deaths)
    hall_lost = any(
        p == 1 and n in ("Nexus", "Hatchery", "CommandCenter") for p, n in deaths
    )
    return {
        "revision": row["rev_id"],
        "map": game["map"],
        "build": game["build"],
        "base": game["bases"]["1"][1:],
        "spawns": spawns,
        "lost": workers,
        "orders": worker_orders(folder, replay, game["build"], spec["max_loops"]),
        "cleared": cleared,
        "hall_lost": hall_lost,
        "net": row["net_econ_score"],
        "duration": row["elapsed_frames"],
    }


def compare(a, b):
    # Tracker coordinates are whole tiles. Do not claim identical sub-tile
    # starts or equal mining windows when the game advances an extra step.
    return {
        k: [a[k], b[k]]
        for k in ("map", "build", "base", "spawns", "duration")
        if a[k] != b[k]
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--long", action="store_true")
    parser.add_argument(
        "--stage", type=Path, help="prepare player captures for a trial folder"
    )
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--candidate", type=Path)
    args = parser.parse_args()
    if args.candidate and not args.baseline:
        parser.error("--candidate requires --baseline")
    args.folder.mkdir(parents=True, exist_ok=True)
    rows = list(scenarios(args.long))
    if args.stage:
        stage(args.stage, rows)
        return
    if not args.baseline:
        out = args.folder / "mines.json"
        save(out, json.dumps({"schema_version": 3, "scenarios": rows}, indent=2))
        arena = arena_module()
        errors = arena.validate_scenarios(arena.load_scenarios(str(out)))
        if errors:
            raise ValueError(errors)
        for row in rows:
            print(row["id"])
        return
    base = {s["id"]: trial(args.baseline, s) for s in rows}
    if not args.candidate:
        save(
            args.folder / "starts.json",
            json.dumps({sid: [v + 0.5 for v in r["base"]] for sid, r in base.items()}),
        )
        return
    results = {}
    for spec in rows:
        sid = spec["id"]
        a, b = base[sid], trial(args.candidate, spec)
        diff = compare(a, b)
        results[sid] = {"baseline": a, "candidate": b, "differences": diff}
        print(
            sid,
            "worker losses",
            a["lost"],
            b["lost"],
            "mines cleared",
            a["cleared"],
            b["cleared"],
            "net",
            a["net"],
            b["net"],
            "differences",
            ",".join(diff) or "none",
        )
    save(args.folder / "mine-results.json", json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
