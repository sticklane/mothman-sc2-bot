"""Index direct unit interactions by full replay tag, with separate position history."""

import argparse
import hashlib
import json
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import ReplayCueError, _streams, hallucinated
from drill_comparison import EFFECTS, OUTPUT, sources
from play_review import clean, save

if str(Path(__file__).resolve().parents[1]) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from replay_commands import COMMAND, expand_commands, record_player


def tag(event, prefix="m_unit"):
    idx = event.get(prefix + "TagIndex")
    recycle = event.get(prefix + "TagRecycle")
    return (idx << 18) | recycle if idx is not None and recycle is not None else None


def targeted(events, users):
    """Only attribute orders with an unambiguous single-unit selection."""
    selected = {}
    for e in expand_commands(events):
        player = users.get((e.get("_userid") or {}).get("m_userId"))
        if not player:
            continue
        kind = e["_event"].split(".")[-1]
        if kind == "SSelectionDeltaEvent" and e["m_controlGroupId"] == 10:
            delta = e["m_delta"]
            mask = delta["m_removeMask"]
            adds = tuple(delta["m_addUnitTags"])
            if mask == {"ZeroIndices": []}:
                selected[player] = adds
            elif mask == {"None": None} and selected.get(player) is not None:
                selected[player] += adds
            else:
                selected[player] = None
        elif kind == "SControlGroupUpdateEvent":
            selected[player] = None
        elif e["_event"] == COMMAND:
            target = e["m_data"].get("TargetUnit")
            group = selected.get(player)
            if (
                not target
                or not group
                or len(group) != 1
                or target.get("m_snapshotControlPlayerId") != 3 - player
            ):
                continue
            pt = target["m_snapshotPoint"]
            yield (
                e["_gameloop"],
                "target",
                player,
                group[0],
                target["m_tag"],
                pt["x"] / 4096,
                pt["y"] / 4096,
                None,
            )


def extract(tracker, commands, *, scenario=False):
    """Scenario trackers may contain scripted armies with no player slot."""
    users = {}
    units = {}
    active = {}
    positions = []
    last_position = {}
    position_forms = {}
    direct = []
    for e in tracker:
        kind = e["_event"].rsplit(".", 1)[-1]
        tick = e["_gameloop"]
        if kind == "SPlayerSetupEvent":
            record_player(users, e)
        elif kind == "SUnitPositionsEvent":
            idx = e["m_firstUnitIndex"]
            items = e["m_items"]
            for step, x, y in zip(items[::3], items[1::3], items[2::3]):
                idx += step
                if idx in active:
                    positions.append((tick, active[idx], x, y))
                    last_position[active[idx]] = tick
        elif kind in ("SUnitBornEvent", "SUnitInitEvent"):
            i = tag(e)
            active.pop(e["m_unitTagIndex"], None)
            pid = e.get("m_controlPlayerId")
            name = clean(e["m_unitTypeName"])
            ability = clean(e.get("m_creatorAbilityName") or b"")
            if ability in EFFECTS:
                # A product is a link from its creator, not proof of a hit.
                direct.append(
                    (
                        tick,
                        "product",
                        pid,
                        tag(e, "m_creatorUnit"),
                        i,
                        e["m_x"],
                        e["m_y"],
                        ability,
                    )
                )
            controlled = pid and pid > 0 if scenario else pid in (1, 2)
            if not controlled or (kind == "SUnitBornEvent" and hallucinated(e)):
                continue
            active[e["m_unitTagIndex"]] = i
            units[i] = [pid, tick, name, e["m_x"], e["m_y"], None, []]
        elif kind in (
            "SUnitDiedEvent",
            "SUnitOwnerChangeEvent",
            "SUnitTypeChangeEvent",
        ):
            i = tag(e)
            if i not in units or active.get(e["m_unitTagIndex"]) != i:
                continue
            u = units[i]
            if kind == "SUnitTypeChangeEvent":
                # A type change can follow the position event on the same
                # loop. Preserve the sampled form without retiming the morph.
                if last_position.get(i) == tick:
                    position_forms.setdefault(f"{tick}/{i}", u[6][-1][1] if u[6] else u[2])
                u[6].append((tick, clean(e["m_unitTypeName"])))
                continue
            killer = e.get("m_killerPlayerId")
            credited = (
                killer and killer > 0 and killer != u[0]
                if scenario
                else killer == 3 - u[0]
            )
            if kind == "SUnitDiedEvent" and credited:
                direct.append(
                    (
                        tick,
                        "kill",
                        killer,
                        tag(e, "m_killerUnit"),
                        i,
                        e["m_x"],
                        e["m_y"],
                        None,
                    )
                )
            # End attribution on ownership change as well as death.
            u[5] = tick
            del active[e["m_unitTagIndex"]]
    # Two-player selection and opponent rules cannot identify teams or scripts.
    for event in () if scenario else targeted(commands, users):
        t, _, pid, source, target, *_ = event
        if all(
            i in units
            and units[i][0] == p
            and units[i][1] <= t
            and (units[i][5] is None or t < units[i][5])
            for i, p in [(source, pid), (target, 3 - pid)]
        ):
            direct.append(event)
    return {
        "units": units,
        "positions": positions,
        **({"position_forms": position_forms} if position_forms else {}),
        "events": sorted(direct, key=lambda e: e[0]),
    }


