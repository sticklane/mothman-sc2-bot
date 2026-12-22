"""Build simultaneous combat exercises from the reviewed professional tracker index."""

import argparse
import hashlib
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from clips import UNIT_NAME_VALUE, WORKERS
from play_review import exclusion
from replay_archive import OUTPUT, load
from situations import hall_sites

# Only mobile units that can fight each other on the ground without setup.
ROSTER = {
    "T": {
        "Marine": "marine",
        "Marauder": "marauder",
        "Reaper": "reaper",
        "Hellion": "hellion",
    },
    "P": {
        "Stalker": "stalker",
        "Adept": "adept",
        "Zealot": "zealot",
        "Immortal": "immortal",
    },
    "Z": {
        "Zergling": "zergling",
        "Roach": "roach",
        "Hydralisk": "hydralisk",
        "Queen": "queen",
    },
}
RACES = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
CONTACT_RADIUS = 11
EDGE_GAP = 3  # Review compact ranks cut by the sample boundary.
FIGHTERS = frozenset(name for roster in ROSTER.values() for name in roster)

# Nominal ground weapon ranges from the arena's 75689 ResponseData.
# Screen for possible support only. Tracker coordinates are rounded and
# cannot establish sight, upgrades, weapon readiness or a shot.
GROUND_REACH = {
    "Adept": 4,
    "Roach": 4,
    "Hellion": 5,
    "Hydralisk": 5,
    "Marine": 5,
    "Queen": 5,
    "Reaper": 5,
    "Sentry": 5,
    "Banshee": 6,
    "Battlecruiser": 6,
    "Cyclone": 6,
    "Ghost": 6,
    "HighTemplar": 6,
    "Immortal": 6,
    "Marauder": 6,
    "Ravager": 6,
    "Stalker": 6,
    "VikingAssault": 6,
    "VoidRay": 6,
    "Colossus": 7,
    "Mothership": 7,
    "SiegeTank": 7,
    "Thor": 7,
    "ThorAP": 7,
    "LurkerMPBurrowed": 8,
    "BroodLord": 10,
    "Tempest": 10,
    "SiegeTankSieged": 13,
}


def position_samples(g):
    samples = defaultdict(dict)
    for loop, side, name, x, y, tag in g["positions"]:
        if side in (1, 2):
            samples[loop][tag] = (side, name, x, y)
    return samples


def contacts(g, key, *, samples=None):
    """Anchor each site to a casualty, never fill in unobserved units."""
    races = [g["bases"][str(side)][0] for side in (1, 2)]
    if samples is None:
        samples = position_samples(g)
    losses = defaultdict(list)
    for loop, side, name, x, y, killer, building in g["kills"]:
        if (
            side in (1, 2)
            and name in ROSTER[races[side - 1]]
            and killer in ROSTER[races[2 - side]]
        ):
            losses[round(loop / 240) * 240].append((loop, x, y))
    for tick in sorted(samples.keys() & losses.keys()):
        sites = []
        for when, x, y in losses[tick]:
            if any(math.dist((x, y), center) < 32 for center in sites):
                continue
            local = [
                u
                for u in samples[tick].values()
                if math.dist((x, y), u[2:]) <= CONTACT_RADIUS
            ]
            sides = [Counter(u[1] for u in local if u[0] == i) for i in (1, 2)]
            if not all(
                1 <= sum(c.values()) <= 9 and c.keys() <= ROSTER[r].keys()
                for c, r in zip(sides, races)
            ):
                continue
            if max(map(len, sides)) > 3:
                continue
            sites.append((x, y))
            source = {
                "key": key,
                "players": g["names"],
                "patch": g["patch"],
                "year": g["year"],
                "map": g["map"],
                "loop": tick,
                "loss_loop": when,
                "xy": [x, y],
            }
            for player in (0, 1):
                opponent = 1 - player
                groups = []
                for i, dx in ((player, -1.5), (opponent, 1.5)):
                    # Standardized local geometry, not inferred pro commands or placement.
                    c = sides[i]
                    groups.append(
                        [
                            [ROSTER[races[i]][unit], n, dx, 2 * j - len(c) + 1]
                            for j, (unit, n) in enumerate(sorted(c.items()))
                        ]
                    )
                yield (
                    races[player] + "v" + races[opponent],
                    {
                        "source": dict(source, side=player + 1),
                        "p1_units": groups[0],
                        "p2_units": groups[1],
                    },
                )


