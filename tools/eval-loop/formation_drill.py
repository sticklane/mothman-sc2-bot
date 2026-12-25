"""Measure short movement orders between attacks in a two-rank SC2 drill."""

import argparse
import json
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from branch_drill import MAP, STEP, death_events
from first_attack import capture, spawn
from observe_workers import BUILD, client
from scheduled_formation import roster
from volley_choice import measure
from worker_choice import observe, send, start

ACTORS = {"Marine": (48, "Terran"), "Stalker": (74, "Protoss"), "Roach": (110, "Zerg")}
OPPONENTS = {"ling": (105, 10), "roach": (110, 5)}
ARMS = ("stay", "back", "angle", "straight_pair", "offset_pair", "advance", "retreat")
END = 120


def moves(arm, frame, team, lead, relief):
    """All points are relative to initial formation facing right. No target lock."""
    x, y = frame[lead][2:4]
    rx, ry = frame[relief][2:4]
    if arm == "stay":
        return []
    if arm in ("advance", "retreat"):
        return [(team, 16, (x + (6 if arm == "advance" else -6), y))]
    sign = 1 if y >= ry else -1
    sideways = arm in ("angle", "offset_pair")
    # Equal length vectors. Separate the paths of the two ranks in the offset arm.
    dx, dy = (2.4, 1.8 * sign) if sideways else (3, 0)
    commands = [([lead], 16, (x - dx, y + dy))]
    if arm.endswith("_pair"):
        commands.append(([relief], 16, (rx + dx, ry - dy)))
    return commands


def observe_deaths(rpc, end, tags, dead):
    """Collect intermediate death events without giving the controller extra ticks."""
    from s2clientprotocol import sc2api_pb2 as sc

    for i in range(end - STEP + 1, end + 1):
        rpc(step=sc.RequestStep(count=1))
        response = rpc(observation=sc.RequestObservation()).observation
        obs = response.observation
        if (
            obs.game_loop != i + 2 * STEP
            or response.action_errors
            or response.player_result
        ):
            raise ValueError("unexpected SC2 step during death tracking")
        for tag in tags.intersection(death_events(obs)):
            dead.setdefault(tag, i)
    return obs


def play(rpc, args, arm, restart, controller=None):
    start(rpc, args, restart)
    observe(rpc, STEP)
    foe, count = OPPONENTS[args.foe]
    count += getattr(args, "extra_enemies", 0)
    lines = [
        (1, args.kind, 3, 76, 0),
        (1, args.kind, 3, 74.5, args.shift),
        (2, foe, count, 82, 0),
    ]
    pitch = getattr(args, "pitch", None)
    if args.wide or pitch:
        lines = [
            (1, args.kind, 1, x, off + i * (pitch or 2.6))
            for _, _, _, x, off in lines[:2]
            for i in (-1, 0, 1)
        ] + lines[2:]
    obs = spawn(rpc, lines)
    team, enemy = roster(
        obs, [(side, kind, x, off) for side, kind, n, x, off in lines for _ in range(n)]
    )
    tags = set(team + enemy)
    frames = {0: capture(obs, tags)}
    if any(row[1] for row in frames[0].values()):
        raise ValueError("weapon already on cooldown")
    front = sorted(team, key=lambda k: -frames[0][k][2])[:3]
    lead = min(front, key=lambda k: abs(frames[0][k][3] - 90))
    relief = min(
        set(team) - set(front),
        key=lambda k: (abs(frames[0][k][3] - frames[0][lead][3]), k),
    )
    push = (88, 90)
    send(rpc, [(team, 23, push), (enemy, 23, (70, 90))])
    dead = {}
    t = 0
    at = None
    while at is None or t < at + END:
        t += STEP
        obs = (
            observe_deaths(rpc, t, tags, dead)
            if getattr(args, "every_loop", False)
            else observe(rpc, t + 2 * STEP)
        )
        for k in tags.intersection(death_events(obs)):
            dead.setdefault(k, t)
        row = frames[t] = capture(obs, tags)
        if at is None:
            if t > 48 or not tags.issubset(row):
                raise ValueError("incomplete first volley")
            if row[lead][1] > 0:
                at = t
                orders = [] if controller else moves(arm, row, team, lead, relief)
                send(rpc, orders)
                if args.kite:
                    send(rpc, [(enemy, 16, (86, 90))])
        elif args.kite and t == at + 16:
            live = [k for k in enemy if k in row]
            if live:
                send(rpc, [(live, 23, (70, 90))])
        elif not controller and t == at + args.delay:
            recipients = [k for group, _, _ in orders for k in group if k in row]
            if recipients:
                send(rpc, [(recipients, 23, push)])
        if controller and at is not None and t < at + END:
            live = [tag for tag in team if tag in row]
            if live:
                controller(rpc, obs, live)
        if (
            getattr(args, "every_loop", False)
            and at is not None
            and t == at + END - STEP
        ):
            # Reveal the arena only AFTER the last decision, so fleeing units
            # can still be scored without passing hidden state to the policy.
            from s2clientprotocol import debug_pb2 as d
            from s2clientprotocol import sc2api_pb2 as sc

            rpc(debug=sc.RequestDebug(debug=[d.DebugCommand(game_state=d.show_map)]))
    checks = {
        n: measure(
            {s: r for s, r in frames.items() if s <= at + n},
            {k: v for k, v in dead.items() if v <= at + n},
            team,
            enemy,
            None,
        )
        for n in (24, 48, END)
    }
    return {
        "at": at,
        "lead": lead,
        "relief": relief,
        "team": team,
        "enemy": enemy,
        "frames": frames,
        "dead": dead,
        "checks": checks,
        "orders": controller.log if controller else orders,
    }


