"""Review a native shadow-book study and optionally verify an unchanged control."""

import argparse
import json
from pathlib import Path

from native_match import validate_book_trace

CATALOG = Path(__file__).resolve().parents[2] / "crates/mothman/src/books.json"
IGNORED_REPORT = {"book_trace", "study", "replay_path", "replay_sha256"}
WORKERS = {"drone", "probe", "scv"}
SUPPLY = {"overlord", "pylon", "supply-depot"}


def same_game(study, control):
    """Compare all recorded gameplay, including commands and immediate results."""
    validate_book_trace(control, None)
    for report in (study, control):
        if any(not report.get(key) for key in ("binary_sha256", "map_sha256")):
            raise ValueError("comparison requires binary and map hashes")
        if type(report.get("seed")) is not int:
            raise ValueError("comparison requires a seed")

    differences = sorted(
        key
        for key in (study.keys() | control.keys()) - IGNORED_REPORT
        if (key in study) != (key in control) or study.get(key) != control.get(key)
    )
    first = None
    neutral_changes = 0
    for report in (study, control):
        sample = report.get("study")
        frames = sample.get("frames") if isinstance(sample, dict) else None
        end = report["end_tick"]
        if (
            not isinstance(frames, list)
            or not frames
            or any(
                frame.get("tick") != 4 * i
                or not frame.get("digest")
                or not isinstance(frame.get("commands"), list)
                for i, frame in enumerate(frames)
            )
            or not 0 <= end - frames[-1]["tick"] < 4
        ):
            raise ValueError("comparison requires a complete native study")
    left = study["study"]
    right = control["study"]
    if {k: v for k, v in left.items() if k != "frames"} != {
        k: v for k, v in right.items() if k != "frames"
    }:
        differences.append("study settings")
    for observed, baseline in zip(left["frames"], right["frames"]):
        neutral_changes += observed.get("neutral_tags") != baseline.get("neutral_tags")
        if first is None:
            keys = sorted(
                k
                for k in (observed.keys() | baseline.keys()) - {"neutral_tags"}
                if (k in observed) != (k in baseline)
                or observed.get(k) != baseline.get(k)
            )
            if keys:
                first = {"tick": observed["tick"], "fields": keys}
    if first is None and len(left["frames"]) != len(right["frames"]):
        first = {
            "tick": 4 * min(len(left["frames"]), len(right["frames"])),
            "fields": ["missing frame"],
        }
    return {
        "identical": not differences and first is None,
        "report_differences": differences,
        "first_frame_difference": first,
        "matched_frame_count": first["tick"] // 4 if first else len(left["frames"]),
        "neutral_digest_changes": neutral_changes,
    }


def affordable(step, world):
    tech = step["tech"]
    return (
        world["minerals"] >= tech["mineral_cost"]
        and world["gas"] >= tech["gas_cost"]
        and (
            tech["supply_cost"] <= 0
            or world["supply_cap"] - world["supply_used"] >= tech["supply_cost"]
        )
    )


def departure(symbol, candidates, scheduled, front):
    if front["handoff"]:
        return "handoff-frame"
    if candidates:
        return "before-ready"
    if symbol in WORKERS:
        return "additional-worker"
    if symbol in SUPPLY:
        return "additional-supply"
    if symbol in scheduled:
        return "outside-frontier"
    return "unscripted-purchase" if symbol else "unmapped-command"


