"""Overlay reference macro milestones on observed Rust production receipts."""

import json
from bisect import bisect_left
from collections import defaultdict
from functools import cache
from pathlib import Path

RACE_KEYS = {"Zerg": "Z", "Terran": "T", "Protoss": "P"}
BOOK_SOURCE = Path(__file__).resolve().parents[2] / "crates/mothman/src"
THRESHOLD_FIELDS = {"supply": "used", "gas-at-least": "gas"}
OPENING_SUPPLY_LIMIT = 50
STARTING_COUNTS = {
    "Protoss": {"nexus": 1, "probe": 12},
    "Terran": {"command-center": 1, "scv": 12},
    "Zerg": {"hatchery": 1, "overlord": 1, "drone": 12},
}
ALTERNATIVE_OPENINGS = (
    "rush_goal", "rush", "twelve_pool", "auto_opening", "guard_expansion",
    "opening_exit", "book_gas",
)


@cache
def _references():
    try:
        catalog = json.loads((BOOK_SOURCE / "books.json").read_text())
        symbols = json.loads((BOOK_SOURCE / "books/symbols.json").read_text())
    except FileNotFoundError:
        return {}, {}
    books = {
        book["matchup"]: book
        for book in catalog["followups"]
        if book["source"].split("/")[1] in ("zerg", "terran", "protoss")
    }
    kinds = dict(symbols["order_kinds"])
    return books, {
        ability: (target, kinds[ability])
        for ability, target in symbols["abilities"]
        if ability in kinds
    }


def _purchase_key(step):
    kind = step["kind"]
    return step["target_sym"], "build" if kind == "expand" else kind


def _opening_frontier(host, book, opening_supply):
    """Index observations of the reference before its controller hands off."""
    samples = {}
    seen = {}
    for row in host.get("book_trace") or ():
        tick = row["world"]["frame"]
        front = row["front"]
        if tick not in opening_supply or front["active_id"] != book["id"] or front["handoff"]:
            continue
        samples[tick] = row
        for index in front["steps"]:
            evidence = seen.setdefault(index, {
                "first_frontier_tick": tick,
                "first_ready_tick": None,
                "ready_head_fallback_frames": 0,
            })
            if all(row["readiness"][index]):
                if evidence["first_ready_tick"] is None:
                    evidence["first_ready_tick"] = tick
                if index == front["steps"][0] and row.get("choice") == "fallback":
                    evidence["ready_head_fallback_frames"] += 1
    return samples, seen


def _order_context(samples, index, quantities):
    """Locate ordinal receipts in the controller observations at their ticks."""
    orders = []
    for quantity in quantities:
        tick = quantity["accepted_tick"]
        if tick is None:
            continue
        sample = samples.get(tick)
        frontier = sample["front"]["steps"] if sample is not None else []
        orders.append({
            "ordinal": quantity["ordinal"],
            "accepted_tick": tick,
            "frontier_head": frontier[0] if frontier else None,
            "ready_frontier": (
                index in frontier and all(sample["readiness"][index])
                if sample is not None else None
            ),
            "choice": sample.get("choice") if sample is not None else None,
        })
    return orders


