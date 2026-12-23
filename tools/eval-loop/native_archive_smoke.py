"""Verify a frozen local BotZip guest in an offline SC2 duel."""

import argparse
import hashlib
import io
import json
import math
import re
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

from native_duel import run_duel, validate_archive_policy, validate_guest_policy
from native_match import RACES
from native_opening import MAP, resolve_map

LOOP_LIMIT = 1024
TWELVE_POOL_LOOP_LIMIT = 4096
TERMINAL_LOOP_LIMIT = 26880
CONFIGS = ("config.json", "bot_config.json")
MANIFEST = "native_manifest.json"
BINARY = "matchplay"
NAMES = {f"Mothman-{race[0] if race != 'Random' else 'X'}": race for race in RACES}
NAMES.update({f"{name}2": race for name, race in NAMES.items()})
CAP_KEYS = ("apm", "epm", "burst_apm")
DEFAULT_POLICY = {"gas": False, "expand": False}
AUTO_ENTRY = "Mothman-XC"
AUTO_POLICY = {"gas": True, "expand": True, "auto_opening": True}
TWELVE_POOL_ENTRY = "Mothman-ZC"
TWELVE_POOL_PROFILE = "zvp-12pool-ling-flood"
TWELVE_POOL_POLICY = {"gas": True, "expand": True, "twelve_pool": True}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def extract_archive(
    source, expected_sha256, directory, *, experimental_12_pool=False, automatic=False
):
    if experimental_12_pool and automatic:
        raise ValueError("choose one experimental archive profile")
    if not re.fullmatch(r"[0-9a-f]{64}", expected_sha256):
        raise ValueError("expected a lowercase archive SHA-256")
    payload = source.read_bytes()
    if hashlib.sha256(payload).hexdigest() != expected_sha256:
        raise ValueError("archive SHA-256 does not match the frozen digest")

    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        members = archive.infolist()
        names = {member.filename for member in members}
        allowed = {TWELVE_POOL_ENTRY: "Zerg"} if experimental_12_pool else NAMES
        if automatic:
            allowed = {AUTO_ENTRY: "Random"}
        entries = names & allowed.keys()
        if len(entries) != 1:
            raise ValueError("expected exactly one supported archive entry point")
        entry = entries.pop()
        if len(members) != 5 or names != {entry, *CONFIGS, MANIFEST, BINARY}:
            raise ValueError("unexpected archive members")
        for member in members:
            executable = member.filename in (entry, BINARY)
            max_size = 64 * 1024**2 if member.filename == BINARY else 4096
            expected_mode = stat.S_IFREG | (0o755 if executable else 0o644)
            if (
                member.external_attr >> 16 != expected_mode
                or not 0 < member.file_size <= max_size
            ):
                raise ValueError(f"invalid archive member {member.filename}")
        documents = [
            json.loads(archive.read(name), object_pairs_hook=unique_object)
            for name in (*CONFIGS, MANIFEST)
        ]
        expected = {"BotName": entry, "BotRace": allowed[entry], "BotPath": entry}
        if experimental_12_pool or automatic:
            expected.update(
                CheeseMode=True,
                CheeseProfile="auto" if automatic else TWELVE_POOL_PROFILE,
            )
        config, bot_config, manifest = documents
        if config != expected or bot_config != expected:
            raise ValueError("archive config disagrees with its entry point")
        if not isinstance(manifest, dict) or (
            manifest.get("format_version") != 1
            or manifest.get("name") != entry
            or manifest.get("race") != allowed[entry]
        ):
            raise ValueError("archive manifest disagrees with its configuration")
        caps = manifest.get("caps")
        if (
            not isinstance(caps, dict)
            or caps.keys() != set(CAP_KEYS)
            or any(
                type(cap) not in (int, float) or not math.isfinite(cap) or cap <= 0
                for cap in caps.values()
            )
        ):
            raise ValueError("invalid archive caps")
        policy = validate_archive_policy(manifest.get("policy", DEFAULT_POLICY))
        if policy.get("support_tech"):
            validate_guest_policy(policy, manifest["race"])
        if experimental_12_pool:
            if (
                manifest.get("cheese_mode") is not True
                or manifest.get("cheese_profile") != TWELVE_POOL_PROFILE
                or policy != TWELVE_POOL_POLICY
            ):
                raise ValueError("archive is missing the experimental 12 Pool profile")
        elif automatic:
            if (
                manifest.get("cheese_mode") is not True
                or manifest.get("cheese_profile") != "auto"
                or policy != AUTO_POLICY
            ):
                raise ValueError(
                    "archive is missing the experimental automatic XC profile"
                )
        elif (
            "auto_opening" in policy
            or "twelve_pool" in policy
            or manifest.get("cheese_mode", False) is not False
        ):
            raise ValueError("unexpected cheese profile on a standard archive")
        binary = archive.read(BINARY)
        if hashlib.sha256(binary).hexdigest() != manifest.get("matchplay_sha256"):
            raise ValueError("matchplay SHA-256 disagrees with the archive manifest")
        for name in (entry, BINARY, *CONFIGS, MANIFEST):
            data = binary if name == BINARY else archive.read(name)
            member_path = directory / name
            with member_path.open("xb") as stream:
                stream.write(data)
            member_path.chmod(0o755 if name in (entry, BINARY) else 0o644)
    return directory / entry, manifest


