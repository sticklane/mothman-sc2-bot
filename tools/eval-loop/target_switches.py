"""Report confirmed unit-target switches and sampled combat in a native study."""

import argparse
import json
from collections import Counter, defaultdict
from itertools import pairwise
from pathlib import Path
from typing import NamedTuple

ATTACK = 23
SUCCESS = 1
STEP = 4


class Unit(NamedTuple):
    enemy: bool
    kind: int
    hp_with_shields: float
    cooldown: float
    target: int | None


def read_frames(study, start, end):
    frames = {}
    for frame in study["frames"]:
        tick = frame["tick"]
        if start <= tick <= end:
            if frames and tick <= next(reversed(frames)):
                raise ValueError(f"out-of-order or duplicate study sample at {tick}")
            if "units" not in frame:
                raise ValueError(f"no unit sample at {tick}")
            units = {}
            for tag, enemy, kind, _, _, hp, cooldown, target in frame["units"]:
                if tag in units:
                    raise ValueError(f"duplicate unit {tag} at {tick}")
                units[tag] = Unit(enemy, kind, hp, cooldown, target)
            frames[tick] = (units, frame["commands"])
    if start not in frames or end not in frames:
        raise ValueError("both requested endpoints must have unit samples")
    return frames


def enemy_present(units, tag):
    return tag in units and units[tag].enemy


def confirmed_switches(frames, reversal_loops):
    switches = []
    unconfirmed = []
    actors = set()
    reversals = []
    recent = {}
    for tick, next_tick in pairwise(frames):
        before, commands = frames[tick]
        after, _ = frames[next_tick]
        if next_tick - tick != STEP:
            recent.clear()
            continue

        # Only the last accepted replacing order can explain the next sample.
        last_orders = {}
        for cmd in commands:
            if cmd["code"] != SUCCESS:
                continue
            # Newer traces expose the queue flag independently of debug text.
            replaces = (
                cmd["queue"] is False
                if "queue" in cmd
                else "queue: false" in cmd["action"]
            )
            if replaces:
                last_orders.update(dict.fromkeys(cmd["tags"], cmd))

        for tag, first in list(recent.items()):
            a, b = first["from"], first["to"]
            if (
                tick - first["loop"] > reversal_loops
                or tag not in before
                or before[tag].enemy
                or before[tag].kind != first["kind"]
                or before[tag].target != b
                or not all(enemy_present(before, target) for target in (a, b))
            ):
                del recent[tag]

        for tag, cmd in last_orders.items():
            old, new = before.get(tag), after.get(tag)
            target = cmd["target"]
            if (
                cmd["ability"] == ATTACK
                and old is not None
                and not old.enemy
                and old.target != target
                and all(enemy_present(before, enemy) for enemy in (old.target, target))
            ):
                actors.update(
                    actor
                    for actor in cmd["tags"]
                    if actor in before and not before[actor].enemy
                )
                switch = {
                    "loop": tick,
                    "actor": tag,
                    "kind": old.kind,
                    "from": old.target,
                    "to": target,
                    "cooldown_at_command": old.cooldown,
                }
                if new is None or new.enemy or old.kind != new.kind:
                    reason = "actor_missing_or_changed"
                elif not all(
                    enemy_present(after, enemy) for enemy in (old.target, target)
                ):
                    reason = "enemy_missing"
                elif new.target != target:
                    reason = "different_observed_order_target"
                else:
                    reason = None
                if reason:
                    unconfirmed.append(dict(switch, next_loop=next_tick, reason=reason))
                    recent.pop(tag, None)
                    continue
                switch["confirmed_loop"] = next_tick
                first = recent.get(tag)
                if first and first["from"] == target:
                    reversals.append(
                        {
                            "actor": tag,
                            "targets": [target, old.target, target],
                            "command_loops": [first["loop"], tick],
                            "confirmed_loop": next_tick,
                        }
                    )
                recent[tag] = switch
                switches.append(switch)
            elif not (
                cmd["ability"] == ATTACK and old is not None and old.target == target
            ):
                recent.pop(tag, None)
    return switches, unconfirmed, reversals, actors


def squad_focus(study, start, end, actors, reversal_loops=8):
    """Report confirmed changes by target type for one original squad.

    A re-aim at an enemy after its partner disappears cannot confirm a
    reversal. Keep those observations separate from deliberate switches.
    """
    if start >= end or reversal_loops < STEP or not actors:
        raise ValueError("expected a squad, increasing window and at least one step")
    frames = read_frames(study, start, end)
    switches, unconfirmed, reversals, _ = confirmed_switches(frames, reversal_loops)
    squad = set(actors)
    counts = Counter()
    returns = Counter()
    for change in switches:
        if change["actor"] in squad:
            units = frames[change["loop"]][0]
            counts[(units[change["from"]].kind, units[change["to"]].kind)] += 1
    for event in reversals:
        if event["actor"] in squad:
            units = frames[event["command_loops"][0]][0]
            a, b, _ = event["targets"]
            returns[(units[a].kind, units[b].kind)] += 1
    return {
        "switches": sum(counts.values()),
        "reversals": sum(returns.values()),
        "unconfirmed": sum(row["actor"] in squad for row in unconfirmed),
        "reversal_loops": reversal_loops,
        "targets": [
            {"from_kind": a, "to_kind": b, "switches": n, "returns": returns[(a, b)]}
            for (a, b), n in sorted(counts.items())
        ],
    }


