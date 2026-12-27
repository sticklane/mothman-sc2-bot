"""Inspect a single Drone's contact in native duel player study frames."""

from itertools import pairwise
from math import dist

from worker_rush_economy import WORKERS

DRONE = 104
ATTACK = {23, 3674}
GATHER = {295, 298, 3666}
BUILD_HALL = {318: 18, 880: 59, 1152: 86}
HALLS = {18, 59, 86, 100, 101, 130, 132}
MELEE_DISTANCE = 1.0  # Conservative center-distance proxy, in map units.
STEP_AWAY_DISTANCE = 0.5


def _drone(frame, units, tag):
    unit = units.get(tag)
    if unit and unit[1] and unit[2] == DRONE:
        cell = dict(frame.get("enemy_cells", ())).get(tag)
        if cell not in (0, 1):
            return unit
    return None


def _orders(frame, workers, drone):
    for command in frame["commands"]:
        ability = command["ability"]
        if command["code"] != 1 or ability not in ATTACK | GATHER:
            continue
        actors = sorted(workers.keys() & set(command["tags"]))
        if not actors:
            continue
        target = command.get("target")
        point = command.get("point")
        yield {
            "tick": frame["tick"],
            "ability": ability,
            "worker_tags": actors,
            "target": target,
            "point": list(point) if point is not None else None,
            "queued": command.get("queue", False),
            "targets_drone": bool(
                drone
                and ability in ATTACK
                and (
                    target == drone[0]
                    or (point is not None and dist(point, drone[3:5]) <= 0.25)
                )
            ),
        }


def _hit(tick, previous_tick, worker, previous_worker, drone, previous_drone):
    if not (worker and previous_worker and drone and tick - previous_tick == 4):
        return None
    before, after = previous_worker[5], worker[5]
    distance = dist(worker[3:5], drone[3:5])
    if after <= 0 or before - after <= 0 or distance > MELEE_DISTANCE:
        return None
    return {
        "tick": tick,
        "previous_tick": previous_tick,
        "worker_tag": worker[0],
        "hp_before": before,
        "hp_after": after,
        "damage": before - after,
        "distance": distance,
        "drone_xy": list(drone[3:5]),
        "worker_xy": list(worker[3:5]),
        "prior_distance": dist(previous_worker[3:5], previous_drone[3:5])
        if previous_drone
        else None,
    }


def _step_away(hit, tick, drone, worker):
    if not (hit and drone and worker and tick > hit["tick"]):
        return None
    distance = dist(worker[3:5], drone[3:5])
    moved = dist(drone[3:5], hit["drone_xy"])
    # Compare to the impact location as well as the live worker so the
    # worker running away from a stationary Drone cannot count.
    if (
        distance > MELEE_DISTANCE
        and distance - hit["distance"] >= STEP_AWAY_DISTANCE
        and moved >= STEP_AWAY_DISTANCE
        and dist(drone[3:5], hit["worker_xy"]) - hit["distance"] >= STEP_AWAY_DISTANCE
    ):
        return {
            "tick": tick,
            "worker_tag": worker[0],
            "distance": distance,
            "drone_displacement": moved,
            "drone_xy": list(drone[3:5]),
            "worker_xy": list(worker[3:5]),
        }
    return None


def _recovery(samples, attacks, gathers):
    last_defense = {
        tag: order["tick"]
        for order in attacks
        if order["targets_drone"]
        for tag in order["worker_tags"]
    }
    responders = []
    for tag, defense in sorted(last_defense.items()):
        orders = [
            g
            for g in gathers
            if tag in g["worker_tags"] and g["tick"] >= defense and g["target"]
        ]
        first_gather = orders[0]["tick"] if orders else None
        observed = None
        hall_return = None
        for tick, units, _ in samples:
            worker = units.get(tag)
            if (
                not worker
                or not worker[7]
                or first_gather is None
                or tick <= first_gather
            ):
                continue
            target = worker[7]
            if observed is None:
                if any(tick > g["tick"] and target == g["target"] for g in orders):
                    observed = {"tick": tick, "target": target}
                continue
            hall = units.get(target)
            if hall and not hall[1] and hall[2] in HALLS:
                hall_return = {"tick": tick, "hall_tag": target}
                break
        responders.append(
            {
                "worker_tag": tag,
                "last_defense_tick": defense,
                "first_gather_tick": first_gather,
                "observed_gather_target": observed,
                "observed_hall_return_target": hall_return,
            }
        )
    return responders


