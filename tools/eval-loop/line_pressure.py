"""Compare miner survival, continued mining and base defense under sustained raids.

Compare cumulative totals only across runs with the same end tick.
"""

from collections import Counter
from math import dist

from evacuation_drill import HOME, MAP, NORTH, SEED, SOUTH, WEST, line
from front_drill import checked_front, run_cases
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
REAPER_RAIDS = {
    f"{prefix}-{variant}": (site, post)
    for prefix, site, other in (
        ("reaper", "north", "south"),
        ("cross", "south", "north"),
    )
    for variant, post in (("alone", None), ("near", site), ("away", other))
}
CASES = {
    "air": AIR,
    "far": [(55, 4, 66, 66)],
    "pair": [(55, 2, 49, 56)],
    "solo": [(55, 1, 49, 56)],
    "flank": [(55, 4, 49, 54)],
    "mixed": PACK,
    "side": [(105, 14, 74, 59), (110, 6, 73, 61)],
    "screen": [(105, 10, 47, 54), (110, 6, 48, 57)],
    "guard": AIR,
    "reserve": AIR,
    "thin": PACK,
    "held": PACK,
    "two": AIR + [(105, 12, 75, 29), (110, 5, 73, 30)],
    "both": [front[0] for front in AIR_FRONTS.values()],
    **{key: [(49, 2, 47, 54)] for key in REAPER_RAIDS},
    **{key: [AIR_FRONTS[site][0] for site in sites] for key, sites in MOBILE.items()},
}


def reserve_scale(key):
    return 2 if key == "mobile-both-24" else 1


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
    for wave in CASES[key]:
        add(RAID_TICK, False, *wave)
    if key in REAPER_RAIDS:
        site, post = REAPER_RAIDS[key]
        add(RESERVE_TICK, True, 48, 6, *MARINE_POSTS["north"])
        if post:
            add(RETURN_TICK - 12, True, 48, 6, *MARINE_POSTS[post])
        if site == "north":
            add(RETURN_TICK, False, 49, 8, 47, 54)
            add(RETURN_TICK, False, 53, 2, 48, 57)
        else:
            add(RETURN_TICK, False, 49, 8, 75, 29)
            add(RETURN_TICK, False, 53, 2, 73, 30)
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
    if key in REAPER_RAIDS and REAPER_RAIDS[key][0] == "south":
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


def review(path, limit, hashes):
    mobile = path.stem in MOBILE
    h, game, samples, evidence = checked_front(
        path,
        limit,
        hashes,
        scenario(path.stem),
        arena=MAP,
        seed=SEED,
        race="Terran",
        allow_terminal=mobile,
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
        "charged": h["stats"]["charged_events"],
        "first_change": (h.get("shadow", {}).get("first_difference") or {}).get("tick"),
    }

    if mobile:
        result["end_tick"] = h["end_tick"]
        result["result"] = h["result"]
        result["mobile_response"] = mobile_response(
            samples, path.stem, evidence.get("advance_targets", [])
        )
    if path.stem in REAPER_RAIDS:
        deaths = [(k[0], k[2]) for k in game["kills"] if k[1] == h["player_id"]]
        result["return_raid"] = return_raid(samples, path.stem, deaths)
    return result


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Terran",
        cases=tuple(CASES),
        limits=(896, 1408, 2016),
    )
