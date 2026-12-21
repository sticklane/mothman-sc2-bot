"""Replay archived parallel defenses through the local SC2 engine under player vision."""

import argparse
import gzip
import hashlib
import json
import math
import os
import shutil
import socket
import subprocess
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

BUILD = 75689
STEP = 11
PRE = 224
POST = 1344
WORKERS = {45, 84, 104}
HALLS = {18, 59, 86, 100, 101, 130, 132}


@contextmanager
def client(home, tmp):
    from s2clientprotocol import sc2api_pb2 as sc
    from websockets.sync.client import connect

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    exe = home / f"Versions/Base{BUILD}/SC2_x64"
    proc = subprocess.Popen(
        [
            str(exe),
            "-listen",
            "127.0.0.1",
            "-port",
            str(port),
            "-dataDir",
            str(home),
            "-tempDir",
            tmp,
        ],
        cwd=home,
        stdout=subprocess.DEVNULL,
        env=dict(os.environ, HOME=tmp),
    )
    try:
        for _ in range(150):
            if proc.poll() is not None:
                raise RuntimeError(f"SC2 exited with {proc.returncode}")
            try:
                ws = connect(
                    f"ws://127.0.0.1:{port}/sc2api", max_size=None, ping_interval=None
                )
                break
            except OSError:
                time.sleep(0.1)
        else:
            raise TimeoutError("SC2 startup")
        with ws:

            def rpc(**request):
                ws.send(sc.Request(**request).SerializeToString())
                result = sc.Response.FromString(ws.recv(timeout=210))
                if result.error:
                    raise RuntimeError(list(result.error))
                return result

            if rpc(ping=sc.RequestPing()).ping.base_build != BUILD:
                raise ValueError("unexpected SC2 build")
            yield rpc
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def ticks(contacts):
    return sorted(
        {
            c["tick"] + dt
            for c in contacts
            for dt in range(-PRE, POST + 1, STEP)
            if c["tick"] + dt >= 0
        }
        | {c["tick"] for c in contacts}
    )


def frame(obs, side, *, exact=False):
    if obs.player_common.player_id != side:
        raise ValueError("unexpected observer")
    workers, halls, enemies, minerals = [], [], [], []
    for u in obs.raw_data.units:
        if u.display_type != 1:
            continue
        pos = [u.pos.x, u.pos.y] if exact else [round(u.pos.x, 2), round(u.pos.y, 2)]
        if u.alliance == 4:
            enemies.append([u.unit_type, *pos, u.tag])
        elif u.alliance == 3 and u.mineral_contents:
            minerals.append([u.tag, *pos])
        elif (
            u.owner == side
            and u.unit_type in HALLS
            and u.build_progress == 1
            and not u.is_flying
        ):
            halls.append([u.tag, *pos, u.assigned_harvesters, u.ideal_harvesters])
        elif u.owner == side and u.unit_type in WORKERS:
            order = u.orders[0] if u.orders else None
            workers.append(
                [
                    u.tag,
                    *pos,
                    order.ability_id if order else 0,
                    order.target_unit_tag if order else 0,
                    list(u.buff_ids),
                ]
            )
    data = {
        "tick": obs.game_loop,
        "workers": workers,
        "halls": halls,
        "enemies": enemies,
        "minerals": minerals,
    }
    if exact:
        # Preserve the compact worker layout used by the mining reader.
        data["active"] = []
        for u in obs.raw_data.units:
            if u.owner != side or u.display_type != 1 or u.unit_type not in WORKERS:
                continue
            order = u.orders[0] if u.orders else None
            point = None
            if order and order.HasField("target_world_space_pos"):
                point = [order.target_world_space_pos.x, order.target_world_space_pos.y]
            data["active"].append([u.tag, u.health + u.shield, point])
    return data


