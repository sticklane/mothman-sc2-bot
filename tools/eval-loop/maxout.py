"""Run or rescore the Rust macro matrix against an inactive SC2 opponent."""

import argparse
import json
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import maxout_duel
from clips import _streams
from maxout_books import compare
from maxout_review import (
    CAP_PHASES,
    analyze,
    first_supply,
    last_larva,
    later_supply,
    production_readiness,
)
from native_opening import sha256

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from maxout_cases import cases

from data.proto.ability_id import AbilityId

LOOPS_PER_MINUTE = 1344
REPLAY_COMMANDS = {
    "SCmdEvent",
    "SCmdUpdateTargetPointEvent",
    "SCmdUpdateTargetUnitEvent",
}
COMBAT_SCORE_FIELDS = tuple(
    f"m_scoreValue{resource}{change}{category}"
    for resource in ("Minerals", "Vespene")
    for change in ("Lost", "Killed")
    for category in ("Army", "Economy", "Technology")
)


def elapsed(loops):
    if loops is None:
        return "-"
    mins, secs = divmod(round(60 * loops / LOOPS_PER_MINUTE), 60)
    return f"{mins}:{secs:02}"


def capped_interval(span):
    if span is None:
        return "-"
    return f"{span['used']}/{span['cap']} at {span['start']} to {span['end']} ({span['loops']} loops)"


def summarize(report):
    host, cell = report["host"], report["case"]
    review = analyze(host)
    if (host["result"] == "Maxed" and review["first_used_200"] != host["end_tick"]) or (
        host["result"] == "Limit" and review["first_used_200"] is not None
    ):
        raise ValueError("drill did not stop on the first observed max-out")
    last = host["checkpoints"][-1]
    rush = host.get("rush", {})
    return {
        **cell,
        **{
            key: report[key]
            for key in (
                "binary_sha256",
                "map",
                "map_sha256",
                "replay_sha256",
                "replay_path",
            )
        },
        "seed": host["seed"],
        "limit": host["loop_limit"],
        "end_tick": host["end_tick"],
        "result": host["result"],
        "final": last,
        "stats": host["stats"],
        "rush_exit": rush.get("exit"),
        "reference": compare(host, cell["opponent"]),
        "production_readiness": production_readiness(host),
        "first_supply": first_supply(host),
        "last_larva": last_larva(host),
        **review,
    }


def verify_replay(replay, host, guest, pylibs):
    """Corroborate the live no-contact check with the saved SC2 event streams."""
    host_id = host.get("player_id")
    if type(host_id) is not int or host_id not in (1, 2):
        raise ValueError("maxout report has no valid host player ID")
    guest_id = 3 - host_id
    score = host.get("score") or {}
    for key in ("total_damage_dealt", "total_damage_taken"):
        damage = score.get(key)
        if not isinstance(damage, dict) or damage.keys() != {
            "energy",
            "life",
            "shields",
        }:
            raise ValueError("maxout report lacks complete combat score")
        if any(
            type(amount) not in (int, float) or amount != 0
            for amount in damage.values()
        ):
            raise ValueError("combat damage invalidates an unchallenged drill")

    # Local arenas already carry the versioned SC2 decoder used by clips.
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.append(str(pylibs))
    try:
        with _streams(replay) as (archive, header, protocol):
            return verify_replay_streams(
                archive, header, protocol, host, guest, host_id, guest_id
            )
    except ModuleNotFoundError as exc:
        raise ValueError(
            "replay verification requires the local mpyq and s2protocol decoders"
        ) from exc


