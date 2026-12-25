"""Compare early defender orders and replay births after production interruptions."""

# Matchplay ability IDs from the SC2 book symbols. Include mobile combat
# units used by the opening and its early transitions.
TRAINING = {
    560: "Marine",
    561: "Reaper",
    563: "Marauder",
    591: "SiegeTank",
    595: "Hellion",
    597: "Cyclone",
    916: "Zealot",
    917: "Stalker",
    921: "Sentry",
    922: "Adept",
    1343: "Zergling",
    1345: "Hydralisk",
    1351: "Roach",
    1632: "Queen",
}
DEFENDERS = frozenset(TRAINING.values())
LIVE_TAG_MASK = 0xFFFFFFFF


def evidence(game, events):
    """Link an accepted order to its observed birth by unit type and producer."""
    game_player = game["player_id"]
    names = {}
    births = []
    for tick, event, tag, player, name, creator in events:
        if player != game_player:
            continue
        if event in ("SUnitBornEvent", "SUnitInitEvent"):
            names.setdefault(tag, name)
        if event == "SUnitBornEvent" and name in DEFENDERS:
            births.append(
                {
                    "unit": name,
                    "ready_tick": tick,
                    "producer_tag": creator,
                    "producer": names.get(creator),
                }
            )

    orders = []
    for frame in game.get("study", {}).get("frames", []):
        for command in frame["commands"]:
            unit = TRAINING.get(command.get("ability"))
            if unit and command.get("code") == 1:
                for tag in command.get("tags", []):
                    producer = tag & LIVE_TAG_MASK
                    orders.append(
                        {
                            "unit": unit,
                            "order_tick": frame["tick"],
                            "producer_tag": producer,
                            "producer": names.get(producer),
                        }
                    )

    first = births[0].copy() if births else None
    if first:
        matches = [
            order
            for order in orders
            if order["unit"] == first["unit"]
            and order["producer_tag"] == first["producer_tag"]
            and order["order_tick"] < first["ready_tick"]
        ]
        first["order_tick"] = matches[0]["order_tick"] if len(matches) == 1 else None
    return first, orders


def first_order(orders, lower, upper, unit=None):
    return next(
        (
            order
            for order in orders
            if lower < order["order_tick"] <= upper
            and (unit is None or order["unit"] == unit)
        ),
        None,
    )


def interruptions(losses, quiet, baseline_orders, first, orders, end):
    rows = []
    for index, receipt in enumerate(losses):
        tick = receipt["tick"]
        until = min(end, losses[index + 1]["tick"] if index + 1 < len(losses) else end)
        unit = quiet["unit"] if quiet else None
        # If the quiet first defender was already ordered but unfinished, the
        # reference is that pending commitment. Otherwise compare the next order.
        pending = (
            quiet
            and quiet["order_tick"] is not None
            and quiet["order_tick"] <= tick < quiet["ready_tick"]
        )
        baseline = (
            quiet
            if pending
            else (first_order(baseline_orders, tick, until, unit) if unit else None)
        )
        following = first_order(orders, tick, until)
        resumed = first_order(orders, tick, until, unit) if unit else None
        if baseline is None:
            status = "no_quiet_commitment_in_window"
        elif (
            pending
            and first
            and first["unit"] == unit
            and first["order_tick"] is not None
            and first["order_tick"] <= tick < first["ready_tick"] <= until
        ):
            status = "pending_order_completed"
        elif resumed:
            status = (
                "same_unit_ordered_late"
                if resumed["order_tick"] > baseline["order_tick"]
                else "same_unit_ordered_on_time"
            )
        elif following and following["unit"] != unit:
            status = "different_unit_ordered"
        else:
            status = "no_matching_order_observed"
        rows.append(
            {
                "interruption_tick": tick,
                "through_tick": until,
                "quiet_commitment": baseline,
                "first_order_after_interruption": following,
                "matching_order_after_interruption": resumed,
                "status": status,
            }
        )
    return rows


def compare_timing(games, events):
    """Use quiet readiness as the reference clock, not an absolute safety deadline."""
    arms = [
        evidence(game, tracker) for game, tracker in zip(games, events, strict=True)
    ]
    quiet, baseline = arms[0]
    deadline = quiet["ready_tick"] if quiet else None
    reports = []
    for game, (first, orders) in zip(games, arms, strict=True):
        end = min(game["end_tick"], games[0]["end_tick"])
        delta = (
            first["ready_tick"] - deadline if first and deadline is not None else None
        )
        reports.append(
            {
                "first_defender": first,
                "ready_delta_loops": delta,
                "order_delta_loops": (
                    first["order_tick"] - quiet["order_tick"]
                    if first
                    and quiet
                    and None not in (first["order_tick"], quiet["order_tick"])
                    else None
                ),
                "ready_by_quiet_tick": (
                    delta <= 0
                    if delta is not None
                    else False
                    if deadline is not None and game["end_tick"] >= deadline
                    else None
                ),
                "different_first_unit": (
                    first["unit"] != quiet["unit"] if first and quiet else None
                ),
                "interruptions": interruptions(
                    game.get("losses", []), quiet, baseline, first, orders, end
                ),
            }
        )
    return {"quiet_ready_tick": deadline, "arms": reports}