def force_frame(obs, side, types, *, pairs=False, cargo=False):
    """Keep the visible army, structures and workers in world coordinates."""
    if obs.player_common.player_id != side:
        raise ValueError("unexpected observer")
    units = []
    for u in obs.raw_data.units:
        if u.display_type != 1 or u.alliance not in (1, 4) or u.is_hallucination:
            continue
        name, structure = types[u.unit_type]
        units.append(
            [
                u.tag,
                int(u.alliance == 4),
                name,
                u.pos.x,
                u.pos.y,
                structure,
                u.is_flying,
                u.build_progress == 1,
                u.health + u.shield,
                u.health_max + u.shield_max,
            ]
        )
        if pairs:
            units[-1].extend(
                [
                    u.cloak,
                    u.is_blip,
                    u.detect_range,
                    u.sight_range if hasattr(u, "sight_range") else None,
                    [[o.ability_id, o.target_unit_tag] for o in u.orders],
                ]
            )
        if cargo:
            units[-1].append(any(buff in (271, 272) for buff in u.buff_ids))
    return {"tick": obs.game_loop, "units": units}


def crossing_queries(units, sites):
    """Test the actual occupied lanes, avoiding the unpathable centers of halls."""
    miners = {"main": [], "natural": []}
    guards = []
    for u in units:
        if u[1] or u[5] or u[6]:
            continue
        line = min(miners, key=lambda k: math.dist(sites[k], u[3:5]))
        if u[2] in {"SCV", "Drone", "Probe"}:
            miners[line].append(u)
        elif line == "natural":
            guards.append(u)
    if not all(miners.values()):
        raise ValueError("missing miners at crossing check")
    return [
        (role, u[0], v[3:5])
        for role, sources, dest in (
            ("escape", miners["main"], miners["natural"]),
            ("backup", guards, miners["main"]),
        )
        for u in sources
        for v in dest
    ]


def path_distances(rpc, requests):
    from s2clientprotocol import common_pb2, query_pb2

    paths = [
        query_pb2.RequestQueryPathing(
            unit_tag=tag, end_pos=common_pb2.Point2D(x=x, y=y)
        )
        for _, tag, (x, y) in requests
    ]
    reply = rpc(query=query_pb2.RequestQuery(pathing=paths))
    if reply.error or len(reply.query.pathing) != len(paths):
        raise ValueError("incomplete path query")
    return [p.distance for p in reply.query.pathing]


def return_routes(rpc, economy, visitors):
    """Probe a point on the hall-facing side of each visible mineral patch."""
    requests = []
    for tag, x, y, *_ in economy["workers"]:
        if tag & 0xFFFFFFFF not in visitors:
            continue
        for hall, hx, hy, *_ in economy["halls"]:
            for mineral, mx, my in economy["minerals"]:
                dx, dy = hx - mx, hy - my
                d = math.hypot(dx, dy)
                if not 0 < d <= 11:
                    continue
                # Query ground beside the resource. Its center can be blocked.
                approach = [mx + 1.5 * dx / d, my + 1.5 * dy / d]
                requests.append(((hall, mineral), tag, approach))
    routes = []
    for start in range(0, len(requests), 128):
        batch = requests[start : start + 128]
        for ((hall, mineral), tag, point), length in zip(
            batch, path_distances(rpc, batch)
        ):
            routes.append([tag, hall, mineral, point, length])
    return routes


def crossing(rpc, units, sites):
    requests = crossing_queries(units, sites)
    lanes = {"escape": {}, "backup": {}}
    for (role, tag, _), distance in zip(requests, path_distances(rpc, requests)):
        lane = lanes[role]
        lane[tag] = lane.get(tag, False) or distance > 0
    return {
        k: {"tested": len(v), "reachable": sum(v.values())} for k, v in lanes.items()
    }


