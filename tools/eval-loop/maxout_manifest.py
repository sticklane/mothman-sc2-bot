"""Resolve frozen pro-advisor splits to verified local replay paths."""

import argparse
import hashlib
import json
import re
import sqlite3
from collections import defaultdict
from contextlib import closing
from pathlib import Path

SPLITS = ("validation", "train")


def split_keys(advisor):
    wanted = {}
    for split in SPLITS:
        rows = json.loads((advisor / f"{split}.json").read_bytes())
        if not isinstance(rows, list) or not rows:
            raise ValueError(f"Expected nonempty {split} samples")
        samples = set()
        for row in rows:
            sha, side, tick = row["replay"], row["side"], row["tick"]
            if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
                raise ValueError(f"Invalid replay hash in {split}: {sha!r}")
            if (
                type(side) is not int
                or side not in (1, 2)
                or type(tick) is not int
                or tick < 0
            ):
                raise ValueError(
                    f"Invalid side or loop in {split}: {sha} {side!r} {tick!r}"
                )
            sample = sha, side, tick
            if sample in samples:
                raise ValueError(
                    f"Duplicate {split} sample: {sha} side {side} loop {tick}"
                )
            samples.add(sample)
            if wanted.setdefault(sha, split) != split:
                raise ValueError(f"Replay appears in both splits: {sha}")
    return wanted


def hash_matches(path, sha):
    if not path.is_file():
        return False
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest() == sha


def archive_paths(play, wanted):
    decisions = play / "decisions/decisions.sqlite"
    archive = play / "archive.sqlite"
    if not decisions.is_file() or not archive.is_file():
        return {}
    with closing(sqlite3.connect(decisions.as_uri() + "?mode=ro", uri=True)) as db:
        approved = {
            sha
            for sha, split in db.execute(
                "SELECT sha,split FROM games WHERE source='pro' AND error=''"
            )
            if wanted.get(sha) == split
        }
    paths = defaultdict(list)
    with closing(sqlite3.connect(archive.as_uri() + "?mode=ro", uri=True)) as db:
        for name, sha in db.execute("SELECT path,sha FROM files ORDER BY path"):
            path = Path(name)
            if (
                sha in approved
                and path.is_absolute()
                and path.suffix.lower() == ".sc2replay"
            ):
                paths[sha].append(path)
    return paths


def manifest(runtime):
    runtime = runtime.resolve()
    wanted = split_keys(runtime / "pro-advisor")
    packs = runtime.parent / "inputs/pro-packs"
    paths = defaultdict(list)
    for path in sorted(packs.rglob("*")):
        if path.stem in wanted and path.suffix.lower() == ".sc2replay":
            paths[path.stem].append(path)
    found = {}
    for sha, choices in paths.items():
        for path in choices:
            if hash_matches(path, sha):
                found[sha] = (path, path.relative_to(packs).parts[0])
                break
    missing = {sha: split for sha, split in wanted.items() if sha not in found}
    if missing:
        for sha, choices in archive_paths(runtime / "play", missing).items():
            for path in choices:
                if hash_matches(path, sha):
                    found[sha] = (path, path.parent.name)
                    break
    unresolved = sorted(wanted.keys() - found.keys())
    if unresolved:
        raise ValueError(
            f"Missing or invalid replay files ({len(unresolved)}): "
            + ", ".join(unresolved)
        )
    return [
        {
            "sha": sha,
            "path": str(found[sha][0]),
            "split": split,
            "cohort": found[sha][1],
        }
        for split in SPLITS
        for sha in sorted(wanted)
        if wanted[sha] == split
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path, help="eval-loop runtime directory")
    args = parser.parse_args()
    try:
        rows = manifest(args.runtime)
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error) as error:
        parser.error(str(error))
    print("[\n" + ",\n".join("  " + json.dumps(row) for row in rows) + "\n]")


if __name__ == "__main__":
    main()
