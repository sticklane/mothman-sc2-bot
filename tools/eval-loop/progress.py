"""Read progress from the paired evaluation workers' local artifacts."""

import json
import re
from pathlib import Path

SNAPSHOTS = Path(__file__).resolve().parents[1] / "snapshots" / "eval-loop"
DRILLS = {"target", "drill"}
LADDER = {"screen", "external", "attack", "defense", "confirm"}
ARMS = ("baseline", "candidate")
MATCH_LINE = re.compile(r"\[(\d+)/(\d+)\] .+ -> .+ \| \d+ loops \(")
RUN_LINE = "[SC2-ARENA] Run directory: "


def _path(value):
    return Path(value) if isinstance(value, (Path, str)) and value else None


def _text(path):
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return ""


def _object(text):
    try:
        value = json.loads(text)
    except ValueError:
        return {}
    return value if isinstance(value, dict) else {}


def _read(path):
    return _object(_text(path))


def _rows(value):
    return (
        [row for row in value if isinstance(row, dict)]
        if isinstance(value, list)
        else []
    )


def _strings(value):
    return (
        {item for item in value if isinstance(item, str) and item}
        if isinstance(value, list)
        else set()
    )


def _count(value):
    return value if type(value) is int and value >= 0 else None


def _snapshot(meta, arm):
    path = _path(meta.get(arm))
    return SNAPSHOTS / path if path is not None else None


def _attempts(path):
    try:
        return sorted(
            path.glob("attempt-*"),
            key=lambda item: item.stat().st_mtime_ns,
            reverse=True,
        )
    except OSError:
        return []


