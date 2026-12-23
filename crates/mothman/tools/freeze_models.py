"""Stage and verify the Racket models used by the native Mothman launcher."""

import argparse
import hashlib
import json
import math
import os
import re
import struct
import subprocess
import tempfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
MODELS = {
    "neural": (b"MOTHGC01", 2604, "lib/neural/goal-cortex-weights.rkt"),
    "owm": (b"MOTHOW01", 3932, "lib/neural/owm-state-weights.rkt"),
}
SOURCES = {
    path
    for name, (_, _, weights) in MODELS.items()
    for path in (weights, f"crates/mothman/tools/export-{name}.rkt")
}
BINARIES = {f"{name}.bin" for name in MODELS}
FIXTURES = {f"{name}.json" for name in MODELS}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def validate_weights(name, data):
    header, count, _ = MODELS[name]
    if not data.startswith(header) or len(data) != len(header) + count * 8:
        raise ValueError(f"invalid {name} weights header or size")
    if any(
        not math.isfinite(value)
        for (value,) in struct.iter_unpack("<d", data[len(header) :])
    ):
        raise ValueError(f"nonfinite {name} weights")


def finite_json(data):
    def require_finite(token):
        value = float(token)
        if not math.isfinite(value):
            raise ValueError("nonfinite JSON number")
        return value

    return json.loads(data, parse_float=require_finite, parse_constant=require_finite)


def validate_fixtures(name, data):
    fixtures = finite_json(data)
    if (
        not isinstance(fixtures, list)
        or not fixtures
        or any(
            not isinstance(case, dict) or not isinstance(case.get("name"), str)
            for case in fixtures
        )
    ):
        raise ValueError(f"invalid {name} fixtures")


def valid_sha(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) is not None


def valid_revision(value):
    return (
        isinstance(value, str) and re.fullmatch("[0-9a-fA-F]{7,64}", value) is not None
    )


def verify(folder):
    """Return the two verified model digests using only the staged files."""
    folder = Path(folder)
    manifest = finite_json((folder / "manifest.json").read_bytes())
    if (
        not isinstance(manifest, dict)
        or type(manifest.get("schema")) is not int
        or manifest["schema"] != 1
        or not valid_revision(manifest.get("revision"))
    ):
        raise ValueError("invalid model manifest schema or source revision")
    payloads, sources = manifest.get("sha256"), manifest.get("sources")
    if (
        not isinstance(payloads, dict)
        or set(payloads) not in (BINARIES, BINARIES | FIXTURES)
        or not all(valid_sha(value) for value in payloads.values())
        or not isinstance(sources, dict)
        or sources.keys() != SOURCES
        or not all(valid_sha(value) for value in sources.values())
    ):
        raise ValueError("invalid model manifest files or source digests")
    for path, expected in payloads.items():
        data = (folder / path).read_bytes()
        if digest(data) != expected:
            raise ValueError(f"SHA256 mismatch for {path}")
        name, suffix = path.split(".")
        if suffix == "bin":
            validate_weights(name, data)
        else:
            validate_fixtures(name, data)
    return {name: payloads[f"{name}.bin"] for name in MODELS}


def export(name, part):
    return subprocess.run(
        ["racket", str(TOOLS / f"export-{name}.rkt"), part],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout


def freeze(folder, source_revision, *, fixtures=True):
    """Export the current checkout and record its caller-supplied revision."""
    root = TOOLS.parents[2]
    folder = Path(folder).resolve()
    if folder.is_relative_to(root):
        raise ValueError("model output folder must be outside the source repository")
    if folder.exists():
        raise FileExistsError(f"model output folder already exists: {folder}")
    if not valid_revision(source_revision):
        raise ValueError("expected an explicit hexadecimal source revision")

    def source_hashes():
        return {name: digest((root / name).read_bytes()) for name in sorted(SOURCES)}

    sources = source_hashes()
    files = {}
    for name in MODELS:
        weights = export(name, "weights")
        validate_weights(name, weights)
        files[f"{name}.bin"] = weights
        if fixtures:
            cases = export(name, "fixtures")
            validate_fixtures(name, cases)
            files[f"{name}.json"] = cases
    if source_hashes() != sources:
        raise ValueError("model sources changed during export")
    manifest = {
        "schema": 1,
        "revision": source_revision,
        "sha256": {name: digest(data) for name, data in files.items()},
        "sources": sources,
    }
    folder.mkdir()
    for name, data in files.items():
        (folder / name).write_bytes(data)
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return verify(folder)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--source-revision", "--revision", required=True)
    parser.add_argument("--no-fixtures", action="store_true")
    args = parser.parse_args()
    try:
        with tempfile.TemporaryDirectory() as temp:
            os.environ.update(TMPDIR=temp, PLTCOMPILEDROOTS=temp + os.pathsep)
            print(
                json.dumps(
                    freeze(
                        args.folder, args.source_revision, fixtures=not args.no_fixtures
                    )
                )
            )
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"freeze models: {error}\n")


if __name__ == "__main__":
    main()
