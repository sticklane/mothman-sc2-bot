"""Price an earlier supply provider and a delayed expansion from saved receipts."""

import argparse
import json
import sys
from collections import defaultdict
from pathlib import Path

from clips import _streams
from maxout_compare import start_position
from maxout_prefix import compare, purchase_window, verify
from maxout_review import (
    STEP,
    SUPPLY,
    _checkpoints,
    _deliveries,
    _mineral_ledger,
    later_supply,
)
from native_opening import sha256


def _single_builder(receipts, tick, ability):
    orders = receipts[tick]
    return (
        len(orders) == 1
        and orders[0]["ability"] == ability
        and len(orders[0]["actors"]) == 1
    )


def _balance(ledger, tick, provider, expansion, dispatch, restart):
    provider_adjustment = provider[1] * ((tick >= provider[0]) - (tick >= dispatch))
    expansion_adjustment = expansion[1] * ((tick >= expansion[0]) - (tick >= restart))
    return ledger[tick][1] + provider_adjustment + expansion_adjustment


def _schedule(ledger, provider, expansion, dispatch, opens):
    def balance(tick, restart):
        return _balance(ledger, tick, provider, expansion, dispatch, restart)

    # Start before the new slots open. Production enabled by the provider
    # cannot then spend the expansion money before the rescheduled debit.
    for restart in range(expansion[0] + STEP, opens, STEP):
        settles = max(provider[0], restart)
        floor, floor_tick = min(
            (balance(tick, restart), tick)
            for tick in range(dispatch, settles + STEP, STEP)
        )
        if floor >= 0:
            return {
                "expansion_order": restart,
                "minimum_available": floor,
                "minimum_available_tick": floor_tick,
                "available_after_expansion_and_holds": balance(restart, restart),
                "debits_converge": settles,
            }
    return None