def departure(g, samples, tick, side, hall, raiders):
    """Require positive evidence for every sampled raider. A missing index proves nothing."""
    later = samples.get(tick + 240, {})
    if any(u[0] != side and math.dist(u[2:], hall) <= 15 for u in later.values()):
        return None
    if any(
        tick < birth[0] <= tick + 240 and birth[-1] in raiders for birth in g["born"]
    ):
        return None
    positions = []
    for tag, u in sorted(raiders.items()):
        v = later.get(tag)
        if not v or v[:2] != u[:2] or math.dist(v[2:], hall) < 20:
            return None
        positions.append([tag, u[1], *u[2:], *v[2:]])
    # The tracker brackets the departure. It does not record the move order.
    return {
        "next_loop": tick + 240,
        "raider_positions": positions,
        "withdraw_after": 120,
    }


def raids(g, key, groups, *, recovery=False):
    """Keep simultaneous fights. Recovery also admits raids without distant combat."""
    halls = list(hall_sites(g))
    samples = position_samples(g)
    seen = set()
    for when, side, victim, x, y, killer, _ in g["kills"]:
        if side not in (1, 2) or victim not in WORKERS:
            continue
        tick = round(when / 240) * 240
        if (tick, side) in seen:
            continue
        match = "v".join(g["bases"][str(i)][0] for i in (side, 3 - side))
        distant = [
            f
            for f in groups.get((match, key, tick, side), ())
            if math.dist(f["source"]["xy"], (x, y)) >= 32
        ]
        if (not distant and not recovery) or killer not in ROSTER[match[-1]]:
            continue
        through = tick + 240 if recovery else max(tick, when)
        base = next(
            (
                b
                for first, last, b in halls
                if b[1] == side
                and b[5] is not None
                and max(first, b[5]) <= min(tick, when)
                and through < last
                and (b[6] is None or b[6] > through)
                and math.dist((x, y), b[3:5]) <= 12
            ),
            None,
        )
        if not base:
            continue
        center, radius = (base[3:5], 12) if recovery else ((x, y), 11)
        nearby = {
            k: u for k, u in samples[tick].items() if math.dist(center, u[2:]) <= radius
        }
        local = nearby.values()
        guards = Counter(u[1] for u in local if u[0] == side and u[1] not in WORKERS)
        attackers = Counter(u[1] for u in local if u[0] != side)
        if not attackers[killer] or any(
            sum(c.values()) > 9 or len(c) > 3 or not c.keys() <= ROSTER[r].keys()
            for c, r in ((guards, match[0]), (attackers, match[-1]))
        ):
            continue
        source = {
            "key": key,
            "players": g["names"],
            "patch": g["patch"],
            "year": g["year"],
            "map": g["map"],
            "loop": tick,
            "side": side,
            "objective": "protect_workers",
            "loss_loop": when,
            "xy": [x, y],
            "hall_xy": base[3:5],
            "victim": victim,
            "killer": killer,
        }
        if recovery:
            evidence = departure(
                g,
                samples,
                tick,
                side,
                center,
                {k: u for k, u in nearby.items() if u[0] != side},
            )
            if not evidence:
                continue
            source.update(evidence)
        home = {
            "source": source,
            "p1_units": [
                [ROSTER[match[0]][u], n, -3, 2 * j - 2]
                for j, (u, n) in enumerate(sorted(guards.items()))
            ],
            "p2_units": [
                [ROSTER[match[-1]][u], n, 1, 5 - j]
                for j, (u, n) in enumerate(sorted(attackers.items()))
            ],
        }
        row = scenario(match, [home, *distant[:4]], "raid", macro=True)
        row["id"] += f"-{key[3:15]}-{tick}-{side}"
        row["description"] = "Protect the mineral line while holding distant positions."
        if recovery:
            row["id"] += "-recovery"
            row["description"] = (
                "Protect workers and resume mining after raiders pull back."
            )
        seen.add((tick, side))
        yield row