def verify_twelve_pool(report):
    """Require receipts for actions that the engine accepted in the guest match."""
    guest = report["guest"]
    if report["host"]["race"] != "Protoss" or guest.get("twelve_pool") is not True:
        raise ValueError("expected an experimental 12 Pool guest against Protoss")
    stats = guest["stats"]
    pool = stats.get("pool_order")
    if (
        not isinstance(pool, dict)
        or any(
            type(pool.get(key)) is not int
            for key in ("tick", "food_used", "live_drones")
        )
        or not 0 < pool["tick"] < guest["end_tick"]
        or pool["tick"] % 4
        or pool["food_used"] != 12
        or pool["live_drones"] != 12
    ):
        raise ValueError("missing accepted Spawning Pool order at 12 supply")
    launch = stats.get("cheese_launch")
    if (
        not isinstance(launch, dict)
        or any(
            type(launch.get(key)) is not int
            for key in ("tick", "ordered_lings", "live_lings")
        )
        or not pool["tick"] < launch["tick"] < guest["end_tick"]
        or launch["tick"] % 4
        or not 0 < launch["ordered_lings"] <= launch["live_lings"]
    ):
        raise ValueError("missing accepted Zergling wave launch after the Pool order")
    return {"pool_order": pool, "wave_launch": launch}


