"""Run a frozen native opening against the local SC2 drill image."""

import argparse
import hashlib
import json
import os
import subprocess
import uuid
from pathlib import Path

from branch_drill import IMAGE, MAP

SC2_HOME = "/root/StarCraftII"
SC2 = f"{SC2_HOME}/Versions/Base75689/SC2_x64"
PORT = "5001"
BINARY = "/opening"
RUN_OPENING = """
set -eu
scratch=$(mktemp -d)
"$1" -listen 127.0.0.1 -port "$2" -dataDir "$PWD" -displayMode 0 -tempDir "$scratch" >/dev/null 2>&1 &
engine=$!
cleanup() {
    kill "$engine" 2>/dev/null || :
    wait "$engine" 2>/dev/null || :
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
shift
/opening "$@"
"""


def run_opening(
    binary, map_path, race, seed, caps, timeout, fronts=0, site=None, active=None
):
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"expected an executable frozen binary at {binary}")
    if not map_path.is_file():
        raise ValueError(f"missing SC2 map {map_path}")
    with binary.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    name = f"mothman-opening-{uuid.uuid4().hex}"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:{BINARY}:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{MAP}:ro",
        IMAGE,
        "-c",
        RUN_OPENING,
        "native-opening",
        SC2,
        PORT,
        MAP,
        race,
        str(seed),
        *map(str, caps),
        *(["--fronts", str(fronts)] if fronts else []),
        *(["--site", str(site)] if site else []),
        *(["--active-site", str(active)] if active else []),
    ]
    try:
        result = subprocess.run(
            command,
            check=True,
            timeout=timeout,
            stdout=subprocess.PIPE,
            text=True,
        )
    except (subprocess.TimeoutExpired, KeyboardInterrupt):
        try:
            subprocess.run(
                ["podman", "rm", "--force", name],
                timeout=15,
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        raise
    report = json.loads(result.stdout)
    if not isinstance(report, dict):
        raise TypeError("native opening must report a JSON object")
    with binary.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
            raise ValueError("frozen binary changed while the opening ran")
    return {**report, "binary_sha256": digest}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument(
        "--race", choices=("Terran", "Zerg", "Protoss", "Random"), required=True
    )
    parser.add_argument(
        "--caps", nargs=3, type=int, metavar=("APM", "EPM", "BURST"), required=True
    )
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument(
        "--timeout", type=int, default=180, help="maximum run time in seconds"
    )
    parser.add_argument("--fronts", type=int, choices=range(6), default=0)
    parser.add_argument(
        "--site",
        type=int,
        choices=range(1, 6),
        help="Isolate the selected site from the five-front layout",
    )
    parser.add_argument(
        "--active-site",
        type=int,
        choices=range(1, 6),
        help="Command just this group while keeping all encounters on the map",
    )
    args = parser.parse_args()
    if args.active_site and (args.site or args.active_site > args.fronts):
        parser.error("--active-site requires a deployed site and excludes --site")
    if args.site and args.fronts != 1:
        parser.error("--site requires --fronts 1")
    if not 0 < args.seed < 2**32 or min(args.caps) <= 0 or args.timeout <= 0:
        parser.error(
            "expected a positive uint32 seed, positive caps, and a positive timeout"
        )
    try:
        report = run_opening(
            args.binary.resolve(),
            (args.arena_dir / "maps" / MAP).resolve(),
            args.race,
            args.seed,
            args.caps,
            args.timeout,
            args.fronts,
            args.site,
            args.active_site,
        )
    except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"native opening: {error}\n")
    print(json.dumps(report))


if __name__ == "__main__":
    main()
