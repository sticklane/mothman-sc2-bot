"""Isolate partial replays and scripted scenarios from two-player comparisons."""

import gzip
import json
from collections import Counter
from pathlib import Path

from clips import _protocol
from drill_comparison import RADIUS
from interactions import windows
from pair_events import COMMAND, expand_commands, extract
from pro import _replay_tools


def write_compressed(dest, payload):
    tmp = dest.with_suffix(".part")
    tmp.write_bytes(
        gzip.compress(
            json.dumps(payload, separators=(",", ":")).encode(), compresslevel=2
        )
    )
    tmp.replace(dest)


def recover_partial(work, key, path, info):
    """Save controller evidence separately. No matchup, opponent or pro labels."""
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    tracker = archive.read_file("replay.tracker.events")
    header = tools.StdlibS2Protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    if not tracker:
        return "inputs", inputs(work, key, path, archive, header)
    players = getattr(info, "players", None)
    events = tools.StdlibS2Protocol.decode_replay_tracker_events(tracker)
    data = extract(events, (), scenario=True)
    if not data["units"]:
        raise ValueError("No usable tracker data")
    counts = Counter(tracker_only=1)
    interactions = []
    for row in windows(data, RADIUS, scenario=True):
        kind = row["kind"]
        counts[kind] += 1
        if kind == "near":
            delta = row["range"]
            if not delta or delta[1] == delta[2]:
                continue
            counts["movement_events"] += 1
        if kind == "kill" and row["separation"]:
            counts["kills_with_prior_positions"] += 1
        if kind != "product":
            row["target_controller"] = data["units"][row["tags"][1]][0]
        interactions.append(row)
    payload = {
        "sha": key,
        "map": getattr(info, "title", None),
        "players": players,
        "build": header["m_version"]["m_baseBuild"],
        "index": data,
        "interactions": interactions,
        "counts": counts,
    }
    write_compressed(work / "scenarios" / (key + ".json.gz"), payload)
    return ("solo" if players == 1 else "custom"), counts


def command_evidence(events):
    """Preserve recorded targets, without guessing the actor, opponent or outcome."""
    counts = Counter()
    orders = []
    for e in expand_commands(events):
        if e["_event"].endswith(".SCameraUpdateEvent"):
            counts["camera_updates"] += 1
        if e["_event"].endswith(".SGameUserLeaveEvent"):
            counts["leaves"] += 1
        if e["_event"] != COMMAND:
            continue
        data = e.get("m_data") or {}
        update = bool(e.get("_target_update"))
        counts["updates" if update else "commands"] += 1
        if "TargetUnit" in data:
            counts["unit_updates" if update else "unit_commands"] += 1
        orders.append(
            {
                "loop": e["_gameloop"],
                "user": (e.get("_userid") or {}).get("m_userId"),
                "ability": e.get("m_abil"),
                "unit": data.get("TargetUnit"),
                "point": data.get("TargetPoint"),
                "update": update,
            }
        )
    return orders, counts


def legacy_orders(path):
    """Use the old player-slot decoder only when the protocol lacks a schema."""
    from sc2reader import load_replay
    from sc2reader.events.game import CommandEvent

    replay = load_replay(str(path), load_level=4, engine=None, do_tracker_events=False)
    counts = Counter()
    orders = []
    for event in replay.game_events:
        if event.name == "CameraEvent":
            counts["camera_updates"] += 1
        if not isinstance(event, CommandEvent):
            continue
        update = event.name.startswith("UpdateTarget")
        counts["updates" if update else "commands"] += 1
        if event.ability_type == "TargetUnit":
            counts["unit_updates" if update else "unit_commands"] += 1
        orders.append(
            {
                "loop": event.frame,
                "slot": event.pid,
                "ability": event.ability_id if event.has_ability else None,
                "kind": event.ability_type,
                "data": event.ability_type_data,
                "update": update,
            }
        )
    return replay.base_build, replay.frames, orders, counts


def inputs(work, key, path, archive, header):
    import s2protocol

    build = header["m_version"]["m_baseBuild"]
    end = header["m_elapsedGameLoops"]
    schema = Path(s2protocol.__file__).parent / "versions" / f"protocol{build:05d}.py"
    if schema.is_file() and _protocol(schema).replay_userid_typeid is not None:
        stream = archive.read_file("replay.game.events")
        if not stream:
            raise ValueError("missing tracker and commands")
        orders, counts = command_evidence(
            _protocol(schema).decode_replay_game_events(stream)
        )
        decoder = "s2protocol"
    else:
        version, frames, orders, counts = legacy_orders(path)
        if (version, frames) != (build, end):
            raise ValueError("legacy replay header mismatch")
        decoder = "sc2reader"
    if not orders:
        if not counts["leaves"]:
            raise ValueError("missing tracker and no recorded commands")
        counts["no_orders"] += 1
    write_compressed(
        work / "scenarios" / (key + ".json.gz"),
        {
            "sha": key,
            "build": build,
            "end": end,
            "decoder": decoder,
            "orders": orders,
            "counts": counts,
        },
    )
    return counts
