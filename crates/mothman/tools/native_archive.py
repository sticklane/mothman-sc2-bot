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
RUSH_NAMES = tuple(f"{name}R" for name in RACES)
TIMING_NAMES = RUSH_NAMES
CHEESE_NAMES = {f"{name}C": name for name in RACES}
CHEESE_NAME = "Mothman-ZC"
RANDOM_CHEESE_NAME = "Mothman-XC"
CHEESE_PROFILE = "zvp-12pool-ling-flood"
AUTO_PROFILE = "auto"
RUSH_PROFILE = "rush-goal"
MACRO_GREED_PROFILE = "macro-greed"
TIMING_ATTACK_PROFILE = "timing-attack"
STRATEGY = {
    None: "Native matchplay. Racket v1, v2, and cheese strategies are not included.",
    CHEESE_PROFILE: "Experimental native 12 Pool. The chosen opening runs without matchup selection.",
    AUTO_PROFILE: "Experimental matchup selection. Use native 12 Pool in ZvP and standard play otherwise.",
    RUSH_PROFILE: "Native 1-base cheese/rush opening for the race played.",
    MACRO_GREED_PROFILE: "Native greedy macro economy and tech scaling profile.",
    TIMING_ATTACK_PROFILE: "Native pro 2-base timing attack profile.",
}
# All 16 active AI Arena competition 38 slots (4 playstyle pools x 4 races).
LADDER_NAMES = {
    1458: "Mothman-Z",
    1459: "Mothman-T",
    1460: "Mothman-P",
    1461: "Mothman-X",
    1505: "Mothman-Z2",
    1506: "Mothman-T2",
    1507: "Mothman-P2",
    1508: "Mothman-X2",
    1518: "Mothman-ZC",
    1519: "Mothman-TC",
    1520: "Mothman-PC",
    1521: "Mothman-XC",
    1602: "Mothman-ZR",
    1603: "Mothman-TR",
    1604: "Mothman-PR",
    1605: "Mothman-XR",
}
LADDER_CHEESE_IDS = frozenset()
ROOT = Path(__file__).resolve().parents[3]
LADDER_SOURCE = ROOT / "ladder"
FAIRPLAY_SOURCE = ROOT / "lib/fairplay/fairplay-types.rkt"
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


def base_profile_name(name):
    if name in RACES:
        return name
    if name in V2_NAMES:
        return V2_NAMES[name]
    if name in CHEESE_NAMES:
        return CHEESE_NAMES[name]
    if name in RUSH_NAMES:
        return name[:-1]
    raise ValueError(f"unsupported Mothman profile name {name!r}")


def ladder_name(bot_id):
    if type(bot_id) is not int:
        raise ValueError("ladder bot ID must be an integer")
    if bot_id not in LADDER_NAMES:
        raise ValueError(f"unsupported ladder bot ID {bot_id}")
    return LADDER_NAMES[bot_id]


def load_profile(source, *, name=None, cheese_profile=None, rush_goal=False):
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
        if source_name in RACES:
            valid_names.add(f"{source_name}R")
            if rush_goal:
                valid_names.add(f"{source_name}C")
        if source_name == "Mothman-Z":
            valid_names.add(CHEESE_NAME)
        if source_name == "Mothman-X" and cheese_profile == AUTO_PROFILE:
            valid_names.add(RANDOM_CHEESE_NAME)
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
    if "ladder_bot_id" in manifest:
        report["ladder_bot_id"] = manifest["ladder_bot_id"]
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


def standard_policy(
    race,
    *,
    gas,
    expand,
    support_tech=False,
    wait_for_support=False,
    macro_greed=False,
    timing_attack=False,
):
    policy = {"gas": gas, "expand": expand}
    if support_tech and race != "Zerg":
        policy["support_tech"] = True
    if wait_for_support:
        policy["wait_for_support"] = True
    if macro_greed:
        policy["macro_greed"] = True
    if timing_attack:
        policy["timing_attack"] = True
    return policy


