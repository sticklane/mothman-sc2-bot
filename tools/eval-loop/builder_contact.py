"""Track an attacked expansion builder on a checked native drill recording."""

from math import dist
from pathlib import Path

from clips import _streams
from worker_contact import BUILD_HALL, GATHER, MELEE_DISTANCE

HALL_NAMES = {18: "CommandCenter", 59: "Nexus", 86: "Hatchery"}
BUILDERS = {18: 45, 59: 84, 86: 104}
SCV = 45
SMART = 1
DEPARTURE_ABILITIES = {16, 3794} | GATHER
WORK_DISTANCE = 3.0  # Center-distance proxy around the hall footprint.
STALL_LOOPS = 16


def _tracker(path, wire_tags):
    # Player observations carry an additional high word. The tracker tag
    # combines the 14-bit index and 18-bit recycle count in the low word.
    by_tracker = {tag & 0xFFFFFFFF: tag for tag in wire_tags}
    events = {tag: {} for tag in wire_tags}
    with _streams(Path(path)) as (archive, _, protocol):
        for event in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            if "m_unitTagIndex" not in event:
                continue
            tracker_tag = protocol.unit_tag(
                event["m_unitTagIndex"], event["m_unitTagRecycle"]
            )
            if tracker_tag in by_tracker:
                events[by_tracker[tracker_tag]][event["_event"].rsplit(".", 1)[-1]] = (
                    event["_gameloop"]
                )
    return events


def _by_tag(frame):
    return {u[0]: u for u in frame.get("units", ()) if not u[1] and u[5] > 0}


def _first_at(frames, actor, target, after, *, near=None):
    for frame in frames:
        if frame["tick"] <= after:
            continue
        units = _by_tag(frame)
        worker = units.get(actor)
        if (
            worker
            and worker[7] == target
            and (near is None or dist(worker[3:5], near) <= WORK_DISTANCE)
        ):
            return frame["tick"]
    return None


def _resume_orders(frames, hall, xy, start, end, hp):
    frames = [f for f in frames if start <= f["tick"] <= end]
    results = []
    for frame in frames:
        tick = frame["tick"]
        if not start <= tick < end:
            continue
        units = _by_tag(frame)
        for cmd in frame["commands"]:
            if cmd["code"] != 1 or cmd["ability"] != SMART or cmd.get("target") != hall:
                continue
            for tag in cmd["tags"]:
                if tag not in units or units[tag][2] != SCV:
                    continue
                stop = next(
                    (
                        f["tick"]
                        for f in frames
                        if f["tick"] > tick
                        and any(
                            c["code"] == 1
                            and not c.get("queue", False)
                            and tag in c["tags"]
                            for c in f["commands"]
                        )
                    ),
                    end,
                )
                window = [f for f in frames if tick < f["tick"] <= stop]
                observed = _first_at(window, tag, hall, tick)
                close = _first_at(window, tag, hall, tick, near=xy)
                work = None
                if close is not None:
                    # Smart followed by a live SCV at the hall and an HP
                    # rise is consistent with work. HP is not build progress.
                    for sample in window:
                        t = sample["tick"]
                        if (
                            close <= t < stop
                            and t in hp
                            and t + 4 in hp
                            and hp[t + 4] > hp[t]
                        ):
                            worker = _by_tag(sample).get(tag)
                            if (
                                worker
                                and worker[7] == hall
                                and dist(worker[3:5], xy) <= WORK_DISTANCE
                            ):
                                work = t + 4
                                break
                results.append(
                    {
                        "tick": tick,
                        "worker_tag": tag,
                        "queued": cmd.get("queue", False),
                        "first_target_observed": observed,
                        "first_near_site": close,
                        "first_work_hp_proxy": work,
                    }
                )
    return results


