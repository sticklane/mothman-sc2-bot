"""Audit the first Stalker pair in one or more saved native PvT guard studies.

The trace identifies accepted producers and first observed Stalker tags
separately. It has no producer-to-unit link. An absent sighting is reported as null.
Waiting counts exclude order loops. Affordable covers resources and supply.
Trainable also requires observed tech and a free Gateway; neither measures
ledger reservation or scheduler admission.
"""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from reinforcement_review import trace

STALKER, REAPER, NEXUS = 74, 49, 59
TRAIN_STALKER, TRAIN_PROBE, BUILD_GATEWAY = 917, 1006, 883
NATURAL_RADIUS = 14


def admissions(frames):
    for frame in frames:
        for command in frame["commands"]:
            if command["code"] == 1 and command.get("source") == 1:
                for tag in command["tags"]:
                    yield frame["tick"], command["ability"], tag


PURCHASES = {
    880: "Nexus",
    881: "Pylon",
    882: "Assimilator",
    BUILD_GATEWAY: "Gateway",
    894: "Cybernetics Core",
    895: "Shield Battery",
    1909: "Shield Battery",
    916: "Zealot",
    TRAIN_PROBE: "Probe",
}
BLOCKERS = ("minerals", "gas", "supply", "technology", "open_gateway")


def production_state(frame):
    sample = frame.get("production")
    if not isinstance(sample, dict):
        return None
    values = [
        sample.get(key) for key in ("minerals", "gas", "used", "cap", "open_gateways")
    ]
    price = sample.get("price")
    if (
        not isinstance(price, list)
        or len(price) != 3
        or any(type(value) is not int or value < 0 for value in (*values, *price))
        or type(sample.get("tech_ready")) is not bool
        or type(sample.get("pending_supply")) is not bool
    ):
        return None
    minerals, gas, used, cap, gateways = values
    return tuple(
        name
        for name, active in zip(
            BLOCKERS,
            (
                minerals < price[0],
                gas < price[1],
                2 * (cap - used) < price[2],
                not sample["tech_ready"],
                gateways == 0,
            ),
            strict=True,
        )
        if active
    )


def production_timing(frames, study_start, orders, commands):
    by_tick = {frame["tick"]: frame for frame in frames}
    intervals = []
    previous = None
    for order in orders:
        tick = order["tick"]
        start = study_start if previous is None else previous + 4
        counts = Counter()
        cooccurrence = Counter()
        for loop in range(start, tick, 4):
            frame = by_tick[loop]
            blockers = production_state(frame)
            if blockers is None:
                counts["unavailable"] += 1
                continue
            counts["observed"] += 1
            counts.update(blockers)
            cooccurrence[blockers] += 1
            counts["affordable_no_order"] += not any(
                name in blockers for name in ("minerals", "gas", "supply")
            )
            counts["trainable_no_order"] += not blockers
            counts["supply_block_with_pending_supply"] += (
                "supply" in blockers and frame["production"]["pending_supply"]
            )
        purchases = [
            {
                "tick": loop,
                "ability": ability,
                "kind": PURCHASES[ability],
                "producer_tag": tag,
            }
            for loop, ability, tag in commands
            if start <= loop < tick and ability in PURCHASES
        ]
        terminal = by_tick[tick]
        terminal_blockers = production_state(terminal)
        observed = counts["observed"]
        intervals.append(
            {
                "previous_stalker_order": previous,
                "order": order,
                "order_gap_loops": tick - previous if previous is not None else None,
                "pre_order_observation": terminal.get("production"),
                "pre_order_blockers": terminal_blockers,
                "waiting_samples": {
                    "observed": observed,
                    "unavailable": counts["unavailable"],
                    "by_constraint": {name: counts[name] for name in BLOCKERS}
                    if observed
                    else None,
                    "combinations": [
                        {"constraints": labels, "samples": count}
                        for labels, count in sorted(cooccurrence.items())
                    ]
                    if observed
                    else None,
                    "affordable_no_order": counts["affordable_no_order"]
                    if observed
                    else None,
                    "trainable_no_order": counts["trainable_no_order"]
                    if observed
                    else None,
                    "supply_block_with_pending_supply": counts[
                        "supply_block_with_pending_supply"
                    ]
                    if observed
                    else None,
                },
                "intervening_accepted_purchases": purchases,
            }
        )
        previous = tick
    return intervals


