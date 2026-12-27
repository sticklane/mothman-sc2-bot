"""Assemble runnable drill definitions from the repo and the recorded gallery."""

import argparse
import hashlib
import json
from collections import Counter
from functools import lru_cache
from pathlib import Path
from tempfile import TemporaryDirectory

from mine_defense import approaches
from mix_drills import TOOLS, arena_module

DEFAULT_MAP = "AcropolisAIE.SC2Map"
SOURCES = (
    "arena-scenarios.json",
    "parallel-defense.json",
    "parallel-guards.json",
    "parallel-relocation.json",
    "parallel-transfer.json",
    "withdrawal.json",
    "eval-loop/baneling_screen.json",
    "eval-loop/expansion_contacts.json",
    "eval-loop/melee_defense.json",
    "eval-loop/production_fights.json",
    "eval-loop/regroup_fights.json",
    "eval-loop/siege_support_fights.json",
)


@lru_cache(maxsize=128)
def definitions(path):
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or not isinstance(data.get("scenarios"), list):
        return {}
    rows = {}
    for row in data["scenarios"]:
        if not isinstance(row, dict) or "our_race" not in row:
            continue  # results have a race but aren't spawn instructions
        if row["id"] in rows:
            raise ValueError(f"duplicate {row['id']} in {path}")
        rows[row["id"]] = row
    return rows


def recorded(clip, checks):
    """Read the original inputs. Never infer unit positions from summaries."""
    path = Path(clip["report"]).resolve()
    name = clip["name"]
    if not path.is_relative_to(checks):
        raise ValueError("report outside runtime checks")
    cmd = path.parent / "command.json"
    if path.name == "result.json":
        source = path.parent / "cases.json"
    elif cmd.exists():
        (mount,) = [
            v.split(":")[0]
            for v in json.loads(cmd.read_text())
            if v.endswith(":/harness/custom-scenarios.json:ro")
        ]
        source = Path(mount)
    else:
        # Some older runs retained only the parent catalog and per-drill stream.
        candidates = {}
        for folder in path.parents:
            if folder == checks:
                break
            for file in sorted(folder.glob("*.json")):
                if file.stat().st_size > 2_000_000 or not file.resolve().is_relative_to(
                    checks
                ):
                    continue
                row = definitions(file).get(name)
                if row:
                    candidates[file] = row
        if candidates:
            if len({json.dumps(r, sort_keys=True) for r in candidates.values()}) > 1:
                raise ValueError(f"ambiguous source for {name}")
            return next(iter(candidates.values())), str(next(iter(candidates)))
        for row in approaches("roach"):
            if name == row["id"]:
                return row, "mine_defense.approaches('roach')"
        raise ValueError(f"missing definition for {name}")
    if not any(
        source.resolve().is_relative_to(root)
        for root in (checks, checks.parents[2] / "snapshots")
    ):
        raise ValueError("catalog outside checks and snapshots")
    return definitions(source)[name], str(source)


def migrate(row):
    # In old fixed wall drills each arrival represented two Zerglings.
    # Split raids still expect pairs. Only anchored breaches changed formats.
    if row.get("p2_breach") and row.get("breach_anchor") and row.get("p2_raid_pairs"):
        if row.get("breach_arrivals"):
            raise ValueError("ambiguous reinforcement count")
        row = row.copy()
        row["breach_arrivals"] = [v for v in row.pop("p2_raid_pairs") for _ in range(2)]
    return row


def build(runtime, tools=TOOLS):
    definitions.cache_clear()
    runtime = runtime.resolve()
    arena = arena_module()
    rows, maps, sources, excluded, overrides, migrated = {}, {}, {}, {}, {}, []

    def add(row, source, map_name=DEFAULT_MAP):
        name = row["id"]
        if name in rows:
            if rows[name] != row:
                overrides.setdefault(name, []).append(source)
            return
        row_map = row.get("map") or map_name
        if not row_map.endswith(".SC2Map") or Path(row_map).name != row_map:
            raise ValueError(f"invalid map for {name}")
        rows[name], maps[name], sources[name] = row, row_map, source

    # Shipped definitions take precedence over historical versions with the same ID.
    for file in SOURCES:
        catalog = definitions(tools / file)
        if not catalog:
            raise ValueError(f"empty repository catalog {file}")
        for row in catalog.values():
            add(row, file)
    shipped = set(rows)
    clips = json.loads((runtime / "drill-gallery/index.json").read_text())["clips"]
    for clip in clips:
        if clip["collection"] != "Additional":
            continue
        name = clip["name"]
        try:
            row, source = recorded(clip, runtime / "checks")
            if (row["our_race"], row["enemy_race"]) != (clip["race"], clip["enemy"]):
                raise ValueError("recorded matchup disagrees with catalog")
            if row.get("map") and row["map"] != clip["map"]:
                raise ValueError("recorded map disagrees with catalog")
            add(row, source, clip["map"])
        except (KeyError, OSError, ValueError) as error:
            if name in shipped:
                overrides.setdefault(name, []).append(clip["report"])
            else:
                excluded[name] = {"source": clip["report"], "reason": str(error)}
    for name, row in list(rows.items()):
        try:
            rows[name] = migrate(row)
            if row is not rows[name]:
                migrated.append(name)
            if "fights" in row:
                arena.parse_fights(
                    {**row, "fights": row.get("placement_prefix", []) + row["fights"]}
                )
        except ValueError as error:
            if name in shipped:
                raise
            excluded[name] = {"source": sources.pop(name), "reason": str(error)}
            del rows[name], maps[name]
    return {
        "schema_version": 3,
        "scenarios": list(rows.values()),
        "maps": maps,
        "sources": sources,
        "excluded": excluded,
        "superseded": overrides,
        "expanded_breach_pairs": migrated,
    }


