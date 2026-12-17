"""Join local SCBOT_SQUAD observations within a match log.

The HP label describes the observed starting roster. It cannot establish what
another action would have achieved. Use only the open observation for features.
"""

import argparse
import gzip
import json
import logging
import math
from collections import Counter, defaultdict
from pathlib import Path

MARKER = "[SCBOT_SQUAD] "
SIDES = ("ally", "enemy")


def tag(value):
    # Keep the entire raw tag, including the generation and high bits.
    if type(value) is not int or value <= 0:
        raise ValueError("invalid unit tag")
    return value


def number(value):
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("invalid number")
    return value


def action_result(code):
    if type(code) is not int or code <= 0:
        return "unknown"
    return "accepted" if code == 1 else "rejected"


def orders(start):
    """One row per actor and exact order. Preserve unmatched downstream orders.

    A batch can split, merge, or change its target under the budget. Matching
    by ability or by packet position would accidentally credit another order.
    """
    groups = defaultdict(lambda: {"proposal": [], "admitted": [], "wire": []})
    for stage in ("proposal", "admitted", "wire"):
        for i, cmd in enumerate(start[stage]):
            target, point = cmd["target"], cmd["point"]
            if target is not False:
                tag(target)
                if point is not False:
                    raise ValueError("two targets")
            if point is not False:
                x, y = point
                point = (number(x), number(y))
            if type(cmd["ability"]) is not int or type(cmd["queue"]) is not bool or not cmd["tags"]:
                raise ValueError("invalid command")
            for actor in cmd["tags"]:
                key = tag(actor), cmd["ability"], cmd["queue"], target, point
                groups[key][stage].append(i)

    for (actor, ability, queue, target, point), indices in groups.items():
        codes = [start["wire"][i].get("result") for i in indices["wire"]]
        ambiguous = any(len(ids) > 1 for ids in indices.values())
        verdicts = [action_result(code) for code in codes]
        if ambiguous:
            status = "ambiguous"
        elif not indices["proposal"]:
            status = "unmatched"
        elif not indices["admitted"]:
            status = "unattributed_wire" if codes else "proposal_only"
        elif not codes:
            status = "admitted_only"
        else:
            status = verdicts[0]
        yield {
            "actor": actor,
            "ability": ability,
            "queue": queue,
            "target": target,
            "point": point,
            "status": status,
            "indices": indices,
            "proposed": bool(indices["proposal"]),
            "admitted": bool(indices["admitted"]),
            "attempted": bool(codes),
            "ambiguous": ambiguous,
            "results": verdicts,
            "exact": all(indices.values()) and not ambiguous,
            "exact_accepted": status == "accepted",
        }


def roster(event):
    units = {}
    for side in SIDES:
        if not isinstance(event[side], list):
            raise TypeError("invalid roster")
        for unit in event[side]:
            key = tag(unit["tag"])
            if key in units or number(unit["hp"]) <= 0:
                raise ValueError("duplicate tag or invalid hp")
            units[key] = (side, unit["type"], unit["hp"])
    return units


def validate(start, end, before):
    """Missing visibility is censored. Death requires an explicit tag."""
    if start.get("health_override"):
        return "scripted_health", sorted(before), None
    if not end:
        return "missing_close", sorted(before), None
    if end["frame"] <= start["frame"]:
        return "invalid_interval", [], None
    after = roster(end)
    dead = {tag(t) for t in end["dead"]}
    missing = sorted(before.keys() - after.keys() - dead)
    if not all(start[s] for s in SIDES):
        return "one_sided", missing, None
    if before.keys() & after.keys() & dead:
        return "conflicting_death", missing, None
    if any(before[k][:2] != after[k][:2] for k in before.keys() & after.keys()):
        return "changed_side_or_type", missing, None
    if missing:
        return "missing_units", missing, None
    initial, retained = Counter(), Counter()
    for k, (side, _, hp) in before.items():
        initial[side] += hp
        if k in after:
            # Healing on one unit cannot cancel another unit's loss.
            retained[side] += min(hp, after[k][2])
    return "complete", [], {s: retained[s] / initial[s] for s in SIDES}


def mark_overlaps(rows):
    """Time intervals are half-open. Mark both windows for shared actors or enemies."""
    latest = {}
    for row in rows:
        start, end = row["open"], row["close"]
        tick = start["frame"]
        stop = end["frame"] if end and end["frame"] > tick else math.inf
        for key in {u["tag"] for side in SIDES for u in start[side]}:
            prior = latest.get(key)
            if prior and prior[0] > tick:
                prior[1]["overlap"] = row["overlap"] = True
            if not prior or prior[0] < stop:
                latest[key] = stop, row


