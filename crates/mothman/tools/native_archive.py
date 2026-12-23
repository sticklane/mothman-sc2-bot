#!/usr/bin/env python3
"""Package a frozen native matchplay binary for local ladder-manager launch."""

import argparse
import hashlib
import json
import math
import os
import re
import shlex
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

RACES = {
    "Mothman-P": "Protoss",
    "Mothman-T": "Terran",
    "Mothman-X": "Random",
    "Mothman-Z": "Zerg",
}
V2_NAMES = {f"{name}2": name for name in RACES}
CHEESE_NAME = "Mothman-ZC"
CHEESE_PROFILE = "zvp-12pool-ling-flood"
FAIRPLAY_SOURCE = (
    Path(__file__).resolve().parents[3] / "lib/fairplay/fairplay-types.rkt"
)
PROFILE_FIELDS = {"BotName", "BotRace", "BotPath", "BuildVersion", "BuildTimestampUtc"}
CONFIG_NAMES = ("config.json", "bot_config.json")
CAP_PROGRAM = """
(let* ([args (current-command-line-arguments)]
       [source (string->path (vector-ref args 0))])
  (define (get name) (dynamic-require source name))
  (for ([race (in-vector args 1)])
    (define profile ((get 'make-pro-fairplay-profile) (string->symbol race)))
    (displayln
      (list ((get 'fairplay-profile-name) profile)
            ((get 'fairplay-profile-rolling-60s-apm-cap) profile)
            ((get 'fairplay-profile-rolling-60s-epm-cap) profile)
            ((get 'fairplay-profile-rolling-5s-burst-apm-cap) profile)))))
"""


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def load_profile(source, *, name=None):
    with source.open("rb") as stream, zipfile.ZipFile(stream) as archive:
        configs = []
        for member in CONFIG_NAMES:
            members = [info for info in archive.infolist() if info.filename == member]
            if len(members) != 1 or members[0].file_size > 4096:
                raise ValueError(f"expected one small {member} in {source}")
            config = json.loads(
                archive.read(members[0]), object_pairs_hook=unique_object
            )
            if not isinstance(config, dict):
                raise TypeError(f"{member} must contain a JSON object")
            configs.append(config)
        if configs[0] != configs[1]:
            raise ValueError("source config.json and bot_config.json disagree")

        config = configs[0]
        source_name = config.get("BotName")
        race = config.get("BotRace")
        if not isinstance(source_name, str) or (
            source_name not in RACES and source_name not in V2_NAMES
        ):
            raise ValueError("expected a supported Mothman source profile name")
        base = V2_NAMES.get(source_name, source_name)
        if source_name in V2_NAMES and name != source_name:
            raise ValueError(
                "native v2 profile sources require their matching explicit name"
            )
        valid_names = {source_name, f"{base}2"}
        if source_name == "Mothman-Z":
            valid_names.add(CHEESE_NAME)
        if name is not None and name not in valid_names:
            raise ValueError(
                "archive name must match the source profile or a supported alias"
            )
        if (
            race != RACES[base]
            or "BotPath" not in config
            or set(config) - PROFILE_FIELDS
            or any(not isinstance(value, str) or not value for value in config.values())
        ):
            raise ValueError(
                f"unsupported or ambiguous source config for {source_name}"
            )
        if archive.namelist().count(source_name) != 1:
            raise ValueError(f"expected one manager entry point named {source_name}")
        stream.seek(0)
        source_digest = hashlib.file_digest(stream, "sha256").hexdigest()
    return config, source_digest


def load_caps(source, race):
    races = ("Protoss", "Terran", "Zerg") if race == "Random" else (race,)
    result = subprocess.run(
        ["racket", "-e", CAP_PROGRAM, "--", str(source.resolve()), *races],
        check=True,
        capture_output=True,
        text=True,
        timeout=15,
    )
    lines = result.stdout.splitlines()
    if len(lines) != len(races) or len(set(lines)) != 1:
        raise ValueError(f"fairplay caps are ambiguous for {race}")
    match = re.fullmatch(r"\(([\w.-]+) ([^\s]+) ([^\s]+) ([^\s]+)\)", lines[0])
    if match is None:
        raise ValueError("expected a fairplay profile name and three caps")
    name, *caps = match.groups()
    if any(not math.isfinite(float(cap)) or float(cap) <= 0 for cap in caps):
        raise ValueError("fairplay caps must be finite and positive")
    return name, tuple(str(float(cap)) for cap in caps)


