"""Inspect group commands and losses in a two-player SC2 replay window.

Use tracker unit names, for example --unit Zergling. All loops are inclusive.
Only report orders with a known selection on the command loop. A prior order
does not establish execution, continued pursuit, or cause of death.
"""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

from clips import RENDERER_BUILD, _streams
from production_commands import describe, read_tracker, selected_orders


def inspect(events, user, ours, theirs, build, unit, start, end, elapsed):
    if not 0 <= start <= end <= elapsed:
        raise ValueError(f"Window outside replay 0..{elapsed}")

    orders = []
    latest = {}
    peak = Counter()
    for tick, selected, event in selected_orders(events, user, []):
        if tick > end:
            break
        if tick < start:
            continue
        members = sorted(
            tag
            for tag in selected
            if tag not in ours.illusions
            and ours.unit_at(tag, tick) == (ours.side, unit)
        )
        if not members:
            continue
        ability = event.get("m_abil")
        code = (
            f"{ability['m_abilLink']}:{ability['m_abilCmdIndex']}"
            if ability
            else "Smart"
        )
        # The same link can mean something else on a different patch.
        action, destination = describe(event)
        if build != RENDERER_BUILD:
            action = code
        data = event["m_data"]
        target = data.get("TargetUnit", {}).get("m_tag")
        owner, kind = ours.unit_at(target, tick)
        mode = "unit" if target else "point" if "TargetPoint" in data else "other"
        key = f"{action} {mode}"
        peak[key] = max(peak[key], len(members))
        row = {
            "loop": tick,
            "action": action,
            "ability": code,
            "mode": mode,
            "target": destination,
            "target_tag": target,
            "target_player": owner,
            "target_type": kind,
            "count": len(members),
            "selected": len(selected),
            "tags": members,
        }
        for tag in members:
            latest[tag] = len(orders)
        orders.append(row)

    def casualties(facts):
        # Exclude morphs, friendly fire and cleanup events without enemy credit.
        for tag, tick in facts.enemy_kills.items():
            if start <= tick <= end and tag not in facts.illusions:
                yield tag, tick, facts.unit_at(tag, tick - 1)[1]

    losses = Counter()
    prior = Counter()
    deaths = []
    for tag, tick, name in casualties(ours):
        losses[name] += 1
        if name != unit:
            continue
        # A morph or ownership change can invalidate an old command.
        index = latest.get(tag)
        if index is not None:
            order = orders[index]
            if order["loop"] >= tick or any(
                order["loop"] < t < tick for t, _, _ in ours.history[tag]
            ):
                index = None
        age = None
        key = "unknown"
        if index is not None:
            age = tick - order["loop"]
            key = f"{order['action']} {order['mode']}"
        prior[key] += 1
        deaths.append(
            {"loop": tick, "tag": tag, "prior_order": index, "age_loops": age}
        )
    return {
        "start": start,
        "end": end,
        "player": ours.side,
        "unit": unit,
        "base_build": build,
        "losses": losses,
        "kills": Counter(k for _, _, k in casualties(theirs)),
        "peak_group": peak,
        "losses_by_prior_order": prior,
        "deaths": sorted(deaths, key=lambda d: (d["loop"], d["tag"])),
        "orders": orders,
    }


def review(path, player, unit, start=0, end=None):
    with _streams(path) as (archive, header, protocol):
        tracker = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        user, ours = read_tracker(tracker, player, protocol.unit_tag)
        _, theirs = read_tracker(tracker, 3 - player, protocol.unit_tag)
        events = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        elapsed = header["m_elapsedGameLoops"]
        report = inspect(
            events,
            user,
            ours,
            theirs,
            header["m_version"]["m_baseBuild"],
            unit,
            start,
            elapsed if end is None else end,
            elapsed,
        )
    report.update(
        replay=str(path), sha256=hashlib.sha256(path.read_bytes()).hexdigest()
    )
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("replay", type=Path, nargs="+")
    parser.add_argument("--player", type=int, choices=[1, 2], default=1)
    parser.add_argument("--unit", required=True)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--end", type=int)
    args = parser.parse_args()
    for path in args.replay:
        print(
            json.dumps(review(path, args.player, args.unit, args.start, args.end)),
            flush=True,
        )


if __name__ == "__main__":
    main()
