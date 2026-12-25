"""Score frozen pro order frequencies on captured pre-command SC2 observations."""

import argparse
import json
from collections import Counter, defaultdict
from math import dist
from pathlib import Path

from clips import _streams
from drill_orders import observation
from guard_focus import load_capture
from map_orders import (
    MOBILE,
    contact,
    features,
    landmarks,
    motion,
    normalize_unit,
    probabilities,
    zone,
)
from native_opening import sha256
from pair_events import extract
from support_features import support


def freeze(weights):
    """Duel setup time is arbitrary. Pool the coarse prior over all game phases."""
    prior = defaultdict(Counter)
    table = {}
    for task, key, counts, games in weights:
        if task not in ("order", "arrival", "movement", "destination"):
            continue
        conditional = int(task == "destination")
        if len(key) == 2 + conditional:
            prior[task, key[0], *key[2:]].update(counts)
        elif len(key) == 5 + conditional:
            table[task, tuple(key)] = Counter(counts), games
        else:
            raise ValueError("unexpected duel features")
    if not any(t[0] == "order" for t in prior) or not any(
        t[0] == "order" for t in table
    ):
        raise ValueError("missing order weights")
    return prior, table


def forecast(
    model,
    matchup,
    name,
    location,
    previous,
    nearby,
    *,
    task="order",
    goal=None,
    order=None,
):
    prior, table = model
    coarse, key = features(
        task,
        matchup,
        name,
        None,
        previous,
        goal,
        nearby,
        {"location": location, "order": order},
    )
    ref, games = table.get((task, key), (None, 0))
    base = prior.get((task, matchup, *coarse[2:]))
    if not base or not ref or games < 5:
        return None
    probs = probabilities(ref, base)
    return {
        "predicted": max(probs, key=lambda k: (probs[k], k)),
        "baseline": base.most_common(1)[0][0],
        "target_probability": probs.get("target", 0),
        "games": games,
    }


def classified(log, enemies, *, minerals=None, include_other=False):
    for tick, ability, code, tags, target, *_ in sorted(log, key=lambda c: c[0]):
        if code != 1:
            continue
        if (
            minerals is not None
            and isinstance(target, int)
            and ability in (1, 3666)
            and target & 0xFFFFFFFF in minerals
        ):
            kind = "mineral"
        elif isinstance(target, int) and ability in (1, 23, 3674):
            kind = "target" if target in enemies(tick) else None
        elif isinstance(target, list):
            kind = {
                1: "move",
                16: "move",
                23: "attack",
                3674: "attack",
                1442: "blink",
                3687: "blink",
            }.get(ability)
        else:
            kind = "hold" if ability == 18 else None
        if include_other and tags and not kind:
            kind = "other"
        if kind:
            yield (
                tick,
                1,
                tags,
                kind,
                target if isinstance(target, int) else None,
                target if isinstance(target, list) else None,
            )


def history(log, enemies, *, minerals=None):
    return by_unit(classified(log, enemies, minerals=minerals))


def by_unit(actions):
    by_actor = defaultdict(list)
    for tick, _, tags, kind, _, point in actions:
        for tag in tags:
            by_actor[tag].append((tick, kind, point))
    return by_actor


def command_pair(commands, tick):
    """SC2 observations precede commands on the same loop."""
    previous = (None, "unknown", None)
    for command in commands:
        at = command[0]
        if tick - 90 <= at < tick:
            previous = command
        if tick <= at < tick + 90:
            return previous, command
    return previous, (None, None, None)


def window(commands, tick):
    previous, following = command_pair(commands, tick)
    return previous[1], following[1], following[0]


def displacement(start, end, here, there):
    if here != there:
        return "cross"
    return "local" if dist(start, end) > 1 else "stationary sample"


def spatial(model, context, goal, order, destination, outcome):
    """Only the conditional destination forecast knows the next order type."""
    results = {}
    labels = {}
    if destination is not None:
        labels["destination"] = destination
    if outcome is not None:
        labels["arrival"], labels["movement"] = outcome
    for task, label in labels.items():
        prediction = forecast(
            model,
            *context,
            task=task,
            goal=goal,
            order=order if task == "destination" else None,
        )
        results[task] = {"actual": label, "forecast": prediction}
    return results


