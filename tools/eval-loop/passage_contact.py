"""Measure Stalker passage after moving one observed friendly blocker."""

import argparse
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from observe_workers import client
from production_exit_drill import create, observe, order, own, point
from wall_passage_drill import match_unit
from worker_choice import start

MAP = "LeyLinesAIE_v3.SC2Map"
SEED = 5232806
ACTOR = (74, 155.914306640625, 116.6455078125)
FRIENDS = (
    (74, 154.728759765625, 116.564208984375),
    (74, 156.12353515625, 117.8798828125),
    (74, 155.074462890625, 118.4384765625),
    (73, 156.406494140625, 122.13671875),
    (73, 155.52685546875, 122.4609375),
)
STATIC = (60, 158.0, 120.0)
GOAL = (156.5, 125.5)
SETTLE = 64
EARLY = 56
END = 192
ARMS = {
    "clear": ((), None),
    "friends": (FRIENDS, None),
    "friends-side": (FRIENDS, 0),
    "friends-front": (FRIENDS, 1),
    "static": ((*FRIENDS, STATIC), None),
    "static-side": ((*FRIENDS, STATIC), 0),
    "static-front": ((*FRIENDS, STATIC), 1),
}


def advance_toward(origin, goal, distance):
    length = math.dist(origin, goal)
    return tuple(x + distance * (y - x) / length for x, y in zip(origin, goal))


def score(samples, origin, before_move):
    direction = tuple((b - a) / math.dist(origin, GOAL) for a, b in zip(origin, GOAL))

    def projection(position):
        return sum((p - a) * d for p, a, d in zip(position, origin, direction))

    seen = dict(samples)
    return {
        "pre_intervention_progress": projection(before_move),
        "progress_at_56": projection(seen[EARLY]),
        "progress_at_end": projection(seen[END]),
        "first_goal_arrival": next(
            (loop for loop, p in samples if math.dist(p, GOAL) <= 1), None
        ),
        "at_goal_at_end": math.dist(seen[END], GOAL) <= 1,
    }


def verify_match(first, other, *, same_blockers):
    if (
        first["spawn"] != other["spawn"]
        or math.dist(first["initial"], other["initial"]) > 0.1
    ):
        raise ValueError("different spawn or initial Stalker center")
    if same_blockers and first["before_intervention"] != other["before_intervention"]:
        raise ValueError("same-layout arms diverged before intervention")


def run(rpc, args, pieces, mover, restart):
    from s2clientprotocol import sc2api_pb2 as sc

    def sample(steps):
        response = observe(rpc, steps)
        if response.action_errors or response.player_result:
            raise RuntimeError(
                f"invalid fixture observation at loop {response.observation.game_loop}"
            )
        return response.observation

    def command(unit, ability, target=None):
        result = order(rpc, unit, ability, target)
        if result != [1]:
            raise RuntimeError(f"order {ability} rejected for tag {unit.tag}: {result}")
        return [unit.tag, ability, target, result]

    start(rpc, args, restart)
    (home,) = own(sample(4), 59)
    create(rpc, [ACTOR, *pieces])
    staged = sample(8)
    actor = match_unit(staged, ACTOR[0], ACTOR[1:])
    blockers = [match_unit(staged, kind, (x, y)) for kind, x, y in pieces]
    if len({u.tag for u in [actor, *blockers]}) != len(blockers) + 1:
        raise RuntimeError("duplicate fixture tags")

    def locate(obs, unit):
        return next(u for u in obs.raw_data.units if u.tag == unit.tag)

    receipts = [command(u, 18) for u in blockers if u.unit_type in (73, 74)]
    ready = sample(4)
    initial = point(locate(ready, actor))
    if math.dist(initial, ACTOR[1:]) > 0.6:
        raise RuntimeError("actor moved before attack-move")
    receipts.append(command(actor, 23, GOAL))
    before = sample(SETTLE)
    before_actor = point(locate(before, actor))
    before_blockers = [point(locate(before, u)) for u in blockers]
    if mover is not None:
        # Freeze the prescription used in the exploratory run at the staged center.
        receipts.append(
            command(
                blockers[mover], 16, advance_toward(point(blockers[mover]), GOAL, 3)
            )
        )
    samples = [(0, before_actor)]
    for elapsed in range(4, END + 1, 4):
        obs = sample(4)
        if obs.game_loop != before.game_loop + elapsed:
            raise RuntimeError("unexpected fixture clock")
        samples.append((elapsed, point(locate(obs, actor))))
    result = {
        "spawn": point(home),
        "initial": initial,
        "before_intervention": [before_actor, before_blockers],
        "moved_index": mover,
        "receipts": receipts,
        "samples": samples,
        **score(samples, initial, before_actor),
    }
    replay = rpc(save_replay=sc.RequestSaveReplay()).save_replay.data
    if not replay:
        raise RuntimeError("missing replay")
    return result, replay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sc2", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    args.race, args.opponent_race = "Protoss", "Terran"
    args.map, args.seed = MAP, SEED
    out = args.out.resolve()
    out.mkdir(parents=True)
    results = {}
    layouts = {}
    with TemporaryDirectory(dir=out) as temp, client(args.sc2.resolve(), temp) as rpc:
        for name, (pieces, mover) in ARMS.items():
            result, replay = run(rpc, args, pieces, mover, bool(results))
            if results:
                verify_match(results["clear"], result, same_blockers=False)
            if pieces in layouts:
                verify_match(layouts[pieces], result, same_blockers=True)
            layouts[pieces] = result
            results[name] = {k: v for k, v in result.items() if k != "samples"}
            (out / f"{name}.SC2Replay").write_bytes(replay)
            (out / f"{name}.json").write_text(json.dumps(result, indent=2) + "\n")
    (out / "summary.json").write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