def isolated_raid(row):
    if (
        len(row["fights"]) < 2
        or row["fights"][0]["source"].get("objective") != "protect_workers"
    ):
        raise ValueError("expected a raid during combat")
    return {
        **row,
        "id": row.get("solo_id", row["id"] + "-alone"),
        "fights": row["fights"][:1],
        "description": "Protect the same mineral line without distant combat.",
    }


def contact_context(game, halls, site):
    """Compare the sampled armies with casualties in the same tracker window."""
    src = site["source"]
    tick, xy = src["loop"], src["xy"]
    for prefix, side, army in (
        ("our", src["side"], "p1_units"),
        ("enemy", 3 - src["side"], "p2_units"),
    ):
        distances = [
            math.dist(xy, b[3:5])
            for first, last, b in halls
            if b[1] == side
            and b[5] is not None
            and max(first, b[5]) <= tick < last
            and (b[6] is None or tick < b[6])
        ]
        local = Counter(
            name
            for t, owner, name, x, y, _, _ in game["kills"]
            if owner == side
            and abs(t - tick) <= 120
            and math.dist(xy, (x, y)) <= CONTACT_RADIUS
        )
        roster = Counter()
        for name, n, *_ in site[army]:
            roster[name] += n
        if army == "p1_units" and src.get("objective") == "protect_workers":
            roster[src["victim"].lower()] += 8
        excess = {
            name: count - roster[name.lower()]
            for name, count in local.items()
            if count > roster[name.lower()]
        }
        yield prefix, min(distances, default=None), local, excess


def contact_history(game, samples, site, side):
    """Compare observed units around the same fixed point, one sample either way."""
    src = site["source"]
    if src.get("objective") == "protect_workers":
        return {}
    tick = src["loop"]

    def local(t):
        return {
            tag: u
            for tag, u in samples.get(t, {}).items()
            if u[0] == side and math.dist(src["xy"], u[2:]) <= CONTACT_RADIUS
        }

    here = local(tick)
    if not here:
        return {}
    history = {}
    for phase, t in (("before", tick - 240), ("after", tick + 240)):
        observed = samples.get(t)
        if not observed:
            continue
        # Tracker positions only store the index. Reject possible reuse or
        # morphs between observations even if the owner and type match.
        changed = {
            b[-1] for b in game.get("born", ()) if min(t, tick) < b[0] <= max(t, tick)
        }
        matched = {
            tag
            for tag, unit in here.items()
            if tag not in changed and observed.get(tag, ())[:2] == unit[:2]
        }
        nearby = local(t)
        history[phase] = {
            "loop": t,
            "same_local": Counter(here[k][1] for k in matched & nearby.keys()),
            "same_elsewhere": Counter(here[k][1] for k in matched - nearby.keys()),
            "unmatched": Counter(here[k][1] for k in here.keys() - matched),
            "other_local": Counter(nearby[k][1] for k in nearby.keys() - matched),
        }
    return history


def nearby_omissions(samples, site):
    """Count adjacent fighters omitted at the contact boundary, by perspective."""
    src = site["source"]
    if src.get("objective") == "protect_workers":
        return None
    units = samples.get(src["loop"], {}).values()
    missing = {}
    for prefix, side, army in (
        ("our", src["side"], "p1_units"),
        ("enemy", 3 - src["side"], "p2_units"),
    ):
        inside, outside = [], []
        for owner, name, x, y in units:
            if owner != side or name not in FIGHTERS:
                continue
            distance = math.dist(src["xy"], (x, y))
            if distance <= CONTACT_RADIUS:
                inside.append((name, (x, y)))
            elif distance <= CONTACT_RADIUS + EDGE_GAP:
                outside.append((name, (x, y)))
        if not inside:
            return None
        # One hop only. Do not join two fights through a chain of units.
        adjacent = Counter(
            name
            for name, xy in outside
            if any(math.dist(xy, pos) <= EDGE_GAP for _, pos in inside)
        )
        # A manually expanded drill may already include the outer rank.
        roster = Counter()
        for name, count, *_ in site[army]:
            roster[name] += count
        extra = roster - Counter(name.lower() for name, _ in inside)
        missing[prefix] = {
            name: count - extra[name.lower()]
            for name, count in adjacent.items()
            if count > extra[name.lower()]
        }
    return missing


