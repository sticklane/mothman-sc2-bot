"""Compare packaged Protoss bots in the scripted Blink-back drill."""

import argparse
import hashlib
import json
import math
import sys
from pathlib import Path

from native_opening import resolve_map, sha256
from pair import save
from rust_entry import HARNESS, forces, play_side, stage

PROFILE = "Mothman-P"
CASE = "sc2-blk-b02-pvz-12-blink-stalkers-vs-16-speed-roach-3-ravager"
MAP = "AcropolisAIE.SC2Map"
CENTER = [80.0, 88.0]
REFERENCE = (3046775204, [33.5, 138.5])
ARENA = Path.home() / "sc2-local-arena"
CATALOG = HARNESS.with_name("arena-scenarios.json")
ARMS = ("control", "candidate")
COMPLETED = {"ko_eliminated", "ko_unarmed_only", "mutual_eliminated", "max_loops"}
ABILITIES = {"attack": ("23", "3674"), "blink": ("1442", "3687")}
UPGRADES = {"p1": 87, "p2": 2}  # Blink and Glial Reconstitution.


def command(directory, arena, catalog, starts, level, seed, arm, bile):
    return [
        sys.executable, "-B", str(HARNESS),
        "--repo-dir", str(HARNESS.parents[1]), "--arena-dir", str(arena),
        "--maps-dir", str(level.parent), "--map", level.name,
        "--mode", "duel", "--opponent", "dummy", "--challenger", arm,
        "--suite", "all", "--race", "Protoss", "--scenario-ids", CASE,
        "--step-size", "4", "--workers", "1", "--duel-seed", str(seed),
        "--scenarios", str(catalog), "--start-file", str(starts),
        "--out", str(directory / "arena.json"),
        "--stream-jsonl", str(directory / "orders.jsonl"),
        "--capture-inputs", "--save-replays-dir", str(directory / "replays"),
        *(["--dummy-ravager-bile"] if bile else []),
    ]


def opening(row, case, arm, seed, xy):
    observed = row["opening_condition"]
    if (
        row["id"] != case["id"] or row["challenger"] != arm
        or row["opponent_mode"] != "dummy"
        or row["duel_seed"] != seed or row["p1_start_xy"] != xy
        or row["end_reason"] not in COMPLETED
        or row["formation_check"] != {"center": CENTER, "displaced": []}
        or not observed or observed["p2_observed_loop"] != row["start_loop"]
        or not row["p1_ability_accepted"]
        or any(row[f"{team}_start_types"] != forces(case, team) for team in ("p1", "p2"))
        or any(upgrade not in row[f"applied_{team}_upgrade_ids"] for team, upgrade in UPGRADES.items())
        or len(observed["rosters"]) != 2 or not all(observed["rosters"])
    ):
        raise ValueError(f"Seed {seed} {arm} has an invalid start or outcome")
    return {
        "observation": observed,
        "p1_upgrades": row["applied_p1_upgrade_ids"],
        "p2_upgrades": row["applied_p2_upgrade_ids"],
    }


def outcome(row):
    counts = {}
    for kind, ids in ABILITIES.items():
        counts[kind] = {
            result: sum(row.get(f"p1_ability_{result}", {}).get(id_, 0) for id_ in ids)
            for result in ("accepted", "rejected", "unconfirmed")
        }
    return {
        "winner": row["winner"],
        "p1_win": row["winner"] == "Mothman",
        "end_reason": row["end_reason"],
        "loops": row["end_loop"] - row["start_loop"],
        "our_survivors": row["p1_alive_cnt"],
        "enemy_survivors": row["p2_alive_cnt"],
        "our_loss": row["p1_lost_val"],
        "enemy_loss": row["p2_lost_val"],
        "net_trade": row["p2_lost_val"] - row["p1_lost_val"],
        "orders": counts,
        "rejected_codes": row.get("p1_ability_reject_codes", {}),
        "bile": row.get("p2_ravager_bile"),
    }


def signed_change(control, candidate):
    keys = ("p1_win", "our_loss", "enemy_loss", "net_trade", "our_survivors", "enemy_survivors", "loops")
    return {
        **{key: candidate[key] - control[key] for key in keys},
        "orders": {
            kind: {
                result: candidate["orders"][kind][result] - count
                for result, count in control["orders"][kind].items()
            }
            for kind in ABILITIES
        },
    }


