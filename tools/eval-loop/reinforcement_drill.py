"""Check when a rush retries against a reinforced position."""

import argparse
from collections import Counter
from functools import partial
from itertools import pairwise
from math import dist

from front_drill import checked_front, run_cases

MAPS = {
    "magannatha": "MagannathaAIE_v2.SC2Map",
    "battery": "TorchesAIE_v4.SC2Map",
    "creep": "PersephoneAIE_v4.SC2Map",
    "zvt": "TorchesAIE_v4.SC2Map",
    "tvt": "UltraloveAIE_v2.SC2Map",
    "reserve": "UltraloveAIE_v2.SC2Map",
    "column": "LeyLinesAIE_v3.SC2Map",
    "ley": "LeyLinesAIE_v3.SC2Map",
}
TANK_CASES = ["single", "screen", "nest", "deep", "open"]
CASES = {
    "magannatha": ["open", "screen", "single", "pair", "forward", "late"],
    "zvt": TANK_CASES,
    "tvt": TANK_CASES,
    "reserve": ["natural", "third", "split", "mass"],
    "column": ["pair", "close", "wide", "screen", "single", "open"],
    "ley": ["quiet", "probe", "early", "light", "full"],
    "battery": ["post", "thin", "late", "static", "open", "mass"],
    "creep": ["nest", "early", "thin", "late", "static", "open"],
}


def limits(front):
    if front == "magannatha":
        return [10080, 8064, 13440, 15120]
    if front in ("reserve", "ley"):
        return [12096, 13440, 15120]
    return [10080, 8064, 6720, 13440, 15120]


def settings(front):
    return {
        "seed": 6791,
        "race": "Zerg" if front in ("zvt", "column") else "Terran",
        "rush": True,
    }


TYPES = {
    19: "SupplyDepot",
    21: "Barracks",
    24: "Bunker",
    27: "Factory",
    28: "Starport",
    38: "BarracksReactor",
    32: "SiegeTankSieged",
    48: "Marine",
    60: "Pylon",
    74: "Stalker",
    86: "Hatchery",
    98: "SpineCrawler",
    105: "Zergling",
    110: "Roach",
    126: "Queen",
    1910: "ShieldBattery",
}


