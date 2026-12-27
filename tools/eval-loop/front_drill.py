"""Run fixed-clock SC2 front drills and check both players against the frozen inputs."""

import argparse
import json
import math
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from assault_study import frames, replay
from loss_sources import BUILDINGS
from native_duel import run_duel, validate_front_evidence, validate_raid_evidence
from native_match import resolve_map
from native_opening import sha256


def losses(kills, side):
    result = {
        team: {"units": Counter(), "structures": Counter()} for team in ("own", "enemy")
    }
    for _, owner, kind, _, _, _, structure in kills:
        team = "own" if owner == side else "enemy"
        category = "structures" if structure or kind in BUILDINGS else "units"
        result[team][category][kind] += 1
    return result


def check_finish(host, guest, limit, *, allow_terminal=False):
    result, end = host["result"], host["end_tick"]
    expected = (
        {"Victory": "Defeat", "Defeat": "Victory", "Tie": "Tie"}
        if allow_terminal
        else {}
    )
    complete = result == "Limit" and end == limit and guest["result"] == "Limit"
    terminal = (
        result in expected and guest["result"] == expected[result] and 0 < end <= limit
    )
    if guest["end_tick"] != end or not (complete or terminal):
        raise ValueError("inconsistent drill results or end ticks")


def checked_front(
    path,
    limit,
    hashes,
    spec,
    *,
    arena,
    seed,
    race,
    allow_terminal=False,
    rush=False,
    guest_race="Zerg",
    host_wait_for_support=False,
):
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    check_finish(host, guest, limit, allow_terminal=allow_terminal)
    raid = path.with_suffix(".raid")
    common = {
        "map": arena,
        "map_sha256": hashes["map"],
        "seed": seed,
        "loop_limit": limit,
        "gas": True,
        "expand": True,
        "raid_sha256": sha256(raid),
        "replay_sha256": host["replay_sha256"],
    }
    if (
        json.loads(raid.read_bytes()) != spec
        or any(row.get(k) != v for row in (host, guest) for k, v in common.items())
        or host.get("rush_goal", False) is not rush
        or (host_wait_for_support and host.get("wait_for_support") is not True)
        or host["race"] != race
        or guest["race"] != guest_race
        or host["binary_sha256"] != guest["opponent_binary_sha256"]
        or guest["binary_sha256"] != host["opponent_binary_sha256"]
        or host["binary_sha256"] != hashes["host"]
        or guest["binary_sha256"] != hashes["guest"]
        or host.get("shadow", {}).get("binary_sha256") != hashes["shadow"]
        or guest["player_id"] != 3 - host["player_id"]
        or host["stats"]["rejected"]
        or host["stats"]["delayed_errors"]
        or host["study"]["start"] != 4
    ):
        raise ValueError("unexpected drill settings, build or command errors")
    evidence = guest["raid"]
    if guest_race == "Terran":
        validate_raid_evidence(evidence, spec, host)
    else:
        validate_front_evidence(
            evidence,
            spec["front"],
            kite=spec.get("kite", False),
            withdraw=spec.get("withdraw"),
            flight=spec.get("flight"),
            advance=spec.get("advance", False),
            focus=spec.get("focus", False),
            worker_focus=spec.get("worker_focus"),
            worker_walk=spec.get("worker_walk", ()),
            attack_base=spec.get("attack_base", False),
            breach_at=spec.get("breach_at"),
            home=spec.get("home"),
        )
    game = replay(host)
    side = host["player_id"]
    if math.dist(game["bases"][str(side)][1:], spec["home"]) > 1:
        raise ValueError("reversed start")
    samples = frames(host, allow_terminal=allow_terminal)
    return host, game, samples, evidence


def run_cases(
    description,
    scenario,
    review,
    *,
    arena,
    seed,
    race,
    cases,
    limits,
    rush=False,
    guest_race="Zerg",
    host_support=False,
    host_wait_for_support=False,
    argv=None,
):
    parser = argparse.ArgumentParser(description=description)
    for name in ("binary", "raider", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--arena-dir", type=Path, required=True)
    parser.add_argument("--shadow", type=Path)
    parser.add_argument("--limit", type=int, choices=limits, default=limits[0])
    parser.add_argument("--cases", choices=cases, nargs="+", default=cases)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--review", action="store_true")
    args = parser.parse_args(argv)
    if len(set(args.cases)) != len(args.cases) or args.jobs < 1:
        parser.error("use distinct cases and a positive job count")
    arena_map = resolve_map(args.arena_dir, arena)
    hashes = {
        "host": sha256(args.binary),
        "guest": sha256(args.raider),
        "map": sha256(arena_map),
        "shadow": sha256(args.shadow) if args.shadow else None,
    }

    def run(key):
        path = args.out / (key + ".json")
        if not args.review:
            args.out.mkdir(parents=True, exist_ok=True)
            raid = path.with_suffix(".raid")
            recording = path.with_suffix(".SC2Replay")
            if path.exists() or recording.exists():
                raise FileExistsError("choose a fresh output directory")
            with raid.open("x") as f:
                json.dump(scenario(key), f)
            match = run_duel(
                args.binary,
                arena_map,
                host_race=race,
                host_rush_goal=rush,
                guest_race=guest_race,
                host_support=host_support,
                host_wait_for_support=host_wait_for_support,
                seed=seed,
                loop_limit=args.limit,
                gas=True,
                expand=True,
                study_from=4,
                raid=raid,
                guest_binary=args.raider,
                shadow=args.shadow,
                replay=recording,
            )
            path.write_text(json.dumps(match))
        return review(path, args.limit, hashes)

    with ThreadPoolExecutor(args.jobs) as pool:
        for result in pool.map(run, args.cases):
            print(json.dumps(result), flush=True)
