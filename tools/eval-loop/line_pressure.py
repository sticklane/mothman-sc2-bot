"""Compare miner survival, continued mining and base defense under sustained raids.

Compare cumulative totals only across runs with the same end tick.
"""

import argparse
import sys
from collections import Counter
from math import dist
from pathlib import Path

from clips import _streams
from evacuation_drill import HOME, MAP, NORTH, SEED, SOUTH, WEST, line, mineral_jobs
from front_drill import checked_front, run_cases
from pair_events import tag as tracker_tag
from replay_losses import completed_hall_losses

# Pylon 5239779 had repeated Banshee attacks on SCVs. Magannatha 5239775
# had mixed Zergling and Roach attacks on successive lines. These are
# synthetic approaches on Persephone, with a scripted attack move, no
# cloak and no upgrades. Two working lines and a third refuge use SC2
# mineral and gas layouts. The guest can also spawn off-race units.
AIR = [(55, 4, 52, 64)]
PACK = [(105, 12, 75, 55), (110, 5, 72, 52)]
RAID_TICK = 300
RESERVE_TICK = 288
RESERVE = [(48, 6, 58, 42), (48, 6, 55, 44)]
AIR_FRONTS = {
    "north": ((55, 3, 49, 56), [63, 57], NORTH),
    "south": ((55, 3, 68, 21), [64, 33], SOUTH),
}
MOBILE = {
    "mobile-north": ("north",),
    "mobile-south": ("south",),
    "mobile-both": ("north", "south"),
    "mobile-both-24": ("north", "south"),
}
# Pylon 5238597. The second raid can return to the original line or
# follow evacuating workers. The first squad stays under bot control.
RETURN_TICK = 720
MARINE_POSTS = {"north": (60, 52), "south": (60, 34)}
LIGHT_RAIDS = {"cross-four": 4, "cross-six": 6}
REAPER_RAIDS = {
    f"{prefix}-{variant}": (site, post)
    for prefix, site, other in (
        ("reaper", "north", "south"),
        ("cross", "south", "north"),
    )
    for variant, post in (("alone", None), ("near", site), ("away", other))
}
REAPER_RAIDS.update(dict.fromkeys(LIGHT_RAIDS, ("south", None)))
# In reaper-away, two Hellions covered the north geyser while three
# successive builders died trying it. Cover the west choice as well.
GAS_RAID = "covered-gas"
GAS_TICK = 1696
REAPER_RAIDS[GAS_RAID] = REAPER_RAIDS["reaper-away"]
RESCUE_TICK = 1416
RESCUE_COUNT = 30
RESCUE_LIMIT = 2464
RESCUE_CASES = {
    f"{key}-rescue": key
    for key in ("cross-alone", "cross-near", "reaper-alone", "reaper-near")
}
RECLAIM_COUNT = 18
RECLAIM_CASES = {
    f"{prefix}-{variant}": f"{prefix}-alone"
    for prefix in ("cross", "reaper")
    for variant in ("free", "busy")
}
RECLAIM_APPROACHES = {"north": (47, 54), "south": (75, 29)}
# Torches 5239785, loop 17540. One working line had 13 Marines and
# the other had none. Recreate that initial imbalance on Persephone
# with time for the bot to move defenders before either ground raid.
GROUND_RESERVE_TICK = 80
GROUND_FRONTS = {"north": ((57, 53), NORTH), "south": ((64, 33), SOUTH)}
# Approach north from the east plateau. The western approach paths
# around the cliff and through the south line on the way north.
GROUND_APPROACHES = {"north": (70, 56), "south": (75, 29)}
GROUND_RAIDS = {
    "roach-north": {"north": (110, 3)},
    "roach-south": {"south": (110, 3)},
    "roach-both": {"north": (110, 3), "south": (110, 3)},
    "bane-north": {"north": (9, 6)},
    "bane-roach": {"north": (9, 6), "south": (110, 3)},
}
GROUND_RAIDS.update({f"{key}-24": raids for key, raids in GROUND_RAIDS.items()})
LIMITS = (896, 1408, 2016, RESCUE_LIMIT)
# Keep both working lines and the empty refuge fixed. Change which
# approaches cut off the route to the empty line, and vary firepower.
EXIT_RAIDS = {
    f"exit-{side}-{size}": [(55, size, x, y)]
    for side, x, y in (("nw", 56, 67), ("n", 63, 67), ("ne", 68, 65), ("e", 71, 60))
    for size in (2, 4)
}
EXIT_RAIDS["exit-north"] = [(55, 2, 60, 67)]
EXIT_RESCUES = {f"{key}-rescue": key for key in EXIT_RAIDS}
# Keep the original side attack as the center case. A small offset at
# the ridge changes when the two parts of the wave first come into view.
TURN_RAIDS = {
    f"turn-{y}": [(105, 14, 74, y), (110, 6, 73, y + 2)]
    for y in range(54, 64)
    if y != 59
}
LIMITED_CASES = RESCUE_CASES | RECLAIM_CASES | EXIT_RESCUES
CASES = {
    "air": AIR,
    "far": [(55, 4, 66, 66)],
    "pair": [(55, 2, 49, 56)],
    "solo": [(55, 1, 49, 56)],
    "pursuit": [(49, 1, 49, 56)],
    "pursuit-pair": [(49, 2, 49, 56)],
    "flank": [(55, 4, 49, 54)],
    "mixed": PACK,
    "side": [(105, 14, 74, 59), (110, 6, 73, 61)],
    **TURN_RAIDS,
    "screen": [(105, 10, 47, 54), (110, 6, 48, 57)],
    "guard": AIR,
    "reserve": AIR,
    "thin": PACK,
    "held": PACK,
    "two": AIR + [(105, 12, 75, 29), (110, 5, 73, 30)],
    "both": [front[0] for front in AIR_FRONTS.values()],
    **EXIT_RAIDS,
    **{key: EXIT_RAIDS[parent] for key, parent in EXIT_RESCUES.items()},
    **{
        key: [(49, 2, 47, 54)] for key in (*REAPER_RAIDS, *RESCUE_CASES, *RECLAIM_CASES)
    },
    **{key: [AIR_FRONTS[site][0] for site in sites] for key, sites in MOBILE.items()},
    **{
        key: [(*wave, *GROUND_APPROACHES[site]) for site, wave in raids.items()]
        for key, raids in GROUND_RAIDS.items()
    },
}


