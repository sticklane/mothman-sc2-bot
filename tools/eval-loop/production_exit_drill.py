"""Compare two Pylon sites around an active Robotics Facility in local SC2.

From the repository root, with the local SC2 client dependencies installed:

    PYTHONPATH=../pylibs python3 -B tools/eval-loop/production_exit_drill.py \
        --sc2 ../sc2-host --out ../eval-loop/runtime/checks/exit-0706/drill

The two arms use an Acropolis restart and the same seed. Only the final Pylon
target changes. A Gateway trains the Zealot that occupies the gap southeast
of the Robotics Facility, and a Probe builds the final Pylon. The JSON
includes issued commands, action errors, solid footprints, mobile positions
and production queues. The exit criterion is crossing west of the fixture
after an accepted MOVE order.
"""

import argparse
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from observe_workers import BUILD, client
from worker_choice import start

MAP = "AcropolisAIE.SC2Map"
SEED = 789
STEP = 4
TRAIN = 979
BUILD_PYLON = 881
MOVE = 16
HOLD = 18
RALLY = 3673
TRAIN_ZEALOT = 916
ROBO = 71
IMMORTAL = 83
ZEALOT = 73
PROBE = 84
PYLON = 60
EXIT_TARGET = (125, 35.5)
EXIT_X = 128
BUILD_AT = 764
DUE = 880
END = DUE + 244
HOLE = (136.31, 33.72)
FOOTPRINT = {59: 5, 60: 2, 62: 3, 65: 3, 71: 3, 72: 3, 18: 5}
STRUCTURES = (
    (60, 138, 33),
    (62, 135.5, 31.5),
    (62, 137.5, 35.5),
    (72, 139.5, 38.5),
    (71, 134.5, 34.5),
    (65, 134.5, 37.5),
    (60, 133, 32),
    (60, 132, 34),
    (60, 137, 38),
)
SITES = {"close": (132, 36), "moved": (132, 38)}


def point(unit):
    return unit.pos.x, unit.pos.y


def own(obs, kind):
    return [u for u in obs.raw_data.units if u.owner == 1 and u.unit_type == kind]


def create(rpc, units):
    from s2clientprotocol import common_pb2 as c, debug_pb2 as d, sc2api_pb2 as sc

    commands = [
        d.DebugCommand(
            create_unit=d.DebugCreateUnit(
                unit_type=kind, owner=1, pos=c.Point2D(x=x, y=y), quantity=1
            )
        )
        for kind, x, y in units
    ]
    rpc(debug=sc.RequestDebug(debug=commands))


def observe(rpc, count=0):
    from s2clientprotocol import sc2api_pb2 as sc

    if count:
        rpc(step=sc.RequestStep(count=count))
    return rpc(observation=sc.RequestObservation()).observation


def order(rpc, unit, ability, target=None):
    from s2clientprotocol import sc2api_pb2 as sc

    request = sc.RequestAction()
    cmd = request.actions.add().action_raw.unit_command
    cmd.ability_id = ability
    cmd.unit_tags.append(unit.tag)
    if target is not None:
        cmd.target_world_space_pos.x, cmd.target_world_space_pos.y = target
    return list(rpc(action=request).action.result)


def snapshot(response, origin):
    obs = response.observation
    robo, = own(obs, ROBO)
    return {
        "loop": obs.game_loop - origin,
        "queue": [[o.ability_id, o.progress] for o in robo.orders],
        "powered": robo.is_powered,
        "errors": [
            [e.unit_tag, e.ability_id, e.result] for e in response.action_errors
        ],
        "immortals": [point(u) for u in own(obs, IMMORTAL)],
        "nearby_mobile": sorted(
            (u.unit_type, *point(u), u.radius, u.tag)
            for u in obs.raw_data.units
            if abs(u.pos.x - 134.5) <= 12 and abs(u.pos.y - 34.5) <= 12
            and u.unit_type not in FOOTPRINT
            and not u.is_flying and u.owner in (1, 2)
        ),
    }


def geometry(obs):
    return sorted(
        (u.owner, u.unit_type, *point(u), FOOTPRINT[u.unit_type], u.build_progress)
        for u in obs.raw_data.units
        if u.unit_type in FOOTPRINT and u.owner == 1
    )


def summarize(frames, move_order):
    birth = next((f for f in frames if f["immortals"]), None)
    exit_frame = None
    if move_order is not None and move_order[1] == [1]:
        exit_frame = next(
            (f for f in frames if f["loop"] > move_order[0]
             and any(x < EXIT_X for x, _ in f["immortals"])),
            None,
        )
    completion_frames = [f for f in frames if f["loop"] >= DUE]
    stuck = (
        birth is None
        and frames[-1]["loop"] >= DUE + 240
        and all([TRAIN, 1.0] in f["queue"] for f in completion_frames)
    )
    return {
        "birth": None if birth is None else [birth["loop"], *birth["immortals"][0]],
        "west_exit": None if exit_frame is None else exit_frame["loop"],
        "stuck_queue": stuck,
        "train_errors": [
            [f["loop"], code]
            for f in frames
            for _, ability, code in f["errors"]
            if ability == TRAIN
        ],
    }