def parse_lines(stream, issues):
    for line in stream:
        _, found, payload = line.partition(MARKER)
        if found:
            try:
                yield json.loads(payload, parse_constant=number)
            except ValueError:
                issues["invalid_event"] += 1


def read_log(path, issues=None):
    if issues is None:
        issues = Counter()
    with Path(path).open(errors="replace") as stream:
        yield from read_events(parse_lines(stream, issues), path, issues)


def followups(events, start, end, issues):
    """A shrinking group, even an empty one, is part of the original window."""
    for event in sorted(events, key=lambda e: e["frame"]):
        tick = event["frame"]
        if tick < start["frame"] or (end and tick > end["frame"]):
            issues["outside_decision"] += 1
            continue
        try:
            yield {**event, "orders": list(orders(event))}
        except (KeyError, TypeError, ValueError, OverflowError):
            issues["invalid_decision"] += 1


def read_events(events, source, issues=None):
    """Join by id within one player log. Keep incomplete starts for review.

    retained_hp measures the fraction of starting HP left on the same units.
    independent excludes ambiguous orders and overlapping rosters. Only exact
    order matches connect a proposal to the observed result of a wire command.
    """
    if issues is None:
        issues = Counter()
    pairs = defaultdict(lambda: {"open": [], "close": [], "decision": []})
    for event in events:
        try:
            if type(event["frame"]) is not int or type(event["id"]) is not int:
                raise ValueError("invalid frame or id")
            if event["event"] not in ("open", "close", "decision"):
                raise ValueError("unknown event")
            pairs[event["id"]][event["event"]].append(event)
        except (KeyError, TypeError, ValueError):
            issues["invalid_event"] += 1

    rows = []
    for pair in pairs.values():
        duplicate = len(pair["open"]) != 1 or len(pair["close"]) > 1
        if duplicate and pair["decision"]:
            issues["unjoined_decision"] += len(pair["decision"])
        if not pair["open"]:
            if pair["close"]:
                issues["orphan_close"] += len(pair["close"])
            continue
        end = pair["close"][0] if pair["close"] and not duplicate else None
        for start in pair["open"]:
            try:
                stage_rows = list(orders(start))
                before = roster(start)
            except (KeyError, TypeError, ValueError, OverflowError):
                issues["invalid_open"] += 1
                continue
            try:
                reason, missing, hp = validate(start, end, before)
            except (KeyError, TypeError, ValueError, OverflowError):
                reason, missing, hp = "invalid_close", [], None
            row = {
                "log": str(source),
                "open": start,
                "close": end,
                "duration_loops": end["frame"] - start["frame"] if end else None,
                "orders": stage_rows,
                "validation": "duplicate_id" if duplicate else reason,
                "missing": missing,
                "retained_hp": hp,
                "overlap": False,
                "ambiguous": any(c["ambiguous"] for c in stage_rows),
            }
            if not duplicate and pair["decision"]:
                row["decisions"] = list(followups(pair["decision"], start, end, issues))
            rows.append(row)

    yield from independent_windows(rows)


def independent_windows(rows):
    rows.sort(key=lambda r: r["open"]["frame"])
    mark_overlaps(rows)
    for row in rows:
        row["independent"] = (
            row["validation"] == "complete" and not row["overlap"] and not row["ambiguous"]
        )
        yield row


def read_arena(path, issues):
    for scenario in json.loads(path.read_text())["scenarios"]:
        rows = []
        for side in ("p1", "p2"):
            for row in read_events(scenario.get(side + "_squad_events", []), path, issues):
                row.update(scenario=scenario["id"], side=side)
                if "p1_hp_override_tags" not in scenario:
                    row["legacy_setup"] = True
                rows.append(row)
        # IDs are local to each bot, but the same physical fight can appear on both sides.
        yield from independent_windows(rows)


def sources(root):
    """The outer and inner ladder summary both point to the same player log."""
    if root.is_file() and root.name != "summary.json":
        yield root, None
        return
    if not root.exists():
        raise FileNotFoundError(root)
    seen = set()
    summaries = [root] if root.is_file() else sorted(root.rglob("summary.json"))
    for summary in summaries:
        for match in json.loads(summary.read_text()).get("matches", []):
            if not match.get("our_log_path"):
                continue
            path = (summary.parent / match["our_log_path"]).resolve()
            if path not in seen:
                seen.add(path)
                yield path, match.get("replay_path")
    if root.is_dir():
        for arena in sorted(root.rglob("arena.json")):
            seen.add(arena)
            yield arena, None
    if not seen and root.is_dir():
        for path in sorted(root.rglob("*.log")):
            yield path, None