def _cpu_total(lane, snapshot):
    if snapshot is None:
        return None
    if lane == "macro":
        source = _text(snapshot / "lib/headless-macro-sim.rkt")
        match = re.search(
            r"\(define CANONICAL-MACRO-SIM-SCRIPTS\s+'\(([^)]+)\)", source
        )
        # pair.py requests the complete script list for each of the three races.
        return 3 * len(match[1].split()) if match else None
    source = _text(snapshot / "tools/fullstack-pro-histogram-sim.rkt")
    match = re.search(
        r"^\(define EPISODE-MATRIX\b(.*?)(?=^\(define|\Z)",
        source,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        return None
    episodes = set(re.findall(r"\(sim-episode-spec\s+'([\w-]+)", match[1]))
    return len(episodes) or None


def _cpu(lane, path, snapshot):
    total = _cpu_total(lane, snapshot)
    result = _read(path / "result.json")
    key = "trajectories_run" if lane == "macro" else "episodes_count"
    final = result.get("summary")
    if isinstance(final, dict) and (done := _count(final.get(key))) is not None:
        state = (
            "Diagnostic failed"
            if result.get("status") == "diagnostic_failed"
            else "Complete"
        )
        return done, total if total is not None else done, state
    attempts = _attempts(path)
    if not attempts:
        return 0, total, "Waiting"
    attempt = attempts[0]
    done = _count(_read(attempt / "racket.json").get(key))
    if done is not None:
        return done, total if total is not None else done, "Validating suite"
    log = _text(attempt / "simulation.log")
    if lane == "macro":
        state = "Running suite" if "$ ['racket'," in log else "Preparing simulation"
        return 0, total, state
    episodes = set()
    for output in (attempt / "tmp").glob("mothman-pro-hist-sim-*/*.json"):
        episode = _read(output).get("episode_id")
        if isinstance(episode, str) and episode == output.stem:
            episodes.add(episode)
    state = (
        "Running episodes"
        if episodes or "$ ['racket'," in log
        else "Preparing simulation"
    )
    return len(episodes), total, state


def _drill_plan(lane, plan, number):
    if plan is None:
        return set()
    if lane == "target":
        return _strings(_read(plan / "drills.json").get("scenario_ids"))
    shards = _read(plan / "shards.json").get("shards")
    if isinstance(shards, list) and shards and number is not None:
        return _strings(shards[number % len(shards)])
    return set()


def _drills(path, planned):
    manifest = _read(path / "manifest.json")
    selected = _strings(manifest.get("scenario_ids")) or planned
    report = _read(path / "arena.json") or _read(path / "arena.raw.json")
    stream = _text(path / "stream/scenarios.jsonl").splitlines(keepends=True)
    rows = _rows(report.get("scenarios"))
    rows += [_object(line) for line in stream if line.endswith("\n")]
    completed = set()
    for row in rows:
        sid = row.get("scenario_id") or row.get("id")
        if isinstance(sid, str) and sid and (not selected or sid in selected):
            completed.add(sid)
    status = manifest.get("status")
    states = {"complete": "Complete", "partial": "Partial result", "failed": "Failed"}
    fallback = "Running drills" if manifest or completed else "Waiting"
    state = states.get(status, fallback) if isinstance(status, str) else fallback
    return len(completed), len(selected) if selected else None, state


def _ladder_total(job, lane, plan, number):
    actual = _read(job / "fixtures.json").get("matches")
    if isinstance(actual, list):
        return len(_rows(actual))
    if plan is None:
        return None
    matches = _read(plan / f"{lane}.json").get("matches")
    if not isinstance(matches, list):
        return None
    size = len(_rows(matches))
    if lane == "screen" or not size:
        return size
    if number is None:
        return None
    width = 3 if lane in {"attack", "defense"} else 4
    return min(width, size - (number * width % size))


def _ladder_log(job):
    current = None
    completed = {arm: set() for arm in ARMS}
    totals = {}
    starting = None
    native = {str(job / arm / "arena/runs/ladder"): arm for arm in ARMS}
    for line in _text(job / "worker.log").splitlines(keepends=True):
        if not line.endswith("\n"):
            continue
        if match := re.search(r"\[SC2-ARENA\] Starting (\d+) real SC2 matches", line):
            starting = int(match[1])
            current = None
        elif RUN_LINE in line:
            current = native.get(line.split(RUN_LINE, 1)[1].strip())
            if current:
                totals[current] = starting
            starting = None
        elif current and (match := MATCH_LINE.search(line)):
            index, total = map(int, match.groups())
            if 1 <= index <= total:
                completed[current].add(index)
                totals[current] = total
    return completed, totals


def _ladder(path, total, completed, started):
    final = _read(path / "summary.json")
    native = _read(path / "arena/runs/ladder/summary.json") if not final else {}
    if isinstance((results := (final or native).get("matches")), list):
        done = len(_rows(results))
        return (
            done,
            total if total is not None else done,
            "Complete" if final else "Validating matches",
        )
    state = (
        "Running matches"
        if started
        else "Preparing matches"
        if path.is_dir()
        else "Waiting"
    )
    return len(completed), total, state


def progress(meta):
    """Return baseline and candidate counts for the scheduler's active job."""
    meta = meta if isinstance(meta, dict) else {}
    job, plan = _path(meta.get("path")), _path(meta.get("plan"))
    lane, number = meta.get("lane"), _count(meta.get("number"))
    if job is None or not isinstance(lane, str):
        return [
            {"arm": arm, "done": 0, "total": None, "state": "Waiting"} for arm in ARMS
        ]
    planned_drills = _drill_plan(lane, plan, number) if lane in DRILLS else set()
    if lane in LADDER:
        ladder_total = _ladder_total(job, lane, plan, number)
        completed, started = _ladder_log(job)
    result = []
    for arm in ARMS:
        path = job / arm
        if lane in ("macro", "histogram"):
            done, total, state = _cpu(lane, path, _snapshot(meta, arm))
        elif lane in DRILLS:
            done, total, state = _drills(path, planned_drills)
        elif lane in LADDER:
            fixtures = _read(path / "matches.json").get("matches")
            total = len(_rows(fixtures)) if isinstance(fixtures, list) else ladder_total
            if total is None:
                total = started.get(arm)
            done, total, state = _ladder(
                path, total, completed[arm], arm in started or bool(completed[arm])
            )
        else:
            done, total, state = 0, None, "Waiting"
        result.append({"arm": arm, "done": done, "total": total, "state": state})
    return result
