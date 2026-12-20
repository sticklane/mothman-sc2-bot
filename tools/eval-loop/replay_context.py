"""Read player reports and attributable commands for a replay, preserving build IDs."""

from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from archive_review import read
from archive_scenarios import write_compressed
from clips import ReplayCueError, _streams
from pair_events import COMMAND, expand_commands, record_player
from replay_archive import digest


def stats(event):
    fields = event["m_stats"]

    def value(key):
        return fields["m_scoreValue" + key]

    return {
        "loop": event["_gameloop"],
        "supply": value("FoodUsed") / 4096,
        "workers": value("WorkersActiveCount"),
        "army_minerals": value("MineralsUsedCurrentArmy"),
        "army_gas": value("VespeneUsedCurrentArmy"),
        "minerals": value("MineralsCurrent"),
        "gas": value("VespeneCurrent"),
        "mineral_rate": value("MineralsCollectionRate"),
        "gas_rate": value("VespeneCollectionRate"),
    }


def commands(events, users):
    """Keep explicit selections until an ambiguous update or group operation.

    A unit destination identifies the target even with unknown issuing units.
    No command proves that the unit completed the action.
    """
    selected = {}
    for e in expand_commands(events):
        side = users.get((e.get("_userid") or {}).get("m_userId"))
        if not side:
            continue
        kind = e["_event"].rsplit(".", 1)[-1]
        if kind == "SSelectionDeltaEvent" and e["m_controlGroupId"] == 10:
            delta = e["m_delta"]
            mask = delta["m_removeMask"]
            tags = set(delta["m_addUnitTags"])
            if mask == {"ZeroIndices": []}:
                selected[side] = tags
            elif side in selected and mask == {"None": None}:
                selected[side].update(tags)
            else:
                selected.pop(side, None)
        elif kind in ("SControlGroupUpdateEvent", "SCommandManagerResetEvent"):
            selected.pop(side, None)
        elif e["_event"] == COMMAND:
            dest = e["m_data"]
            target = dest.get("TargetUnit", {})
            point = dest.get("TargetPoint", target.get("m_snapshotPoint"))
            if not selected.get(side) and not target:
                continue
            ab = e.get("m_abil")
            yield {
                "loop": e["_gameloop"],
                "side": side,
                "selected": sorted(selected.get(side, ())),
                "target": target.get("m_tag"),
                "point": [point[k] / 4096 for k in "xy"] if point else None,
                "ability": [ab["m_abilLink"], ab["m_abilCmdIndex"]] if ab else "Smart",
                "update": bool(e.get("_target_update")),
            }


def _decode(path):
    users = {}
    reports = {"1": [], "2": []}
    with _streams(path) as (mpq, header, protocol):
        tracker = mpq.read_file("replay.tracker.events")
        for e in protocol.decode_replay_tracker_events(tracker):
            if e["_event"].endswith(".SPlayerSetupEvent"):
                record_player(users, e)
            if e["_event"].endswith(".SPlayerStatsEvent") and e["m_playerId"] in (1, 2):
                reports[str(e["m_playerId"])].append(stats(e))
        events = mpq.read_file("replay.game.events")
        return {
            "build": header["m_version"]["m_baseBuild"],
            "end": header["m_elapsedGameLoops"],
            "states": reports,
            "orders": list(commands(protocol.decode_replay_game_events(events), users)),
        }


def decode(path):
    try:
        return _decode(path)
    except ReplayCueError:
        # Tracker messages describe their own fields. Do not assume that
        # commands on an unsupported patch use an earlier wire format.
        from pro import _replay_tools

        tools = _replay_tools()
        archive = tools.StdlibMPQArchive(str(path))
        protocol = tools.StdlibS2Protocol
        header = protocol.decode_replay_header(
            archive.header["user_data_header"]["content"]
        )
        reports = {"1": [], "2": []}
        for e in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            if e["_event"].endswith(".SPlayerStatsEvent") and e["m_playerId"] in (1, 2):
                reports[str(e["m_playerId"])].append(stats(e))
        return {
            "build": header["m_version"]["m_baseBuild"],
            "end": header["m_elapsedGameLoops"],
            "states": reports,
            "orders": None,
        }


def index(task):
    key, path, dest = task
    file = dest / (key + ".json.gz")
    if file.is_file() and read(file).get("sha") == key:
        return key
    if digest(path) != key:
        raise ValueError(f"replay changed {path}")
    write_compressed(file, dict(decode(path), sha=key))
    return key


def prepare(work, out, keys, jobs):
    import sqlite3

    with sqlite3.connect(f"file:{work}/archive.sqlite?mode=ro", uri=True) as db:
        sources = {}
        for key, path in db.execute("select sha,path from files"):
            if key in keys and key not in sources and Path(path).is_file():
                sources[key] = Path(path)
    missing = keys - sources.keys()
    if missing:
        raise FileNotFoundError(min(missing))
    out.mkdir(exist_ok=True, parents=True)
    with ProcessPoolExecutor(jobs) as pool:
        return set(pool.map(index, [(k, v, out) for k, v in sources.items()]))
