"""Find replay checkpoints for blind practice. This reader never starts a game."""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

from clips import WORKERS
from play_review import FPS, parse
from situations import hall_sites

HOME_RADIUS = 10


def pro_games(index):
    """Use the professional macro index as a manifest, not a source of labels."""
    seen = {}
    with index.open() as stream:
        for line in stream:
            row = json.loads(line)
            if row["year"] not in (2025, 2026):
                continue
            key = row["sha"]
            if key in seen:
                if seen[key] != row["split"]:
                    raise ValueError(f"conflicting splits for {key}")
                continue
            path = Path(row["path"])
            if hashlib.sha256(path.read_bytes()).hexdigest() != key:
                raise ValueError(f"replay hash mismatch for {key}")
            game = parse(path)
            if game["speed"] != 4 or game["year"] != row["year"]:
                raise ValueError(f"check game clock and year for {key}")
            seen[key] = row["split"]
            yield key, row["split"], game


def anchors(kills, side, seconds, distance):
    """Keep one witness per category per side. A death is not proof of visibility."""
    found = {}
    ordered = sorted(kills, key=lambda k: k[0])
    first = 0
    for tick, owner, unit, x, y, *_ in ordered:
        if owner != side or unit not in WORKERS:
            continue
        while tick - ordered[first][0] > FPS * seconds:
            first += 1
        for i in range(first, len(ordered)):
            other, victim, kind, a, b, *_ = ordered[i]
            if other - tick > FPS * seconds:
                break
            if (a - x) ** 2 + (b - y) ** 2 < distance**2:
                continue
            witness = [[tick, owner, unit, x, y], [other, victim, kind, a, b]]
            found.setdefault("distant_death", witness)
            if kind in WORKERS:
                label = "own_workers_apart" if victim == side else "worker_trade_apart"
                found.setdefault(label, witness)
    return found


def home_losses(game):
    """Keep deaths close to a completed, grounded, surviving allied hall."""
    sites = list(hall_sites(game))
    return [
        kill
        for kill in game["kills"]
        if kill[2] in WORKERS
        and any(
            hall[1] == kill[1]
            and start <= kill[0] < stop
            and hall[5] is not None
            and hall[5] <= kill[0]
            and (hall[6] is None or kill[0] < hall[6])
            and (hall[3] + 0.5 - kill[3]) ** 2 + (hall[4] + 0.5 - kill[4]) ** 2
            <= HOME_RADIUS**2
            for start, stop, hall in sites
        )
    ]


def read_catalog(paths):
    catalog = {}
    for path in paths:
        for case in json.loads(path.read_bytes())["scenarios"]:
            key = case["id"]
            if key in catalog:
                raise ValueError(f"duplicate scenario {key}")
            catalog[key] = case
    return catalog


def audit_catalog(catalog):
    counts = Counter()
    for case in catalog.values():
        macro = bool(case.get("allow_macro"))
        multi = len(case.get("fights", [])) >= 2
        energy = case.get("p1_energy") is not None
        counts.update(
            {
                name: int(bool(present))
                for name, present in {
                    "total": True,
                    "macro": macro,
                    "multiple": multi,
                    "both": macro and multi,
                    "energy": energy,
                    "both_with_energy": macro and multi and energy,
                    "both_with_expected_ability": macro
                    and multi
                    and case.get("expected_abilities"),
                    "both_at_least_60s": macro
                    and multi
                    and case["max_loops"] >= 60 * FPS,
                    "both_at_least_90s": macro
                    and multi
                    and case["max_loops"] >= 90 * FPS,
                    "feint": case.get("p2_feint_loops"),
                    "split_raid": case.get("p2_raid_pairs"),
                    "home_production": case.get("home_production"),
                }.items()
            }
        )
    return counts


