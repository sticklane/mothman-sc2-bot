"""Compare ranged orders after the opening volley from matching SC2 observations."""

import argparse
import hashlib
import json
import math
import tempfile
from pathlib import Path

from branch_drill import STEP, death_events, state, visible
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from worker_choice import observe, send, start, xy

UNITS = {"Roach": 110, "Hydralisk": 107, "Marine": 48}
OPENING_LIMIT = 40
ACTIONS = ("keep", "point", "single", "focus")
OBSERVE = 8
RELEASE = 32


def alternatives(commitment):
    return (*ACTIONS, "pair", "release") if commitment else ACTIONS


def setup(rpc, args):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    observe(rpc, STEP)
    # Open ground around the Acropolis drill center, one line per side.
    wave = [
        d.DebugCommand(
            create_unit=d.DebugCreateUnit(
                unit_type=UNITS[args.unit],
                owner=owner,
                pos=c.Point2D(x=x, y=90 + offset * 1.25),
                quantity=1,
            )
        )
        for owner, x in [(1, 77), (2, 82)]
        for offset in (-1.5, -0.5, 0.5, 1.5)
    ]
    rpc(debug=sc.RequestDebug(debug=wave))
    obs = observe(rpc, 8)
    us, them = (
        sorted(visible(obs, side, UNITS[args.unit]), key=lambda u: u.pos.y)
        for side in (1, 2)
    )
    if len(us) != 4 or len(them) != 4:
        raise ValueError("expected two visible lines of four")
    if args.hp > them[args.lane].health_max:
        raise ValueError("target health exceeds unit maximum")
    victim = them[args.lane].tag
    send(
        rpc,
        [([u.tag for u in us], 23, (86, 90)), ([u.tag for u in them], 23, (73, 90))],
    )
    prefix = [state(obs)]
    # Resolve the first impacts before setting health. Ranged units have
    # different windups, projectile travel times and cooldowns.
    for t in range(12, OPENING_LIMIT + STEP, STEP):
        obs = observe(rpc, t)
        prefix.append(state(obs))
        opponents = visible(obs, 2, UNITS[args.unit])
        if len(opponents) == 4 and all(u.health < u.health_max for u in opponents):
            break
    else:
        raise ValueError("incomplete first volley")
    wound = d.DebugSetUnitValue(
        unit_tag=victim, unit_value=d.DebugSetUnitValue.Life, value=args.hp
    )
    rpc(debug=sc.RequestDebug(debug=[d.DebugCommand(unit_value=wound)]))
    obs = observe(rpc, t + STEP)
    prefix.append(state(obs))
    actors = visible(obs, 1, UNITS[args.unit])
    target = next(u for u in visible(obs, 2, UNITS[args.unit]) if u.tag == victim)
    if (
        len(actors) != 4
        or len(visible(obs, 2, UNITS[args.unit])) != 4
        or abs(target.health - args.hp) > 1
        or any(u.weapon_cooldown <= 0 for u in actors)
    ):
        raise ValueError("opening volley or target health differs")
    actors.sort(key=lambda u: (math.dist(xy(u), xy(target)), u.tag))
    return obs, actors, target, hashlib.sha256(repr(prefix).encode()).hexdigest()


def frame(obs, roster):
    return {
        u.tag: [
            u.health,
            u.weapon_cooldown,
            *xy(u),
            u.orders[0].target_unit_tag if u.orders else None,
        ]
        for u in obs.raw_data.units
        if u.tag in roster and u.display_type == 1
    }


def measure(frames, deaths, actors, enemies, target):
    initial = frames[0]
    last = frames[max(frames)]
    shots = []
    for t, units in frames.items():
        for tag in actors:
            if (
                tag in units
                and tag in frames.get(t - STEP, {})
                and units[tag][1] > frames[t - STEP][tag][1]
            ):
                shots.append((t, tag))

    def loss(tags):
        if any(tag not in last and tag not in deaths for tag in tags):
            return None
        return sum(
            initial[tag][0] - (last[tag][0] if tag in last else 0) for tag in tags
        )

    taken, dealt = loss(actors), loss(enemies)
    return {
        "taken": taken,
        "dealt": dealt,
        "net": dealt - taken if dealt is not None and taken is not None else None,
        "kills": sum(t in deaths for t in enemies),
        "lost": sum(t in deaths for t in actors),
        "target_death": deaths.get(target),
        "shots": len(shots),
        "first_shot": min((t for t, _ in shots), default=None),
        "advance": max(
            units[tag][2] - initial[tag][2]
            for units in frames.values()
            for tag in actors
            if tag in units
        ),
    }


