"""Measure local mineral staffing around a founded base in saved SC2 traces.

    PYTHONPATH=../pylibs PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
        python3 -B tools/eval-loop/expansion_returns.py --base 5 baseline.json candidate.json

Base 1 is the starting hall. See the JSON method field for proxy definitions.
"""

import argparse
import json
from collections import Counter
from dataclasses import dataclass
from math import dist
from pathlib import Path
from tempfile import TemporaryDirectory

from clips import _streams
from mining_return import CARGO, GATHER, RETURN
from native_opening import sha256
from observe_workers import BUILD, client, observe

STEP = 4
LOOKBACK = 224
MINERAL_RADIUS = 11.5
DROPOFF_RADIUS = 3.5
HALL_NAMES = {b"CommandCenter", b"Nexus", b"Hatchery"}
WORKER_NAMES = {b"SCV", b"Probe", b"Drone"}
TRAIN_WORKER = {524, 1006, 1342}
METHOD = {
    "clock": "SC2 game loops. Tracker foundation, completion and birth loops are exact.",
    "arrival": "First observation within 11.5 map units of the hall, including transit. Presence at the initial sample is left-censored.",
    "local_gather": "Worker within 3.5 map units of a mineral patch whose nearest eligible hall is this site, with a gather order targeting that patch.",
    "return": "Observed local gather followed by mineral cargo gain, a return order targeting this completed hall, and cargo loss within 3.5 map units on the next sample. A drop-off proxy with a loop interval, with no mineral quantity inferred.",
    "origin": "Transferred requires earlier observed mining activity at a different hall. Otherwise a worker born since foundation is newly trained. Earlier births without observed origin stay unattributed.",
    "payment": "Accepted worker training receipts during this foundation, across the player. Receipts are not linked to individual arrivals or births.",
}


@dataclass
class Hall:
    tag: int
    site: tuple[float, float]
    foundation: int
    completion: int | None = None
    death: int | None = None


def raw_key(tag):
    return tag & 0xFFFFFFFF


def tracker_key(event, prefix="m_unitTag"):
    index, recycle = event.get(prefix + "Index"), event.get(prefix + "Recycle")
    return None if index is None or recycle is None else (index << 18) | recycle


def tracker(events, side):
    """Keep tracker identities across SC2 raw observations and player receipts."""
    halls, births = {}, {}
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        tag, tick = tracker_key(event), event["_gameloop"]
        if kind == "SUnitDoneEvent" and tag in halls:
            halls[tag].completion = tick
        elif kind == "SUnitDiedEvent" and tag in halls:
            halls[tag].death = tick
        elif event.get("m_controlPlayerId") == side:
            name = event.get("m_unitTypeName")
            if name in HALL_NAMES and kind in {"SUnitInitEvent", "SUnitBornEvent"}:
                # Tracker stores the integer tile. All three hall footprints are 5x5.
                site = event["m_x"] + 0.5, event["m_y"] + 0.5
                halls[tag] = Hall(
                    tag, site, tick, tick if kind == "SUnitBornEvent" else None
                )
            elif name in WORKER_NAMES and kind == "SUnitBornEvent":
                births[tag] = tick, tracker_key(event, "m_creatorUnitTag")
    return list(halls.values()), births


def receipt_window(purchases, hall):
    if purchases is None:
        return None
    return [
        {"tick": row["tick"], "producer_tags": [raw_key(tag) for tag in row["actors"]]}
        for row in purchases
        if row["result"] == 1
        and row["ability"] in TRAIN_WORKER
        and hall.foundation <= row["tick"] < hall.completion
    ]


def sample_ticks(hall, horizon):
    first = max(0, hall.foundation - LOOKBACK)
    last = hall.completion + horizon
    return sorted(
        set(range(first, last + 1, STEP)) | {hall.foundation, hall.completion, last}
    )


def patch_sites(minerals, halls):
    patches = {}
    for tag, x, y in minerals:
        ranked = sorted((dist((x, y), xy), hall) for hall, xy in halls.items())
        if ranked[0][0] <= MINERAL_RADIUS and (
            len(ranked) == 1 or ranked[0][0] < ranked[1][0]
        ):
            patches[tag] = (ranked[0][1], (x, y))
    return patches