def write_index(task):
    key, path, folder = task
    try:
        with _streams(path) as (archive, header, protocol):
            data = extract(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                ),
                protocol.decode_replay_game_events(
                    archive.read_file("replay.game.events")
                ),
            )
            data["orders"] = True
    except Exception as exc:  # Older decoders raise several unrelated errors.
        if (
            not isinstance(exc, (ReplayCueError, TypeError))
            and type(exc).__module__ != "s2protocol.decoders"
        ):
            raise
        # Tracker messages are self-describing. Never guess the bit-packed
        # command schema on a build with no installed protocol.
        from pro import _replay_tools

        tools = _replay_tools()
        archive = tools.StdlibMPQArchive(str(path))
        protocol = tools.StdlibS2Protocol
        header = protocol.decode_replay_header(
            archive.header["user_data_header"]["content"]
        )
        data = extract(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            (),
        )
        data["orders"] = False
        data["order_error"] = f"{type(exc).__name__} {str(exc)[:120]}"
    data["build"] = header["m_version"]["m_baseBuild"]
    save(folder / (key + ".json"), json.dumps(data, separators=(",", ":")))
    return key


def index_games(folder, paths, workers):
    folder.mkdir(exist_ok=True, parents=True)
    tasks = [
        (key, path, folder)
        for key, path in paths.items()
        if not (folder / (key + ".json")).exists()
    ]
    with ProcessPoolExecutor(workers) as pool:
        for n, _ in enumerate(pool.map(write_index, tasks), 1):
            if n % 25 == 0 or n == len(tasks):
                print(n, "of", len(tasks), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--workers", type=int, default=3)
    parser.add_argument("--since", type=int, default=2025)
    parser.add_argument(
        "--ladder", type=Path, help="folder of numbered AI Arena replays"
    )
    args = parser.parse_args()
    if args.ladder:
        if not args.ladder.is_dir():
            parser.error("ladder replay folder not found")
        paths = {
            hashlib.sha256(f.read_bytes()).hexdigest(): f.resolve()
            for f in args.ladder.glob("*.SC2Replay")
            if f.stem.isdigit()
        }
        index_games(args.out / "local", paths, args.workers)
        save(
            args.out / "ownpaths.json",
            json.dumps({k: str(v) for k, v in paths.items()}),
        )
        return
    dates = {
        r["key"]: r["year"]
        for r in json.loads((args.play / "players.json").read_text())["rows"]
        if r["year"] >= args.since
    }
    paths = sources(args.play)
    missing = dates.keys() - paths.keys()
    if missing:
        print(len(missing), "missing replay files")
    index_games(
        args.out,
        {k: paths[k] for k in sorted(dates, key=dates.get, reverse=True) if k in paths},
        args.workers,
    )


if __name__ == "__main__":
    main()
