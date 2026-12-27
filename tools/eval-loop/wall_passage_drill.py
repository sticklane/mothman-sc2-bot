"""Measure a tagged ground unit taking the same march with the door held or released.

The Acropolis layouts use the wall fixtures' observed structure centers.
Scripted commands isolate physical passage from combat and bot decision scores.
For the packaged terran-raised-ramp-egress fixture, save the replay and inputs
with the arena so --packaged-result can verify the Depot and Marine tags.
"""

import argparse
import hashlib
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
TERRAN_UNBLOCK = {
    **TERRAN,
    "marcher": (48, 136.75, 44.75),
    "release_depot": TERRAN["gap"],
    "approach": (131.75, 50.4),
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


def depot_passage(frames, gap):
    """Require a west approach, observed positions across the Depot, and an east exit."""
    approached = False
    entered = crossed = None
    for tick, (x, y) in frames:
        dx, dy = x - gap[0], y - gap[1]
        if dx <= -1.0:
            approached = True
            entered = crossed = None
        elif approached and abs(dy) < 1.0:
            if dx <= 0.0 and entered is None:
                entered = tick
            elif entered is not None and 0.0 < dx < 1.0 and crossed is None:
                crossed = tick
        if crossed is not None and dx >= 1.5:
            return {"entered": entered, "crossed": crossed, "exited": tick}
        if crossed is None and abs(dy) >= 1.0:
            entered = None
    return None


def packaged_unblock(result):
    from s2clientprotocol import sc2api_pb2 as sc

    (row,) = json.loads(result.read_bytes())["scenarios"]
    if row["id"] != "terran-raised-ramp-egress" or row["p1_start_xy"] != [142.5, 33.5]:
        raise ValueError("expected the south Acropolis raised Depot fixture")
    (capture,) = (result.parent / "replays" / row["duel_inputs"]).glob("*-1")
    start, end = row["start_loop"], row["end_loop"]
    frames = {}
    for path in capture.glob("[0-9]*.pb"):
        tick = int(path.stem)
        if start <= tick <= end:
            obs = sc.Response.FromString(path.read_bytes()).observation.observation
            frames[tick] = {
                u.tag: (u.unit_type, point(u))
                for u in obs.raw_data.units
                if u.alliance == 1
                and u.health > 0
                and not u.is_hallucination
                and u.unit_type in {19, 47, 48}
            }
    if sorted(frames) != list(range(start, end + 1, 4)):
        raise ValueError("missing one or more player-one observations")
    gap = TERRAN_UNBLOCK["gap"]
    raised = {xy for kind, xy in frames[start].values() if kind == 19}
    if raised != {xy[1:] for xy in TERRAN_UNBLOCK["buildings"] if xy[0] == 47}:
        raise ValueError("both fixture Depots must be raised at the start")
    marines = [tag for tag, (kind, _) in frames[start].items() if kind == 48]
    if len(marines) != 12:
        raise ValueError("expected all twelve initial Marine tags")
    (depot,) = (tag for tag, unit in frames[start].items() if unit == (19, gap))
    issued = next(
        (
            t
            for t, ability, code, tags, _, _ in row["p1_command_log"]
            if ability == LOWER
            and code == 1
            and depot in tags
            and frames.get(t, {}).get(depot) == (19, gap)
        ),
        None,
    )
    released = next(
        (
            t
            for t in sorted(frames)
            if issued is not None and t > issued and frames[t].get(depot) == (47, gap)
        ),
        None,
    )
    crossings = {}
    if released is not None:
        open_frames = []
        for tick in range(released, end + 1, 4):
            if frames[tick].get(depot) != (47, gap):
                break
            open_frames.append(frames[tick])
        for tag in marines:
            trace = [
                (released + 4 * i, frame[tag][1])
                for i, frame in enumerate(open_frames)
                if tag in frame
            ]
            transit = depot_passage(trace, gap)
            if transit:
                crossings[tag] = transit
    return {
        "depot": depot,
        "gap": gap,
        "accepted_lower": issued,
        "observed_lowered": released,
        "initial_marines": marines,
        "marine_crossings": crossings,
        "target_crossings": 6,
        "passed": len(crossings) >= 6,
    }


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
    (own_hall,) = own(observe(rpc, 4).observation, 18 if args.race == "Terran" else 59)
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
    release_tags = {
        u.tag
        for u in wall
        if u.tag in depot_tags and case.get("release_depot", point(u)) == point(u)
    }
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
    receipts.append(must(marcher, MOVE, case.get("approach", case["goal"])))
    frames = []
    errors = []
    gate = None
    opened_at = None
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
                if args.plan:
                    opened_at = elapsed
                if depot_tags:
                    receipts.extend(
                        must(u, LOWER) for u in own(obs, 19) if u.tag in release_tags
                    )
                else:
                    destination = case.get("release") or point(own_hall)
                    receipts.append(must(guard, MOVE, destination))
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
        if "release_depot" in case and elapsed == 68:
            expected = 47 if release else 19
            if {u.tag for u in own(obs, expected)} & depot_tags != (
                release_tags if release else depot_tags
            ):
                raise RuntimeError("unexpected Depot state after release")
            if release:
                opened_at = elapsed
        elif elapsed == 96:
            if "approach" in case and math.dist(point(actor), case["approach"]) > 0.6:
                raise RuntimeError("the Marine did not reach the common ramp approach")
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
        "released_at": opened_at,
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


def planned_wall(game):
    """Exercise the planned footprints from outside the wall toward home."""
    wall = game["stats"].get("wall")
    race = game["race"]
    if race not in ("Terran", "Protoss") or not wall or len(wall["passage"]) < 2:
        raise ValueError("expected a Terran or Protoss plan with a passage")
    outer, inner = wall["passage"][0], wall["passage"][-1]
    if math.dist(outer, inner) <= 1:
        raise ValueError("passage endpoints do not span a wall")
    terran = race == "Terran"
    gap = wall["gap"]
    if not wall["supply"] or not wall["production"] or (gap is None) != terran:
        raise ValueError("incomplete wall plan")
    first = next((f for f in game["study"]["frames"] if f.get("units")), None)
    homes = [
        (x, y)
        for _, enemy, kind, x, y, *_ in (first or {}).get("units", [])
        if not enemy and kind == (18 if terran else 59)
    ]
    if len(homes) != 1 or math.dist(homes[0], inner) >= math.dist(homes[0], outer):
        raise ValueError("need a recorded home and an inward passage")
    return {
        "home": homes[0],
        "buildings": [(47 if terran else 60, *p) for p in wall["supply"]]
        + [(21 if terran else 62, *p) for p in wall["production"]],
        "marcher": (105, *outer),
        "guard": None if terran else (73, *gap),
        "goal": inner,
        "gap": wall["supply"][0] if terran else gap,
        "axis": max((0, 1), key=lambda i: abs(outer[i] - inner[i])),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sc2", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--race", choices=("Terran", "Protoss"))
    parser.add_argument(
        "--plan", type=Path, help="Use a native matchplay opening receipt"
    )
    parser.add_argument(
        "--packaged-result", type=Path, help="Score a captured raised-ramp drill"
    )
    parser.add_argument(
        "--unblock", action="store_true", help="Start the Marine behind the ramp"
    )
    parser.add_argument(
        "--north",
        action="store_true",
        help="Test the north Protoss door with a blocked and a clear approach",
    )
    args = parser.parse_args()
    if args.plan and (args.race or args.packaged_result or args.unblock or args.north):
        parser.error("--plan supplies its own race and layout")
    if args.packaged_result:
        evidence = packaged_unblock(args.packaged_result)
        args.out.mkdir(parents=True)
        (args.out / "result.json").write_text(json.dumps(evidence, indent=2) + "\n")
        print(json.dumps(evidence))
        return 0 if evidence["passed"] else 1
    if args.sc2 is None or (args.race is None and args.plan is None):
        parser.error("scripted trials require --sc2 and either --race or --plan")
    if args.unblock and args.race != "Terran":
        parser.error("--unblock requires --race Terran")
    if args.north and args.race != "Protoss":
        parser.error("--north requires --race Protoss")
    args.map, args.seed = "AcropolisAIE.SC2Map", 789
    if args.plan:
        game = json.loads(args.plan.read_bytes())
        args.race, args.map, args.seed = game["race"], game["map"], game["seed"]
        args.opponent_race = game["opponent"]
        if Path(args.map).name != args.map or not args.map.endswith(".SC2Map"):
            raise ValueError("expected a local map name")
        path = args.sc2 / "maps" / args.map
        if hashlib.sha256(path.read_bytes()).hexdigest() != game["map_sha256"]:
            raise ValueError("map differs from the recorded plan")
    args.out.mkdir(parents=True)
    case = TERRAN if args.race == "Terran" else PROTOSS
    if args.plan:
        case = planned_wall(game)
    if args.unblock:
        case = TERRAN_UNBLOCK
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
    if args.plan:
        # An attacker can walk around a wall without touching a door.
        # Check arrival at the destination and the actual release separately.
        checks["recorded_spawn"] = closed["spawn"] == opened["spawn"] == case["home"]
        checks["closed_denies_gap"] = closed["passage"]["reached_goal"] is None
        checks["opened_clears_gap"] = (opened["passage"]["reached_goal"] or 0) > 64
        if args.race == "Terran":
            count = len(game["stats"]["wall"]["supply"])
            checks["depots_switched"] = all(
                len(arm["after_types"]) == count
                and all(t == kind for _, t in arm["after_types"])
                for arm, kind in ((closed, 19), (opened, 47))
            )
        else:
            checks["powered"] = closed["powered"] and opened["powered"]
            checks["guard_released"] = (
                math.dist(closed["after_guard"], case["gap"]) < 0.5
                and math.dist(opened["after_guard"], case["gap"]) > 1
            )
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
    if args.unblock:
        for arm in (closed, opened):
            transit = depot_passage(
                [
                    (tick, xy)
                    for tick, xy in arm["frames"]
                    if tick >= (arm["released_at"] or 0)
                ],
                case["gap"],
            )
            arm["depot_passage"] = transit
            arm["passage"]["crossed_gap"] = transit["crossed"] if transit else None
            arm["passage"]["cleared_wall_line"] = transit["exited"] if transit else None
        checks.update(
            closed_denies_gap=closed["depot_passage"] is None
            and closed["passage"]["reached_goal"] is None,
            opened_clears_gap=opened["depot_passage"] is not None
            and opened["passage"]["reached_goal"] is not None,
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
