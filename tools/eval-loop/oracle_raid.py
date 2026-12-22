"""Run a live Oracle raid alongside a Zergling attack on our natural.

Use the same frozen bot and player observation path for all conditions.
Both sides mine. The bot can build and produce during the raid. Opposing
Queens can guard a mineral line or respond to the first Drone death.
"""
import argparse
import json
import math
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory

from branch_drill import IMAGE, controller, drive, DEFAULT

MAP = "PersephoneAIE_v4.SC2Map"
FRAME = 5376  # 4:00
STEP = 4


def summarize(rows):
    start, end = rows[0], rows[-1]

    def first(key):
        return next((round(r["age"] / 22.4, 2) for r in rows if r[key]), None)

    # A replacement Probe can hide a casualty in the net worker count.
    seen = set().union(*(r["probe_tags"] for r in rows))
    # Probes inside Assimilators temporarily vanish from the unit list.
    dead = set().union(*(r["dead_tags"] for r in rows))
    response = next((r for r in rows if r.get("queen_order")), None)
    later = next((r for r in rows if r["age"] == response["age"] + 112), None) if response else None
    return {
        "queen_order_seconds": round(response["age"] / 22.4, 2) if response else None,
        "lowest_oracle_health": min(u[2] for r in rows for u in r["oracles"]),
        "drones_lost_next_5s": response["drones"] - later["drones"] if later else None,
        "oracles_lost_next_5s": len(response["oracles"]) - len(later["oracles"]) if later else None,
        "probes_added": len(seen.difference(start["probe_tags"])),
        "commands_sent": sum(len(r["all_orders"]) for r in rows),
        "first_oracle_order_seconds": first("orders"),
        "arrival_seconds": first("at_line"),
        "seconds_near_drones": round(sum(b["age"] - a["age"] for a, b in zip(rows, rows[1:])
                                         if a["near_drone"]) / 22.4, 2),
        "first_drone_kill_seconds": next((round(r["age"] / 22.4, 2) for r in rows
                                          if r["drones"] < start["drones"]), None),
        "beam_order_seconds": first("beam"),
        "drones_lost": start["drones"] - end["drones"],
        "probes_lost": len(seen.intersection(dead)),
        "oracles_left": len(end["oracles"]),
        "guards_left": end["guards"],
        "lings_left": end["lings"],
        "rejected": sum(len(r["rejected"]) for r in rows),
    }


def queen_start(enemy, sign, position):
    # Mirror with the mineral line. The front faces the attacking side.
    x, y = enemy
    if position == "reserve":
        return (x, y - 13 * sign)
    return (x - 3, y + 3 * sign) if position == "line" else (x, y - 4 * sign)


def queen_response(queens, targets, line, casualty):
    """Use only Zerg observations. A command is no guarantee of weapon range."""
    if not casualty or not queens:
        return None
    nearest = min(targets, key=lambda tag: math.dist(targets[tag], line), default=None)
    order = dict(ability=23, units=queens)
    if nearest is None:
        order.update(x=line[0], y=line[1])
    else:
        order.update(target=nearest)
    return order


