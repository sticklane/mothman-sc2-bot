"""Measure alternative worker orders from verified common SC2 observations."""

import argparse
import hashlib
import json
import math
import tempfile
from pathlib import Path

from branch_drill import LING, STEP, state, validate_mining, visible
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save

ROSTER = {"Terran": (18, 45), "Protoss": (59, 84), "Zerg": (86, 104)}
BANE = 9
RELEASE = 144
HORIZON = 240
ACTIONS = ("target", "attack", "mine", "move", "mineral")


def xy(u):
    return (u.pos.x, u.pos.y)


def signature(obs):
    patches = sorted(
        (u.tag, xy(u), u.mineral_contents)
        for u in obs.raw_data.units
        if u.mineral_contents
    )
    return hashlib.sha256(
        repr((obs.game_loop, state(obs), patches)).encode()
    ).hexdigest()


def send(rpc, commands):
    from s2clientprotocol import sc2api_pb2 as sc

    if not commands:
        return
    request = sc.RequestAction()
    for tags, ability, target in commands:
        cmd = request.actions.add().action_raw.unit_command
        cmd.ability_id = ability
        cmd.unit_tags.extend(tags)
        if isinstance(target, tuple):
            cmd.target_world_space_pos.x, cmd.target_world_space_pos.y = target
        else:
            cmd.target_unit_tag = target
    codes = list(rpc(action=request).action.result)
    if codes != [1] * len(commands):
        raise RuntimeError(f"rejected orders {codes}")


def observe(rpc, tick):
    from s2clientprotocol import sc2api_pb2 as sc

    rpc(step=sc.RequestStep(count=STEP))
    response = rpc(observation=sc.RequestObservation()).observation
    if (
        response.observation.game_loop != tick
        or response.action_errors
        or response.player_result
    ):
        raise RuntimeError(
            f"unexpected SC2 clock, action error or early end at {tick} {response.action_errors}"
        )
    return response.observation


def start(rpc, args, restart):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    if restart:
        result = rpc(restart_game=sc.RequestRestartGame()).restart_game
        if result.HasField("error"):
            raise RuntimeError(str(result))
    else:
        race = getattr(c, args.race)
        create = sc.RequestCreateGame(
            local_map=sc.LocalMap(map_path=args.map), random_seed=args.seed
        )
        create.player_setup.add(type=sc.Participant, race=race)
        opponent = getattr(c, getattr(args, "opponent_race", "Zerg"))
        create.player_setup.add(type=sc.Computer, race=opponent, difficulty=sc.VeryEasy)
        result = rpc(create_game=create).create_game
        if result.HasField("error"):
            raise RuntimeError(result.error_details)
        join = sc.RequestJoinGame(
            race=race, options=sc.InterfaceOptions(raw=True, score=True)
        )
        if rpc(join_game=join).join_game.player_id != 1:
            raise RuntimeError("unexpected player")
    rpc(debug=sc.RequestDebug(debug=[d.DebugCommand(game_state=d.control_enemy)]))


def fixture(rpc, args):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    hall, worker = ROSTER[args.race]
    obs = observe(rpc, STEP)
    prefix = [signature(obs)]
    (base,) = visible(obs, 1, hall)
    nearby = [
        u
        for u in obs.raw_data.units
        if u.alliance == 3 and math.dist(xy(u), xy(base)) < 11
    ]
    patches = sorted((u for u in nearby if u.mineral_contents), key=lambda u: u.tag)
    miners = sorted(visible(obs, 1, worker), key=lambda u: u.tag)
    if (
        len(patches) != 8
        or sum(bool(u.vespene_contents) for u in nearby) != 2
        or len(miners) != 12
    ):
        raise RuntimeError("unexpected initial base")
    slots = {m.tag: patches[i % 8].tag for i, m in enumerate(miners)}
    send(rpc, [([tag], 3666, patch) for tag, patch in slots.items()])
    # Orient the raid from the base toward its mineral line, along either flank.
    x, y = xy(base)
    dx = sum(p.pos.x - x for p in patches)
    dy = sum(p.pos.y - y for p in patches)
    norm = math.hypot(dx, dy)
    dx, dy = dx / norm, dy / norm

    def at(along, across):
        return (
            x + dx * along - args.side * dy * across,
            y + dy * along + args.side * dx * across,
        )

    wave = []
    for kind, n, offset in [(LING, args.lings, 5), (BANE, args.banes, 8)]:
        if n:
            px, py = at(1, offset)
            wave.append(
                d.DebugCommand(
                    create_unit=d.DebugCreateUnit(
                        unit_type=kind, owner=2, pos=c.Point2D(x=px, y=py), quantity=n
                    )
                )
            )
    for t in range(2 * STEP, RELEASE + STEP, STEP):
        if t == RELEASE:
            rpc(debug=sc.RequestDebug(debug=wave))
        obs = observe(rpc, t)
        prefix.append(signature(obs))
    workers = visible(obs, 1, worker)
    mining = validate_mining(workers, base, {p.tag for p in patches})
    lings = visible(obs, 2, LING)
    banes = visible(obs, 2, BANE)
    if (
        len(lings) != args.lings
        or len(banes) != args.banes
        or {u.tag for u in workers} != set(slots)
    ):
        raise RuntimeError("incomplete raid")
    target = min(
        lings, key=lambda u: (min(math.dist(xy(u), xy(m)) for m in workers), u.tag)
    )
    tags = [
        m.tag
        for m in sorted(workers, key=lambda m: (math.dist(xy(m), xy(target)), m.tag))[
            : args.pull
        ]
    ]
    patch = max(patches, key=lambda p: math.dist(xy(p), xy(target)))
    orders = {
        "target": [(tags, 23, target.tag)],
        "attack": [(tags, 23, xy(target))],
        "mine": [],
        "move": [(tags, 16, xy(patch))],
        "mineral": [(tags, 3666, patch.tag)],
    }
    attack = (
        [u.tag for u in sorted(lings + banes, key=lambda u: u.tag)],
        23,
        at(4, -3),
    )
    return (
        slots,
        orders,
        attack,
        {
            "prefix": prefix,
            "mining": mining,
            "bank": obs.player_common.minerals,
            "base": xy(base),
            "selected": tags,
            "positions": {
                u.tag: [u.unit_type, *xy(u)] for u in workers + lings + banes + patches
            },
            "orders": orders,
            "attack": attack,
            "slots": slots,
        },
    )


