"""Use packaged ladder launchers for short replay-derived tactical comparisons."""

import io
import json
import subprocess
import sys
import zipfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from native_opening import sha256
from pair import save

CATALOG = Path(__file__).with_suffix(".json")
HARNESS = CATALOG.parents[1] / "sc2-tactics-arena.py"
PROFILES = {"Protoss": "Mothman-PR", "Zerg": "Mothman-ZR", "Terran": "Mothman-TR"}
# Replay number and original town hall. SC2 can swap spawns despite a seed.
CASES = {
    "entry-tanuki": (5232955, [37.5, 145.5]),
    "entry-tanuki-full": (5232955, [37.5, 145.5]),
    "entry-tanuki-light": (5232955, [37.5, 145.5]),
    "entry-lorem": (5234294, [155.5, 133.5]),
    "entry-zuli-spine": (5234140, [72.5, 171.5]),
    "entry-zuli-mobile": (5234140, [72.5, 171.5]),
    "entry-zuli-withdraw": (5234140, [72.5, 171.5]),
    "entry-magannatha": (5212125, [141.5, 38.5]),
    "entry-ley-lines-bunkers": (5237558, [42.5, 40.5]),
    "entry-incorporeal-natural": (5237600, [32.5, 139.5]),
}


def stage(out, profile, side, package):
    directory = out / profile / "bots" / side
    directory.mkdir(parents=True)
    # Only packages that passed native_register.verify_archive reach here.
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        archive.extractall(directory)
    for name in (profile, "matchplay"):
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


def play_side(directory, command, expected):
    # The harness always plays its final draw. Keep a mismatched draw for
    # diagnosis and replay only this arm once. check_start still checks both.
    for attempt in range(2):
        directory.mkdir(parents=True)
        with (directory / "arena.log").open("w") as log:
            subprocess.run(command, check=True, stdout=log, stderr=subprocess.STDOUT)
        report = json.loads((directory / "arena.json").read_bytes())
        (row,) = report["scenarios"]
        if attempt or row["p1_start_xy"] == expected:
            return report
        rejected = directory.parents[1] / "rejected" / directory.parent.name
        rejected.mkdir(parents=True, exist_ok=True)
        directory.rename(rejected / directory.name)


def run(out, arena, archives, *, jobs=1):
    for race, profile in PROFILES.items():
        save(
            out / profile / "bots/roster.json",
            [
                {
                    "name": side,
                    "entrypoint": profile,
                    "type": "cpplinux",
                    "race": race[0],
                    "continuous_clock": True,
                }
                for side in archives[profile]
            ],
        )
    save(out / "starts.json", {name: xy for name, (_, xy) in CASES.items()})
    catalog = out / "scenarios.json"
    catalog.write_bytes(CATALOG.read_bytes())
    harness = sha256(HARNESS)
    scenarios = json.loads(catalog.read_bytes())["scenarios"]
    # Each pair writes to its own directory. Reject duplicate paths before
    # starting either arm. Both use the same read-only bot packages.
    if Counter(case["id"] for case in scenarios) != Counter(CASES.keys()):
        raise ValueError("incomplete replay fixture set")

    def play_pair(case):
        name = case["id"]
        profile = PROFILES[case["our_race"]]
        seed, _ = CASES[name]
        level = arena / "maps" / case["map"]
        pair = {
            "id": name,
            "profile": profile,
            "map": case["map"],
            "map_sha256": sha256(level),
            "seed": seed,
            "archives": archives[profile],
            "catalog_sha256": sha256(catalog),
            "harness_sha256": harness,
        }
        for side in archives[profile]:
            directory = out / name / side
            report = play_side(
                directory,
                [
                    sys.executable,
                    "-B",
                    str(HARNESS),
                    "--repo-dir",
                    str(HARNESS.parents[1]),
                    "--arena-dir",
                    str(out / profile),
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
                    "--scenario-ids",
                    name,
                    "--out",
                    str(directory / "arena.json"),
                    "--stream-jsonl",
                    str(directory / "orders.jsonl"),
                    "--capture-inputs",
                    "--save-replays-dir",
                    str(directory / "replays"),
                ],
                CASES[name][1],
            )
            (row,) = report["scenarios"]
            start = check_start(row, case, side)
            if row["end_reason"] not in (
                "ko_eliminated",
                "ko_unarmed_only",  # A Creep Tumor can outlive the defenders.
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
                        "p2_start_types",
                        "p2_end_types",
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
        return pair

    with ThreadPoolExecutor(jobs) as pool:
        return list(pool.map(play_pair, scenarios))
