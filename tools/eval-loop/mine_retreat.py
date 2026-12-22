"""Prepare short Acropolis retreat drills from the Zerg side of T09.

The starts are synthetic. The Marine-only control separates bad retreats
from changes to the choice to attack. Rotate both armies with the spawn.
"""

import argparse
import json
from pathlib import Path

CATALOG = Path(__file__).resolve().parents[1] / "arena-scenarios.json"
T09 = "sc2-real-t09-widowmine-hellbat-cyclone-vs-ling-bane"


def cases():
    source = next(
        s for s in json.loads(CATALOG.read_text())["scenarios"] if s["id"] == T09
    )

    def make(
        name,
        *,
        mine=(-2.8, 0),
        guard="marine",
        count=1,
        dy=0,
        reveal=False,
        rotate=False,
    ):
        ours = source["p2_units"].copy()
        if reveal:
            ours.append(["overseer", 1, 6, 2])
        theirs = [["widow-mine-burrowed", 1, *mine]] if mine else []
        theirs.append([guard, count, -5.5, dy])
        start = [142.5, 33.5] if rotate else [33.5, 138.5]
        if rotate:
            ours = [[unit, n, -x, -y] for unit, n, x, y in ours]
            theirs = [[unit, n, -x, -y] for unit, n, x, y in theirs]
        return {
            "id": "zvt-" + name,
            "source": "pattern-coverage",
            "description": "T09 variation. Track the first retreat order and losses to each attacker.",
            "our_race": source["enemy_race"],
            "enemy_race": source["our_race"],
            "p1_upgrades": source["p2_upgrades"],
            "p2_upgrades": source["p1_upgrades"],
            "p1_units": ours,
            "p2_units": theirs,
            "terrain": "open",
            "max_loops": 240,
            "patterns": ["widow-mine-detection", "baneling-split"] if mine else [],
            "category": source["category"],
            "tier": source["tier"],
            "fast_core": True,
        }, start

    yield make("bait-solo")
    yield make("bait-guard", count=6)
    yield make("bait-seen", count=6, reveal=True)
    yield make("flank-upper", mine=(-2.8, 1))
    yield make("flank-lower", mine=(-2.8, -1))
    yield make("flank-heavy", guard="marauder")
    yield make("flank-pair", count=2)
    yield make("flank-plain", mine=None)
    yield make("flank-repeat")
    yield make("route-north", mine=(-2.8, 2))
    yield make("route-near", mine=(-2.2, 0))
    yield make("route-flank", dy=1)
    yield make("route-angled", dy=-1)
    yield make("route-mirror", rotate=True)
    yield make("route-offset", mine=(-2.8, 1), rotate=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--group", choices=("bait", "flank", "route"))
    args = parser.parse_args()
    starts, scenarios = {}, []
    for row, xy in cases():
        if not args.group or row["id"].startswith(f"zvt-{args.group}-"):
            scenarios.append(row)
            starts[row["id"]] = xy
    args.directory.mkdir(parents=True)
    for name, data in (
        ("starts", starts),
        ("cases", {"schema_version": 3, "scenarios": scenarios}),
    ):
        (args.directory / f"{name}.json").write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
