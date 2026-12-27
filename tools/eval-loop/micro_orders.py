"""Extract modern professional replay orders into disjoint whole-game folds."""

import argparse
import gzip
import hashlib
import json
import sqlite3
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from pathlib import Path

from clips import _streams
from formation_orders import command_rows
from pair_events import extract as tracker_rows


def manifest_games(path):
    games = defaultdict(dict)
    with path.open() as stream:
        for line in stream:
            entry = json.loads(line)
            if entry["year"] not in (2025, 2026):
                continue
            sides = games[entry["sha"]]
            prior = sides.setdefault(entry["side"], entry)
            if prior != entry:
                raise ValueError(
                    f"Conflicting manifest entry for {entry['sha']} side {entry['side']}"
                )
    return games


def historical_games(path):
    games = {}
    with gzip.open(path, "rt") as stream:
        for line in stream:
            record = json.loads(line)
            folds = {side[2] for side in record["sides"]}
            if len(folds) != 1:
                raise ValueError(
                    f"Historical replay {record['sha']} has conflicting folds"
                )
            (fold,) = folds
            if record["sha"] in games:
                raise ValueError(f"Duplicate historical replay {record['sha']}")
            games[record["sha"]] = fold
    return games


def known_games(path):
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        return dict(db.execute("SELECT sha, split FROM games WHERE source = 'pro'"))


def assign_fold(sha, year, historical, known):
    """Keep legacy decisions intact and reserve untouched 2026 games."""
    old = historical.get(sha)
    seen = known.get(sha)
    if old is not None:
        if seen is not None and seen != old:
            return None, "conflicting_historical_fold"
        return None, "already_in_historical_corpus"
    if year == 2026:
        if seen not in (None, "test"):
            return None, "2026_already_assigned"
        return "test", None
    if seen in ("train", "validation"):
        return seen, None
    if seen is not None:
        return None, "reserved_existing_fold"
    return ("validation" if int(sha, 16) % 5 == 0 else "train"), None


def scrape(task):
    sha, path, sides, advertised_build = task
    try:
        with path.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != sha:
                raise ValueError("replay digest differs from manifest")
        with _streams(path) as (archive, header, protocol):
            build = header["m_version"]["m_baseBuild"]
            if advertised_build != build:
                raise ValueError(
                    f"replay build {build} differs from manifest {advertised_build}"
                )
            tracker = list(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
            )
            events = list(
                protocol.decode_replay_game_events(
                    archive.read_file("replay.game.events")
                )
            )
            orders = command_rows(tracker, events, build)
            if not orders:
                raise ValueError("command stream has no attributable player events")
            data = tracker_rows(tracker, ())
        return {
            "sha": sha,
            "sides": sides,
            "units": data["units"],
            "positions": data["positions"],
            "orders": orders,
            "build": build,
        }, None
    except FileNotFoundError as error:
        return None, {"reason": "missing_replay", "error": str(error)}
    except (OSError, ValueError, EOFError, KeyError, IndexError, ImportError) as error:
        return None, {
            "reason": "unreadable_replay",
            "error": f"{type(error).__name__}: {error}",
        }


def tasks(games, historical, known, omissions):
    for sha, sides in sorted(games.items()):
        entries = sorted(sides.items())
        first = entries[0][1]
        detail = {
            key: first.get(key) for key in ("path", "year", "build", "command_error")
        }
        detail["sha"] = sha
        fold, omit = assign_fold(sha, first["year"], historical, known)
        if omit is not None:
            omissions.append(detail | {"reason": omit, "known_fold": known.get(sha)})
            continue
        if not first["commands_available"]:
            omissions.append(
                detail | {"reason": "manifest_commands_unavailable", "fold": fold}
            )
            continue
        keys = ("year", "build", "path", "end", "commands_available")
        if (
            set(sides) != {1, 2}
            or any(sides[2][key] != first[key] for key in keys)
            or sides[2]["matchup"] != first["matchup"][::-1]
        ):
            omissions.append(
                detail | {"reason": "inconsistent_replay_metadata", "fold": fold}
            )
            continue
        yield (
            detail,
            (
                sha,
                Path(first["path"]),
                [
                    [side, entry["matchup"], fold, entry["end"]]
                    for side, entry in entries
                ],
                first["build"],
            ),
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("manifest", "historical", "split_db", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--workers", type=int, choices=range(1, 6), default=5)
    args = parser.parse_args()
    ledger = args.output.with_suffix(".omissions.jsonl")
    output_pending = args.output.with_suffix(".partial")
    ledger_pending = ledger.with_suffix(".partial")
    if any(
        path.exists() for path in (args.output, ledger, output_pending, ledger_pending)
    ):
        parser.error("provide fresh output and omission-ledger paths")
    omissions = []
    work = list(
        tasks(
            manifest_games(args.manifest),
            historical_games(args.historical),
            known_games(args.split_db),
            omissions,
        )
    )
    written = Counter()
    with (
        ProcessPoolExecutor(args.workers) as pool,
        gzip.open(
            output_pending,
            "xt",
            compresslevel=1,
        ) as out,
    ):
        results = pool.map(scrape, (task for _, task in work))
        for index, ((detail, task), (record, error)) in enumerate(
            zip(work, results, strict=True), 1
        ):
            if error:
                omissions.append(detail | error | {"fold": task[2][0][2]})
            else:
                print(json.dumps(record, separators=(",", ":")), file=out)
                written[record["sides"][0][2]] += 1
            if index % 50 == 0:
                print(
                    f"Processed {index}/{len(work)} eligible replays",
                    file=sys.stderr,
                    flush=True,
                )
    with ledger_pending.open("x") as out:
        for row in sorted(omissions, key=lambda row: row["sha"]):
            print(json.dumps(row, separators=(",", ":")), file=out)
    ledger_pending.rename(ledger)
    if not written:
        raise ValueError(f"No valid replay rows. Omissions recorded in {ledger}.")
    output_pending.rename(args.output)
    omitted = Counter(row["reason"] for row in omissions)
    print(
        json.dumps({"written": written, "omitted": omitted}, sort_keys=True),
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
