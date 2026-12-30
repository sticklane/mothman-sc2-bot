"""Run a bounded opening and first attack with both packaged Rust versions."""

import argparse
import hashlib
import io
import json
import sys
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import rust_entry
from native_match import resolve_map, run_match
from pair import save
from rust_lane import BATCHES, ENTRY_BATCH, STARTS, plan
from rust_outcome import compare_pair

ROOT = Path(__file__).resolve().parents[2]
ARENA = Path.home() / "sc2-local-arena"
ARMS = ("previous", "candidate")


def freeze(folder, out, expected, *, entry=False):
    from tools.native_refresh import (
        RUST,
        select,
        slot_transition_kind,
        verify_archive,
    )

    pins = json.loads((folder / "plan.json").read_bytes())
    if plan(folder, ROOT) != expected:
        raise ValueError("Rust plan changed before staging")
    select(folder, "refresh-" + pins["source"][:12])
    profiles = {}
    for name in RUST:
        transition = slot_transition_kind(folder, name)
        arms = {}
        for side in ARMS:
            source = folder / side / f"{name}.zip"
            if side == "previous" and transition is not None and not (
                entry and transition != "racket"
            ):
                digest = hashlib.sha256(source.read_bytes()).hexdigest()
                if digest != pins[side][name]["sha256"]:
                    raise ValueError(f"changed {side} archive for {name}")
                arms[side] = None
                continue
            package = verify_archive(
                source, name, allow_legacy_rush=(side == "previous")
            )
            digest = hashlib.sha256(package).hexdigest()
            if digest != pins[side][name]["sha256"]:
                raise ValueError(f"changed {side} archive for {name}")
            if entry and name in rust_entry.PROFILES.values():
                rust_entry.stage(out, name, side, package)
            with zipfile.ZipFile(io.BytesIO(package)) as archive:
                manifest = json.loads(archive.read("native_manifest.json"))
                binary = out / manifest["matchplay_sha256"]
                if not binary.exists():
                    binary.write_bytes(archive.read("matchplay"))
                    binary.chmod(0o500)
            arms[side] = (binary, digest, manifest)
        profiles[name] = arms
    if plan(folder, ROOT) != expected:
        raise ValueError("Rust plan changed while staging")
    save(out / "pins.json", pins)
    return profiles


def play(directory, side, frozen, fixture):
    binary, archive, manifest = frozen
    level, opponent, seed = fixture
    caps = [int(manifest["caps"][key]) for key in ("apm", "epm", "burst_apm")]
    game = run_match(
        binary,
        level,
        manifest["race"],
        seed,
        caps,
        opponent,
        3,
        8064,
        timeout=250,
        study_from=4,
        replay=directory / f"{side}.SC2Replay",
        **manifest["policy"],
    )
    if game["binary_sha256"] != manifest["matchplay_sha256"] or game["caps"] != caps:
        raise ValueError("unexpected executable or command budget")
    path = directory / f"{side}.json"
    path.write_text(json.dumps(dict(game, archive_sha256=archive), allow_nan=False))
    return path


def practice(out, folder, number, expected, jobs):
    if number == ENTRY_BATCH:
        profiles = freeze(folder, out, expected, entry=True)
        archives = {
            name: {side: profiles[name][side][1] for side in ARMS}
            for name in rust_entry.PROFILES.values()
        }
        entries = rust_entry.run(out, ARENA, archives, jobs=jobs)
        save(
            out / "comparison.json",
            dict(
                expected,
                number=number,
                entries=[row for row in entries if "excluded" not in row],
                excluded_entries=[row for row in entries if "excluded" in row],
            ),
        )
        return
    level, opponent, seed = STARTS[number]
    fixture = (resolve_map(ARENA, level), opponent, seed)
    profiles = freeze(folder, out, expected)

    def pair(name):
        directory = out / name
        directory.mkdir()
        arms = profiles[name]
        if arms["previous"] is None:
            cand_path = play(directory, "candidate", arms["candidate"], fixture)
            row = dict(
                compare_pair(cand_path, cand_path),
                profile=name,
                migration=True,
                policy=arms["candidate"][2]["policy"],
                archives={"previous": None, "candidate": arms["candidate"][1]},
            )
        else:
            paths = [play(directory, side, arms[side], fixture) for side in ARMS]
            row = dict(
                compare_pair(*paths),
                profile=name,
                policy=arms["candidate"][2]["policy"],
                archives={side: arms[side][1] for side in ARMS},
            )
        save(directory / "pair.json", row)
        print(
            name,
            row["race"],
            row["supply"],
            "trade",
            row["before"]["trade"],
            row["after"]["trade"],
            flush=True,
        )
        return row

    with ThreadPoolExecutor(jobs) as pool:
        pairs = list(pool.map(pair, profiles))
    review_layouts(out, pairs)
    save(out / "comparison.json", dict(expected, number=number, pairs=pairs))


def review_layouts(out, pairs):
    from layout_drills import practice_layouts

    reference = ARENA / "replay-review-867078a6/situations/layouts.json"
    try:
        report = practice_layouts(out, pairs, reference)
    except (OSError, ValueError, KeyError, TypeError, ImportError) as error:
        # Never repeat a batch of real games to recover an offline replay index.
        report = {"error": str(error), "reference": str(reference)}
        print("Practice layout grading unavailable", error, file=sys.stderr)
    save(out / "layouts.json", report)


def main():
    sys.path.extend((str(ROOT), str(ROOT / "tools"), str(ARENA / "pylibs")))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument(
        "--refresh", type=Path, help="Run manually against a staged refresh folder"
    )
    parser.add_argument("--batch", type=int, choices=range(BATCHES), default=0)
    parser.add_argument("--jobs", type=int, choices=range(1, 9), default=4)
    args = parser.parse_args()
    out = args.out.resolve()
    if args.refresh:
        out.mkdir(parents=True)
        folder = args.refresh.resolve()
        job = dict(plan(folder, ROOT), number=args.batch)
        save(out / "job.json", job)
    else:
        job = json.loads((out / "job.json").read_bytes())
        folder = Path(job["plan"])
    expected = plan(folder, ROOT)
    if any(job[k] != value for k, value in expected.items()):
        raise ValueError("requested Rust practice inputs are stale")
    practice(out, folder, job["number"], expected, args.jobs)


if __name__ == "__main__":
    main()
