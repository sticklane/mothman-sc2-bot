"""Measure direct target choices and nearby losses in captured ground fights."""

import argparse
import json
from collections import Counter, defaultdict
from math import dist, isfinite
from pathlib import Path

from drill_orders import observation
from guard_focus import follow, load_capture, prior_order


def xy(u):
    return u.pos.x, u.pos.y


def in_range(actor, target, reach):
    """Raw ground weapon reach before upgrades, ignoring terrain."""
    return (
        reach > 0
        and (
            actor.unit_type != 32
            or dist(xy(actor), xy(target)) >= 2 + actor.radius + target.radius
        )
        and not target.is_flying
        and target.display_type == 1
        and target.cloak != 1
        and target.health > 0
        and dist(xy(actor), xy(target)) <= reach + actor.radius + target.radius
    )


def choices(actors, enemies, attacks, ranges, threat, alternative):
    """Each actor must have both enemy types in nominal range before its order."""
    for tag, target in attacks:
        actor = actors[tag]
        reach = ranges.get(actor.unit_type, 0)
        if target not in enemies or not in_range(actor, enemies[target], reach):
            continue
        options = [
            u
            for u in enemies.values()
            if u.unit_type in (threat, alternative) and in_range(actor, u, reach)
        ]
        if {u.unit_type for u in options} != {threat, alternative}:
            continue
        chosen = enemies[target]
        yield {
            "actor": tag,
            "kind": actor.unit_type,
            "target": target,
            "chosen": chosen.unit_type,
            "prior": prior_order(actor, target),
            "cooldown": actor.weapon_cooldown,
            "health": chosen.health + chosen.shield,
            "lowest_threat_health": min(
                u.health + u.shield for u in options if u.unit_type == threat
            ),
        }


def impacts(prior, current, enemies, dead, threat, radius):
    """Use the last observed position before death. Count each ally once per interval."""
    centers = [
        u
        for tag, u in enemies.items()
        if tag in dead and u.unit_type == threat and u.display_type == 1
    ]
    if not centers:
        return None
    lost = 0.0
    missing = 0
    injured = 0
    nearby = 0
    for tag, actor in prior.items():
        if actor.is_flying or all(
            dist(xy(actor), xy(u)) > radius + actor.radius for u in centers
        ):
            continue
        nearby += 1
        if tag in dead:
            remaining = 0.0
        elif tag in current and current[tag].unit_type == actor.unit_type:
            remaining = current[tag].health + current[tag].shield
        else:
            missing += 1
            continue
        delta = max(0.0, actor.health + actor.shield - remaining)
        lost += delta
        injured += delta > 0
    return {
        "deaths": len(centers),
        "nearby": nearby,
        "missing": missing,
        "injured": injured,
        "loss": lost,
    }


def trace_orders(frames, contacts, deaths, actual, ranges, step):
    """Follow accepted direct orders for three samples, separately from proposals.

    Death and reload in the same sample have unknown ordering. A cooldown
    rise indicates firing, but does not identify the victim.
    """
    seen = set()
    for tick, tag, target in sorted(actual):
        actor = frames.get(tick, {}).get(tag)
        first = tag not in seen
        seen.add(tag)
        if actor is None:
            continue
        row = follow(frames, (tick, tag, target), step)
        enemies = contacts[tick]
        reach = ranges.get(actor.unit_type, 0)
        options = {k for k, u in enemies.items() if in_range(actor, u, reach)}
        prior = (
            actor.orders[0].target_unit_tag
            if row["prior"] in ("same target", "switch target")
            else None
        )
        victim = enemies.get(target)
        observed = victim is not None and victim.display_type == 1
        died = None
        through = 0
        for delta in (step, 2 * step, 3 * step):
            if tick + delta not in deaths:
                break
            through = delta
            if target in deaths[tick + delta]:
                died = delta
                break
        yield {
            **row,
            "tick": tick,
            "actor": tag,
            "kind": actor.unit_type,
            "first": first,
            "target": target,
            "chosen": victim.unit_type if observed else None,
            "health": victim.health + victim.shield if observed else None,
            "cooldown": actor.weapon_cooldown,
            "prior_target": prior,
            "prior_in_ground_range": prior in options if prior else None,
            "in_ground_range": target in options if observed else None,
            "other_ground_targets": len(options - {target}),
            "death_after_loops": died,
            "death_watch_loops": through,
        }


def analyze(path, threat, alternative, radius, step, *, trace=False):
    from s2clientprotocol import sc2api_pb2 as sc

    if step <= 0 or not isfinite(radius) or radius <= 0 or threat == alternative:
        raise ValueError("expected distinct targets, positive step and positive radius")
    wire, frames, actual = load_capture(path, step)
    data = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    ranges = {
        u.unit_id: max((w.range for w in u.weapons if w.type in (1, 3)), default=0)
        for u in data.units
    }
    if not {threat, alternative} <= ranges.keys():
        raise ValueError("target type missing from unit catalog")
    by_tick = defaultdict(list)
    for tick, tag, target in sorted(actual):
        by_tick[tick].append((tag, target))
    records = []
    hits = []
    previous = {}
    contacts, deaths = {}, {}
    for tick, team in frames.items():
        obs = observation({"path": wire, "side": 1}, tick).observation.raw_data
        enemies = {u.tag: u for u in obs.units if u.alliance == 4}
        if trace:
            contacts[tick] = enemies
            deaths[tick] = set(obs.event.dead_units)
        records.extend(
            {"tick": tick, **row}
            for row in choices(
                team, enemies, by_tick[tick], ranges, threat, alternative
            )
        )
        if tick - step in frames:
            hit = impacts(
                frames[tick - step],
                team,
                previous,
                set(obs.event.dead_units),
                threat,
                radius,
            )
            if hit:
                hits.append({"tick": tick, **hit})
        previous = enemies
    result = {
        "arena": str(path),
        "replay": wire.name,
        "threat": threat,
        "alternative": alternative,
        "radius": radius,
        "step": step,
        "direct": len(actual),
        "by_target": Counter(r["chosen"] for r in records),
        "choices": records,
        "impact_windows": hits,
    }
    if trace:
        result["orders"] = list(
            trace_orders(frames, contacts, deaths, actual, ranges, step)
        )
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arenas", nargs="+", type=Path)
    parser.add_argument("--threat", type=int, required=True)
    parser.add_argument("--alternative", type=int, required=True)
    parser.add_argument("--radius", type=float, required=True)
    parser.add_argument("--step", type=int, default=4)
    parser.add_argument(
        "--trace-orders",
        action="store_true",
        help="follow every direct order for three samples",
    )
    args = parser.parse_args()
    seen = set()
    for path in args.arenas:
        report = analyze(
            path,
            args.threat,
            args.alternative,
            args.radius,
            args.step,
            trace=args.trace_orders,
        )
        if report["replay"] in seen:
            raise ValueError("duplicate replay")
        seen.add(report["replay"])
        print(json.dumps(report))


if __name__ == "__main__":
    main()