def _site(hit, units, foundations):
    """Match the victim and actual building location to an earlier accepted order."""
    halls = (u for u in units.values() if not u[1] and u[2] in HALLS)

    def distance(u):
        return dist(u[3:5], hit["worker_xy"])

    nearest = min(halls, key=distance, default=None)
    if not nearest:
        return None
    tag, kind, site = nearest[0], nearest[2], nearest[3:5]
    build = next(
        (
            t
            for t, worker, hall, pos in reversed(foundations)
            if t < hit["tick"]
            and worker == hit["worker_tag"]
            and hall == kind
            and dist(pos, site) < 0.5
        ),
        None,
    )
    return {"hall_tag": tag, "distance": distance(nearest), "victim_build_order": build}


def contact(frames, evidence, *, start, end):
    """Report sampled contact in the inclusive loop window.

    Pass host study frames and the validated guest raid receipt for one Drone.
    A hit is a positive HP-plus-shield drop on the committed target between
    adjacent observations with the Drone in sampled melee proximity. Fogged
    cells are rejected, with raw presence used for older frames without cells.
    This is evidence of contact, without exact strike time or damage attribution.
    Recovery shows sampled first-order targets after an accepted Gather. A hall
    target suggests a return trip. Study frames lack cargo and neutral types,
    so neither the exact mining ability nor an individual deposit is assumed.
    """
    if start > end:
        raise ValueError("contact start is after end")
    samples, foundations = [], []
    for f in frames:
        tick = f["tick"]
        if tick > end:
            continue
        # A worker can be targeted as it leaves its main to start a base.
        # Keep construction requests from before the encounter window.
        for cmd in f["commands"]:
            if cmd["code"] == 1 and cmd["ability"] in BUILD_HALL and cmd.get("point"):
                foundations.extend(
                    (tick, tag, BUILD_HALL[cmd["ability"]], cmd["point"])
                    for tag in cmd["tags"]
                )
        if tick >= start - 4:
            samples.append((tick, {u[0]: u for u in f.get("units", ())}, f))
    if any(a[0] >= b[0] for a, b in pairwise(samples)):
        raise ValueError("contact samples must have increasing ticks")
    targets = sorted(
        (row for row in evidence.get("worker_targets", ()) if row[0] <= end),
        key=lambda row: row[0],
    )
    # A mineral click suspends focus. A resumed attack can select a
    # different worker even when there is no second ordinary focus order.
    changes = [
        (tick, actor, target if ability == 23 else None)
        for tick, _, actor, ability, target in evidence.get("worker_walk_orders", ())
        if tick <= end
    ]
    actors = {tag for _, tag, _ in targets + changes}
    actors.update(
        tag for tick, tag, _ in evidence.get("withdrawals", ()) if tick <= end
    )
    # Longer observations may reach the rival mineral line after the
    # scripted Drone is dead. Its own accepted orders identify it uniquely.
    if not actors:
        actors.update(
            u[0]
            for tick, units, _ in samples
            if tick >= start
            for u in units.values()
            if u[1] and u[2] == DRONE
        )
    if len(actors) > 1:
        raise ValueError("expected evidence for one Drone")
    actor = next(iter(actors), None)
    commands = iter(sorted(targets + changes, key=lambda row: row[0]))
    upcoming = next(commands, None)
    current = None
    previous_tick, previous_workers, previous_drone = -1, {}, None
    first_hit = first_step = last_hit = None
    attacks, gathers = [], []
    for tick, units, frame in samples:
        while upcoming and upcoming[0] < tick:  # Orders follow that tick's observation.
            current = upcoming[2]
            upcoming = next(commands, None)
        workers = {tag: u for tag, u in units.items() if not u[1] and u[2] in WORKERS}
        drone = _drone(frame, units, actor)
        if tick >= start:
            if last_hit and first_step is None:
                first_step = _step_away(
                    last_hit, tick, drone, workers.get(last_hit["worker_tag"])
                )
            hit = _hit(
                tick,
                previous_tick,
                workers.get(current),
                previous_workers.get(current),
                drone,
                previous_drone,
            )
            if hit:
                if not first_hit:
                    first_hit = hit
                    first_hit["site"] = _site(hit, units, foundations)
                last_hit = hit
            for order in _orders(frame, workers, drone):
                (attacks if order["ability"] in ATTACK else gathers).append(order)
        previous_tick, previous_workers, previous_drone = tick, workers, drone
    first_target = (
        {"tick": targets[0][0], "worker_tag": targets[0][2]} if targets else None
    )
    return {
        "actor_tag": actor,
        "first_worker_target": first_target,
        "first_hit": first_hit,
        "first_step_away": first_step,
        "attack_orders": attacks,
        "gather_orders": gathers,
        "first_worker_defense": next((a for a in attacks if a["targets_drone"]), None),
        "responders": _recovery(samples, attacks, gathers),
    }