def play(p, z, pool, root, args):
    from s2clientprotocol import sc2api_pb2 as s, debug_pb2 as d, common_pb2 as c

    def step(count):
        other = pool.submit(z, step=s.RequestStep(count=count))
        p(step=s.RequestStep(count=count))
        other.result()

    def join(client, race):
        req = s.RequestJoinGame(race=race, options=s.InterfaceOptions(raw=True), shared_port=9200)
        req.server_ports.game_port, req.server_ports.base_port = 9201, 9202
        pair = req.client_ports.add()
        pair.game_port, pair.base_port = 9203, 9204
        return client(join_game=req).join_game.player_id

    create = s.RequestCreateGame(local_map=s.LocalMap(map_path="/maps/" + MAP), random_seed=args.seed)
    for race in (c.Protoss, c.Zerg):
        create.player_setup.add(type=s.Participant, race=race)
    result = p(create_game=create).create_game
    if result.HasField("error"):
        raise RuntimeError(result.error_details)
    other = pool.submit(join, p, c.Protoss)
    if join(z, c.Zerg) != 2 or other.result() != 1:
        raise RuntimeError("unexpected sides")
    info = p(game_info=s.RequestGameInfo())
    data = p(data=s.RequestData(unit_type_id=True, ability_id=True, upgrade_id=True,
                                buff_id=True, effect_id=True))
    (root / "info.pb").write_bytes(info.SerializeToString())
    (root / "data.pb").write_bytes(data.SerializeToString())
    offset = info.game_info.start_raw.playable_area.p0

    def observe(client):
        return client(observation=s.RequestObservation())

    def own(response):
        return [u for u in response.observation.observation.raw_data.units if u.alliance == 1]

    def xy(u):
        return (u.pos.x, u.pos.y)

    def base(client, kind):
        return xy(next(u for u in own(observe(client)) if u.unit_type == kind))

    def create_units(kind, owner, where, n=1):
        return d.DebugCommand(create_unit=d.DebugCreateUnit(
            unit_type=kind, owner=owner, quantity=n, pos=c.Point2D(x=where[0], y=where[1])))

    def issue(client, orders):
        if not orders:
            return []
        req = s.RequestAction()
        for cmd in orders:
            raw = req.actions.add().action_raw.unit_command
            raw.ability_id = cmd["ability"]
            raw.unit_tags.extend(cmd["units"])
            raw.queue_command = cmd.get("queued", False)
            if cmd.get("target"):
                raw.target_unit_tag = cmd["target"]
            elif cmd.get("x") or cmd.get("y"):
                raw.target_world_space_pos.x = cmd["x"]
                raw.target_world_space_pos.y = cmd["y"]
        results = client(action=req).action.result
        if len(results) != len(orders):
            raise RuntimeError("incomplete action response")
        return [(cmd, code) for cmd, code in zip(orders, results) if code != 1]

    def setup(client, kind, where, extra=False):
        response = observe(client)
        miners = [u for u in own(response) if u.unit_type == kind and math.dist(xy(u), where) < 12]
        patches = [u for u in response.observation.observation.raw_data.units
                   if u.mineral_contents and math.dist(xy(u), where) < 12]
        if len(patches) != 8 or len(miners) != (8 if extra else 12):
            raise RuntimeError(f"invalid economy at {where}: {len(miners)} workers, {len(patches)} patches")
        patches.sort(key=lambda u: u.tag)
        orders = [dict(ability=1, units=[u.tag], target=patches[i % 8].tag)
                  for i, u in enumerate(miners)]
        if issue(client, orders):
            raise RuntimeError("could not start mining")
        return [xy(u) for u in patches]

    # Base spacing on Persephone in 5223231. Mirror the natural
    # offset around the map midpoint if the seed reverses starting sides.
    step(FRAME - 16)
    home, enemy = base(p, 59), base(z, 86)
    sign = 1 if enemy[1] > home[1] else -1
    natural = (home[0] + 28, home[1] - sign * 4)
    expansion = None if args.single_base else (enemy[0] + 28, enemy[1] + sign * 4)
    commands = [create_units(59, 1, natural)]
    if expansion:
        commands.append(create_units(86, 2, expansion))
    commands.append(create_units(84, 1, (natural[0] + 3, natural[1]), 8))
    if expansion:
        commands.append(create_units(104, 2, (expansion[0] + 3, expansion[1]), 8))
    commands.extend([
        create_units(73, 1, (natural[0], natural[1] + 5 * sign), 2),
        create_units(311, 1, (natural[0] - 2, natural[1] + 5 * sign)),
        create_units(495, 1, (home[0] + 10, home[1] + 6 * sign), args.oracles),
    ])
    if args.scout:
        commands.append(create_units(82, 1, expansion or enemy))
    if args.queens:
        commands.append(create_units(126, 2, queen_start(enemy, sign, args.queen_position), args.queens))
    if args.spore:
        commands.append(create_units(99, 2, (enemy[0] + 3.5, enemy[1] - .5 * sign)))
    if args.lings:
        commands.append(create_units(105, 2, (natural[0], natural[1] + (16 if not args.delay else 37) * sign), args.lings))
    p(debug=s.RequestDebug(debug=commands))
    step(8)
    setup(p, 84, home)
    setup(p, 84, natural, True)
    lines = [setup(z, 104, enemy)]
    if expansion:
        lines.append(setup(z, 104, expansion, True))
    step(8)
    rows = []
    responded = False
    with controller("/bot", root, DEFAULT, ladder={"bot": "Mothman-P2", "opponent": "OracleDrill", "profile": "auto"}) as bot:
        decide = drive(root, {"p": bot})
        for age in range(0, args.horizon + 1, STEP):
            response = observe(p)
            defense = observe(z)
            ours, theirs = own(response), own(defense)
            oracles = [u for u in ours if u.unit_type == 495]
            drones = [u for u in theirs if u.unit_type == 104]
            lings = [u.tag for u in theirs if u.unit_type == 105]
            if age == 0:
                guards = {u.tag for u in ours if u.unit_type in (73, 311)}
                if sum(u.unit_type == 82 for u in ours) != int(args.scout):
                    raise RuntimeError("missing scout")
                if len(guards) != 3:
                    raise RuntimeError("missing home defenders")
                if (len(oracles), len(lings), sum(u.unit_type == 126 for u in theirs),
                    sum(u.unit_type == 99 for u in theirs)) != (args.oracles, args.lings, args.queens, int(args.spore)):
                    raise RuntimeError("bad drill start")
            if age == args.delay:
                if lings and issue(z, [dict(ability=23, units=lings, x=natural[0], y=natural[1])]):
                    raise RuntimeError("raid order failed")
            counter = None
            if args.queen_position == "reserve" and not responded and age < args.horizon:
                visible = {u.tag: xy(u) for u in defense.observation.observation.raw_data.units
                           if u.alliance == 4 and u.display_type == 1 and u.unit_type == 495}
                counter = queen_response([u.tag for u in theirs if u.unit_type == 126], visible, enemy,
                                         bool(rows and len(drones) < rows[0]["drones"]))
                if counter:
                    if issue(z, [counter]):
                        raise RuntimeError("Queen response rejected")
                    responded = True
            oracle_tags = {u.tag for u in oracles}
            # The governor has already charged these commands. Dropping a
            # build here would cause repeated orders and starve later fights.
            orders = decide(response, FRAME + age, ["p"])["p"] if age < args.horizon else []
            rejected = issue(p, orders)
            air = [cmd for cmd in orders if oracle_tags.intersection(cmd["units"])]
            rows.append(dict(
                age=age, drones=len(drones),
                oracle_tags=[u.tag for u in oracles],
                contacts=[[u.tag, u.unit_type, *xy(u), u.health] for u in response.observation.observation.raw_data.units
                          if u.alliance == 4 and u.display_type == 1 and u.unit_type in (86, 99, 104, 126)],
                queen_order=counter, queen_positions=[xy(u) for u in theirs if u.unit_type == 126],
                near_drone=any(math.dist(xy(u), xy(w)) <= 4 for u in oracles for w in drones),
                dead_tags=list(response.observation.observation.raw_data.event.dead_units),
                probe_tags=sorted(u.tag for u in ours if u.unit_type == 84),
                guards=sum(u.tag in guards for u in ours), all_orders=orders,
                lings=len(lings), oracles=[[*xy(u), u.health, u.shield, u.energy] for u in oracles],
                at_line=any(math.dist(xy(u), patch) <= 4 for u in oracles for line in lines for patch in line),
                beam=any(cmd["ability"] == 2375 for cmd in air), orders=air, rejected=rejected))
            if age < args.horizon:
                step(STEP)
    return dict(home=home, enemy=enemy, natural=natural, expansion=expansion,
                offset=[offset.x, offset.y], lines=lines, result=summarize(rows), rows=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--arena-dir", type=Path, default=Path.home() / "sc2-local-arena")
    parser.add_argument("--seed", type=int, default=123)
    parser.add_argument("--horizon", type=int, default=1120)
    parser.add_argument("--oracles", type=int, choices=(1, 2), default=2)
    parser.add_argument("--lings", type=int, default=6)
    parser.add_argument("--queens", type=int, default=0)
    parser.add_argument("--single-base", action="store_true", help="Only the Zerg main has a mineral line")
    parser.add_argument("--queen-position", choices=("front", "line", "reserve"), default="front")
    parser.add_argument("--delay", type=int, default=0)
    parser.add_argument("--scout", action="store_true")
    parser.add_argument("--spore", action="store_true")
    parser.add_argument("--inside", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if (min(args.lings, args.queens, args.delay) < 0 or args.delay % STEP
            or args.delay >= args.horizon or args.horizon % STEP):
        parser.error("invalid count or horizon")
    if args.queen_position == "reserve" and not (args.queens and args.single_base):
        parser.error("reserve requires Queens and a single Zerg base")
    if args.inside:
        from observe_workers import client
        home = Path("/root/StarCraftII")
        with TemporaryDirectory() as tmp, TemporaryDirectory() as tmp2, client(home, tmp) as p, \
                client(home, tmp2) as z, ThreadPoolExecutor(1) as pool:
            print(json.dumps(play(p, z, pool, Path(tmp), args)))
        return
    build, arena = args.build.resolve(), args.arena_dir.resolve()
    here = Path(__file__).resolve().parent
    bindings = [
        (build, "/bot"),
        (build / "ladder/.cache/racket_runtime/bin/racket", "/usr/local/bin/racket"),
        (arena / "cache/racket-etc", "/etc/racket-portable"),
        (arena / "maps" / MAP, "/maps/" + MAP),
        (Path("/usr/share/racket"), "/usr/share/racket"),
        (Path("/usr/lib/x86_64-linux-gnu/racket"), "/usr/lib/x86_64-linux-gnu/racket"),
    ]
    for name in ("oracle_raid.py", "branch_drill.py", "observe_workers.py", "drill-orders.rkt"):
        bindings.append((here / name, "/study/" + name))
    cmd = ["podman", "run", "--rm", "--network", "none",
           *[arg for src, dst in bindings for arg in ("-v", f"{src}:{dst}:ro")],
           "--entrypoint", "python3", IMAGE, "-B", "/study/oracle_raid.py",
           "/bot", "/unused", "--inside", "--seed", str(args.seed), "--horizon", str(args.horizon),
           "--lings", str(args.lings), "--queens", str(args.queens), "--oracles", str(args.oracles)]
    cmd.extend(["--delay", str(args.delay), "--queen-position", args.queen_position])
    if args.single_base:
        cmd.append("--single-base")
    if args.scout:
        cmd.append("--scout")
    if args.spore:
        cmd.append("--spore")
    result = json.loads(subprocess.check_output(cmd, text=True, timeout=360))
    result["build"] = str(build)
    result["settings"] = dict(macro=True, initialize_model=True, single_base=args.single_base,
                              queen_position=args.queen_position, seed=args.seed, lings=args.lings, queens=args.queens,
                              oracles=args.oracles, spore=args.spore, horizon=args.horizon, delay=args.delay, scout=args.scout)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result))
    print(json.dumps(result["result"]))


if __name__ == "__main__":
    main()
