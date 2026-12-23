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

from native_duel import run_duel, validate_archive_policy
from native_match import RACES
from native_opening import MAP, resolve_map

LOOP_LIMIT = 1024
TERMINAL_LOOP_LIMIT = 26880
CONFIGS = ("config.json", "bot_config.json")
MANIFEST = "native_manifest.json"
BINARY = "matchplay"
NAMES = {f"Mothman-{race[0] if race != 'Random' else 'X'}": race for race in RACES}
NAMES.update({f"{name}2": race for name, race in NAMES.items()})
CAP_KEYS = ("apm", "epm", "burst_apm")
DEFAULT_POLICY = {"gas": False, "expand": False}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def extract_archive(source, expected_sha256, directory):
    if not re.fullmatch(r"[0-9a-f]{64}", expected_sha256):
        raise ValueError("expected a lowercase archive SHA-256")
    payload = source.read_bytes()
    if hashlib.sha256(payload).hexdigest() != expected_sha256:
        raise ValueError("archive SHA-256 does not match the frozen digest")

    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        members = archive.infolist()
        names = {member.filename for member in members}
        entries = names & NAMES.keys()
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
        expected = {"BotName": entry, "BotRace": NAMES[entry], "BotPath": entry}
        config, bot_config, manifest = documents
        if config != expected or bot_config != expected:
            raise ValueError("archive config disagrees with its entry point")
        if not isinstance(manifest, dict) or (
            manifest.get("format_version") != 1
            or manifest.get("name") != entry
            or manifest.get("race") != NAMES[entry]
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
        validate_archive_policy(manifest.get("policy", DEFAULT_POLICY))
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
):
    if terminal and replay is None:
        raise ValueError("terminal archive smoke requires a replay output path")
    if require_economy and not terminal:
        raise ValueError("guest economy verification requires terminal archive smoke")
    if loop_limit is None:
        loop_limit = TERMINAL_LOOP_LIMIT if terminal else LOOP_LIMIT

    with tempfile.TemporaryDirectory(
        dir=archive.resolve().parent, prefix=".native-smoke-"
    ) as root:
        entry, manifest = extract_archive(archive, archive_sha256, Path(root))
        policy = manifest.get("policy", DEFAULT_POLICY)
        if require_economy and not all(policy.values()):
            raise ValueError("guest economy verification requires gas and expansion")
        report = run_duel(
            binary,
            map_path,
            guest_race=manifest["race"],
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
    parser.add_argument("--replay", type=Path)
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
        help=f"game loop limit (default {LOOP_LIMIT}, or {TERMINAL_LOOP_LIMIT} with --terminal)",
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
        )
    except (ValueError, OSError, zipfile.BadZipFile, subprocess.SubprocessError) as exc:
        parser.error(str(exc))
    print(json.dumps(report))


if __name__ == "__main__":
    main()
