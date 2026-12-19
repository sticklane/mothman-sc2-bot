"""Build simultaneous combat exercises from the reviewed professional tracker index."""

import argparse
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from clips import WORKERS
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


def position_samples(g):
    samples = defaultdict(dict)
    for loop, side, name, x, y, tag in g["positions"]:
        if side in (1, 2):
            samples[loop][tag] = (side, name, x, y)
    return samples


def contacts(g, key):
    """Anchor each site to a casualty, never fill in unobserved units."""
    races = [g["bases"][str(side)][0] for side in (1, 2)]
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
                u for u in samples[tick].values() if math.dist((x, y), u[2:]) <= 11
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


def raids(g, key, groups):
    """Pair a worker kill at a completed live base with a distant fight at the same sample."""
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
        if not distant or killer not in ROSTER[match[-1]]:
            continue
        base = next(
            (
                b
                for first, last, b in halls
                if b[1] == side
                and b[5] is not None
                and max(first, b[5]) <= min(tick, when)
                and max(tick, when) < last
                and (b[6] is None or b[6] > max(tick, when))
                and math.dist((x, y), b[3:5]) <= 12
            ),
            None,
        )
        if not base:
            continue
        local = [u for u in samples[tick].values() if math.dist((x, y), u[2:]) <= 11]
        guards = Counter(u[1] for u in local if u[0] == side and u[1] not in WORKERS)
        attackers = Counter(u[1] for u in local if u[0] != side)
        if not attackers[killer] or any(
            sum(c.values()) > 9 or len(c) > 3 or not c.keys() <= ROSTER[r].keys()
            for c, r in ((guards, match[0]), (attackers, match[-1]))
        ):
            continue
        source = dict(
            distant[0]["source"],
            objective="protect_workers",
            loss_loop=when,
            xy=[x, y],
            hall_xy=base[3:5],
            victim=victim,
            killer=killer,
        )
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
        "id": row["id"] + "-alone",
        "fights": row["fights"][:1],
        "description": "Protect the same mineral line without distant combat.",
    }


def mine(folder, *, raid_rows=None, since=2024):
    by_game = defaultdict(list)
    games = sorted(
        {r["key"] for r in json.loads((folder / "players.json").read_text())["rows"]}
    )
    for key in games:
        g = load(folder, key)
        if exclusion(g) or g["year"] < since:
            continue
        for matchup, fight in contacts(g, key):
            s = fight["source"]
            by_game[(matchup, key, s["loop"], s["side"])].append(fight)
        if raid_rows is not None:
            raid_rows.extend(raids(g, key, by_game))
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
    args = parser.parse_args()
    if args.alone and not args.raids:
        parser.error("--alone requires --raids")
    scenarios = []
    groups = mine(
        args.play, raid_rows=scenarios if args.raids else None, since=args.since
    )
    if not args.raids:
        scenarios = exercises(groups)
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
        "raid exercises" if args.raids else "exercises across both perspectives",
    )
