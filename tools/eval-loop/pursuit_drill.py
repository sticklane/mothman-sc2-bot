"""Measure whether melee raiders survive pursuit and still threaten the opponent."""

import argparse
import json
import math
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from assault_study import frames, replay
from native_duel import run_duel, validate_front_evidence
from native_match import resolve_map
from native_opening import sha256

MAP = "UltraloveAIE_v2.SC2Map"
SEED = 6792
CASES = (
    "contact",
    "near",
    "far",
    "straight",
    "support",
    "still",
    "marine",
    "reaper",
    "stalker",
)
# Rust Z vs Racket T2, Ultralove, loop 4280. Recreate positions only.
PACK = (
    (125.58, 112.06),
    (126.20, 112.39),
    (126.86, 112.59),
    (126.16, 111.81),
    (126.73, 111.81),
    (127.33, 112.08),
)


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown pursuit case")
    home = [42.5, 46.5]
    front = []

    def unit(ally, kind, x, y, count=1, tick=40):
        front.append(
            {
                "tick": tick,
                "kind": kind,
                "ally": ally,
                "dx": x - home[0],
                "dy": y - home[1],
                "count": count,
            }
        )

    for x, y in PACK:
        unit(True, 105, x, y)
    # Keep the rest of the army separate from the six original pursuers.
    unit(True, 105, 79, 57, 2)
    kind = {"marine": 48, "stalker": 74, "reaper": 49}.get(key, 53)
    unit(False, kind, 119.3 + {"near": 2, "far": -1}.get(key, 0), 114.73)
    if key == "support":
        unit(True, 110, 112, 117, 2, tick=184)
    return {
        "home": home,
        "natural": [102, 121] if key == "straight" else [105, 134],
        "front": front,
        "kite": key != "still",
        "focus": False,
        "waves": [],
    }


def identify(samples, spec):
    old = {u[0] for u in samples[10]["units"]}
    fresh = [u for u in samples[11]["units"] if u[0] not in old]
    pack = {
        u[0]
        for u in fresh
        if not u[1] and u[2] == 105 and any(math.dist(u[3:5], p) < 4 for p in PACK)
    }
    foe = next(w for w in spec["front"] if not w["ally"])
    point = [spec["home"][0] + foe["dx"], spec["home"][1] + foe["dy"]]
    enemies = [
        u[0]
        for u in fresh
        if u[1] and u[2] == foe["kind"] and math.dist(u[3:5], point) < 2
    ]
    if len(pack) != len(PACK) or len(enemies) != 1:
        raise ValueError("missing pursuit participants")
    if any(w["tick"] == 184 for w in spec["front"]):
        prev = {u[0] for u in samples[46]["units"]}
        if (
            sum(
                1
                for u in samples[47]["units"]
                if not u[1] and u[2] == 110 and u[0] not in prev
            )
            != 2
        ):
            raise ValueError("missing support pair")
    return pack, enemies[0]


def review(path, limit, hashes):
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    spec = scenario(path.stem)
    raid = path.with_suffix(".raid")
    common = {
        "map": MAP,
        "map_sha256": hashes["map"],
        "seed": SEED,
        "race": "Zerg",
        "loop_limit": limit,
        "end_tick": limit,
        "result": "Limit",
        "gas": True,
        "expand": True,
        "raid_sha256": sha256(raid),
        "replay_sha256": host["replay_sha256"],
    }
    if (
        json.loads(raid.read_bytes()) != spec
        or any(row.get(k) != v for row in (host, guest) for k, v in common.items())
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
    validate_front_evidence(evidence, spec["front"], kite=spec["kite"])
    game = replay(host)
    side = host["player_id"]
    if math.dist(game["bases"][str(side)][1:], spec["home"]) > 1:
        raise ValueError("reversed start")
    samples = frames(host)
    pack, enemy = identify(samples, spec)
    steps = evidence.get("kite_orders", [])
    if any(actor != enemy or not 44 <= tick < limit for tick, actor, _ in steps):
        raise ValueError("unexpected kiting unit or time")
    base = game["bases"][str(3 - side)][1:]
    seen = [
        (s["tick"], u[5]) for s in samples[11:] for u in s["units"] if u[0] == enemy
    ]
    reached = {
        u[0]
        for s in samples[11:]
        for u in s["units"]
        if u[0] in pack and math.dist(u[3:5], base) <= 10
    }
    kills = Counter(k[2] for k in game["kills"] if k[1] != side)
    return {
        "case": path.stem,
        "limit": limit,
        "survivors": sum(u[0] in pack and u[5] > 0 for u in samples[-1]["units"]),
        "own_losses": dict(Counter(k[2] for k in game["kills"] if k[1] == side)),
        "enemy_losses": dict(kills),
        "worker_kills": kills["Drone"],
        "reached_main": len(reached),
        "last_visible_tick": seen[-1][0],
        "last_visible_hp": seen[-1][1],
        "kite_orders": len(steps),
        "first_difference": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("binary", "raider", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--arena-dir", type=Path, required=True)
    parser.add_argument("--shadow", type=Path)
    parser.add_argument("--limit", type=int, choices=(480, 960), default=480)
    parser.add_argument("--cases", choices=CASES, nargs="+", default=CASES)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--review", action="store_true")
    args = parser.parse_args()
    if len(set(args.cases)) != len(args.cases) or args.jobs < 1:
        parser.error("use distinct cases and a positive job count")
    arena_map = resolve_map(args.arena_dir, MAP)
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
                host_race="Zerg",
                guest_race="Zerg",
                seed=SEED,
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


if __name__ == "__main__":
    main()
