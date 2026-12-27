"""Run or review paired Zerg natural-defense trials with frozen siege binaries."""

import argparse
import json
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from native_match import run_match
from native_opening import resolve_map, sha256
from rust_outcome import compare_pair

MAP = "PylonAIE_v4.SC2Map"
HOME = [175.5, 76.5]
SEED = 5239179
CAPS = [540, 260, 900]
QUEEN = 126
TRAIN_QUEEN = 1632
BANSHEE = 55
TEMPEST = 496
FLYERS = {BANSHEE: "Banshee", TEMPEST: "Tempest"}
# Difficulty, loop limit, arrival ticks, unit type, number per wave and offset.
CASES = {
    "fast": (1, 6980, (4280, 4880), TEMPEST, 1, -33, -2),
    "tempest": (1, 9728, (6792, 7784), TEMPEST, 1, -33, -2),
    "twice": (1, 9728, (6792, 7784), TEMPEST, 2, -33, -2),
    "main": (1, 9728, (6792, 7784), TEMPEST, 1, -8, 4),
    "banshee": (1, 9728, (6792, 7784), BANSHEE, 1, -33, -2),
    "approach": (3, 10752, (6792, 7784), TEMPEST, 1, -31.5, 8.5),
    "split": (3, 10752, (6792, 7784), TEMPEST, 1, -33, -2),
    "economy": (3, 10752, (6792, 7784), TEMPEST, 1, -26, -10),
    "duo": (3, 10752, (6792, 7784), TEMPEST, 2, -33, 5),
    "marine": (3, 10752, (4300, 5900), 48, 5, -26, 6),
    "stalker": (3, 10752, (4300, 5900), 74, 1, -26, 6),
}


def setup(case):
    difficulty, limit, arrivals, kind, count, dx, dy = CASES[case]
    waves = [
        {"tick": tick, "kind": kind, "count": count, "dx": dx, "dy": dy, "ally": False}
        for tick in arrivals
    ]
    if case == "split":
        waves.append(
            {
                "tick": arrivals[0],
                "kind": BANSHEE,
                "count": 1,
                "dx": -5,
                "dy": -3,
                "ally": False,
            }
        )
    return difficulty, limit, waves


def verify(path, expected, siege):
    game = json.loads(path.read_bytes())
    for key, value in expected.items():
        if game.get(key) != value:
            raise ValueError(f"{path}: unexpected {key}")
    if game.get("siege") != siege:
        raise ValueError(f"{path}: different siege home, waves or options")
    if game["study"]["start"] != 4:
        raise ValueError(f"{path}: expected study from tick 4")
    replay = path.with_suffix(".SC2Replay")
    if Path(game["replay_path"]).resolve() != replay.resolve():
        raise ValueError(f"{path}: replay must be beside the trial")
    if game["replay_sha256"] != sha256(replay):
        raise ValueError(f"{path}: replay hash mismatch")
    return game


def trial(arm, case, map_path, map_digest, review):
    directory, binary_digest = arm
    difficulty, limit, waves = setup(case)
    path = directory / case / "trial.json"
    if not review and not path.parent.exists():
        path.parent.mkdir()
        game = run_match(
            directory / "siege",
            map_path,
            "Zerg",
            SEED,
            CAPS,
            "Protoss",
            difficulty,
            limit,
            timeout=320,
            replay=path.with_suffix(".SC2Replay"),
            gas=True,
            expand=True,
            wait_for_support=True,
            study_from=4,
            waves=waves,
        )
        with path.open("x") as stream:
            json.dump(game, stream)
    expected = {
        "binary_sha256": binary_digest,
        "map": MAP,
        "map_sha256": map_digest,
        "race": "Zerg",
        "requested": "Zerg",
        "opponent_requested": "Protoss",
        "opponent": "Protoss",
        "player_id": 1,
        "seed": SEED,
        "caps": CAPS,
        "difficulty": difficulty,
        "loop_limit": limit,
        "gas": True,
        "expand": True,
        "wait_for_support": True,
    }
    siege = {
        "home": HOME,
        "waves": waves,
        "recall": False,
        "reserve": False,
        "shelter": False,
        "steady": False,
    }
    receipt = sha256(path)
    return path, receipt, verify(path, expected, siege)


def queens_at(frame):
    return [u for u in frame["units"] if not u[1] and u[2] == QUEEN and u[5] > 0]


def positions(units):
    return [{"tag": u[0], "kind": u[2], "xy": u[3:5], "hp": u[5]} for u in units]