def local_timeline(frames, natural_tag):
    center = None
    contact = None
    pair = {}
    for frame in frames:
        units = frame.get("units", ())
        tick = frame["tick"]
        nexus = next(
            (u for u in units if u[0] == natural_tag and not u[1] and u[2] == NEXUS),
            None,
        )
        if center is None and nexus is not None:
            center = nexus[3:5]

        nearby = (
            {u[0] for u in units if math.dist(center, u[3:5]) <= NATURAL_RADIUS}
            if center is not None
            else set()
        )

        present = []
        for u in sorted(units, key=lambda unit: unit[0]):
            tag = u[0]
            if u[1] or u[2] != STALKER or u[5] <= 0:
                continue
            if tag not in pair and len(pair) < 2:
                pair[tag] = {
                    "tag": tag,
                    "first_seen_completed": tick,
                    "first_in_natural_radius": None,
                }
            if tag in pair and tag in nearby:
                present.append(tag)
                if pair[tag]["first_in_natural_radius"] is None:
                    pair[tag]["first_in_natural_radius"] = tick
        if contact is None and nexus is not None:
            reapers = [
                u[0] for u in units if u[1] and u[2] == REAPER and u[0] in nearby
            ]
            if reapers:
                contact = {
                    "tick": tick,
                    "visible_reaper_tags": sorted(reapers),
                    "pair_tags_in_radius": present,
                    "pair_count_in_radius": len(present),
                }
    return center, contact, list(pair.values())


def boost_evidence(report, frames, stalkers):
    """Cross-check cast receipts against recorded actions and the intended producers."""
    accepted = [
        {"tick": frame["tick"], "nexus": tag, "producer": cmd.get("target")}
        for frame in frames
        for cmd in frame["commands"]
        if cmd["ability"] == 3755 and cmd["code"] == 1
        for tag in cmd["tags"]
    ]
    receipts = report.get("pair_casts")
    if receipts is None:
        return {"accepted": accepted, "receipts_match": None, "both_confirmed": None}
    match = accepted == [
        {k: c[k] for k in ("tick", "nexus", "producer")} for c in receipts
    ]
    # Use the accepted training order as the lower bound. A second use of
    # the same Gateway must not count the first order's buff twice.
    waiting = list(stalkers)
    confirmed = 0
    for cast in receipts:
        eligible = [
            o
            for o in waiting
            if o["gateway_tag"] == cast["producer"] and o["tick"] < cast["tick"]
        ]
        if eligible:
            waiting.remove(eligible[-1])
            if cast.get("buff_tick") == cast["tick"] + 4:
                confirmed += 1
    return {
        "accepted": accepted,
        "receipts_match": match,
        "both_confirmed": match and len(receipts) == 2 and confirmed == 2,
    }


def summarize(report):
    if (
        report.get("race") != "Protoss"
        or report.get("opponent") != "Terran"
        or report.get("guard_expansion") is not True
    ):
        return {"status": "skipped", "reason": "expected a native PvT expansion guard"}
    if not report.get("study"):
        return {"status": "skipped", "reason": "study observations unavailable"}

    frames = trace(report)
    commands = list(admissions(frames))
    first_four = [
        {"tick": tick, "gateway_tag": tag}
        for tick, ability, tag in commands
        if ability == TRAIN_STALKER
    ][:4]
    stalkers = first_four[:2]
    gateways = [tick for tick, ability, _ in commands if ability == BUILD_GATEWAY]
    raw = report.get("first_pair_orders")
    observed = [order["tick"] for order in stalkers]
    between = None
    if len(stalkers) == 2:
        between = [
            {"tick": tick, "nexus_tag": tag}
            for tick, ability, tag in commands
            if ability == TRAIN_PROBE and observed[0] < tick < observed[1]
        ]
    tag = report.get("expansion_base")
    center, contact, pair = local_timeline(frames, tag)
    return {
        "status": "ok",
        "first_pair_orders": raw,
        "accepted_stalker_orders": stalkers,
        "production_timing": production_timing(
            frames, report["study"]["start"], first_four, commands
        ),
        "chrono": boost_evidence(report, frames, stalkers),
        "orders_match": raw == observed if raw is not None else None,
        "first_seen_stalkers": pair,
        "natural": {"tag": tag, "center": center, "radius": NATURAL_RADIUS},
        "first_natural_reaper_contact": contact,
        "third_gateway_order": gateways[2] if len(gateways) >= 3 else None,
        "probe_orders_between_stalkers": between,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        result = [
            {"report": str(path), **summarize(json.loads(path.read_text()))}
            for path in args.reports
        ]
        print(json.dumps(result, indent=2))
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
