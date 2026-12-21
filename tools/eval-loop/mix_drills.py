"""Combine existing open fights and pro contacts in one SC2 lobby."""

import argparse
import hashlib
import importlib.util
import json
import math
import sys
from collections import Counter, defaultdict
from pathlib import Path

from mine_fights import OUTPUT, comparable_value, mine, scenario

TOOLS = Path(__file__).resolve().parents[1]
FIELDS = {
    "id",
    "our_race",
    "enemy_race",
    "description",
    "p1_units",
    "p2_units",
    "max_loops",
    "tier",
    "category",
    "fast_core",
    "terrain",
    "source",
    "patterns",
    "scoring_mode",
    "origin_match_id",
    "p1_upgrades",
    "p2_upgrades",
    "expected_abilities",
    "min_expected_casts",
}


def arena_module():
    spec = importlib.util.spec_from_file_location(
        "mix_arena", TOOLS / "sc2-tactics-arena.py"
    )
    arena = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = arena
    spec.loader.exec_module(arena)
    return arena


def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()


def rules(row, shared):
    return (
        row["our_race"][0] + "v" + row["enemy_race"][0],
        row["max_loops"],
        () if shared else tuple(sorted(row.get("p1_upgrades", []))),
        () if shared else tuple(sorted(row.get("p2_upgrades", []))),
    )


def defense(row):
    if row.get("terrain") != "mineral-line-harass" or not row.get("use_main_base"):
        raise ValueError("requires a main mineral line")
    # Keep the original offsets and worker count. The arena spawns the mining
    # cohort separately and scores its survival through the full macro window.
    worker = {"Terran": "scv", "Protoss": "probe", "Zerg": "drone"}[row["our_race"]]
    miners = [u for u in row["p1_units"] if u[0] == worker]
    if len(miners) != 1:
        raise ValueError("expected one starting worker cohort")
    site = convert(
        {
            k: v
            for k, v in row.items()
            if k
            not in {"use_main_base", "terrain", "scoring_mode", "pass_net_econ_min"}
        }
    )
    site["p1_units"] = [u for u in row["p1_units"] if u[0] != worker]
    site["source"].update(
        objective="protect_workers", worker_spawn=miners[0], fingerprint=digest(row)
    )
    return site


def convert(row):
    if row.get("scoring_mode", "combat") != "combat":
        raise ValueError("special objective")
    if row.get("terrain", "open") != "open":
        raise ValueError("special terrain")
    extra = set(row) - FIELDS
    if extra:
        raise ValueError("custom setup: " + ", ".join(sorted(extra)))
    return {
        "source": {
            "drill_id": row["id"],
            "category": row["category"],
            "expected_abilities": row.get("expected_abilities", []),
            "min_expected_casts": row.get("min_expected_casts", 1),
            "original_source": row.get("source"),
            "fingerprint": digest(row),
        },
        "p1_units": row["p1_units"],
        "p2_units": row["p2_units"],
    }