def load_binary(binary):
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("matchplay must be an executable regular file")
    payload = binary.read_bytes()
    # Inspect the same bytes that go in the archive without executing them.
    with tempfile.NamedTemporaryFile() as snapshot:
        snapshot.write(payload)
        snapshot.flush()
        result = subprocess.run(
            ["readelf", "-W", "-h", "-l", "-d", snapshot.name],
            check=True,
            capture_output=True,
            text=True,
            env={**os.environ, "LC_ALL": "C"},
            timeout=15,
        )
    headers = result.stdout
    expected = (
        r"^\s*Class:\s+ELF64$",
        r"^\s*Data:\s+.*little endian$",
        r"^\s*Machine:\s+Advanced Micro Devices X86-64$",
        r"^\s*Type:\s+(EXEC |DYN \(Position-Independent Executable file\))",
        r"^\s*LOAD\s+.* R E ",
    )
    if (
        result.stderr
        or any(not re.search(pattern, headers, re.MULTILINE) for pattern in expected)
        or re.search(r"^\s*INTERP\s|\(NEEDED\)", headers, re.MULTILINE)
    ):
        raise ValueError(
            "matchplay must be a self-contained Linux x86-64 ELF executable"
        )
    return payload


def launcher(manifest, config_data, manifest_data):
    name, race = manifest["name"], manifest["race"]
    caps = manifest["caps"]
    apm, epm, burst = (caps[key] for key in ("apm", "epm", "burst_apm"))
    policy = manifest["policy"]
    policy_args = "".join(
        f" --{flag.replace('_', '-')}" for flag, enabled in policy.items() if enabled
    )
    report = {
        "status": "DRY_RUN_OK",
        "engine": "rust_native_matchplay",
        "bot_name": name,
        "resolved_race": race,
        "started_as_random": race == "Random",
        "cheese_mode": manifest.get("cheese_mode", False),
        "fairplay_profile": manifest["fairplay_profile"],
        "caps": caps,
        "policy": policy,
        "matchplay_sha256": manifest["matchplay_sha256"],
    }
    if "cheese_profile" in manifest:
        report["cheese_profile"] = manifest["cheese_profile"]
    checksums = "\n".join(
        [
            f"{manifest['matchplay_sha256']}  matchplay",
            f"{digest(config_data)}  config.json",
            f"{digest(config_data)}  bot_config.json",
            f"{digest(manifest_data)}  native_manifest.json",
        ]
    )
    return f"""#!/bin/sh
set -eu
case "$0" in
  */*) directory=${{0%/*}}/ ;;
  *) directory=. ;;
esac
CDPATH='' cd -P -- "$directory"
for arg do
  if [ "$arg" = --dry-run ]; then
    if [ "$#" -ne 1 ]; then
      printf '%s\\n' 'native archive: --dry-run must be used alone' >&2
      exit 1
    fi
    if [ "${{0##*/}}" != {name} ]; then
      printf '%s\\n' 'native archive: wrong profile entry point name' >&2
      exit 1
    fi
    if ! sha256sum -c --status <<'NATIVE_CHECKSUMS'
{checksums}
NATIVE_CHECKSUMS
    then
      printf '%s\\n' 'native archive: profile metadata or matchplay digest mismatch' >&2
      exit 1
    fi
    printf '%s\\n' {shlex.quote(json.dumps(report))}
    exit
  fi
done
# Some managers restore execute permission only on the named entry point.
if [ ! -x ./matchplay ]; then
  chmod u+x ./matchplay
fi
exec ./matchplay --race {race} --caps {apm} {epm} {burst}{policy_args} "$@"
""".encode("ascii")


def add_member(archive, name, data, mode=0o644):
    info = zipfile.ZipInfo(name)
    info.create_system = 3
    info.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)


def json_bytes(data):
    return (json.dumps(data, indent=2, sort_keys=True) + "\n").encode("utf-8")


