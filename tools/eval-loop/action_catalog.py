"""Make a separate test of tactical transfer to unseen, standardized army compositions."""

import argparse
import json
from pathlib import Path

from action_study import group
from drill_comparison import unit
from play_review import save

CATEGORIES = {
    "kiting-concave",
    "air-superiority",
    "stalker-blink",
    "spellcasters",
    "early-rush-defense",
}


def formation(row, types):
    """Use only composition. Every case uses the same compact, mirrored deployment."""
    units = []
    for side in (1, 2):
        roster = row[f"p{side}_units"]
        n = sum(r[1] for r in roster)
        if not 2 <= n <= 27:
            return None
        for name, count, *_ in roster:
            u = types.get(unit(name))
            if (
                u is None
                or not u.movement_speed
                or unit(name) in {"scv", "probe", "drone"}
            ):
                return None
            units.extend((side, u.unit_id) for _ in range(count))
    result = []
    for side, sign in ((1, -1), (2, 1)):
        # Up to three ranks, leaving the local collision resolver to fit hulls.
        army = [k for owner, k in units if owner == side]
        for i, k in enumerate(army):
            rank, slot = divmod(i, 9)
            width = min(len(army) - 9 * rank, 9)
            result.append(
                (side, k, 80 + sign * (2.5 + rank), 90 + slot - (width - 1) / 2)
            )
    return result


def manifest(archive, catalog, types, seed):
    held = {group(d["scenario"]) for d in archive["duels"]}
    cases = {}
    seen = set()
    for row in catalog["scenarios"]:
        key = row["id"]
        if group(key) in held or row["category"] not in CATEGORIES:
            continue
        units = formation(row, types)
        if not units or tuple(units) in seen:
            continue
        seen.add(tuple(units))
        cases[key] = {
            "id": key,
            "race": row["our_race"],
            "enemy_race": row["enemy_race"],
            "duel_seed": seed,
            "units": units,
        }
    return cases


if __name__ == "__main__":
    from s2clientprotocol import sc2api_pb2 as sc

    p = argparse.ArgumentParser(description=__doc__)
    for name in ("archive", "catalog", "data", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--seed", type=int, default=7129)
    args = p.parse_args()
    data = sc.Response.FromString(args.data.read_bytes()).data
    types = {unit(u.name): u for u in data.units if u.available}
    cases = manifest(
        json.loads(args.archive.read_bytes()),
        json.loads(args.catalog.read_bytes()),
        types,
        args.seed,
    )
    save(args.output, json.dumps(cases))
    print("Prepared", len(cases), "catalog cases")
