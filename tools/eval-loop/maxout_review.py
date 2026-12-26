"""Summarize four-loop Rust macro observations from an unchallenged drill.

Ticks and durations are SC2 game loops. Each interval is half-open and ends
at the next observation. The final observation can establish a milestone,
but has no subsequent interval to count. Waiting metrics describe exposure.
They cannot determine affordability, policy intent, or preventability.
"""

from bisect import bisect_left, bisect_right
from collections import Counter
from itertools import pairwise
from math import ceil, hypot, isfinite

STEP = 4
MEANINGFUL_LOOPS = 112
ARMY_WAIT_MINERALS = 150
ARMY_WAIT_SUPPLY_ROOM = 2
WORKER_WAIT_MINERALS = 50
# Marine and Zealot match clips.UNIT_NAME_VALUE. Rust's combat_production
# normalizes the SC2 catalog's 25-mineral Zergling to a 50-mineral pair.
BASIC_ARMY_MINERALS = {"Terran": 50, "Protoss": 100, "Zerg": 50}
FLAT_SUPPLY_MINERALS = 400
CAP_PHASES = (
    ("opening_cap_loops", "Opening"),
    ("opening_cap_ready_loops", "Opening ready"),
    ("later_cap_loops", "Later"),
    ("later_cap_ready_loops", "Later ready"),
)


def _intervals(frames, matches, label):
    """Collect adjacent qualifying sample pairs with the same label."""
    spans = []
    for first, second in pairwise(frames):
        if not matches(first, second):
            continue
        start, end = first["tick"], second["tick"]
        group = label(first)
        if spans and spans[-1]["end"] == start and spans[-1]["group"] == group:
            spans[-1]["end"] = end
            spans[-1]["loops"] += STEP
        else:
            spans.append({"start": start, "end": end, "loops": STEP, "group": group})
    return spans


def _longest(spans):
    return max(spans, key=lambda span: span["loops"], default=None)


def _summary(spans):
    longest = _longest(spans)
    return {
        "total_loops": sum(span["loops"] for span in spans),
        "longest": {k: v for k, v in longest.items() if k != "group"}
        if longest
        else None,
    }


def _context(frame):
    return {
        key: frame.get(key)
        for key in (
            "used",
            "cap",
            "minerals",
            "gas",
            "pending_supply",
            "rush_active",
            "capacity",
            "worker_slots",
            "workers_wanted",
            "workers_committed",
        )
    }


def _checkpoints(host):
    frames = host["checkpoints"]
    if (
        not frames
        or frames[-1]["tick"] != host["end_tick"]
        or any(frame["tick"] != index * STEP for index, frame in enumerate(frames))
    ):
        raise ValueError(
            "expected checkpoints every four loops from zero through end_tick"
        )
    return frames


def _at_cap(frame):
    return frame["used"] >= frame["cap"] and frame["cap"] < 200


# Worker, provider and town hall abilities, then replay unit names.
SUPPLY = {
    "Terran": (524, 319, 318, b"SupplyDepot", b"CommandCenter"),
    "Protoss": (1006, 881, 880, b"Pylon", b"Nexus"),
    "Zerg": (1342, 1344, 1152, b"Overlord", b"Hatchery"),
}


