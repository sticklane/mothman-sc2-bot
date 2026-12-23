#!/usr/bin/env python3
"""Stage and verify four local Rust v1 ladder packages from one matchplay binary."""

import argparse
import hashlib
import json
import os
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

import native_archive

POLICY = {"gas": True, "expand": True}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_archive(
    path,
    runtime,
    name,
    race,
    bot_id,
    binary_hash,
    control,
    fairplay_hash,
    *,
    support_tech=False,
    wait_for_support=False,
):
    policy = native_archive.standard_policy(
        race, **POLICY, support_tech=support_tech, wait_for_support=wait_for_support
    )
    expected_config = {"BotName": name, "BotRace": race, "BotPath": name}
    members = {name, "matchplay", "native_manifest.json", *native_archive.CONFIG_NAMES}
    with zipfile.ZipFile(path) as archive:
        if (
            len(archive.namelist()) != len(members)
            or set(archive.namelist()) != members
        ):
            raise ValueError(f"{name}: unexpected archive members")
        for member in native_archive.CONFIG_NAMES:
            if json.loads(archive.read(member)) != expected_config:
                raise ValueError(f"{name}: {member} does not match the v1 identity")
        manifest = json.loads(archive.read("native_manifest.json"))
        expected_manifest = {
            "format_version": 1,
            "name": name,
            "race": race,
            "ladder_bot_id": bot_id,
            "policy": policy,
            "matchplay_sha256": binary_hash,
            "profile_archive_sha256": control["sha256"],
            "profile_archive_config": control["config"],
            "fairplay_source_sha256": fairplay_hash,
        }
        if any(manifest.get(key) != value for key, value in expected_manifest.items()):
            raise ValueError(f"{name}: manifest does not match staging inputs")
        runtime.mkdir(parents=True)
        for member in sorted(members):
            mode = archive.getinfo(member).external_attr >> 16
            expected_mode = 0o755 if member in (name, "matchplay") else 0o644
            if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != expected_mode:
                raise ValueError(f"{name}: unexpected file mode for {member}")
            target = runtime / member
            target.write_bytes(archive.read(member))
            target.chmod(expected_mode)

    result = subprocess.run(
        [runtime / name, "--dry-run"],
        cwd=runtime.parent,
        check=True,
        capture_output=True,
        text=True,
        timeout=15,
    )
    report = json.loads(result.stdout)
    expected_report = {
        "status": "DRY_RUN_OK",
        "engine": "rust_native_matchplay",
        "bot_name": name,
        "resolved_race": race,
        "started_as_random": race == "Random",
        "cheese_mode": False,
        "fairplay_profile": manifest["fairplay_profile"],
        "caps": manifest["caps"],
        "policy": policy,
        "matchplay_sha256": binary_hash,
        "ladder_bot_id": bot_id,
    }
    if report != expected_report or result.stderr:
        raise ValueError(f"{name}: extracted launcher reported unexpected settings")
    return manifest, report


def stage(binary, destination, *, support_tech=False, wait_for_support=False):
    destination = destination.parent.resolve() / destination.name
    if destination.is_symlink() or destination.exists():
        raise FileExistsError(f"destination already exists: {destination}")
    if destination.resolve().is_relative_to(native_archive.ROOT.resolve()):
        raise ValueError("destination must be outside the repository")
    destination.parent.mkdir(parents=True, exist_ok=True)

    fairplay_hash = sha256(native_archive.FAIRPLAY_SOURCE)
    controls = {}
    for name in native_archive.RACES:
        source = native_archive.LADDER_SOURCE / f"{name}.zip"
        config, checksum = native_archive.load_profile(source, name=name)
        controls[name] = {"source": str(source), "sha256": checksum, "config": config}

    with tempfile.TemporaryDirectory(
        prefix=".native-v1-", dir=destination.parent
    ) as scratch:
        scratch = Path(scratch)
        snapshot = scratch / "matchplay"
        payload = native_archive.load_binary(binary)
        snapshot.write_bytes(payload)
        snapshot.chmod(0o755)
        binary_hash = native_archive.digest(payload)
        output = scratch / "output"
        report = {
            "format_version": 1,
            "scope": "local staging",
            "matchplay_sha256": binary_hash,
            "fairplay_source_sha256": fairplay_hash,
            "slots": {},
        }
        for bot_id, name in native_archive.LADDER_NAMES.items():
            if name not in native_archive.RACES:
                continue
            control = controls[name]
            archive = native_archive.build_archive(
                snapshot,
                Path(control["source"]),
                output,
                native_archive.FAIRPLAY_SOURCE,
                ladder_bot_id=bot_id,
                support_tech=support_tech,
                wait_for_support=wait_for_support,
                **POLICY,
            )
            runtime = output / "runtime" / name
            manifest, preview = verify_archive(
                archive,
                runtime,
                name,
                native_archive.RACES[name],
                bot_id,
                binary_hash,
                control,
                fairplay_hash,
                support_tech=support_tech,
                wait_for_support=wait_for_support,
            )
            report["slots"][name] = {
                "archive": archive.name,
                "archive_sha256": sha256(archive),
                "launcher": str((runtime / name).relative_to(output)),
                "control": control,
                "manifest": manifest,
                "dry_run": preview,
            }
        if set(report["slots"]) != set(controls):
            raise ValueError("incomplete native v1 slot set")
        for control in controls.values():
            if sha256(Path(control["source"])) != control["sha256"]:
                raise ValueError(f"control changed during staging: {control['source']}")
        if sha256(native_archive.FAIRPLAY_SOURCE) != fairplay_hash:
            raise ValueError("fairplay source changed during staging")
        (output / "manifest.json").write_bytes(native_archive.json_bytes(report))

        # Reserve a new directory after verification. mkdir also rejects a
        # competing stage if one finished while these archives were built.
        destination.mkdir()
        for entry in sorted(output.iterdir()):
            os.rename(entry, destination / entry.name)
    return destination / "manifest.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="frozen musl matchplay")
    parser.add_argument(
        "destination", type=Path, help="new local directory outside the repository"
    )
    parser.add_argument(
        "--support-tech",
        action="store_true",
        help="enable support units for Terran and Protoss",
    )
    parser.add_argument(
        "--wait-for-support",
        action="store_true",
        help="wait for support before attacking",
    )
    args = parser.parse_args()
    try:
        print(
            stage(
                args.binary,
                args.destination,
                support_tech=args.support_tech,
                wait_for_support=args.wait_for_support,
            )
        )
    except (
        ValueError,
        TypeError,
        OSError,
        subprocess.SubprocessError,
        zipfile.BadZipFile,
    ) as error:
        parser.exit(1, f"stage_native_v1: {error}\n")


if __name__ == "__main__":
    main()