def _opening(host, book, symbols, checkpoints, receipts):
    """Audit explicit supply triggers using per-target purchase ordinals.

    Include purchases through the first 50-supply plateau, stopping at the
    first observation above 50. Supply is the observation at the receipt tick
    before that action batch. Later milestones, deaths, and cancellations do
    not change the ordinal of an accepted purchase.

    When available, summarize the reference's observed frontier through the
    same window. A receipt during a ready frontier is timing evidence. The
    recorded choice describes the frame's decision rather than its outcome.
    """
    if any(host.get(flag) for flag in ALTERNATIVE_OPENINGS):
        return None
    supply = {
        frame["tick"]: frame["used"]
        for frame in checkpoints
        if frame.get("used") is not None
    }
    cutoff = next(
        (tick for tick, used in supply.items() if used > OPENING_SUPPLY_LIMIT),
        None,
    )
    opening_supply = {
        tick: used for tick, used in supply.items() if cutoff is None or tick < cutoff
    }
    last_tick = next(reversed(opening_supply), None)
    starting = STARTING_COUNTS[host["race"]]
    spawn_counts = {
        _purchase_key(step): step["tech"]["spawn_count"] for step in book["steps"]
    }
    orders = defaultdict(list)
    for receipt in receipts:
        tick = receipt["tick"]
        if cutoff is not None and tick >= cutoff:
            break
        if cutoff is None and (last_tick is None or tick > last_tick):
            break
        key = symbols.get(receipt["ability"])
        if receipt["result"] != 1 or key not in spawn_counts:
            continue
        quantity = spawn_counts[key] * len(receipt.get("actors", (None,)))
        orders[key].extend([receipt] * quantity)

    samples, frontier = _opening_frontier(host, book, opening_supply)
    rows = []
    diagnostics = []
    previous = dict(starting)
    for step in book["steps"]:
        target = step["target_sym"]
        count = step["target_count"]
        prior = previous.get(target, 0)
        previous[target] = max(prior, count)
        trigger = step["trigger"]
        threshold = trigger["threshold"]
        explicit_supply = trigger["kind"] == "supply" and threshold <= OPENING_SUPPLY_LIMIT
        index = step["index"]
        if not explicit_supply and index not in frontier:
            continue
        quantities = []
        purchases = orders[_purchase_key(step)]
        for ordinal in range(min(prior + 1, count), count + 1):
            position = ordinal - starting.get(target, 0) - 1
            receipt = purchases[position] if 0 <= position < len(purchases) else None
            tick = receipt["tick"] if receipt else None
            used = opening_supply.get(tick)
            if used is None:
                status = (
                    "missing"
                    if receipt is None and cutoff is not None and last_tick is not None
                    else "censored"
                )
            elif used < threshold:
                status = "early"
            elif used > threshold:
                status = "late"
            else:
                status = "on-trigger"
            quantities.append({
                "ordinal": ordinal,
                "accepted_tick": tick,
                "accepted_ability": receipt["ability"] if receipt else None,
                "used_at_order": used,
                "status": status,
            })
        if explicit_supply:
            reached = next((tick for tick, used in opening_supply.items() if used >= threshold), None)
            rows.append({
                **quantities[-1],
                "index": index,
                "target": target,
                "threshold": threshold,
                "reference_count": count,
                "observed_threshold_tick": reached,
                "orders": quantities,
            })
        if samples:
            diagnostics.append({
                "index": index,
                "target": target,
                "trigger": trigger["kind"],
                **frontier.get(index, {
                    "first_frontier_tick": None,
                    "first_ready_tick": None,
                    "ready_head_fallback_frames": 0,
                }),
                "ordinal_orders": _order_context(samples, index, quantities),
            })
    return {
        "supply_limit": OPENING_SUPPLY_LIMIT,
        "cutoff_tick": cutoff,
        "last_tick": last_tick,
        "steps": rows,
        **({"frontier": diagnostics} if samples else {}),
    }


def compare(host, opponent):
    """Return a reference overlay, or None for an unsupported matchup.

    Match one accepted receipt per step, in input order within each tick.
    Matches do not establish quantity, completion, or policy intent. Reached
    thresholds describe observed supply or gas, independently of the match.
    Other triggers, guards and prerequisites need evidence beyond these inputs.
    Observed elsewhere means a receipt for the target exists outside this
    step's matched sequence, including receipts used by other steps. The
    separate opening audit uses per-target ordinal counts in standard starts.
    """
    own = RACE_KEYS.get(host.get("race"))
    enemy = RACE_KEYS.get(opponent)
    if not own or not enemy:
        return None
    books, symbols = _references()
    book = books.get(f"{own}v{enemy}")
    if not book or not book["steps"]:
        return None

    checkpoints = sorted(host["checkpoints"], key=lambda frame: frame["tick"])
    receipts = sorted(host["purchases"], key=lambda receipt: receipt["tick"])
    positions = defaultdict(list)
    for index, receipt in enumerate(receipts):
        symbol = symbols.get(receipt["ability"])
        if receipt["result"] == 1 and symbol is not None:
            positions[symbol].append(index)

    cursor = 0
    rows = []
    for step in book["steps"]:
        target = step["target_sym"]
        candidates = positions[_purchase_key(step)]
        index = bisect_left(candidates, cursor)
        matched = index < len(candidates)
        if matched:
            cursor = candidates[index] + 1
        trigger = step["trigger"]
        field = THRESHOLD_FIELDS.get(trigger["kind"])
        threshold = trigger["threshold"]
        reached = None
        if field is not None:
            reached = next(
                (
                    frame["tick"]
                    for frame in checkpoints
                    if frame.get(field) is not None and frame[field] >= threshold
                ),
                None,
            )
        receipt = receipts[cursor - 1] if matched else None
        first_accepted = receipts[candidates[0]] if candidates else None
        status = "absent"
        if matched:
            status = "matched"
        elif first_accepted is not None:
            status = "observed_elsewhere"
        rows.append(
            {
                "index": step["index"],
                "target": target,
                "reference_count": step["target_count"],
                "trigger": trigger["kind"],
                "threshold": threshold if field is not None else None,
                "observed_threshold_tick": reached,
                "status": status,
                "first_accepted_tick": first_accepted["tick"]
                if first_accepted is not None
                else None,
                "accepted_tick": receipt["tick"] if receipt is not None else None,
                "accepted_ability": receipt["ability"] if receipt is not None else None,
            }
        )

    return {
        "reference_book": book["id"],
        "matchup": book["matchup"],
        "matched_steps": sum(row["accepted_tick"] is not None for row in rows),
        "total_steps": len(rows),
        "first_unmatched_reached_step": next(
            (
                row
                for row in rows
                if row["accepted_tick"] is None
                and row["observed_threshold_tick"] is not None
            ),
            None,
        ),
        "steps": rows,
        "opening": _opening(host, book, symbols, checkpoints, receipts),
    }