def builder_outcome(host, game, frames, contact):
    """Trace one accepted worker build order associated with first contact.

    Uses the checked replay's exact tracker tags and sampled worker positions.
    Departure and safety describe positions, not intent or future safety. The
    study has hall HP plus shield but no universal build-progress field.
    """
    hit = contact.get("first_hit") or {}
    site = hit.get("site") or {}
    build_tick = site.get("victim_build_order")
    if build_tick is None:
        return None
    tag, hall, tick = hit["worker_tag"], site["hall_tag"], hit["tick"]
    end = host["end_tick"]
    frames = list(frames)
    if (
        not frames
        or game["end"] != end
        or frames[-1]["tick"] != end
        or not build_tick < tick <= end
    ):
        raise ValueError("builder contact lies outside the checked replay or study")
    order_frame = next((f for f in frames if f["tick"] == build_tick), None)
    hit_frame = next((f for f in frames if f["tick"] == tick), None)
    worker = _by_tag(hit_frame or {}).get(tag)
    foundation = _by_tag(hit_frame or {}).get(hall)
    if not worker or not foundation or BUILDERS.get(foundation[2]) != worker[2]:
        raise ValueError("missing matching builder and foundation at contact")
    kind = foundation[2]
    xy = foundation[3:5]
    accepted = [
        c
        for c in (order_frame or {}).get("commands", ())
        if c["code"] == 1
        and BUILD_HALL.get(c["ability"]) == kind
        and tag in c["tags"]
        and c.get("point")
        and dist(c["point"], xy) < 0.5
    ]
    if len(accepted) != 1 or tag not in _by_tag(order_frame or {}):
        raise ValueError("missing or ambiguous accepted build order for victim")

    actor = contact.get("actor_tag")
    events = _tracker(host["replay_path"], {tag, hall} | ({actor} if actor else set()))
    born = events[hall].get("SUnitInitEvent")
    done = events[hall].get("SUnitDoneEvent")
    lost = events[hall].get("SUnitDiedEvent")
    tracker_index = (hall & 0xFFFFFFFF) >> 18
    if (
        born is None
        or not build_tick <= born <= tick
        or not any(
            (r[0], r[1], r[2], r[5], r[6], r[7])
            == (born, host["player_id"], HALL_NAMES[kind], done, lost, tracker_index)
            and dist(r[3:5], xy) <= 1.5
            for r in game["buildings"]
        )
    ):
        raise ValueError("study foundation does not match the checked replay")

    if done is not None and done <= tick:
        return None  # This was a historical build order, not an active foundation.
    death = events[tag].get("SUnitDiedEvent")
    drone_death = events.get(actor, {}).get("SUnitDiedEvent")
    hp = {}
    builder_min_hp = worker[5]
    departed = clear = departure_order = None
    samples = [frame for frame in frames if tick <= frame["tick"] <= end]
    for frame in samples:
        t = frame["tick"]
        units = _by_tag(frame)
        if hall in units:
            hp[t] = units[hall][5]
        if tag not in units:
            continue
        u = units[tag]
        builder_min_hp = min(builder_min_hp, u[5])
        if departed is None and dist(u[3:5], xy) >= max(
            WORK_DISTANCE, dist(worker[3:5], xy) + 1
        ):
            departed = {"tick": t, "xy": list(u[3:5]), "hp": u[5]}
        if departure_order is None and departed is None:
            cmd = next(
                (
                    c
                    for c in frame["commands"]
                    if c["code"] == 1
                    and tag in c["tags"]
                    and c["ability"] in DEPARTURE_ABILITIES
                ),
                None,
            )
            if cmd:
                departure_order = {
                    "tick": t,
                    "ability": cmd["ability"],
                    "target": cmd.get("target"),
                    "point": cmd.get("point"),
                }
        if departed and clear is None:
            for drone in frame["units"]:
                if (
                    drone[0] == actor
                    and drone[1]
                    and dict(frame.get("enemy_cells", ())).get(actor) not in (0, 1)
                    and dist(u[3:5], drone[3:5]) > MELEE_DISTANCE
                ):
                    clear = {"tick": t, "drone_distance": dist(u[3:5], drone[3:5])}
                    break
    unit = _by_tag(frames[-1]).get(tag)
    builder_status = (
        "dead" if death is not None else "observed_alive" if unit else "unobserved"
    )
    tail = [value for t, value in hp.items() if end - STALL_LOOPS <= t <= end]
    flat_tail = len(tail) == STALL_LOOPS // 4 + 1 and max(tail) - min(tail) < 1e-6
    if lost is not None:
        status = "lost"
    elif done is not None:
        status = "completed"
    elif kind == 18 and flat_tail and (death is not None or departed):
        status = "interrupted_hp_proxy"
    else:
        status = "unfinished_at_horizon"
    return {
        "hit_tick": tick,
        "observed_until": end,
        "loops_after_hit": end - tick,
        "build_order": {
            "tick": build_tick,
            "ability": accepted[0]["ability"],
            "worker_tag": tag,
            "point": list(accepted[0]["point"]),
        },
        "foundation": {
            "tag": hall,
            "kind": HALL_NAMES[kind],
            "start_tick": born,
            "done_tick": done,
            "lost_tick": lost,
            "status": status,
            "hp_at_hit": hp[tick],
            "hp_at_end": hp.get(end),
            "flat_hp_tail": flat_tail,
        },
        "builder": {
            "tag": tag,
            "status": builder_status,
            "death_tick": death,
            "min_observed_hp": builder_min_hp,
            "hp_at_end": unit[5] if unit else None,
            "first_departure": departed,
            "first_move_or_gather_before_departure": departure_order,
            "first_outside_visible_drone_melee": clear,
        },
        "drone_death_tick": drone_death,
        "resume_orders": _resume_orders(
            samples, hall, xy, tick, min(end, done or end, lost or end), hp
        )
        if kind == 18
        else [],
    }
