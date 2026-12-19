"""Build simultaneous combat exercises from the reviewed professional tracker index."""

import argparse
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from play_review import exclusion
from replay_archive import OUTPUT, load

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


def contacts(g, key):
    """Anchor each site to a casualty, never fill in unobserved units."""
    races = [g["bases"][str(side)][0] for side in (1, 2)]
    samples = defaultdict(dict)
    for loop, side, name, x, y, tag in g["positions"]:
        if side in (1, 2):
            samples[loop][tag] = (side, name, x, y)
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


def mine(folder):
    by_game = defaultdict(list)
    games = sorted(
        {r["key"] for r in json.loads((folder / "players.json").read_text())["rows"]}
    )
    for key in games:
        g = load(folder, key)
        if exclusion(g):
            continue
        for matchup, fight in contacts(g, key):
            s = fight["source"]
            by_game[(matchup, key, s["loop"], s["side"])].append(fight)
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
        "home_workers": mode == "economy",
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
    args = parser.parse_args()
    groups = mine(args.play)
    groups = {k: v for k, v in groups.items() if v[0]["source"]["year"] >= args.since}
    scenarios = exercises(groups)
    args.catalog.write_text(
        json.dumps({"schema_version": 3, "scenarios": scenarios}, indent=2) + "\n"
    )
    print(
        len(groups) // 2,
        "sampled game times,",
        sum(len(v) > 1 for v in groups.values()) // 2,
        "with multiple locations,",
        len(scenarios),
        "exercises across both perspectives",
    )