# The battery and creep schedules use player vision from 5228954 and 5229580.
# The guest builds no economy beyond its starting base.
def scenario(front_name, key):
    if key not in CASES[front_name]:
        raise ValueError("unknown reinforcement case")
    home, target = {
        "magannatha": ([38.5, 141.5], [117.5, 28.5]),
        "creep": ([37.5, 145.5], [65.5, 30.5]),
        "battery": ([124.5, 48.5], [93, 150]),
        "zvt": ([124.5, 159.5], [115.4, 59.8]),
        "tvt": ([141.5, 137.5], [73.9, 45.7]),
        "reserve": ([141.5, 137.5], [73.9, 45.7]),
        "column": ([42.5, 40.5], [150.5, 126.5]),
        "ley": ([42.5, 40.5], [40.5, 69.5]),
    }[front_name]
    front = []

    def add(t, k, x, y, n=1):
        front.append(
            {
                "tick": t,
                "kind": k,
                "dx": x - home[0],
                "dy": y - home[1],
                "count": n,
                "ally": False,
            }
        )

    if front_name == "magannatha":
        # AI Arena 5232940. Rebuild the screen before first contact.
        # The Bunker is empty. Hold each observed gun position fixed so
        # overlapping fire can be compared with a single gun.
        add(3600, 24, 112.5, 32.5)
        if key != "open":
            add(3600, 21, 128.5, 38.5)
            add(3600, 19, 126, 39)
            add(3600, 38, 131, 38)
            add(3600, 27, 133.5, 38.5)
            add(3600, 28, 133.5, 41.5)
        if key != "screen":
            # With no enemy economy, the rush reaches the screen earlier.
            # Keep first sighting time as a separate timing control.
            add(5864 if key == "late" else 4900, 32, 133.5, 36.125)
        if key in ("pair", "forward"):
            add(5940, 32, 132.38, 34.81)
        if key == "forward":
            add(6412, 32, 117.65, 32.46)
            add(6740, 32, 117.61, 34.8)
            add(6740, 32, 117.3, 36.84)
    elif front_name in ("zvt", "tvt"):
        tank_defense(front_name, key, add)
    elif front_name == "reserve":
        tank_defense("tvt", "deep", add)
        if key == "natural":
            add(9400, 48, 112, 133, 5)
        elif key == "third":
            add(10200, 48, 116, 108, 5)
        else:
            count = 8 if key == "mass" else 5
            add(10400, 48, 112, 133, count)
            add(10400, 48, 116, 108, count)
    elif front_name == "column":
        # 5229227, Ley Lines. Keep the defenders on the observed approach.
        # An early screen keeps the first rush from ending the drill.
        add(1740, 48, 150, 125, 5)
        add(2900, 48, 149, 122, 5)
        if key != "open":
            add(5300, 32, 147.69, 123.04)
        if key not in ("single", "open"):
            x = {"close": 155, "wide": 165}.get(key, 161.08)
            add(5300, 32, x, 120.61)
        if key == "screen":
            add(5820, 48, 150, 126, 4)
    elif front_name == "ley":
        # 5229394: a counterattack met the third while it was building.
        add(2700, 86, 157.5, 104.5)
        add(4576, 126, 145, 109, 2)
        add(4632, 105, 148, 109, 10)
        add(4920, 126, 136, 114)
        add(6160, 110, 129, 115, 4)
        add(6200, 105, 129, 115, 8)
        add(6760, 98, 151, 107, 2)
        if key == "probe":
            add(8860, 105, 72, 80, 2)
        elif key != "quiet":
            tick = 8520 if key == "early" else 8860
            add(tick, 105, 72, 80, 22 if key == "full" else 10)
            add(tick, 110, 76, 88, 10 if key == "full" else 5)
    elif front_name == "creep":
        add(3400, 86, 65.5, 30.5)
        add(4400, 126, 66, 38)
        if key != "open":
            add(4440, 126, 66, 35)
            add(4500, 105, 69, 40, 8)
            if key != "static":
                add(
                    {"early": 4900, "late": 5660}.get(key, 5300),
                    110,
                    64,
                    36,
                    1 if key == "thin" else 3,
                )
                add(5800, 98, 67, 36)
                add(6176, 105, 68, 38, 12)
    else:
        add(3940, 60, 94, 152)
        if key != "open":
            add(4040, 1910, 93, 150)
            if key != "thin":
                add(4200, 1910, 93, 148)
        add(4320, 74, 92, 151)
        if key not in ("open", "thin"):
            add(4776, 74, 95, 148)
            if key != "static":
                add(
                    6100 if key == "late" else 5512,
                    74,
                    91,
                    150,
                    4 if key == "mass" else 2,
                )
    return {
        "home": home,
        "natural": target,
        "focus": False,
        "waves": [],
        "front": sorted(front, key=lambda wave: wave["tick"]),
    }


def tank_defense(front, key, add):
    # AI Arena 5229909 and 5229213. The forward line arrives earlier here
    # so even the short drill includes a second contact with the position.
    z = front == "zvt"
    if z:
        add(1760, 48, 104, 64, 4)
        add(2912, 48, 118, 50, 6)
    else:
        add(4212, 48, 66, 45, 5)
        add(4412, 48, 53, 48, 4)
    if key == "open":
        return
    if z:
        add(5500, 32, 115.4, 59.8)
    else:
        add(4912, 32, 58.6, 49.1)
    if key == "single":
        return
    add(5800, 48, 101 if z else 76, 55 if z else 48, 4)
    if key in ("nest", "deep"):
        count = 2 if key == "nest" else 3
        if z:
            add(5880, 32, 103, 58, count)
        else:
            add(5552, 32, 73.9, 45.7, count)


