"""Inventory combat coverage and select new training-only local combat drills."""

import argparse
import gzip
import json
import re
from collections import Counter, defaultdict
from pathlib import Path

from loss_sources import FREE, UNITS
from mix_drills import arena_module

RACES = {"T": "Terran", "P": "Protoss", "Z": "Zerg"}
SIDES = ("p1", "p2")
WORKERS = {"SCV", "Probe", "Drone", "DroneBurrowed", "MULE"}
ACCESS = {
    "Blink": ("Blink", {"Stalker"}),
    "Stim": ("Stim", {"Marine", "Marauder"}),
    "Psionic Storm": ("PsiStorm", {"HighTemplar"}),
    "Shadow Stride": ("ShadowStride", {"DarkTemplar"}),
}
UNIT_FIELDS = ("units", "natural_units")


def normalize(name):
    return re.sub(r"[^a-z0-9]", "", name.lower())


def unit_catalog(path, arena):
    from s2clientprotocol import common_pb2, sc2api_pb2

    units = {
        u.unit_id: u
        for u in sc2api_pb2.Response.FromString(path.read_bytes()).data.units
    }
    if not units:
        raise ValueError("missing SC2 unit data")
    names = {}
    for slug, uid in arena.UNIT_IDS.items():
        unit = units.get(uid)
        if not unit or unit.name in FREE | WORKERS or 8 in unit.attributes:
            continue
        weapon_range = max((w.range for w in unit.weapons if w.damage > 0), default=0)
        if unit.name in ("Baneling", "BanelingBurrowed"):
            weapon_range = max(weapon_range, 1.0)
        role = (
            "support" if not weapon_range else "ranged" if weapon_range > 1 else "melee"
        )
        row = {
            "name": unit.name,
            "slug": slug,
            "race": common_pb2.Race.Name(unit.race)[0],
            "role": role,
            "air": uid in arena.AIR_UNIT_IDS,
            "domain": {w.type for w in unit.weapons if w.damage > 0},
        }
        if weapon_range and not row["domain"]:
            row["domain"] = {1}
        for key in (unit.name, slug):
            names.setdefault(normalize(key), row)
    return names


def observed(names, units, race=None):
    resolved = {}
    for name in names:
        row = units.get(normalize(name))
        if row and (race is None or row["race"] == race):
            resolved[row["name"]] = row
    return resolved


def forces(scenario, units):
    """Read same-front rosters from flat, natural and concurrent fixtures."""
    for group in (
        scenario,
        *scenario.get("fights", ()),
        *scenario.get("placement_prefix", ()),
    ):
        for field in UNIT_FIELDS:
            rosters = []
            for side in SIDES:
                names = [row[0] for row in group.get(f"{side}_{field}", ())]
                if field == "units":
                    for load in group.get(f"{side}_loaded_transports", ()):
                        names.append(load["transport"])
                        names.extend(row[0] for row in load["cargo"])
                rosters.append(frozenset(observed(names, units)))
            rosters = tuple(rosters)
            if all(rosters):
                yield rosters


def keys(matchup, rosters):
    return {
        (matchup, side, unit)
        for side, roster in zip(SIDES, rosters, strict=True)
        for unit in roster
    }


def supports_fire(own, other):
    return any(
        a["domain"].intersection({2 if b["air"] else 1, 3})
        for a in own.values()
        for b in other.values()
    )


def mixed_contact(own, foes):
    """A mixed force can have both shared and incompatible local targets."""
    domains = [u["domain"] for u in own.values() if u["domain"]]
    return (
        {u["air"] for u in foes.values()} == {False, True}
        and len(domains) > 1
        and any(3 not in d and len(d) == 1 for d in domains)
        and any(d.intersection({1, 3}) for d in domains)
        and any(d.intersection({2, 3}) for d in domains)
    )


def research_grants(commands, roster):
    """Apply the same access rule when screening and emitting a contact."""
    return sorted(
        upgrade
        for order, (upgrade, casters) in ACCESS.items()
        if order in commands and casters.intersection(roster)
    )