def observe(
    rpc, path, level, game, *, sample_ticks=None, exact=False, wire=None, wire_ticks=()
):
    from s2clientprotocol import sc2api_pb2 as sc

    side = game["side"]
    # The ladder client requests playable-area coordinates. Drills and
    # tracker-based studies use the full map, including its outer border.
    options = sc.InterfaceOptions(raw=True)
    if game.get("ladder"):
        options = sc.InterfaceOptions(
            raw=True, score=True, show_cloaked=True, raw_affects_selection=True,
            raw_crop_to_playable_area=True, show_placeholders=True,
            show_burrowed_shadows=True,
        )
    started = rpc(
        start_replay=sc.RequestStartReplay(
            replay_path=str(path.resolve()),
            map_data=level,
            observed_player_id=side,
            disable_fog=False,
            options=options,
        )
    ).start_replay
    if started.HasField("error"):
        raise ValueError(str(started))
    if wire is not None:
        info = rpc(game_info=sc.RequestGameInfo())
        (wire / "info.pb").write_bytes(info.SerializeToString())
        if game.get("capture_runtime_data"):
            static = rpc(data=sc.RequestData(
                ability_id=True, unit_type_id=True, upgrade_id=True,
                buff_id=True, effect_id=True,
            ))
            (wire / "data.pb").write_bytes(static.SerializeToString())
    types = None
    if game.get("capture_forces"):
        from s2clientprotocol import data_pb2

        data = rpc(data=sc.RequestData(unit_type_id=True)).data
        types = {
            u.unit_id: (u.name, data_pb2.Structure in u.attributes) for u in data.units
        }
    cur = 0
    for tick in ticks(game["contacts"]) if sample_ticks is None else sample_ticks:
        while cur < tick:
            step = min(1000, tick - cur)
            rpc(step=sc.RequestStep(count=step))
            cur += step
            # SC2 can defer simulation until the first observation.
            # Bound work per response when seeking into a long game.
            if cur < tick:
                observed = rpc(observation=sc.RequestObservation()).observation
                if observed.player_result:
                    return
                if observed.observation.game_loop != cur:
                    raise ValueError("replay clock mismatch while seeking")
        response = rpc(observation=sc.RequestObservation())
        data = response.observation
        if data.player_result:
            return
        if data.observation.game_loop != tick:
            raise ValueError("replay clock mismatch")
        if wire is not None and tick in wire_ticks:
            (wire / f"{tick}.pb").write_bytes(response.SerializeToString())
        if types is not None:
            sample = force_frame(
                data.observation,
                side,
                types,
                pairs=game.get("capture_pairs", False),
                cargo=game.get("capture_cargo", False),
            )
            if "return_ticks" in game:
                economy = frame(data.observation, side, exact=True)
                sample["economy"] = economy
                visitors = game["return_ticks"].get(str(tick))
                if visitors:
                    sample["routes"] = return_routes(rpc, economy, set(visitors))
            moves = game.get("moves", {}).get(str(tick))
            if moves:
                own = {u[0] for u in sample["units"] if not u[1]}
                if any(tag not in own for _, tag, _ in moves):
                    raise ValueError("move query for absent or opposing unit")
                sample["distances"] = path_distances(rpc, moves)
            if tick == game.get("crossing_tick"):
                sample["crossing"] = crossing(rpc, sample["units"], game["sites"])
            yield sample
        else:
            yield frame(data.observation, side, exact=exact)


def capture(args, game):
    import mpyq

    mid = game["mid"]
    path = args.input / f"{mid}.SC2Replay"
    replay = path.read_bytes()
    if hashlib.sha256(replay).hexdigest() != game["sha"] or game["side"] not in (1, 2):
        raise ValueError("invalid replay or side")
    meta = json.loads(mpyq.MPQArchive(str(path)).read_file("replay.gamemetadata.json"))
    if meta["BaseBuild"] != f"Base{BUILD}":
        raise ValueError("unsupported replay build")
    level = (args.maps / Path(meta["MapName"]).name).read_bytes()
    with tempfile.TemporaryDirectory() as tmp, client(args.home, tmp) as rpc:
        samples = game.get("sample_ticks")
        wire = None
        wire_ticks = set(game.get("wire_ticks", []))
        if args.wire:
            if not wire_ticks:
                raise ValueError("stage redirect observations before --wire")
            wire = args.out / str(mid)
            wire.mkdir()
            samples = sorted(wire_ticks.union(samples))
        frames = observe(
            rpc,
            path,
            level,
            game,
            sample_ticks=samples,
            exact=samples is not None,
            wire=wire,
            wire_ticks=wire_ticks,
        )
        metadata = {
            "game": game,
            "build": BUILD,
            "map_sha256": hashlib.sha256(level).hexdigest(),
        }
        stats = save_frames(args.out / f"{mid}.json.gz", metadata, frames)
    print(mid, *stats, flush=True)


def save_frames(dest, metadata, frames):
    """Keep only the current frame in memory and publish a complete gzip once."""
    with tempfile.TemporaryDirectory(dir=dest.parent) as folder:
        pending = Path(folder) / "capture.gz"
        with gzip.open(pending, "xt", compresslevel=2) as stream:
            stream.write('{"frames":[')
            first = last = None
            count = 0
            for sample in frames:
                if count:
                    stream.write(",")
                else:
                    first = sample["tick"]
                stream.write(json.dumps(sample, separators=(",", ":")))
                last = sample["tick"]
                count += 1
            if not count:
                raise ValueError("no observations")
            stream.write("]")
            for key, value in metadata.items():
                stream.write("," + json.dumps(key) + ":" + json.dumps(value))
            stream.write("}")
        os.link(pending, dest)
    return count, first, last


