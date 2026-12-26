"""Overlay reference macro milestones on observed Rust production receipts."""

import json
from bisect import bisect_left
from collections import defaultdict
from functools import cache
from pathlib import Path

RACE_KEYS = {"Zerg": "Z", "Terran": "T", "Protoss": "P"}
BOOK_SOURCE = Path(__file__).resolve().parents[2] / "crates/mothman/src"
THRESHOLD_FIELDS = {"supply": "used", "gas-at-least": "gas"}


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
    return books, dict(symbols["abilities"])


def compare(host, opponent):
    """Return a reference overlay, or None for an unsupported matchup.

    Match one accepted receipt per step, in input order within each tick.
    Matches do not establish quantity, completion, or policy intent. Reached
    thresholds describe observed supply or gas, independently of the match.
    Other triggers, guards and prerequisites need evidence beyond these inputs.
    Observed elsewhere means a receipt for the target exists outside this
    step's matched sequence, including receipts used by other steps.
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
        candidates = positions[target]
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
    }
