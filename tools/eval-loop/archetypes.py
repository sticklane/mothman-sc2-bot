"""Offline inventory of both sides' tracker-derived SC2 match archetypes."""

import hashlib
import json
import re
import sqlite3
from argparse import ArgumentParser
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import lru_cache
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

ARENA = Path(__file__).resolve().parents[1]
REPO = Path.home() / "repos/mothman-sc2-bot"
MIN_DURATION = 75
VARIANT_TAG = re.compile(r"^Mothman-([PTZXR])([2C]?)(?:-(?:SP|Base))?$", re.IGNORECASE)


@lru_cache(maxsize=1)
def _tools(repo: Path):
    path = repo / "tools/sc2_scenario_buckets.py"
    spec = spec_from_file_location("arena_archetype_classifier", path)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    # The parser's two-side mode also excludes maps by substring. Arena maps
    # routinely contain "AI" in "AIE". Both corpora have explicit melee checks.
    module.BAD_MAP_TOKENS = ("Arcade", "Unit Tester", "Sandbox")
    return module


def _variant(label):
    match = VARIANT_TAG.fullmatch(label or "")
    if not match:
        return None, None
    race, suffix = match.groups()
    return {"": "v1", "2": "v2", "C": "C"}[suffix.upper()], (
        "Random" if race.upper() in ("X", "R") else race.upper()
    )


def _files(root):
    if root.is_dir():
        yield from sorted(
            p
            for p in root.rglob("*")
            if p.suffix.lower() == ".sc2replay" and p.is_file()
        )


def _tasks(repo, arena):
    database = arena / "arena_replays.sqlite"
    seen = set()
    seen_paths = set()
    sources = Counter()
    missing = 0

    def add(path, cohort, source, registered=None, sha=None):
        path = path.resolve()
        if path in seen_paths:
            return
        seen_paths.add(path)
        sources[source] += 1
        if not sha:
            with path.open("rb") as replay:
                sha = hashlib.file_digest(replay, "sha256").hexdigest()
        digest = sha
        if digest not in seen:
            seen.add(digest)
            tasks.append((repo, path, digest, cohort, source, registered))

    tasks = []
    if database.is_file():
        with sqlite3.connect(
            database.resolve().as_uri() + "?mode=ro", uri=True
        ) as connection:
            rows = connection.execute("""
                SELECT replay_path, replay_sha256, bot, our_player_id, source_type
                FROM matches ORDER BY replay_path
            """)
            for path, sha, bot, pid, source in rows:
                if not path or not Path(path).is_file():
                    missing += 1
                    continue
                add(Path(path), "arena", source or "arena_db", (pid, bot), sha)
    replay_root = repo / "replays"
    for path in _files(replay_root / "pro_corpus"):
        add(path, "human", "pro_corpus")
    for directory in (
        replay_root / "mothman_corpus",
        replay_root / "local_real_matches",
        replay_root / "aiarena_matches",
        repo / "data/aiarena_latest",
        arena / "runs",
        arena / "prod_aiarena",
        arena / "live_32ab101a_replays",
    ):
        for path in _files(directory):
            add(path, "arena", directory.name)
    if replay_root.is_dir():
        for path in sorted(replay_root.glob("*.SC2Replay")):
            add(path, "arena", "repo_replays")
    return tasks, dict(sources), missing