def combat_intervals(frames, actors, targets):
    intervals = []
    for tick, next_tick in pairwise(frames):
        before, _ = frames[tick]
        after, _ = frames[next_tick]
        if next_tick - tick != STEP:
            continue
        proxies = []
        for tag in sorted(actors & before.keys() & after.keys()):
            old, new = before[tag], after[tag]
            if (
                not old.enemy
                and not new.enemy
                and old.kind == new.kind
                and new.cooldown > max(0, old.cooldown - STEP) + 1e-3
            ):
                proxies.append(
                    {
                        "actor": tag,
                        "cooldown_before": old.cooldown,
                        "cooldown_after": new.cooldown,
                        "order_target_before": old.target,
                        "order_target_after": new.target,
                    }
                )
        changes = []
        for target in sorted(targets & (before.keys() | after.keys())):
            old = before[target] if enemy_present(before, target) else None
            new = after[target] if enemy_present(after, target) else None
            if old is None or new is None or old.kind != new.kind:
                delta = None
            else:
                delta = new.hp_with_shields - old.hp_with_shields
            if delta != 0 and (old is not None or new is not None):
                changes.append(
                    {
                        "target": target,
                        "hp_with_shields_before": old.hp_with_shields if old else None,
                        "hp_with_shields_after": new.hp_with_shields if new else None,
                        "hp_with_shields_delta": delta,
                    }
                )
        if proxies or changes:
            intervals.append(
                {
                    "loops": [tick, next_tick],
                    "shot_proxies": proxies,
                    "enemy_changes": changes,
                }
            )
    return intervals


def summarize(study, start, end, reversal_loops=8, *, actor_tags=(), enemy_tags=()):
    if start >= end or reversal_loops < STEP:
        raise ValueError("need an increasing window and at least four reversal loops")
    frames = read_frames(study, start, end)
    switches, unconfirmed, reversals, actors = confirmed_switches(
        frames, reversal_loops
    )
    if actor_tags:
        actors = set(actor_tags)
        switches = [row for row in switches if row["actor"] in actors]
        unconfirmed = [row for row in unconfirmed if row["actor"] in actors]
        reversals = [row for row in reversals if row["actor"] in actors]
    targets = {
        tag for event in switches + unconfirmed for tag in (event["from"], event["to"])
    }
    if enemy_tags:
        targets = set(enemy_tags)
    survival = defaultdict(list)
    for tick, (units, _) in frames.items():
        for tag in actors & units.keys():
            if not units[tag].enemy:
                survival[tag].append(tick)
    return {
        "window": [start, end],
        "sample_step": STEP,
        "reversal_max_loops": reversal_loops,
        "discontinuities": [
            [tick, next_tick]
            for tick, next_tick in pairwise(frames)
            if next_tick - tick != STEP
        ],
        "actor_tags": sorted(actors),
        "enemy_tags": sorted(targets),
        "switches": switches,
        "unconfirmed_switches": unconfirmed,
        "reversals": reversals,
        "actors": [
            {
                "tag": tag,
                "first_seen": survival[tag][0] if survival[tag] else None,
                "last_seen": survival[tag][-1] if survival[tag] else None,
                "seen_at_end": tag in frames[end][0] and not frames[end][0][tag].enemy,
            }
            for tag in sorted(actors)
        ],
        "intervals": combat_intervals(frames, actors, targets),
        "interpretation": {
            "switch": "Accepted replacing Attack plus a different observed enemy "
            "target at the next sample. Both targets must be visible at both samples.",
            "reversal": "Two confirmed switches between the same targets, within "
            "the limit, with no observed order interruption or sample gap.",
            "shot_proxy": "Cooldown above its expected decay can indicate a shot. "
            "The trace cannot resolve exact timing, count, target or kill.",
            "enemy_hp": "Combined health and shields under player vision. Deltas "
            "include all sources and recovery. Missing endpoints are unknown.",
            "survival": "Tracks the requested friendly tags or members of observed switch "
            "attempts and their command batches. Absence alone cannot confirm death.",
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="native match study JSON")
    parser.add_argument(
        "--start", type=int, required=True, help="first loop, inclusive"
    )
    parser.add_argument("--end", type=int, required=True, help="last loop, inclusive")
    parser.add_argument("--reversal-loops", default=8, type=int)
    parser.add_argument(
        "--actor",
        type=int,
        action="append",
        default=[],
        help="friendly cohort tag, repeatable",
    )
    parser.add_argument(
        "--enemy",
        type=int,
        action="append",
        default=[],
        help="enemy tag for HP tracking, repeatable",
    )
    parser.add_argument("--output", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args()
    try:
        match = json.loads(args.report.read_text())
        result = summarize(
            match["study"],
            args.start,
            args.end,
            args.reversal_loops,
            actor_tags=args.actor,
            enemy_tags=args.enemy,
        )
        report = json.dumps(result, indent=2) + "\n"
        if args.output:
            args.output.write_text(report)
        else:
            print(report, end="")
    except (KeyError, OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
