"""Measure survival, return trips and reassignment after a mineral line attack."""

import math

from front_drill import checked_front, run_cases

MAP = "PersephoneAIE_v4.SC2Map"
SEED = 6791
HOME = [37.5, 34.5]
NORTH = (60.5, 56.5)
SOUTH = (65.5, 30.5)
WEST = (30.5, 61.5)
# Ultralove PvZ, loop 25200. Preserve the positions of the visible
# Ultralisks and Hydralisk relative to the Nexus. SC2 starts them at
# full health and resolves collisions. Exclude casters and air units.
HEAVY = [
    (109, -2.77, 5.18),
    (109, -4.21, 6.48),
    (109, -6.42, 6.71),
    (109, -5.50, 9.65),
    (107, -6.12, 8.21),
]
ASSAULTS = {
    "mixed": HEAVY,
    "approach": [(kind, dx - 4, dy + 4) for kind, dx, dy in HEAVY],
    "screened": HEAVY,
    "melee": HEAVY[:-1],
    "single": [(105, -2.77, 5.18)],
    "pair": [(105, -2.77, 5.18), (105, -4.21, 6.48)],
}
CASES = ("first", "full", "south", "light", "double", "covered", *ASSAULTS)
# Arena 5230268, loops 12208, 12224 and 12544. Positions only.
FIRST = [
    (48, 69.65, 49.25),
    (48, 68.04, 49.83),
    (48, 68.87, 47.89),
    (48, 68.01, 48.84),
    (51, 67.28, 49.34),
    (48, 69.19, 48.72),
    (48, 66.27, 49.86),
]
FULL = [
    (48, 66.15, 49.45),
    (51, 68.35, 49.29),
    (51, 67.9, 48.16),
    (48, 69.34, 48.8),
    (48, 66.28, 51.0),
    (48, 66.33, 50.11),
    (48, 65.89, 48.79),
    (48, 66.84, 48.99),
    (48, 69.15, 48.14),
    (48, 66.97, 49.77),
    (51, 67.7, 50.62),
    (48, 67.53, 48.97),
]
LATE = [
    (51, 75.85, 40.37),
    (48, 70.75, 39.39),
    (48, 73.13, 41.47),
    (48, 71.47, 40.52),
    (48, 71.61, 42.68),
    (51, 73.49, 42.99),
    (51, 75.51, 38.33),
    (48, 70.06, 42.65),
    (51, 76.08, 36.86),
    (48, 71.6, 38.87),
    (48, 71.15, 41.27),
    (48, 71.24, 43.29),
    (48, 73.22, 42.15),
    (51, 72.66, 40.69),
    (48, 70.57, 43.12),
    (51, 72.42, 42.96),
    (51, 71.27, 44.17),
    (48, 70.93, 42.56),
]


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown evacuation case")
    front = []

    def add(tick, ally, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    for base in (NORTH, SOUTH, WEST):
        add(8, True, 59, 1, *base)
    for x, y in (NORTH, SOUTH):
        add(12, True, 84, 16, x - 3, y - 3)
    if key == "covered":
        add(244, True, 74, 14, 60, 50)
    if key == "screened":
        add(244, True, 83, 6, SOUTH[0] - 4, SOUTH[1] + 1)
    attackers = {
        "first": FIRST,
        "south": LATE,
        "light": FULL[:1],
        "double": FULL + LATE,
    }.get(key, FULL)
    if key in ASSAULTS:
        attackers = [
            (kind, SOUTH[0] + dx, SOUTH[1] + dy) for kind, dx, dy in ASSAULTS[key]
        ]
    for kind, x, y in attackers:
        add(300, False, kind, 1, x, y)
    # The two simultaneous groups use one shared attack-move destination.
    return {
        "home": HOME,
        "natural": [62, 28] if key in ("south", "double", *ASSAULTS) else [57, 53],
        "focus": False,
        "advance": True,
        "front": front,
        "waves": [],
    }


def line(samples, center, *, worker=84, hall=59):
    before = {u[0] for u in samples[3]["units"]}
    miners = {
        u[0]
        for u in samples[4]["units"]
        if not u[1]
        and u[2] == worker
        and u[0] not in before
        and math.dist(u[3:5], center) < 12
    }
    at_raid = samples[75]["units"]
    halls = {
        u[0]
        for u in at_raid
        if not u[1] and u[2] == hall and math.dist(u[3:5], center) < 2
    }
    present = {u[0] for u in at_raid if math.dist(u[3:5], center) < 12}
    returning = {u[0] for s in samples[4:76] for u in s["units"] if u[7] in halls}
    if len(halls) != 1 or len(miners) != 16 or not miners <= returning & present:
        raise ValueError("expected sixteen working miners at the attacked line")
    grounded_halls = (18, 130, 132) if hall == 18 else (hall,)
    # The drill starts these halls completed. Study rows omit build progress,
    # so exclude new foundations and the original hall even if it relocates.
    receiving_halls = {
        u[0]
        for u in samples[4]["units"]
        if not u[1] and u[2] in grounded_halls and u[0] not in halls
    }
    near_receiving_hall = set()
    targeted_receiving_hall = set()
    arrivals = {}
    receivers = {}
    previous = {}
    departed = set()
    reentered = set()
    exits = set()
    reassigned = set()
    recovered = {}
    attackers = set()
    first_attack = None
    first_gather = None
    for s in samples[75:]:
        for c in s["commands"]:
            if c["code"] == 1 and c["ability"] == 3757:
                for tag in c["tags"]:
                    receivers[tag] = s["tick"]
            if c["code"] != 1 or c["ability"] not in (23, 3666):
                continue
            group = miners.intersection(c["tags"])
            if not group:
                continue
            if c["source"] == 7 and c["ability"] == 23:
                if not attackers:
                    first_attack = s["tick"]
                attackers.update(group)
            elif c["source"] == 7:
                if not exits:
                    first_gather = s["tick"]
                exits.update(group)
            elif c["source"] == 2**32 - 2 and c["ability"] == 3666:
                reassigned.update(group & exits)
        other = {
            u[0]: u
            for u in s["units"]
            if not u[1] and u[2] == hall and math.dist(u[3:5], center) > 15
        }
        grounded_receivers = {
            u[0]: u[3:5]
            for u in s["units"]
            if u[0] in receiving_halls
            and not u[1]
            and u[2] in grounded_halls
            and u[5] > 0
            and math.dist(u[3:5], center) > 15
        }
        for u in s["units"]:
            tag = u[0]
            if tag not in miners:
                continue
            # A cast alone does not prove that a worker arrived. Require a
            # jump between consecutive four-loop samples to the casting Nexus.
            if (
                tag in previous
                and math.dist(previous[tag], u[3:5]) > 10
                and any(
                    caster in other
                    and 0 < s["tick"] - tick <= 108
                    and math.dist(u[3:5], other[caster][3:5]) < 10
                    for caster, tick in receivers.items()
                )
            ):
                arrivals[tag] = s["tick"]
            distance = math.dist(u[3:5], center)
            if distance > 15:
                departed.add(tag)
                if u[5] > 0:
                    nearby = {
                        base
                        for base, xy in grounded_receivers.items()
                        if math.dist(u[3:5], xy) < 10
                    }
                    if nearby:
                        near_receiving_hall.add(tag)
                        # A first order target is evidence of directing the
                        # worker to the hall. The trace cannot verify deposits.
                        if u[7] in nearby:
                            targeted_receiving_hall.add(tag)
            if tag in departed and distance < 12:
                reentered.add(tag)
            if u[7] in other and math.dist(u[3:5], other[u[7]][3:5]) < 10:
                recovered.setdefault(tag, s["tick"])
        previous = {u[0]: u[3:5] for u in s["units"] if u[0] in miners}
    alive = {u[0] for u in samples[-1]["units"] if u[5] > 0}
    lost = miners - alive
    return {
        "original_survivors": len(alive & miners),
        "recall_arrivals": len(arrivals),
        "first_recall_arrival": min(arrivals.values(), default=None),
        "recall_survivors": len(alive.intersection(arrivals)),
        "hall_survived": bool(alive & halls),
        "ordered_to_attack": len(attackers),
        "first_attack_order": first_attack,
        "first_defensive_gather": first_gather,
        "ordered_out": len(exits),
        "lost_after_defensive_gather": len(exits - alive),
        "lost_without_defensive_gather": len(miners - exits - alive),
        "reassigned_after_escape": len(reassigned),
        "departed": len(departed),
        "reentered": len(reentered),
        "ever_near_receiving_hall": len(near_receiving_hall),
        "lost_after_near_receiving_hall": len(lost & near_receiving_hall),
        "lost_without_near_receiving_hall": len(lost - near_receiving_hall),
        "lost_after_targeting_nearby_receiving_hall": len(
            lost & targeted_receiving_hall
        ),
        "alive_with_other_return": len(alive.intersection(recovered)),
        "first_other_return": min(recovered.values(), default=None),
    }


def mineral_jobs(host):
    """Count mineral assignments at the endpoint, separately from actual income."""
    rows = [c for c in host.get("checkpoints", []) if c["tick"] == host["end_tick"]]
    if not rows:
        return None
    if len(rows) != 1:
        raise ValueError("ambiguous final mining checkpoint")
    covered = surplus = open_jobs = travelling = 0
    seen = set()
    for base in rows[0]["bases"]:
        assigned, ideal, moving = (base[k] for k in ("assigned", "ideal", "in_transit"))
        if (
            any(type(n) is not int or n < 0 for n in (assigned, ideal, moving))
            or moving > assigned
            or base["base"] in seen
        ):
            raise ValueError("invalid final mining census")
        seen.add(base["base"])
        covered += min(assigned - moving, ideal)
        surplus += max(assigned - ideal, 0)
        open_jobs += max(ideal - assigned, 0)
        travelling += moving
    return {
        "present_within_ideal": covered,
        "assigned_above_ideal": surplus,
        "unassigned": open_jobs,
        "in_transit": travelling,
    }


def review(path, limit, hashes):
    host, game, samples, _ = checked_front(
        path, limit, hashes, scenario(path.stem), arena=MAP, seed=SEED, race="Protoss"
    )
    losses = [k[2] for k in game["kills"] if k[1] == host["player_id"]]
    return {
        "case": path.stem,
        "limit": limit,
        "recall_casts": [
            s["tick"]
            for s in samples
            for c in s["commands"]
            if c["code"] == 1 and c["ability"] == 3757
        ],
        "north": line(samples, NORTH),
        "south": line(samples, SOUTH),
        "probe_losses": losses.count("Probe"),
        "nexus_losses": losses.count("Nexus"),
        "minerals": host["score"]["collected_minerals"],
        "mineral_jobs": mineral_jobs(host),
        "first_difference": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Protoss",
        cases=CASES,
        limits=(896, 1408),
    )