def reserve_scale(key):
    return 2 if key == "mobile-both-24" else 1


def ground_marine_count(key):
    return 24 if key.endswith("-24") else 13


def scenario(key):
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
        add(8, True, 18, 1, *base)
    for x, y in (NORTH, SOUTH):
        add(12, True, 45, 16, x - 3, y - 3)
    if key in ("guard", "reserve", "held", "thin"):
        n = {"guard": 16, "reserve": 16, "held": 32, "thin": 1}[key]
        add(260, True, 48, n, 60, 34 if key == "reserve" else 52)
    sites = MOBILE.get(key, ())
    if sites:
        for kind, count, x, y in RESERVE:
            add(RESERVE_TICK, True, kind, count * reserve_scale(key), x, y)
    if key in GROUND_RAIDS:
        add(
            GROUND_RESERVE_TICK,
            True,
            48,
            ground_marine_count(key),
            *MARINE_POSTS["north"],
        )
    for wave in CASES[key]:
        add(RAID_TICK, False, *wave)
    raid = LIMITED_CASES.get(key, key)
    if key in EXIT_RESCUES:
        add(RESCUE_TICK, True, 48, RESCUE_COUNT, *MARINE_POSTS["north"])
    if raid in REAPER_RAIDS:
        site, post = REAPER_RAIDS[raid]
        add(RESERVE_TICK, True, 48, 6, *MARINE_POSTS["north"])
        if post:
            add(RETURN_TICK - 12, True, 48, 6, *MARINE_POSTS[post])
        if site == "north":
            add(RETURN_TICK, False, 49, 8, 47, 54)
            add(RETURN_TICK, False, 53, 2, 48, 57)
        elif raid in LIGHT_RAIDS:
            add(RETURN_TICK, False, 49, LIGHT_RAIDS[raid], 75, 29)
        else:
            add(RETURN_TICK, False, 49, 8, 75, 29)
            add(RETURN_TICK, False, 53, 2, 73, 30)
        if key in RESCUE_CASES:
            add(RESCUE_TICK, True, 48, RESCUE_COUNT, *MARINE_POSTS[site])
        if key == GAS_RAID:
            for x, y in [
                (54.18, 60.23),
                (55.47, 59.10),
                (24.18, 61.23),
                (25.47, 60.10),
            ]:
                add(GAS_TICK, False, 53, 1, x, y)
        if key in RECLAIM_CASES:
            other = "south" if site == "north" else "north"
            add(RESCUE_TICK, True, 48, RECLAIM_COUNT, *MARINE_POSTS[other])
            if key.endswith("-busy"):
                add(RESCUE_TICK, False, 49, 6, *RECLAIM_APPROACHES[other])
        front.sort(key=lambda row: row["tick"])
    spec = {
        "home": HOME,
        "natural": [57, 53],
        "focus": False,
        "advance": True,
        "front": front,
        "waves": [],
    }
    if sites:
        spec["natural"] = AIR_FRONTS[sites[0]][1]
        if len(sites) > 1:
            spec["advance_points"] = [AIR_FRONTS[site][1] for site in sites[1:]]
    if key in GROUND_RAIDS:
        spec["natural"] = list(GROUND_FRONTS["north"][0])
        spec["advance_points"] = [list(GROUND_FRONTS["south"][0])]
    if (raid in REAPER_RAIDS and REAPER_RAIDS[raid][0] == "south") or (
        key in RECLAIM_CASES and key.endswith("-busy")
    ):
        spec["advance_points"] = [[64, 33]]
    return spec


