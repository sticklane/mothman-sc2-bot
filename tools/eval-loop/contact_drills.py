"""Turn selected pro windows into synthetic, isolated ground fights."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path

from choice_contacts import front, positions
from choice_coverage import roster
from drill_comparison import UPGRADES
from drill_gallery import arena, save
from mine_fights import RACES, ROSTER

RESEARCH = {
    "hellion": ["InfernalPreigniter"],
    "zealot": ["Charge"],
    "stalker": ["Blink"],
    "adept": ["ResonatingGlaives"],
    "marine": ["Stim", "CombatShield"],
    "marauder": ["Stim", "ConcussiveShells"],
    "roach": ["GlialReconstitution"],
    "zergling": ["MetabolicBoost", "AdrenalGlands"],
    "hydralisk": ["GroovedSpines", "MuscularAugments"],
}


def upgrades(units, observed):
    wanted = {k for u in units for k in RESEARCH.get(u, [])}
    # Levelled weapons, armor and shields use different replay spellings.
    wanted.update(k for k in UPGRADES if k[-1].isdigit())
    return sorted(k for k in wanted if UPGRADES.get(k, k) in observed)


def scenario(row, pts):
    if row["role"] != "field" or int(row["fronts"]) != 1 or not row["signals"]:
        raise ValueError("select a single field contact with observed actions")
    xy = json.loads(row["xy"])
    player = int(row["side"])
    case = {
        "id": f"contact-{row['game']}-{row['tick']}-{player}-{xy[0]}-{xy[1]}",
        "description": f"{row['match']} field contact on {row['patch']} at loop {row['tick']}",
        "our_race": RACES[row["match"][0]],
        "enemy_race": RACES[row["match"][2]],
        "max_loops": 448,
        "fast_core": False,
        "category": "kiting-concave",
    }
    for prefix, side, key, tech, race in [
        ("p1", player, "own", "upgrades", row["match"][0]),
        ("p2", 3 - player, "enemy", "opposing", row["match"][2]),
    ]:
        actors = front(pts, xy, side)
        units = Counter(u[0] for u in actors.values())
        if (
            not actors
            or roster(units) != row[key]
            or not units.keys() <= set(ROSTER[race].values())
        ):
            raise ValueError(f"unsupported or mismatched roster: {row[key]}")
        case[prefix + "_units"] = [
            [u, 1, x - xy[0], y - xy[1]] for u, x, y in sorted(actors.values())
        ]
        case[prefix + "_upgrades"] = upgrades(units, row[tech].split())
    return case


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("windows", type=Path)
    parser.add_argument("index", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("cases", nargs="+", metavar="GAME_PREFIX/LOOP/SIDE")
    args = parser.parse_args()
    cases = []
    sources = {}
    with args.windows.open() as f:
        rows = list(csv.DictReader(f))
    for spec in args.cases:
        game, tick, side = spec.split("/")
        found = [
            r
            for r in rows
            if r["game"].startswith(game)
            and r["tick"] == tick
            and r["side"] == side
            and r["role"] == "field"
            and r["fronts"] == "1"
        ]
        if len(found) != 1:
            parser.error(f"{spec} matched {len(found)} solo field contacts")
        row = found[0]
        data = json.loads((args.index / "pairs" / (row["game"] + ".json")).read_text())
        case = scenario(row, positions(data)[int(tick)])
        if case["id"] in sources:
            parser.error(f"duplicate contact {spec}")
        sources[case["id"]] = row
        cases.append(case)
    args.out.mkdir(exist_ok=True, parents=True)
    path = args.out / "cases.json"
    save(path, {"schema_version": 3, "scenarios": cases})
    errors = arena().validate_scenarios(arena().load_scenarios(str(path)))
    if errors:
        parser.error(str(errors[:5]))
    save(args.out / "sources.json", sources)


if __name__ == "__main__":
    main()