def run_case(rpc, args, site, restart):
    from s2clientprotocol import debug_pb2 as d, sc2api_pb2 as sc

    start(rpc, args, restart)
    initial = observe(rpc, 4).observation
    game_info = rpc(game_info=sc.RequestGameInfo()).game_info
    enemy_starts = sorted((p.x, p.y) for p in game_info.start_raw.start_locations)
    own_start, = own(initial, 59)
    rpc(debug=sc.RequestDebug(debug=[d.DebugCommand(game_state=d.all_resources)]))
    create(rpc, (*STRUCTURES, (PROBE, 131, 40)))
    staged = observe(rpc, 4).observation
    gate, = [u for u in own(staged, 62) if point(u) == (135.5, 31.5)]
    rally = order(rpc, gate, RALLY, HOLE)
    zealot_train = order(rpc, gate, TRAIN_ZEALOT)
    # Debug-created units are pushed out of this gap. A Gateway can train a
    # Zealot into it. Hold the unit as soon as it reaches the archived position.
    held = None
    for _ in range(200):
        staged = observe(rpc, STEP).observation
        zealots = own(staged, ZEALOT)
        if zealots and math.dist(point(zealots[0]), HOLE) < 0.05:
            held = order(rpc, zealots[0], HOLD)
            break
    if held != [1]:
        raise RuntimeError("Zealot never occupied the SE gap")
    ready = observe(rpc, 8).observation
    origin = ready.game_loop
    robo, = own(ready, ROBO)
    probe, = [u for u in own(ready, PROBE) if u.pos.x > 120 and u.pos.y > 37]
    zealot, = own(ready, ZEALOT)
    prefix = {
        "starts": {"own": point(own_start), "possible_enemy": enemy_starts},
        "train_start_loop": origin,
        "geometry": geometry(ready),
        "probe": point(probe),
        "zealot": point(zealot),
        "robo_powered": robo.is_powered,
    }
    observed_structures = {
        (kind, x, y) for _, kind, x, y, _, _ in prefix["geometry"] if kind != 59
    }
    if observed_structures != set(STRUCTURES):
        raise RuntimeError(f"Setup geometry changed: {observed_structures}")
    train = order(rpc, robo, TRAIN)
    frames = []
    foundation = None
    move = None
    command = None
    retreat = None
    for elapsed in range(STEP, END + 1, STEP):
        if elapsed == BUILD_AT + STEP:
            command = order(rpc, probe, BUILD_PYLON, site)
        response = observe(rpc, STEP)
        obs = response.observation
        frame = snapshot(response, origin)
        if frame["loop"] != elapsed:
            raise RuntimeError(f"Unexpected loop {frame['loop']} at {elapsed}")
        frames.append(frame)
        if foundation is None:
            pylons = [u for u in own(obs, PYLON) if point(u) == site]
            if pylons:
                foundation = {
                    "loop": elapsed,
                    "progress": pylons[0].build_progress,
                    "geometry": geometry(obs),
                }
                retreat = order(rpc, probe, MOVE, (127, 42))
        if move is None and (immortals := own(obs, IMMORTAL)):
            move = [elapsed, order(rpc, immortals[0], MOVE, EXIT_TARGET)]
    due_frame = frames[DUE // STEP - 1]
    zealot_at_due = next(
        ((x, y) for kind, x, y, _, _ in due_frame["nearby_mobile"] if kind == ZEALOT),
        None,
    )
    replay = rpc(save_replay=sc.RequestSaveReplay()).save_replay.data
    if not replay:
        raise RuntimeError("Engine returned an empty replay")
    return {
        "prefix": prefix,
        "site": site,
        "zealot_orders": {"rally": rally, "train": zealot_train, "hold": held},
        "train_response": train,
        "build_response": command,
        "zealot_at_due": zealot_at_due,
        "foundation": foundation,
        "probe_retreat_response": retreat,
        "move_order": move,
        "frames": frames,
        "result": summarize(frames, move),
    }, replay


def compare(close, moved):
    before = close["result"]
    after = moved["result"]
    return {
        "same_prefix": close["prefix"] == moved["prefix"],
        "train_accepted": close["train_response"] == moved["train_response"] == [1],
        "both_founded": all(
            arm["build_response"] == [1] and arm["foundation"] is not None
            and arm["foundation"]["loop"] < DUE
            for arm in (close, moved)
        ),
        "both_hold_gap": all(
            arm["zealot_at_due"] is not None and math.dist(arm["zealot_at_due"], HOLE) < 0.05
            for arm in (close, moved)
        ),
        "reproduced_stall": before["stuck_queue"] and [DUE, 41] in before["train_errors"],
        "released_on_time": (
            after["birth"] is not None and after["birth"][0] == DUE
            and after["west_exit"] is not None and not after["train_errors"]
        ),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sc2", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.race, args.map, args.seed = "Protoss", MAP, SEED
    args.opponent_race = "Terran"
    args.out.mkdir(parents=True, exist_ok=True)
    report = {
        "build": BUILD, "map": MAP, "seed": SEED, "opponent": args.opponent_race,
        "move_target": EXIT_TARGET, "exit_x": EXIT_X, "cases": {},
    }
    with TemporaryDirectory(dir=args.out) as tmp, client(args.sc2.resolve(), tmp) as rpc:
        for idx, (name, site) in enumerate(SITES.items()):
            case, replay = run_case(rpc, args, site, restart=idx > 0)
            (args.out / f"{name}.SC2Replay").write_bytes(replay)
            report["cases"][name] = case
    checks = report["checks"] = compare(**report["cases"])
    (args.out / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(checks | {name: row["result"] for name, row in report["cases"].items()}))
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
