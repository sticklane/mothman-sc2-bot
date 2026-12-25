"""Compare one scheduled fallback with holding the line until support arrives."""

import argparse
import hashlib
import json
import math
import tempfile
from pathlib import Path

from branch_drill import MAP, STEP, death_events, state, visible
from first_attack import FORCES, capture, spawn, visible_opponents
from motion_opening import anchors
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from volley_choice import measure
from volley_controller import ScheduledGuards
from worker_choice import observe, send, start, xy

RACES = {"ZvZ": "Zerg", "PvZ": "Protoss", "TvZ": "Terran"}
# A passive supply depot avoids creep and power requirements. All groups
# share a clear lane along the Acropolis plateau.
DEPOT = 19
LINE = (88, 86)
RESERVE_X = 78
MEET = ((LINE[0] + RESERVE_X) / 2, LINE[1])
END = 640
QUIET = 32
POLICIES = ("hold", "volley", "loss", "retake")


def setup(rpc, args):
    if getattr(args, "reveal", False):
        from s2clientprotocol import debug_pb2 as d
        from s2clientprotocol import sc2api_pb2 as sc

        rpc(debug=sc.RequestDebug(debug=[d.DebugCommand(game_state=d.show_map)]))
    observe(rpc, STEP)
    actor, n, front, rear = FORCES[args.matchup]
    building = DEPOT
    x = LINE[0] + {"ZvZ": 4, "PvZ": 6, "TvZ": 5}[args.matchup] + 1.75
    obs = spawn(
        rpc,
        [
            (1, actor, n, LINE[0], 0),
            (2, *front, x, 0),
            (2, rear[0], args.rear, x + 1.5, args.shift),
            (1, actor, args.reserve, RESERVE_X, 0),
            (1, building, 1, 74, 0),
        ],
        center_y=LINE[1],
    )
    team = visible(obs, 1, actor)
    line = sorted(u.tag for u in team if u.pos.x > MEET[0])
    reserve = sorted(u.tag for u in team if u.pos.x <= MEET[0])
    foes = visible(obs, 2, front[0]) + visible(obs, 2, rear[0])
    (objective,) = visible(obs, 1, building)
    if (len(line), len(reserve), len(foes)) != (
        n,
        args.reserve,
        front[1] + args.rear,
    ) or any(
        u.health < u.health_max or u.weapon_cooldown for u in team + foes + [objective]
    ):
        raise ValueError("missing or damaged units at release")
    return obs, line, reserve, sorted(u.tag for u in foes), objective


def point_order(tags, ability, point):
    return {
        "units": tags,
        "ability": ability,
        "point": True,
        "x": point[0],
        "y": point[1],
    }


def fallback(policy, tag_count, fired, loss):
    if policy in ("volley", "retake"):
        return 2 * len(fired) >= tag_count
    return policy == "loss" and loss


def joined(defenders, support, frame):
    near = sum(
        any(math.dist(frame[k][2:4], frame[d][2:4]) <= 4 for d in defenders)
        for k in support
    )
    return near > 0 and 2 * near >= len(support)


def pull_point(start, limit):
    """Stay on the original path, rounding to a point SC2 can represent."""
    distance = math.dist(start, MEET)
    if limit is None:
        return MEET
    if not math.isfinite(limit) or limit <= 0:
        raise ValueError("invalid step limit")
    if distance <= limit:
        return MEET
    return tuple(
        round((x + (target - x) * limit / distance) * 256) / 256
        for x, target in zip(start, MEET, strict=True)
    )


