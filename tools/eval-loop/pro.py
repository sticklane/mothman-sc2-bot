"""Descriptive professional replay benchmarks for the arena's P1 side."""

import hashlib
import json
import math
import statistics
from functools import lru_cache
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

DEFAULT_REFERENCE = Path(__file__).resolve().parent / "inputs/reference.jsonl"
REPLAY_TOOLS = Path.home() / "repos/mothman-sc2-bot/tools/sc2_scenario_buckets.py"
CHECKPOINTS = (6, 8)
LOOPS_PER_SECOND = 22.4
STARTING_BASES = {b"Nexus": "P", b"CommandCenter": "T", b"Hatchery": "Z"}
STARTING_WORKERS = {b"Probe": "P", b"SCV": "T", b"Drone": "Z"}
METRICS = {
    "workers": ("m_scoreValueWorkersActiveCount",),
    "army_value": (
        "m_scoreValueMineralsUsedActiveForces",
        "m_scoreValueVespeneUsedActiveForces",
    ),
}


@lru_cache(maxsize=1)
def _replay_tools():
    spec = spec_from_file_location("arena_sc2_scenario_buckets", REPLAY_TOOLS)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _checkpoints(path):
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    raw_details = archive.read_file("replay.details")
    if not raw_details:
        raise ValueError("Replay is missing details")
    details, _ = tools.decode_versioned(raw_details, 0)
    players = [player for player in details.get(0, []) if player.get(7, 0) == 0]
    if (
        header["m_version"]["m_baseBuild"] < tools.LOTV_MIN_BASE_BUILD
        or details.get(12) != 4  # Faster
        or len(players) != 2
        or len({player.get(5) for player in players}) != 2  # Distinct teams
    ):
        return None

    duration = header["m_elapsedGameLoops"] / LOOPS_PER_SECOND
    minutes = [minute for minute in CHECKPOINTS if duration >= minute * 60]
    if not minutes:
        return None

    bases = {1: set(), 2: set()}
    workers = {1: [], 2: []}
    snapshots = {}
    # The professional reference extractor allows a stats sample up to 2 s
    # after the nominal checkpoint. Apply that same rule to the arena side.
    cutoff = minutes[-1] * 60 + 2
    tracker = archive.read_file("replay.tracker.events")
    if not tracker:
        raise ValueError("Replay is missing tracker events")
    for event in protocol.decode_replay_tracker_events(tracker):
        sec = event["_gameloop"] / LOOPS_PER_SECOND
        if sec > cutoff:
            break
        name = event["_event"]
        if sec == 0 and name.endswith(".SUnitBornEvent"):
            pid = event["m_controlPlayerId"]
            unit = event["m_unitTypeName"]
            if pid in bases and unit in STARTING_BASES:
                bases[pid].add(STARTING_BASES[unit])
            if pid in workers and unit in STARTING_WORKERS:
                workers[pid].append(STARTING_WORKERS[unit])
        elif name.endswith(".SPlayerStatsEvent") and event["m_playerId"] == 1:
            for minute in minutes:
                if minute * 60 - 10 <= sec <= minute * 60 + 2:
                    snapshots[minute] = {
                        metric: sum(event["m_stats"][field] for field in fields)
                        for metric, fields in METRICS.items()
                    }

    # Initial unit ownership gives the actual races even for Random players
    # and avoids assuming the ordering of names in replay.details.
    if any(len(races) != 1 for races in bases.values()):
        return None
    race, opponent = (next(iter(bases[pid])) for pid in (1, 2))
    if workers[1] != [race] * 12 or workers[2] != [opponent] * 12:
        return None
    return f"{race}v{opponent}", snapshots, header["m_version"]["m_baseBuild"]


@lru_cache(maxsize=4)
def _reference(path, modified_ns, size):
    with path.open(encoding="utf-8") as stream:
        return tuple(json.loads(line) for line in stream if line.strip())


@lru_cache(maxsize=2)
def _active(catalog, modified_ns):
    data = json.loads(catalog.read_text())
    return {
        row["key"][3:] for row in data["rows"] if row.get("year") in (2024, 2025, 2026)
    }


@lru_cache(maxsize=2048)
def _digest(path, modified_ns):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _included(side, active):
    if "replay_path" not in side:
        return False
    path = Path(side["replay_path"])
    return path.is_file() and _digest(path, path.stat().st_mtime_ns) in active


def _valid_value(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def compare_replay(path, reference=DEFAULT_REFERENCE):
    """Return 6/8-minute P1 comparisons against the ordered matchup.

    Professional sides must reach the checkpoint. Quartiles interpolate over
    sides, including both sides of a mirror match. Workers are the active
    worker count.
    Army value is the tracker sum of minerals and gas used in active forces.
    These are descriptive same-build benchmarks. Missing comparisons produce
    no rows, while file and decoder errors propagate to the caller.
    """
    extracted = _checkpoints(path)
    if extracted is None:
        return []
    matchup, snapshots, build = extracted
    if not snapshots:
        return []

    reference = Path(reference).resolve()
    active = None
    if reference == DEFAULT_REFERENCE.resolve():
        catalog = reference.parent.parent / "runtime/play/players.json"
        if not catalog.exists():
            return []
        active = _active(catalog, catalog.stat().st_mtime_ns)
    stat = reference.stat()
    cohort = [
        side
        for side in _reference(reference, stat.st_mtime_ns, stat.st_size)
        if side.get("matchup") == matchup
        and side.get("base_build") == build
        and _valid_value(side.get("duration_sec"))
        and (active is None or _included(side, active))
    ]
    rows = []
    for minute, metrics in sorted(snapshots.items()):
        for metric, value in metrics.items():
            samples = [
                side.get("checkpoints", {}).get(f"m{minute}", {}).get(metric)
                for side in cohort
                if side["duration_sec"] >= minute * 60
            ]
            values = [sample for sample in samples if _valid_value(sample)]
            if len(values) < 2 or not _valid_value(value):
                continue
            p25, median, p75 = statistics.quantiles(values, method="inclusive")
            rows.append(
                {
                    "metric": metric,
                    "minute": minute,
                    "value": value,
                    "p25": p25,
                    "median": median,
                    "p75": p75,
                    "n": len(values),
                    "matchup": matchup,
                }
            )
    return rows