def raid_groups(samples, sites, orders):
    if len(sites) == 1:
        return {
            sites[0]: {
                u[0]
                for sample in samples[RAID_TICK // 4 :]
                for u in sample["units"]
                if u[1] and u[2] == 55
            }
        }
    destinations = {tuple(AIR_FRONTS[site][1]): site for site in sites}
    groups = {site: set() for site in sites}
    origins = {
        u[0]: u[3:5]
        for u in samples[RAID_TICK // 4 + 1]["units"]
        if u[1] and u[2] == 55
    }
    seen = set()
    for tick, tag, point in orders:
        point = tuple(point)
        if (
            tick != RAID_TICK + 4
            or tag <= 0
            or tag in seen
            or point not in destinations
            or (
                tag in origins
                and point != min(destinations, key=lambda p: dist(origins[tag], p))
            )
        ):
            raise ValueError("unexpected mobile raid destination")
        seen.add(tag)
        groups[destinations[point]].add(tag)
    if not origins.keys() <= seen or any(
        len(tags) != AIR_FRONTS[site][0][1] for site, tags in groups.items()
    ):
        raise ValueError("missing mobile raid destinations")
    return groups


def mobile_response(samples, key, orders):
    before = {u[0] for u in samples[RESERVE_TICK // 4]["units"]}
    starts = {
        u[0]: u[3:5]
        for u in samples[RESERVE_TICK // 4 + 1]["units"]
        if not u[1] and u[2] == 48 and u[0] not in before
    }
    actors = set(starts)
    if len(actors) != reserve_scale(key) * sum(group[1] for group in RESERVE):
        raise ValueError("missing mobile reserve Marines")
    # SC2 can relocate a scripted group to the far side of a cliff.
    if any(min(dist(p, g[2:]) for g in RESERVE) > 4 for p in starts.values()):
        raise ValueError("displaced mobile reserve")
    groups = raid_groups(samples, MOBILE[key], orders)
    return {
        site: response_at_hall(
            samples[RAID_TICK // 4 :], AIR_FRONTS[site][2], actors, tags
        )
        for site, tags in groups.items()
    }


def ground_raiders(samples, key, orders):
    raids = GROUND_RAIDS[key]
    destinations = {point: site for site, (point, _) in GROUND_FRONTS.items()}
    first_seen = {}
    for sample in samples[RAID_TICK // 4 :]:
        for u in sample["units"]:
            if u[1] and u[2] in (9, 110):
                first_seen.setdefault(u[0], (sample["tick"], u[2], u[3:5]))

    groups = {site: set() for site in GROUND_FRONTS}
    seen = set()
    for tick, tag, point in orders:
        point = tuple(point)
        site = destinations.get(point)
        if tick != RAID_TICK + 4 or tag <= 0 or tag in seen or site not in raids:
            raise ValueError("unexpected ground raid destination")
        if tag in first_seen:
            visible_tick, kind, xy = first_seen[tag]
            if (
                visible_tick < tick
                or kind != raids[site][0]
                or (
                    visible_tick == tick
                    and point != min(destinations, key=lambda p: dist(xy, p))
                )
            ):
                raise ValueError(
                    "ground raid destination disagrees with initial sighting"
                )
        seen.add(tag)
        groups[site].add(tag)
    if not first_seen.keys() <= seen or any(
        len(groups[site]) != count for site, (_, count) in raids.items()
    ):
        raise ValueError("missing ground raid destinations")
    # A command aimed at north can path through the south line. Check
    # every original attacker, including stragglers hidden by the cliff.
    for site, tags in groups.items():
        center = GROUND_FRONTS[site][1]
        for tag in tags:
            sighting = first_seen.get(tag)
            if (
                sighting is None
                or sighting[0] > RAID_TICK + 12
                or dist(sighting[2], center) >= 12
            ):
                raise ValueError(
                    f"ground raid did not appear near the {site} line at spawn"
                )
    return groups


def ground_response(samples, key, orders):
    reserve = GROUND_RESERVE_TICK // 4
    before = {u[0] for u in samples[reserve]["units"]}
    initial = {
        u[0]: u
        for u in samples[reserve + 1]["units"]
        if not u[1] and u[2] == 48 and u[0] not in before and u[5] > 0
    }
    if len(initial) != ground_marine_count(key) or any(
        dist(u[3:5], MARINE_POSTS["north"]) > 4 for u in initial.values()
    ):
        raise ValueError("missing or displaced ground reserve Marines")
    actors = set(initial)
    groups = ground_raiders(samples, key, orders)
    pre_raid = samples[RAID_TICK // 4]
    response = {}
    for site, (_, center) in GROUND_FRONTS.items():
        raiders = groups[site]
        first_visible = next(
            (
                sample["tick"]
                for sample in samples[RAID_TICK // 4 + 1 :]
                if any(u[1] and u[0] in raiders for u in sample["units"])
            ),
            None,
        )
        local = response_at_hall(samples[reserve + 1 :], center, actors, raiders)
        response[site] = {
            "scripted_raiders": len(raiders),
            "first_visible_raider": first_visible,
            "reserve_at_raid_spawn": sum(
                u[0] in actors and u[5] > 0 and dist(u[3:5], center) < 10
                for u in pre_raid["units"]
            ),
            **local,
        }
    return response


def response_at_hall(samples, center, actors, raiders):
    halls = {
        u[0]
        for u in samples[0]["units"]
        if not u[1] and u[2] == 18 and dist(u[3:5], center) < 2
    }
    previous = {}
    present = set()
    contacted = set()
    first_presence = first_order = first_contact = first_threat = hall_lost = None

    for sample in samples:
        tick = sample["tick"]
        units = {u[0]: u for u in sample["units"] if u[5] > 0}
        local = {tag for tag, u in units.items() if dist(u[3:5], center) < 10}
        threats = {
            tag
            for tag in raiders.intersection(units)
            if dist(units[tag][3:5], center) < 12
        }
        if threats and first_threat is None:
            first_threat = tick
        if halls and not halls.intersection(units) and hall_lost is None:
            hall_lost = tick
        here = actors & local
        if here and first_presence is None:
            first_presence = tick
        present.update(here)

        # A command to an assigned raider still counts if it moved past the hall.
        if first_order is None and any(
            c["code"] == 1
            and c["ability"] in (16, 23, 3674, 3794)
            and actors.intersection(c["tags"])
            and (
                c.get("target") in raiders | halls
                or (c.get("point") is not None and dist(c["point"], center) < 10)
            )
            for c in sample["commands"]
        ):
            first_order = tick

        # Marines can fire across cliffs from outside the hall perimeter.
        # A cooldown rise near a raider suggests a shot but cannot identify
        # its target. The distance here is a center-to-center proxy.
        firing = {
            tag
            for tag in previous.keys() & units.keys()
            if units[tag][6] > previous[tag]
            and any(dist(units[tag][3:5], units[enemy][3:5]) < 6 for enemy in threats)
        }
        if firing and first_contact is None:
            first_contact = tick
        contacted.update(firing)
        previous = {tag: units[tag][6] for tag in actors.intersection(units)}

    return {
        "first_raider_presence": first_threat,
        "first_reserve_presence": first_presence,
        "first_reserve_order": first_order,
        "first_reserve_contact": first_contact,
        "first_hall_missing": hall_lost,
        "reserve_in_contact": len(contacted),
        "reserve_visitors": len(present),
        "reserve_visitor_survivors": len(present.intersection(units)),
        "reserve_contact_survivors": len(contacted.intersection(units)),
        "reserve_survivors_total": len(actors.intersection(units)),
    }


def return_raid(samples, key, deaths):
    site, post = REAPER_RAIDS[key]
    center = NORTH if site == "north" else SOUTH
    start = RETURN_TICK // 4

    def marines(tick, position):
        before = {u[0] for u in samples[tick // 4]["units"]}
        group = {
            u[0]
            for u in samples[tick // 4 + 1]["units"]
            if not u[1]
            and u[2] == 48
            and u[0] not in before
            and dist(u[3:5], MARINE_POSTS[position]) <= 4
        }
        if len(group) != 6:
            raise ValueError("missing or displaced Marine squad")
        return group

    first = marines(RESERVE_TICK, "north")
    reserve = marines(RETURN_TICK - 12, post) if post else set()
    survivors = {u[0] for u in samples[start]["units"] if not u[1] and u[5] > 0}
    threats = {
        u[0]
        for sample in samples[start:]
        for u in sample["units"]
        if u[1] and u[2] in (49, 53)
    }
    # Debug spawns follow the observation at RETURN_TICK. Include deaths
    # on that frame in the first engagement.
    return {
        "site": site,
        "first_squad_remaining": len(first & survivors),
        "first_losses": Counter(kind for t, kind in deaths if t <= RETURN_TICK),
        "later_losses": Counter(kind for t, kind in deaths if t > RETURN_TICK),
        "first_squad": response_at_hall(samples[start:], center, first, threats),
        "reserve": response_at_hall(samples[start:], center, reserve, threats),
    }


def check_rescue(samples, site, count=RESCUE_COUNT):
    before, after = samples[RESCUE_TICK // 4 : RESCUE_TICK // 4 + 2]
    prior = {u[0] for u in before["units"]}
    arrivals = [
        u for u in after["units"] if not u[1] and u[2] == 48 and u[0] not in prior
    ]
    tags = {u[0] for u in arrivals}
    if (
        len(arrivals) != count
        or len(tags) != count
        or any(u[5] <= 0 or dist(u[3:5], MARINE_POSTS[site]) > 4 for u in arrivals)
    ):
        raise ValueError("missing or displaced rescue Marines")
    return tags


def reclaim_raiders(samples, site, other, busy, orders):
    first_seen = {}
    for sample in samples[RAID_TICK // 4 :]:
        for u in sample["units"]:
            if u[1] and u[2] in (49, 53):
                first_seen.setdefault(u[0], sample["tick"])

    groups = {"north": set(), "south": set()}
    # The north-only script does not log destinations when there is no choice.
    if site == "north" and not busy:
        if orders:
            raise ValueError("unexpected reclaim raid destinations")
        groups["north"] = set(first_seen)
        return groups

    destinations = {(57, 53): "north", (64, 33): "south"}
    waves = {RAID_TICK + 4: ("north", 2), RETURN_TICK + 4: (site, 10)}
    if busy:
        waves[RESCUE_TICK + 4] = (other, 6)

    counts = Counter()
    seen = set()
    for tick, tag, point in orders:
        target = destinations.get(tuple(point))
        if (
            tick not in waves
            or target != waves[tick][0]
            or type(tag) is not int
            or tag <= 0
            or tag in seen
            or first_seen.get(tag, tick) < tick
        ):
            raise ValueError("unexpected reclaim raid destination")
        counts[tick] += 1
        seen.add(tag)
        groups[target].add(tag)
    if counts != {tick: count for tick, (_, count) in waves.items()} or not (
        first_seen.keys() <= seen
    ):
        raise ValueError("missing reclaim raid destinations")
    return groups


def reclaim_routes(samples, squad):
    """Count accepted, immediate point attacks and pre-arrival switches per Marine.

    Arrival uses sampled positions in the same 10-unit hall perimeter as the
    response metric, or within 6 units of an outside point. Tactical moves and
    unit-target attacks can interrupt travel but do not change the last recorded
    destination. A switch can be a justified response to newly visible enemies.
    """
    lines = {"north": NORTH, "south": SOUTH}
    sent = {site: set() for site in (*lines, "outside")}
    pending = {}
    point_attacks = premature_switches = 0

    for sample in samples:
        positions = {
            u[0]: u[3:5] for u in sample["units"] if u[0] in squad and u[5] > 0
        }
        pending = {
            tag: (site, center, radius)
            for tag, (site, center, radius) in pending.items()
            if tag in positions and dist(positions[tag], center) >= radius
        }
        for cmd in sample["commands"]:
            if (
                cmd["code"] != 1
                or cmd["ability"] not in (23, 3674)
                or cmd.get("queue")
                or cmd.get("target") is not None
                or (point := cmd.get("point")) is None
                or not (actors := squad.intersection(cmd["tags"], positions))
            ):
                continue
            site = next(
                (name for name, center in lines.items() if dist(point, center) < 10),
                "outside",
            )
            center, radius = (point, 6) if site == "outside" else (lines[site], 10)
            point_attacks += 1
            sent[site].update(actors)
            for tag in actors:
                if tag in pending and pending[tag][0] != site:
                    premature_switches += 1
                if dist(positions[tag], center) >= radius:
                    pending[tag] = site, center, radius
                else:
                    pending.pop(tag, None)

    return {
        "point_attack_commands": point_attacks,
        "marines_by_destination": {site: len(tags) for site, tags in sent.items()},
        "premature_switches": premature_switches,
    }


def reclaim_response(samples, key, orders):
    site = REAPER_RAIDS[RECLAIM_CASES[key]][0]
    other = "south" if site == "north" else "north"
    squad = check_rescue(samples, other, RECLAIM_COUNT)
    groups = reclaim_raiders(samples, site, other, key.endswith("-busy"), orders)
    late = samples[RESCUE_TICK // 4 + 1 :]
    first_move = next(
        (
            {"tick": sample["tick"], "point": cmd["point"], "marines": len(actors)}
            for sample in late
            for cmd in sample["commands"]
            if cmd["code"] == 1
            and cmd["ability"] in (16, 23, 3674, 3794)
            and cmd.get("point") is not None
            and (actors := squad.intersection(cmd["tags"]))
        ),
        None,
    )
    return {
        "spawn_post": other,
        "first_move": first_move,
        "routes": reclaim_routes(late, squad),
        **{
            post: response_at_hall(late, center, squad, groups[post])
            for post, center in (("north", NORTH), ("south", SOUTH))
        },
    }


def hall_recovery(samples, center, host, game, *, allow_missing_checkpoint=False):
    # The initial debug spawn is observed four loops after its request.
    initial = samples[3]
    halls = [
        u
        for u in initial["units"]
        if not u[1] and u[2] == 18 and u[5] > 0 and dist(u[3:5], center) < 2
    ]
    if len(halls) != 1 or halls[0][0] <= 0:
        raise ValueError("expected one original Command Center")
    tag = halls[0][0]
    xy = halls[0][3:5]
    index = (tag & 0xFFFFFFFF) >> 18
    records = [
        row
        for row in game["buildings"]
        if row[1] == host["player_id"]
        and row[2] == "CommandCenter"
        and tuple(row[3:5]) == tuple(map(int, xy))
        and row[5] is not None
        and row[5] <= initial["tick"]
        and row[7] == index
    ]
    if len(records) != 1:
        raise ValueError(
            "missing or ambiguous tracker record for original Command Center"
        )
    death = records[0][6]

    flights = []
    state = "grounded"
    disappearance = None
    for sample in samples[3:]:
        tick = sample["tick"]
        current = [u for u in sample["units"] if u[0] == tag]
        if len(current) > 1:
            raise ValueError("ambiguous original Command Center observation")
        if not current:
            if state != "dead":
                disappearance = tick
            state = "dead"
            continue
        unit = current[0]
        if (
            state == "dead"
            or unit[1]
            or unit[5] <= 0
            or unit[2] not in (18, 36, 130, 132, 134)
        ):
            raise ValueError("inconsistent original Command Center observation")
        if unit[2] in (36, 134):
            if state == "grounded":
                flights.append(
                    {
                        "takeoff": tick,
                        "landing": None,
                        "landing_xy": None,
                        "first_scv_order": None,
                    }
                )
            state = "airborne"
        else:
            if state == "airborne":
                flights[-1].update(landing=tick, landing_xy=unit[3:5])
            state = "grounded"
            if (
                flights
                and flights[-1]["first_scv_order"] is None
                and any(
                    c["code"] == 1 and c["ability"] == 524 and tag in c["tags"]
                    for c in sample["commands"]
                )
            ):
                flights[-1]["first_scv_order"] = tick

    cutoff = samples[-1]["tick"]
    if (death is None) != (disappearance is None) or (
        death is not None and not disappearance - 4 <= death <= disappearance
    ):
        raise ValueError(
            "tracker death disagrees with original Command Center observations"
        )
    checkpoints = [c for c in host["checkpoints"] if c["tick"] == cutoff]
    if not checkpoints and allow_missing_checkpoint:
        assigned = None
    elif len(checkpoints) != 1:
        raise ValueError("missing or ambiguous cutoff mining checkpoint")
    else:
        assignment = [
            b["assigned"] for b in checkpoints[0]["bases"] if b["base"] == tag
        ]
        if len(assignment) != (state == "grounded") or any(
            type(n) is not int or n < 0 for n in assignment
        ):
            raise ValueError(
                "cutoff mining checkpoint disagrees with original Command Center"
            )
        assigned = sum(assignment)
    return {
        "tag": tag,
        "flights": flights,
        "death": death,
        "state_at_cutoff": state,
        "assigned_at_cutoff": assigned,
        "operating_at_cutoff": (
            None if assigned is None else state == "grounded" and assigned > 0
        ),
    }


def scv_births(events, side, hall, landing, cutoff):
    """Follow the original producer through the final landing, including tag reuse."""
    return [
        event["_gameloop"]
        for event in events
        if event["_event"].endswith(".SUnitBornEvent")
        and event.get("m_unitTypeName") == b"SCV"
        and event.get("m_controlPlayerId") == side
        and tracker_tag(event, "m_creatorUnit") == (hall & 0xFFFFFFFF)
        and landing <= event["_gameloop"] <= cutoff
    ]


def refinery_orders(samples, game, side):
    orders = [
        (frame["tick"], c)
        for frame in samples
        for c in frame["commands"]
        if c["ability"] == 320 and c["code"] == 1
    ]
    return {
        "orders": len(orders),
        "builders": len({tag for _, c in orders for tag in c["tags"]}),
        "geysers": len({c["target"] for _, c in orders}),
        "first_order": orders[0][0] if orders else None,
        "first_foundation": min(
            (
                tick
                for tick, owner, kind, *_ in game["buildings"]
                if owner == side and kind == "Refinery" and tick
            ),
            default=None,
        ),
    }


def review(path, limit, hashes):
    key = path.stem
    if key == GAS_RAID and limit <= GAS_TICK:
        raise ValueError("covered-gas requires at least 2016 loops")
    if key in LIMITED_CASES and limit != RESCUE_LIMIT:
        raise ValueError(f"rescue cases require --limit {RESCUE_LIMIT}")
    raid = LIMITED_CASES.get(key, key)
    mobile = key in MOBILE
    ground = key in GROUND_RAIDS
    h, game, samples, evidence = checked_front(
        path,
        limit,
        hashes,
        scenario(path.stem),
        arena=MAP,
        seed=SEED,
        race="Terran",
        allow_terminal=mobile or ground,
    )
    result = {
        "case": path.stem,
        "limit": limit,
        "north": line(samples, NORTH, worker=45, hall=18),
        "south": line(samples, SOUTH, worker=45, hall=18),
        "completed_halls_lost": len(completed_hall_losses(game, h["player_id"])),
        "losses": Counter(k[2] for k in game["kills"] if k[1] == h["player_id"]),
        "kills": Counter(k[2] for k in game["kills"] if k[1] != h["player_id"]),
        "minerals": h["score"]["collected_minerals"],
        "mineral_jobs": mineral_jobs(h),
        "charged": h["stats"]["charged_events"],
        "first_change": (h.get("shadow", {}).get("first_difference") or {}).get("tick"),
    }

    if mobile or ground:
        result["end_tick"] = h["end_tick"]
        result["result"] = h["result"]
    if mobile:
        result["mobile_response"] = mobile_response(
            samples, path.stem, evidence.get("advance_targets", [])
        )
    if ground:
        result["ground_response"] = ground_response(
            samples, key, evidence.get("advance_targets", [])
        )
        result["hall_recovery"] = {
            site: hall_recovery(
                samples,
                center,
                h,
                game,
                allow_missing_checkpoint=h["result"] != "Limit",
            )
            for site, (_, center) in GROUND_FRONTS.items()
        }
    if raid in EXIT_RAIDS:
        if key in EXIT_RESCUES:
            check_rescue(samples, "north")
        recovery = hall_recovery(samples, NORTH, h, game)
        result["hall_recovery"] = recovery
        flights = recovery["flights"]
        if flights and flights[-1]["landing"] is not None:
            with _streams(Path(h["replay_path"])) as (archive, _, protocol):
                events = protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
                recovery["scv_births_after_last_landing"] = scv_births(
                    events,
                    h["player_id"],
                    recovery["tag"],
                    flights[-1]["landing"],
                    limit,
                )
    if raid in REAPER_RAIDS:
        site = REAPER_RAIDS[raid][0]
        if key == GAS_RAID:
            result["refinery"] = refinery_orders(samples, game, h["player_id"])
        if key in RESCUE_CASES:
            check_rescue(samples, site)
        center = NORTH if site == "north" else SOUTH
        deaths = [(k[0], k[2]) for k in game["kills"] if k[1] == h["player_id"]]
        result["return_raid"] = return_raid(samples, raid, deaths)
        result["hall_recovery"] = hall_recovery(samples, center, h, game)
    if key in RECLAIM_CASES:
        result["reclaim_response"] = reclaim_response(
            samples, key, evidence.get("advance_targets", [])
        )
    return result


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    selector = argparse.ArgumentParser(add_help=False)
    selector.add_argument("--cases", nargs="+")
    selector.add_argument("--limit", type=int, default=LIMITS[0])
    args, _ = selector.parse_known_args(argv)
    if args.cases is None:
        argv.extend(
            [
                "--cases",
                *(
                    key
                    for key in CASES
                    if key not in LIMITED_CASES
                    and key not in GROUND_RAIDS
                    and key not in EXIT_RAIDS
                    and key not in TURN_RAIDS
                    and key != GAS_RAID
                ),
            ]
        )
    elif any(key in LIMITED_CASES for key in args.cases) and args.limit != RESCUE_LIMIT:
        selector.error(f"rescue cases require --limit {RESCUE_LIMIT}")
    elif GAS_RAID in args.cases and args.limit <= GAS_TICK:
        selector.error("covered-gas requires at least 2016 loops")
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Terran",
        cases=tuple(CASES),
        limits=LIMITS,
        argv=argv,
    )


if __name__ == "__main__":
    main()