def build_archive(
    binary,
    profile_source,
    output_dir,
    fairplay_source=FAIRPLAY_SOURCE,
    *,
    name=None,
    gas=False,
    expand=False,
    support_tech=False,
    wait_for_support=False,
    rush_goal=False,
    macro_greed=False,
    timing_attack=False,
    cheese_profile=None,
    ladder_bot_id=None,
):
    if any(
        type(enabled) is not bool
        for enabled in (
            gas,
            expand,
            support_tech,
            wait_for_support,
            rush_goal,
            macro_greed,
            timing_attack,
        )
    ):
        raise ValueError("native archive policy flags must be booleans")
    if sum((rush_goal, macro_greed, timing_attack)) > 1:
        raise ValueError(
            "choose at most one of --rush-goal, --macro-greed, or --timing-attack"
        )
    if support_tech and not gas:
        raise ValueError("--support-tech requires --gas")
    if wait_for_support and not gas:
        raise ValueError("--wait-for-support requires --gas")
    if ladder_bot_id is not None:
        if name is not None:
            raise ValueError("choose either --ladder-bot-id or --name")
        name = ladder_name(ladder_bot_id)
        if profile_source is None:
            profile_source = LADDER_SOURCE / f"{base_profile_name(name)}.zip"
    if profile_source is None:
        raise ValueError("--profile-source is required without --ladder-bot-id")
    if wait_for_support and name in CHEESE_NAMES:
        raise ValueError("--wait-for-support requires a standard profile")
    if name in TIMING_NAMES:
        if timing_attack:
            if not (gas and expand):
                raise ValueError(
                    f"{name} with --timing-attack requires --gas and --expand"
                )
            if cheese_profile is not None:
                raise ValueError(
                    "--timing-attack cannot be combined with --cheese-profile"
                )
        elif rush_goal:
            if not (gas and expand):
                raise ValueError(f"{name} requires --rush-goal, --gas, and --expand")
            if cheese_profile is not None or support_tech or wait_for_support:
                raise ValueError(
                    f"{name} uses only --rush-goal, --gas, and --expand as policy flags"
                )
        else:
            raise ValueError(
                f"{name} requires --timing-attack (or legacy --rush-goal), --gas, and --expand"
            )
    elif timing_attack:
        raise ValueError(
            "--timing-attack requires a matching Mothman timing archive name"
        )
    elif rush_goal:
        if name not in CHEESE_NAMES:
            raise ValueError(
                "--rush-goal requires a matching Mothman cheese or rush archive name"
            )
        if not (gas and expand):
            raise ValueError(f"{name} requires --rush-goal, --gas, and --expand")
        if cheese_profile is not None or support_tech or wait_for_support:
            raise ValueError(
                f"{name} uses only --rush-goal, --gas, and --expand as policy flags"
            )
    if macro_greed:
        if name not in V2_NAMES:
            raise ValueError(
                "--macro-greed requires a matching Mothman v2 archive name"
            )
        if not (gas and expand):
            raise ValueError(f"{name} with --macro-greed requires --gas and --expand")
        if cheese_profile is not None:
            raise ValueError("--macro-greed cannot be combined with --cheese-profile")
    profile, profile_digest = load_profile(
        profile_source,
        name=name,
        cheese_profile=cheese_profile,
        rush_goal=rush_goal,
    )
    name = profile["BotName"] if name is None else name
    race = profile["BotRace"]
    if support_tech and name == RANDOM_CHEESE_NAME:
        raise ValueError("--support-tech requires the standard Random profile")
    policy = standard_policy(
        race,
        gas=gas,
        expand=expand,
        support_tech=support_tech,
        wait_for_support=wait_for_support,
        macro_greed=macro_greed,
        timing_attack=timing_attack,
    )
    cheese = {}
    strategy_key = cheese_profile
    if rush_goal:
        policy = {"rush_goal": True, **policy}
        cheese_profile = RUSH_PROFILE
        strategy_key = cheese_profile
        cheese = {"cheese_mode": True, "cheese_profile": cheese_profile}
    elif macro_greed:
        strategy_key = MACRO_GREED_PROFILE
    elif timing_attack:
        strategy_key = TIMING_ATTACK_PROFILE
    elif name in (CHEESE_NAME, RANDOM_CHEESE_NAME):
        required_profile = CHEESE_PROFILE if name == CHEESE_NAME else AUTO_PROFILE
        if cheese_profile != required_profile:
            raise ValueError(f"{name} requires --cheese-profile {required_profile}")
        if not (gas and expand):
            raise ValueError(f"{name} requires --gas and --expand")
        policy["auto_opening" if cheese_profile == AUTO_PROFILE else "twelve_pool"] = (
            True
        )
        cheese = {"cheese_mode": True, "cheese_profile": cheese_profile}
    elif name in CHEESE_NAMES:
        raise ValueError(f"{name} requires --rush-goal")
    elif cheese_profile is not None:
        raise ValueError(
            f"--cheese-profile requires --name {CHEESE_NAME} or {RANDOM_CHEESE_NAME}"
        )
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
        "strategy": STRATEGY[strategy_key],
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
    if ladder_bot_id is not None:
        manifest["ladder_bot_id"] = ladder_bot_id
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
        "--profile-source",
        type=Path,
        help="existing ladder ZIP (derived from --ladder-bot-id when omitted)",
    )
    parser.add_argument("--output-dir", type=Path, required=True)
    identity = parser.add_mutually_exclusive_group()
    identity.add_argument(
        "--name",
        choices=(*RACES, *V2_NAMES, *CHEESE_NAMES, *RUSH_NAMES),
        help="archive entry point name across all 16 standard, greedy macro, cheese/timing, and rush slots",
    )
    identity.add_argument(
        "--ladder-bot-id", type=int, help="active AI Arena competition 38 bot ID"
    )
    parser.add_argument(
        "--cheese-profile",
        choices=(CHEESE_PROFILE, AUTO_PROFILE),
        help="legacy fixed 12 Pool for ZC or matchup selection for XC",
    )
    parser.add_argument("--fairplay-source", type=Path, default=FAIRPLAY_SOURCE)
    parser.add_argument("--gas", action="store_true", help="bake in native gas mining")
    parser.add_argument(
        "--rush-goal",
        action="store_true",
        help="bake in the native 1-base cheese/rush opening for the matching archive",
    )
    parser.add_argument(
        "--macro-greed",
        action="store_true",
        help="bake in the greedy macro profile for the matching v2 archive",
    )
    parser.add_argument(
        "--timing-attack",
        action="store_true",
        help="bake in the pro 2-base timing attack profile for the matching R archive",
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
    parser.add_argument(
        "--expand", action="store_true", help="bake in native expansion"
    )
    args = parser.parse_args()
    if args.profile_source is None and args.ladder_bot_id is None:
        parser.error("--profile-source is required without --ladder-bot-id")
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
                support_tech=args.support_tech,
                wait_for_support=args.wait_for_support,
                rush_goal=args.rush_goal,
                macro_greed=args.macro_greed,
                timing_attack=args.timing_attack,
                cheese_profile=args.cheese_profile,
                ladder_bot_id=args.ladder_bot_id,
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