def outside_support(samples, site):
    """Find outside shooters within reach of a sampled opposing fighter."""
    src = site["source"]
    if src.get("objective") == "protect_workers":
        return None
    inside = {1: [], 2: []}
    outside = []
    for owner, name, x, y in samples.get(src["loop"], {}).values():
        distance = math.dist(src["xy"], (x, y))
        if distance <= CONTACT_RADIUS:
            if name in FIGHTERS:
                inside[owner].append((name, (x, y)))
        elif distance <= CONTACT_RADIUS + GROUND_REACH.get(name, 0):
            outside.append((owner, name, x, y))
    if not all(inside.values()):
        return None
    return [
        (owner, name, x, y)
        for owner, name, x, y in outside
        if any(
            (2 if name == "SiegeTankSieged" else 0)
            <= math.dist((x, y), pos)
            <= GROUND_REACH[name]
            for _, pos in inside[3 - owner]
        )
    ]


def open_field(game, halls, site, *, samples=None):
    if samples is None:
        samples = position_samples(game)
    edge = nearby_omissions(samples, site)
    if edge is None or any(edge.values()):
        return False
    if outside_support(samples, site):
        return False
    return all(
        (distance is None or distance > 12) and not excess
        for _, distance, _, excess in contact_context(game, halls, site)
    )


def mine(folder, *, raid_rows=None, since=2024, recovery=False, open_only=False):
    by_game = defaultdict(list)
    games = sorted(
        {r["key"] for r in json.loads((folder / "players.json").read_text())["rows"]}
    )
    for key in games:
        g = load(folder, key)
        if exclusion(g) or g["year"] < since:
            continue
        added = set()
        samples = position_samples(g)
        for matchup, fight in contacts(g, key, samples=samples):
            s = fight["source"]
            group = (matchup, key, s["loop"], s["side"])
            by_game[group].append(fight)
            added.add(group)
        if raid_rows is not None:
            raid_rows.extend(raids(g, key, by_game, recovery=recovery))
        # Keep the actual simultaneous raids intact. Filter only the pool
        # of extra contacts used to build independent stacks.
        if open_only:
            halls = list(hall_sites(g))
            for group in added:
                by_game[group] = [
                    f
                    for f in by_game[group]
                    if open_field(g, halls, f, samples=samples)
                ]
                if not by_game[group]:
                    del by_game[group]
    return by_game


def scenario(match, fronts, mode, macro=False):
    n = len(fronts)
    desc = (
        "Sites sampled together"
        if mode == "observed"
        else "Composite from separate contacts"
    )
    return {
        "id": f"sc2-fronts-{match.lower()}-{n}-{mode}" + ("-macro" if macro else ""),
        "our_race": RACES[match[0]],
        "enemy_race": RACES[match[-1]],
        "description": f"{desc}. Hold all {n} positions"
        + (" while running the base." if macro else "."),
        "source": "pro-tracker",
        "category": "regression",
        "allow_macro": macro,
        "home_workers": mode in ("economy", "raid"),
        "max_loops": 560,
        "fights": fronts,
    }


CONTACT_VALUE = {
    alias: UNIT_NAME_VALUE[name]
    for roster in ROSTER.values()
    for name, alias in roster.items()
}


def comparable_value(fight, ratio):
    """Compare the two observed local rosters before the arena adds upgrades."""
    left, right = (
        sum(CONTACT_VALUE[unit] * n for unit, n, *_ in fight[k])
        for k in ("p1_units", "p2_units")
    )
    return min(left, right) > 0 and max(left, right) <= ratio * min(left, right)