def verify_replay_streams(archive, header, protocol, host, guest, host_id, guest_id):
    if header.get("m_elapsedGameLoops") != host["end_tick"]:
        raise ValueError("maxout replay duration differs from the host observation")
    details = archive.read_file("replay.details")
    tracker = archive.read_file("replay.tracker.events")
    game = archive.read_file("replay.game.events")
    if not details or not tracker or not game:
        raise ValueError("maxout replay is missing required event streams")
    players = [
        player
        for player in protocol.decode_replay_details(details)["m_playerList"]
        if player["m_observe"] == 0
    ]
    if (
        len(players) != 2
        or players[host_id - 1]["m_race"] != host["race"].encode()
        or (
            guest["requested"] != "Random"
            and players[guest_id - 1]["m_race"] != guest["requested"].encode()
        )
    ):
        raise ValueError("maxout replay participants differ from the reported races")

    users = {}
    owners = {}
    scored = set()
    construction = []
    for event in protocol.decode_replay_tracker_events(tracker):
        kind = event["_event"].rsplit(".", 1)[-1]
        tick = event["_gameloop"]
        if kind in ("SUnitInitEvent", "SUnitDoneEvent") or (
            kind == "SUnitBornEvent" and event.get("m_unitTypeName") == b"Overlord"
        ):
            construction.append(event)
        if kind == "SPlayerSetupEvent":
            player, user = event.get("m_playerId"), event.get("m_userId")
            if (
                player not in (1, 2)
                or type(user) is not int
                or user in users
                or player in users.values()
                or event.get("m_slotId") != player - 1
                or tick != 0
            ):
                raise ValueError("maxout replay has ambiguous player slots")
            users[user] = player
        elif kind in ("SUnitBornEvent", "SUnitInitEvent", "SUnitOwnerChangeEvent"):
            owner = event["m_controlPlayerId"]
            owners[event["m_unitTagIndex"], event["m_unitTagRecycle"]] = owner
            if owner == guest_id and tick > 0:
                raise ValueError(f"idle guest acquired a unit at loop {tick}")
        elif kind == "SUnitDiedEvent":
            owner = owners.pop(
                (event["m_unitTagIndex"], event["m_unitTagRecycle"]), None
            )
            killer = event.get("m_killerPlayerId")
            if owner in (1, 2) and killer == 3 - owner:
                raise ValueError(
                    f"combat death invalidates the maxout replay at loop {tick}"
                )
        elif kind == "SPlayerStatsEvent":
            player = event["m_playerId"]
            if player not in (1, 2):
                continue
            stats = event["m_stats"]
            if any(stats[key] != 0 for key in COMBAT_SCORE_FIELDS):
                raise ValueError(
                    f"combat score invalidates the maxout replay at loop {tick}"
                )
            scored.add(player)
    if set(users.values()) != {1, 2} or scored != {1, 2}:
        raise ValueError("maxout replay lacks participant setup or score evidence")

    observed_host_command = False
    for event in protocol.decode_replay_game_events(game):
        if event["_event"].rsplit(".", 1)[-1] not in REPLAY_COMMANDS:
            continue
        actor = users.get(event["_userid"]["m_userId"])
        if actor != host_id:
            raise ValueError(
                f"non-host unit command in maxout replay at loop {event['_gameloop']}"
            )
        observed_host_command = True
    if not observed_host_command:
        raise ValueError("maxout replay has no decoded host unit command")
    return later_supply(host, construction)


def run_cell(cell, binary, map_path, out, seed, limit, review_only):
    name = cell["id"]
    book = {"play_book": cell["play_book"]} if "play_book" in cell else {}
    replay = out / (name + ".SC2Replay")
    trace = out / (name + ".json")
    if trace.exists():
        report = json.loads(trace.read_bytes())
    else:
        if review_only:
            raise FileNotFoundError(trace)
        report = maxout_duel.run(
            binary,
            map_path,
            seed,
            cell["race"],
            cell["opponent"],
            cell["policy"],
            limit,
            replay,
            **book,
        )
        report["case"] = cell
        with trace.open("x") as file:
            json.dump(report, file, separators=(",", ":"))
    if (
        report["case"] != cell
        or report["map"] != map_path.name
        or report["map_sha256"] != sha256(map_path)
        or report["binary_sha256"] != sha256(binary)
        or Path(report["replay_path"]) != replay
        or report["replay_sha256"] != sha256(replay)
    ):
        raise ValueError(
            f"{name} inputs or replay changed, use a fresh output directory"
        )
    host = report["host"]
    maxout_duel.verify(
        host, report["guest"], seed, cell["race"], cell["opponent"], limit, **book
    )
    if host["opponent_requested"] != cell["opponent"] or any(
        bool(host.get(k)) != cell["policy"].get(k, False)
        for k in maxout_duel.POLICY_FLAGS
    ):
        raise ValueError(f"{name} host launched with an unexpected opponent or policy")
    result = summarize(report)
    result["later_supply"] = verify_replay(
        replay, host, report["guest"], map_path.parent.parent / "pylibs"
    )
    cap = result["supply_at_cap"]
    print(
        name,
        result["result"],
        elapsed(result["end_tick"]),
        "clean" if result["clean"] else "failed",
        f"capped {cap['total_loops']} loops, first {capped_interval(cap['first'])}",
        flush=True,
    )
    return result