def staffing(frames, ticks, hall, births):
    arrivals, gathers, other_line, returns = {}, {}, {}, {}
    previous, patches_seen = {}, set()
    verified_site, first_site_absence = False, None
    last = None
    for expected, frame in zip(ticks, frames):
        tick = frame["tick"]
        if tick != expected:
            raise ValueError(f"expected observation at {expected}, got {tick}")
        bases = {raw_key(tag): (x, y) for tag, x, y, *_ in frame["halls"]}
        ready = tick >= hall.completion and bases.get(hall.tag) == hall.site
        if ready:
            verified_site = True
        elif verified_site and first_site_absence is None:
            first_site_absence = tick
        # Use the future site to assign patches before completion. A lifted hall
        # at a different position must never credit a return to this site.
        patches = patch_sites(frame["minerals"], {**bases, hall.tag: hall.site})
        patches_seen.update(
            tag for tag, (site, _) in patches.items() if site == hall.tag
        )
        current = {}
        for tag, x, y, ability, target, buffs in frame["workers"]:
            tag = raw_key(tag)
            position = (x, y)
            nearby = dist(position, hall.site) <= MINERAL_RADIUS
            if nearby:
                arrivals.setdefault(tag, tick)
            patch = patches.get(target) if ability in GATHER else None
            gathering = (
                patch[0]
                if patch and dist(position, patch[1]) <= DROPOFF_RADIUS
                else None
            )
            loaded = bool(CARGO.intersection(buffs))
            return_site = raw_key(target) if loaded and ability in RETURN else None
            if nearby and gathering == hall.tag:
                gathers.setdefault(tag, tick)
            elif (gathering is not None and gathering != hall.tag) or (
                return_site != hall.tag
                and return_site in bases
                and dist(position, bases[return_site]) <= MINERAL_RADIUS
            ):
                other_line.setdefault(tag, tick)

            was_loaded, was_gathering, local_cargo, was_returning = previous.get(
                tag, (False, False, False, False)
            )
            if (
                ready
                and local_cargo
                and was_returning
                and not loaded
                and (dist(position, hall.site) <= DROPOFF_RADIUS)
            ):
                returns.setdefault(tag, []).append((last, tick))
            local_cargo = loaded and (
                local_cargo or (not was_loaded and was_gathering and nearby)
            )
            current[tag] = (
                loaded,
                nearby and gathering == hall.tag,
                local_cargo,
                ready and return_site == hall.tag,
            )
        previous, last = current, tick

    if last != ticks[-1]:
        return {"status": "replay_ended_during_observation", "observed_through": last}
    if not verified_site:
        return {"status": "completed_site_unverified", "observed_through": last}

    workers = []
    for tag, arrival in sorted(arrivals.items(), key=lambda row: (row[1], row[0])):
        birth, producer = births.get(tag, (None, None))
        gather = gathers.get(tag)
        prior_line = other_line.get(tag)
        if prior_line is not None and prior_line >= (
            gather if gather is not None else arrival
        ):
            prior_line = None
        if prior_line is not None:
            origin = "transferred"
        elif birth is None:
            origin = "unknown"
        elif birth >= hall.foundation:
            origin = "newly_trained"
        else:
            origin = "existing_unattributed"
        workers.append(
            {
                "tag": tag,
                "birth": birth,
                "producer_tag": producer,
                "origin": origin,
                "first_near": arrival,
                "present_at_window_start": arrival == ticks[0],
                "first_local_gather": gather,
                "previous_other_line": prior_line,
                "local_returns": returns.get(tag, []),
            }
        )
    first_return = min(
        (interval for events in returns.values() for interval in events), default=None
    )
    return {
        "status": "observed",
        "observed_through": last,
        "first_site_absence": first_site_absence,
        "local_patches_seen": len(patches_seen),
        "workers_near": len(workers),
        "local_gather_workers_by_origin": dict(
            Counter(w["origin"] for w in workers if w["first_local_gather"] is not None)
        ),
        "returning_workers_by_origin": dict(
            Counter(w["origin"] for w in workers if w["local_returns"])
        ),
        "local_returns": sum(map(len, returns.values())),
        "first_local_return": first_return,
        "first_return_after_completion": None
        if first_return is None
        else [t - hall.completion for t in first_return],
        "workers": workers,
    }


