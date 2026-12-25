"""Test the frozen lane model at the first contact of a scripted engagement."""

import math
from statistics import mean

from map_orders import contact, motion, zone
from motion_advisor import infer
from support_features import support
from worker_choice import ROSTER, xy

ARRIVAL = 240


def anchors(rpc, obs, race):
    from s2clientprotocol import sc2api_pb2 as sc

    (hall,) = [
        u for u in obs.raw_data.units if u.owner == 1 and u.unit_type == ROSTER[race][0]
    ]
    info = rpc(game_info=sc.RequestGameInfo()).game_info
    (away,) = info.start_raw.start_locations
    return xy(hall), (away.x, away.y)


def sites(home, away):
    if home == away:
        raise ValueError("expected distinct spawns")
    return {1: [(0, home)], 2: [(0, away)]}


def observations(matchup, spawns, allies, enemies, *, previous=None, ally_history=None):
    bases = sites(*spawns)
    friends = [(tag, p) for tag, _, p in allies]
    rows = []
    for tag, name, point in allies:
        nearby = any(math.dist(point, p) <= 12 for _, p in enemies)
        local = contact(point, tag, friends, enemies)
        order, dest = (previous or {}).get(tag, ("unknown", None))
        context = (
            matchup,
            name,
            order,
            zone(dest, 1, 0, bases) if dest else None,
            nearby,
            *local,
            zone(point, 1, 0, bases),
        )
        vector = motion(point, None, dest, 1, bases)
        if ally_history is not None:
            vector += support(
                tag, name, point, allies, enemies, previous or {}, ally_history
            )
        rows.append(("drill", None, context, vector))
    return rows


def forecast(model, matchup, spawns, allies, enemies):
    """The drill supplies the engagement decision. Choose how to attack."""
    if not model.get("spawn_only") or not model.get("contact"):
        raise ValueError("need frozen --lanes --contact weights")
    rows = observations(
        matchup,
        spawns,
        allies,
        enemies,
        ally_history={} if model.get("support") else None,
    )
    labels, probs = infer(model, rows)
    if not probs:
        raise ValueError("missing attack labels")
    units = []
    for (tag, _, _), row, (order, arrival), (attack, direct) in zip(
        allies, rows, labels, probs, strict=True
    ):
        units.append(
            {
                "tag": tag,
                "zone": row[2][-1],
                "order": order,
                "arrival": arrival,
                "attack": attack,
                "direct_given_attack": direct,
            }
        )
    return {
        "spawns": spawns,
        "units": units,
        "arm": "rank" if mean(d for _, d in probs) > 0.5 else "point",
    }