def handoff_counts(decision):
    """Count decisions, never infer a recall from disappearance or a death."""
    state = decision["defense"]
    index = roster(decision)
    released = {tag(t) for t in decision["previous"]} - {tag(t) for t in decision["defenders"]}
    living = {t for t in released if t in index and index[t][0] == "ally"}
    counts = Counter(transfers=1, visible_workers_released=len(living))
    if not living or decision["defenders"]:
        return counts
    counts["last_defenders_released"] += 1
    if number(state["in_base"]) > 0:
        counts["last_released_with_enemies_in_base"] += 1
        if any(index[t][2] > number(state["min_hp"]) for t in living):
            counts["above_hp_floor_with_enemies_in_base"] += 1
        if any(c["actor"] in living and c["exact_accepted"]
               and c["ability"] in (166, 295, 298, 1183, 3666) for c in decision["orders"]):
            counts["gather_accepted_with_enemies_in_base"] += 1
    return counts


def report(root, output=None):
    issues, validation, stages = Counter(), Counter(), Counter()
    handoffs = Counter()
    contacts = Counter()
    legacy = 0
    logs = total = independent = overlaps = ambiguous = 0
    for path, replay in sources(root):
        if not path.is_file():
            issues["missing_log"] += 1
            continue
        logs += 1
        read = read_arena if path.name in ("arena.json", "arena.raw.json") else read_log
        for row in read(path, issues):
            total += 1
            validation[row["validation"]] += 1
            if row.get("legacy_setup"):
                legacy += 1
            if row["independent"]:
                if any(c["exact_accepted"] for c in row["orders"]):
                    contacts["accepted"] += 1
                elif any(c["proposed"] for c in row["orders"]):
                    contacts["unconfirmed"] += 1
                else:
                    contacts["no_proposal"] += 1
            independent += row["independent"]
            overlaps += row["overlap"]
            ambiguous += row["ambiguous"]
            for decision in row.get("decisions", []):
                if "defense" in decision:
                    try:
                        handoffs.update(handoff_counts(decision))
                    except (KeyError, TypeError, ValueError, OverflowError):
                        issues["invalid_handoff"] += 1
            for cmd in row["orders"]:
                for stage, ids in cmd["indices"].items():
                    stages[stage] += len(ids)
                stages.update(cmd["results"])
                if cmd["exact"]:
                    stages["exact_" + cmd["results"][0]] += 1
            if output is not None:
                row["replay_path"] = replay
                print(json.dumps(row, allow_nan=False, separators=(",", ":")), file=output)
    return {
        "logs": logs,
        "windows": total,
        "legacy_windows": legacy,
        "independent": independent,
        "overlap": overlaps,
        "ambiguous": ambiguous,
        "validation": validation,
        "actor_orders": stages,
        "independent_openings": contacts,
        "worker_handoffs": handoffs,
        "issues": issues,
    }


def publish(source):
    """Record one finished arm separately. A failed review cannot change the match result."""
    root = source.parent
    data = root / "contacts.jsonl.gz"
    status = root / "contacts.json"
    pending = data.with_suffix(".tmp")
    summary = status.with_suffix(".new")
    try:
        with gzip.open(pending, "wt", encoding="utf-8", compresslevel=1) as out:
            counts = report(source, out)
        pending.replace(data)
        summary.write_text(json.dumps(counts, indent=2) + "\n")
        summary.replace(status)
    except Exception:
        logging.getLogger(__name__).exception("Cannot publish squad observations for %s", source)
    finally:
        for path in (pending, summary):
            try:
                path.unlink(missing_ok=True)
            except OSError:
                logging.getLogger(__name__).exception("Cannot remove temporary report %s", path)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "source", type=Path, help="player log, arena.json, summary.json or run directory"
    )
    parser.add_argument("--jsonl", type=Path, help="write all windows, including censored cases")
    args = parser.parse_args()
    if args.jsonl:
        with args.jsonl.open("x") as dest:
            result = report(args.source, dest)
    else:
        result = report(args.source)
    print(json.dumps(result, indent=2))