def expansion(runtime, primary):
    """Keep archived variants distinct without letting them replace current drills."""
    checks = runtime.resolve() / "checks"
    files = {
        "cases.json",
        "pair-drills.json",
        "catalog.json",
        "fronts.json",
        "spell-drills.json",
    }
    paths = [
        path
        for path in checks.rglob("*.json")
        if (path.name in files or path.match("profight-rotation-*/all.json"))
        and path.stat().st_size < 2_000_000
        and path.resolve().is_relative_to(checks)
    ]
    definitions.cache_clear()
    known = set(primary["maps"]) | set(primary["excluded"])
    rows, sources, maps, variants, seen = {}, {}, {}, {}, set()
    defaults = []
    for file in sorted(
        paths, key=lambda p: (p.stat().st_mtime_ns, str(p)), reverse=True
    ):
        for name, row in definitions(file).items():
            if name in known:
                continue
            # A second review of an unchanged scenario isn't another start.
            config = {
                k: v
                for k, v in row.items()
                if k not in {"description", "reference", "fast_core"}
            }
            key = hashlib.sha256(
                json.dumps(config, sort_keys=True).encode()
            ).hexdigest()
            if key in seen:
                continue
            seen.add(key)
            case = name
            if case in rows:
                case = f"{name}-variant-{key[:12]}"
                if case in rows or case in known:
                    raise ValueError(f"variant ID collision for {case}")
                variants[case] = name
            # The expansion is never part of the curated core smoke suite.
            rows[case] = dict(row, id=case, fast_core=False)
            sources[case] = str(file)
            report = file.with_name("result.json")
            map_name = row.get("map")
            if not map_name and file.name == "cases.json" and report.is_file():
                map_name = json.loads(report.read_text()).get("map")
            if not map_name:
                defaults.append(case)
                map_name = DEFAULT_MAP
            if not map_name.endswith(".SC2Map") or Path(map_name).name != map_name:
                raise ValueError(f"invalid map for {case}")
            maps[case] = map_name
    return {
        "schema_version": 3,
        "scenarios": list(rows.values()),
        "maps": maps,
        "sources": sources,
        "excluded": {},
        "variants": variants,
        "defaulted_map": defaults,
    }


def worker_starts(arena, scenarios):
    """Count configured mining starts. Only a live observation can confirm harvest orders."""
    def workers(entries):
        return sum(n for name, n, *_ in entries if arena.UNIT_IDS[name] in arena.WORKER_IDS)

    counts = Counter()
    for case in scenarios:
        ours = workers(case.p1_units)
        theirs = workers(case.p2_units)
        natural = workers(case.p1_natural_units)
        # Protect-workers fights already include their home workers in p1_units.
        if case.home_workers and not arena.worker_raid(case):
            ours += arena.home_worker_spawn(case.fights, case.our_race)[1]
        total = ours + theirs + natural + workers(case.p2_natural_units)
        if not total:
            continue
        mining = workers(arena.warmup_workers(case)) + natural
        if case.use_p2_main_base:
            mining += theirs
        counts["all_mining" if mining == total else "mixed" if mining else "no_mining"] += 1
    return dict(counts)


def write(data, out):
    out.parent.mkdir(parents=True, exist_ok=True)
    arena = arena_module()
    with TemporaryDirectory(dir=out.parent) as folder:
        path = Path(folder) / "catalog.json"
        path.write_text(json.dumps(data, sort_keys=True) + "\n")
        parsed = arena.load_scenarios(str(path))
        errors = arena.validate_scenarios(parsed)
        if errors:
            raise ValueError(errors[:10])
        path.replace(out)
    print(
        len(parsed),
        Counter(s.our_race for s in parsed),
        "excluded",
        len(data["excluded"]),
        "configured worker starts",
        worker_starts(arena, parsed),
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--expansion", type=Path)
    args = parser.parse_args()
    catalog = build(args.runtime)
    write(catalog, args.out)
    if args.expansion:
        write(expansion(args.runtime, catalog), args.expansion)
