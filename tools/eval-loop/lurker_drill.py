"""Replay the Acropolis approach with three waves and optional detection."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from assault_study import frames, replay, score
from breakoff_review import trace_until_end
from front_response import analyze
from native_duel import run_duel, validate_front_evidence
from native_match import resolve_map, run_match
from native_opening import sha256

ARMIES = {
    "lings": ("Zerg", 105, 26),
    "roaches": ("Zerg", 110, 9),
    "zealots": ("Protoss", 73, 8),
    "stalkers": ("Protoss", 74, 6),
    "marines": ("Terran", 48, 15),
}
HOME = [33.5, 138.5]
AWAY = [142.5, 33.5]


def waves(army, detector, *, lurkers=3, wide=False, slow=False):
    # Relative to the defending main, on the approach in the ZvZ replay.
    def spawn(tick, kind, count, dx, dy, ally=False):
        return {
            "tick": tick,
            "kind": kind,
            "count": count,
            "dx": dx,
            "dy": dy,
            "ally": ally,
        }

    result = []
    if lurkers:
        result.append(spawn(40, 503, lurkers, -23.5, 37.5))
    result.append(spawn(40, 107, 4, -23.5, 36.5))
    if detector:
        result.append(spawn(40, 129, 1, -27.5, 40.5, True))
    _, kind, count = ARMIES[army]
    ticks = (40, 240, 440) if slow else (40, 144, 248)
    dx, dy = (-42.5, 41.5) if wide else (-38.5, 46.5)
    result.extend(spawn(t, kind, count, dx, dy, True) for t in ticks)
    return result


def summarize(match, army, detector):
    setup = match["siege"]
    if (
        not setup.get("at_opponent")
        or setup["anchor"] != AWAY
        or setup["waves"] != waves(army, detector)
    ):
        raise ValueError("different approach or spawn schedule")
    return metrics(match, army, detector, frames(match), replay(match), True)


def metrics(match, army, detector, samples, game, defended):
    spines = [
        f["tick"] for f in samples if any(z[:2] == [12, 4] for z in f.get("zones", []))
    ]

    def observations(enemy, kind):
        return sum(
            any(u[1] == enemy and u[2] == kind for u in f.get("units", []))
            for f in samples
        )

    overseer = observations(False, 129)
    if bool(overseer) != detector or bool(spines) != defended:
        raise ValueError("missing spine contact or incorrect Overseer setup")
    rows = game["kills"]
    side = match["player_id"]
    return {
        "army": army,
        "overseer_frames": overseer,
        "burrowed_lurker_frames": observations(True, 503),
        "spine_frames": len(spines),
        "first_spines": spines[0] if spines else None,
        "last_spines": spines[-1] if spines else None,
        "own_losses": score(rows, side),
        "enemy_losses": score(rows, 3 - side),
        "killed_by_spines": Counter(
            r[2] for r in rows if r[1] == side and r[5] == "LurkerMPBurrowed"
        ),
        "replay_sha256": match["replay_sha256"],
        "binary_sha256": match["binary_sha256"],
    }


def front(army, detector, *, lurkers=3, raid=False, wide=False, slow=False, reserve=0):
    # The guest places units relative to the host, unlike the siege drill.
    moves = waves(army, detector, lurkers=lurkers, wide=wide, slow=slow)
    for w in moves:
        w["dx"] += AWAY[0] - HOME[0]
        w["dy"] += AWAY[1] - HOME[1]
    if reserve:
        # Split the same wave so a local response costs units at the front.
        if not 0 < reserve < ARMIES[army][2]:
            raise ValueError("reserve must leave attackers at the front")
        wave = moves[-2]
        wave["count"] -= reserve
        moves.append(wave | {"count": reserve, "dx": -3.5, "dy": 0.0})
    if raid:
        moves.insert(
            next(i for i, w in enumerate(moves) if w["kind"] == ARMIES[army][1]),
            {
                "tick": 144,
                "kind": 105,
                "count": 4 if raid is True else raid,
                "dx": 3.5,
                "dy": 3.5,
                "ally": False,
            },
        )
    return {
        "home": HOME,
        "natural": [33.5, 113.5],
        "focus": False,
        "waves": [],
        "front": moves,
    }


def review_front(folder, army, detector, **options):
    report = json.loads((folder / "trial.json").read_text())
    host, guest = report["host"], report["guest"]
    path = folder / "raid.json"
    spec = front(army, detector, **options)
    race, kind, count = ARMIES[army]
    if (
        json.loads(path.read_text()) != spec
        or sha256(path) != host["raid_sha256"]
        or host["raid_sha256"] != guest["raid_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or host["race"] != race
        or host["opponent"] != "Zerg"
    ):
        raise ValueError("unexpected stationary drill setup")
    validate_front_evidence(guest["raid"], spec["front"])
    game = replay(host)
    side = host["player_id"]
    if (
        math.dist(game["bases"][str(side)][1:], HOME) > 1
        or math.dist(game["bases"][str(3 - side)][1:], AWAY) > 1
    ):
        raise ValueError("wrong replay start")
    samples = trace_until_end(host)
    result = metrics(
        host, army, detector, samples, game, bool(options.get("lurkers", 3))
    )
    # Count unique actors near the target, including those subsequently lost.
    # Distinguish successful bypasses from an army that just stopped moving.
    seen = set()
    reached = {}
    for frame in samples:
        for tag, enemy, unit, x, y, *_ in frame.get("units", []):
            if not enemy and unit == kind:
                seen.add(tag)
                if math.dist((x, y), AWAY) <= 15:
                    reached.setdefault(tag, frame["tick"])
    if len(seen) != 3 * count:
        raise ValueError("incomplete or additional attack waves")
    if options.get("raid"):
        response = analyze(host, samples, game, HOME)
        if response["first_contact_tick"] is None:
            raise ValueError("no visible raid at the host mineral line")
        result["home_response"] = response
    return result | {
        "result": host["result"],
        "end_tick": host["end_tick"],
        "guest_burrowed_frames": guest["raid"]["burrowed_frames"],
        "first_arrival": min(reached.values(), default=None),
        "arrived": len(reached),
        "minerals_collected": host["score"]["collected_minerals"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "binary", type=Path, help="siege for computer play or matchplay with --raider"
    )
    parser.add_argument("arena", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("army", choices=ARMIES)
    parser.add_argument("--overseer", action="store_true")
    parser.add_argument("--raider", type=Path, help="use a passive Zerg guest")
    parser.add_argument("--lurkers", type=int, choices=(0, 1, 3), default=3)
    parser.add_argument(
        "--raid", nargs="?", type=int, choices=(2, 4, 6, 8), const=4, default=0
    )
    parser.add_argument("--reserve", type=int, choices=range(5), default=0)
    parser.add_argument("--wide", action="store_true")
    parser.add_argument("--slow", action="store_true")
    parser.add_argument("--limit", type=int, choices=(704, 1120), default=704)
    args = parser.parse_args()
    if not args.raider and (
        args.lurkers != 3
        or args.reserve
        or args.raid
        or args.wide
        or args.slow
        or args.limit != 704
    ):
        parser.error("front variants require --raider")
    arena = args.arena.resolve()
    out = args.output.resolve()
    if not out.is_relative_to(arena):
        parser.error("use a new directory under the arena")
    out.mkdir(parents=True)
    race = ARMIES[args.army][0]
    level = resolve_map(arena, "AcropolisAIE.SC2Map")
    if args.raider:
        options = {
            "lurkers": args.lurkers,
            "raid": args.raid,
            "reserve": args.reserve,
            "wide": args.wide,
            "slow": args.slow,
        }
        path = out / "raid.json"
        path.write_text(json.dumps(front(args.army, args.overseer, **options)))
        trial = run_duel(
            args.binary.resolve(),
            level,
            host_race=race,
            guest_race="Zerg",
            seed=6796,
            loop_limit=args.limit,
            gas=True,
            expand=True,
            study_from=4,
            guest_binary=args.raider.resolve(),
            replay=out / "game.SC2Replay",
            raid=path,
        )
    else:
        trial = run_match(
            args.binary.resolve(),
            level,
            race,
            6796,
            [540, 260, 900],
            "Zerg",
            1,
            args.limit,
            gas=True,
            expand=True,
            study_from=4,
            at_opponent=True,
            waves=waves(args.army, args.overseer),
            replay=out / "game.SC2Replay",
        )
    (out / "trial.json").write_text(json.dumps(trial))
    result = (
        review_front(out, args.army, args.overseer, **options)
        if args.raider
        else summarize(trial, args.army, args.overseer)
    )
    (out / "result.json").write_text(json.dumps(result, indent=2))
    print(json.dumps(result))
