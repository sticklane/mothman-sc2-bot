#!/usr/bin/env python3
"""Stage local Rust v1 versus Racket v2 matches from verified packages."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

import native_archive
from stage_native_v1 import sha256, verify_archive

MATCH_ORDER = ("Mothman-P", "Mothman-T", "Mothman-Z", "Mothman-X")
RUNNER_NAMES = (
    '("Mothman", "Mothman-X", "Mothman-Z", "Mothman-T", "Mothman-P", "Mothman-R")'
)


def read_json(data):
    return json.loads(data, object_pairs_hook=native_archive.unique_object)


def check_release_md5(path, name, reference):
    with path.open("rb") as stream:
        digest = hashlib.file_digest(
            stream, lambda: hashlib.md5(usedforsecurity=False)
        ).hexdigest()
    if digest != reference.get(name):
        raise ValueError(f"{name}: release reference MD5 mismatch")
    return digest


def rebuild_v2(source, destination, name, target):
    # Match the ZIP layout in deploy-aiarena.yml, including member order,
    # timestamps, permissions and the release workflow's compression behavior.
    with (
        zipfile.ZipFile(source) as original,
        zipfile.ZipFile(
            destination, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9
        ) as rebuilt,
    ):
        for member in original.infolist():
            data = original.read(member)
            filename = target if member.filename == name else member.filename
            if filename in native_archive.CONFIG_NAMES:
                config = read_json(data)
                config["BotName"] = target
                data = (json.dumps(config, indent=2) + "\n").encode()
            elif filename == "run.py":
                text = data.decode()
                data = text.replace(
                    RUNNER_NAMES, f'("{target}", {RUNNER_NAMES[1:]}'
                ).encode()
            entry = zipfile.ZipInfo(filename, date_time=member.date_time)
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.create_system = 3
            entry.external_attr = member.external_attr
            rebuilt.writestr(entry, data)


def stage(
    slots,
    destination,
    reference,
    map_path,
    seed=6791,
    *,
    candidate=None,
    support_tech=False,
    wait_for_support=False,
):
    destination = destination.parent.resolve() / destination.name
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"destination already exists: {destination}")
    if destination.resolve().is_relative_to(native_archive.ROOT.resolve()):
        raise ValueError("destination must be outside the repository")
    if map_path.suffix != ".SC2Map" or not map_path.stem.strip():
        raise ValueError("map must be an SC2Map file")
    if not 0 <= seed <= 2**32 - len(MATCH_ORDER):
        raise ValueError("seed and match offsets must fit in uint32")

    if candidate is not None and candidate not in MATCH_ORDER:
        raise ValueError("expected a v1 candidate")
    reference_data = reference.read_bytes()
    release = read_json(reference_data)
    slots_data = (slots / "manifest.json").read_bytes()
    staged = read_json(slots_data)
    if staged["format_version"] != 1 or set(staged["slots"]) != set(MATCH_ORDER):
        raise ValueError("expected a staging manifest for all four Rust v1 slots")
    bot_ids = {name: bot_id for bot_id, name in native_archive.LADDER_NAMES.items()}
    destination.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(
        prefix=".comparison-", dir=destination.parent
    ) as area:
        area = Path(area)
        output = area / "output"
        ladder = output / "ladder"
        ladder.mkdir(parents=True)
        staged_map = output / "maps" / map_path.name
        staged_map.parent.mkdir()
        shutil.copyfile(map_path, staged_map)
        with staged_map.open("rb") as stream:
            if stream.read(4) not in (b"MPQ\x1a", b"MPQ\x1b"):
                raise ValueError("map does not have an MPQ archive header")

        report = {
            "format_version": 1,
            "scope": "local Rust v1 versus recorded Racket v2 controls",
            "release_reference_sha256": native_archive.digest(reference_data),
            "release_snapshot": release.get("snapshot"),
            "rust_staging_manifest_sha256": native_archive.digest(slots_data),
            "matchplay_sha256": staged["matchplay_sha256"],
            "map": {
                "path": str(staged_map.relative_to(output)),
                "sha256": sha256(staged_map),
            },
            "slots": {},
        }
        matches = []
        for offset, name in enumerate(MATCH_ORDER):
            race = native_archive.RACES[name]
            target = f"{name}2"
            filename = f"{name}.zip"
            record = staged["slots"][name]
            if record["archive"] != filename:
                raise ValueError(f"{name}: unexpected staged archive name")
            rust = ladder / filename
            shutil.copyfile(slots / filename, rust)
            rust_hash = sha256(rust)
            if rust_hash != record["archive_sha256"]:
                raise ValueError(f"{name}: staged Rust archive SHA-256 mismatch")

            source = native_archive.LADDER_SOURCE / filename
            source_md5 = check_release_md5(
                source, name, release["md5"] | release.get("racket_sources", {})
            )
            config, source_hash = native_archive.load_profile(source, name=name)
            control = {"config": config, "sha256": source_hash}
            if any(record["control"][key] != value for key, value in control.items()):
                raise ValueError(
                    f"{name}: release source differs from the Rust staging manifest"
                )
            manifest, dry_run = verify_archive(
                rust,
                area / "runtime" / name,
                name,
                race,
                bot_ids[name],
                staged["matchplay_sha256"],
                control,
                staged["fairplay_source_sha256"],
                support_tech=support_tech,
                wait_for_support=wait_for_support,
            )
            if manifest != record["manifest"] or dry_run != record["dry_run"]:
                raise ValueError(
                    f"{name}: runtime identity differs from the Rust staging manifest"
                )

            racket = ladder / f"{target}.zip"
            rebuild_v2(source, racket, name, target)
            target_md5 = check_release_md5(racket, target, release["md5"])
            if sha256(source) != source_hash:
                raise ValueError(f"{name}: Racket source changed during staging")
            matches.append(
                {
                    "bot": name,
                    "opponent": target,
                    "map": map_path.stem,
                    "random_seed": seed + offset,
                }
            )
            report["slots"][name] = {
                "rust_archive": str(rust.relative_to(output)),
                "rust_archive_sha256": rust_hash,
                "rust_dry_run": dry_run,
                "racket_source_md5": source_md5,
                "racket_archive": str(racket.relative_to(output)),
                "racket_archive_md5": target_md5,
            }

        if candidate is not None:
            report["candidate"] = candidate
            matches = [
                match | {"bot": candidate}
                for match in matches
                if match["bot"] != "Mothman-X"
            ]
        matches_path = output / "matches.json"
        matches_path.write_bytes(native_archive.json_bytes(matches))
        report["matches_sha256"] = sha256(matches_path)
        manifest_path = output / "comparison_manifest.json"
        manifest_path.write_bytes(native_archive.json_bytes(report))
        destination.mkdir()
        for entry in sorted(output.iterdir()):
            os.rename(entry, destination / entry.name)
    return destination / manifest_path.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("slots", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--reference", required=True, type=Path)
    parser.add_argument("--map", required=True, type=Path, dest="map_path")
    parser.add_argument("--candidate", choices=MATCH_ORDER)
    parser.add_argument("--seed", default=6791, type=int)
    parser.add_argument(
        "--support-tech",
        action="store_true",
        help="require Rust archives staged with support units",
    )
    parser.add_argument(
        "--wait-for-support",
        action="store_true",
        help="require Rust archives staged to wait for support",
    )
    args = parser.parse_args()
    try:
        print(
            stage(
                args.slots,
                args.destination,
                args.reference,
                args.map_path,
                args.seed,
                candidate=args.candidate,
                support_tech=args.support_tech,
                wait_for_support=args.wait_for_support,
            )
        )
    except (
        KeyError,
        TypeError,
        ValueError,
        OSError,
        subprocess.SubprocessError,
        zipfile.BadZipFile,
    ) as error:
        parser.exit(1, f"stage_comparison: {error}\n")


if __name__ == "__main__":
    main()
