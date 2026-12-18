"""Measure time at the natural Larva cap by Hatchery in a replay interval."""

import argparse
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

from clips import _streams
from replay_archive import digest

# SC2 natural spawning pauses with three Larvae. The tracker does not
# distinguish an injected Larva. Count all births near each completed hall.
CAP = 3
RADIUS = 7.5


def measure(events, tag_of, side, start, end):
    """Use the stock after each loop for [start,end). Count each birth once."""
    halls = {}
    larvae = {}
    for event in events:
        t = event["_gameloop"]
        if t >= end:
            break
        if "m_unitTagIndex" not in event:
            continue
        tag = tag_of(event["m_unitTagIndex"], event["m_unitTagRecycle"])
        kind = event["_event"].split(".")[-1]
        unit = event.get("m_unitTypeName")
        if (
            kind in ("SUnitBornEvent", "SUnitInitEvent")
            and event["m_controlPlayerId"] == side
        ):
            if unit in (b"Hatchery", b"Lair", b"Hive"):
                halls[tag] = {
                    "tag": tag,
                    "x": event["m_x"],
                    "y": event["m_y"],
                    "ready": t if kind == "SUnitBornEvent" else None,
                    "until": end,
                }
            if unit == b"Larva" and kind == "SUnitBornEvent":
                larvae[tag] = [t, event["m_x"], event["m_y"], end, False]
        elif kind == "SUnitDoneEvent" and tag in halls and halls[tag]["ready"] is None:
            halls[tag]["ready"] = t
        elif kind in (
            "SUnitTypeChangeEvent",
            "SUnitDiedEvent",
            "SUnitOwnerChangeEvent",
        ):
            lost = kind == "SUnitDiedEvent" or (
                kind == "SUnitOwnerChangeEvent" and event["m_controlPlayerId"] != side
            )
            if lost and tag in halls:
                halls[tag]["until"] = t
            # Egg to Larva just before death never starts a second lifetime.
            if (
                tag in larvae
                and larvae[tag][3] == end
                and (lost or kind == "SUnitTypeChangeEvent")
            ):
                larvae[tag][3:] = [t, unit == b"Egg"]

    active = [h for h in halls.values() if h["ready"] is not None]
    changes = defaultdict(Counter)
    births = Counter()
    eggs = Counter()
    unknown = 0
    for born, x, y, stop, egg in larvae.values():
        if stop < start:
            continue
        nearby = [
            ((x - h["x"]) ** 2 + (y - h["y"]) ** 2, h["tag"])
            for h in active
            if h["ready"] <= born < h["until"]
        ]
        if not nearby:
            unknown += 1
            continue
        d2, tag = min(nearby)
        if d2 > RADIUS**2 or sum(d == d2 for d, _ in nearby) > 1:
            unknown += 1
            continue
        if born >= start and born > 0:
            births[tag] += 1
        if egg:
            eggs[tag] += 1
        changes[tag][max(start, born)] += 1
        changes[tag][stop] -= 1

    rows = []
    for h in active:
        tag = h["tag"]
        lo = max(start, h["ready"])
        hi = h["until"]
        if lo >= hi:
            continue
        stock = capped = 0
        last = lo
        for t, change in sorted(changes[tag].items()):
            if stock >= CAP:
                capped += min(t, hi) - last
            if t >= hi:
                break
            stock += change
            last = t
        rows.append(
            {
                **h,
                "observed_loops": hi - lo,
                "capped_loops": capped,
                "born": births[tag],
                "eggs_started": eggs[tag],
            }
        )
    return {"unassigned_larvae": unknown, "halls": rows}


def report(path, side, start, end):
    if not 0 <= start < end:
        raise ValueError("expected 0 <= start < end")
    with _streams(path) as (archive, header, protocol):
        if header["m_elapsedGameLoops"] < end:
            raise ValueError("replay ends before requested interval")
        raw = archive.read_file("replay.tracker.events")
        if not raw:
            raise ValueError("missing tracker stream")
        data = measure(
            protocol.decode_replay_tracker_events(raw),
            protocol.unit_tag,
            side,
            start,
            end,
        )
    return {
        "path": str(path),
        "replay": digest(path),
        "side": side,
        "build": header["m_version"]["m_baseBuild"],
        "start": start,
        "end_exclusive": end,
        **data,
    }


def totals(reports):
    """Aggregate one reviewed arm. Keep time at risk alongside time capped."""
    if len({r["replay"] for r in reports}) != len(reports):
        raise ValueError("duplicate replay in sample")
    if len({r["build"] for r in reports}) != 1:
        raise ValueError("aggregate one game build at a time")
    halls = [h for r in reports for h in r["halls"]]
    return {
        "games": len(reports),
        "games_without_halls": sum(not r["halls"] for r in reports),
        "unassigned_larvae": sum(r["unassigned_larvae"] for r in reports),
        **{
            k: sum(h[k] for h in halls)
            for k in ("observed_loops", "capped_loops", "born", "eggs_started")
        },
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("replay", nargs="+", type=Path)
    p.add_argument("--side", type=int, choices=(1, 2), default=1)
    p.add_argument("--start", type=int, required=True)
    p.add_argument("--end", type=int, required=True)
    p.add_argument(
        "--totals",
        action="store_true",
        help="include totals across distinct games on one build",
    )
    args = p.parse_args()
    sys.path.append(str(Path.home() / "sc2-local-arena/pylibs"))
    try:
        rows = [report(path, args.side, args.start, args.end) for path in args.replay]
        print(
            json.dumps(
                {"totals": totals(rows), "games": rows} if args.totals else rows,
                indent=2,
            )
        )
    except (OSError, ValueError) as exc:
        p.error(str(exc))


if __name__ == "__main__":
    main()
