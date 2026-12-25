"""Use packaged ladder launchers for short replay-derived tactical comparisons."""

import io
import json
import subprocess
import sys
import zipfile
from collections import Counter
from pathlib import Path

from native_opening import sha256
from pair import save

CATALOG = Path(__file__).with_suffix(".json")
HARNESS = CATALOG.parents[1] / "sc2-tactics-arena.py"
PROFILE = "Mothman-PR"
# Replay number and original town hall. SC2 can swap spawns despite a seed.
CASES = {
    "entry-tanuki": (5232955, [37.5, 145.5]),
    "entry-lorem": (5234294, [155.5, 133.5]),
}


def stage(out, side, package):
    directory = out / "bots" / side
    directory.mkdir(parents=True)
    # Only packages that passed native_register.verify_archive reach here.
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        archive.extractall(directory)
    for name in (PROFILE, "matchplay"):
        (directory / name).chmod(0o500)


def forces(case, side):
    counts = Counter()
    for name, n, *_ in case[f"{side}_units"]:
        counts[name] += n
    for vehicle in case.get(f"{side}_loaded_transports", []):
        counts[vehicle["transport"]] += 1
        for kind, n in vehicle["cargo"]:
            counts[kind] += n
    return counts


def check_start(row, case, side):
    seed, xy = CASES[case["id"]]
    condition = row["opening_condition"]
    for roster, team in zip(condition["rosters"], ("p1", "p2"), strict=True):
        loaded = sorted(len(u[-1]) for u in roster if u[-1])
        expected = sorted(
            sum(n for _, n in unit["cargo"])
            for unit in case.get(f"{team}_loaded_transports", [])
        )
        if loaded != expected:
            raise ValueError(f"unmatched cargo for {case['id']} {team}")
    if (
        row["id"] != case["id"]
        or row["challenger"] != side
        or row["duel_seed"] != seed
        or row["p1_start_xy"] != xy
        or condition["p2_observed_loop"] != row["start_loop"]
        or not condition["rosters"]
        or row["formation_check"]["displaced"]
        or any(row[f"{p}_start_types"] != forces(case, p) for p in ("p1", "p2"))
        or not row["p1_ability_accepted"]
    ):
        raise ValueError(
            f"invalid opening or inactive launcher for {case['id']} {side}"
        )
    return condition


def run(out, arena, archives):
    save(
        out / "bots/roster.json",
        [
            {
                "name": side,
                "entrypoint": PROFILE,
                "type": "cpplinux",
                "race": "P",
                "continuous_clock": True,
            }
            for side in archives
        ],
    )
    (out / "cache").mkdir()
    (out / "cache/racket-etc").symlink_to(arena / "cache/racket-etc")
    save(out / "starts.json", {name: xy for name, (_, xy) in CASES.items()})
    catalog = out / "scenarios.json"
    catalog.write_bytes(CATALOG.read_bytes())
    harness = sha256(HARNESS)
    pairs = []
    for case in json.loads(catalog.read_bytes())["scenarios"]:
        name = case["id"]
        seed, _ = CASES[name]
        level = arena / "maps" / case["map"]
        pair = {
            "id": name,
            "profile": PROFILE,
            "map": case["map"],
            "map_sha256": sha256(level),
            "seed": seed,
            "archives": archives,
            "catalog_sha256": sha256(catalog),
            "harness_sha256": harness,
        }
        for side in archives:
            directory = out / name / side
            directory.mkdir(parents=True)
            with (directory / "arena.log").open("w") as log:
                subprocess.run(
                    [
                        sys.executable,
                        "-B",
                        str(HARNESS),
                        "--repo-dir",
                        str(HARNESS.parents[1]),
                        "--arena-dir",
                        str(out),
                        "--maps-dir",
                        str(level.parent),
                        "--mode",
                        "duel",
                        "--opponent",
                        "dummy",
                        "--challenger",
                        side,
                        "--suite",
                        "all",
                        "--race",
                        case["our_race"],
                        "--map",
                        case["map"],
                        "--step-size",
                        "4",
                        "--duel-seed",
                        str(seed),
                        "--workers",
                        "1",
                        "--start-file",
                        str(out / "starts.json"),
                        "--scenarios",
                        str(catalog),
                        "--scenario",
                        name,
                        "--out",
                        str(directory / "arena.json"),
                        "--stream-jsonl",
                        str(directory / "orders.jsonl"),
                        "--capture-inputs",
                        "--save-replays-dir",
                        str(directory / "replays"),
                    ],
                    check=True,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                )
            report = json.loads((directory / "arena.json").read_bytes())
            (row,) = report["scenarios"]
            start = check_start(row, case, side)
            if row["end_reason"] not in (
                "ko_eliminated",
                "mutual_eliminated",
                "max_loops",
            ):
                raise ValueError(f"unfinished attack in {name} {side}")
            if (
                report["map"] != level.name
                or sha256(level) != pair["map_sha256"]
                or sha256(HARNESS) != harness
            ):
                raise ValueError("changed map or arena harness")
            if pair.setdefault("opening", start) != start:
                raise ValueError(f"{name} has unmatched owner observations")
            (replay,) = (directory / "replays").glob("*.SC2Replay")
            pair[side] = {
                "replay_sha256": sha256(replay),
                **{
                    key: row[key]
                    for key in (
                        "start_loop",
                        "end_loop",
                        "end_reason",
                        "winner",
                        "p1_alive_cnt",
                        "enemy_workers_killed",
                        "p1_lost_val",
                        "p2_lost_val",
                        "p1_ability_accepted",
                        "p1_ability_rejected",
                        "p1_opening_orders",
                    )
                },
            }
        save(out / name / "pair.json", pair)
        print("Matched", name, flush=True)
        pairs.append(pair)
    if Counter(p["id"] for p in pairs) != Counter(CASES.keys()):
        raise ValueError("incomplete replay fixture set")
    return pairs