def placement_report(rows):
    groups = {"Earlier order": [], "Shorter walk needed": [], "Late even with no walk": []}
    for row in rows:
        for span in row["later_supply"]:
            if (t := span.get("placement_timing")) is None:
                continue
            if t["zero_walk_shortfall"]:
                group = "Late even with no walk"
            elif t["walk_reduction"]:
                group = "Shorter walk needed"
            else:
                group = "Earlier order"
            groups[group].append((row["id"], span))
    if not any(groups.values()):
        return []
    lines = [
        "",
        "## Would a faster builder prevent the block?",
        "",
        (
            "Each row shows the longest block in that group. Times are game loops. "
            "Start at the earliest order that preserves every recorded payment and hold. "
            "The walk includes all time from order to foundation. A dash means even an "
            "immediate foundation would be late. These estimates assume unchanged demand, "
            "income and construction time. Verify the worker and route in the replay."
        ),
        "",
        "| What would be needed | Blocks | Replay | Cap | Order possible | Foundation due | Actual walk | Walk budget | Still late with no walk |",
        "|---|---:|---|---:|---:|---:|---:|---:|---:|",
    ]
    for label, blocks in groups.items():
        if blocks:
            name, span = max(blocks, key=lambda item: item[1]["loops"])
            t = span["placement_timing"]
            cells = [label, len(blocks), f"[{name}]({name}.SC2Replay)", span["cap"],
                     t["affordable_order"], t["latest_foundation"], t["observed_walk"],
                     t["walk_budget"], t["zero_walk_shortfall"]]
            lines.append("| " + " | ".join("-" if v is None else str(v) for v in cells) + " |")
    return lines