def _parse(task):
    repo, path, digest, cohort, source, registered = task
    tools = _tools(repo)
    try:
        archive = tools.StdlibMPQArchive(str(path))
        details_raw = archive.read_file("replay.details")
        details, _ = tools.decode_versioned(details_raw, 0)
        players = [p for p in details.get(0, []) if p.get(7, 0) == 0]
        if (
            len(players) != 2
            or len({player.get(5) for player in players}) != 2
            or details.get(12) != 4
        ):
            return cohort, "unsupported game format/speed", None
        computer_ids = [
            pid for pid, player in enumerate(players, 1) if player.get(4) == 3
        ]
        if cohort == "human" and len(computer_ids) == 2:
            return cohort, "computer-only game", None
        mixed = cohort == "human" and len(computer_ids) == 1
        # The original classifier's pro mode rejects computer participants.
        # Its arena mode accepts the known human perspective as a player ID.
        mode, human_pid = ("arena", 3 - computer_ids[0]) if mixed else ("pro", None)
        sides = tools.parse_replay_scenario_trajectories(
            (str(path), mode, human_pid, MIN_DURATION)
        )
        if len(sides) != 2:
            return cohort, "classifier excluded or unable to decode", None
    except Exception:  # noqa: BLE001 - isolate malformed archive members
        return cohort, "unable to read replay metadata", None

    names = [(p.get(0) or b"").decode("utf-8", errors="replace") for p in players]
    if registered and registered[0] in (1, 2) and registered[1]:
        db_pid, db_bot = registered
        # Align metadata to participant IDs when replay participant order is
        # reversed and the indexed bot tag matches the other details entry.
        if names[db_pid - 1] != db_bot and names[2 - db_pid] == db_bot:
            names.reverse()

    observed = []
    for pid, (side, name) in enumerate(zip(sides, names), 1):
        recorded = registered and registered[0] == pid and _variant(registered[1])[0]
        tag = registered[1] if recorded else name
        variant, selection = _variant(tag) if cohort == "arena" else (None, None)
        is_bot = cohort == "arena" and bool(recorded or "mothman" in name.lower())
        if mixed:
            perspective = (
                "human-vs-computer" if pid == human_pid else "computer-vs-human"
            )
        else:
            perspective = (
                "human" if cohort == "human" else ("mothman" if is_bot else "opponent")
            )
        observed.append(
            {
                "player_id": pid,
                "participant": tag,
                "perspective": perspective,
                "variant": variant,
                "selected_race": selection,
                "matchup": side["matchup"],
                "archetype": side["scenario_bucket"],
                "win": side["win"],
                "natural_sec": side["nat_sec"],
                "third_sec": side["third_sec"],
                "early_pressure": side["under_early_pressure"],
                "proxy": side["has_own_proxy"],
                "label_evidence": "arena database"
                if recorded
                else "replay participant details",
            }
        )
    return (
        cohort,
        "classified human vs computer" if mixed else "classified",
        {
            "sha256": digest,
            "path": str(path),
            "source": source,
            "corpus": cohort,
            "duration_sec": sides[0]["duration_sec"],
            "sides": observed,
        },
    )


def inventory(repo=REPO, arena=ARENA, jobs=6):
    repo, arena = Path(repo).resolve(), Path(arena).resolve()
    tasks, sources, missing = _tasks(repo, arena)
    classifier = _tools(repo)
    coverage = defaultdict(list)
    cells = defaultdict(list)
    outcomes = defaultdict(Counter)
    observations = []
    with ProcessPoolExecutor(max_workers=jobs) as executor:
        for cohort, status, match in executor.map(_parse, tasks, chunksize=16):
            outcomes[cohort][status] += 1
            if not match:
                continue
            observations.append(match)
            for side, opponent in (match["sides"], reversed(match["sides"])):
                if side["perspective"] == "mothman":
                    race_group = (
                        "Random"
                        if side["selected_race"] == "Random"
                        else ("fixed" if side["selected_race"] else "unknown selection")
                    )
                    group = (
                        f"mothman/{side['variant'] or 'unknown variant'}/{race_group}"
                    )
                else:
                    group = side["perspective"]
                key = (group, side["matchup"], side["archetype"])
                coverage[key].append(match["sha256"])
                cells[(*key, opponent["archetype"])].append(match["sha256"])

    return {
        "schema_version": 1,
        "min_duration_sec": MIN_DURATION,
        "sources": sources,
        "missing_indexed_paths": missing,
        "unique_inputs": len(tasks),
        "outcomes": outcomes,
        "matchups": list(classifier.MATCHUPS),
        "archetypes": dict(classifier.SCENARIO_DEFAULT_LABELS),
        "notes": [
            "Counts are side observations; mirror matches can contribute twice to a cell.",
            "Archetypes are heuristic descriptions of tracker evidence, with no assigned ground truth.",
            "Human-vs-computer games appear in distinct perspective groups.",
            "Mothman variants and Random selection come from recognized tags. The matchup uses played races.",
            "Replay data does not establish whether a listed opening was intended or forced by the opponent.",
            "A missing cell means zero observed examples in the scanned archive.",
        ],
        "coverage": [
            {
                "group": group,
                "matchup": matchup,
                "archetype": archetype,
                "n": len(ids),
                "example_sha256": list(dict.fromkeys(ids))[:3],
            }
            for (group, matchup, archetype), ids in sorted(coverage.items())
        ],
        "cells": [
            {
                "group": group,
                "matchup": matchup,
                "archetype": archetype,
                "opponent_archetype": other,
                "n": len(ids),
                "example_sha256": list(dict.fromkeys(ids))[:3],
            }
            for (group, matchup, archetype, other), ids in sorted(cells.items())
        ],
        "observations": observations,
    }


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=REPO)
    parser.add_argument("--arena", type=Path, default=ARENA)
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--out", type=Path, default=Path(__file__).with_suffix(".json"))
    args = parser.parse_args()
    result = inventory(args.repo, args.arena, args.jobs)
    args.out.write_text(
        json.dumps(result, separators=(",", ":")) + "\n", encoding="utf-8"
    )
    print(json.dumps(result["outcomes"], sort_keys=True))