def check_spawns(spec, game, side, evidence):
    expected = Counter()
    for wave in spec["front"]:
        expected[wave["tick"], TYPES[wave["kind"]]] += wave["count"]
    # A debug spawn appears between the issuing tick and the next observation.
    seen = Counter(
        ((tick - 1) // 4 * 4, name)
        for stream in ("born", "buildings")
        for tick, owner, name, *_ in game[stream]
        # The replay parser records town halls separately from combat spawns.
        if (name == "Hatchery") == (stream == "buildings")
        if owner != side and tick > 0 and name in TYPES.values()
    )
    if seen != expected:
        raise ValueError("missing, mistimed or unexpected front units")
    batteries = evidence.get("batteries", {})
    if len(batteries) != sum(
        n for (_, k), n in expected.items() if k == "ShieldBattery"
    ) or any(v["powered_frames"] <= 0 for v in batteries.values()):
        raise ValueError("expected powered batteries")
    return sum(v["energy_spent"] for v in batteries.values())


ARMY = {
    32: "SiegeTankSieged",
    33: "SiegeTank",
    48: "Marine",
    49: "Reaper",
    105: "Zergling",
    110: "Roach",
}


def casualties(game, side, frames):
    # Same 8-tile window as the army controller. Include the dying unit.
    for tick, owner, name, x, y, killer, *_ in game["kills"]:
        if owner != side or name not in ARMY.values():
            continue
        frame = frames[(tick - 1) // 4]
        if not frame or not isinstance(frame.get("units"), list):
            raise ValueError("incomplete local army sample")
        ours = [u for u in frame["units"] if not u[1] and u[2] in ARMY and u[5] > 0]
        nearby = sum(dist((x, y), u[3:5]) <= 8 for u in ours)
        yield {
            "tick": tick,
            "unit": name,
            "killer": killer,
            "nearby": nearby,
            "total": len(ours),
        }


def tank_report(game, side, losses):
    # Debug spawns separate overlapping units. Report the tracker cells
    # actually occupied, including every Tank in a multi-unit wave.
    return {
        "placements": [
            [t, x, y]
            for t, s, k, x, y, *_ in game["born"]
            if s != side and k == "SiegeTankSieged"
        ],
        "losses_by_group_size": dict(
            Counter(
                row["nearby"] for row in losses if row["killer"] == "SiegeTankSieged"
            )
        ),
    }


def first_contact(frames, losses, window=240):
    """Trace the first reported Tank and accepted orders over a fixed window."""
    first = None
    assigned = {}
    redirected = []
    orders = Counter()
    lowest = None
    for frame in frames:
        tick = frame["tick"]
        if first is not None and tick > first + window:
            break
        units = {u[0]: u for u in frame.get("units", ())}
        if first is None:
            guns = [u for u in units.values() if u[1] and u[2] == 32 and u[5] > 0]
            if not guns:
                continue
            gun = min(guns, key=lambda u: u[0])
            first, target, initial = tick, gun[0], gun[5]
            lowest = initial
        if target in units:
            lowest = min(lowest, units[target][5])
        for cmd in frame["commands"]:
            if cmd["code"] != 1 or cmd.get("queue"):
                continue
            victim = units.get(cmd.get("target"))
            for tag in cmd["tags"]:
                previous = assigned.pop(tag, None)
                actor = units.get(tag)
                if (
                    not actor
                    or actor[1]
                    or actor[2] not in ARMY
                    or cmd["ability"] not in (23, 3674)
                    or not victim
                    or not victim[1]
                ):
                    continue
                orders[TYPES.get(victim[2], str(victim[2]))] += 1
                if victim[0] == target:
                    assigned[tag] = tick
                elif previous is not None and target in units and units[target][5] > 0:
                    redirected.append([tag, previous, tick, victim[2]])
    if first is None:
        return None
    end = min(first + window, frames[-1]["tick"])
    return {
        "start": first,
        "end": end,
        "target": target,
        "initial_health": initial,
        "lowest_reported_health": lowest,
        "unit_orders": dict(orders),
        "retargets": redirected,
        "army_deaths_to_tanks": sum(
            first < r["tick"] <= end and r["killer"] == "SiegeTankSieged"
            for r in losses
        ),
    }


def march_restarts(frames):
    """Measure accepted attack, stop, same destination sequences per unit."""
    last = {}
    for frame in frames:
        tick = frame["tick"]
        for command in frame["commands"]:
            if command["code"] != 1:
                continue
            for tag in command["tags"]:
                previous = last.pop(tag, None)
                if command["source"] != 2 or command.get("queue"):
                    continue
                ability = command["ability"]
                point = command.get("point")
                if ability in (23, 3674) and point is not None:
                    if previous and previous[1] is not None and previous[2] == point:
                        yield [tag, previous[0], previous[1], tick]
                    last[tag] = (tick, None, point)
                elif ability == 4 and previous and previous[1] is None:
                    last[tag] = (previous[0], tick, previous[2])


def cancelled_halls(frames):
    """Join accepted cancellations to the exact building in the next observation."""
    for frame, after in pairwise(frames):
        for command in frame["commands"]:
            if command["ability"] not in (314, 3659) or command["code"] != 1:
                continue
            for u in frame["units"]:
                if u[1] or u[2] != 18 or u[0] not in command["tags"]:
                    continue
                if any(other[0] == u[0] for other in after["units"]):
                    continue
                yield {
                    "tick": frame["tick"],
                    "tag": u[0],
                    "site": u[3:5],
                    "health": u[5],
                    "mineral_change": after["bank"] - frame["bank"]
                    if "bank" in after and "bank" in frame
                    else None,
                }


def raid_response(frames, site, tick):
    """Use only the Terran roster and attackers fielded in these drills."""

    def near(u):
        return u[5] > 0 and dist(site, u[3:5]) <= 12

    def defenders(frame):
        return sum(
            not u[1] and u[2] in (32, 33, 48, 49, 51) and near(u)
            for u in frame["units"]
        )

    def workers(frame):
        return sum(not u[1] and u[2] == 45 and near(u) for u in frame["units"])

    before = frames[tick // 4]
    contact = arrival = None
    for i in range(tick // 4, len(frames)):
        frame = frames[i]
        cells = dict(frame.get("enemy_cells", []))
        if contact is None and any(
            u[1] and u[2] in (48, 105, 110) and near(u) and cells.get(u[0]) == 2
            for u in frame["units"]
        ):
            contact = i * 4
        if contact is not None and defenders(frame):
            arrival = i * 4
            break
    return {
        "defenders_at_wave": defenders(before),
        "contact_tick": contact,
        "first_defender_tick": arrival,
        "workers_at_wave": workers(before),
        "workers_at_end": workers(frames[-1]),
    }


def raid_sites(front, case, frames):
    # A wave can miss its target entirely when expansion placement varies.
    if front == "ley":
        sites = (
            [] if case == "quiet" else [(8520 if case == "early" else 8860, 72.5, 85.5)]
        )
    elif case == "natural":
        sites = [(9400, 115.5, 141.5)]
    elif case == "third":
        sites = [(10200, 119.5, 113.5)]
    else:
        sites = [(10400, 115.5, 141.5), (10400, 119.5, 113.5)]

    def hall(frame, site):
        return next(
            (
                u[0]
                for u in frame["units"]
                if not u[1]
                and u[2] in (18, 130, 132)
                and u[5] > 0
                and dist(site, u[3:5]) <= 1
            ),
            None,
        )

    for tick, x, y in sites:
        if tick // 4 >= len(frames):
            continue
        before = hall(frames[tick // 4], (x, y))
        yield {
            "tick": tick,
            "site": [x, y],
            "present": before is not None,
            **raid_response(frames, (x, y), tick),
            "same_hall_at_end": None
            if before is None
            else hall(frames[-1], (x, y)) == before,
        }


def review(path, limit, hashes, *, front):
    spec = scenario(front, path.stem)
    host, game, frames, evidence = checked_front(
        path,
        limit,
        hashes,
        spec,
        arena=MAPS[front],
        allow_terminal=True,
        **settings(front),
    )
    side = host["player_id"]
    diff = host.get("shadow", {}).get("first_difference")
    losses = list(casualties(game, side, frames))
    row = {
        "case": path.stem,
        "front": front,
        "first_change": diff["tick"] if diff else None,
        "launch": host["rush"]["exit"],
        "end": game["end"],
        "result": host["result"],
        "battery_energy_spent": check_spawns(spec, game, side, evidence),
        # Command omissions are separate from the observed units in study.rs.
        "omitted_commands_by_reason": dict(
            Counter(
                omission["reason"]
                for frame in frames
                for omission in (frame.get("omissions") or [])
            )
        ),
        "casualties": losses,
        "enemy_losses": dict(Counter(k for _, s, k, *_ in game["kills"] if s != side)),
        "own_losses": dict(Counter(k for _, s, k, *_ in game["kills"] if s == side)),
    }
    if front in ("zvt", "tvt", "reserve", "column", "magannatha"):
        row["tanks"] = tank_report(game, side, losses)
        row["first_contact"] = first_contact(frames, losses)
        row["march_restarts"] = list(march_restarts(frames))
    if front in ("reserve", "ley"):
        row["cancelled_halls"] = list(cancelled_halls(frames))
        row["raid_sites"] = list(raid_sites(front, path.stem, frames))
        row["base_losses"] = [
            [tick, name, x, y, killer]
            for tick, owner, name, x, y, killer, *_ in game["kills"]
            if owner == side
            and name in ("CommandCenter", "OrbitalCommand", "PlanetaryFortress")
        ]
        row["expansions"] = [
            [tick, x, y, done]
            for tick, owner, name, x, y, done, *_ in game["buildings"]
            if owner == side and name == "CommandCenter" and tick > 0
        ]
    return row


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--front", choices=CASES, default="battery")
    args, rest = parser.parse_known_args()
    run_cases(
        __doc__ + " Use --front " + ", ".join(CASES) + ".",
        partial(scenario, args.front),
        partial(review, front=args.front),
        arena=MAPS[args.front],
        cases=CASES[args.front],
        limits=limits(args.front),
        argv=rest,
        **settings(args.front),
    )
