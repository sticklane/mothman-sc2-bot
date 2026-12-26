"""Real SC2 placement control for visible friendly and enemy mobile pad blockers.

Runs scripted actions and records placement before and after clearance. This
control verifies the geometry and receipts. Use the bot arena to grade policy.
"""

import argparse
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from observe_workers import BUILD, client
from production_exit_drill import observe, own, point
from worker_choice import start

NEXUS = 59
PROBE = 84
PYLON = 60
MARINE = 48
BUILD_NEXUS = 880
MOVE = 16
ATTACK = 23
SUCCESS = 1


def placement(rpc, builder, sites):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import query_pb2 as q

    request = q.RequestQuery(
        placements=[
            q.RequestQueryBuildingPlacement(
                ability_id=BUILD_NEXUS,
                placing_unit_tag=builder,
                target_pos=c.Point2D(x=x, y=y),
            )
            for x, y in sites
        ]
    )
    return [int(row.result) for row in rpc(query=request).query.placements]


def command(rpc, tag, ability, *, tile=None, target=None):
    from s2clientprotocol import sc2api_pb2 as sc

    request = sc.RequestAction()
    raw = request.actions.add().action_raw.unit_command
    raw.ability_id = ability
    raw.unit_tags.append(tag)
    if tile is not None:
        raw.target_world_space_pos.x, raw.target_world_space_pos.y = tile
    if target is not None:
        raw.target_unit_tag = target
    return list(rpc(action=request).action.result)


def locations(home):
    return sorted(
        (
            (home[0] + dx, home[1] + dy)
            for dx in range(-11, 12)
            for dy in range(-11, 12)
            if 7 <= math.hypot(dx, dy) <= 11
        ),
        key=lambda p: (math.dist(home, p), p),
    )


def run(rpc, args, arm, restart):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    def spawn(kind, owner, xy):
        return d.DebugCommand(
            create_unit=d.DebugCreateUnit(
                unit_type=kind, owner=owner, quantity=1, pos=c.Point2D(x=xy[0], y=xy[1])
            )
        )

    start(rpc, args, restart)
    obs = observe(rpc, 4).observation
    (home,) = own(obs, NEXUS)
    miner = min(own(obs, PROBE), key=lambda u: u.tag)
    rpc(
        debug=sc.RequestDebug(
            debug=[
                d.DebugCommand(game_state=d.all_resources),
                d.DebugCommand(game_state=d.show_map),
            ]
        )
    )
    sites = locations(point(home))
    pad = next(
        (
            site
            for site, code in zip(sites, placement(rpc, miner.tag, sites), strict=True)
            if code == SUCCESS
        ),
        None,
    )
    if pad is None:
        raise RuntimeError("expected a nearby legal town hall footprint")
    x, y = pad
    blocker_owner = 1 if arm.startswith("friendly") else 2
    blocker_kind = PYLON if arm.startswith("pylon") else PROBE
    units = (
        []
        if arm == "empty"
        else [
            spawn(blocker_kind, blocker_owner, pad),
            spawn(MARINE, 1, (x, y + 4)),
        ]
    )
    if units:
        rpc(debug=sc.RequestDebug(debug=units))
    obs = observe(rpc, 4).observation
    miners = own(obs, PROBE)
    original_miners = [u for u in miners if math.dist(point(u), pad) > 1]
    builder = min(original_miners, key=lambda u: math.dist(point(u), pad))
    (before,) = placement(rpc, builder.tag, [pad])
    clear = None
    blocker_tag = None
    if units:
        (blocker,) = [
            u
            for u in obs.raw_data.units
            if u.unit_type == blocker_kind
            and u.owner == blocker_owner
            and math.dist(point(u), pad) < 1
        ]
        blocker_tag = blocker.tag
        if arm == "friendly":
            clear = command(rpc, blocker.tag, MOVE, tile=(x + 4, y))
        elif arm in ("enemy", "pylon"):
            (marine,) = own(obs, MARINE)
            clear = command(rpc, marine.tag, ATTACK, target=blocker.tag)
        if clear is not None:
            if clear != [SUCCESS]:
                raise RuntimeError(f"clearance command rejected for {arm}: {clear}")
            for _ in range(240 if arm == "pylon" else 40):
                obs = observe(rpc, 8).observation
                seen = next(
                    (u for u in obs.raw_data.units if u.tag == blocker_tag), None
                )
                if seen is None or math.dist(point(seen), pad) >= 3.5:
                    break
            else:
                raise RuntimeError(f"obstruction stayed on {pad} for {arm}")
    (after,) = placement(rpc, builder.tag, [pad])
    build = command(rpc, builder.tag, BUILD_NEXUS, tile=pad)
    foundation = None
    errors = []
    for _ in range(40):
        response = observe(rpc, 8)
        obs = response.observation
        errors.extend(
            [obs.game_loop, row.result]
            for row in response.action_errors
            if row.unit_tag == builder.tag
        )
        if any(point(hall) == pad for hall in own(obs, NEXUS)):
            foundation = obs.game_loop
            break
    replay = rpc(save_replay=sc.RequestSaveReplay()).save_replay.data
    if not replay:
        raise RuntimeError("empty clearance replay")
    record = {
        "home": point(home),
        "pad": pad,
        "blocker": blocker_tag,
        "placement_before": before,
        "clearance_receipt": clear,
        "placement_after": after,
        "build_receipt": build,
        "foundation_loop": foundation,
        "delayed_build_errors": errors,
        "blocker_at_end": next(
            (point(u) for u in obs.raw_data.units if u.tag == blocker_tag), None
        ),
    }
    return record, replay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sc2", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.race, args.opponent_race = "Protoss", "Terran"
    args.map, args.seed = "AcropolisAIE.SC2Map", 789
    args.out.mkdir(parents=True)
    results = {}
    with (
        TemporaryDirectory(dir=args.out) as temp,
        client(args.sc2.resolve(), temp) as rpc,
    ):
        for arm in (
            "empty",
            "friendly-stays",
            "enemy-stays",
            "pylon-stays",
            "friendly",
            "enemy",
            "pylon",
        ):
            row, replay = run(rpc, args, arm, restart=bool(results))
            results[arm] = row
            (args.out / f"{arm}.SC2Replay").write_bytes(replay)
    (args.out / "result.json").write_text(
        json.dumps(
            {"engine": BUILD, "map": args.map, "seed": args.seed, "results": results},
            indent=2,
        )
        + "\n"
    )
    empty = results["empty"]
    print(json.dumps(results, indent=2))
    pylon = results["pylon-stays"]
    if pylon["placement_before"] == SUCCESS or pylon["foundation_loop"] is not None:
        return 1
    if any(
        (row["home"], row["pad"]) != (empty["home"], empty["pad"])
        for row in results.values()
    ):
        return 1
    return (
        0
        if all(
            row["placement_after"] == SUCCESS
            and row["build_receipt"] == [SUCCESS]
            and row["foundation_loop"] is not None
            for name, row in results.items()
            if not name.endswith("-stays")
        )
        else 1
    )


if __name__ == "__main__":
    raise SystemExit(main())