def review(study, control=None, catalog_path=CATALOG):
    trace = study.get("book_trace")
    if not isinstance(trace, list) or not trace:
        raise ValueError("missing shadow book trace")
    opening = trace[0]["id"]
    validate_book_trace(study, opening)
    catalog = json.loads(catalog_path.read_text())
    books = {
        book["id"].lower(): book["steps"]
        for book in catalog["books"] + catalog["followups"]
    }
    departures = {}
    first_rejection = None
    steps = {}
    switches = []
    handoff = None

    for row in trace:
        tick = row["world"]["frame"]
        front = row["front"]
        book = front["active_id"]
        if book.lower() not in books or len(row["readiness"]) != len(
            books[book.lower()]
        ):
            raise ValueError(f"book catalog and trace differ for {book!r}")
        if book != row["id"]:
            switches.append(
                {
                    "tick": tick,
                    "from": row["id"],
                    "to": book,
                    "reason": front["branch_reason"],
                }
            )
        if front["handoff"]:
            handoff = {
                "tick": tick,
                "reason": front["branch_reason"],
                "opening_exit": study.get("opening_exit"),
            }
        ready = {}
        scheduled = set()
        for step, (trigger, prereqs) in zip(
            books[book.lower()], row["readiness"], strict=True
        ):
            index = step["index"]
            symbol = step["target_sym"]
            scheduled.add(symbol)
            stats = steps.setdefault(
                (book, index),
                {
                    "book": book,
                    "index": index,
                    "symbol": symbol,
                    "target_count": step["target_count"],
                },
            )
            if trigger:
                stats.setdefault("trigger_tick", tick)
            if prereqs:
                stats.setdefault("prereqs_tick", tick)
            if index not in front["steps"]:
                continue
            stats.setdefault("frontier_tick", tick)
            stats["last_frontier_tick"] = tick
            ready.setdefault(symbol, []).append((stats, trigger and prereqs))
            if trigger and prereqs:
                stats.setdefault("ready_tick", tick)
                if affordable(step, row["world"]):
                    stats.setdefault("affordable_tick", tick)

        for order in row["orders"]:
            symbol = order.get("symbol")
            event = {"tick": tick, "book": book, **order}
            candidates = ready.get(symbol, [])
            matching = next(
                (stats for stats, available in candidates if available), None
            )
            if order["code"] != 1:
                if first_rejection is None:
                    first_rejection = event
                if matching is not None:
                    matching.setdefault("rejected_tick", tick)
                continue
            if matching is None:
                kind = departure(symbol, candidates, scheduled, front)
                category = departures.setdefault(kind, {"count": 0, "first": event})
                category["count"] += 1
            else:
                matching.setdefault("accepted_tick", tick)
                matching["accepted_commands"] = matching.get("accepted_commands", 0) + 1

    unresolved = []
    unfinished = []
    final = trace[-1]
    for stats in steps.values():
        first_accepted = stats.get("accepted_tick")
        first_affordable = stats.get("affordable_tick")
        if (
            first_accepted is not None
            and first_affordable is not None
            and first_accepted >= first_affordable
        ):
            stats["loops_from_affordable"] = first_accepted - first_affordable
        if (
            stats["book"] != final["front"]["active_id"]
            or stats["index"] not in final["front"]["steps"]
        ):
            continue
        unfinished.append(
            {
                "index": stats["index"],
                "symbol": stats["symbol"],
                "target_count": stats["target_count"],
                "accepted_commands": stats.get("accepted_commands", 0),
            }
        )
        if "accepted_tick" not in stats:
            unresolved.append(
                {
                    "index": stats["index"],
                    "symbol": stats["symbol"],
                    "ready_tick": stats.get("ready_tick"),
                    "affordable_tick": stats.get("affordable_tick"),
                }
            )
    return {
        "opening": opening,
        "seed": study["seed"],
        "comparison": same_game(study, control) if control is not None else None,
        "through_tick": final["world"]["frame"],
        "switches": switches,
        "handoff": handoff,
        "departures": departures,
        "first_rejection": first_rejection,
        "unfinished_frontier": unfinished,
        "unresolved_frontier_without_matching_purchase": unresolved,
        "steps": list(steps.values()),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("--control", type=Path)
    parser.add_argument("--catalog", type=Path, default=CATALOG)
    args = parser.parse_args()
    try:
        result = review(
            json.loads(args.study.read_text()),
            json.loads(args.control.read_text()) if args.control else None,
            args.catalog,
        )
    except (KeyError, ValueError, OSError, TypeError) as exc:
        parser.exit(2, f"{parser.prog}: {exc}\n")
    print(json.dumps(result, indent=2))
    return int(
        result["comparison"] is not None and not result["comparison"]["identical"]
    )


if __name__ == "__main__":
    raise SystemExit(main())
