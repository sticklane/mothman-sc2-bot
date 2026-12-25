"""Replay an observed melee formation against an opposing attack-move in SC2."""

import argparse
import hashlib
import json
import math
import tempfile
from pathlib import Path

from branch_drill import MAP, STEP, death_events, state, visible
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from volley_choice import frame, measure
from volley_controller import Guards
from worker_choice import observe, send, start


def setup(rpc, fixture, kind):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    observe(rpc, STEP)
    wave = [
        d.DebugCommand(
            create_unit=d.DebugCreateUnit(
                unit_type=kind,
                owner=side,
                pos=c.Point2D(x=79 + x, y=90 + y),
                quantity=1,
            )
        )
        for side, _, x, y in fixture["units"]
    ]
    rpc(debug=sc.RequestDebug(debug=wave))
    obs = observe(rpc, 2 * STEP)
    sides = []
    for side in (1, 2):
        group = visible(obs, side, kind)
        if not group or len(group) != sum(u[0] == side for u in fixture["units"]):
            raise ValueError("incomplete starting roster")
        sides.append(sorted(u.tag for u in group))
    return obs, *sides


def coverage(units, actors, opponents):
    """Count distinct nearby opponents and actors with an enemy within two tiles."""
    pairs = [
        (a, b)
        for a in actors
        if a in units
        for b in opponents
        if b in units and math.dist(units[a][2:4], units[b][2:4]) <= 2
    ]
    return [len({a for a, _ in pairs}), len({b for _, b in pairs})]


def play(rpc, args, fixture, restart, controller):
    start(rpc, args, restart)
    obs, actors, enemies = setup(rpc, fixture, fixture["units"][0][1])
    roster = set(actors + enemies)
    frames = {0: frame(obs, roster)}
    deaths = {}
    history = {}

    def center(tags):
        return tuple(sum(frames[0][k][i] for k in tags) / len(tags) for i in (2, 3))

    goal = center(actors)
    send(rpc, [(actors, 23, center(enemies)), (enemies, 23, goal)])
    for t in range(STEP, args.horizon + 1, STEP):
        obs = observe(rpc, t + 2 * STEP)
        frames[t] = frame(obs, roster)
        for k in roster.intersection(death_events(obs)):
            deaths.setdefault(k, t)
        history[t] = hashlib.sha256(repr(state(obs)).encode()).hexdigest()
        if t == args.horizon:
            break
        them = [k for k in enemies if k in frames[t]]
        us = [k for k in actors if k in frames[t]]
        if not us or not them:
            if roster - set(frames[t]) - deaths.keys():
                raise ValueError("lost vision before combat resolved")
            break
        if args.counter and t % args.counter == 0:
            send(rpc, [(them, 23, goal)])
        if controller:
            controller(rpc, obs, us)
    result = measure(frames, deaths, actors, enemies, None)
    del result["target_death"], result["advance"]
    if result["net"] is None:
        raise ValueError("unknown final health")
    return {
        "history": history,
        "actors": actors,
        "enemies": enemies,
        "frames": frames,
        "deaths": deaths,
        "contact": {t: coverage(v, actors, enemies) for t, v in frames.items()},
        "orders": controller.log if controller else [],
        "result": result,
    }


def change(left, right):
    timelines = [
        {t - 2 * STEP: cmd for t, cmd in trial["orders"]} for trial in (left, right)
    ]
    if left["frames"][0] != right["frames"][0]:
        raise ValueError("initial roster differs")
    for t in sorted(left["history"].keys() | right["history"].keys()):
        if left["history"].get(t) != right["history"].get(t):
            raise ValueError(f"state differs before command at {t}")
        if timelines[0].get(t) != timelines[1].get(t):
            return t
    if left["result"] != right["result"]:
        raise ValueError("outcome changed without an order change")
    return None


def run(args):
    paths = sorted(args.folder.glob("*.json"))
    fixtures = []
    for path in paths:
        row = json.loads(path.read_text())
        if row.get("matchup") == "ZvZ" and {u[1] for u in row["units"]} == {105}:
            fixtures.append(row)
    if not fixtures:
        raise ValueError("expected Zergling mirror formations")
    binaries = {
        "guard": args.guard.resolve(),
        "trial": args.trial.resolve() if args.trial else None,
    }
    hashes = {k: sha256(v) if v else None for k, v in binaries.items()}
    report = {
        "build": BUILD,
        "map": sha256(args.home / "Maps" / args.map),
        "seed": args.seed,
        "counter": args.counter,
        "horizon": args.horizon,
        "binaries": hashes,
        "skipped": len(paths) - len(fixtures),
        "pairs": [],
    }
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        restart = False
        for fixture in fixtures:
            pair = {"fixture": fixture}
            for name in (
                ["guard", "trial", "trial", "guard"]
                if args.repeat
                else ["guard", "trial"]
            ):
                controller = (
                    Guards(binaries[name], Path(tmp), False) if binaries[name] else None
                )
                try:
                    trial = play(rpc, args, fixture, restart, controller)
                    restart = True
                finally:
                    if controller:
                        controller.close()
                if name in pair and trial != pair[name]:
                    raise ValueError("repeat diverged")
                pair[name] = trial
            pair["changed"] = change(pair["guard"], pair["trial"])
            report["pairs"].append(pair)
            print(
                fixture["key"][3:9],
                pair["changed"],
                [pair[n]["result"] for n in binaries],
                flush=True,
            )
    if hashes != {k: sha256(v) if v else None for k, v in binaries.items()}:
        raise ValueError("binary changed")
    save(args.output, json.dumps(report))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for field in ("home", "folder", "guard", "output"):
        p.add_argument(field, type=Path)
    p.add_argument(
        "--trial",
        type=Path,
        help="Second frozen guard binary. Omit to keep the opening attack-move.",
    )
    p.add_argument("--repeat", action="store_true")
    p.add_argument("--counter", type=int, default=16)
    p.add_argument("--horizon", type=int, default=160)
    p.add_argument("--seed", type=int, default=789)
    p.set_defaults(race="Zerg", map=MAP)
    args = p.parse_args()
    if (
        args.counter < 0
        or args.horizon < STEP
        or args.counter % STEP
        or args.horizon % STEP
    ):
        p.error("use intervals in steps of four")
    run(args)
