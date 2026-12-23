"""Stage and review games among the sixteen local Mothman BotZips."""

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MAP = "AcropolisAIE"
RACES = {"Z": "Zerg", "T": "Terran", "P": "Protoss", "X": "Random"}
VARIANTS = {"": "Rust v1", "2": "Racket v2", "C": "Racket cheese", "R": "Rust rush"}
SLOTS = {
    f"Mothman-{code}{suffix}": (code, suffix) for suffix in VARIANTS for code in RACES
}
RUSH_POLICY = {"rush_goal": True, "gas": True, "expand": True}
MANIFEST = "round_robin_manifest.json"


def read_json(path):
    return json.loads(path.read_bytes())


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def digest(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(
            stream, lambda: hashlib.new(algorithm, usedforsecurity=False)
        ).hexdigest()


def write_json(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(json_bytes(value))
            stream.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def matches(seed):
    # Keep each set of eight games disjoint. Orient pairs so every bot starts
    # first seven or eight times across the fifteen rounds.
    size = len(SLOTS)
    count = size * (size - 1) // 2
    if not 0 <= seed <= 2**32 - count:
        raise ValueError("seed and match offsets must fit in uint32")
    slots = list(SLOTS)
    positions = list(range(size))
    result = []
    for _ in range(size - 1):
        half = size // 2
        for left, right in zip(
            positions[:half], reversed(positions[half:]), strict=True
        ):
            offset = (right - left) % size
            if offset > half or (offset == half and left > right):
                left, right = right, left
            result.append(
                {
                    "bot": slots[left],
                    "opponent": slots[right],
                    "map": MAP,
                    "random_seed": seed + len(result),
                }
            )
        positions[1:] = positions[-1:] + positions[1:-1]
    return result


def verify_zip(path, name, race, suffix):
    with zipfile.ZipFile(path) as archive:
        files = archive.namelist()
        if any(
            files.count(member) != 1
            for member in (name, "config.json", "bot_config.json")
        ):
            raise ValueError(
                f"{name}: missing or duplicate archive entry point or config"
            )
        configs = [
            json.loads(archive.read(key)) for key in ("config.json", "bot_config.json")
        ]
        config = configs[0]
        if (
            configs[1] != config
            or config.get("BotName") != name
            or config.get("BotRace") != race
        ):
            raise ValueError(f"{name}: mismatched archive config")
        if suffix not in ("C", "R"):
            return {}
        profile = "auto" if suffix == "C" else "rush-goal"
        if (
            config.get("CheeseMode") is not True
            or config.get("CheeseProfile") != profile
        ):
            raise ValueError(f"{name}: mismatched cheese profile")
        if suffix == "C":
            return {}
        if (
            set(files)
            != {
                name,
                "config.json",
                "bot_config.json",
                "matchplay",
                "native_manifest.json",
            }
            or len(files) != 5
        ):
            raise ValueError(f"{name}: unexpected native archive contents")
        manifest = json.loads(archive.read("native_manifest.json"))
        binary_hash = hashlib.sha256(archive.read("matchplay")).hexdigest()
        if (
            manifest.get("name") != name
            or manifest.get("race") != race
            or manifest.get("cheese_mode") is not True
            or manifest.get("cheese_profile") != profile
            or manifest.get("policy") != RUSH_POLICY
            or manifest.get("matchplay_sha256") != binary_hash
            or "ladder_bot_id" in manifest
        ):
            raise ValueError(f"{name}: mismatched native rush manifest")
        return {"matchplay_sha256": binary_hash}


def stage(
    destination,
    rush_zips,
    *,
    comparison,
    release,
    racket_zips=ROOT / "ladder",
    seed=6791,
    loop_limit=33600,
):
    schedule = matches(seed)
    if loop_limit <= 0:
        raise ValueError("loop limit must be positive")
    destination = destination.parent.resolve() / destination.name
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"destination already exists: {destination}")
    if destination.is_relative_to(ROOT):
        raise ValueError("destination must be outside the repository")
    destination.parent.mkdir(parents=True, exist_ok=True)
    comparison_data = (comparison / "comparison_manifest.json").read_bytes()
    release_data = release.read_bytes()
    sources = json.loads(comparison_data)
    known_md5 = {
        item["name"]: item["md5"]
        for item in json.loads(release_data)["bots"]
        if item.get("active") is True
    }

    with tempfile.TemporaryDirectory(
        prefix=".round-robin-", dir=destination.parent
    ) as area:
        output = Path(area) / "stage"
        ladder = output / "ladder"
        ladder.mkdir(parents=True)
        subprocess.run(
            [
                sys.executable,
                "-B",
                ROOT / "tools/repack_version_c_zips.py",
                "--src-dir",
                racket_zips,
                "--out-dir",
                ladder,
            ],
            check=True,
        )
        slots = {}
        for name, (code, suffix) in SLOTS.items():
            base = f"Mothman-{code}"
            archive = ladder / f"{name}.zip"
            source = sources["slots"][base]
            if suffix == "R":
                shutil.copyfile(rush_zips / archive.name, archive)
            elif suffix != "C":
                shutil.copyfile(comparison / "ladder" / archive.name, archive)
            archive_sha256 = digest(archive)
            if suffix == "":
                if archive_sha256 != source["rust_archive_sha256"]:
                    raise ValueError(f"{name}: frozen Rust archive SHA-256 mismatch")
            elif suffix in ("2", "C"):
                release_md5 = known_md5[name]
                if digest(archive, "md5") != release_md5 or (
                    suffix == "2" and source["racket_archive_md5"] != release_md5
                ):
                    raise ValueError(f"{name}: release archive MD5 mismatch")
            race = RACES[code]
            slots[name] = {
                "variant": VARIANTS[suffix],
                "race": race,
                "sha256": archive_sha256,
                **verify_zip(archive, name, race, suffix),
            }
        if (
            len(
                {
                    spec["matchplay_sha256"]
                    for spec in slots.values()
                    if "matchplay_sha256" in spec
                }
            )
            != 1
        ):
            raise ValueError("rush archives must use one frozen matchplay binary")

        map_path = output / "maps" / f"{MAP}.SC2Map"
        map_path.parent.mkdir()
        map_source = comparison / map_path.relative_to(output)
        shutil.copyfile(map_source, map_path)
        map_hash = digest(map_path)
        if map_hash != sources["map"]["sha256"]:
            raise ValueError("comparison map SHA-256 mismatch")

        schedule_path = output / "matches.json"
        schedule_path.write_bytes(json_bytes(schedule))
        (output / MANIFEST).write_bytes(
            json_bytes(
                {
                    "format_version": 1,
                    "map": MAP,
                    "map_sha256": map_hash,
                    "seed": seed,
                    "loop_limit": loop_limit,
                    "matches_sha256": digest(schedule_path),
                    "comparison_manifest_sha256": hashlib.sha256(
                        comparison_data
                    ).hexdigest(),
                    "release_verification_sha256": hashlib.sha256(
                        release_data
                    ).hexdigest(),
                    "slots": slots,
                }
            )
        )
        output.rename(destination)
    return destination / MANIFEST


def verify_inputs(root):
    manifest = read_json(root / MANIFEST)
    schedule = root / "matches.json"
    tasks = read_json(schedule)
    slots = manifest["slots"]
    if (
        manifest["format_version"] != 1
        or manifest["map"] != MAP
        or set(slots) != set(SLOTS)
        or manifest["matches_sha256"] != digest(schedule)
        or tasks != matches(manifest["seed"])
        or manifest["map_sha256"] != digest(root / "maps" / f"{MAP}.SC2Map")
    ):
        raise ValueError("staged map, schedule, or roster differs")
    for name, (code, _) in SLOTS.items():
        spec = slots[name]
        if spec["race"] != RACES[code] or spec["sha256"] != digest(
            root / "ladder" / f"{name}.zip"
        ):
            raise ValueError(f"{name}: staged archive differs")
    return manifest, tasks


def review_match(folder, task, row, limit):
    from clips import check_commands
    from native_round_review import confirmed_exit
    from play_review import parse

    names = [task["bot"], task["opponent"]]
    result = row["raw_result"]
    decision = {
        "Player1Win": ("Win", [1, 2]),
        "Player2Win": ("Loss", [2, 1]),
        "Tie": ("Tie", [0, 0]),
    }.get(result)
    if row["timed_out"] is not False or row["exit_code"] != 0 or decision is None:
        return {"status": "fault", "reason": "controller reported a fault"}

    path = Path(row["replay_path"]).resolve()
    expected = folder / "replays" / f"{row['slug']}.SC2Replay"
    if path != expected or not path.is_relative_to(folder / "replays"):
        raise ValueError("replay path differs from this match")
    replay_hash = digest(path)
    game = parse(path)
    if check_commands(path):
        raise ValueError("replay lacks orders from both players")
    if digest(path) != replay_hash:
        raise ValueError("replay changed during review")

    races = [game["bases"][side][0] for side in ("1", "2")]
    for name, race in zip(names, races, strict=True):
        expected_race = SLOTS[name][0]
        if race not in ("P", "T", "Z") or expected_race not in (race, "X"):
            raise ValueError(f"{name}: replay race differs")
    end = game["end"]
    controller_loops = row["game_steps"]
    offset = controller_loops - end
    # The proxy takes the latest observation from either client. A larger
    # offset within a four-loop step needs a matching terminal client report.
    witness = None
    if 1 < offset < 4 and result != "Tie":
        for side, name in enumerate(names, 1):
            if SLOTS[name][1] in ("", "R") and confirmed_exit(
                row, path, game, side=side
            ):
                witness = name
                break
    if (
        names != game["names"]
        or game["map"].replace(" ", "") != task["map"]
        or decision != (row["outcome"], game["result"])
        or (offset not in (0, 1) and witness is None)
    ):
        raise ValueError(
            "controller and replay disagree on players, map, outcome, or clock"
        )

    if result == "Tie" and end < limit:
        raise ValueError("tie ended before loop cap")
    status = "capped" if result == "Tie" else "decisive"
    return {
        "status": status,
        "winner": names[0]
        if result == "Player1Win"
        else names[1]
        if result == "Player2Win"
        else None,
        "actual_races": [RACES[race] for race in races],
        "starts": [game["bases"][side][1:] for side in ("1", "2")],
        "loops": end,
        "controller_loops": controller_loops,
        "clock_witness": witness,
        "replay": str(path),
        "replay_sha256": replay_hash,
    }


def review(root, folders):
    root = root.resolve()
    manifest, tasks = verify_inputs(root)
    archives = {name: spec["sha256"] for name, spec in manifest["slots"].items()}
    attempts = {task["random_seed"]: [] for task in tasks}
    by_seed = {task["random_seed"]: task for task in tasks}
    for folder in folders:
        folder = folder.resolve()
        if folder.parent != root / "runs":
            raise ValueError(f"{folder}: results must come from the staged arena")
        final = folder / "results.json"
        summary = read_json(final if final.is_file() else folder / "partial.json")
        recorded_archives = summary["archive_sha256"]
        if (
            summary["max_game_time"] != manifest["loop_limit"]
            or summary["mothman_mode"] != "zip"
            or ("run_dir" in summary and Path(summary["run_dir"]).resolve() != folder)
            or any(archives.get(name) != sha for name, sha in recorded_archives.items())
        ):
            raise ValueError(
                f"{folder}: runner archive, mode, loop cap, or directory differs"
            )
        seen = set()
        for row in summary["matches"]:
            if row["raw_result"] in ("Cancelled", "SkippedEarlyStop"):
                continue
            seed = row["random_seed"]
            task = by_seed.get(seed)
            if (
                task is None
                or seed in seen
                or row["bot1"] not in recorded_archives
                or row["bot2"] not in recorded_archives
                or (row["bot1"], row["bot2"], row["map"])
                != (task["bot"], task["opponent"], task["map"])
            ):
                raise ValueError(
                    f"{folder}: result differs from the staged schedule or lacks archive provenance"
                )
            seen.add(seed)
            attempt = {
                "run": folder.name,
                "raw_result": row["raw_result"],
                "exit_code": row["exit_code"],
                "timed_out": row["timed_out"],
            }
            try:
                evidence = review_match(folder, task, row, manifest["loop_limit"])
            except (ValueError, KeyError, TypeError, OSError) as error:
                evidence = {"status": "unverified", "reason": str(error)}
            attempts[seed].append(attempt | evidence)

    results = []
    standings = {
        name: dict.fromkeys(
            ("wins", "losses", "capped", "fault", "unverified", "pending"), 0
        )
        for name in SLOTS
    }
    remaining = []
    totals = dict.fromkeys(("decisive", "capped", "fault", "unverified", "pending"), 0)
    for task in tasks:
        histories = attempts[task["random_seed"]]
        valid = [
            attempt
            for attempt in histories
            if attempt["status"] in ("decisive", "capped")
        ]
        if len(valid) > 1:
            raise ValueError(
                f"more than one verified result for seed {task['random_seed']}"
            )
        result = (
            valid[0] if valid else histories[-1] if histories else {"status": "pending"}
        )
        status = result["status"]
        results.append(task | result | {"attempts": histories})
        totals[status] += 1
        if status not in ("decisive", "capped"):
            remaining.append(task)
        for name in (task["bot"], task["opponent"]):
            if status == "decisive":
                key = "wins" if name == result["winner"] else "losses"
            else:
                key = status
            standings[name][key] += 1
    return {
        "slots": manifest["slots"],
        "archive_sha256": archives,
        "loop_limit": manifest["loop_limit"],
        "matches_sha256": manifest["matches_sha256"],
        "map": MAP,
        "totals": totals,
        "standings": standings,
        "games": results,
    }, remaining


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    setup = commands.add_parser(
        "stage", help="stage all archives and schedule the 120 games"
    )
    setup.add_argument("destination", type=Path)
    setup.add_argument("--rush-zips", required=True, type=Path)
    setup.add_argument("--comparison", required=True, type=Path)
    setup.add_argument("--release-verification", required=True, type=Path)
    setup.add_argument("--racket-zips", default=ROOT / "ladder", type=Path)
    setup.add_argument("--seed", default=6791, type=int)
    setup.add_argument("--loop-limit", default=33600, type=int)
    check = commands.add_parser("review", help="verify full or partial runner results")
    check.add_argument("arena", type=Path)
    check.add_argument("run", type=Path, nargs="*")
    check.add_argument(
        "--output", type=Path, help="write report as an atomic JSON replacement"
    )
    check.add_argument(
        "--remaining",
        type=Path,
        help="write a match file for pending or unverified games",
    )
    args = parser.parse_args()
    try:
        if args.command == "stage":
            print(
                stage(
                    args.destination,
                    args.rush_zips,
                    comparison=args.comparison,
                    release=args.release_verification,
                    racket_zips=args.racket_zips,
                    seed=args.seed,
                    loop_limit=args.loop_limit,
                )
            )
        else:
            report, remaining = review(args.arena, args.run)
            if args.output is None:
                sys.stdout.buffer.write(json_bytes(report))
            else:
                write_json(args.output, report)
            if args.remaining is not None:
                write_json(args.remaining, remaining)
    except (
        KeyError,
        TypeError,
        ValueError,
        OSError,
        subprocess.SubprocessError,
        zipfile.BadZipFile,
    ) as error:
        parser.exit(1, f"native_round_robin: {error}\n")


if __name__ == "__main__":
    main()