def compose(
    arena,
    drills,
    groups,
    count,
    seed,
    macro=False,
    picks=(),
    *,
    share_upgrades=False,
    home_defense=False,
    pro_value_ratio=None,
    min_pro_units=1,
):
    """Take compatible fixtures first. Fill unused sites from different replay contacts."""
    pools = defaultdict(list)
    blocked = {}
    by_id = {}
    homes = {}
    if home_defense:
        macro = True
    for row in drills:
        key = row["id"]
        if key in by_id or key in blocked:
            raise ValueError(f"duplicate drill {key}")
        try:
            if home_defense and row.get("scoring_mode") == "mineral-defense":
                f = defense(row)
                arena.parse_fights(
                    {
                        "id": key,
                        "our_race": row["our_race"],
                        "allow_macro": True,
                        "fights": [f],
                    }
                )
                homes[key] = f
                by_id[key] = row
                continue
            f = convert(row)
            # Use the arena's roster, support and geometry checks.
            arena.parse_fights({"id": key, "fights": [f]})
        except ValueError as e:
            blocked[key] = str(e)
            continue
        by_id[key] = row
        pools[rules(row, share_upgrades)].append(key)
    if not 2 <= count <= 5 or len(set(picks)) != len(picks) or len(picks) > count:
        raise ValueError("choose distinct drills within the site count")
    for key in picks:
        if key not in by_id:
            raise ValueError(f"{key}: {blocked.get(key, 'unknown drill')}")
    if len({rules(by_id[key], share_upgrades) for key in picks}) > 1:
        raise ValueError("drills require different races, upgrades or time limits")
    if (
        home_defense
        and picks
        and (picks[0] not in homes or any(n in homes for n in picks[1:]))
    ):
        raise ValueError("pick one mineral defense first, then field drills")
    if pro_value_ratio is not None and (
        not math.isfinite(pro_value_ratio) or pro_value_ratio < 1
    ):
        raise ValueError("pro value ratio must be finite and at least one")
    if min_pro_units < 1:
        raise ValueError("minimum pro units per side must be positive")
    contacts = defaultdict(list)
    for key, fs in sorted(groups.items()):
        contacts[key[0]].extend(
            f
            for f in fs
            if (pro_value_ratio is None or comparable_value(f, pro_value_ratio))
            and all(
                sum(n for _, n, *_ in f[side]) >= min_pro_units
                for side in ("p1_units", "p2_units")
            )
        )
    rows = []
    used = set()
    visits = Counter()
    order = (
        sorted(by_id, key=lambda n: digest([seed, n]))
        if share_upgrades
        else sorted(by_id)
    )
    for anchor in picks[:1] or order:
        if anchor in used or (home_defense and anchor not in homes):
            continue
        key = rules(by_id[anchor], share_upgrades)
        match, limit = key[:2]
        names = list(picks) or [anchor]
        if not picks or not groups:
            others = [n for n in pools[key] if n not in used and n not in names]
            others.sort(key=lambda n: digest([seed, anchor, n]))
            names.extend(others[: count - len(names)])
        sites = [homes[n] if n in homes else convert(by_id[n]) for n in names]
        # SC2 can only apply one tech state per player. Record every
        # addition to a fixture when combining different tech states.
        upgrades = {}
        for field in ("p1_upgrades", "p2_upgrades"):
            tech = set().union(*(by_id[n].get(field, []) for n in names))
            upgrades[field] = sorted(tech)
            if share_upgrades:
                for site, n in zip(sites, names):
                    site["source"]["extra_" + field] = sorted(
                        tech.difference(by_id[n].get(field, []))
                    )
        # Prefer fresh contacts. Never stack successive samples of one pro game.
        seen = set()
        for f in sorted(
            contacts[match],
            key=lambda f: (visits[f["source"]["key"]], digest([seed, anchor, f])),
        ):
            if len(sites) == count:
                break
            replay = f["source"]["key"]
            if replay not in seen:
                seen.add(replay)
                sites.append(f)
        if len(sites) < count:
            blocked[anchor] = "too few compatible fights"
            continue
        visits.update(seen)
        used.update(names)
        row = scenario(match, sites, "mixed", macro)
        row.update(
            max_loops=limit,
            **upgrades,
            home_workers=macro,
            source="mixed-drills",
        )
        if home_defense:
            row["description"] = (
                "Defend the original mineral line while fighting at distant sites."
            )
        row["id"] += "-" + digest(row)[:12]
        arena.parse_fights(row)
        rows.append(row)
    return rows, blocked


def isolated_drill(row, site=1):
    if len(row.get("fights", [])) < 2 or not row["fights"][0]["source"].get("drill_id"):
        raise ValueError("expected an original drill with additional fights")
    if not 1 <= site <= len(row["fights"]):
        raise ValueError(f"{row['id']} has no site {site}")
    if site != 1:
        if row["fights"][0]["source"].get("objective") == "protect_workers":
            raise ValueError("use an open field exercise for later site controls")
        return {
            **row,
            "id": f"{row['id']}-alone-{site}",
            "placement_prefix": row["fights"][: site - 1],
            "fights": [row["fights"][site - 1]],
            "description": f"Play only fight {site} at its original location.",
        }
    return {
        **row,
        "id": row.get("solo_id", row["id"] + "-alone"),
        "fights": row["fights"][:1],
        "description": "Play the first original drill without the other fights.",
    }