def first_supply(host):
    """Audit the opening independently of later production forecasts.

    Keep demand and receipt-to-capacity time fixed to reconstruct the last
    possible order tick. A negative deadline precedes the start of play.
    """
    if not host.get("purchases") or host.get("race") not in SUPPLY:
        return None
    worker, provider, hall, _, _ = SUPPLY[host["race"]]
    frames = _checkpoints(host)
    rise = next((f["tick"] for f in frames if f["cap"] > frames[0]["cap"]), None)
    if rise is None:
        return None
    orders = [o for o in host["purchases"] if o["result"] == 1]
    sources = [o for o in orders if o["tick"] < rise and o["ability"] in (hall, provider)]
    # A second provider or a town hall makes attribution ambiguous.
    if len(sources) != 1 or sources[0]["ability"] != provider:
        return None
    tick = sources[0]["tick"]
    if tick < 0 or tick % STEP:
        raise ValueError("opening supply receipt is off the observation grid")
    opening = frames[: rise // STEP]
    blocked = next((f["tick"] for f in opening if _at_cap(f)), None)
    lead = rise - tick
    deadline = None if blocked is None else blocked - lead
    result = {
        "worker_ticks": [o["tick"] for o in orders if o["ability"] == worker][:4],
        "order_tick": tick,
        "used_at_order": frames[tick // STEP]["used"],
        "delivery_tick": rise,
        "lead": lead,
        "first_block_tick": blocked,
        "deadline": deadline,
        "minerals_at_deadline": (
            frames[deadline // STEP]["minerals"]
            if deadline is not None and deadline >= 0
            else None
        ),
    }
    if "opening_supply" in host:
        plan = host["opening_supply"]
        due, ready, forecast = (plan[k] for k in ("due", "funded_slot", "forecast"))
        for t in (due, ready, forecast):
            if t is not None and (type(t) is not int or t % STEP or not 0 <= t <= host["end_tick"]):
                raise ValueError("opening supply decision is off the observation grid")
        if ready is not None and (due is None or ready < due):
            raise ValueError("funded slot precedes the opening supply trigger")
        result["book"] = {
            **plan,
            "used_when_due": None if due is None else frames[due // STEP]["used"],
            "wait_for_funding_or_slot": None if ready is None else ready - due,
            "order_delay": None if ready is None else tick - ready,
            "intervening_orders": [
                {"tick": o["tick"], "ability": o["ability"]}
                for o in orders if ready is not None and ready <= o["tick"] < tick
            ],
            "forecast_on_delivery": forecast == rise,
        }
        # A full supply bar can precede the next open production slot.
        # Keep the strict cap deadline and the funded opportunity separate.
        capped = [f for f in opening if _at_cap(f)]
        keys = {"workers_committed", "workers_wanted", "worker_slots", "army_ready", "idle_producers"}
        if host["race"] == "Zerg":
            keys.add("larva")
        if all(keys <= f.keys() for f in capped):
            result["first_ready"] = None
            for frame in capped:
                worker_ready, army_ready, _ = _production_availability(frame, host["race"])
                if worker_ready or army_ready:
                    latest = frame["tick"] - lead
                    result["first_ready"] = {
                        "tick": frame["tick"],
                        "worker": worker_ready,
                        "army": army_ready,
                        "deadline": latest,
                        "minerals_at_deadline": frames[latest // STEP]["minerals"] if latest >= 0 else None,
                    }
                    break
    return result


def _deliveries(host, events):
    """Match completed structures by site and Overlords by their Larva tag."""
    _, ability, base, provider, hall = SUPPLY[host["race"]]
    orders = [o for o in host.get("purchases", []) if o["result"] == 1]
    sites = {}
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        tick = event["_gameloop"]
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        if kind == "SUnitDoneEvent" and tag in sites:
            site = sites.pop(tag)
            name, start = site["m_unitTypeName"], site["_gameloop"]
            matches = [
                o for o in orders
                if o["ability"] == (base if name == hall else ability)
                and o["tick"] <= start and o.get("target")
                and hypot(o["target"][0] - site["m_x"], o["target"][1] - site["m_y"]) < 1.01
            ]
        elif event.get("m_controlPlayerId") != host["player_id"]:
            continue
        elif kind == "SUnitInitEvent" and event.get("m_unitTypeName") in (provider, hall):
            sites[tag] = event
            continue
        elif kind == "SUnitBornEvent" and tick and event.get("m_unitTypeName") == b"Overlord":
            name, start = b"Overlord", None
            creator = event.get("m_creatorUnitTagIndex"), event.get("m_creatorUnitTagRecycle")
            matches = [
                o for o in orders
                if o["ability"] == ability and o["tick"] < tick and len(o.get("actors", [])) == 1
                and ((o["actors"][0] >> 18) & 0x3fff, o["actors"][0] & 0x3ffff) == creator
            ]
        else:
            continue
        yield tick, name.decode(), start, matches[0]["tick"] if len(matches) == 1 else None


def mineral_balance(frame, row):
    """Return settled spending and available cash for a single observation."""
    tick, remaining, held = row
    if (any(type(v) is not int or v < 0 for v in row)
            or tick != frame["tick"] or remaining > frame["minerals"]):
        raise ValueError("invalid post-decision mineral ledger")
    return frame["minerals"] - remaining, remaining - held


def _mineral_ledger(host, frames):
    """Reconcile settled spending and holds without a second unit price list."""
    if "mineral_ledger" not in host:
        return None
    ledger = {}
    for frame, row in zip(frames[:-1], host["mineral_ledger"], strict=True):
        ledger[frame["tick"]] = mineral_balance(frame, row)
    return ledger


def collected(rows, column):
    """Missing counters and resets cannot establish gross receipts."""
    values = [row[column] for row in rows]
    if not values or any(v is None or not isfinite(v) or v < 0 for v in values):
        return None
    if any(b < a for a, b in pairwise(values)):
        return None
    return values[-1] - values[0]


def harvest_windows(host, start, *, cutoff=None):
    """Compare the starting income rate to SC2's counters through two worker cycles."""
    trace = host.get("harvest")
    if trace is None or trace["worker_loops"] is None:
        return None
    cycle = trace["worker_loops"]
    samples = trace["samples"]
    if (start < 0 or start % STEP or start > host["end_tick"]
            or len(samples) != host["end_tick"] // STEP + 1
            or not isfinite(cycle) or cycle <= 0):
        raise ValueError("invalid harvest window")
    index = start // STEP
    tick, workers, mules, minerals, gas, _, _ = samples[index]
    if tick != start or any(not isfinite(v) or v < 0 for v in (minerals, gas)):
        raise ValueError("invalid harvest estimate")

    windows = []
    for cycles in (1, 2):
        steps = ceil(cycle * cycles / STEP)
        if (index + steps >= len(samples)
                or (cutoff is not None and start + STEP * steps > cutoff)):
            break
        rows = samples[index:index + steps + 1]
        if any(row[0] != start + i * STEP for i, row in enumerate(rows)):
            raise ValueError("missing harvest observation")
        result = {"cycles": cycles, "end_tick": rows[-1][0]}
        for label, rate, column in (("minerals", minerals, 5), ("gas", gas, 6)):
            result[label] = {
                "forecast": int(rate * (rows[-1][0] - start) / 22.4),
                "collected": collected(rows, column),
            }
        windows.append(result)
    return {"tick": start, "mineral_workers": workers, "mules": mules, "windows": windows}


def cash_sequence(host, ledger, span, stop):
    """Move one provider debit earlier, keeping every other bill and temporary hold."""
    start, order = span["deadline"], span["order"]
    rate = host["harvest"]["samples"][start // STEP][3]
    price = span["funding"]["cost"]
    cash = span["bank"] - price
    for tick in range(start, stop, STEP):
        spent, available = ledger[tick]
        hold = host["checkpoints"][tick // STEP]["minerals"] - spent - available
        # From the original order onward both traces have paid this bill.
        cash -= spent - (price if tick == order else 0)
        projected = cash + int(rate * (tick - start) / 22.4) - hold
        observed = available - (price if tick < order else 0)
        yield tick, projected, observed


def forecast_margin(host, ledger, span):
    """Minimum projected free minerals before the original purchase."""
    return min(v for _, v, _ in cash_sequence(host, ledger, span, span["order"]))


def cycle_balance(host, ledger, span):
    """Keep pricing releases after the original order through one worker cycle."""
    steps = ceil(host["harvest"]["worker_loops"] / STEP)
    stop = span["deadline"] + steps * STEP
    if stop > host["end_tick"]:
        return None
    rows = list(cash_sequence(host, ledger, span, stop))
    tick, projected, _ = min(rows, key=lambda row: row[1])
    actual_tick, _, observed = min(rows, key=lambda row: row[2])
    return {
        "stop": stop,
        "projected_min": projected,
        "projected_tick": tick,
        "recorded_min": observed,
        "recorded_tick": actual_tick,
        "max_overestimate": max(0, max(p - o for _, p, o in rows)),
    }


def _funding(span, frames, ledger, orders):
    """Advance one provider, keeping observed income, other orders and holds fixed."""
    start, stop = span["deadline"], span["order"]
    price = ledger[stop][0]
    if not price or len(orders[stop]) != 1 or len(orders[stop][0]["actors"]) != 1:
        return None
    # Total spend converges at the original receipt. Check every earlier
    # balance, including the deadline.
    ticks = range(start, stop, STEP)
    tightest = min(ticks, key=lambda t: ledger[t][1])
    margin = ledger[tightest][1] - price
    result = {"cost": price, "tightest_tick": tightest, "margin": margin}
    if margin >= 0:
        return result
    # Missing the deadline need not cost the entire interval. An advance
    # is affordable only after the last shortfall, even if cash recovered
    # briefly before a later purchase or temporary hold.
    earliest = next(t for t in reversed(ticks) if ledger[t][1] < price) + STEP
    if earliest < stop:
        result["partial_order"] = earliest
    # Test one recent extra Barracks or Gateway at a time. A facility
    # bought after the deadline cannot fund the earlier part of the wait.
    lead = span["end"] - stop
    for tick in reversed(range(max(0, start - lead), tightest + STEP, STEP)):
        if (frames[tick // STEP].get("capacity") != "site_found"
                or len(orders.get(tick, [])) != 1
                or len(orders[tick][0]["actors"]) != 1
                or orders[tick][0]["ability"] not in (321, 883)):
            continue
        credit = ledger[tick][0]
        if credit and all(ledger[t][1] + (credit if t >= tick else 0) >= price for t in ticks):
            result["defer_site"] = tick
            break
    return result


def _placement_timing(span, funding):
    """Bound the walk using fixed spending and the observed foundation-to-capacity delay."""
    foundation = span["foundation"]
    if foundation is None or not span["order"] <= foundation < span["completed"]:
        return None
    affordable_order = (
        span["deadline"]
        if funding["margin"] >= 0
        else funding.get("partial_order", span["order"])
    )
    latest_foundation = span["start"] - (span["end"] - foundation)
    observed_walk = foundation - span["order"]
    walk_budget = latest_foundation - affordable_order
    return {
        "affordable_order": affordable_order,
        "latest_foundation": latest_foundation,
        "observed_walk": observed_walk,
        "walk_budget": walk_budget if walk_budget >= 0 else None,
        "walk_reduction": max(0, observed_walk - walk_budget) if walk_budget >= 0 else None,
        "zero_walk_shortfall": max(0, -walk_budget),
    }


def later_supply(host, events):
    """Keep every later cap, including waits with no unique delivery or order."""
    frames = _checkpoints(host)
    first = next((f["tick"] for f in frames if f["cap"] > frames[0]["cap"]), None)
    if first is None:
        return []
    spans = _intervals(
        frames, lambda f, _: f["tick"] >= first and _at_cap(f), lambda f: f["cap"]
    )
    deliveries = list(_deliveries(host, events))
    ledger = _mineral_ledger(host, frames)
    orders = {}
    for row in host.get("purchases", []):
        if row["result"] == 1:
            orders.setdefault(row["tick"], []).append(row)
    for span in spans:
        span["cap"] = span.pop("group")
        end = span["end"]
        after = frames[end // STEP]
        if after["cap"] == span["cap"] and after["used"] < after["cap"]:
            # A Drone starting construction can free supply without a delivery.
            span["supply_freed"] = frames[end // STEP - 1]["used"] - after["used"]
            continue
        matches = [d for d in deliveries if end - STEP < d[0] <= end]
        if len(matches) != 1 or after["cap"] <= span["cap"]:
            continue
        done, source, foundation, order = matches[0]
        span.update(source=source, completed=done, foundation=foundation, order=order)
        if order is None:
            continue
        # Keep the observed travel, construction and sampling delay fixed.
        deadline = order - span["loops"]
        span["deadline"] = deadline
        if deadline >= 0 and deadline % STEP == 0:
            span["bank"] = frames[deadline // STEP]["minerals"]
            if (harvest := harvest_windows(host, deadline)) is not None:
                span["harvest"] = harvest
            if ledger is not None and source == SUPPLY[host["race"]][3].decode():
                funding = _funding(span, frames, ledger, orders)
                if funding is not None:
                    span["funding"] = funding
                    if (timing := _placement_timing(span, funding)) is not None:
                        span["placement_timing"] = timing
                    if "harvest" in span:
                        span["forecast_margin"] = forecast_margin(host, ledger, span)
                        span["cycle_balance"] = cycle_balance(host, ledger, span)
    return spans


def last_larva(host):
    """Find orders where waiting for another Larva would miss a later cap.

    Use the first Overlord's observed lead on this trace. Hold subsequent
    production fixed and compare the two delivery times. This is a replay
    diagnostic. Changing the order would also change demand and income.
    """
    if host["race"] != "Zerg":
        return None
    first = first_supply(host)
    if first is None:
        return None
    frames = host["checkpoints"]
    rise, lead = first["delivery_tick"], first["lead"]
    orders = [o for o in host["purchases"] if o["result"] == 1]
    arrivals = [f["tick"] for f in frames if f["larva"] > 0]
    caps = [
        f["tick"]
        for prev, f in pairwise(frames[:-1])
        if f["tick"] >= rise and _at_cap(f) and not _at_cap(prev)
    ]
    units = {1342: "Drone", 1343: "Zerglings", 1351: "Roach"}
    windows = []
    checked = 0
    for order in orders:
        tick = order["tick"]
        if tick < rise or order["ability"] not in units:
            continue
        frame = frames[tick // STEP]
        if frame["larva"] != 1 or frame["minerals"] < 100 or frame["cap"] >= 200:
            continue
        slot = bisect_right(arrivals, tick)
        if slot == len(arrivals) or arrivals[slot] + lead > host["end_tick"]:
            continue
        checked += 1
        index = bisect_left(caps, tick + lead)
        if index == len(caps) or caps[index] >= arrivals[slot] + lead:
            continue
        windows.append(
            {
                "tick": tick,
                "unit": units[order["ability"]],
                "minerals": frame["minerals"],
                "pending_supply": frame["pending_supply"],
                "rush_active": frame["rush_active"],
                "staffed": frame["workers_committed"] >= frame["workers_wanted"],
                "next_larva": arrivals[slot],
                "cap_tick": caps[index],
            }
        )
    return {"lead": lead, "checked": checked, "windows": windows}


def _production_availability(frame, race):
    """Return ready worker, ready army and funded Larva shortage flags."""
    worker_funded = (
        frame["workers_committed"] < frame["workers_wanted"]
        and frame["minerals"] >= WORKER_WAIT_MINERALS
    )
    army_funded = frame["army_ready"] and frame["minerals"] >= BASIC_ARMY_MINERALS[race]
    if race == "Zerg" and frame["larva"] == 0:
        return False, False, worker_funded or army_funded
    return (
        worker_funded and frame["worker_slots"] > 0,
        army_funded and frame["idle_producers"] > 0,
        False,
    )


def production_readiness(host):
    """Count loops with gross bank for basic production and no supply or Larva.

    Capped intervals below 200 require an observed idle producer and enough
    minerals for the basic army command, a worker below target, or both.
    Funded Zerg intervals with zero Larva are split between cap and room.
    Each interval is classified from its first sample and counted once.
    cap_ready_loops sums the three capped intervals with an open producer.
    Opening ends on the first observed increase over starting capacity.
    Pending supply alone does not end it. A later loss cannot reopen it.
    These counts use gross minerals and observed prerequisites. They do not
    model reservations, policy intent, or recoverable production time.
    """
    frames = _checkpoints(host)
    race = host["race"]
    loops = dict.fromkeys(
        (
            "cap_army_only_loops",
            "cap_worker_only_loops",
            "cap_both_loops",
            "cap_no_larva_loops",
            "room_no_larva_loops",
        ),
        0,
    )
    loops.update(dict.fromkeys((key for key, _ in CAP_PHASES), 0))
    phase = "opening"
    for frame in frames[:-1]:
        if frame["cap"] > frames[0]["cap"]:
            phase = "later"
        worker, army, larva_shortage = _production_availability(frame, race)
        capped = _at_cap(frame)
        if capped:
            loops[f"{phase}_cap_loops"] += STEP
        if larva_shortage:
            if capped:
                loops["cap_no_larva_loops"] += STEP
            elif frame["used"] < frame["cap"]:
                loops["room_no_larva_loops"] += STEP
        elif capped:
            if worker or army:
                loops[f"{phase}_cap_ready_loops"] += STEP
            if worker and army:
                loops["cap_both_loops"] += STEP
            elif worker:
                loops["cap_worker_only_loops"] += STEP
            elif army:
                loops["cap_army_only_loops"] += STEP
    loops["cap_ready_loops"] = (
        loops["cap_army_only_loops"]
        + loops["cap_worker_only_loops"]
        + loops["cap_both_loops"]
    )
    return loops


def analyze(host):
    """Return JSON-safe milestones and interval summaries for one host report.

    `supply_milestones` records the first observed used supply at or above each
    threshold. A null tick means the threshold was unobserved. `supply_at_cap`
    covers used >= cap below the 200 supply cap and reports the first interval.
    A clean drill finishes at 200/200 with zero capped loops. The
    pending-provider split uses the first observation of each interval. `army_order_wait` requires
    mineral bank, supply room, basic combat prerequisites, an observed idle
    basic site or Larva, and no increment in accepted army orders between
    observations. The same test with only one slot free below cap 200
    captures waits that neither a full-cap nor a two-slot test would see.
    Neither test establishes the intended unit or its affordability.
    `worker_goal_met_wait` and `worker_below_goal_wait` count potential worker
    slots with no order receipt, split by the planner's committed worker
    count and its current target. `last_slot_wait` counts 199/200 from whole
    supply. `last_slot_supply` counts intervals with exactly half a supply
    point free in the opening ledger and tracks intervals without that field.
    Banked supply plateaus use the observed supply and mineral bank at the
    start of each interval, including the interval before supply changes.
    """
    frames = _checkpoints(host)

    milestones = [
        {
            "supply": threshold,
            "tick": next(
                (frame["tick"] for frame in frames if frame["used"] >= threshold), None
            ),
        }
        for threshold in range(20, 201, 20)
    ]
    cap_spans = _intervals(frames, lambda first, _: _at_cap(first), lambda _: None)
    cap_pending_loops = STEP * sum(
        _at_cap(frame) and frame["pending_supply"] for frame in frames[:-1]
    )

    def idle_army(first, second):
        return (
            first["army_ready"]
            and first["minerals"] >= ARMY_WAIT_MINERALS
            and (first["idle_producers"] > 0 or first["larva"] > 0)
            and first["army_orders"] == second["army_orders"]
        )

    army_wait = _intervals(
        frames,
        lambda first, second: (
            first["cap"] - first["used"] >= ARMY_WAIT_SUPPLY_ROOM
            and idle_army(first, second)
        ),
        lambda _: None,
    )
    one_slot = _intervals(
        frames,
        lambda first, second: (
            first["cap"] < 200
            and first["cap"] - first["used"] == 1
            and idle_army(first, second)
        ),
        lambda first: first["pending_supply"],
    )

    def worker_wait(first, second):
        return (
            first["worker_slots"] > 0
            and first["minerals"] >= WORKER_WAIT_MINERALS
            and first["cap"] > first["used"]
            and first["worker_orders"] == second["worker_orders"]
        )

    worker_goal_met = _intervals(
        frames,
        lambda first, second: (
            first["workers_committed"] >= first["workers_wanted"]
            and worker_wait(first, second)
        ),
        lambda _: None,
    )
    worker_below_goal = _intervals(
        frames,
        lambda first, second: (
            first["workers_committed"] < first["workers_wanted"]
            and worker_wait(first, second)
        ),
        lambda _: None,
    )
    # A saturated mineral line can hide a long wait for the next eligible
    # purchase. Use the actual staffing goal, including the rush worker cap.
    opening_idle = _longest(
        _intervals(
            frames,
            lambda first, second: (
                first["army_orders"] == 0
                and not first["army_ready"]
                and first["minerals"] >= FLAT_SUPPLY_MINERALS
                and first["workers_committed"] >= first["workers_wanted"]
                and worker_wait(first, second)
            ),
            lambda first: first["workers_wanted"],
        )
    )
    if opening_idle:
        opening_idle["worker_goal"] = opening_idle.pop("group")
        opening_idle["peak_minerals"] = max(
            f["minerals"]
            for f in frames[opening_idle["start"] // STEP : opening_idle["end"] // STEP]
        )
    last_slot = _intervals(
        frames,
        lambda first, _: first["used"] == 199 and first["cap"] == 200,
        lambda _: None,
    )
    last_slot_summary = _summary(last_slot)
    last_slot_supply = Counter(
        frame.get("free_supply_halves")
        for span in last_slot
        for frame in frames[span["start"] // STEP : span["end"] // STEP]
    )
    unknown_supply_loops = STEP * last_slot_supply[None]
    half_free_loops = (
        None
        if unknown_supply_loops
        and unknown_supply_loops == last_slot_summary["total_loops"]
        else STEP * last_slot_supply[1]
    )
    flat = _intervals(
        frames,
        lambda first, _: first["minerals"] >= FLAT_SUPPLY_MINERALS,
        lambda frame: frame["used"],
    )
    longest_flat = _longest(flat)
    if longest_flat:
        longest_flat = {
            **longest_flat,
            "used": longest_flat["group"],
            "peak_minerals": max(
                frame["minerals"]
                for frame in frames[
                    longest_flat["start"] // STEP : longest_flat["end"] // STEP
                ]
            ),
        }
        del longest_flat["group"]

    first_wait = min(
        (
            (span["start"], kind, span)
            for kind, spans in (
                ("supply_at_cap", cap_spans),
                ("last_slot_wait", last_slot),
                ("army_order_wait", army_wait),
                ("worker_below_goal_wait", worker_below_goal),
                ("banked_flat_supply", flat),
            )
            for span in spans
            if span["loops"] >= MEANINGFUL_LOOPS
        ),
        key=lambda item: item[0],
        default=None,
    )
    meaningful_wait = None
    if first_wait:
        start, kind, span = first_wait
        waiting_frames = frames[start // STEP : span["end"] // STEP]
        capacity_samples = Counter(
            frame["capacity"]
            for frame in waiting_frames
            if frame.get("capacity") is not None
        )
        meaningful_wait = {
            "kind": kind,
            "start": start,
            "end": span["end"],
            "loops": span["loops"],
            "context": _context(frames[start // STEP]),
            "capacity_loops": {
                reason: STEP * samples for reason, samples in capacity_samples.items()
            },
            "rush_active_loops": STEP
            * sum(frame["rush_active"] for frame in waiting_frames),
        }

    cap_summary = _summary(cap_spans)
    cap_summary["first"] = None
    if cap_spans:
        first = cap_spans[0]
        start = frames[first["start"] // STEP]
        cap_summary["first"] = {
            "used": start["used"],
            "cap": start["cap"],
            **{key: first[key] for key in ("start", "end", "loops")},
        }
    cap_summary["pending_provider_loops"] = cap_pending_loops
    cap_summary["no_pending_provider_loops"] = (
        cap_summary["total_loops"] - cap_pending_loops
    )
    army_summary = _summary(army_wait)
    largest = max(frames, key=lambda frame: frame["minerals"])
    return {
        "clean": (
            (frames[-1]["used"], frames[-1]["cap"]) == (200, 200)
            and cap_summary["total_loops"] == 0
        ),
        "supply_milestones": milestones,
        "first_used_200": milestones[-1]["tick"],
        "first_cap_200": next(
            (frame["tick"] for frame in frames if frame["cap"] >= 200), None
        ),
        "supply_at_cap": cap_summary,
        "one_slot_army_wait": {
            **_summary(one_slot),
            "pending_provider_loops": sum(
                span["loops"] for span in one_slot if span["group"]
            ),
        },
        "army_order_wait": army_summary,
        "last_slot_wait": last_slot_summary,
        "last_slot_supply": {
            "half_free_loops": half_free_loops,
            "unknown_loops": unknown_supply_loops,
        },
        "worker_goal_met_wait": _summary(worker_goal_met),
        "worker_below_goal_wait": _summary(worker_below_goal),
        "opening_idle_at_goal": opening_idle,
        "largest_bank": {"tick": largest["tick"], **_context(largest)},
        "longest_banked_flat_supply": longest_flat,
        "first_meaningful_wait": meaningful_wait,
    }
