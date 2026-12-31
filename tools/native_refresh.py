"""Refresh all sixteen Rust competition 38 entries across the four playstyle pools."""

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

from crates.mothman.tools import native_archive
from tools.native_deploy import ROOT, ROSTER
from tools.native_register import OWNER, is_active, page, verify_archive
from tools.native_rollout import V1_SLOTS

STANDARD = {name: bot for bot, (name, _) in V1_SLOTS.items()}
TIMING_ATTACK = {f"Mothman-{race}R": 1602 + i for i, race in enumerate("ZTPX")}
RUSH = TIMING_ATTACK
MACRO_GREED = {f"Mothman-{race}2": 1505 + i for i, race in enumerate("ZTPX")}
CHEESE = {f"Mothman-{race}C": 1518 + i for i, race in enumerate("ZTPX")}
MIGRATABLE_RACKET_SLOTS = frozenset(MACRO_GREED.keys() | CHEESE.keys())
SLOTS = ROSTER | TIMING_ATTACK
RUST = dict(SLOTS)
CONTROLS = set()
DIRECTORY = ROOT / "ladder/refresh"


def is_native_archive(path):
    """Return True if path is a Rust native archive containing native_manifest.json."""
    if path.is_symlink() or not path.is_file():
        return False
    with zipfile.ZipFile(path) as archive:
        return "native_manifest.json" in archive.namelist()


def is_rush_to_timing_migration(name, prev_manifest, cand_manifest):
    """Allow the one-time W13 cutover on ZR/TR/PR/XR from legacy rush_goal -> timing_attack."""
    if name not in TIMING_ATTACK:
        return False
    prev_policy = prev_manifest.get("policy") or {}
    cand_policy = cand_manifest.get("policy") or {}
    return (
        prev_policy == {"rush_goal": True, "gas": True, "expand": True}
        and prev_manifest.get("cheese_mode") is True
        and prev_manifest.get("cheese_profile") == native_archive.RUSH_PROFILE
        and cand_policy.get("timing_attack") is True
        and cand_policy.get("rush_goal", False) is False
        and cand_manifest.get("cheese_mode", False) is False
        and prev_manifest.get("name") == cand_manifest.get("name") == name
        and prev_manifest.get("race") == cand_manifest.get("race")
        and prev_manifest.get("caps") == cand_manifest.get("caps")
        and prev_manifest.get("fairplay_profile")
        == cand_manifest.get("fairplay_profile")
        and prev_manifest.get("format_version")
        == cand_manifest.get("format_version")
        == 1
    )


def slot_transition_kind(folder, name):
    """Return 'racket' (2/C from Racket), 'rush-goal' (R from legacy Rush), or None (steady-state)."""
    prev_path = folder / "previous" / f"{name}.zip"
    cand_path = folder / "candidate" / f"{name}.zip"
    if not is_native_archive(prev_path):
        return "racket"
    with zipfile.ZipFile(prev_path) as zp, zipfile.ZipFile(cand_path) as zc:
        prev_manifest = json.loads(zp.read("native_manifest.json"))
        cand_manifest = json.loads(zc.read("native_manifest.json"))
    if is_rush_to_timing_migration(name, prev_manifest, cand_manifest):
        return native_archive.RUSH_PROFILE
    return None


def verify_racket_archive(path, name):
    """Validate a retired Racket BotZip retained as rollback baseline during one-time migration."""
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular retired Racket archive for {name}")
    base = native_archive.base_profile_name(name)
    race = native_archive.RACES[base]
    with zipfile.ZipFile(path) as archive:
        names = set(archive.namelist())
        if "native_manifest.json" in names or name not in names:
            raise ValueError(f"Invalid retired Racket archive layout for {name}")
        configs = []
        for member in native_archive.CONFIG_NAMES:
            if member not in names:
                raise ValueError(f"Missing {member} in retired Racket archive {name}")
            cfg = json.loads(
                archive.read(member), object_pairs_hook=native_archive.unique_object
            )
            if not isinstance(cfg, dict):
                raise TypeError(f"Invalid {member} in retired Racket archive {name}")
            configs.append(cfg)
        if configs[0] != configs[1]:
            raise ValueError(f"Mismatched configs in retired Racket archive {name}")
        cfg = configs[0]
        bot_path = cfg.get("BotPath")
        if (
            cfg.get("BotName") != name
            or cfg.get("BotRace") != race
            or not isinstance(bot_path, str)
            or not bot_path.endswith(".rkt")
            or bot_path not in names
        ):
            raise ValueError(f"Unexpected Racket metadata for {name}")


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
    pairings = [
        *((f"Mothman-{race}", f"Mothman-{race}R") for race in "ZTPX"),
        *((f"Mothman-{race}2", f"Mothman-{race}C") for race in "ZTPX"),
    ]
    for seed, (left, right) in enumerate(pairings, start=6791):
        for bot, opponent in ((left, right), (right, left)):
            yield {
                "bot": bot,
                "opponent": opponent,
                "map": "AcropolisAIE",
                "random_seed": seed,
            }