def attack_log(log):
    """Index accepted inputs, including commands older than the forecast window."""
    result = defaultdict(list)
    for tick, ability, code, tags, target, *rest in sorted(log, key=lambda row: row[0]):
        if code == 1:
            for tag in tags:
                result[tag].append((tick, ability, target, bool(rest and rest[0])))
    return result


def attack_evidence(commands, at, actor, enemies, names):
    """Retrospective only. An acquired target can be part of an attack-move."""
    if actor is None:
        return None
    current = [c for c in commands if c[0] == at]
    if len(current) != 1:
        return None
    _, ability, dest, queued = current[0]
    if ability not in (1, 23, 3674):
        return None
    prior = next((c for c in reversed(commands) if c[0] < at), None)
    order = actor.orders[0] if actor.orders else None
    point = (actor.pos.x, actor.pos.y)
    local = contact(
        point,
        actor.tag,
        [],
        [
            (names[u.unit_type], (u.pos.x, u.pos.y))
            for u in enemies.values()
            if names.get(u.unit_type) in MOBILE
        ],
    )
    target = enemies.get(dest) if isinstance(dest, int) else None
    return {
        "nearest": local[0],
        "distance_band": local[1],
        "cooldown": actor.weapon_cooldown,
        "queued": queued,
        "active_ability": order.ability_id if order else None,
        "active_target": order.target_unit_tag if order else None,
        "previous_input": prior,
        "target": dest,
        "target_type": names.get(target.unit_type) if target else None,
        "target_health": target.health if target else None,
        "target_distance": dist(point, (target.pos.x, target.pos.y))
        if target
        else None,
    }


def attack_summary(samples):
    result = {}
    for kind in ("target", "attack"):
        orders = [s for s in samples if s["actual"] == kind]
        checked = [(s, s["at_command"]) for s in orders if s.get("at_command")]
        counts = {
            "orders": len(orders),
            "observed": len(checked),
            "cooling": sum(c["cooldown"] > 0 for _, c in checked),
            "same_contact_band": sum(
                c["nearest"] is not None
                and (c["nearest"], c["distance_band"]) == tuple(s["contact"][:2])
                for s, c in checked
            ),
        }
        if kind == "target":
            counts["same_active_target"] = sum(
                c["active_ability"] in (23, 3674) and c["active_target"] == c["target"]
                for _, c in checked
            )
            counts["same_last_input"] = sum(
                bool(prior := c["previous_input"])
                and prior[1] in (1, 23, 3674)
                and prior[2] == c["target"]
                and not prior[3]
                and not c["queued"]
                for _, c in checked
            )
        result[kind] = counts
    return result


def before_next_input(frames, commands, tick, tag, step, target=None):
    """Follow the weapon until another accepted input, lost observation or 48 loops."""
    actor = frames[tick][tag]
    previous = actor.weapon_cooldown
    following = next((c for c in commands if c[0] > tick), None)
    for dt in range(step, 49, step):
        at = tick + dt
        unit = frames.get(at, {}).get(tag)
        if unit is None or unit.unit_type != actor.unit_type:
            return {"result": "incomplete", "loops": dt}
        # The observation precedes any input on this loop.
        if unit.weapon_cooldown > previous:
            return {"result": "fired", "loops": dt}
        if following is not None and following[0] <= at:
            _, ability, dest, queued = following
            event = {
                "result": "new input",
                "loops": dt,
                "ability": ability,
                "queued": queued,
                "destination": dest,
            }
            if (
                ability in (23, 3674)
                and isinstance(dest, int)
                and isinstance(target, int)
            ):
                event["selection"] = "repeat" if dest == target else "switch"
            return event
        previous = unit.weapon_cooldown
    return {"result": "no reset", "loops": 48}