def stack_recovery(rows, groups, sites):
    """Add independent fights to solo raids. Never label a composite as observed."""
    if sites not in (2, 3, 4, 5):
        raise ValueError("expected two to five sites")
    races = {v: k for k, v in RACES.items()}
    for row in rows:
        if len(row["fights"]) != 1:
            continue
        (home,) = row["fights"]
        source = home["source"]
        match = races[row["our_race"]] + "v" + races[row["enemy_race"]]
        options = []
        for (other, key, _, _), fights in groups.items():
            if other != match or key == source["key"]:
                continue
            for fight in fights:
                src = fight["source"]
                if (src["year"], src["patch"]) != (source["year"], source["patch"]):
                    continue
                sizes = [sum(u[1] for u in fight[k]) for k in ("p1_units", "p2_units")]
                if max(sizes) <= 3 * min(sizes) and comparable_value(fight, 1.5):
                    options.append(fight)
        # Keep added armies small. Use the same prefix for each larger drill.
        options.sort(
            key=lambda f: (
                sum(u[1] for u in f["p1_units"]),
                hashlib.sha256(f"{row['id']}/{f['source']['key']}".encode()).digest(),
                f["source"]["loop"],
            )
        )
        chosen = [home]
        used = set()
        for fight in options:
            key = fight["source"]["key"]
            if key in used:
                continue
            used.add(key)
            chosen.append(fight)
            if len(chosen) == sites:
                combined = scenario(match, chosen, "raid", macro=True)
                combined["solo_id"] = row["id"]
                lineup = hashlib.sha256(
                    json.dumps(chosen, sort_keys=True).encode()
                ).hexdigest()[:12]
                combined["id"] += f"-composite-recovery-{lineup}"
                combined["description"] = (
                    f"Composite. Resume mining while fighting at {sites - 1} other locations."
                )
                yield combined
                break


def swap_field(row):
    """Reverse distant rosters in a mirror matchup, keeping the same home defense."""
    if (
        row["our_race"] != row["enemy_race"]
        or len(row["fights"]) < 2
        or row["fights"][0]["source"].get("objective") != "protect_workers"
    ):
        raise ValueError("expected a simultaneous raid in a mirror matchup")
    home, *field = row["fights"]

    def reflect(units):
        return [[name, n, -x, y] for name, n, x, y in units]

    swapped = [
        {
            "source": dict(f["source"], side=3 - f["source"]["side"]),
            "p1_units": reflect(f["p2_units"]),
            "p2_units": reflect(f["p1_units"]),
        }
        for f in field
    ]
    return {
        **row,
        "id": row["id"] + "-swap",
        "fights": [home, *swapped],
        "description": row["description"] + " Distant armies exchanged.",
    }


def pursuits(groups, match, shooters, target):
    """Use each qualifying contact once. The wounded withdrawal is scripted."""
    if match not in {a + "v" + b for a in RACES for b in RACES}:
        raise ValueError("expected a matchup such as ZvP")
    ours = set(shooters.split(","))
    if (
        not ours <= set(ROSTER[match[0]].values())
        or target not in ROSTER[match[2]].values()
    ):
        raise ValueError("unknown unit for pursuit matchup")
    sites = []
    for key, fights in sorted(groups.items()):
        if key[0] != match:
            continue
        for f in fights:
            if (
                sum(n for u, n, *_ in f["p1_units"] if u in ours) >= 2
                and sum(n for u, n, *_ in f["p2_units"] if u == target) >= 2
            ):
                sites.append(dict(f, source=dict(f["source"], pull_wounded=target)))
    if len(sites) < 2:
        return []
    # Split evenly, without duplicating a site to fill the last lobby.
    batches = math.ceil(len(sites) / 4)
    size, extra = divmod(len(sites), batches)
    rows = []
    start = 0
    for i in range(batches):
        stop = start + size + int(i >= batches - extra)
        row = scenario(match, sites[start:stop], "pursuit")
        row["description"] += (
            f" One wounded {target} per site can withdraw under scripted control."
        )
        digest = hashlib.sha256(
            json.dumps(row["fights"], sort_keys=True).encode()
        ).hexdigest()
        row["id"] += "-" + digest[:12]
        rows.append(row)
        start = stop
    return rows