def recovery_example(game, side, pair):
    """Describe a local time window, reserving a full 90 seconds for the aftermath."""
    if not pair:
        return None
    first, last = sorted(point[0] for point in pair)
    if game["end"] - last < round(90 * FPS):
        return None
    start, stop = max(0, first - 120), last + 120
    losses = Counter(
        attacker or "unknown"
        for tick, owner, unit, _, _, attacker, *_ in game["kills"]
        if start <= tick <= stop and owner == side and unit in WORKERS
    )
    return {
        "loops": [start, stop],
        "worker_losses": sum(losses.values()),
        "last_hits": losses,
    }


def screen(games, seconds, distance):
    for key, split, game in games:
        home = home_losses(game)
        for side in (1, 2):
            witnesses = anchors(game["kills"], side, seconds, distance)
            for category, pair in anchors(home, side, seconds, distance).items():
                if category != "distant_death":
                    witnesses["home_" + category] = pair
            bases = game["bases"]
            matchup = bases[str(side)][0] + "v" + bases[str(3 - side)][0]
            yield {
                "sha": key,
                "split": split,
                "year": game["year"],
                "patch": game["patch"],
                "names": game["names"],
                "map": game["map"],
                "side": side,
                "matchup": matchup,
                "witnesses": witnesses,
                "recovery": recovery_example(
                    game, side, witnesses.get("home_own_workers_apart")
                ),
            }


def references(rows, catalog):
    """A matching prefix flags reuse. Missing metadata cannot prove independence."""
    by_prefix = {row["sha"][:12]: row["sha"] for row in rows}
    if len(by_prefix) != len({row["sha"] for row in rows}):
        raise ValueError("ambiguous replay prefix")
    links = {}
    for name, case in catalog.items():
        text = json.dumps(case)
        for short, sha in by_prefix.items():
            if short in text:
                links.setdefault(sha, []).append(name)
    return links


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("index", type=Path)
    cli.add_argument("out", type=Path)
    cli.add_argument("--catalog", nargs="+", type=Path, default=[])
    cli.add_argument("--seconds", type=int, default=12)
    cli.add_argument("--distance", type=int, default=25)
    args = cli.parse_args()
    if args.seconds <= 0 or args.distance <= 0:
        cli.error("seconds and distance must be positive")
    rows = list(screen(pro_games(args.index), args.seconds, args.distance))
    catalog = read_catalog(args.catalog)
    linked = references(rows, catalog)
    games = {}
    for row in rows:
        games.setdefault(row["sha"], set()).update(row["witnesses"])
    totals = Counter(key for keys in games.values() for key in keys)
    print("Games", len(games), totals)
    examples = [row for row in rows if row["recovery"]]
    print(
        "Recovery",
        len({r["sha"] for r in examples}),
        Counter(r["split"] for r in examples),
    )
    # Keep every variation of a source replay in its original split.
    practice = {}
    for row in examples:
        if row["split"] != "train" or row["sha"] in linked:
            continue
        prior = practice.get(row["matchup"])
        if (
            prior is None
            or row["recovery"]["worker_losses"] > prior["recovery"]["worker_losses"]
        ):
            practice[row["matchup"]] = row
    report = {
        "games": len(games),
        "home_radius": HOME_RADIUS,
        "games_with_category": totals,
        "training_examples": practice,
        "seconds": args.seconds,
        "distance": args.distance,
        "catalog": audit_catalog(catalog),
        "catalog_references": linked,
        "validation_candidates": sorted(
            {
                r["sha"]
                for r in examples
                if r["split"] == "validation" and r["sha"] not in linked
            }
        ),
        "sides": rows,
    }
    args.out.write_text(json.dumps(report, indent=2) + "\n")
    print(report["catalog"])
    print("Unreferenced validation candidates", len(report["validation_candidates"]))
    for key in ["all", *sorted({r["matchup"] for r in rows})]:
        subset = [r for r in rows if key in ("all", r["matchup"])]
        print(key, len(subset), Counter(k for r in subset for k in r["witnesses"]))


if __name__ == "__main__":
    main()
