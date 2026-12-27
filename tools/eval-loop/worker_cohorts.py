"""Account for two-base worker outcomes by starting cohort."""

import math
from collections import Counter
from pathlib import Path

from clips import _streams

SITES = ("main", "natural")
WORKERS = {"Protoss": "probe", "Terran": "scv", "Zerg": "drone"}


def _tracker(run, replay_path, worker_type, site_at, snapshot_loop):
    """Recover the release roster and verify its deaths by full tracker tag."""
    start, end = run["start_loop"], run["end_loop"]
    roster = {}
    deaths = {}
    with _streams(Path(replay_path)) as (archive, header, protocol):
        if header["m_elapsedGameLoops"] != end:
            raise ValueError("worker replay ends at a different loop")
        for event in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            loop = event["_gameloop"]
            if loop > end:
                break
            if "m_unitTagIndex" not in event:
                continue
            tag = protocol.unit_tag(event["m_unitTagIndex"], event["m_unitTagRecycle"])
            kind = event["_event"].rsplit(".", 1)[-1]
            if (
                kind == "SUnitBornEvent"
                and event["m_controlPlayerId"] == 1
                and event["m_unitTypeName"].lower() == worker_type.encode()
            ):
                if loop <= start:
                    roster[tag] = site_at(event["m_x"], event["m_y"])
            elif kind == "SUnitDiedEvent" and tag in roster:
                if loop < start:
                    del roster[tag]
                else:
                    deaths[tag] = loop
            elif kind == "SUnitOwnerChangeEvent" and tag in roster:
                raise ValueError("worker cohort changed ownership")
    snapshot_roster = {
        tag: site
        for tag, site in roster.items()
        if deaths.get(tag, end + 1) > snapshot_loop
    }
    return (
        Counter(roster.values()),
        Counter(roster[tag] for tag in deaths),
        snapshot_roster,
    )


def _count(value):
    if type(value) is not int or value < 0:
        raise ValueError("expected a nonnegative integer worker or load count")
    return value


def outcome(run, replay_path):
    """Return reconciled starting workers, deaths and delivered minerals by origin.

    Pass the scenario record and its matching replay after validating the pair.
    """
    try:
        if run["two_base_valid"] is not True or run.get("two_base_errors"):
            raise ValueError("invalid two-base worker setup")
        setup = run["two_base_setup"]
        centers = [tuple(setup[site]["xy"]) for site in SITES]
        if centers[0] == centers[1] or any(
            len(point) != 2 or not all(map(math.isfinite, point)) for point in centers
        ):
            raise ValueError("invalid worker cohort centers")

        def site_at(x, y):
            main, natural = (math.dist(center, (x, y)) for center in centers)
            if not math.isfinite(main + natural) or main == natural:
                raise ValueError("ambiguous worker cohort")
            return "main" if main < natural else "natural"

        snapshot = run["fight_snapshots"]["start"]
        snapshot_loop = snapshot["loop"]
        if not run["start_loop"] <= snapshot_loop < run["end_loop"]:
            raise ValueError("invalid worker roster snapshot clock")
        worker_type = WORKERS[run["race"]]
        observed = {}
        for unit in snapshot["p1"]:
            if unit["type"] == worker_type:
                # Strip the raw API's high bits to match the tracker tag.
                tag = unit["tag"] & 0xFFFFFFFF
                if tag in observed:
                    raise ValueError("duplicate worker in release snapshot")
                observed[tag] = site_at(unit["x"], unit["y"])

        starts, deaths, expected = _tracker(
            run, replay_path, worker_type, site_at, snapshot_loop
        )
        if expected != observed:
            raise ValueError("tracker and observed worker cohorts disagree")

        results = {}
        for site in SITES:
            line = run["two_base"][site]
            if setup[site]["mining_line"]["standard"] is not True:
                raise ValueError(f"{site} does not have a standard mineral line")
            start = _count(setup[site]["workers"])
            dead = _count(line["workers_lost"])
            if not start or starts[site] != start or deaths[site] != dead:
                raise ValueError(f"{site} worker cohort counts disagree")
            results[site] = {
                "start": start,
                "dead": dead,
                "local_minerals": _count(line["local_deposits"]["loads"]) * 5,
                "transferred_minerals": _count(line["transfer_deposits"]["loads"]) * 5,
            }
        if sum(line["dead"] for line in results.values()) != _count(
            run["workers_lost"]
        ):
            raise ValueError("cohort losses do not match total worker losses")
        if (
            sum(
                line["local_minerals"] + line["transferred_minerals"]
                for line in results.values()
            )
            != run["minerals_gathered"]
        ):
            raise ValueError("cohort deposits do not match total mined minerals")
        return results
    except (KeyError, TypeError, AttributeError, OSError) as error:
        raise ValueError("missing or invalid worker cohort evidence") from error
