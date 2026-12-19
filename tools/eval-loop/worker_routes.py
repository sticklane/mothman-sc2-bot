"""Follow individual miners from an encounter through their next delivery."""

import math
from collections import Counter

from clips import WORKERS
from mine_exposure import ATTACK, REACH, distance, frame_units
from pair_vision import STEP, leadup, visible

HALLS = {"Nexus", "Hatchery", "CommandCenter", "OrbitalCommand", "PlanetaryFortress"}


def contact(worker, units, tick, damaged):
    """Prefer an explicit target. A nearby visible enemy need never have fired."""
    ability, target = worker[14][0] if worker[14] else (None, 0)
    target = target & 0xFFFFFFFF if ability in ATTACK and target else None
    candidates = [
        (tag != target, distance(worker, u), tag)
        for tag, u in units.items()
        if u[1] and visible(u) and (tag == target or distance(worker, u) <= 11)
    ]
    if not candidates:
        return None
    nearby, dist, tag = min(candidates)
    if not nearby:
        kind = "targeted"
    elif damaged:
        kind = "HP drop"
    else:
        kind = "near" if dist <= REACH else "closest"
    return {
        "tick": tick,
        "enemy": tag,
        "type": units[tag][2],
        "evidence": kind,
        "distance": dist,
    }


def recovery(frames, start, stop, setup, stats):
    """Keep the original cohorts even if a worker walks to another line."""
    sites = {k: s["xy"] for k, s in setup.items()}
    before = frame_units(frames.get(start - STEP, []))
    first = frame_units(frames[start])
    routes = {}
    for tag, u in first.items():
        if not u[1] and u[2] in WORKERS:
            site = min(sites, key=lambda k: math.dist(sites[k], u[3:5]))
            routes[tag] = {
                "origin": site,
                "encounter": None,
                "arrival": None,
                "first_damage": None,
                "deliveries": [],
            }
    if Counter(r["origin"] for r in routes.values()) != {
        k: s["workers"] for k, s in setup.items()
    }:
        raise ValueError("starting worker cohorts disagree with replay")

    natural = sites["natural"]
    loaded = set()
    for tick in range(start, stop + 1, STEP):
        units = frame_units(frames[tick])
        hall = any(
            not u[1]
            and u[2] in HALLS
            and not u[6]
            and u[7]
            and math.dist(natural, u[3:5]) < 1
            for u in units.values()
        )
        for tag, row in routes.items():
            w = units.get(tag)
            if not w:
                loaded.discard(tag)
                continue
            if len(w) < 16 or type(w[15]) is not bool:
                raise ValueError("missing player cargo observation")
            old = before.get(tag)
            damaged = old is not None and w[8] < old[8]
            if damaged and row["first_damage"] is None:
                row["first_damage"] = tick
            # Retain the closest visible approach only as a fallback when
            # the worker did not target, take damage near or pass an enemy.
            prior = row["encounter"]
            if not prior or prior["evidence"] == "closest":
                event = contact(w, units, tick, damaged)
                if event and (
                    not prior
                    or event["evidence"] != "closest"
                    or event["distance"] < prior["distance"]
                ):
                    row["encounter"] = event
            d = math.dist(natural, w[3:5])
            if d <= 10 and row["arrival"] is None:
                row["arrival"] = tick
            if old and tick > start:
                if not old[15] and w[15] and d <= 10:
                    loaded.add(tag)
                if old[15] and not w[15]:
                    if tag in loaded and hall and d <= 4:
                        row["deliveries"].append(tick)
                    loaded.discard(tag)
        before = units

    for tag, row in routes.items():
        row["alive"] = tag in before
        event = row["encounter"]
        if event:
            pair = {
                "tags": [event["enemy"], tag],
                "loop": event["tick"],
                "target": first[tag][2],
            }
            event["leadup"] = leadup(pair, frames, include_contact=True)
    for site in sites:
        losses = sum(not r["alive"] and r["origin"] == site for r in routes.values())
        if losses != stats[site]["workers_lost"]:
            raise ValueError(f"last observed {site} survivors disagree with arena")
    main = [r for r in routes.values() if r["origin"] == "main"]
    return {
        "arrived": sum(r["arrival"] is not None for r in main),
        "delivered": sum(bool(r["deliveries"]) and r["alive"] for r in main),
        "repeated": sum(len(r["deliveries"]) >= 2 and r["alive"] for r in main),
        "resident_returns": sum(
            len(r["deliveries"]) for r in routes.values() if r["origin"] == "natural"
        ),
        "routes": routes,
    }
