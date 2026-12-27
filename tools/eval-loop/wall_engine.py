"""Run focused real-SC2 wall trials with a bot already staged in an arena roster."""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

HARNESS = Path(__file__).resolve().parents[1] / "sc2-tactics-arena.py"
CATALOG = HARNESS.with_name("arena-scenarios.json")
SCENES = {
    "depot-cycle": "sc2-nc-11-terran-depot-wall-raise-and-lower-march",
    "depot-unblock": "sc2-ab-t13-supply-depot-lower-march-out",
    "depot-passage": "terran-raised-ramp-egress",
    "protoss-door": "sc2-nc-12-protoss-natural-wall-door-hold-and-open",
    "incomplete-wall": "sc2-pvz-m02-speedling-flood-incomplete-wall-hold",
    "expansion-block": "sc2-nc-04-probe-deny-enemy-natural-expand",
}
CONTROLS = {
    "active-wall-passage": {
        "runner": "wall_passage_drill.py",
        "evidence": "scripted SC2 controls for a tagged Marine or Stalker crossing a held or released door",
    },
    "expansion-clearance-control": {
        "runner": "expansion_clear_drill.py",
        "evidence": "scripted SC2 placement and foundation around friendly or enemy mobile occupants",
    },
    "simcity-egress": {
        "runner": "production_exit_drill.py",
        "evidence": "scripted engine control for production birth and egress",
    },
    "wall-placement": {
        "runner": "wall_drills.py",
        "evidence": "offline replay geometry for foundations, doors and base blocks",
    },
}


def inventory(catalog):
    scenarios = {
        case["id"]: case for case in json.loads(catalog.read_bytes())["scenarios"]
    }
    result = {}
    for name, identifier in SCENES.items():
        if identifier not in scenarios:  # An older immutable snapshot.
            continue
        case = scenarios[identifier]
        result[name] = {
            "id": identifier,
            "race": case["our_race"],
            "map": case.get("map", "AcropolisAIE.SC2Map"),
            "runner": HARNESS.name,
            "evidence": "packaged bot in real SC2",
        }
    return result | CONTROLS


def command(harness, case, arena, maps, out, bot, seed):
    return [
        sys.executable,
        "-B",
        str(harness),
        "--repo-dir",
        str(harness.parents[1]),
        "--arena-dir",
        str(arena),
        "--maps-dir",
        str(maps),
        "--mode",
        "duel",
        "--opponent",
        "dummy",
        "--challenger",
        bot,
        "--race",
        case["race"],
        "--map",
        case["map"],
        "--suite",
        "all",
        "--workers",
        "1",
        "--step-size",
        "4",
        "--duel-seed",
        str(seed),
        "--scenario-ids",
        case["id"],
        "--out",
        str(out / "arena.json"),
        "--stream-jsonl",
        str(out / "orders.jsonl"),
        "--capture-inputs",
        "--save-replays-dir",
        str(out / "replays"),
    ]


def result(path, case, bot):
    rows = json.loads(path.read_bytes())["scenarios"]
    if len(rows) != 1 or rows[0]["id"] != case["id"] or rows[0]["challenger"] != bot:
        raise ValueError(f"missing matched bot result in {path}")
    row = rows[0]
    if row.get("start_loop") is None or row.get("end_loop", 0) <= row["start_loop"]:
        raise ValueError(f"no live exercise in {path}")
    return {
        key: row[key]
        for key in (
            "id",
            "challenger",
            "duel_seed",
            "p1_start_xy",
            "start_loop",
            "end_loop",
            "end_reason",
            "win_type",
            "formation_check",
            "p1_start_types",
            "p1_end_types",
            "non_combat_metrics",
            "p1_ability_accepted",
            "p1_ability_rejected",
        )
        if key in row
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, help="Immutable arena harness snapshot")
    parser.add_argument("--case", choices=SCENES)
    parser.add_argument("--arena", type=Path)
    parser.add_argument("--maps", type=Path)
    parser.add_argument("--bot")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument("--expected-spawn", nargs=2, type=float, metavar=("X", "Y"))
    args = parser.parse_args(argv)
    harness = (
        HARNESS if args.repo is None else args.repo.resolve() / "tools" / HARNESS.name
    )
    catalog = harness.with_name(CATALOG.name)
    cases = inventory(catalog)
    if args.case is None:
        print(json.dumps(cases, indent=2))
        return
    if not all((args.repo, args.arena, args.maps, args.bot, args.out)):
        parser.error("--case requires --repo, --arena, --maps, --bot and --out")
    if args.case not in cases:
        parser.error(f"{SCENES[args.case]} is missing from {catalog}")
    if args.case == "depot-passage" and args.expected_spawn is None:
        args.expected_spawn = [142.5, 33.5]
    case = cases[args.case]
    out = args.out.resolve()
    out.mkdir(parents=True)
    invocation = command(
        harness,
        case,
        args.arena.resolve(),
        args.maps.resolve(),
        out,
        args.bot,
        args.seed,
    )
    if args.expected_spawn is not None:
        starts = out / "starts.json"
        starts.write_text(json.dumps({case["id"]: args.expected_spawn}) + "\n")
        invocation.extend(("--start-file", str(starts)))
    (out / "command.json").write_text(json.dumps(invocation, indent=2) + "\n")
    with (out / "arena.log").open("w") as log:
        subprocess.run(
            invocation,
            check=True,
            stdout=log,
            stderr=subprocess.STDOUT,
            env=os.environ | {"DRILL_CONTINUOUS_CLOCK": "1"},
        )
    run = result(out / "arena.json", case, args.bot)
    if (
        args.expected_spawn is not None
        and run.get("p1_start_xy") != args.expected_spawn
    ):
        raise ValueError(f"unmatched spawn in {out / 'arena.json'}")
    if args.case == "depot-passage":
        from wall_passage_drill import packaged_unblock

        score = packaged_unblock(out / "arena.json")
        (out / "passage.json").write_text(json.dumps(score, indent=2) + "\n")
        if not score["passed"]:
            raise ValueError(
                f"Insufficient confirmed crossings in {out / 'passage.json'}"
            )
        run["verified_crossings"] = len(score["marine_crossings"])
    print(json.dumps(run, indent=2))


if __name__ == "__main__":
    main()
