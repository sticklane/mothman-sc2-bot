"""Measure the home response to a ground raid in a native match study."""

import math

from clips import WORKERS
from cohesion_review import ARMY_SOURCE
from return_review import ATTACK, POINT, appended

# Standard multiplayer ground attackers, including relevant deployed forms.
FIGHTERS = {
    # Terran
    31,
    32,
    33,
    34,
    48,
    49,
    50,
    51,
    52,
    53,
    484,
    500,
    691,
    692,
    # Protoss
    4,
    73,
    74,
    75,
    76,
    77,
    83,
    141,
    311,
    694,
    # Zerg
    9,
    105,
    107,
    109,
    110,
    115,
    126,
    289,
    489,
    503,
    688,
}
STATIC_DEFENSE = {66, 98, 130}
WORKER_TYPES = {45, 84, 104}
HALL_TYPES = {18, 59, 86, 100, 101, 130, 132}


def target_point(command):
    if (
        command["source"] != ARMY_SOURCE
        or command["ability"] not in ATTACK
        or command["code"] != 1
        or command["target"] is not None
        or appended(command)
    ):
        return None
    if "point" in command:
        return command["point"]
    point = POINT.search(command.get("action", ""))
    return tuple(map(float, point.groups())) if point else None


def mining_checkpoints(host, halls, first, last):
    assignments = [
        {"tick": checkpoint["tick"], "assigned": base["assigned"]}
        for checkpoint in host.get("checkpoints", ())
        for base in checkpoint.get("bases", ())
        if base["base"] in halls
    ]
    during = [row["assigned"] for row in assignments if first <= row["tick"] <= last]
    rebound = next(
        (
            row["tick"]
            for row in assignments
            if row["tick"] > last and during and row["assigned"] > min(during)
        ),
        None,
    )
    return {"assignments": assignments, "assignment_rebound_tick": rebound}


def analyze(host, samples, game, home, *, radius=14, recall_distance=24):
    """Track one home area from first through last visible ground contact.

    Recall orders explicitly target a point near home. Arrival requires a later
    observed position inside the radius. Other arrivals may include units first
    observed after spawning. Mining checkpoints measure assignments.
    """
    if not 0 < radius <= recall_distance < math.inf:
        raise ValueError("expected positive finite radii with recall outside home")
    first = last = None
    contacts = []
    local = []
    arrivals = {}
    recalls = {}
    halls = set()
    for frame in samples:
        if "units" not in frame:
            continue
        tick = frame["tick"]
        cells = dict(frame.get("enemy_cells", ()))
        units = {u[0]: u for u in frame["units"] if u[5] > 0}
        near = [u for u in units.values() if math.dist(u[3:5], home) <= radius]
        defenders = [
            u[0] for u in near if not u[1] and u[2] in FIGHTERS | STATIC_DEFENSE
        ]
        halls.update(u[0] for u in near if not u[1] and u[2] in HALL_TYPES)
        attackers = [
            u[0]
            for u in near
            if u[1]
            and u[2] in FIGHTERS | STATIC_DEFENSE | WORKER_TYPES
            and cells.get(u[0], 2) == 2
        ]
        if attackers:
            last = tick
            if first is None:
                first = tick
                contacts = attackers
                local = defenders
        if first is None:
            continue
        for tag in defenders:
            if tag in recalls and recalls[tag]["arrival_tick"] is None:
                recalls[tag]["arrival_tick"] = tick
            elif tag not in local and tag not in recalls:
                arrivals.setdefault(tag, tick)
        for command in frame["commands"]:
            point = target_point(command)
            if point is None or math.dist(point, home) > radius:
                continue
            for tag in command["tags"]:
                unit = units.get(tag)
                if unit is None or unit[1] or unit[2] not in FIGHTERS or tag in recalls:
                    continue
                distance = math.dist(unit[3:5], home)
                if distance > recall_distance:
                    recalls[tag] = {
                        "tag": tag,
                        "kind": unit[2],
                        "order_tick": tick,
                        "order_distance": round(distance, 3),
                        "arrival_tick": None,
                    }

    end = min(host["end_tick"], samples[-1]["tick"]) if samples else 0
    losses = sorted(
        tick
        for tick, owner, name, x, y, *_ in game["kills"]
        if owner == host["player_id"]
        and name in WORKERS
        and tick <= end
        and None not in (x, y)
        and math.dist((x, y), home) <= radius
    )
    first_recall = min((r["order_tick"] for r in recalls.values()), default=None)
    first_arrival = min(
        (r["arrival_tick"] for r in recalls.values() if r["arrival_tick"] is not None),
        default=None,
    )
    return {
        "first_contact_tick": first,
        "last_contact_tick": last,
        "first_contact_tags": sorted(contacts),
        "local_defenders": sorted(local),
        "other_arrivals": [
            {"tag": tag, "arrival_tick": tick} for tag, tick in sorted(arrivals.items())
        ],
        "first_recall_tick": first_recall,
        "first_recalled_arrival_tick": first_arrival,
        "recalls": list(recalls.values()),
        "worker_losses": len(losses),
        "worker_loss_ticks": losses,
        "mining": mining_checkpoints(host, halls, first, last)
        if first is not None
        else None,
    }