def layout(own, direction):
    budget = 450 / len(own)
    return [
        [
            row["slug"],
            max(1, min(10, round(budget / max(UNITS.get(name, 100), 1)))),
            direction * (3.0 + (i % 2) * 1.0),
            ((i // 2) % 7 - min(len(own) - 1, 13) // 4) * 1.35,
        ]
        for i, (name, row) in enumerate(sorted(own.items()))
    ]


def catalog_origins(value):
    """Read replay provenance from flat cases and nested legacy catalog records."""
    if isinstance(value, dict):
        if origin := value.get("origin_match_id"):
            yield origin
        key = value.get("key")
        if isinstance(key, str) and re.fullmatch(r"pro[0-9a-f]{64}", key):
            yield key[3:]
        for child in value.values():
            yield from catalog_origins(child)
    elif isinstance(value, list):
        for child in value:
            yield from catalog_origins(child)


def supplement(
    battles,
    splits,
    existing,
    units,
    per_matchup=5,
    *,
    related=False,
    support=False,
    parallel=False,
):
    used_origins = {s.get("origin_match_id") for s in existing}
    if parallel:
        used_origins.update(catalog_origins(existing))
    signatures = set()
    covered = set()
    for case in existing:
        matchup = case["our_race"][0] + "v" + case["enemy_race"][0]
        for roster in forces(case, units):
            signatures.add((matchup, roster))
            covered.update(keys(matchup, roster))

    options = defaultdict(list)
    observed_keys = set()
    pro_origins = set()
    training_origins = set()
    all_names = set()
    train_names = set()
    train_abilities = Counter()
    for player in battles:
        if player["cohort"] != "pro":
            continue
        origin, matchup = player["sha"], player["match"]
        pro_origins.add(origin)
        training = splits.get(origin) == "train"
        if training:
            training_origins.add(origin)
        for row in player["rows"]:
            own, foes = (
                observed(row[i], units, race)
                for i, race in zip((6, 7), matchup[::2], strict=True)
            )
            all_names.update(own)
            all_names.update(foes)
            if not training:
                continue
            train_names.update(own)
            train_names.update(foes)
            roster = frozenset(own), frozenset(foes)
            observed_keys.update(keys(matchup, roster))
            train_abilities.update(row[9])
            if parallel and research_grants(row[9], own):
                continue
            if (
                (not related and origin in used_origins)
                or (matchup, roster) in signatures
                or (
                    any(u["domain"] for u in own.values())
                    if support
                    else not supports_fire(own, foes)
                )
                or not supports_fire(foes, own)
            ):
                continue
            options[matchup].append((player, row, own, foes, roster))

    added = []
    additions = set()
    for matchup in sorted(options):
        remaining = options[matchup]
        for index in range(per_matchup):
            choices = [
                item
                for item in remaining
                if (related or item[0]["sha"] not in used_origins)
                and (matchup, item[4]) not in signatures
            ]
            if not choices:
                break

            def rank(item, matchup=matchup):
                player, row, own, foes, roster = item
                new = keys(matchup, roster) - covered - additions
                return (
                    parallel and not mixed_contact(own, foes),
                    -len(new),
                    not bool(row[9]),
                    -len(roster[0]) - len(roster[1]),
                    -row[5],
                    player["sha"],
                    player["side"],
                    row[0],
                )

            player, row, own, foes, roster = min(choices, key=rank)
            new = keys(matchup, roster) - covered - additions
            if not new and not parallel and (index >= 1 or related or support):
                break
            origin = player["sha"]
            used_origins.add(origin)
            signatures.add((matchup, roster))
            additions.update(new)
            names = sorted({name for mu, side, name in new})
            upgrades = research_grants(row[9], own)
            case = {
                "id": f"coverage-{matchup.lower()}-{origin[:10]}",
                "our_race": RACES[matchup[0]],
                "enemy_race": RACES[matchup[-1]],
                "description": (
                    f"Scaled roster from a pro contact on {player['map']} at loop {row[0]}."
                ),
                "origin_match_id": origin,
                "source": "replay-review",
                "tier": "regression",
                "category": "kiting-concave",
                "terrain": "open",
                "max_loops": 480,
                "p1_units": layout(own, -1),
                "p2_units": layout(foes, 1),
                "evidence": {
                    "side": player["side"],
                    "loop": row[0],
                    "patch": player["patch"],
                    "region": row[1],
                    "new_roster_coverage": names,
                    "nearby_commands": row[9],
                },
            }
            if upgrades:
                case["p1_upgrades"] = upgrades
            if related:
                # Separate diagnostic variants. An extra angle or later fight
                # from a training replay is not an independent observation.
                case["id"] += f"-{player['side']}-{row[0]}"
                case["evidence"]["related_practice"] = True
            if support:
                case["id"] += "-support"
                case.update(
                    tier="non-combat",
                    category="non-combat",
                    scoring_mode="non-combat",
                    non_combat_objective="support-survival",
                )
                case["evidence"]["objective"] = "support_survival"
                case["description"] += (
                    " Inspect support survival separately from army trades."
                )
            added.append(case)

    lookup = {row["name"]: row for row in units.values()}
    matchups = [f"{a}v{b}" for a in RACES for b in RACES]
    report = {
        "existing_drills": len(existing),
        "pro_origins": len(pro_origins),
        "training_origins": len(training_origins),
        "pro_contact_roster": sorted(all_names),
        "training_contact_roster": sorted(train_names),
        "training_units_without_existing_contact_drill": sorted(
            train_names - {unit for _, _, unit in covered}
        ),
        "training_units_without_any_contact_drill": sorted(
            train_names - {unit for _, _, unit in covered | additions}
        ),
        "nearby_training_commands": dict(sorted(train_abilities.items())),
        "matchups": {},
    }
    for matchup in sorted(matchups):
        needed = {(m, s, unit) for m, s, unit in observed_keys if m == matchup}
        matchup_report = {}
        for side in SIDES:
            side_needed = {key for key in needed if key[1] == side}
            matchup_report[side] = {
                "observed": len(side_needed),
                "existing": len(side_needed & covered),
                "supplemental": len(side_needed & additions),
                "roles": sorted(
                    {
                        lookup[u]["role"]
                        for m, s, u in side_needed & (covered | additions)
                    }
                ),
                "missing": sorted(u for m, s, u in side_needed - covered - additions),
            }
        report["matchups"][matchup] = matchup_report
    return added, report


def concurrent(cases):
    """Collect compatible flat cases into existing independent fight sites."""
    groups = defaultdict(list)
    for case in cases:
        matchup = case["our_race"], case["enemy_race"]
        # Independent fights share the match's research, so keep those
        # arms separate from cases with different granted access.
        group = matchup + (tuple(case.get("p1_upgrades", ())),)
        groups[group].append(case)
    for (ours, enemy, upgrades), rows in sorted(groups.items()):
        for start in range(0, len(rows), 5):
            batch = rows[start : start + 5]
            if len(batch) < 2:
                continue
            yield {
                "id": f"coverage-parallel-{batch[0]['id'].removeprefix('coverage-')}",
                "our_race": ours,
                "enemy_race": enemy,
                "description": "Separate pro-derived practice fights on the same clock.",
                "tier": "regression",
                "category": "kiting-concave",
                "terrain": "open",
                "max_loops": 480,
                "p1_upgrades": list(upgrades),
                "fights": [
                    {
                        "source": {
                            "drill_id": case["id"],
                            **case["evidence"],
                            "origin_match_id": case["origin_match_id"],
                        },
                        "p1_units": case["p1_units"],
                        "p2_units": case["p2_units"],
                    }
                    for case in batch
                ],
            }


def archive_roster(paths, splits, units):
    """Audit all split-assigned pro rosters independently of the drill fit."""
    seen = set()
    births = defaultdict(set)
    for path in paths:
        with gzip.open(path, "rt") as records:
            for line in records:
                game = json.loads(line)
                origin = game["sha"]
                fold = splits.get(origin)
                if origin in seen or fold not in ("train", "validation", "test"):
                    continue
                seen.add(origin)
                sides = {side: matchup[0] for side, matchup, *_ in game["sides"]}
                for owner, _, name, *_ in game["units"].values():
                    if owner in sides:
                        births[fold].update(observed([name], units, sides[owner]))
    return {
        "origins": len(seen),
        "by_fold": {f: sorted(names) for f, names in sorted(births.items())},
    }


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    for name in ("battles", "splits", "data", "out"):
        cli.add_argument(name, type=Path)
    cli.add_argument("--catalog", type=Path, action="append", required=True)
    cli.add_argument("--orders", type=Path, action="append", default=[])
    cli.add_argument("--per-matchup", type=int, default=5)
    cli.add_argument(
        "--related",
        action="store_true",
        help="fill residual coverage with additional rosters from training replays already used",
    )
    cli.add_argument(
        "--support",
        action="store_true",
        help="diagnose vulnerable unarmed units separately from two-sided combat",
    )
    cli.add_argument(
        "--parallel",
        action="store_true",
        help="Sample additional independent fronts, preferring mixed air and ground contacts without special research grants.",
    )
    args = cli.parse_args()
    if args.parallel and (args.related or args.support or args.per_matchup < 2):
        cli.error(
            "--parallel requires independent combat cases and at least two per matchup"
        )
    if args.per_matchup < 1:
        cli.error("--per-matchup must be positive")
    arena = arena_module()
    units = unit_catalog(args.data, arena)
    existing = [
        case for p in args.catalog for case in json.loads(p.read_bytes())["scenarios"]
    ]
    splits = json.loads(args.splits.read_bytes())
    cases, report = supplement(
        json.loads(args.battles.read_bytes()),
        splits,
        existing,
        units,
        args.per_matchup,
        related=args.related,
        support=args.support,
        parallel=args.parallel,
    )
    if args.orders:
        report["whole_pro_roster"] = archive_roster(args.orders, splits, units)
    args.out.mkdir(parents=True, exist_ok=True)
    for name, rows in (
        ("supplement", cases),
        ("parallel", [] if args.related or args.support else list(concurrent(cases))),
    ):
        if not rows:
            continue
        path = args.out / (name + ".json")
        path.write_text(
            json.dumps({"schema_version": 3, "scenarios": rows}, indent=2) + "\n"
        )
        errors = arena.validate_scenarios(arena.load_scenarios(str(path)))
        if errors:
            raise ValueError(errors[:10])
        print(name, len(rows))
    (args.out / "coverage.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