def play(rpc, args, action, restart, controller=None):
    start(rpc, args, restart)
    obs, group, victim, prefix = setup(rpc, args)
    start_tick = obs.game_loop
    actors = [u.tag for u in group]
    enemies = sorted(u.tag for u in visible(obs, 2, UNITS[args.unit]))
    roster = set(actors + enemies)
    target = victim.tag
    delay = OBSERVE if args.commitment else 0
    frames = {0: frame(obs, roster)}
    if args.retreat:
        send(rpc, [([target], 16, (86, victim.pos.y))])
    observed = []
    for t in range(STEP, delay + STEP, STEP):
        obs = observe(rpc, start_tick + t)
        frames[t] = frame(obs, roster)
        if set(frames[t]) != roster:
            raise ValueError("missing participant before decision")
        observed.append(state(obs))
    point = tuple(frames[delay][target][2:4])
    actors.sort(key=lambda tag: (math.dist(frames[delay][tag][2:4], point), tag))
    orders = {
        "keep": [],
        "point": [(actors, 23, point)],
        "single": [(actors[:1], 23, target)],
        "pair": [(actors[:2], 23, target)],
        "focus": [(actors, 23, target)],
        "release": [(actors, 23, target)],
    }
    follow_up = []
    if controller is None:
        send(rpc, orders[action])
    else:
        controller(rpc, obs, actors)
    deaths = {}
    for t in range(delay + STEP, args.horizon + STEP, STEP):
        obs = observe(rpc, start_tick + t)
        frames[t] = frame(obs, roster)
        for tag in roster.intersection(death_events(obs)):
            deaths.setdefault(tag, t)
        if controller is not None and t < args.horizon:
            controller(rpc, obs, [tag for tag in actors if tag in frames[t]])
        if action == "release" and t == delay + RELEASE:
            live = [tag for tag in actors if tag in frames[t]]
            if live:
                follow_up = [(live, 23, (86, 90))]
                send(rpc, follow_up)
        # The built-in AI may redirect its army after contact. Repeat the
        # opposing attack for a separate sensitivity test on the same starts.
        if args.counterfire and t >= 32 and t % 16 == 0 and t < args.horizon:
            live = [tag for tag in enemies if tag in frames[t]]
            if live:
                send(rpc, [(live, 23, (73, 90))])
        elif args.retreat and t == 32 and target in frames[t]:
            send(rpc, [([target], 23, (73, 90))])
    return {
        "prefix": prefix,
        "start_tick": start_tick,
        "decision": hashlib.sha256(repr(observed).encode()).hexdigest(),
        "follow_up": follow_up,
        "actors": actors,
        "enemies": enemies,
        "target": target,
        "orders": orders.get(action, []),
        "frames": frames,
        "deaths": deaths,
        "result": measure(frames, deaths, actors, enemies, target),
    }


def run(rpc, args):
    results = {}
    actions = alternatives(getattr(args, "commitment", False))
    for action in (*actions, *reversed(actions)):
        trial = play(rpc, args, action, bool(results))
        if results and any(
            trial.get(k) != results["keep"].get(k) for k in ("prefix", "decision")
        ):
            raise ValueError("different states before decision")
        if results.setdefault(action, trial) != trial:
            raise ValueError(f"{action} did not reproduce")
    return results


def options(p):
    p.add_argument("--unit", choices=UNITS, default="Roach")
    p.add_argument("--lane", type=int, choices=range(4), default=1)
    p.add_argument("--hp", type=int, choices=range(1, 146), default=28)
    p.add_argument("--seed", type=int, default=6793)
    p.add_argument("--retreat", action="store_true")
    p.add_argument(
        "--commitment",
        action="store_true",
        help="observe eight loops before choosing, add two shooters and a short focus order",
    )
    p.add_argument(
        "--counterfire",
        action="store_true",
        help="repeat the opposing attack every 16 loops after the retreat window",
    )
    p.add_argument("--horizon", type=int, choices=range(40, 241, STEP), default=120)
    p.set_defaults(race="Zerg", map="AcropolisAIE.SC2Map")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("home", type=Path)
    p.add_argument("output", type=Path)
    options(p)
    args = p.parse_args()
    if args.commitment and args.horizon <= OBSERVE + RELEASE:
        p.error("follow-up requires a horizon beyond the release")
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        results = run(rpc, args)
    report = {
        "build": BUILD,
        "map_sha256": sha256(args.home / "Maps" / args.map),
        "case": {k: v for k, v in vars(args).items() if k not in ("home", "output")},
        "trials": results,
    }
    save(args.output, json.dumps(report))
    for action, r in results.items():
        print(action, r["result"])