def build_archive(
    binary,
    profile_source,
    output_dir,
    fairplay_source=FAIRPLAY_SOURCE,
    *,
    name=None,
    gas=False,
    expand=False,
    cheese_profile=None,
):
    policy = {"gas": gas, "expand": expand}
    if any(type(enabled) is not bool for enabled in policy.values()):
        raise ValueError("native archive policy flags must be booleans")
    profile, profile_digest = load_profile(profile_source, name=name)
    name = profile["BotName"] if name is None else name
    race = profile["BotRace"]
    cheese = {}
    if name == CHEESE_NAME:
        if cheese_profile != CHEESE_PROFILE:
            raise ValueError(
                f"{CHEESE_NAME} requires --cheese-profile {CHEESE_PROFILE}"
            )
        if not (gas and expand):
            raise ValueError(f"{CHEESE_NAME} requires --gas and --expand")
        policy["twelve_pool"] = True
        cheese = {"cheese_mode": True, "cheese_profile": cheese_profile}
    elif cheese_profile is not None:
        raise ValueError(f"--cheese-profile requires --name {CHEESE_NAME}")
    fairplay_digest = digest(fairplay_source.read_bytes())
    fairplay_name, caps = load_caps(fairplay_source, race)
    if digest(fairplay_source.read_bytes()) != fairplay_digest:
        raise ValueError("fairplay source changed during export")
    binary_data = load_binary(binary)
    config = {"BotName": name, "BotRace": race, "BotPath": name}
    if cheese:
        config.update(CheeseMode=True, CheeseProfile=cheese["cheese_profile"])
    config_data = json_bytes(config)
    manifest = {
        "format_version": 1,
        "scope": "Local loopback guest prototype",
        "strategy": (
            "Experimental native 12 Pool. The chosen opening runs without matchup selection."
            if cheese
            else "Native matchplay. Racket v1, v2, and cheese strategies are not included."
        ),
        "name": name,
        "race": race,
        "matchplay_sha256": digest(binary_data),
        "profile_archive_sha256": profile_digest,
        "profile_archive_config": profile,
        "fairplay_source_sha256": fairplay_digest,
        "fairplay_profile": fairplay_name,
        "caps": dict(zip(("apm", "epm", "burst_apm"), map(float, caps))),
        "policy": policy,
        **cheese,
    }
    manifest_data = json_bytes(manifest)
    output_dir.mkdir(parents=True, exist_ok=True)
    destination = output_dir / f"{name}.zip"
    with tempfile.NamedTemporaryFile(dir=output_dir) as staged:
        with zipfile.ZipFile(staged, "w") as archive:
            add_member(
                archive, name, launcher(manifest, config_data, manifest_data), 0o755
            )
            add_member(archive, "matchplay", binary_data, 0o755)
            for member in CONFIG_NAMES:
                add_member(archive, member, config_data)
            add_member(archive, "native_manifest.json", manifest_data)
        staged.flush()
        os.fchmod(staged.fileno(), 0o644)
        os.link(staged.name, destination)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--binary", type=Path, required=True, help="frozen musl matchplay"
    )
    parser.add_argument(
        "--profile-source", type=Path, required=True, help="existing ladder ZIP"
    )
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument(
        "--name",
        choices=(*RACES, *V2_NAMES, CHEESE_NAME),
        help="archive entry point name, including a same-race v2 alias or experimental ZC",
    )
    parser.add_argument(
        "--cheese-profile", choices=(CHEESE_PROFILE,), help="explicit opening for ZC"
    )
    parser.add_argument("--fairplay-source", type=Path, default=FAIRPLAY_SOURCE)
    parser.add_argument("--gas", action="store_true", help="bake in native gas mining")
    parser.add_argument(
        "--expand", action="store_true", help="bake in native expansion"
    )
    args = parser.parse_args()
    try:
        print(
            build_archive(
                args.binary,
                args.profile_source,
                args.output_dir,
                args.fairplay_source,
                name=args.name,
                gas=args.gas,
                expand=args.expand,
                cheese_profile=args.cheese_profile,
            )
        )
    except (
        ValueError,
        TypeError,
        OSError,
        subprocess.SubprocessError,
        zipfile.BadZipFile,
    ) as err:
        parser.exit(1, f"native_archive: {err}\n")


if __name__ == "__main__":
    main()