def paired(args):
    args.kind, args.race = ACTORS[args.unit]
    args.map = MAP
    path = args.output / f"{args.unit}-{args.foe}-{args.shift}-{args.delay}.json"
    with (
        tempfile.TemporaryDirectory(dir=args.output) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        rows = {}
        for arm in (*ARMS, *reversed(ARMS)):
            row = play(rpc, args, arm, bool(rows))
            if rows:
                base = rows["stay"]
                if any(
                    row[k] != base[k] for k in ("at", "lead", "relief", "team", "enemy")
                ) or any(
                    base["frames"][t] != r
                    for t, r in row["frames"].items()
                    if t <= base["at"]
                ):
                    raise ValueError(f"{path} {arm} changed prefix")
            if arm in rows and row != rows[arm]:
                raise ValueError(f"{path} {arm} repeat changed")
            rows[arm] = row
    with path.open("x") as f:
        json.dump(
            {
                "build": BUILD,
                "seed": args.seed,
                "map": MAP,
                "unit": args.unit,
                "foe": args.foe,
                "shift": args.shift,
                "delay": args.delay,
                "wide": args.wide,
                "kite": args.kite,
                "trials": rows,
            },
            f,
        )
    return path.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("home", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--jobs", type=int, choices=range(1, 9), default=4)
    parser.add_argument("--seed", type=int, default=7129)
    parser.add_argument(
        "--wide", action="store_true", help="Double lane spacing and stagger distance"
    )
    parser.add_argument(
        "--kite",
        action="store_true",
        help="Turn opponents away for 16 loops after the first observed shot",
    )
    args = parser.parse_args()
    args.output.mkdir()
    specs = [
        argparse.Namespace(**vars(args), unit=u, foe=f, shift=s, delay=d)
        for u in ACTORS
        for f in OPPONENTS
        for s in (0, 1.3 if args.wide else 0.65)
        for d in (4, 12)
    ]
    with ProcessPoolExecutor(args.jobs) as pool:
        tasks = [pool.submit(paired, spec) for spec in specs]
        for task in tasks:
            print(task.exception() or task.result(), flush=True)
    if any(t.exception() for t in tasks):
        raise SystemExit("some cases did not pass")


if __name__ == "__main__":
    main()