def smoke(packages, maps, output):
    """Test both sides of all 16 Rust playstyle profiles on frozen packages."""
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
    print(
        f"Verified all sixteen Rust profiles on both sides. Evidence in {summary}"
    )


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
                or report.get("rush_goal", False) is not (bot in CHEESE)
                or report.get("macro_greed", False) is not (bot in MACRO_GREED)
                or report.get("timing_attack", False) is not (bot in TIMING_ATTACK)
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
    request = re.fullmatch(
        r"(refresh|restore)-((?:[a-z][a-z0-9]*-)*)([0-9a-f]{12})", action
    )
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
        prev_path = folder / "previous" / f"{name}.zip"
        cand_path = folder / "candidate" / f"{name}.zip"
        for group, path in (("previous", prev_path), ("candidate", cand_path)):
            if path.parent.is_symlink() or fingerprint(path) != plan[group][name]:
                raise ValueError(f"Unpinned {group} archive for {name}")
        if smoke:
            verify_archive(cand_path, name)
        with zipfile.ZipFile(cand_path) as z:
            cand_manifest = json.loads(z.read("native_manifest.json"))
        binaries.add(cand_manifest.pop("matchplay_sha256"))
        if is_native_archive(prev_path):
            if smoke:
                verify_archive(prev_path, name, allow_legacy_rush=name in TIMING_ATTACK)
            with zipfile.ZipFile(prev_path) as z:
                prev_manifest = json.loads(z.read("native_manifest.json"))
            prev_manifest.pop("matchplay_sha256")
            if prev_manifest != cand_manifest and not is_rush_to_timing_migration(
                name, prev_manifest, cand_manifest
            ):
                raise ValueError(f"Refresh changed the profile of {name}")
        else:
            if name not in MIGRATABLE_RACKET_SLOTS:
                raise ValueError(
                    f"Non-native previous archive is not allowed for {name}"
                )
            verify_racket_archive(prev_path, name)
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


def check_openings(folder, report, *, strict_pro_openings=False):
    """Check the portable summary at publication, without local replay access."""
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    from rust_evidence import check_opening_health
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
        transition = slot_transition_kind(folder, name)
        pairs = profile["pairs"]
        if tuple((p["map"], p["opponent"], p["seed"]) for p in pairs) != STARTS:
            raise ValueError(f"Missing matched openings for {name}")
        for pair in pairs:
            cand = pair["candidate"]
            if (
                cand["archive_sha256"] != plan["candidate"][name]["sha256"]
                or not re.fullmatch("[0-9a-f]{64}", cand["replay_sha256"])
                or not re.fullmatch("[0-9a-f]{64}", cand["game_sha256"])
                or not 0 < pair["comparison_tick"] <= cand["end_tick"]
                or not pair["metrics"]["accepted_unit_orders_per_minute"]["candidate"]
                > 0
            ):
                raise ValueError(f"Unverified candidate opening for {name}")
            check_opening_health(
                name,
                pair,
                cheese_profiles=CHEESE,
                strict_pro_openings=strict_pro_openings,
            )
            prev = pair["previous"]
            if transition is None:
                if (
                    prev["archive_sha256"] != plan["previous"][name]["sha256"]
                    or not re.fullmatch("[0-9a-f]{64}", prev["replay_sha256"])
                    or not re.fullmatch("[0-9a-f]{64}", prev["game_sha256"])
                    or not 0 < pair["comparison_tick"] <= prev["end_tick"]
                    or not pair["metrics"]["accepted_unit_orders_per_minute"][
                        "previous"
                    ]
                    > 0
                ):
                    raise ValueError(f"Unverified previous opening for {name}")
            elif transition == "racket":
                if (
                    name not in MIGRATABLE_RACKET_SLOTS
                    or prev.get("migrated_from_racket") is not True
                    or prev.get("archive_sha256") != plan["previous"][name]["sha256"]
                ):
                    raise ValueError(
                        f"Unverified Racket migration opening record for {name}"
                    )
            else:
                # One-time W13 Rush -> Timing cutover on ZR/TR/PR/XR: accept either
                # candidate-only transition record or full verified previous record.
                is_transition_rec = (
                    prev.get("migrated_from_profile") == native_archive.RUSH_PROFILE
                    and prev.get("archive_sha256") == plan["previous"][name]["sha256"]
                )
                is_full_prev = (
                    prev.get("archive_sha256") == plan["previous"][name]["sha256"]
                    and isinstance(prev.get("replay_sha256"), str)
                    and re.fullmatch("[0-9a-f]{64}", prev["replay_sha256"])
                    and isinstance(prev.get("game_sha256"), str)
                    and re.fullmatch("[0-9a-f]{64}", prev["game_sha256"])
                    and isinstance(prev.get("end_tick"), int)
                    and 0 < pair["comparison_tick"] <= prev["end_tick"]
                    and (
                        pair["metrics"]["accepted_unit_orders_per_minute"].get(
                            "previous"
                        )
                        or 0
                    )
                    > 0
                )
                if name not in TIMING_ATTACK or not (
                    is_transition_rec or is_full_prev
                ):
                    raise ValueError(
                        f"Unverified Rush-to-Timing migration opening record for {name}"
                    )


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


