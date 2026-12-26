"""Measure a tagged ground unit taking the same march with the door held or released.

The Acropolis layouts use the wall fixtures' observed structure centers.
Scripted commands isolate physical passage from combat and bot decision scores.
"""

import argparse
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from observe_workers import BUILD, client
from production_exit_drill import create, observe, order, own, point
from worker_choice import start

MOVE = 16
HOLD = 18
RAISE = 558
LOWER = 556
TERRAN = {
    "buildings": [(47, 136.0, 47.0), (47, 133.0, 50.0), (21, 133.5, 47.5)],
    "guard": None,
    "marcher": (48, 131.75, 50.4),
    "gap": (133.0, 50.0),
    "goal": (136.7, 52.25),
    "axis": 0,
    "footprint": 1.0,
}
PROTOSS = {
    "buildings": [
        (59, 143.5, 58.5),
        (1910, 143.0, 68.0),
        (60, 141.0, 66.0),
        (62, 137.5, 67.5),
        (62, 139.5, 71.5),
        (72, 142.5, 70.5),
    ],
    "guard": (73, 138.5, 69.5),
    "marcher": (74, 140.0, 69.5),
    "gap": (138.5, 69.5),
    "goal": (135.5, 69.5),
    "axis": 0,
    "release": (141.0, 68.9),
}


def north(pylon_y):
    # Observed north wall. Moving just the Pylon frees the path from the
    # Nexus to the door without changing either side of the door itself.
    return {
        "buildings": [
            (59, 32.5, 113.5),
            (62, 37.5, 101.5),
            (60, 36.0, pylon_y),
            (1910, 34.0, 104.0),
            (72, 33.5, 101.5),
            (62, 38.5, 104.5),
        ],
        "guard": (73, 35.5, 101.5),
        "marcher": (74, 33.9, 110.0),
        "gap": (35.5, 101.5),
        "goal": (40.5, 93.5),
        "axis": 1,
        "release": (37.0, 96.0),
    }


def match_unit(obs, kind, origin):
    units = own(obs, kind)
    if not units:
        raise RuntimeError(f"missing unit type {kind} at {origin}")
    actor = min(units, key=lambda u: math.dist(point(u), origin))
    if math.dist(point(actor), origin) > 0.6:
        raise RuntimeError(
            f"engine displaced type {kind}: {point(actor)}, expected {origin}"
        )
    return actor


def crossing(frames, initial, gap, goal, axis, footprint=None):
    direction = math.copysign(1.0, goal[axis] - gap[axis])
    boundary = gap[axis]
    orthogonal = 1 - axis
    past = None
    through = None
    reached = None
    prior = initial
    for tick, xy in frames:
        if footprint is not None:
            if through is None and all(abs(a - b) < footprint for a, b in zip(xy, gap)):
                through = tick
        elif (
            (prior[axis] - boundary) * direction
            < 0.0
            <= (xy[axis] - boundary) * direction
        ):
            cross_fraction = (boundary - prior[axis]) / (xy[axis] - prior[axis])
            at_crossing = prior[orthogonal] + cross_fraction * (
                xy[orthogonal] - prior[orthogonal]
            )
            if abs(at_crossing - gap[orthogonal]) <= 0.8 and through is None:
                through = tick
        if (xy[axis] - boundary) * direction >= 1.5 and past is None:
            past = tick
        if math.dist(xy, goal) <= 0.9 and reached is None:
            reached = tick
        prior = xy
    return {"crossed_gap": through, "cleared_wall_line": past, "reached_goal": reached}