def _hall_orders(events, receipts, player, name, foundation, completion, delayed):
    tags = [
        (event["m_unitTagIndex"], event["m_unitTagRecycle"])
        for event in events
        if event["_event"].endswith("SUnitInitEvent")
        and event["_gameloop"] == foundation
        and event.get("m_controlPlayerId") == player
        and event.get("m_unitTypeName") == name
    ]
    if len(tags) != 1:
        return None
    return [
        {"tick": tick, "ability": order["ability"]}
        for tick in range((completion + STEP - 1) // STEP * STEP, delayed, STEP)
        for order in receipts.get(tick, ())
        # Raw SC2 unit tags carry extra high bits beyond the tracker ID.
        if any(
            ((tag >> 18) & 0x3FFF, tag & 0x3FFFF) == tags[0] for tag in order["actors"]
        )
    ]


def review(host, events):
    """Keep accepted purchases and recorded holds fixed. Screen timing, not placement."""
    race = host["race"]
    if race not in ("Terran", "Protoss"):
        return []  # Drone construction and Larva allocation change the slot accounting.
    frames = _checkpoints(host)
    ledger = _mineral_ledger(host, frames)
    if ledger is None:
        return []
    _, provider_ability, expansion_ability, provider_name, expansion_name = SUPPLY[race]
    deliveries = list(_deliveries(host, events))
    receipts = defaultdict(list)
    for receipt in host["purchases"]:
        if receipt["result"] == 1:
            receipts[receipt["tick"]].append(receipt)
    rows = []
    for span in later_supply(host, events):
        funding = span.get("funding")
        if (
            funding is None
            or funding["margin"] >= 0
            or span["source"] != provider_name.decode()
        ):
            continue
        old_provider = span["order"]
        deadline = span["deadline"]
        dispatch = deadline - STEP
        opens = span["start"] - STEP
        row = {
            "cap": span["cap"],
            "original_provider_order": old_provider,
            "original_provider_delivery": span["end"],
            "provider_order_by": dispatch,
            "provider_opens_supply": opens,
            "provider_cost": funding["cost"],
            "original_minimum_available": funding["margin"],
        }
        rows.append(row)
        expansions = [
            d
            for d in deliveries
            if d[1] == expansion_name.decode()
            and d[3] is not None
            and deadline <= d[3] < old_provider
        ]
        if len(expansions) != 1:
            row["status"] = "no_unique_intervening_expansion"
            continue
        completion, _, foundation, old_expansion = expansions[0]
        if (
            dispatch < 0
            or not _single_builder(receipts, old_provider, provider_ability)
            or not _single_builder(receipts, old_expansion, expansion_ability)
            or not ledger[old_expansion][0]
            or receipts[old_provider][0]["actors"]
            == receipts[old_expansion][0]["actors"]
        ):
            row["status"] = "unpriced_or_shared_builder"
            continue
        row.update(
            original_expansion_order=old_expansion,
            original_expansion_foundation=foundation,
            original_expansion_completion=completion,
            expansion_cost=ledger[old_expansion][0],
        )
        result = _schedule(
            ledger,
            (old_provider, funding["cost"]),
            (old_expansion, ledger[old_expansion][0]),
            dispatch,
            opens,
        )
        if result is None:
            row["status"] = "unfunded_before_supply_opens"
            continue
        shift = result["expansion_order"] - old_expansion
        delayed_completion = completion + shift
        affected_orders = _hall_orders(
            events,
            receipts,
            host["player_id"],
            expansion_name,
            foundation,
            completion,
            delayed_completion,
        )
        row.update(
            result,
            status="funded_with_fixed_debits",
            expansion_delay=shift,
            expansion_foundation=foundation + shift,
            expansion_completion=delayed_completion,
            hall_orders_before_delayed_completion=affected_orders,
        )
    return rows


def _events(path, digest):
    if sha256(path) != digest:
        raise ValueError(f"{path} replay differs from its trace")
    with _streams(path) as (archive, _, protocol):
        return [
            e
            for e in protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
            if "m_unitTagIndex" in e
        ]


def realized(row, left, right, deliveries, first_change):
    """Compare the same expansion number and keep site changes visible."""
    if first_change >= row["original_provider_order"]:
        return {"status": "change_too_late"}
    old = row["original_expansion_order"]
    _, provider, base, _, hall = SUPPLY[left["race"]]

    def expansions(host):
        return [
            p for p in host["purchases"] if p["ability"] == base and p["result"] == 1
        ]

    before, after = expansions(left), expansions(right)
    index = next(i for i, p in enumerate(before) if p["tick"] == old)
    target = before[index]["target"]
    info = {
        "expansion_number": index + 1,
        "candidate_orders_at_original_site": [
            p["tick"] for p in after if p["target"] == target
        ],
    }
    if index >= len(after):
        return {**info, "status": "missing_expansion"}
    new = after[index]["tick"]
    same_site = after[index]["target"] == target
    info.update(expansion_order=new, same_site=same_site)
    completions = [
        (foundation, done)
        for done, name, foundation, tick in deliveries
        if tick == new and name == hall.decode()
    ]
    if len(completions) != 1:
        return {**info, "status": "no_unique_completed_expansion"}
    stop = max(old, new) + STEP
    if stop > min(left["end_tick"], right["end_tick"]):
        return {**info, "status": "incomplete_window"}
    start = min(first_change, row["provider_order_by"], new)
    return {
        **info,
        "status": "observed" if same_site else "changed_site",
        "expansion_foundation": completions[0][0],
        "expansion_completion": completions[0][1],
        "order_error_loops": new - row["expansion_order"] if same_site else None,
        "start": start,
        "stop_exclusive": stop,
        "candidate_provider_orders": [
            p["tick"]
            for p in right["purchases"]
            if p["ability"] == provider
            and p["result"] == 1
            and start <= p["tick"] < stop
        ],
        "baseline": purchase_window(left, start, stop),
        "candidate": purchase_window(right, start, stop),
    }


def next_provider(host, deliveries, start):
    """Use the observed cap just before delivery, including other incoming supply."""
    _, ability, _, provider, _ = SUPPLY[host["race"]]
    order = next(
        (
            p["tick"]
            for p in host["purchases"]
            if p["tick"] >= start and p["result"] == 1 and p["ability"] == ability
        ),
        None,
    )
    if order is None:
        return None
    matches = [
        (done, foundation)
        for done, name, foundation, tick in deliveries
        if name == provider.decode() and tick == order
    ]
    if len(matches) != 1:
        return None
    done, foundation = matches[0]
    stop = (done + STEP - 1) // STEP
    frames = host["checkpoints"]
    if not 0 < stop < len(frames):
        return None
    cap = frames[stop - 1]["cap"]
    if (
        frames[stop]["cap"] <= cap
        or sum((stop - 1) * STEP < tick <= stop * STEP for tick, *_ in deliveries) != 1
    ):
        return None
    return {
        "order": order,
        "foundation": foundation,
        "completed": done,
        "prior_cap": cap,
        "blocked_loops": STEP
        * sum(f["used"] >= f["cap"] == cap for f in frames[start // STEP : stop]),
    }


def provider_pair(left, right, a, b, first):
    before = next_provider(left, a, first)
    after = next_provider(right, b, first)
    result = {"baseline": before, "candidate": after}
    if before and after and before["prior_cap"] == after["prior_cap"]:
        result["blocked_delta_loops"] = after["blocked_loops"] - before["blocked_loops"]
        result["delivery_delta_loops"] = after["completed"] - before["completed"]
    return result


def paired(path, report):
    runs = []
    for label in ("baseline", "candidate"):
        trace = json.loads(path.with_name(label + ".json").read_bytes())
        host = trace["host"]
        verify(
            host,
            report["case"],
            report["seed"],
            runs[0][0]["loop_limit"] if runs else host["loop_limit"],
            through_contact=True,
        )
        replay = path.with_name(label + ".SC2Replay")
        events = _events(replay, trace["replay_sha256"])
        start = list(start_position(replay, host))
        if (
            trace["map_sha256"] != report["map_sha256"]
            or start != trace["start"]
            or start != report["starts"][label]
        ):
            raise ValueError(f"{label} map or start differs from comparison")
        runs.append((host, events, start))
    (left, events, a), (right, other, b) = runs
    check = compare(left, right, matching_start=a == b)
    if not check["policy_evidence"]:
        return {"status": "no_matched_command_change"}
    first = check["first_command_difference"]["tick"]
    rows = review(left, events)
    deliveries = list(_deliveries(right, other))
    for row in rows:
        if row["status"] == "funded_with_fixed_debits":
            row["observed"] = realized(row, left, right, deliveries, first)
    return {
        "first_change": first,
        "next_provider": provider_pair(
            left, right, list(_deliveries(left, events)), deliveries, first
        ),
        "rows": rows,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "input",
        type=Path,
        help="Maxout matrix.json or through-contact comparison.json with sibling traces and replays",
    )
    parser.add_argument(
        "--pylibs", type=Path, required=True, help="Local SC2 replay decoding libraries"
    )
    args = parser.parse_args()
    # The archive reader loads the SC2 decoders lazily.
    sys.path.append(str(args.pylibs))
    cases = json.loads(args.input.read_bytes())
    if isinstance(cases, dict):
        print(json.dumps(paired(args.input, cases), indent=2, sort_keys=True))
        return
    reports = {}
    for case in cases:
        name = case["id"]
        if case["race"] not in ("Terran", "Protoss"):
            continue
        trace = json.loads(args.input.with_name(name + ".json").read_bytes())
        replay = args.input.with_name(name + ".SC2Replay")
        host = trace["host"]
        if (
            trace["replay_sha256"] != case["replay_sha256"]
            or host["race"] != case["race"]
            or host["end_tick"] != case["end_tick"]
        ):
            raise ValueError(f"{name} trace differs from the matrix")
        reports[name] = review(host, _events(replay, trace["replay_sha256"]))
    print(json.dumps(reports, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