def exercises(groups):
    """Keep true concurrent samples separate from deliberately stacked challenges."""
    rows = []
    for (match, key, tick, side), pair in sorted(groups.items()):
        if len(pair) >= 2:
            row = scenario(match, pair[:5], "observed")
            row["id"] += f"-{key[3:15]}-{tick}-{side}"
            rows.append(row)
    for match in ("TvZ", "PvZ", "ZvP"):
        options = [f for k, v in groups.items() if k[0] == match for f in v]
        options.sort(key=lambda f: -f["source"]["year"])
        for macro in (False, True) if match == "TvZ" else (False,):
            selected = []
            seen = set()
            for f in options:
                ours, theirs = f["p1_units"], f["p2_units"]
                sizes = [sum(u[1] for u in side) for side in (ours, theirs)]
                if max(sizes) > 3 * min(sizes):
                    continue
                if (
                    macro
                    and sum(
                        n * (1 if u in ("marine", "reaper") else 2) for u, n, *_ in ours
                    )
                    > 2
                ):
                    continue
                signature = json.dumps([ours, theirs])
                if signature in seen:
                    continue
                seen.add(signature)
                selected.append(f)
                if macro and len(selected) == 3:
                    rows.extend(
                        scenario(match, selected[:], "economy", flag)
                        for flag in (False, True)
                    )
                    break
                if not macro and len(selected) >= 3:
                    rows.append(scenario(match, selected[:], "composite"))
                if len(selected) == 5:
                    break
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--since", type=int, choices=[2024, 2025, 2026], default=2025)
    parser.add_argument(
        "--raids", action="store_true", help="worker defense during distant combat"
    )
    parser.add_argument(
        "--alone", action="store_true", help="omit distant fights from raid controls"
    )
    parser.add_argument(
        "--recovery",
        action="store_true",
        help="mine observed departures, keeping any simultaneous fights",
    )
    parser.add_argument(
        "--stack",
        type=int,
        choices=range(2, 6),
        help="combine a solo recovery drill with separate fights to reach this many sites",
    )
    parser.add_argument(
        "--open-field",
        action="store_true",
        help="omit extra fights near bases, with unrepresented deaths or with clipped groups",
    )
    parser.add_argument(
        "--field-side",
        choices=("original", "swapped"),
        help="only stacked mirror matchups, optionally exchanging distant armies",
    )
    parser.add_argument(
        "--pursuit",
        nargs=3,
        metavar=("MATCH", "UNITS", "TARGET"),
        help="script a wounded withdrawal, e.g. ZvP roach,hydralisk stalker",
    )
    args = parser.parse_args()
    if args.pursuit and (args.raids or args.recovery):
        parser.error("--pursuit cannot be combined with worker raids")
    if args.field_side and (not args.stack or args.alone):
        parser.error("--field-side requires --stack and cannot use --alone")
    if args.open_field and not (args.stack or args.pursuit):
        parser.error("--open-field requires --stack or --pursuit")
    if args.stack and not args.recovery:
        parser.error("--stack requires --recovery")
    if args.recovery and (args.raids or (args.alone and not args.stack)):
        parser.error("--recovery already includes solo and simultaneous raids")
    if args.alone and not (args.raids or args.stack):
        parser.error("--alone requires --raids")
    scenarios = []
    groups = mine(
        args.play,
        raid_rows=scenarios if args.raids or args.recovery else None,
        since=args.since,
        recovery=args.recovery,
        open_only=args.open_field,
    )
    if args.pursuit:
        try:
            scenarios = pursuits(groups, *args.pursuit)
        except ValueError as e:
            parser.error(str(e))
    elif not (args.raids or args.recovery):
        scenarios = exercises(groups)
    if args.stack:
        scenarios = list(stack_recovery(scenarios, groups, args.stack))
    if args.field_side:
        scenarios = [
            (swap_field(s) if args.field_side == "swapped" else s)
            for s in scenarios
            if s["our_race"] == s["enemy_race"]
        ]
    if args.alone:
        scenarios = [isolated_raid(s) for s in scenarios]
    args.catalog.write_text(
        json.dumps({"schema_version": 3, "scenarios": scenarios}, indent=2) + "\n"
    )
    print(
        len(groups) // 2,
        "sampled game times,",
        sum(len(v) > 1 for v in groups.values()) // 2,
        "with multiple locations,",
        len(scenarios),
        "raid exercises"
        if args.raids or args.recovery
        else "pursuit exercises"
        if args.pursuit
        else "exercises across both perspectives",
    )