def run(rpc, args, case, release, restart):
    from s2clientprotocol import query_pb2
    from s2clientprotocol import sc2api_pb2 as sc

    def must(actor, ability, tile=None):
        receipt = order(rpc, actor, ability, tile)
        if receipt != [1]:
            raise RuntimeError(
                f"order {ability} rejected for tag {actor.tag}: {receipt}"
            )
        return [actor.tag, ability, tile, receipt]

    start(rpc, args, restart)
    (own_hall,) = own(observe(rpc, 4).observation, 18 if case is TERRAN else 59)
    pieces = [*case["buildings"], case["marcher"]]
    if case["guard"]:
        pieces.append(case["guard"])
    create(rpc, pieces)
    staged = observe(rpc, 8).observation
    wall = [match_unit(staged, kind, (x, y)) for kind, x, y in case["buildings"]]
    kind, x, y = case["marcher"]
    marcher = match_unit(staged, kind, (x, y))
    initial = point(marcher)
    query = query_pb2.RequestQuery()
    for target in (case["gap"], case["goal"]):
        route = query.pathing.add(unit_tag=marcher.tag)
        route.end_pos.x, route.end_pos.y = target
    lengths = [p.distance for p in rpc(query=query).query.pathing]
    depot_tags = {u.tag for u in wall if u.unit_type == 47}
    guard = match_unit(staged, case["guard"][0], case["gap"]) if case["guard"] else None
    receipts = (
        [must(u, RAISE) for u in wall if u.tag in depot_tags]
        if depot_tags
        else [must(guard, HOLD)]
    )
    ready = observe(rpc, 24).observation
    closed = {u.tag: u.unit_type for u in ready.raw_data.units if u.tag in depot_tags}
    if depot_tags and set(closed.values()) != {19}:
        raise RuntimeError(f"wall never raised: {closed}")
    receipts.append(must(marcher, MOVE, case["goal"]))
    frames = []
    errors = []
    gate = None
    initial_clock = ready.game_loop
    for elapsed in range(4, 257, 4):
        response = observe(rpc, 4)
        obs = response.observation
        if obs.game_loop != initial_clock + elapsed:
            raise RuntimeError("diverged fixture clock")
        errors.extend(
            [elapsed, e.unit_tag, e.ability_id, e.result]
            for e in response.action_errors
        )
        (actor,) = [u for u in own(obs, kind) if u.tag == marcher.tag]
        frames.append([elapsed, point(actor)])
        if elapsed == 64:
            if release:
                if depot_tags:
                    receipts.extend(
                        must(u, LOWER) for u in own(obs, 19) if u.tag in depot_tags
                    )
                else:
                    receipts.append(must(guard, MOVE, case["release"]))
            gate = {
                "depots": [
                    [u.tag, u.unit_type]
                    for u in obs.raw_data.units
                    if u.tag in depot_tags
                ],
                "guard": next(
                    (
                        point(u)
                        for u in obs.raw_data.units
                        if guard and u.tag == guard.tag
                    ),
                    None,
                ),
            }
        if elapsed == 96:
            receipts.append(must(actor, MOVE, case["goal"]))
    replay = rpc(save_replay=sc.RequestSaveReplay()).save_replay.data
    if not replay:
        raise RuntimeError("missing SC2 passage replay")
    return {
        "spawn": point(own_hall),
        "initial": initial,
        "path_to_gap_and_goal": lengths,
        "powered": all(u.is_powered for u in wall if u.unit_type not in (59, 60))
        if guard
        else None,
        "actor": [marcher.tag, kind],
        "wall": [[u.tag, u.unit_type, point(u)] for u in wall],
        "guard": None if guard is None else [guard.tag, point(guard)],
        "gap": case["gap"],
        "goal": case["goal"],
        "before_release": gate,
        "after_types": [
            [u.tag, u.unit_type] for u in obs.raw_data.units if u.tag in depot_tags
        ],
        "after_guard": next(
            (point(u) for u in obs.raw_data.units if guard and u.tag == guard.tag), None
        ),
        "receipts": receipts,
        "errors": errors,
        "frames": frames,
        "passage": crossing(
            frames,
            initial,
            case["gap"],
            case["goal"],
            case["axis"],
            case.get("footprint"),
        ),
    }, replay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sc2", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--race", choices=("Terran", "Protoss"), required=True)
    parser.add_argument(
        "--north",
        action="store_true",
        help="Test the north Protoss door with a blocked and a clear approach",
    )
    args = parser.parse_args()
    if args.north and args.race != "Protoss":
        parser.error("--north requires --race Protoss")
    args.map, args.seed = "AcropolisAIE.SC2Map", 789
    args.out.mkdir(parents=True)
    case = TERRAN if args.race == "Terran" else PROTOSS
    if args.north:
        case = north(107.0)
    results = {}
    with (
        TemporaryDirectory(dir=args.out) as temp,
        client(args.sc2.resolve(), temp) as rpc,
    ):
        arms = ["closed", "release"]
        if args.north:
            arms.append("obstructed")
        for name in arms:
            results[name], replay = run(
                rpc,
                args,
                north(106.0) if name == "obstructed" else case,
                name != "closed",
                restart=bool(results),
            )
            (args.out / f"{name}.SC2Replay").write_bytes(replay)
    closed, opened = results["closed"], results["release"]
    checks = {
        "matched_setup": all(
            closed[field] == opened[field]
            for field in (
                "spawn",
                "initial",
                "actor",
                "wall",
                "guard",
                "gap",
                "goal",
                "before_release",
            )
        ),
        "closed_denies_gap": closed["passage"]["crossed_gap"] is None
        and closed["passage"]["reached_goal"] is None,
        "no_action_errors": not closed["errors"] and not opened["errors"],
        "opened_clears_gap": (opened["passage"]["crossed_gap"] or 0) > 64
        and opened["passage"]["reached_goal"] is not None,
    }
    if args.north:
        tight = results["obstructed"]
        checks.update(
            same_start=all(
                tight[k] == opened[k]
                for k in ("spawn", "actor", "initial", "guard", "gap", "goal")
            ),
            power_preserved=all(r["powered"] for r in results.values()),
            approach_restored=tight["path_to_gap_and_goal"] == [0, 0]
            and all(d > 0 for d in opened["path_to_gap_and_goal"])
            and not tight["errors"]
            and tight["passage"]["crossed_gap"] is None
            and tight["passage"]["reached_goal"] is None,
        )
    (args.out / "result.json").write_text(
        json.dumps(
            {
                "map": args.map,
                "seed": args.seed,
                "engine": BUILD,
                "arms": results,
                "checks": checks,
            },
            indent=2,
        )
        + "\n"
    )
    print(
        json.dumps(
            checks | {name: result["passage"] for name, result in results.items()}
        )
    )
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