def approach_drill(row, delay):
    """Spread small teams into two ranks before the dummy advances."""
    if (
        not row.get("fights")
        or type(delay) is not int
        or not 0 <= delay < row["max_loops"]
    ):
        raise ValueError("expected a mixed drill and an advance inside its duration")
    fights = []
    for fight in row["fights"]:
        src = fight["source"]
        if (
            not (src.get("drill_id") or src.get("key"))
            or src.get("objective") == "protect_workers"
        ):
            raise ValueError("approach drills require open fights with a source")
        out = {"source": dict(src, advance_after=delay, formation="staggered")}
        for side, sign in (("p1_units", -1), ("p2_units", 1)):
            if not 1 <= sum(n for _, n, *_ in fight[side]) <= 10:
                raise ValueError("two ranks fit one to ten units per side")
            units = [name for name, n, *_ in fight[side] for _ in range(n)]
            # Request a separate position for every tag. Spawning a stack
            # lets collision resolution change positions between repeats.
            out[side] = [
                [
                    name,
                    1,
                    sign * (8.25 if i % 2 == 0 else 6.75),
                    0.75 * (i - (len(units) - 1) / 2),
                ]
                for i, name in enumerate(units)
            ]
        fights.append(out)
    name = f"{row['id']}-approach-{delay}"
    return dict(
        row,
        id=name,
        solo_id=name + "-alone",
        fights=fights,
        description=f"Start in two ranks. Enemy orders begin after {delay} loops.",
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output", type=Path)
    p.add_argument("--catalog", type=Path, default=TOOLS / "arena-scenarios.json")
    p.add_argument("--play", type=Path, default=OUTPUT)
    p.add_argument("--since", type=int, choices=(2024, 2025, 2026), default=2025)
    p.add_argument("--sites", type=int, choices=range(2, 6), default=3)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--macro", action="store_true")
    p.add_argument(
        "--home-defense",
        action="store_true",
        help="start with an archived mineral defense and run the economy",
    )
    p.add_argument(
        "--share-upgrades",
        action="store_true",
        help="apply the union of the selected drills' upgrades per player and mark variants",
    )
    p.add_argument(
        "--pick",
        action="append",
        default=[],
        help="require this original drill, repeat for a specific combination",
    )
    p.add_argument("--open-field", action="store_true")
    p.add_argument(
        "--min-pro-units",
        type=int,
        default=1,
        help="minimum unit count on each side of each added pro fight",
    )
    p.add_argument(
        "--pro-value-ratio",
        type=float,
        help="limit the larger pro force's unit value relative to the smaller one",
    )
    p.add_argument(
        "--legacy-only", action="store_true", help="use only existing drills"
    )
    p.add_argument(
        "--controls",
        type=Path,
        help="also write a catalog playing the first drill alone",
    )
    variants = p.add_mutually_exclusive_group()
    variants.add_argument(
        "--approach",
        type=int,
        metavar="LOOPS",
        help="spread small open teams in a mixed --catalog and delay enemy orders",
    )
    variants.add_argument(
        "--isolate",
        type=int,
        choices=range(1, 6),
        help="play only this site from an existing mixed --catalog",
    )
    args = p.parse_args()
    if args.controls and args.controls.resolve() == args.output.resolve():
        p.error("use separate files for controls and exercises")
    archive = json.loads(args.catalog.read_text())["scenarios"]
    if args.isolate or args.approach is not None:
        if args.controls or args.output.resolve() == args.catalog.resolve():
            p.error("write exercise variants to a separate output")
        try:
            if args.isolate:
                rows = [isolated_drill(row, args.isolate) for row in archive]
            else:
                rows = [approach_drill(row, args.approach) for row in archive]
        except ValueError as e:
            p.error(str(e))
        args.output.write_text(
            json.dumps({"schema_version": 3, "scenarios": rows}, indent=2) + "\n"
        )
        return
    groups = (
        {}
        if args.legacy_only
        else mine(args.play, since=args.since, open_only=args.open_field)
    )
    try:
        rows, blocked = compose(
            arena_module(),
            archive,
            groups,
            args.sites,
            args.seed,
            args.macro,
            args.pick,
            share_upgrades=args.share_upgrades,
            home_defense=args.home_defense,
            pro_value_ratio=args.pro_value_ratio,
            min_pro_units=args.min_pro_units,
        )
    except ValueError as e:
        p.error(str(e))
    if not rows:
        p.error("no compatible combinations at this size")
    args.output.write_text(
        json.dumps(
            {"schema_version": 3, "scenarios": rows, "excluded": blocked}, indent=2
        )
        + "\n"
    )
    if args.controls:
        args.controls.write_text(
            json.dumps(
                {"schema_version": 3, "scenarios": [isolated_drill(r) for r in rows]},
                indent=2,
            )
            + "\n"
        )
    legacy = sum("drill_id" in f["source"] for r in rows for f in r["fights"])
    print(
        f"{len(rows)} exercises, {legacy} original drills, {len(rows) * args.sites - legacy} pro sites"
    )
    print("Exclusions", dict(Counter(blocked.values())))


if __name__ == "__main__":
    main()