def evidence(game, outcome, until):
    frames = [frame for frame in game["study"]["frames"] if 4 <= frame["tick"] <= until]
    natural = game["stats"]["expansion_complete"]
    natural = natural if natural and natural <= until else None
    waves = game["siege"]["waves"]
    first_wave = min(wave["tick"] for wave in waves)
    wave_types = {wave["kind"] for wave in waves}
    ready = {}
    train = []
    contact = None
    for frame in frames:
        tick = frame["tick"]
        queens = queens_at(frame)
        for queen in queens:
            ready.setdefault(queen[0], tick)
        for command in frame["commands"]:
            if command["ability"] == TRAIN_QUEEN and command["code"] == 1:
                train.append({"tick": tick, "halls": command["tags"]})
        enemies = [u for u in frame["units"] if u[1] and u[2] in wave_types]
        if contact is None and tick >= first_wave and enemies:
            contact = {
                "tick": tick,
                "queens": positions(queens),
                "enemies": positions(enemies),
            }
    return {
        "natural_complete_tick": natural,
        "accepted_train_queen": train,
        "queen_ready": [
            {
                "tag": tag,
                "tick": tick,
                "ticks_after_natural": None if natural is None else tick - natural,
                "ticks_before_contact": None
                if contact is None
                else contact["tick"] - tick,
            }
            for tag, tick in ready.items()
        ],
        "first_visible_wave_type_at_or_after_arrival": contact,
        "enemy_credited_losses": {
            unit: outcome["ours"]["losses"].get(unit, 0)
            for unit in ("Drone", "Queen", "Hatchery")
        },
        "wave_flyer_kills": {
            FLYERS[kind]: outcome["enemy"]["losses"].get(FLYERS[kind], 0)
            for kind in sorted(wave_types & FLYERS.keys())
        },
        "trade": outcome["trade"],
    }


def run(arena, base, staffed, cases, *, jobs, review):
    directories = [path.resolve() for path in (base, staffed)]
    if directories[0] == directories[1]:
        raise ValueError("use separate arm directories")
    if len(set(cases)) != len(cases):
        raise ValueError("duplicate case")
    arms = [(path, sha256(path / "siege")) for path in directories]
    map_path = resolve_map(arena, MAP)
    map_digest = sha256(map_path)

    def pair(case):
        (before, base_receipt, baseline), (after, staffed_receipt, candidate) = [
            trial(arm, case, map_path, map_digest, review) for arm in arms
        ]
        receipts = [base_receipt, staffed_receipt]
        result = compare_pair(before, after)
        if receipts != [sha256(path) for path in (before, after)]:
            raise ValueError(f"{case}: trial receipt changed during review")
        replays = [game["replay_sha256"] for game in (baseline, candidate)]
        if replays != [
            sha256(path.with_suffix(".SC2Replay")) for path in (before, after)
        ]:
            raise ValueError(f"{case}: trial replay changed during review")
        until = result["comparison_tick"]
        return {
            "case": case,
            "waves": baseline["siege"]["waves"],
            "comparison_tick": until,
            "first_changed_orders": result["change"],
            "prefix_check": result["prefix_check"],
            "end_ticks": result["end_ticks"],
            "results": result["results"],
            "before": evidence(baseline, result["before"], until),
            "after": evidence(candidate, result["after"], until),
            "replay_sha256": replays,
            "trial_sha256": receipts,
        }

    with ThreadPoolExecutor(jobs) as pool:
        pairs = list(pool.map(pair, cases))
    if sha256(map_path) != map_digest or any(
        sha256(path / "siege") != digest for path, digest in arms
    ):
        raise ValueError("map or binary changed during the batch")
    return {
        "map": MAP,
        "map_sha256": map_digest,
        "home": HOME,
        "seed": SEED,
        "caps": CAPS,
        "arm_binary_sha256": [digest for _, digest in arms],
        "pairs": pairs,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("base", type=Path)
    parser.add_argument("staffed", type=Path)
    parser.add_argument(
        "--review", action="store_true", help="review saved trials only"
    )
    parser.add_argument("--cases", nargs="+", choices=tuple(CASES), default=list(CASES))
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    # The replay decoder can also use the arena's local protocol packages.
    pylibs = args.arena.resolve() / "pylibs"
    if pylibs.is_dir():
        sys.path.append(str(pylibs))
    result = run(
        args.arena,
        args.base,
        args.staffed,
        args.cases,
        jobs=args.jobs,
        review=args.review,
    )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