def trial(
    rpc, args, guard, policy, restart, *, pull=None, micro=None, quiet_enemy=None
):
    start(rpc, args, restart)
    obs, line, reserve, foes, objective = setup(rpc, args)
    spawns = anchors(rpc, obs, args.race)
    kinds = {
        u.tag: u.unit_type for u in obs.raw_data.units if u.tag in line + reserve + foes
    }
    prefix = hashlib.sha256(repr(state(obs)).encode()).hexdigest()
    us = line + reserve
    tags = set(us + foes + [objective.tag])
    frames, deaths, checks = {}, {}, {}
    fired = set()
    trigger = None
    retake = None
    arrival = None
    last_seen = 0
    for t in range(0, END + STEP, STEP):
        if t:
            obs = observe(rpc, 2 * STEP + t)
        frame = capture(obs, tags)
        frames[t] = frame
        if any(k in frame for k in foes):
            last_seen = t
        for tag in tags.intersection(death_events(obs)):
            deaths.setdefault(tag, t)
        fired.update(k for k in us if k in frame and frame[k][1] > 0)
        if arrival is None and fired.intersection(reserve):
            arrival = t
        if t in (240, 480, END):
            outcome = measure(frames, deaths, us, foes, None)
            if outcome["taken"] is None:
                raise ValueError("missing friendly without death event")
            hp = 0 if objective.tag in deaths else frame[objective.tag][0]
            outcome.update(
                building_lost=objective.tag in deaths,
                building_damage=frames[0][objective.tag][0] - hp,
                cleared=outcome["kills"] == len(foes) and outcome["lost"] < len(us),
            )
            checks[t] = outcome
        if t == END:
            break
        defenders = [k for k in line if k in frame]
        support = [k for k in reserve if k in frame]
        orders = []
        if pull and t == pull[0]:
            if policy != "hold" or pull[1] not in defenders:
                raise ValueError("invalid single defender pull")
            point = pull_point(frame[pull[1]][2:4], args.max_step)
            orders.append(point_order([pull[1]], 16, point))
        if micro is not None:
            micro(t, frame, orders)
        if t == args.delay and support:
            orders.append(point_order(support, 23, LINE))
        if (
            trigger is None
            and arrival is None
            and defenders
            and support
            and fallback(
                policy,
                len(line),
                fired.intersection(line),
                bool(set(line).intersection(deaths)),
            )
        ):
            orders.append(point_order(defenders, 16, MEET))
            trigger = t
        elif (
            policy == "retake"
            and trigger is not None
            and retake is None
            and t > args.delay
            and defenders
            and (
                t - last_seen >= QUIET
                if args.return_after == "quiet"
                else joined(defenders, support, frame)
            )
        ):
            orders.append(point_order(defenders, 23, LINE))
            retake = t
        external = {k for cmd in orders for k in cmd["units"]}
        guards = [k for k in us if k in frame and k not in external]
        if guards or orders:
            issued = guard(rpc, obs, guards, orders=orders)
            for order in orders:
                if not any(
                    c["ability"] == order["ability"]
                    and sorted(c["units"]) == sorted(order["units"])
                    and c["x"] == order["x"]
                    and c["y"] == order["y"]
                    and not c["queued"]
                    for c in issued
                ):
                    raise ValueError(f"scheduled operation did not issue at {t}")
        seen = visible_opponents(obs, frame, foes)
        if seen and (quiet_enemy is None or t not in quiet_enemy):
            send(rpc, [(seen, 23, xy(objective))])
    return {
        "spawns": spawns,
        "kinds": kinds,
        "prefix": prefix,
        "line": line,
        "reserve": reserve,
        "foes": foes,
        "objective": objective.tag,
        "trigger": trigger,
        "retake": retake,
        "arrival": arrival,
        "frames": frames,
        "deaths": deaths,
        "checks": checks,
        "commands": guard.log,
    }


def run(rpc, args, folder):
    trials = {}
    for arm in (*POLICIES, *reversed(POLICIES)):
        guard = ScheduledGuards(args.dispatcher.resolve(), folder, args.caps)
        try:
            row = trial(rpc, args, guard, arm, bool(trials))
        finally:
            guard.close()
        if trials.setdefault(arm, row) != row:
            raise ValueError(f"{arm} did not reproduce")
        base = trials["volley" if arm == "retake" else "hold"]
        until = row["retake" if arm == "retake" else "trigger"]
        if base["prefix"] != row["prefix"] or any(
            base["frames"][t] != values
            for t, values in row["frames"].items()
            if until is None or t <= until
        ):
            raise ValueError("different start or prefix")
        print(arm, row["trigger"], row["arrival"], row["checks"][END], flush=True)
    return trials


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "dispatcher", "output"):
        p.add_argument(name, type=Path)
    p.add_argument(
        "--reveal",
        action="store_true",
        help="diagnostic only, remove fog for both controllers",
    )
    p.add_argument("--save-data", type=Path, help="retain SC2 unit catalog for scoring")
    p.add_argument("--return-after", choices=("joined", "quiet"), default="joined")
    p.add_argument("--matchup", choices=RACES, default="ZvZ")
    p.add_argument("--seed", type=int, default=8751)
    p.add_argument("--rear", type=int, choices=range(1, 6), default=2)
    p.add_argument("--reserve", type=int, choices=range(1, 6), default=1)
    p.add_argument("--delay", type=int, choices=range(0, END, STEP), default=64)
    p.add_argument("--shift", type=float, choices=(-1.5, 0.0, 1.5), default=0.0)
    p.add_argument("--caps", type=float, nargs=3, required=True)
    args = p.parse_args()
    if not all(math.isfinite(v) and v > 0 for v in args.caps):
        p.error("expected positive finite caps")
    args.map = MAP
    args.race = RACES[args.matchup]
    files = [args.home / "Maps" / MAP, args.dispatcher]
    hashes = [sha256(f) for f in files]
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        trials = run(rpc, args, Path(tmp))
        data = Path(tmp) / "data.pb"
        data_hash = sha256(data)
        if args.save_data:
            with args.save_data.open("xb") as out:
                out.write(data.read_bytes())
    if hashes != [sha256(f) for f in files]:
        raise ValueError("inputs changed")
    save(
        args.output,
        json.dumps(
            {
                "build": BUILD,
                "data_sha256": data_hash,
                "map_sha256": hashes[0],
                "dispatcher_sha256": hashes[1],
                "case": {
                    k: v
                    for k, v in vars(args).items()
                    if not isinstance(v, Path) and k != "save_data"
                },
                "trials": trials,
            }
        ),
    )


if __name__ == "__main__":
    main()
