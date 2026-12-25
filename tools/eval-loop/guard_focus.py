"""Compare Rust Hold targeting on recorded SC2 duel observations."""

import argparse
import json
import subprocess
from collections import Counter, defaultdict
from math import ceil, dist
from pathlib import Path

from drill_orders import observation, plan
from native_opening import sha256


def attacks(commands, roster):
    """Count one assignment per actor, target and loop, regardless of batching."""
    return {
        (tick, tag, target)
        for tick, ability, code, tags, target, *_ in commands
        if code == 1 and ability in (23, 3674) and isinstance(target, int) and target
        for tag in tags
        if tag in roster
    }


def starting_roster(row, units, names):
    """The first post-override snapshot may already be missing casualties."""
    from drill_comparison import unit

    start = row["fight_snapshots"]["start"]
    snapshot = {u["tag"] for u in start["p1"]}
    roster = set(row.get("p1_start_tags", snapshot))
    count = row["p1_start_cnt"]
    if (
        "p1_start_tags" not in row
        and len(snapshot) < count
        and start["loop"] > row["start_loop"]
    ):
        # For older captures only, require a unique release roster with
        # precisely the recorded type counts. Never guess among extra actors.
        expected = Counter()
        for name, n in row["p1_start_types"].items():
            expected[unit(name)] += n
        candidates = {
            u.tag: unit(names[u.unit_type])
            for u in units
            if u.alliance == 1
            and u.unit_type in names
            and unit(names[u.unit_type]) in expected
        }
        if snapshot <= candidates.keys() and Counter(candidates.values()) == expected:
            roster = set(candidates)
    if not roster or len(roster) != count:
        raise ValueError("missing starting group")
    return roster


def load_capture(path, step):
    from s2clientprotocol import sc2api_pb2 as sc

    (row,) = json.loads(path.read_bytes())["scenarios"]
    root = path.parent / "replays"
    (replay,) = root.glob("*.SC2Replay")
    inputs = (root / row["duel_inputs"]).resolve()
    if inputs.parent != root.resolve():
        raise ValueError("unexpected capture directory")
    (game,) = plan(inputs, None, row["race"], step, row["end_loop"])["games"]
    wire = Path(game["path"])
    if (
        "proxy_macro" not in game
        or game["side"] != 1
        or game["name"] != row["id"]
        or game["start"] != row["start_loop"]
        or wire.name != sha256(replay) + "-1"
    ):
        raise ValueError("capture does not match duel")
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    kinds = {u.unit_id for u in catalog.units}
    if not kinds:
        raise ValueError("missing unit data, recapture the duel")
    names = {u.unit_id: u.name for u in catalog.units}
    frames = {}
    for tick in game["ticks"]:
        if tick < game["start"]:
            continue
        units = observation(game, tick).observation.raw_data.units
        if tick == game["start"]:
            roster = starting_roster(row, units, names)
        group = {u.tag: u for u in units if u.alliance == 1 and u.tag in roster}
        if tick == game["start"] and group.keys() != roster:
            raise ValueError("starting tags differ from player observation")
        if any(u.unit_type not in kinds for u in group.values()):
            raise ValueError("missing unit type")
        frames[tick] = group
    return wire, frames, attacks(row["p1_command_log"], roster)