def markdown(rows):
    maxed = sum(r["result"] == "Maxed" for r in rows)
    named_books = any("play_book" in row for row in rows)
    book_header = " Macro book |" if named_books else ""
    book_alignment = "---|" if named_books else ""
    clean = sum(r["clean"] for r in rows)
    lines = [
        "# Unchallenged Rust openings",
        "",
        f"{clean} of {len(rows)} reached 200/200 without a supply block. {maxed} of {len(rows)} reached 200 used supply with 200 capacity. Map {rows[0]['map']}, seed {rows[0]['seed']}, time limit {elapsed(rows[0]['limit'])}.",
        "",
        "The opposing client issues zero commands. X and XR use their release flags with each race pinned. Waves stage on the home side. Times are game minutes and seconds rounded to the nearest second. Used supply includes queued units.",
        "",
        "Select a case for the replay. A clean case reaches 200/200 and spends zero observed loops at or above the current capacity below 200. The first capped interval and total capped time are shown in game loops. The 199 column counts time at 199/200. Bank is peak minerals. The flat column shows the longest unchanged supply interval with at least 400 minerals.",
        "",
        "Half free counts game loops at 199/200 with half a supply point free in the opening ledger. Older traces can have unknown time at 199/200.",
        "",
        f"| Case |{book_header} 60 | 100 | 160 | Cap 200 | Used 200 | End | Clean | Time capped (loops) | First capped interval | 199 | Half free (loops) | Bank | Flat | Errors |",
        f"|---|{book_alignment}---:|---:|---:|---:|---:|---:|---|---:|---|---:|---:|---:|---:|---:|",
    ]
    for row in rows:
        milestones = {m["supply"]: elapsed(m["tick"]) for m in row["supply_milestones"]}
        flat = row["longest_banked_flat_supply"]
        stats = row["stats"]
        errors = sum(stats["rejected"].values()) + sum(stats["delayed_errors"].values())
        supply = row["last_slot_supply"]
        half = supply["half_free_loops"]
        unknown = supply["unknown_loops"]
        half_cell = f"{unknown} unknown" if half is None else str(half)
        if half is not None and unknown:
            half_cell += f" (+{unknown} unknown)"
        line = [
            f"[{row['id']}]({row['id']}.SC2Replay)",
            *([row.get("play_book", "-")] if named_books else []),
            milestones[60],
            milestones[100],
            milestones[160],
            elapsed(row["first_cap_200"]),
            milestones[200],
            f"{row['final']['used']}/{row['final']['cap']}",
            "pass" if row["clean"] else "fail",
            f"{elapsed(row['supply_at_cap']['total_loops'])} ({row['supply_at_cap']['total_loops']})",
            capped_interval(row["supply_at_cap"]["first"]),
            elapsed(row["last_slot_wait"]["total_loops"]),
            half_cell,
            str(row["largest_bank"]["minerals"]),
            f"{elapsed(flat['loops'])} at {flat['used']}" if flat else "-",
            str(errors),
        ]
        lines.append("| " + " | ".join(line) + " |")
    lines += [
        "",
        "## Supply blocks before and after the first capacity increase",
        "",
        "Seconds per game. Opening covers the starting cap until capacity first rises. Later covers the rest of the build. Ready is the portion with minerals and a free producer for a worker below target or a basic army unit. Other spending commitments can still prevent the purchase. Both periods count toward the zero-block check.",
        "",
        "| Case | " + " | ".join(label for _, label in CAP_PHASES) + " |",
        "|---|---:|---:|---:|---:|",
    ]
    for row in rows:
        ready = row["production_readiness"]
        cells = [f"{ready[key] * 60 / LOOPS_PER_MINUTE:.2f}" for key, _ in CAP_PHASES]
        lines.append(f"| [{row['id']}]({row['id']}.json) | " + " | ".join(cells) + " |")
    if any(row.get("first_supply") for row in rows):
        lines += [
            "",
            "## First supply order and worker timing",
            "",
            "Times are game loops. Order shows used supply at the accepted command. Delivery is the first observed capacity increase. The deadline holds demand and delivery time fixed and asks when the order would have had to start to prevent the opening block. A negative deadline precedes the game. The bank is gross minerals at that deadline. A dash means no opening block or no bank observation. An ambiguous first delivery is marked unknown.",
            "",
            (
                "First ready shows the first capped loop with a funded, open worker or army slot. "
                "Its deadline and bank use that loop instead of the first full supply bar. "
                "These are opportunities before reservations. A dash means no such opening opportunity. "
                "All time at cap still counts."
            ),
            "",
            "| Case | First four worker orders | Order | Delivery | First block | Deadline | Bank | First ready | Ready deadline | Bank |",
            "|---|---|---|---:|---:|---:|---:|---|---:|---:|",
        ]
        for row in rows:
            label = f"[{row['id']}]({row['id']}.json)"
            first = row.get("first_supply")
            if first is None:
                lines.append(f"| {label} | unknown | - | - | - | - | - | unknown | - | - |")
                continue
            workers = ", ".join(map(str, first["worker_ticks"])) or "-"
            order = f"{first['used_at_order']} at {first['order_tick']}"
            fields = ("delivery_tick", "first_block_tick", "deadline", "minerals_at_deadline")
            cells = ["-" if first[k] is None else str(first[k]) for k in fields]
            if ready := first.get("first_ready"):
                slots = " + ".join(k for k in ("worker", "army") if ready[k])
                cells.append(f"{slots} at {ready['tick']}")
                cells.extend("-" if ready[k] is None else str(ready[k]) for k in ("deadline", "minerals_at_deadline"))
            else:
                cells.extend(["-" if "first_ready" in first else "unknown", "-", "-"])
            lines.append(f"| {label} | {workers} | {order} | " + " | ".join(cells) + " |")
    books = [r for r in rows if (r.get("first_supply") or {}).get("book")]
    if books:
        openings = [r["first_supply"] for r in books]
        handoffs = sum(o["book"]["forecast_on_delivery"] for o in openings)
        deadlines = [
            o for o in openings
            if o["deadline"] is not None and o["book"]["due"] is not None
        ]
        early = sum(o["deadline"] < o["book"]["due"] for o in deadlines)
        lines += [
            "",
            "## Opening supply decisions",
            "",
            (
                f"In {handoffs} of {len(books)} traced openings, the first provider lock ended "
                "on delivery. Later build milestones can still govern purchases."
                + (
                    f" In {early} of {len(deadlines)} opening blocks with a known trigger and "
                    "deadline, avoiding the cap at the recorded production pace would have "
                    "required an order before the build called for it."
                    if deadlines else ""
                )
            ),
            "",
            (
                "Trigger shows supply used and the first loop the opening supply condition held. "
                "The first wait ends when gross funds and a producer are available together. "
                "Order delay runs from then to acceptance. Both waits use game loops. "
                "Other purchases and placement can still delay dispatch. "
                "Forecast is the first loop the opening released control. A dash means unobserved."
            ),
            "",
            "| Case | Trigger | Wait for funds or slot | Order delay | Intervening orders | Forecast | At delivery |",
            "|---|---|---:|---:|---|---:|---|",
        ]
        for row in books:
            book = row["first_supply"]["book"]
            due = "-" if book["due"] is None else f"{book['used_when_due']} at {book['due']}"
            orders = []
            for order in book["intervening_orders"]:
                try:
                    name = AbilityId(order["ability"]).name
                except ValueError:
                    name = str(order["ability"])
                orders.append(f"{name} at {order['tick']}")
            cells = [
                book["wait_for_funding_or_slot"], book["order_delay"],
                ", ".join(orders) or "-", book["forecast"],
            ]
            matched = "yes" if book["forecast_on_delivery"] else "no"
            values = " | ".join("-" if c is None else str(c) for c in cells)
            lines.append(f"| {row['id']} | {due} | {values} | {matched} |")
    blocked = [r for r in rows if r.get("later_supply")]
    if blocked:
        spans = [s for r in blocked for s in r["later_supply"]]
        priced = [s for s in spans if "funding" in s]
        if priced:
            cash = sum(s["bank"] >= s["funding"]["cost"] for s in priced)
            funded = sum(s["funding"]["margin"] >= 0 for s in priced)
            swaps = sum("defer_site" in s["funding"] for s in priced)
            lines += [
                "",
                "## Could supply have started sooner?",
                "",
                (
                    f"Of {len(spans)} later blocks, {len(priced)} had an identifiable "
                    f"provider cost and deadline. {cash} had enough cash at the deadline. "
                    f"{funded} could still pay every recorded order and hold. "
                    f"Delaying one extra production building would raise that count "
                    f"to {funded + swaps}. These windows can overlap. Verify "
                    "builder availability and displaced training orders in paired drills."
                ),
            ]
            partial = [s for s in priced if "partial_order" in s["funding"]]
            if partial:
                loops = sum(s["order"] - s["funding"]["partial_order"] for s in partial)
                lines += [
                    "",
                    (
                        f"In {len(partial)} missed windows, the ledger could pay for supply "
                        f"partway through the wait. These advances total {loops} "
                        "loops at the recorded income and travel times. Test each separately. "
                        "Earlier deliveries can create new spending."
                    ),
                ]
            measured = [s for s in priced if "forecast_margin" in s]
            if measured:
                optimistic = sum(
                    s["forecast_margin"] >= 0 > s["funding"]["margin"] for s in measured
                )
                cautious = sum(
                    s["forecast_margin"] < 0 <= s["funding"]["margin"] for s in measured
                )
                lines += [
                    "",
                    (
                        f"Across {len(measured)} deadlines, projecting income at the starting "
                        f"rate would approve {optimistic} purchases that ran short and reject "
                        f"{cautious} that the recorded cash flow covered. This comparison "
                        "keeps later purchases and holds fixed until the original order. "
                        "An earlier delivery can also enable new spending."
                    ),
                ]
            cycles = [s["cycle_balance"] for s in priced if s.get("cycle_balance")]
            if cycles:
                feasible = sum(c["recorded_min"] >= 0 for c in cycles)
                missed = sum(c["projected_min"] < 0 <= c["recorded_min"] for c in cycles)
                short = sum(c["recorded_min"] < 0 <= c["projected_min"] for c in cycles)
                lines += [
                    "",
                    (
                        f"During the first worker cycle after {len(cycles)} proposed dispatches, "
                        f"{feasible} could cover all recorded bills and holds. Flat projected "
                        f"income missed {missed} of these and admitted {short} that ran short. "
                        "The window starts at the deadline and counts the provider once, even "
                        "if its original order falls inside the cycle."
                    ),
                ]
        lines += placement_report(blocked)
        lines += [
            "",
            "## Longest supply block after the opening",
            "",
            (
                "Times are game loops. The replay identifies the structure or Overlord that "
                "lifted the cap. The estimated deadline moves its accepted order earlier by "
                "the length of the block, holding demand and delivery time fixed. The bank "
                "shows gross minerals at that deadline. A drop in used supply can also "
                "end a block without a delivery. Missing or ambiguous evidence and "
                "Overlord foundations are shown as a dash. Margin is the lowest "
                "mineral balance after moving the provider to its deadline, paying "
                "accepted orders and retaining recorded holds. Defer site gives the "
                "order tick of an extra Barracks or Gateway that could cover a "
                "shortfall by waiting until the original provider order. Partial order "
                "gives the earliest affordable tick after a missed deadline "
                "with every other order and hold intact. These "
                "estimates hold mining and travel fixed. See later_supply in "
                "matrix.json for every interval."
            ),
            "",
            "| Case | Cap | Start | Loops | Source | Order | Foundation | Complete | Deadline | Bank | Margin | Defer site | Partial order |",
            "|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
        for row in blocked:
            span = max(row["later_supply"], key=lambda s: s["loops"])
            span = {**span, **span.get("funding", {})}
            if "supply_freed" in span:
                span = dict(span, source=f"{span['supply_freed']} supply freed")
            keys = (
                "cap", "start", "loops", "source", "order", "foundation",
                "completed", "deadline", "bank", "margin", "defer_site", "partial_order",
            )
            cells = [str(span[k]) if span.get(k) is not None else "-" for k in keys]
            lines.append(f"| [{row['id']}]({row['id']}.SC2Replay) | " + " | ".join(cells) + " |")
    openings = [
        (r, r["reference"]["opening"]) for r in rows
        if (r.get("reference") or {}).get("opening")
    ]
    if openings:
        lines += [
            "",
            "## Build orders through 50 supply",
            "",
            (
                "Each standard opening uses the reference for its matchup. Compare the observed "
                "supply when the requested count was ordered with the explicit supply trigger. "
                "The window includes 50 and closes permanently above 50. Missing means the "
                "order was absent by then. Unknown includes unfinished observations. "
                "An explicit trigger is an earliest start. A later purchase can be appropriate. "
                "This measures accepted orders only. Check prerequisites, parallel steps "
                "and placement before diagnosing a mistake. Rush starts have separate goals."
            ),
            "",
            "| Trace | Reference | On trigger | Early | Late | Missing | Unknown | First difference |",
            "|---|---|---:|---:|---:|---:|---:|---|",
        ]
        for row, opening in openings:
            steps = opening["steps"]
            counts = Counter(s["status"] for s in steps)
            cells = [str(counts[k]) for k in ("on-trigger", "early", "late", "missing", "censored")]
            first = next((s for s in steps if s["status"] not in ("on-trigger", "censored")), None)
            note = "-"
            if first:
                actual = first["used_at_order"] if first["used_at_order"] is not None else "missing"
                note = f"{first['target']} #{first['reference_count']} due at {first['threshold']:g}, observed {actual}"
            lines.append(
                f"| [{row['id']}]({row['id']}.json) | {row['reference']['reference_book']} | "
                + " | ".join(cells) + f" | {note} |"
            )
    lines += [
        "",
        "## First waits and reference differences",
        "",
        "The first wait lasts at least five seconds. Worker and army waits are opportunities to inspect. Other obligations can prevent a purchase. Reference steps compare the order of accepted commands with a matchup book. A step seen elsewhere may have been ordered earlier. "
        + (
            "The first table lists which book controls each opening."
            if named_books
            else "These books do not control the bot."
        ),
        "",
        "Opening idle shows the longest wait with the worker goal met, a free worker slot, at least 400 minerals and basic army production still locked. The goal is the planner's own count, which can exclude workers inside gas structures.",
        "",
        "One slot counts time below 200 capacity with exactly one supply free, at least 150 minerals, a ready but idle basic producer or Larva, and no new army order. Two-supply units cannot fit. This does not establish which unit the bot wanted.",
        "",
        "Ready at cap counts an idle producer with enough minerals for a basic army order or a worker below target. Room without Larva counts funded Zerg waits with supply free and zero observed Larva. Actual spending priorities can still prevent the order.",
        "",
        "| Trace | First wait | Opening idle | One slot | Ready at cap | Room without Larva | Rush exit | First out-of-sequence reference step |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for row in rows:
        wait = row["first_meaningful_wait"]
        gap = (row["reference"] or {}).get("first_unmatched_reached_step")
        exit_kind = next(iter(row["rush_exit"] or {}), "-")
        idle = row["opening_idle_at_goal"]
        idle_time = (
            f"{elapsed(idle['loops'])} at {idle['worker_goal']} workers, {idle['peak_minerals']} minerals"
            if idle
            else "-"
        )
        desc = (
            f"{elapsed(wait['start'])} {wait['kind'].replace('_', ' ')} for {elapsed(wait['loops'])}"
            if wait
            else "-"
        )
        ref = f"{gap['target']} ({gap['status'].replace('_', ' ')})" if gap else "-"
        ready = row["production_readiness"]
        larva = (
            elapsed(ready["room_no_larva_loops"]) if row["race"] == "Zerg" else "n/a"
        )
        lines.append(
            f"| [{row['id']}]({row['id']}.json) | {desc} | {idle_time} | {elapsed(row['one_slot_army_wait']['total_loops'])} | "
            f"{elapsed(ready['cap_ready_loops'])} | {larva} | {exit_kind} | {ref} |"
        )
    zerg = [r for r in rows if r["race"] == "Zerg"]
    if zerg:
        lines += [
            "",
            "## Last Larva before a supply block",
            "",
            (
                "After the first supply increase, we check Drone, Zergling and Roach orders that spend the last Larva with at least 100 minerals available. "
                "A window means an Overlord ordered then could arrive by a later block, and waiting for the next observed Larva would miss it. "
                "This estimate holds production fixed and uses the first Overlord's delivery time. Times are game loops. Missing evidence is shown as n/a."
            ),
            "",
            "| Case | Checked | Windows | First choice | Next Larva | Block starts |",
            "|---|---:|---:|---|---:|---:|",
        ]
        for row in zerg:
            label = f"[{row['id']}]({row['id']}.json)"
            result = row.get("last_larva")
            if result is None:
                lines.append(f"| {label} | n/a | n/a | - | - | - |")
                continue
            windows = result["windows"]
            detail = "- | - | -"
            if windows:
                first = windows[0]
                detail = f"{first['unit']} at {first['tick']} | {first['next_larva']} | {first['cap_tick']}"
            lines.append(
                f"| {label} | {result['checked']} | {len(windows)} | {detail} |"
            )
    lines.extend(["", "## Order errors", ""])
    errors = [
        f"* [{r['id']}]({r['id']}.json) recorded {count} {kind}{'s' if count != 1 else ''} for {key}."
        for r in rows
        for field, kind in [
            ("rejected", "immediate rejection"),
            ("delayed_errors", "deferred error"),
        ]
        for key, count in r["stats"][field].items()
    ]
    lines.extend(errors or ["SC2 reported no immediate or deferred errors."])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("ladder", type=Path)
    parser.add_argument("map", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument("--minutes", type=int, default=20)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument(
        "--case",
        action="append",
        help="repeat to select specific IDs such as T-v-Z or XR-P-v-T",
    )
    parser.add_argument(
        "--macro-books",
        action="store_true",
        help="run the nine standard matchup books with fixed and pinned Random profiles",
    )
    parser.add_argument(
        "--review-only", action="store_true", help="require saved games"
    )
    parser.add_argument(
        "--report-only",
        action="store_true",
        help="allow blocked cases to exit successfully if every case reaches 200/200",
    )
    args = parser.parse_args()
    if args.jobs < 1 or args.minutes < 1:
        parser.error("minutes and jobs must be positive")
    matrix = cases(args.ladder)
    if args.macro_books:
        try:
            matrix = [
                {
                    **cell,
                    "play_book": maxout_duel.macro_book(cell["race"], cell["opponent"]),
                }
                for cell in matrix
                if cell["profile"] in ("P", "T", "Z", "X")
            ]
        except ValueError as exc:
            parser.error(str(exc))
    if args.case:
        matrix = [c for c in matrix if c["id"] in args.case]
        if len(matrix) != len(args.case):
            parser.error("unknown or duplicate case")
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)

    def run(cell):
        return run_cell(
            cell,
            args.binary,
            args.map,
            out,
            args.seed,
            args.minutes * LOOPS_PER_MINUTE,
            args.review_only,
        )

    with ThreadPoolExecutor(args.jobs) as pool:
        rows = list(pool.map(run, matrix))
    label = "selection" if args.case else "matrix"
    (out / f"{label}.json").write_text(json.dumps(rows, indent=2) + "\n")
    (out / f"{label}.md").write_text(markdown(rows))
    if args.report_only:
        return int(any(r["result"] != "Maxed" for r in rows))
    return int(any(not r["clean"] for r in rows))


if __name__ == "__main__":
    raise SystemExit(main())