def order_ticks(game):
    # Start with opening geography. Four-loop observations cover both
    # the motion sample and the two-volley siege memory before each order.
    return sorted(
        {0}
        | {
            tick + delta
            for m in game["moves"]
            for r in m["redirects"]
            for tick in (m["tick"], r["from_tick"])
            for delta in range(-97, 0, 4)
            if tick + delta >= 0
        }
    )


def redirect_samples(game, horizon):
    # Anchor at the actual order loops. Use the previous loop for vision,
    # and the following loop to check the active order independently.
    samples = set()
    for move in game["moves"]:
        if not move["redirects"]:
            continue
        tick = move["tick"]
        starts = {r["from_tick"] for r in move["redirects"]}
        start = min(starts)
        if not 0 <= start <= max(starts) < tick <= game["end"]:
            raise ValueError("redirect outside replay")
        stop = min(tick + horizon, game["end"] - 1)
        samples.update(range(start, stop + 1, STEP))
        for at in starts | {tick}:
            samples.update(t for t in (at - 1, at, at + 1) if 0 <= t < game["end"])
    return sorted(samples)


def stage(study, arena, dest, *, redirects=False):
    """Copy only the replays selected for training and verify each digest."""
    contacts = (study / "contacts.json").read_bytes()
    games = json.loads(contacts)["games"]
    if redirects:
        raw = (study / "redirects.json").read_bytes()
        report = json.loads(raw)
        if hashlib.sha256(contacts).hexdigest() != report["contacts_sha256"]:
            raise ValueError("redirects belong to another contact study")
        index = {g["mid"]: g for g in games}
        games = []
        for row in report["games"]:
            game = index[row["mid"]]
            if (game["sha"], game["side"]) != (row["sha"], row["side"]):
                raise ValueError("redirect replay or observer mismatch")
            samples = redirect_samples(row, report["follow_up_loops"])
            if samples:
                games.append(
                    dict(
                        game,
                        sample_ticks=samples,
                        wire_ticks=order_ticks(row),
                        redirects_sha256=hashlib.sha256(raw).hexdigest(),
                    )
                )
    files = []
    for game in games:
        mid = game["mid"]
        if type(mid) is not int:
            raise ValueError("expected numeric ladder id")
        source = next(
            (
                path
                for path in arena.glob(f"replay-review-*/{mid}.SC2Replay")
                if hashlib.sha256(path.read_bytes()).hexdigest() == game["sha"]
            ),
            None,
        )
        if source is None:
            raise ValueError(f"no matching replay for {mid}")
        files.append(source)
    dest.mkdir()
    for path in files:
        shutil.copyfile(path, dest / path.name)
    shutil.copyfile(__file__, dest / "observe_workers.py")
    (dest / "contacts.json").write_text(json.dumps({"games": games}))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("maps", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("matches", type=int, nargs="*")
    parser.add_argument("--home", type=Path, default=Path("/root/StarCraftII"))
    parser.add_argument(
        "--stage", action="store_true", help="prepare STUDY ARENA NEW_DIRECTORY"
    )
    parser.add_argument(
        "--redirects",
        action="store_true",
        help="stage observations around orders from redirects.json",
    )
    parser.add_argument(
        "--wire",
        action="store_true",
        help="also save raw player observations before each redirect",
    )
    args = parser.parse_args()
    if args.stage and args.wire:
        parser.error("use --wire during capture")
    if args.redirects and not args.stage:
        parser.error("use --redirects with --stage")
    if args.stage:
        if args.matches:
            parser.error("use --stage with STUDY ARENA NEW_DIRECTORY only")
        stage(args.input, args.maps, args.out, redirects=args.redirects)
        return
    games = json.loads((args.input / "contacts.json").read_text())["games"]
    if set(args.matches) - {g["mid"] for g in games}:
        parser.error("requested match outside study")
    for game in games:
        if not args.matches or game["mid"] in args.matches:
            capture(args, game)


if __name__ == "__main__":
    main()