def replay_actions(binary, wire, frames, *, proposals=None):
    stream = "".join(
        json.dumps({"tick": t, "tags": sorted(group)}) + "\n"
        for t, group in frames.items()
    )
    output = subprocess.run(
        [binary.resolve(), wire],
        input=stream,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    assignments = set()
    moves = set()
    for tick, line in zip(frames, output.stdout.splitlines(), strict=True):
        commands = json.loads(line)
        if proposals is not None:
            proposals[tick] = commands
        for cmd in commands:
            if not set(cmd["units"]) <= frames[tick].keys():
                raise ValueError("order outside starting group")
            if cmd["ability"] in (23, 3674) and cmd["target"]:
                assignments.update((tick, tag, cmd["target"]) for tag in cmd["units"])
            elif cmd["ability"] == 16 and not cmd.get("queued"):
                point = round(cmd["x"], 2), round(cmd["y"], 2)
                moves.update((tick, tag, point) for tag in cmd["units"])
    return assignments, moves


def replay_orders(binary, wire, frames):
    return replay_actions(binary, wire, frames)[0]


def prior_order(unit, target):
    """Classify the active order only. A queued move is not a current move."""
    if not unit.orders:
        return "idle"
    active = unit.orders[0]
    if active.ability_id in (23, 3674):
        if active.target_unit_tag:
            return (
                "same target" if active.target_unit_tag == target else "switch target"
            )
        if active.HasField("target_world_space_pos"):
            return "attack move"
    return "move" if active.ability_id == 16 else "other"


def queued_move(unit, following):
    """Is the original queued move still present or active at the next update?"""
    if len(unit.orders) < 2 or unit.orders[1].ability_id != 16:
        return "none"
    move = unit.orders[1]
    if not move.HasField("target_world_space_pos"):
        return "none"
    if following is None or following.unit_type != unit.unit_type:
        return "incomplete"
    for i, order in enumerate(following.orders):
        if (
            order.ability_id == 16
            and order.HasField("target_world_space_pos")
            and order.target_world_space_pos == move.target_world_space_pos
        ):
            return "queued" if i else "active"
    # The move could have completed, been replaced or been cancelled.
    return "absent"


def follow(frames, item, step):
    """Watch three contiguous updates of the original actor.

    A cooldown increase is a firing signal. It cannot establish which
    enemy was hit or whether withholding the order would have helped.
    """
    tick, tag, target = item
    unit = frames[tick][tag]
    last = unit.weapon_cooldown
    result = {
        "prior": prior_order(unit, target),
        "reloading": last > 0,
        "queued": len(unit.orders) > 1,
        "next_move": queued_move(unit, frames.get(tick + step, {}).get(tag)),
        "evidence": "no reset",
    }
    for dt in range(step, 4 * step, step):
        following = frames.get(tick + dt, {}).get(tag)
        if following is None or following.unit_type != unit.unit_type:
            result["evidence"] = "incomplete"
            break
        if following.weapon_cooldown > last:
            result["evidence"] = "cooldown rose"
            result["after_loops"] = dt
            break
        last = following.weapon_cooldown
    return result


def transitions(frames, actual, base, trial, step):
    """Count recorded assignments only. Do not score unexecuted trial orders."""
    if step <= 0:
        raise ValueError("positive observation interval required")
    counts = Counter()
    for item in base & actual:
        tick, tag, _ = item
        if tag not in frames.get(tick, {}):
            raise ValueError("attack actor missing from capture")
        obs = follow(frames, item, step)
        counts[
            frames[tick][tag].unit_type,
            item not in trial,
            obs["prior"],
            obs["reloading"],
            obs["queued"],
            obs["next_move"],
            obs["evidence"],
        ] += 1
    return [
        {
            "unit_type": kind,
            "removed": removed,
            "prior": prior,
            "reloading": reload,
            "queued": queued,
            "next_move": move,
            "evidence": signal,
            "assignments": count,
        }
        for (kind, removed, prior, reload, queued, move, signal), count in sorted(
            counts.items()
        )
    ]


def move_history(commands):
    """Accepted move points still consistent with the recorded command log."""
    active = defaultdict(list)
    for tick, ability, code, tags, point, *flags in sorted(
        commands, key=lambda r: r[0]
    ):
        if code != 1:
            continue
        for tag in tags:
            # A missing queue flag does not establish primary or appended intent.
            active[tag].append((tick, ability, point, flags[0] if flags else None))
    return active


def move_source(history, tick, point):
    # Arena rounds logged targets to two decimal places. Match the same
    # representation, stopping at the most recent accepted replacement.
    xy = [round(point.x, 2), round(point.y, 2)]
    for at, ability, dest, appended in reversed(history):
        if at >= tick:
            continue
        if appended is None:
            return "unknown"
        if ability == 16 and xy == dest:
            return "append" if appended else "primary"
        if not appended:
            break
    return "no match"


def move_events(frames, commands, base, trial, step):
    """Trace same-target reissues that differ on an observed follow-up move.

    Both controllers see the same pre-command state. Report the actual command
    and subsequent observations only, including where neither controller won
    dispatch. A second order in SC2 need not be an explicit queued command.
    """
    if step <= 0:
        raise ValueError("positive observation interval required")
    history = move_history(commands)
    events = []
    for tick, tag, target in sorted(base ^ trial):
        unit = frames[tick][tag]
        item = tick, tag, target
        if prior_order(unit, target) != "same target":
            continue
        obs = follow(frames, item, step)
        if obs["next_move"] == "none":
            continue
        dest = unit.orders[1].target_world_space_pos
        start = (unit.pos.x, unit.pos.y)
        offset = dist(start, (dest.x, dest.y))
        issued = [
            (ability, point, append)
            for at, ability, point, append in history[tag]
            if at == tick
        ]
        reissued = any(
            ability in (23, 3674) and point == target and append is False
            for ability, point, append in issued
        )
        event = {
            "loop": tick,
            "actor": tag,
            "target": target,
            "kind": unit.unit_type,
            "removed": item in base,
            "dispatch": "reissued" if reissued else "other" if issued else "none",
            "move_source": move_source(history[tag], tick, dest),
            "distance": offset,
            "within_diameter": offset <= 2 * unit.radius,
            **obs,
        }
        # Use a fixed horizon for displacement even if a weapon fires earlier.
        for dt in range(step, 4 * step, step):
            later = frames.get(tick + dt, {}).get(tag)
            if later is None or later.unit_type != unit.unit_type:
                break
        else:
            end = (later.pos.x, later.pos.y)
            event.update(
                displacement=dist(start, end),
                progress=offset - dist(end, (dest.x, dest.y)),
                health_change=later.health + later.shield - unit.health - unit.shield,
            )
        events.append(event)
    return events


def reload_events(frames, commands, before, after, step):
    """Observe the first proposed new reload step for each actor in a fight.

    Use a common horizon relative to the starting weapon cooldown, even if
    the move was never dispatched. An increase can lag a shot by one sample.
    """
    if step <= 0:
        raise ValueError("positive observation interval required")
    accepted = {
        (at, tag, tuple(point))
        for at, ability, code, tags, point, *flags in commands
        if code == 1 and ability == 16 and flags == [False] and isinstance(point, list)
        for tag in tags
    }
    events = []
    seen = set()
    for tick, tag, point in sorted(after - before):
        unit = frames[tick][tag]
        if tag in seen or unit.weapon_cooldown <= 0:
            continue
        seen.add(tag)
        ready = ceil(unit.weapon_cooldown / step) * step
        event = {
            "loop": tick,
            "actor": tag,
            "kind": unit.unit_type,
            "destination": point,
            "accepted": (tick, tag, point) in accepted,
            "ready_after": ready,
            "evidence": "incomplete",
        }
        last = unit.weapon_cooldown
        for dt in range(step, ready + 4 * step, step):
            u = frames.get(tick + dt, {}).get(tag)
            if u is None or u.unit_type != unit.unit_type:
                break
            if dt == ready:
                event["displacement"] = dist(
                    (unit.pos.x, unit.pos.y), (u.pos.x, u.pos.y)
                )
                event["health_change"] = u.health + u.shield - unit.health - unit.shield
            if u.weapon_cooldown > last and "reset_after" not in event:
                event["reset_after"] = dt
                event["evidence"] = "cooldown rose"
            if dt >= ready and "reset_after" in event:
                break
            last = u.weapon_cooldown
        else:
            event["evidence"] = "no reset"
        events.append(event)
    return events


def proposal_changes(before, after):
    """Compare complete ordered batches, including point orders and queues."""
    if before.keys() != after.keys():
        raise ValueError("inconsistent observation loops")
    changed = sorted(tick for tick in before if before[tick] != after[tick])
    return {
        "changed_frames": len(changed),
        "first_loop": changed[0] if changed else None,
    }


def compare(frames, actual, base, trial):
    def describe(item):
        tick, tag, target = item
        unit = frames[tick][tag]
        return {
            "loop": tick,
            "actor": tag,
            "kind": unit.unit_type,
            "target": target,
            "cooldown": unit.weapon_cooldown,
            "current_target": unit.orders[0].target_unit_tag if unit.orders else None,
        }

    changes = sorted(base ^ trial)
    first = changes[0][0] if changes else None
    return {
        "frames": len(frames),
        "actual": len(actual),
        "reproduced": len(base & actual),
        "unrecorded": len(base - actual),
        "removed": len(base - trial),
        "added": len(trial - base),
        "first_change": [
            dict(describe(item), added=item in trial, recorded=item in actual)
            for item in changes
            if item[0] == first
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("arenas", type=Path, nargs="+")
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    for path in args.arenas:
        wire, frames, actual = load_capture(path, args.step)
        (row,) = json.loads(path.read_bytes())["scenarios"]
        original, candidate = {}, {}
        base, before = replay_actions(args.before, wire, frames, proposals=original)
        trial, after = replay_actions(args.after, wire, frames, proposals=candidate)
        print(
            json.dumps(
                {
                    "arena": str(path),
                    "proposals": proposal_changes(original, candidate),
                    **compare(frames, actual, base, trial),
                    "transitions": transitions(frames, actual, base, trial, args.step),
                    "reload_events": reload_events(
                        frames, row["p1_command_log"], before, after, args.step
                    ),
                    "move_events": move_events(
                        frames, row["p1_command_log"], base, trial, args.step
                    ),
                }
            )
        )


if __name__ == "__main__":
    main()
