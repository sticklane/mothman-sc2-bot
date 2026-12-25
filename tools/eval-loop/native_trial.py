"""Build one frozen Mothman variant in an isolated Cargo output directory."""

import argparse
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from native_opening import sha256

TARGET = "x86_64-unknown-linux-musl"
BINS = ("guards", "matchplay", "siege")


def inputs(crate):
    paths = [
        crate / "Cargo.toml",
        crate / "Cargo.lock",
        *sorted((crate / "src").rglob("*")),
    ]
    return {str(p.relative_to(crate)): sha256(p) for p in paths if p.is_file()}


def build(crate, output, bins, toolchain):
    crate, output = crate.resolve(), output.resolve()
    if output.is_relative_to(crate):
        raise ValueError("store trial builds outside the crate")
    if not bins or not set(bins).issubset(BINS):
        raise ValueError("expected guards, matchplay or siege")
    output.mkdir(parents=True, exist_ok=False)
    source = output / "crate"
    source.mkdir()
    before = inputs(crate)
    for name in ("Cargo.toml", "Cargo.lock"):
        shutil.copy2(crate / name, source / name)
    shutil.copytree(crate / "src", source / "src")
    if before != inputs(source):
        raise ValueError("crate changed during capture")
    # Alternate paths can have identical Cargo fingerprints and older mtimes.
    # Keep both the dependency artifacts and the final executable private.
    with tempfile.TemporaryDirectory(prefix="cargo-", dir=output) as scratch:
        return compile_snapshot(source, before, output, Path(scratch), bins, toolchain)


def compile_snapshot(source, before, output, target, bins, toolchain):
    env = os.environ.copy()
    for key in ("CARGO_TARGET_DIR", "CARGO_BUILD_TARGET_DIR", "CARGO_BUILD_BUILD_DIR"):
        env.pop(key, None)
    args = [
        "cargo",
        "+" + toolchain,
        "build",
        "--frozen",
        "--release",
        "--target",
        TARGET,
        "--target-dir",
        str(target),
    ]
    for name in bins:
        args += ["--bin", name]
    subprocess.run(args, check=True, cwd=source, env=env)
    if before != inputs(source):
        raise ValueError("trial changed during build")
    record = {"target": TARGET, "toolchain": toolchain, "files": before, "binaries": {}}
    for name in bins:
        binary = target / TARGET / "release" / name
        shutil.copy2(binary, output / name)
        record["binaries"][name] = sha256(output / name)
    (output / "trial.json").write_text(
        json.dumps(record, indent=2, sort_keys=True) + "\n"
    )
    return record


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("crate", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--bin", action="append", choices=BINS)
    parser.add_argument("--toolchain", default="nightly-2026-08-15")
    args = parser.parse_args()
    print(
        json.dumps(
            build(args.crate, args.output, args.bin or ["matchplay"], args.toolchain)[
                "binaries"
            ]
        )
    )
