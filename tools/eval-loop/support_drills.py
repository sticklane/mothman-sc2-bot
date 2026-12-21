"""Pair each compact pro engagement with a drill removing its outside support."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path
from statistics import fmean

from drill_comparison import UPGRADES, unit
from mine_fights import (
    CONTACT_RADIUS,
    OUTPUT,
    RACES,
    comparable_value,
    contacts,
    exclusion,
    load,
    mine,
    nearby_omissions,
    outside_support,
    position_samples,
    scenario,
)
from mix_drills import arena_module, digest
from play_review import save


def pairs(game, key, arena, stats):
    """Keep the original tracker geometry fixed across both variants."""
    samples = position_samples(game)
    names = {unit(n): n for n in arena.UNIT_IDS}
    for matchup, site in contacts(game, key, samples=samples):
        src = site["source"]
        side, tick, xy = src["side"], src["loop"], src["xy"]
        support = outside_support(samples, site)
        if side == 1:
            stats["contacts"] += 1
            if support:
                stats["with_support"] += 1
                if not any(nearby_omissions(samples, site).values()):
                    stats["without_adjacent_omissions"] += 1
        if not support or not any(p == side for p, *_ in support):
            continue
        inside = [
            u for u in samples[tick].values() if math.dist(xy, u[2:]) <= CONTACT_RADIUS
        ]
        group = inside + support
        if any(unit(n) not in names for _, n, *_ in group):
            stats["unsupported_rosters"] += 1
            continue
        # Mirror the whole scene when the friendly line is east of its opponent.
        # Never recenter the control after removing support.
        center = [
            (min(coords) + max(coords)) / 2 for coords in zip(*(u[2:] for u in group))
        ]

        players = (side, 3 - side)
        ours, theirs = (
            fmean(x for p, _, x, _ in inside if p == owner) for owner in players
        )
        sign = -1 if ours > theirs else 1
        base = f"support-{key[3:15]}-{tick}-{side}-{xy[0]}-{xy[1]}"
        losses = [
            [t - tick, p, name, killer]
            for t, p, name, x, y, killer, _ in game["kills"]
            if abs(t - tick) <= 120 and math.dist(xy, (x, y)) <= CONTACT_RADIUS
        ]
        common = {
            "source": "pro-tracker",
            "origin_match_id": key,
            "our_race": RACES[matchup[0]],
            "enemy_race": RACES[matchup[-1]],
            "category": "regression",
            "max_loops": 360,
            "allow_macro": False,
        }
        for i, owner in enumerate(players, 1):
            done = {
                n
                for t, p, n in game.get("upgrades", [])
                if p == owner and 0 < t <= tick
            }
            common[f"p{i}_upgrades"] = sorted(
                n
                for n, spec in arena.UPGRADE_SPECS.items()
                if spec[0] == RACES[game["bases"][str(owner)][0]]
                and UPGRADES.get(n, n) in done
            )
        for covered in (False, True):
            units = inside + [u for u in support if covered or u[0] != side]
            row = dict(
                common,
                id=base + ("-covered" if covered else "-control"),
                description="Fight with sampled support"
                if covered
                else "Fight without friendly outside support",
                evidence=dict(src, support=support, local_losses=losses),
            )
            if covered:
                row["start_like"] = base + "-control"
            for i, owner in enumerate(players, 1):
                row[f"p{i}_units"] = [
                    [names[unit(n)], 1, sign * (x - center[0]), y - center[1]]
                    for p, n, x, y in units
                    if p == owner
                ]
            yield row


def smaller_force(site):
    return min(sum(n for _, n, *_ in site[k]) for k in ("p1_units", "p2_units"))


def simultaneous(rows, groups, count, macro, arena, stats):
    """Use identical secondary fights and shared tech for both halves."""
    for control, covered in zip(rows[::2], rows[1::2], strict=True):
        src = control["evidence"]
        match = control["our_race"][0] + "v" + control["enemy_race"][0]
        others = {}
        for (other, key, *_), fights in sorted(groups.items()):
            if other != match or key == src["key"]:
                continue
            for f in fights:
                s = f["source"]
                if (
                    s["patch"] == src["patch"]
                    and s["year"] == src["year"]
                    and comparable_value(f, 2)
                    and (
                        key not in others
                        or smaller_force(f) > smaller_force(others[key])
                    )
                ):
                    others[key] = f
        if len(others) < count - 1:
            stats["insufficient_other_games"] += 1
            continue
        # Prefer substantial engagements over the first casualty in each game.
        keys = sorted(
            others,
            key=lambda k: (-smaller_force(others[k]), digest([control["id"], k])),
        )
        extra = [others[k] for k in keys[: count - 1]]
        pair = []
        for row in (control, covered):
            first = {
                "source": dict(
                    src,
                    drill_id=row["id"],
                    category=row["category"],
                    fingerprint=digest(row),
                ),
                "p1_units": row["p1_units"],
                "p2_units": row["p2_units"],
            }
            trial = scenario(match, [first, *extra], "mixed", macro)
            trial.update(
                id=f"{row['id']}-{count}" + ("-macro" if macro else ""),
                source="mixed-drills",
                home_workers=macro,
                p1_upgrades=row["p1_upgrades"],
                p2_upgrades=row["p2_upgrades"],
                max_loops=row["max_loops"],
            )
            if pair:
                trial["start_like"] = pair[0]["id"]
            pair.append(trial)
        try:
            for trial in pair:
                arena.parse_fights(trial)
        except ValueError as exc:
            stats[str(exc)] += 1
            continue
        yield from pair


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--since", type=int, choices=(2024, 2025, 2026), default=2025)
    parser.add_argument("--key", help="One reviewed pro replay key")
    parser.add_argument("--fronts", type=int, choices=range(1, 6), default=1)
    parser.add_argument("--macro", action="store_true", help="Run with a mining base")
    args = parser.parse_args()
    arena = arena_module()
    keys = {
        row["key"]
        for row in json.loads((args.play / "players.json").read_text())["rows"]
    }
    stats = Counter()
    rows = []
    for key in sorted(keys):
        if args.key and key != args.key:
            continue
        g = load(args.play, key)
        if exclusion(g) or g["year"] < args.since:
            continue
        stats["games"] += 1
        rows.extend(pairs(g, key, arena, stats))
    if args.fronts > 1 or args.macro:
        groups = (
            mine(args.play, since=args.since, open_only=True) if args.fronts > 1 else {}
        )
        rows = list(simultaneous(rows, groups, args.fronts, args.macro, arena, stats))
    if not rows:
        parser.error(f"No eligible support pairs. Counts {dict(stats)}")
    save(args.catalog, json.dumps({"schema_version": 3, "scenarios": rows}, indent=2))
    errors = arena.validate_scenarios(arena.load_scenarios(str(args.catalog)))
    if errors:
        raise ValueError(errors)
    print(dict(stats), len(rows) // 2, "pairs")


if __name__ == "__main__":
    main()