def review(path, args):
    trace = json.loads(path.read_bytes())
    host = trace["host"]
    side = host["player_id"]
    if side not in (1, 2):
        raise ValueError(f"{path}: invalid observer")
    replay = path.with_suffix(".SC2Replay")
    if not replay.is_file():
        replay = Path(trace["replay_path"])
    digest = sha256(replay)
    if trace["replay_sha256"] != digest:
        raise ValueError(f"{path}: replay SHA-256 mismatch")
    with _streams(replay) as (archive, header, protocol):
        if header["m_version"]["m_baseBuild"] != BUILD:
            raise ValueError(f"{replay}: replay build must be {BUILD}")
        end = min(header["m_elapsedGameLoops"], host["end_tick"])
        meta = json.loads(archive.read_file("replay.gamemetadata.json"))
        halls, births = tracker(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            side,
        )
    if not halls or halls[0].foundation != 0:
        raise ValueError(f"{replay}: missing starting hall")
    row = {
        "trace": str(path),
        "replay_sha256": digest,
        "side": side,
        "base": args.base,
        "map_sha256": trace["map_sha256"],
        "start": halls[0].site,
        "seed": host.get("seed"),
        "race": host["race"],
        "opponent": host.get("opponent"),
        "end": end,
    }
    if len(halls) < args.base:
        return {**row, "status": "base_not_founded_within_replay"}
    hall = halls[args.base - 1]
    row.update(
        hall_tag=hall.tag,
        site=hall.site,
        foundation=hall.foundation,
        completion=hall.completion,
        death=hall.death,
    )
    if hall.completion is None:
        status = (
            "construction_censored"
            if hall.death is None
            else "foundation_destroyed_or_cancelled"
        )
        return {**row, "status": status}
    ticks = sample_ticks(hall, args.follow_up_loops)
    row.update(
        first_requested=ticks[0],
        last_requested=ticks[-1],
        accepted_worker_orders_before_completion=receipt_window(
            host.get("purchases"), hall
        ),
    )
    if ticks[-1] >= end:
        return {**row, "status": "end_censored"}

    level_path = args.maps / Path(meta["MapName"]).name
    if sha256(level_path) != trace["map_sha256"]:
        raise ValueError(f"{path}: map SHA-256 mismatch")
    with TemporaryDirectory() as temp, client(args.sc2.resolve(), temp) as rpc:
        frames = observe(
            rpc, replay, level_path.read_bytes(), {"side": side}, sample_ticks=ticks
        )
        row.update(staffing(frames, ticks, hall, births))
    return row


def comparison(left, right):
    if left["status"] != "observed" or right["status"] != "observed":
        return {"status": "incomplete_pair"}
    keys = ("map_sha256", "seed", "race", "opponent", "start", "site")
    differences = [key for key in keys if left[key] != right[key]]
    if differences:
        return {"status": "different_inputs", "differences": differences}
    first_left, first_right = (
        row["first_return_after_completion"] for row in (left, right)
    )
    return {
        "status": "observed",
        "candidate_minus_baseline_returns": right["local_returns"]
        - left["local_returns"],
        "candidate_minus_baseline_first_return_loops": None
        if first_left is None or first_right is None
        else [
            first_right[0] - first_left[1],
            first_right[1] - first_left[0],
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "traces", type=Path, nargs="+", help="one trace or a baseline/candidate pair"
    )
    parser.add_argument(
        "--base",
        type=int,
        required=True,
        help="founded hall ordinal including starting hall",
    )
    parser.add_argument(
        "--follow-up-loops",
        type=int,
        default=672,
        help="default 672 game loops (30 seconds)",
    )
    parser.add_argument("--sc2", type=Path, default=Path("../sc2-host"))
    parser.add_argument("--maps", type=Path, help="default SC2 home/Maps")
    args = parser.parse_args()
    if args.base < 2 or args.follow_up_loops < STEP or len(args.traces) > 2:
        parser.error(
            "select an expansion, at least four follow-up loops, and one or two traces"
        )
    if args.maps is None:
        args.maps = args.sc2 / "Maps"
    runs = [review(path, args) for path in args.traces]
    result = {
        "sampling_loops": STEP,
        "follow_up_loops": args.follow_up_loops,
        "method": METHOD,
        "runs": runs,
    }
    if len(runs) == 2:
        result["pair"] = comparison(*runs)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
