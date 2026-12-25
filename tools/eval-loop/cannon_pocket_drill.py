"""Check proposed Pylon layouts against placement and actual Probe movement in local SC2."""

import argparse
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from observe_workers import client
from s2clientprotocol import common_pb2 as c
from s2clientprotocol import debug_pb2 as d
from s2clientprotocol import query_pb2 as q
from s2clientprotocol import sc2api_pb2 as s

ARENA = Path.home() / "sc2-local-arena"


def point(xy):
    return c.Point2D(x=xy[0], y=xy[1])


def test(rpc, row, enemy_race, seed, seal=False):
    map_file = ARENA / "maps" / Path(row["map_file"]).name
    create = s.RequestCreateGame(
        local_map=s.LocalMap(map_path=map_file.name, map_data=map_file.read_bytes()),
        random_seed=seed,
    )
    create.player_setup.add(type=s.Participant, race=c.Protoss)
    create.player_setup.add(type=s.Computer, race=enemy_race, difficulty=s.VeryEasy)
    created = rpc(create_game=create).create_game
    if created.HasField("error"):
        raise ValueError(created)
    joined = rpc(
        join_game=s.RequestJoinGame(
            race=c.Protoss, options=s.InterfaceOptions(raw=True)
        )
    ).join_game
    if joined.HasField("error"):
        raise ValueError(joined)

    def step(n):
        rpc(step=s.RequestStep(count=n))

    def units():
        return rpc(
            observation=s.RequestObservation()
        ).observation.observation.raw_data.units

    def own():
        return {u.tag: u for u in units() if u.alliance == 1}

    def debug(*commands):
        rpc(debug=s.RequestDebug(debug=commands))

    def spawn(kind, xy):
        debug(
            d.DebugCommand(
                create_unit=d.DebugCreateUnit(
                    unit_type=kind, owner=1, quantity=1, pos=point(xy)
                )
            )
        )
        step(2)

    def send(tag, ability, xy=None):
        raw = s.RequestAction()
        command = raw.actions.add().action_raw.unit_command
        command.unit_tags.append(tag)
        command.ability_id = ability
        if xy is not None:
            command.target_world_space_pos.CopyFrom(point(xy))
        return list(rpc(action=raw).action.result)

    def placement(tag, ability, xy):
        req = q.RequestQuery(
            placements=[
                q.RequestQueryBuildingPlacement(
                    ability_id=ability, target_pos=point(xy), placing_unit_tag=tag
                )
            ]
        )
        return int(rpc(query=req).query.placements[0].result)

    def path(tag, xy):
        req = q.RequestQuery(
            pathing=[q.RequestQueryPathing(unit_tag=tag, end_pos=point(xy))]
        )
        return rpc(query=req).query.pathing[0].distance

    def locate(tag):
        u = own().get(tag)
        return (u.pos.x, u.pos.y) if u is not None else None

    def move(tag, dest):
        order = send(tag, 16, dest)
        for _ in range(16):
            step(12)
            pos = locate(tag)
            if pos is None or math.dist(pos, dest) <= 0.35:
                break
        return {
            "order": order,
            "observed": pos,
            "distance_to_stand": math.dist(pos, dest) if pos else None,
        }

    debug(
        *(
            d.DebugCommand(game_state=state)
            for state in (
                d.show_map,
                d.control_enemy,
                d.all_resources,
                d.tech_tree,
                d.god,
            )
        )
    )
    step(2)
    info = rpc(game_info=s.RequestGameInfo()).game_info
    halls = [
        (u.unit_type, u.alliance, u.pos.x, u.pos.y)
        for u in units()
        if u.unit_type in (18, 59, 86)
    ]
    print(
        json.dumps({"map": row["map"], "halls": halls, "map_info": info.map_name}),
        flush=True,
    )
    # A capture identifies the enemy spawn. A new game may swap sides.
    if not any(
        math.dist((pt.x, pt.y), row["enemy_start"]) < 1
        for pt in info.start_raw.start_locations
    ):
        return False
    for candidate in row["pockets"]:
        initial = set(own())
        spawn(84, candidate["pylons"][0]["approach"][0])
        (probe,) = set(own()) - initial
        result = {"map": row["map"], "cannon": candidate["cannon"], "pylons": []}
        try:
            for index, spec in enumerate(candidate["pylons"]):
                build = {"center": spec["pylon"], "stand": spec["stand"]}
                result["pylons"].append(build)
                build["approach"] = move(probe, spec["stand"])
                build["query"] = placement(probe, 881, spec["pylon"])
                build["action"] = send(probe, 881, spec["pylon"])
                step(32)
                made = [
                    u
                    for u in own().values()
                    if u.tag not in initial
                    and u.unit_type == 60
                    and math.dist((u.pos.x, u.pos.y), spec["pylon"]) < 0.5
                ]
                build["started"] = bool(made)
                if not made:
                    break
                if index < 2:
                    step(390)
                else:
                    result["cannon_approach"] = move(probe, candidate["cannon_stand"])
                    result["cannon_query"] = placement(probe, 887, candidate["cannon"])
                    result["cannon_action"] = send(probe, 887, candidate["cannon"])
                    step(16)
                    result["cannon_started"] = any(
                        u.tag not in initial and u.unit_type == 66
                        for u in own().values()
                    )
                    release = candidate["release_after_cancel_last"][-1]
                    if seal and result["cannon_started"]:
                        step(700)
                        result["completed"] = [
                            [u.unit_type, u.pos.x, u.pos.y, u.build_progress]
                            for u in own().values()
                            if u.tag not in initial and u.unit_type in (60, 66)
                        ]
                        before = set(own())
                        spawn(84, release)
                        (outsider,) = set(own()) - before
                        dest = candidate["cannon_stand"]
                        result["outside_to_pocket_query"] = path(outsider, dest)
                        result["outside_to_pocket_move"] = move(outsider, dest)
                        break
                    result["before_cancel_path"] = path(probe, release)
                    result["cancel"] = send(made[0].tag, 3659)
                    step(8)
                    result["removed"] = made[0].tag not in own()
                    result["after_cancel_path"] = path(probe, release)
                    result["release_move"] = move(probe, release)
        finally:
            print(json.dumps(result), flush=True)
            fresh = list(set(own()) - initial)
            if fresh:
                debug(d.DebugCommand(kill_unit=d.DebugKillUnit(tag=fresh)))
                step(2)
    return True


if __name__ == "__main__":
    options = argparse.ArgumentParser()
    options.add_argument("--enemy", choices=["zerg", "terran"], default="zerg")
    options.add_argument("--seal", action="store_true")
    options.add_argument("--variant", type=int)
    options.add_argument("layouts", type=Path)
    args = options.parse_args()
    race = {"zerg": c.Zerg, "terran": c.Terran}[args.enemy]
    for line in args.layouts.read_text().splitlines():
        row = json.loads(line)
        if args.variant:
            row["pockets"] = row["pockets"][args.variant - 1 : args.variant]
        if not row["pockets"]:
            continue
        try:
            for seed in range(33, 41):
                with (
                    TemporaryDirectory(
                        prefix="engine-", dir=args.layouts.parent
                    ) as tmp,
                    client(ARENA / "sc2-host", tmp) as rpc,
                ):
                    if test(rpc, row, race, seed, args.seal):
                        break
            else:
                raise RuntimeError("No game matched the recorded enemy spawn")
        except Exception as error:  # noqa: BLE001 - report the failing layout and continue on other maps
            print(json.dumps({"map": row["map"], "error": str(error)}), flush=True)
