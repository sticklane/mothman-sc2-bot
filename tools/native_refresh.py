"""Refresh the eight existing Rust entries while keeping the Racket controls fixed."""

import argparse
import fcntl
import hashlib
import json
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

from tools.native_deploy import ROOT, ROSTER
from tools.native_register import OWNER, is_active, page, verify_archive
from tools.native_rollout import V1_SLOTS

RUSH = {f"Mothman-{race}R": 1602 + i for i, race in enumerate("ZTPX")}
SLOTS = ROSTER | RUSH
RUST = {name: bot for bot, (name, _) in V1_SLOTS.items()} | RUSH
CONTROLS = SLOTS.keys() - RUST.keys()
DIRECTORY = ROOT / "ladder/refresh"


def fingerprint(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Missing regular package {path}")
    data = path.read_bytes()
    return {
        "md5": hashlib.md5(data, usedforsecurity=False).hexdigest(),
        "sha256": hashlib.sha256(data).hexdigest(),
    }


def snapshot(ratings):
    bots = {b["name"]: b for b in ratings["bots"]}
    if (
        ratings["competition_id"] != 38
        or len(ratings["bots"]) != len(SLOTS)
        or bots.keys() != SLOTS.keys()
        or any(
            b["id"] != SLOTS[n]
            or b["active"] is not True
            or not b["updated"]
            or not re.fullmatch("[0-9a-f]{32}", b["md5"])
            for n, b in bots.items()
        )
    ):
        raise ValueError("Expected the sixteen active competition 38 slots")
    return bots


def smoke_pairs():
    for seed, rush in enumerate(RUSH, start=6791):
        standard = rush[:-1]
        for bot, opponent in ((standard, rush), (rush, standard)):
            yield {
                "bot": bot,
                "opponent": opponent,
                "map": "AcropolisAIE",
                "random_seed": seed,
            }


def smoke(packages, maps, output):
    """Test both sides of each standard and rush pairing on frozen packages."""
    output = output.resolve()
    output.mkdir()
    ladder = output / "ladder"
    ladder.mkdir()
    expected = {}
    for name in RUST:
        path = ladder / f"{name}.zip"
        shutil.copyfile(packages / path.name, path)
        verify_archive(path, name)
        expected[name] = fingerprint(path)["sha256"]
    (output / "maps").mkdir()
    shutil.copy(maps / "AcropolisAIE.SC2Map", output / "maps")
    schedule = output / "matches.json"
    schedule.write_text(json.dumps(list(smoke_pairs()), indent=2) + "\n")
    subprocess.run(
        [
            sys.executable,
            "-B",
            ROOT / "tools/run-local-sc2-arena.py",
            "--arena-dir",
            output,
            "--repo-dir",
            output,
            "--mothman-mode",
            "zip",
            "--record-archives",
            "--match-file",
            schedule,
            "--maps",
            "AcropolisAIE",
            "--run-id",
            "verified",
            "--schedule-order",
            "sequential",
            "--max-game-time",
            "8064",
            "--timeout-sec",
            "800",
            "-j",
            "6",
        ],
        check=True,
    )
    summary = output / "runs/verified/summary.json"
    check_matches(json.loads(summary.read_bytes()), expected)
    print(f"Verified all eight Rust profiles on both sides. Evidence in {summary}")


def check_matches(results, expected):
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    from native_round_robin import review_match

    if results["mothman_mode"] != "zip" or results["archive_sha256"] != expected:
        raise ValueError("Match archives differ from the staged packages")
    schedule = {task["bot"]: task for task in smoke_pairs()}
    for row in results["matches"]:
        name = row["bot1"]
        task = schedule.pop(name, None)
        if (
            not task
            or row["bot2"] != task["opponent"]
            or row["map"] != task["map"]
            or row["random_seed"] != task["random_seed"]
            or row["exit_code"] != 0
            or row["timed_out"] is not False
            or row["raw_result"] not in ("Tie", "Player1Win", "Player2Win")
            or (row["raw_result"] == "Tie" and row["game_steps"] < 8064)
        ):
            raise ValueError(f"Unverified paired match for {name}")
        for side, key in enumerate(("our_telemetry", "opp_telemetry"), 1):
            bot = row[f"bot{side}"]
            report = row.get(key)
            winner = row["raw_result"] == f"Player{side}Win"
            terminal = ("Victory" if winner else "Defeat",)
            if row["raw_result"] == "Tie":
                terminal = ("Limit", "Tie")
            if (
                not report
                or report["mode"] != "join"
                or report["player_id"] != side
                or report.get("rush_goal", False) is not (bot in RUSH)
                or not report["stats"]["charged_events"]
                or report["stats"]["rejected"]
                or not 0 <= row["game_steps"] - report["end_tick"] < 4
                or report["result"] not in terminal
            ):
                raise ValueError(f"Unverified Rust telemetry for {bot}")
            if report["stats"]["delayed_errors"]:
                print(bot, "delayed actions", report["stats"]["delayed_errors"])
        review_match(
            Path(results["run_dir"]).resolve(), task, row, results["max_game_time"]
        )
    if schedule:
        raise ValueError("Missing matched Rust packages")


def stage(source, ratings, before, after, results, destination):
    if not re.fullmatch("[0-9a-f]{40}", source):
        raise ValueError("Supply the full tested source revision")
    bots = snapshot(ratings)
    old = {n: fingerprint(before / f"{n}.zip") for n in SLOTS}
    new = {n: fingerprint(after / f"{n}.zip") for n in SLOTS}
    for name, bot in bots.items():
        if old[name]["md5"] != bot["md5"] or (
            name in CONTROLS and old[name] != new[name]
        ):
            raise ValueError(f"Unexpected baseline or changed control {name}")
    check_matches(results, {n: new[n]["sha256"] for n in RUST})
    destination.mkdir()
    for group, directory in (("previous", before), ("candidate", after)):
        (destination / group).mkdir()
        for name in RUST:
            shutil.copyfile(
                directory / f"{name}.zip", destination / group / f"{name}.zip"
            )
    plan = {"source": source, "previous": old, "candidate": new}
    (destination / "plan.json").write_text(
        json.dumps(plan, sort_keys=True, indent=2) + "\n"
    )
    action = "refresh-" + source[:12]
    select(destination, action, smoke=True)
    print(action)


def select(folder, action, *, smoke=False):
    plan = json.loads((folder / "plan.json").read_bytes())
    source = plan["source"]
    # Unselected accounts must still match the previous release. Both
    # complete sets of archives and all profile evidence remain mandatory.
    request = re.fullmatch(r"(refresh|restore)-((?:[a-z]+-)*)([0-9a-f]{12})", action)
    if (
        not re.fullmatch("[0-9a-f]{40}", source)
        or not request
        or request[3] != source[:12]
    ):
        raise ValueError("Expected the staged Rust release revision")
    profiles = request[2].split("-")[:-1]
    selected = ["Mothman-" + key.upper() for key in profiles] or list(RUST)
    if len(set(selected)) != len(selected) or not set(selected) <= RUST.keys():
        raise ValueError("Expected distinct Rust profiles")
    previous, candidate = plan["previous"], plan["candidate"]
    for group in (previous, candidate):
        if group.keys() != SLOTS.keys() or any(
            not re.fullmatch("[0-9a-f]{32}", pin["md5"])
            or not re.fullmatch("[0-9a-f]{64}", pin["sha256"])
            for pin in group.values()
        ):
            raise ValueError("Incomplete release fingerprints")
    if any(previous[n] != candidate[n] for n in CONTROLS):
        raise ValueError("Refresh would change a Racket control")
    binaries = set()
    for name in RUST:
        manifests = []
        for group in ("previous", "candidate"):
            path = folder / group / f"{name}.zip"
            if path.parent.is_symlink() or fingerprint(path) != plan[group][name]:
                raise ValueError(f"Unpinned {group} archive for {name}")
            if smoke:
                verify_archive(path, name)
            with zipfile.ZipFile(path) as z:
                manifest = json.loads(z.read("native_manifest.json"))
            binary = manifest.pop("matchplay_sha256")
            if group == "candidate":
                binaries.add(binary)
            manifests.append(manifest)
        if manifests[0] != manifests[1]:
            raise ValueError(f"Refresh changed the profile of {name}")
    if len(binaries) != 1:
        raise ValueError("Expected one shared candidate executable")
    rollback = request[1] == "restore"
    paths = {
        n: folder / ("previous" if rollback else "candidate") / f"{n}.zip"
        for n in selected
    }
    old = {n: previous[n]["md5"] for n in SLOTS}
    new = old | {n: candidate[n]["md5"] for n in selected}
    return (new, old, paths) if rollback else (old, new, paths)


def live(get, *, participation):
    rows = {}
    for bot in page(get, f"bots/?user={OWNER}&limit=100"):
        name, number = bot["name"], bot["id"]
        if name not in SLOTS and number not in SLOTS.values():
            continue
        race = name[len("Mothman-")].replace("X", "R")
        if (
            SLOTS.get(name) != number
            or name in rows
            or bot.get("user") != OWNER
            or bot["type"] != "cpplinux"
            or bot["plays_race"]["label"] != race
            or not bot["bot_zip_updated"]
            or (participation and not is_active(get, number))
        ):
            raise ValueError(f"Unexpected live identity or inactive slot {name}")
        rows[name] = bot["bot_zip_md5hash"], bot["bot_zip_updated"]
    if rows.keys() != SLOTS.keys():
        raise ValueError("Incomplete owner roster")
    return rows


def check_openings(folder, report):
    """Check the portable summary at publication, without local replay access."""
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    from rust_lane import STARTS

    path = folder / "plan.json"
    plan = json.loads(path.read_bytes())
    if (
        report["plan_sha256"] != fingerprint(path)["sha256"]
        or report["source"] != plan["source"]
        or report["profiles"].keys() != RUST.keys()
        or report["pair_count"] != len(STARTS) * len(RUST)
    ):
        raise ValueError("Expected matched openings for this exact Rust plan")
    for name, profile in report["profiles"].items():
        pairs = profile["pairs"]
        if tuple((p["map"], p["opponent"], p["seed"]) for p in pairs) != STARTS:
            raise ValueError(f"Missing matched openings for {name}")
        for pair in pairs:
            for arm in ("previous", "candidate"):
                record = pair[arm]
                if (
                    record["archive_sha256"] != plan[arm][name]["sha256"]
                    or not re.fullmatch("[0-9a-f]{64}", record["replay_sha256"])
                    or not re.fullmatch("[0-9a-f]{64}", record["game_sha256"])
                    or not 0 < pair["comparison_tick"] <= record["end_tick"]
                    or not pair["metrics"]["accepted_unit_orders_per_minute"][arm] > 0
                ):
                    raise ValueError(f"Unverified {arm} opening for {name}")


def certify(folder, runs):
    """Only local verification has access to the raw replays and telemetry."""
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    from rust_evidence import verify

    report = verify(folder, runs)
    for profile in report["profiles"].values():
        for pair in profile["pairs"]:
            pair.pop("run")
    check_openings(folder, report)
    output = folder / "openings.json"
    tmp = output.with_suffix(".new")
    tmp.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    tmp.replace(output)
    print(
        f"Verified {report['pair_count']} opening pairs, {report['changed_order_pairs']} with changed orders"
    )


def release_inputs(folder, action, *, smoke=False):
    selected = select(folder, action, smoke=smoke)
    if action.startswith("refresh-"):
        check_openings(folder, json.loads((folder / "openings.json").read_bytes()))
    return selected


def publish(folder, action, get, upload):
    old, new, paths = release_inputs(folder, action)
    current = live(get, participation=True)
    # An interrupted release can leave either pinned version in each Rust slot.
    for name, (digest, _) in current.items():
        if digest not in (old[name], new[name]):
            raise ValueError(f"Unknown live version of {name}")
    for name, path in paths.items():
        if current[name][0] == new[name]:
            continue
        upload(RUST[name], path)
        observed = live(get, participation=False)
        if observed[name][0] != new[name] or any(
            observed[n] != current[n] for n in SLOTS if n != name
        ):
            raise ValueError(f"Roster mismatch after updating {name}")
        current = observed
        print("Verified", name, *current[name], flush=True)
    if live(get, participation=True) != current:
        raise ValueError("Roster changed during final readback")
    print("Verified all 16 entries active and all eight Racket controls unchanged")


def sync(folder, action, ratings, state):
    old, new, _ = select(folder, action)
    observed = snapshot(ratings)
    if any(observed[n]["md5"] != new[n] for n in SLOTS):
        raise ValueError("Readback does not match the requested release")
    # The Racket release service owns a 12-slot reference. The full 16-slot
    # snapshot remains in ratings. Do not move its benchmark or source pins.
    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if (state / "pending.json").exists():
            raise ValueError("Finish the pending release first")
        ref = state / "reference.json"
        current = json.loads(ref.read_bytes())
        # A pilot may already have moved some profiles to the final build.
        # Match the same per-slot pins that publish checks on resume.
        if current["md5"].keys() != ROSTER.keys() or any(
            current["md5"][n] not in (old[n], new[n]) for n in ROSTER
        ):
            raise ValueError("Unexpected reference state")
        for n in ROSTER:
            if (
                current["md5"][n] == new[n]
                and observed[n]["updated"] != current["uploads"][n]
            ):
                raise ValueError(f"Reuploaded unchanged account {n}")
            current["md5"][n] = new[n]
            current["uploads"][n] = observed[n]["updated"]
        tmp = ref.with_suffix(".new")
        tmp.write_text(json.dumps(current, indent=2) + "\n")
        tmp.replace(ref)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    games = commands.add_parser("smoke")
    for key in ("packages", "maps", "output"):
        games.add_argument(key, type=Path)
    prep = commands.add_parser("stage")
    prep.add_argument("source")
    for key in ("ratings", "before", "after", "results", "destination"):
        prep.add_argument(key, type=Path)
    evidence = commands.add_parser("certify")
    evidence.add_argument("folder", type=Path)
    evidence.add_argument("runs", type=Path, nargs="+")
    commands.add_parser("check").add_argument("action")
    record = commands.add_parser("sync")
    record.add_argument("action")
    record.add_argument("ratings", type=Path)
    record.add_argument("state", type=Path)
    args = parser.parse_args()
    if args.command == "smoke":
        smoke(args.packages, args.maps, args.output)
    elif args.command == "certify":
        certify(args.folder, args.runs)
    elif args.command == "check":
        release_inputs(DIRECTORY, args.action, smoke=True)
    elif args.command == "stage":
        stage(
            args.source,
            json.loads(args.ratings.read_bytes()),
            args.before,
            args.after,
            json.loads(args.results.read_bytes()),
            args.destination,
        )
    else:
        sync(DIRECTORY, args.action, json.loads(args.ratings.read_bytes()), args.state)


if __name__ == "__main__":
    main()
