"""Compare two Rust siege builds on hidden, visible and transient expansion blocks."""

import argparse
import json
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
from pathlib import Path

import blocked_expansion
from native_match import resolve_map, run_match
from native_opening import sha256
from route_stalls import compare


def enemy(tick, kind, x, y, count=1):
    return {"tick": tick, "kind": kind, "count": count, "ally": False, "dx": x, "dy": y}


@dataclass(frozen=True)
class Case:
    map: str
    race: str
    opponent: str
    seed: int
    waves: tuple
    limit: int = 8064
    rush: bool = False
    difficulty: int = 3

    def policy(self):
        if self.rush:
            return {"rush_goal": True}
        return {"wait_for_support": True, "support_tech": self.race != "Zerg"}


def cases():
    # Only siege sees the injections. No fixture data reaches the planner.
    acropolis = Case(
        "AcropolisAIE.SC2Map",
        "Zerg",
        "Zerg",
        6791,
        (enemy(4456, 137, 2, 25),),
        rush=True,
    )
    trials = {
        "rush-hidden": acropolis,
        "rush-pressure": replace(acropolis, waves=(enemy(4700, 105, 2, 27, 8),)),
        "rush-replacement": replace(
            acropolis,
            seed=6792,
            waves=(enemy(4732, 105, 2, 25, 6), enemy(5156, 137, 1, 53)),
        ),
        "ley-t": Case(
            "LeyLinesAIE_v3.SC2Map",
            "Terran",
            "Terran",
            5232806,
            (enemy(2064, 137, -2, 29),),
            5824,
        ),
        "ley-p": Case(
            "LeyLinesAIE_v3.SC2Map",
            "Protoss",
            "Terran",
            5232806,
            (enemy(1980, 137, -2, 29),),
            5824,
        ),
        "torches-t": Case(
            "TorchesAIE_v4.SC2Map",
            "Terran",
            "Zerg",
            5233450,
            (enemy(2120, 137, -29, 2),),
        ),
        "torches-z": Case(
            "TorchesAIE_v4.SC2Map", "Zerg", "Zerg", 5233450, (enemy(1940, 137, -29, 2),)
        ),
        "magannatha-p": Case(
            "MagannathaAIE_v2.SC2Map",
            "Protoss",
            "Protoss",
            5228800,
            (enemy(2000, 137, -24, -10),),
        ),
    }
    for key in ("rush-hidden", "ley-t", "ley-p", "torches-z"):
        case = trials[key]
        trials[key.removesuffix("-hidden") + "-depot"] = replace(
            case, waves=(dict(case.waves[0], kind=19),)
        )
    for seed in blocked_expansion.CASES:
        trials[f"third-{seed}"] = Case(
            "IncorporealAIE_v4.SC2Map",
            "Zerg",
            "Zerg",
            seed,
            tuple(blocked_expansion.wave(seed)),
            17920,
            difficulty=4,
        )
    return trials


def capture(arena, binary, case, path):
    run = run_match(
        binary,
        resolve_map(arena, case.map),
        case.race,
        case.seed,
        [540, 260, 900],
        case.opponent,
        case.difficulty,
        case.limit,
        gas=True,
        expand=True,
        study_from=4,
        timeout=330,
        waves=list(case.waves),
        replay=path.with_suffix(".SC2Replay"),
        **case.policy(),
    )
    path.write_text(json.dumps(run, separators=(",", ":")))


def validate(game, case):
    expected = {
        "seed": case.seed,
        "race": case.race,
        "opponent": case.opponent,
        "map": case.map,
        "loop_limit": case.limit,
        "difficulty": case.difficulty,
        "gas": True,
        "expand": True,
        "caps": [540, 260, 900],
    }
    for key, value in expected.items():
        if game.get(key) != value:
            raise ValueError(f"unexpected {key} for {case.seed}")
    if (
        game["siege"]["waves"] != list(case.waves)
        or any(
            game["siege"].get(flag)
            for flag in (
                "avoid_blocked_sites",
                "steady",
                "at_opponent",
                "reserve",
                "recall",
                "shelter",
            )
        )
        or bool(game.get("rush_goal")) != case.rush
        or bool(game.get("wait_for_support")) == case.rush
        or ("support_tech" in game) != (case.race != "Zerg")
    ):
        raise ValueError(f"wrong injection or policy for {case.seed}")