def _expected_binary_sha256(path):
    """Return matchplay_sha256 from native_manifest.json, or None for retired Racket archives."""
    if not is_native_archive(path):
        return None
    with zipfile.ZipFile(path) as z:
        manifest = json.loads(z.read("native_manifest.json"))
    sha = manifest.get("matchplay_sha256")
    if not isinstance(sha, str) or not re.fullmatch("[0-9a-f]{64}", sha):
        raise ValueError(f"Missing valid matchplay_sha256 in {path}")
    return sha


def certify_reuse(folder, prior_openings, *, strict_pro_openings=False):
    """Reuse a previously certified openings.json when all 32 BotZips and matchplay binaries match.

    Strictly fail-closed: any 1-byte mismatch in any previous/candidate archive SHA-256 or
    embedded matchplay binary SHA-256 raises ValueError and requires a fresh openings48 run.
    """
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    from rust_evidence import check_opening_health
    from rust_lane import STARTS

    folder = Path(folder)
    plan_path = folder / "plan.json"
    plan_hash = fingerprint(plan_path)["sha256"]
    plan = json.loads(plan_path.read_bytes())
    select(folder, "refresh-" + plan["source"][:12], smoke=True)

    prior = json.loads(Path(prior_openings).read_bytes())
    if (
        not isinstance(prior, dict)
        or not isinstance(prior.get("profiles"), dict)
        or prior["profiles"].keys() != RUST.keys()
        or prior.get("pair_count") != len(STARTS) * len(RUST)
    ):
        raise ValueError("Prior openings.json does not cover the full 16-profile STARTS roster")

    for name in sorted(RUST):
        transition = slot_transition_kind(folder, name)
        cand_bin_sha = _expected_binary_sha256(folder / "candidate" / f"{name}.zip")
        prev_bin_sha = _expected_binary_sha256(folder / "previous" / f"{name}.zip")
        pairs = prior["profiles"][name].get("pairs")
        if not isinstance(pairs, list) or tuple(
            (p["map"], p["opponent"], p["seed"]) for p in pairs
        ) != STARTS:
            raise ValueError(f"Prior openings pairs do not match STARTS for {name}")
        for pair in pairs:
            cand = pair.get("candidate") or {}
            if (
                cand.get("archive_sha256") != plan["candidate"][name]["sha256"]
                or cand.get("binary_sha256") != cand_bin_sha
            ):
                raise ValueError(
                    f"Candidate archive or binary SHA mismatch for {name}; cannot reuse openings"
                )
            prev = pair.get("previous") or {}
            if prev.get("archive_sha256") != plan["previous"][name]["sha256"]:
                raise ValueError(
                    f"Previous archive SHA mismatch for {name}; cannot reuse openings"
                )
            if transition is None and prev.get("binary_sha256") != prev_bin_sha:
                raise ValueError(
                    f"Previous binary SHA mismatch for {name}; cannot reuse openings"
                )
            check_opening_health(
                name,
                pair,
                cheese_profiles=CHEESE,
                strict_pro_openings=strict_pro_openings,
            )

    report = dict(prior)
    report["reused_from_source"] = prior.get("source")
    report["reused_from_plan_sha256"] = prior.get("plan_sha256")
    report["source"] = plan["source"]
    report["plan_sha256"] = plan_hash
    check_openings(folder, report, strict_pro_openings=strict_pro_openings)
    output = folder / "openings.json"
    tmp = output.with_suffix(".new")
    tmp.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    tmp.replace(output)
    print(
        f"Reused verified {report['pair_count']} opening pairs "
        f"({report['changed_order_pairs']} with changed orders) from {prior_openings}"
    )
    return report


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
    print("Verified all 16 competition 38 Rust entries active")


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
    reuse = commands.add_parser("certify-reuse")
    reuse.add_argument("folder", type=Path)
    reuse.add_argument("prior_openings", type=Path)
    reuse.add_argument("--strict-pro-openings", action="store_true")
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
    elif args.command == "certify-reuse":
        certify_reuse(
            args.folder,
            args.prior_openings,
            strict_pro_openings=args.strict_pro_openings,
        )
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
