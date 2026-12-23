"""Test an assault and a home raid with three waves and optional detection."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from assault_study import frames, replay, score
from breakoff_review import trace_until_end
from front_response import analyze, reserve_retention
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
ACROPOLIS = "AcropolisAIE.SC2Map"
TORCHES = "TorchesAIE_v4.SC2Map"
# Each entry gives the home, opponent, natural, Lurker line, wave start
# and the raid offset at the home mineral line.
FIELDS = {
    ACROPOLIS: (HOME, AWAY, [33.5, 113.5], (119, 71), (104, 80), (3.5, 3.5)),
    TORCHES: (
        [124.5, 159.5],
        [124.5, 48.5],
        [95.5, 157.5],
        (100, 63),
        (92, 61),
        (-4.5, -4.5),
    ),
}


def waves(army, detector, *, lurkers=3, wide=False, slow=False, field=ACROPOLIS):
    _, away, _, defense, start, _ = FIELDS[field]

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

    x, y = defense[0] - away[0], defense[1] - away[1]
    result = []
    if lurkers:
        result.append(spawn(40, 503, lurkers, x, y))
    result.append(spawn(40, 107, 4, x, y - 1))
    if detector:
        result.append(spawn(40, 129, 1, x - 4, y + 3, True))
    _, kind, count = ARMIES[army]
    ticks = (40, 240, 440) if slow else (40, 144, 248)
    dx, dy = start[0] - away[0], start[1] - away[1]
    if wide:
        dx, dy = dx - 4, dy - 5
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


def front(
    army,
    detector,
    *,
    lurkers=3,
    raid=False,
    wide=False,
    slow=False,
    reserve=0,
    reserve_wave=2,
    raid_tick=144,
    field=ACROPOLIS,
):
    # The guest places units relative to the host, unlike the siege drill.
    if reserve_wave not in (1, 2) or raid_tick not in (144, 248, 440):
        raise ValueError("unsupported reserve or raid timing")
    moves = waves(army, detector, lurkers=lurkers, wide=wide, slow=slow, field=field)
    home, away, natural, _, _, offset = FIELDS[field]
    for w in moves:
        w["dx"] += away[0] - home[0]
        w["dy"] += away[1] - home[1]
    if reserve:
        # Split the same wave so a local response costs units at the front.
        if not 0 < reserve < ARMIES[army][2]:
            raise ValueError("reserve must leave attackers at the front")
        wave = [w for w in moves if w["kind"] == ARMIES[army][1]][reserve_wave - 1]
        wave["count"] -= reserve
        moves.append(wave | {"count": reserve, "dx": -3.5, "dy": 0.0})
    if raid:
        moves.insert(
            next(i for i, w in enumerate(moves) if w["kind"] == ARMIES[army][1]),
            {
                "tick": raid_tick,
                "kind": 105,
                "count": 4 if raid is True else raid,
                "dx": offset[0],
                "dy": offset[1],
                "ally": False,
            },
        )
    return {
        "home": home,
        "natural": natural,
        "focus": False,
        "waves": [],
        "front": moves,
    }


def regroup_front(army, field, raid):
    """Send the first wave into the defense. Give home two half waves."""
    spec = front(army, False, field=field)
    wall, hydras, squad = spec["front"][:3]
    # Four supply in each unit type, split into two equal reinforcements.
    size = {"marines": 4, "lings": 8, "zealots": 2, "stalkers": 2, "roaches": 2}[army]
    reserve = squad | {"count": size // 2, "dx": -3.5, "dy": 0}
    spec["front"] = [
        wall,
        hydras,
        squad | {"count": size + 2, "dx": wall["dx"] - 4, "dy": wall["dy"] + 2},
        reserve,
        reserve | {"tick": 440},
    ]
    if raid:
        dx, dy = FIELDS[field][-1]
        spec["front"].append(
            {"tick": 248, "count": raid, "kind": 105, "ally": False, "dx": dx, "dy": dy}
        )
    return spec


def scenario(army, detector, *, regroup=False, **options):
    if regroup:
        return regroup_front(
            army, options.get("field", ACROPOLIS), options.get("raid", 0)
        )
    return front(army, detector, **options)


def review_front(folder, army, detector, **options):
    report = json.loads((folder / "trial.json").read_text())
    host, guest = report["host"], report["guest"]
    path = folder / "raid.json"
    spec = scenario(army, detector, **options)
    race, kind, _ = ARMIES[army]
    if (
        json.loads(path.read_text()) != spec
        or sha256(path) != host["raid_sha256"]
        or host["raid_sha256"] != guest["raid_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or host["map"] != options.get("field", ACROPOLIS)
        or host["race"] != race
        or host["opponent"] != "Zerg"
    ):
        raise ValueError("unexpected stationary drill setup")
    validate_front_evidence(guest["raid"], spec["front"])
    home, away, *_ = FIELDS[options.get("field", ACROPOLIS)]
    game = replay(host)
    side = host["player_id"]
    if (
        math.dist(game["bases"][str(side)][1:], home) > 1
        or math.dist(game["bases"][str(3 - side)][1:], away) > 1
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
                if math.dist((x, y), away) <= 15:
                    reached.setdefault(tag, frame["tick"])
    expected = sum(w["count"] for w in spec["front"] if w["ally"] and w["kind"] == kind)
    if len(seen) != expected:
        raise ValueError("incomplete or additional attack waves")
    if options.get("regroup"):
        cutoff = 248 if options.get("raid") else 440
        detail = reserve_retention(samples, home, kind, 40, cutoff)
        if (
            len(detail["spawned_tags"]) != spec["front"][3]["count"]
            or detail["first_contact_tick"] is not None
        ):
            raise ValueError("wrong regrouping cohort or premature contact")
        result["reserve"] = detail
        if not options.get("raid"):
            orders = reserve_retention(samples, home, kind, 40, host["end_tick"] - 4)[
                "long_attack_orders"
            ]
            result["first_departure_order"] = next((o["tick"] for o in orders), None)
    elif options.get("reserve"):
        issued = spec["front"][-1]["tick"]
        cutoff = options.get("raid_tick", 144)
        if issued < cutoff:
            detail = reserve_retention(samples, home, kind, issued, cutoff)
            if (
                len(detail["spawned_tags"]) != options["reserve"]
                or detail["first_contact_tick"] is not None
            ):
                raise ValueError("missing pre-raid units or premature contact")
            result["reserve"] = detail
    if options.get("raid"):
        response = analyze(host, samples, game, home)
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
    parser.add_argument(
        "--regroup",
        action="store_true",
        help="test replacements after the initial attack breaks up",
    )
    parser.add_argument("--reserve", type=int, choices=range(5), default=0)
    parser.add_argument("--map", choices=FIELDS, default=ACROPOLIS)
    parser.add_argument("--reserve-wave", type=int, choices=(1, 2), default=2)
    parser.add_argument("--raid-tick", type=int, choices=(144, 248, 440), default=144)
    parser.add_argument("--wide", action="store_true")
    parser.add_argument("--slow", action="store_true")
    parser.add_argument("--limit", type=int, choices=(704, 720, 1120))
    args = parser.parse_args()
    if args.limit is None:
        args.limit = 720 if args.regroup else 704
    if args.regroup and (
        not args.raider
        or args.overseer
        or args.wide
        or args.slow
        or args.reserve
        or args.reserve_wave != 2
        or args.raid_tick != 144
        or args.lurkers != 3
        or args.limit != 720
    ):
        parser.error(
            "--regroup requires --raider and accepts only --map and --raid variants"
        )
    if not args.raider and (
        args.map != ACROPOLIS
        or args.lurkers != 3
        or args.reserve
        or args.reserve_wave != 2
        or args.raid_tick != 144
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
    level = resolve_map(arena, args.map)
    if args.raider:
        options = {
            "regroup": args.regroup,
            "field": args.map,
            "lurkers": args.lurkers,
            "raid": args.raid,
            "reserve": args.reserve,
            "reserve_wave": args.reserve_wave,
            "raid_tick": args.raid_tick,
            "wide": args.wide,
            "slow": args.slow,
        }
        path = out / "raid.json"
        path.write_text(json.dumps(scenario(args.army, args.overseer, **options)))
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