def staffed(checkpoints, target, until):
    """Count simultaneous local mineral lines. Transferring workers can be en route."""
    for c in checkpoints:
        if c["tick"] > until:
            break
        active = {b["base"] for b in c["bases"] if b["assigned"] > b["in_transit"]}
        if len(active) >= target:
            return c["tick"]
    return None


def review(case, paths, target):
    games = [json.loads(p.read_bytes()) for p in paths]
    for g in games:
        validate(g, case)
    a, b = games
    if a["siege"] != b["siege"] or a["binary_sha256"] == b["binary_sha256"]:
        raise ValueError("expected identical siege conditions and different builds")
    pair = compare(*paths, release_pair=True)
    end = pair["until"]
    checkpoints = [
        {c["tick"]: c for c in g["checkpoints"] if c["tick"] <= end} for g in games
    ]
    tick = max(checkpoints[0].keys() & checkpoints[1].keys())
    pair.update(checkpoint=tick, target_lines=target)
    for name, g, rows in zip(("before", "after"), games, checkpoints, strict=True):
        c = rows[tick]
        arm = pair[name]
        del arm["routes"]
        arm.update(
            workers=c["workers"] + c["hidden_workers"],
            visible_workers=c["workers"],
            army=c["army"],
            supply=c["used"],
            first_staffed=staffed(g["checkpoints"], target, tick),
            whole_game_first_expansion=g["stats"]["expansion_complete"],
            whole_game_expansion_orders=g["stats"]["expansion_orders"],
            failed_sites=g["stats"].get("failed_sites", []),
        )
    return pair


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--run", type=Path, nargs=3, metavar=("ARENA", "BEFORE", "AFTER")
    )
    parser.add_argument("--jobs", type=int, default=4)
    catalog = cases()
    parser.add_argument("--case", choices=catalog, action="append")
    parser.add_argument(
        "--finish",
        action="store_true",
        help="extend the two persistent natural blocks separately",
    )
    args = parser.parse_args()
    if args.finish:
        if args.case:
            parser.error("--finish selects its own cases")
        catalog = {
            "finish-" + key: replace(catalog[key], limit=17920)
            for key in ("rush-hidden", "torches-z")
        }
    elif args.case:
        catalog = {key: catalog[key] for key in args.case}
    paths = {
        k: [args.output / arm / f"{k}.json" for arm in ("baseline", "verified")]
        for k in catalog
    }
    builds = None
    if args.run:
        arena, *bins = args.run
        builds = list(map(sha256, bins))
        if builds[0] == builds[1]:
            parser.error("need two different siege builds")
        for pair in paths.values():
            for p in pair:
                p.parent.mkdir(parents=True, exist_ok=True)
                if p.exists() or p.with_suffix(".SC2Replay").exists():
                    parser.error(f"refusing to overwrite {p.stem}")
        with ThreadPoolExecutor(args.jobs) as pool:
            jobs = [
                pool.submit(capture, arena, binary, catalog[k], p)
                for k, pair in paths.items()
                for binary, p in zip(bins, pair, strict=True)
            ]
            for job in jobs:
                job.result()
    results = {}
    for k, pair in paths.items():
        data = review(catalog[k], pair, 3 if k.startswith("third-") else 2)
        hashes = [data[arm]["binary"] for arm in ("before", "after")]
        if builds is not None and hashes != builds:
            raise ValueError(f"mixed binaries in {k}")
        builds = hashes
        results[k] = data
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