def smoke(
    binary,
    map_path,
    archive,
    archive_sha256,
    *,
    replay=None,
    loop_limit=None,
    timeout=180,
    terminal=False,
    require_economy=False,
    experimental_12_pool=False,
    xc_against=None,
    seed=789,
):
    automatic = xc_against is not None
    if automatic and xc_against not in RACES:
        raise ValueError("invalid host for XC")
    if terminal and replay is None:
        raise ValueError("terminal archive smoke requires a replay output path")
    if require_economy and not terminal:
        raise ValueError("guest economy verification requires terminal archive smoke")
    if loop_limit is None:
        loop_limit = (
            TERMINAL_LOOP_LIMIT
            if terminal
            else (
                TWELVE_POOL_LOOP_LIMIT
                if experimental_12_pool or automatic
                else LOOP_LIMIT
            )
        )

    with tempfile.TemporaryDirectory(
        dir=archive.resolve().parent, prefix=".native-smoke-"
    ) as root:
        entry, manifest = extract_archive(
            archive,
            archive_sha256,
            Path(root),
            experimental_12_pool=experimental_12_pool,
            automatic=automatic,
        )
        policy = manifest.get("policy", DEFAULT_POLICY)
        if require_economy and not all(policy.values()):
            raise ValueError("guest economy verification requires gas and expansion")
        report = run_duel(
            binary,
            map_path,
            guest_race=manifest["race"],
            host_race=xc_against or ("Protoss" if experimental_12_pool else "Terran"),
            seed=seed,
            loop_limit=loop_limit,
            timeout=timeout,
            guest_archive_entry=entry,
            guest_archive_caps=tuple(manifest["caps"][key] for key in CAP_KEYS),
            guest_archive_policy=policy,
            replay=replay,
        )
        if terminal and report["host"]["result"] == "Limit":
            raise ValueError("archive smoke reached the loop limit before a result")
        if not terminal and any(
            report[player]["result"] != "Limit"
            or report[player]["end_tick"] != loop_limit
            for player in ("host", "guest")
        ):
            raise ValueError("both archive smoke players must reach the loop limit")
        if report["guest"]["binary_sha256"] != manifest["matchplay_sha256"]:
            raise ValueError("guest report used a different frozen matchplay binary")
        if automatic:
            guest = report["guest"]
            selected = guest["race"] == "Zerg" and xc_against == "Protoss"
            if (
                guest.get("opponent_requested") != xc_against
                or guest.get("auto_opening") is not True
                or guest.get("twelve_pool") is not selected
            ):
                raise ValueError("incorrect automatic opening")
            if not selected and any(
                guest["stats"].get(k) is not None
                for k in ("pool_order", "cheese_launch")
            ):
                raise ValueError("automatic fallback issued an opening order")
            report["xc_selection"] = "zvp-12pool-ling-flood" if selected else "standard"
        if experimental_12_pool or (automatic and selected):
            report["twelve_pool_evidence"] = verify_twelve_pool(report)
        if terminal:
            from duel_review import review

            try:
                report["replay_review"] = review(
                    report, require_economy=require_economy
                )
            except (KeyError, TypeError) as exc:
                raise ValueError(
                    f"invalid terminal replay or duel report ({exc})"
                ) from exc
        return {
            **report,
            "archive": str(archive.resolve()),
            "archive_sha256": archive_sha256,
            "archive_manifest": manifest,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="frozen native host matchplay")
    parser.add_argument("archive", type=Path, help="frozen guest BotZip")
    parser.add_argument("--archive-sha256", required=True)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument("--map", default=MAP)
    parser.add_argument(
        "--xc-against",
        choices=RACES,
        help="verify an experimental Random cheese guest against this declared race",
    )
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument("--replay", type=Path)
    parser.add_argument(
        "--experimental-12-pool",
        action="store_true",
        help="check the experimental Mothman-ZC guest opening against Protoss",
    )
    parser.add_argument(
        "--terminal",
        action="store_true",
        help="require a completed game and verify both results against --replay",
    )
    parser.add_argument(
        "--require-economy",
        action="store_true",
        help="in terminal mode, verify the guest's gas opening and second base",
    )
    parser.add_argument(
        "--loop-limit",
        type=int,
        help=(
            f"game loop limit (default {LOOP_LIMIT}, {TWELVE_POOL_LOOP_LIMIT} for "
            f"--experimental-12-pool, or {TERMINAL_LOOP_LIMIT} with --terminal)"
        ),
    )
    parser.add_argument("--timeout", type=int, default=180)
    args = parser.parse_args()
    try:
        report = smoke(
            args.binary,
            resolve_map(args.arena_dir, args.map),
            args.archive,
            args.archive_sha256,
            replay=args.replay,
            loop_limit=args.loop_limit,
            timeout=args.timeout,
            terminal=args.terminal,
            require_economy=args.require_economy,
            experimental_12_pool=args.experimental_12_pool,
            xc_against=args.xc_against,
            seed=args.seed,
        )
    except (ValueError, OSError, zipfile.BadZipFile, subprocess.SubprocessError) as exc:
        parser.error(str(exc))
    print(json.dumps(report))


if __name__ == "__main__":
    main()