def sample_windows(actions, start, end, step, after_order):
    """At release and regular intervals, or just after an accepted input."""
    if after_order is None:
        stride = ((90 + step - 1) // step) * step
        for tick in range(start, end - 89, stride):
            yield tick, None
        return
    selected = defaultdict(set)
    for tick, _, tags, order, _, _ in actions:
        if order == after_order and start <= tick and tick + step + 90 <= end:
            selected[tick + step].update(tags)
    yield from sorted(selected.items())


def damage(actor, past):
    """Share of current durability missing and lost since the earlier observation."""
    cap = actor.health_max + actor.shield_max
    if cap <= 0:
        return None
    hp = actor.health + actor.shield
    recent = None
    if (
        past
        and past.unit_type == actor.unit_type
        and past.health_max + past.shield_max == cap
    ):
        recent = max(0, past.health + past.shield - hp) / cap
    return [max(0, 1 - hp / cap), recent]


def sample(path, model, step, *, focus=False, after_order=None):
    from s2clientprotocol import sc2api_pb2 as sc

    wire, frames, _ = load_capture(path, step)
    (row,) = json.loads(path.read_bytes())["scenarios"]
    replay = next((path.parent / "replays").glob("*.SC2Replay"))
    with _streams(replay) as (archive, _, proto):
        tracker = extract(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            (),
        )
    units = tracker["units"]
    kills = {e[4]: e[0] for e in tracker["events"] if e[1] == "kill"}
    # Later replay construction could reveal hidden information.
    sites = landmarks(units, spawn_only=True)
    if (
        any(not team or team[0][0] != 0 for team in sites.values())
        or sites[1][0][1] == sites[2][0][1]
    ):
        raise ValueError("missing distinct start locations")
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    names = {u.unit_id: normalize_unit(u.name) for u in catalog.units}
    matchup = row["race"][0] + "v" + row["enemy_race"][0]

    def visible(tick):
        obs = observation({"path": wire, "side": 1}, tick).observation
        return {
            u.tag: u
            for u in obs.raw_data.units
            if u.alliance == 4 and u.display_type == 1
        }

    actions = list(classified(row["p1_command_log"], visible))
    if focus:
        from focus_features import history as prior_inputs
        from focus_features import neighborhood, past_orders
        from guard_focus import follow

        prior_log = prior_inputs(actions, 1)
    orders = by_unit(actions)
    inputs = attack_log(row["p1_command_log"])
    rows = []
    for tick, selected in sample_windows(
        actions, row["start_loop"], row["end_loop"], step, after_order
    ):
        observed = visible(tick)
        if focus:
            local_units = {
                tag: (owner, names[u.unit_type], u.pos.x, u.pos.y)
                for owner, units in ((1, frames[tick]), (2, observed))
                for tag, u in units.items()
                if names.get(u.unit_type) in MOBILE
            }
        enemies = [
            (names[u.unit_type], (u.pos.x, u.pos.y))
            for u in observed.values()
            if names.get(u.unit_type) in MOBILE
        ]
        friends = [
            (k, (v.pos.x, v.pos.y))
            for k, v in frames[tick].items()
            if names[v.unit_type] in MOBILE
        ]
        group = [(k, names[frames[tick][k].unit_type], p) for k, p in friends]
        history = frames.get(tick - 240, {})
        origins = {
            k: (history[k].pos.x, history[k].pos.y)
            for k, name, _ in group
            if k in history and names[history[k].unit_type] == name
        }
        previous_orders = {k: command_pair(orders[k], tick)[0][1:] for k, _ in friends}
        for tag, actor in frames[tick].items():
            if selected is not None and tag not in selected:
                continue
            name = names[actor.unit_type]
            if name not in MOBILE:
                continue
            point = (actor.pos.x, actor.pos.y)
            location = zone(point, 1, tick, sites)
            local = contact(point, tag, friends, enemies)
            nearby = bool(local[3])
            (_, previous, prior), (at, actual, dest) = command_pair(orders[tag], tick)
            context = matchup, name, location, previous, nearby
            prediction = forecast(model, *context)
            goal = zone(prior, 1, tick, sites) if prior is not None else None
            destination = zone(dest, 1, tick, sites) if dest is not None else None
            past = frames.get(tick - 240, {}).get(tag)
            origin = (
                (past.pos.x, past.pos.y)
                if past is not None and names[past.unit_type] == name
                else None
            )
            outcome = None
            future = frames.get(tick + 240, {}).get(tag)
            if future is not None and names[future.unit_type] == name:
                end = future.pos.x, future.pos.y
                there = zone(end, 1, tick, sites)
                outcome = there, displacement(point, end, location, there)
            # A replay tag omits the API owner bits. Keep outcome evidence
            # separate from the features available before the command.
            key = tag & 0xFFFFFFFF
            unit = units.get(key)
            tracked = unit and unit[0] == 1 and unit[1] <= tick
            rows.append(
                {
                    "damage": damage(actor, frames.get(tick - 16, {}).get(tag)),
                    "tracker_end": [unit[5], kills.get(key)] if tracked else None,
                    "tick": tick,
                    "tag": tag,
                    "unit": name,
                    "zone": location,
                    "nearby": nearby,
                    "contact": local,
                    "previous": previous,
                    "actual": actual,
                    "at_command": attack_evidence(
                        inputs[tag], at, frames.get(at, {}).get(tag), visible(at), names
                    )
                    if actual in ("target", "attack")
                    else None,
                    "at": at,
                    "forecast": prediction,
                    "prior_goal": goal,
                    "motion": motion(point, origin, prior, 1, sites),
                    "support": support(
                        tag, name, point, group, enemies, previous_orders, origins
                    ),
                    "spatial": spatial(
                        model, context, goal, actual, destination, outcome
                    ),
                }
            )
            if focus and actual in ("target", "attack"):
                item = rows[-1]
                # A duel observation precedes commands on its own tick.
                item["focus"] = (
                    *neighborhood(local_units, 1, tag),
                    *past_orders(prior_log[tag], tick - 1),
                )
                evidence = item["at_command"]
                if evidence:
                    item["first_event"] = before_next_input(
                        frames, inputs[tag], at, tag, step, evidence["target"]
                    )
                    item["exchange"] = follow(
                        frames,
                        (at, tag, evidence["target"] if actual == "target" else 0),
                        step,
                    )
    return {
        "scenario": row["id"],
        "bot": row["p1_bot"],
        "matchup": matchup,
        "replay": sha256(replay),
        "samples": rows,
    }


def spatial_scores(samples):
    results = {}
    for task in ("arrival", "movement", "destination"):
        rows = [
            (s["zone"], s["spatial"][task])
            for s in samples
            if task in s.get("spatial", {})
        ]
        scored = [
            (zone, r["actual"], r["forecast"]) for zone, r in rows if r["forecast"]
        ]
        results[task] = {
            "observed": len(rows),
            "scored": len(scored),
            "correct": sum(y == f["predicted"] for _, y, f in scored),
            "baseline": sum(y == f["baseline"] for _, y, f in scored),
        }
        if task != "movement":
            results[task]["same_zone"] = sum(y == z for z, y, _ in scored)
            results[task]["crossed"] = sum(y != z for z, y, _ in scored)
            results[task]["crossed_correct"] = sum(
                y != z and f["predicted"] == y for z, y, f in scored
            )
            results[task]["false_crossings"] = sum(
                y == z and f["predicted"] != z for z, y, f in scored
            )
    return results


def score(games):
    if len({g["replay"] for g in games}) != len(games):
        raise ValueError("duplicate duel replay")
    samples = [s for g in games for s in g["samples"]]
    known = [s for s in samples if s["actual"]]
    scored = [s for s in known if s["forecast"]]
    return {
        "games": len(games),
        "samples": len(samples),
        "spatial": spatial_scores(samples),
        "known": len(known),
        "attack_review": attack_summary(known),
        "scored": len(scored),
        "correct": sum(s["actual"] == s["forecast"]["predicted"] for s in scored),
        "baseline": sum(s["actual"] == s["forecast"]["baseline"] for s in scored),
        "direct": sum(s["actual"] == "target" for s in scored),
        "expected_direct": sum(s["forecast"]["target_probability"] for s in scored),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("arena", nargs="+", type=Path)
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    if args.step <= 0:
        parser.error("step must be positive")
    digest = sha256(args.weights)
    model = freeze(json.loads(args.weights.read_bytes()))
    games = [sample(p, model, args.step) for p in args.arena]
    if sha256(args.weights) != digest:
        raise ValueError("weights changed while scoring")
    print(json.dumps({"weights": digest, "summary": score(games), "duels": games}))


if __name__ == "__main__":
    main()