def follow_up(tags, slots, alive, enemies, base, previous):
    """Keep the original group on one local target until it leaves or dies."""
    group = [tag for tag in tags if tag in alive]
    local = [u for u in enemies if math.dist(xy(u), base) <= 12]
    if not group or not local:
        return None, [([tag], 3666, slots[tag]) for tag in group]
    if any(u.tag == previous for u in local):
        return previous, []
    target = min(
        local, key=lambda u: (min(math.dist(xy(u), xy(alive[t])) for t in group), u.tag)
    )
    return target.tag, [(group, 23, target.tag)]


def play(rpc, args, action, restart):
    start(rpc, args, restart)
    slots, orders, attack, context = fixture(rpc, args)
    hall, worker = ROSTER[args.race]
    start_bank = context["bank"]
    send(rpc, [attack])
    send(rpc, orders[action])
    trace = []
    chase = []
    losses = {}
    responded = {}
    next_orders = []
    current = None
    steps = {}
    for elapsed in range(STEP, HORIZON + STEP, STEP):
        obs = observe(rpc, RELEASE + elapsed)
        trace.append(signature(obs))
        alive = {u.tag: u for u in visible(obs, 1, worker)}
        for tag in slots.keys() - alive.keys():
            losses.setdefault(tag, elapsed)
        if elapsed == STEP:
            responded = {
                tag: [(o.ability_id, o.target_unit_tag) for o in alive[tag].orders]
                for tag in context["selected"]
                if tag in alive
            }
        if args.pursue and elapsed % 16 == 0 and elapsed < HORIZON and alive:
            # Re-aim the scripted wave at the nearest worker's current position.
            # No enemy tag is needed and the wave can hit intervening units.
            wave = visible(obs, 2, LING) + visible(obs, 2, BANE)
            if wave:
                closest = min(
                    alive.values(),
                    key=lambda u: (min(math.dist(xy(u), xy(e)) for e in wave), u.tag),
                )
                order = (sorted(u.tag for u in wave), 23, xy(closest))
                send(rpc, [order])
                chase.append((elapsed, order))
        if elapsed in (STEP, args.resume, 120, HORIZON):
            bases = visible(obs, 1, hall)
            steps[elapsed] = {
                "lost": len(slots) - len(alive),
                "selected_lost": len(set(context["selected"]) - set(alive)),
                "minerals": obs.player_common.minerals - start_bank,
                "visible_lings": len(visible(obs, 2, LING)),
                "visible_banes": len(visible(obs, 2, BANE)),
                "hall_hp": sum(u.health + u.shield for u in bases),
                "mining": sum(
                    bool(
                        u.orders
                        and u.orders[0].ability_id
                        in (295, 296, 298, 299, 1183, 1184, 3666, 3667)
                    )
                    for u in alive.values()
                ),
            }
        if elapsed == args.resume or current is not None and elapsed < HORIZON:
            foes = visible(obs, 2, LING) + visible(obs, 2, BANE) if args.defend else []
            current, commands = follow_up(
                context["selected"], slots, alive, foes, context["base"], current
            )
            if commands:
                send(rpc, commands)
                next_orders.append((elapsed, commands))
    return context, {
        "states": trace,
        "steps": steps,
        "losses": losses,
        "pursuit": chase,
        "first_orders": responded,
        "follow_up": next_orders,
    }


def run(rpc, args):
    common = None
    results = {}
    for action in (*ACTIONS, *reversed(ACTIONS)):
        context, result = play(rpc, args, action, common is not None)
        if common is None:
            common = context
        elif common != context:
            raise RuntimeError(f"different initial observations for {action}")
        if action in results and result != results[action]:
            raise RuntimeError(f"failed to reproduce {action}")
        results[action] = result
    return {"status": "verified", "build": BUILD, "context": common, "results": results}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("home", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--map", default="AcropolisAIE.SC2Map")
    parser.add_argument("--race", choices=ROSTER, default="Terran")
    parser.add_argument("--seed", type=int, default=6791)
    parser.add_argument("--side", type=int, choices=(-1, 1), default=1)
    parser.add_argument("--lings", type=int, choices=range(1, 13), default=4)
    parser.add_argument("--banes", type=int, choices=range(7), default=2)
    parser.add_argument(
        "--defend",
        action="store_true",
        help="fight local raiders at the recovery decision",
    )
    parser.add_argument("--pursue", action="store_true")
    parser.add_argument("--pull", type=int, choices=range(1, 13), default=6)
    parser.add_argument(
        "--resume", type=int, choices=range(8, HORIZON, STEP), default=48
    )
    args = parser.parse_args()
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        result = run(rpc, args)
    result["map_sha256"] = sha256(args.home / "Maps" / args.map)
    result["case"] = {
        k: v for k, v in vars(args).items() if k not in ("home", "output")
    }
    save(args.output, json.dumps(result, indent=2))