def run(out, arena, archives, seeds, *, bile=False):
    root = str(HARNESS.parents[1])
    if root not in sys.path:
        sys.path.insert(0, root)
    from tools.native_register import verify_archive

    level = resolve_map(arena, MAP)
    paths = {"map": level, "harness": HARNESS}
    hashes = {key: sha256(path) for key, path in paths.items()}
    source = json.loads(CATALOG.read_bytes())
    (case,) = (row for row in source["scenarios"] if row["id"] == CASE)
    case.update(map=MAP, replay_origin=CENTER)
    packages = {arm: verify_archive(archives[arm], PROFILE) for arm in ARMS}

    out.mkdir(parents=True)
    paths["catalog"] = out / "scenario.json"
    save(paths["catalog"], dict(source, scenarios=[case]))
    hashes["catalog"] = sha256(paths["catalog"])
    for arm, package in packages.items():
        stage(out, PROFILE, arm, package)
    save(out / PROFILE / "bots/roster.json", [
        {"name": arm, "entrypoint": PROFILE, "type": "cpplinux", "race": "P", "continuous_clock": True}
        for arm in ARMS
    ])

    report = {
        "scenario": CASE, "opponent": "scripted MicroDummy", "dummy_ravager_bile": bile,
        "map": MAP, "center": CENTER, "sha256": hashes,
        "archives": {arm: hashlib.sha256(package).hexdigest() for arm, package in packages.items()},
        "difference": "candidate minus control",
        "pairs": [],
    }
    for seed, xy in seeds:
        seed_dir = out / str(seed)
        seed_dir.mkdir()
        starts = seed_dir / "starts.json"
        save(starts, {CASE: xy})
        pair = {"seed": seed, "p1_start_xy": xy}
        for arm in ARMS:
            directory = seed_dir / CASE / arm
            args = command(directory, out / PROFILE, paths["catalog"], starts, level, seed, arm, bile)
            played = play_side(directory, args, xy)
            (row,) = played["scenarios"]
            observed = opening(row, case, arm, seed, xy)
            if ("p2_ravager_bile" in row) != bile:
                raise ValueError(f"Seed {seed} {arm} used the wrong dummy Bile configuration")
            if played["map"] != MAP or any(sha256(path) != hashes[key] for key, path in paths.items()):
                raise ValueError(f"Seed {seed} {arm} used a changed map, catalog or harness")
            if pair.setdefault("engine", played["engine"]) != played["engine"]:
                raise ValueError(f"Seed {seed} used different engines")
            if pair.setdefault("opening", observed) != observed:
                raise ValueError(f"Seed {seed} has unmatched initial owner observations")
            (replay,) = (directory / "replays").glob("*.SC2Replay")
            pair[arm] = dict(outcome(row), replay_sha256=sha256(replay))
        pair["change"] = signed_change(pair["control"], pair["candidate"])
        report["pairs"].append(pair)
        save(out / "summary.json", report)
        print(f"Seed {seed}  net trade change {pair['change']['net_trade']:+g}", flush=True)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path, help="New output directory under the local arena")
    parser.add_argument("control", type=Path, help="Verified Mothman-P ladder ZIP for the control")
    parser.add_argument("candidate", type=Path, help="Verified Mothman-P ladder ZIP for the candidate")
    parser.add_argument("--arena", type=Path, default=ARENA, help="Local arena containing maps")
    parser.add_argument("--seed-start", nargs=3, action="append", metavar=("SEED", "X", "Y"),
                        help="Repeat for multiple explicit seed and spawn pairs")
    parser.add_argument("--dummy-ravager-bile", action="store_true",
                        help="Enable live Bile for the scripted opponent in both arms")
    args = parser.parse_args()
    try:
        seeds = [(int(seed), [float(x), float(y)]) for seed, x, y in args.seed_start or ()]
    except ValueError:
        parser.error("Seed and spawn coordinates must be numeric")
    seeds = seeds or [REFERENCE]
    if len({seed for seed, _ in seeds}) != len(seeds) or any(not 0 < seed < 2**32 for seed, _ in seeds):
        parser.error("Use a distinct positive uint32 for each seed")
    if any(not all(map(math.isfinite, xy)) for _, xy in seeds):
        parser.error("Spawn coordinates must be finite")
    run(
        args.out.resolve(), args.arena.resolve(),
        {"control": args.control.absolute(), "candidate": args.candidate.absolute()},
        seeds, bile=args.dummy_ravager_bile,
    )


if __name__ == "__main__":
    main()
