"""Compare point orders on identical observations and follow the recorded units."""

import hashlib
import math
from bisect import bisect_left, bisect_right
from collections import defaultdict
from pathlib import Path


def _by_actor(commands, ability):
    result = defaultdict(list)
    for cmd in commands:
        if cmd["ability"] == ability and not cmd["target"]:
            result[tuple(sorted(cmd["units"]))].append(cmd)
    return result


def area_orders(game, left, right, sent, observe, ability, radius, horizon):
    """Compare same-tick casts. Changed timings and duplicate requests stay explicit."""
    if ability <= 0 or not math.isfinite(radius) or radius <= 0 or horizon <= 0:
        raise ValueError("need a positive ability, radius and observation horizon")
    ticks = game["ticks"]
    labels = ("baseline", "candidate", "recorded")

    def sample(tick, points):
        if tick is None:
            return {}
        raw = observe(game, tick).observation.raw_data
        result = {}
        for unit in raw.units:
            if unit.alliance not in (1, 4) or unit.display_type != 1:
                continue
            pos = [unit.pos.x, unit.pos.y]
            result[unit.tag] = {
                "type": unit.unit_type,
                "alliance": unit.alliance,
                "xy": pos,
                "hp": unit.health,
                "shields": unit.shield,
                "overlap": {
                    name: math.dist(pos, point) <= radius + unit.radius
                    if point
                    else None
                    for name, point in points.items()
                },
            }
        return result

    for i, (tick, before, after) in enumerate(zip(ticks, left, right, strict=True)):
        if tick < game["start"]:
            continue
        groups = [
            _by_actor(commands, ability)
            for commands in (before, after, sent.get(str(tick), []))
        ]
        for actors in sorted(set().union(*groups)):
            batches = [g.get(actors, []) for g in groups]
            row = {"loop": tick, "actors": actors, "ability": ability, "radius": radius}
            if any(len(b) > 1 for b in batches):
                yield dict(
                    row, ambiguous=True, counts=dict(zip(labels, map(len, batches)))
                )
                continue
            points = {
                name: [cmds[0]["x"], cmds[0]["y"]] if cmds else None
                for name, cmds in zip(labels, batches)
            }
            recorded = batches[2][0] if batches[2] else None
            prev = bisect_right(ticks, tick - horizon) - 1
            previous = (
                ticks[prev] if prev >= 0 and ticks[prev] >= game["start"] else None
            )
            next_tick = ticks[i + 1] if i + 1 < len(ticks) else None
            stop = bisect_left(ticks, tick + horizon)
            end = ticks[stop] if stop < len(ticks) else None
            prior, start, following, final = [
                sample(t, points) for t in (previous, tick, next_tick, end)
            ]
            tags = sorted(
                {
                    tag
                    for frame in (start, following)
                    for tag, u in frame.items()
                    if any(u["overlap"].values())
                }
            )
            requests = defaultdict(list)
            for t in ticks[i:stop]:
                for cmd in sent.get(str(t), []):
                    for tag in cmd["units"]:
                        if tag in start or tag in following:
                            requests[tag].append([t, cmd["ability"], cmd.get("result")])
            yield dict(
                row,
                points=points,
                recorded_result=recorded.get("result") if recorded else None,
                previous_loop=previous,
                next_loop=next_tick,
                end_loop=end,
                orders_through=ticks[stop - 1],
                units=[
                    {
                        "tag": tag,
                        "before": prior.get(tag),
                        "start": start.get(tag),
                        "next": following.get(tag),
                        "end": final.get(tag),
                        "orders": requests[tag],
                    }
                    for tag in tags
                ],
            )


def tracker_events(events, unit_tag, tags, start, stop, side):
    """Keep Archon starts and completions separate from parent tag removals."""
    tracked = {tag & 0xFFFFFFFF: tag for tag in tags}
    archons = set()
    for e in events:
        tick = e["_gameloop"]
        if not start <= tick <= stop or "m_unitTagIndex" not in e:
            continue
        key = unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
        kind = e["_event"].split(".")[-1]
        if (
            kind == "SUnitInitEvent"
            and e["m_controlPlayerId"] == side
            and e["m_unitTypeName"] == b"Archon"
        ):
            archons.add(key)
        if key not in tracked and key not in archons:
            continue
        if kind not in {
            "SUnitInitEvent",
            "SUnitDoneEvent",
            "SUnitDiedEvent",
            "SUnitTypeChangeEvent",
            "SUnitOwnerChangeEvent",
        }:
            continue
        yield {
            "loop": tick,
            "event": kind,
            "tracker_tag": key,
            "unit": tracked.get(key),
            "archon": key in archons,
            "killer_player": e.get("m_killerPlayerId"),
            "xy": [e["m_x"], e["m_y"]] if "m_x" in e else None,
        }


def attach_tracker(game, rows):
    """Only join a sibling replay verified against the capture's replay hash."""
    from clips import ReplayCueError, _streams

    folder = Path(game["path"])
    name, sep, _ = folder.parent.name.partition(".inputs-")
    replay = folder.parent.parent / (name + ".SC2Replay")
    if not rows or not sep or not replay.is_file():
        return None
    digest = hashlib.sha256(replay.read_bytes()).hexdigest()
    if folder.name != f"{digest}-{game['side']}":
        raise ValueError("replay does not match the player capture")
    all_tags = {u["tag"] for row in rows for u in row.get("units", [])}
    try:
        with _streams(replay) as (archive, _, protocol):
            events = archive.read_file("replay.tracker.events")
            if not events:
                return None
            timeline = list(
                tracker_events(
                    protocol.decode_replay_tracker_events(events),
                    protocol.unit_tag,
                    all_tags,
                    game["start"],
                    game["ticks"][-1],
                    game["side"],
                )
            )
    except ReplayCueError:
        return None
    for row in rows:
        if row.get("ambiguous"):
            continue
        tags = {u["tag"] for u in row["units"]}
        end = row["end_loop"] or game["ticks"][-1]
        row["tracker"] = [
            e
            for e in timeline
            if row["loop"] <= e["loop"] <= end and (e["unit"] in tags or e["archon"])
        ]
    return digest
