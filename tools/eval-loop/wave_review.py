"""Link opening attack and defense orders to player sightings and replay casualties."""

import math
from collections import Counter
from statistics import mean

from defender_timing import LIVE_TAG_MASK
from friendly_fire import Tracker
from loss_sources import BUILDINGS
from opening_resilience import mining
from pair_events import tag as tracker_tag
from play_review import FLYING_HALLS, HALLS, parse
from raid_defense_review import rate_samples
from recovery_composition import ARMY_TYPES, UnitTypeId

WORKER = {"Zerg": "Drone", "Protoss": "Probe", "Terran": "SCV"}
WORKER_IDS = {race: UnitTypeId[name.upper()].value for race, name in WORKER.items()}
HALL_IDS = {UnitTypeId[name.upper()].value for name in HALLS - FLYING_HALLS}
BUILDING_IDS = {
    UnitTypeId[name.upper()].value
    for name in BUILDINGS
    if name.upper() in UnitTypeId.__members__
}
HOME_RADIUS = 14.5  # matchplay operations.rs
MINERAL_RADIUS = 11.5  # mothman perception.rs
MELEE_PROXIMITY = 2.0  # positional band, matchplay operations.rs MELEE_RANGE
ARMY = 2
ATTACK = {23, 3674}
MOVE = {16, 3794}


def replay_evidence(path):
    """Share the tracker stream with the opening and casualty checks."""
    tracker = Tracker()
    minerals = []
    stats = []
    deaths = []
    foundations = {}

    def observe(event):
        tick = event["_gameloop"]
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent":
            stats.append(event)
        elif tick == 0 and b"MineralField" in (event.get("m_unitTypeName") or b""):
            minerals.append([event["m_x"] + 0.5, event["m_y"] + 0.5])
        tracker.observe(event)
        tag = tracker_tag(event)
        if kind == "SUnitInitEvent":
            owner, name = tracker.live.get(
                (event["m_unitTagIndex"], event["m_unitTagRecycle"]), (None, None)
            )
            if owner in (1, 2) and name in BUILDINGS:
                foundations[tag] = {
                    "side": owner,
                    "kind": name,
                    "started": tick,
                    "completed": None,
                    "removed": None,
                }
        elif tag in foundations:
            if kind == "SUnitDoneEvent":
                foundations[tag]["completed"] = tick
            elif kind == "SUnitDiedEvent":
                foundations[tag]["removed"] = tick
        if kind != "SUnitDiedEvent":
            return
        raw = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        owner, name = tracker.dead.get(raw, (None, None))
        if owner not in (1, 2) or not name:
            return
        killer = event.get("m_killerPlayerId")
        if killer != 3 - owner:
            return
        source = event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle")
        source_unit = tracker.live.get(source) or tracker.dead.get(source)
        deaths.append(
            {
                "loop": tick,
                "side": owner,
                "kind": name,
                "tag": tracker_tag(event),
                "killer_side": killer,
                "killer_kind": source_unit[1]
                if source_unit and source_unit[0] == killer
                else None,
                "killer_tag": (
                    tracker_tag(event, "m_killerUnit")
                    if source_unit and source_unit[0] == killer
                    else None
                ),
                "point": [event.get("m_x"), event.get("m_y")],
            }
        )

    game = parse(path, on_tracker_event=observe)
    game.update(
        minerals=minerals,
        foundations=foundations,
        worker_deaths=[d for d in deaths if d["kind"] in WORKER.values()],
        unit_deaths=deaths,
        income_rates={side: rate_samples(stats, side) for side in (1, 2)},
    )
    return game


def own_units(frame):
    return {u[0]: u for u in frame.get("units") or [] if not u[1] and u[5] > 0}


def departure(frames, enemy_start, first_contact, wave, cutoff):
    """Per-tag first accepted route and last order before contact."""
    stop = wave["tick"] if wave is not None else cutoff
    sent = {}
    latest = {}
    for frame in frames:
        tick = frame["tick"]
        if tick >= stop:
            break
        units = own_units(frame)
        for command in frame["commands"]:
            if command["code"] != 1:
                continue
            point = command.get("point")
            toward_start = (
                command.get("source") == ARMY
                and command.get("ability") in ATTACK
                and point is not None
                and math.dist(point, enemy_start) <= HOME_RADIUS
            )
            for tag in command["tags"]:
                unit = units.get(tag)
                if unit is None:
                    continue
                if toward_start and unit[2] in ARMY_TYPES:
                    sent.setdefault(
                        tag,
                        {
                            "tag": tag,
                            "kind": unit[2],
                            "loop": tick,
                            "from": unit[3:5],
                            "target": point,
                            "before_first_enemy_sight": (
                                first_contact is None or tick < first_contact
                            ),
                        },
                    )
                if not command.get("queue"):
                    latest[tag] = toward_start
    at_sight = own_units(wave) if wave is not None else {}
    for tag, order in sent.items():
        unit = at_sight.get(tag)
        order["at_wave_sight"] = unit[3:5] if unit else None
        order["last_order_toward_start_at_wave_sight"] = (
            latest.get(tag) if unit else None
        )
    return list(sent.values())


def mineral_lines(frame, minerals, home, outbound):
    if frame is None or frame.get("units") is None or not minerals:
        return None
    units = own_units(frame).values()
    defenders = [u for u in units if u[2] in ARMY_TYPES]
    halls = [u for u in units if u[2] in HALL_IDS]
    lines = []
    for hall in sorted(halls, key=lambda u: (math.dist(u[3:5], home), u[0])):
        point = hall[3:5]
        patches = [
            p
            for p in minerals
            if math.dist(p, point) <= MINERAL_RADIUS
            and min(halls, key=lambda h: (math.dist(p, h[3:5]), h[0]))[0] == hall[0]
        ]
        if not patches:
            continue
        center = [mean(axis) for axis in zip(*patches)]
        lines.append(
            {
                "hall_tag": hall[0],
                "hall": point,
                "site": "main" if point == home else "expansion",
                "mineral_center": center,
                "mineral_patches": len(patches),
                # The operation's local radius is a positional proxy for support.
                # Record distances and current orders so overlap and departures
                # remain visible without inferring a route through walls or ramps.
                "local_defenders": [
                    {
                        "tag": u[0],
                        "kind": u[2],
                        "point": u[3:5],
                        "distance_to_minerals": math.dist(u[3:5], center),
                        "ordered_toward_enemy_start": u[0] in outbound,
                    }
                    for u in defenders
                    if math.dist(u[3:5], point) <= HOME_RADIUS
                ],
            }
        )
    return lines


def economic_outcome(side, game, wave_tick, cutoff, wave_tags):
    player = side["player_id"]
    deaths = game.get("worker_deaths")
    workers = WORKER_IDS[side["race"]]
    live = {
        f["tick"]: [tag for tag, u in own_units(f).items() if u[2] == workers]
        for f in side["study"]["frames"]
        if f["tick"] in (wave_tick, cutoff) and f.get("units") is not None
    }
    halls = [
        {
            "kind": kind,
            "site": "main" if started == 0 else "expansion",
            "point": [x, y],
            "started": started,
            "finished": done if done is not None and done <= cutoff else None,
            "removed": lost if lost is not None and lost <= cutoff else None,
        }
        for started, owner, kind, x, y, done, lost, *_ in game["buildings"]
        if owner == player and kind in HALLS and started <= cutoff
    ]
    collected = mining([side], cutoff)
    losses = (
        [
            {
                **row,
                "killed_by_first_wave": (
                    row["killer_tag"] in wave_tags
                    if row["killer_tag"] is not None
                    else None
                ),
            }
            for row in deaths
            if row["side"] == player and wave_tick <= row["loop"] <= cutoff
        ]
        if wave_tick is not None and deaths is not None
        else None
    )
    rates = game.get("income_rates", {}).get(player)
    return {
        "workers_at_wave_sight": live.get(wave_tick),
        "workers_at_cutoff": live.get(cutoff),
        "worker_deaths_since_wave_sight": losses,
        "collected_minerals": collected["minerals"]["collected"][0],
        "collected_vespene": collected["vespene"]["collected"][0],
        "income_rates_since_wave_sight": (
            [r for r in rates if wave_tick <= r["tick"] <= cutoff]
            if rates is not None and wave_tick is not None
            else None
        ),
        "town_halls": halls,
    }


def wave_routes(attempt, cutoff):
    evidence, report, _, tags = attempt
    launch = evidence["launch"]
    if not tags or launch["tick"] > cutoff:
        return None
    home = evidence["starts"]["host"]["home"]
    defender = {f["tick"]: f for f in report["guest"]["study"]["frames"]}
    arrivals, returns, return_ordered, observed_back = {}, [], set(), {}
    for frame in report["host"]["study"]["frames"]:
        tick = frame["tick"]
        if not launch["tick"] <= tick <= cutoff:
            continue
        own = own_units(frame)
        wave = {t: own[t] for t in tags & own.keys()}
        already_home = {
            t for t, u in wave.items() if math.dist(u[3:5], home) <= HOME_RADIUS
        }
        for tag in sorted(already_home & return_ordered):
            observed_back.setdefault(tag, tick)
        halls = {
            t: u[3:5]
            for t, u in own_units(defender.get(tick, {})).items()
            if u[2] in HALL_IDS
        }
        at_defender_halls = {}
        for tag, unit in wave.items():
            local = [
                t
                for t, point in halls.items()
                if math.dist(point, unit[3:5]) <= HOME_RADIUS
            ]
            if local:
                at_defender_halls[tag] = local
                arrivals.setdefault(tag, {"loop": tick, "hall_tags": local})
        if tick in (launch["tick"], cutoff):
            continue
        visible = {t for t, status in frame.get("enemy_cells", []) if status == 2}
        enemies = {
            u[0]: u for u in frame.get("units") or [] if u[1] and u[0] in visible
        }
        for command in frame["commands"]:
            if (
                command["code"] != 1
                or command.get("queue")
                or command.get("ability") not in ATTACK | MOVE
            ):
                continue
            target = own.get(command.get("target")) or enemies.get(
                command.get("target")
            )
            point = command.get("point") or (target[3:5] if target else None)
            if point is None or math.dist(point, home) > HOME_RADIUS:
                continue
            actors = set(command["tags"]) & wave.keys()
            new = actors - already_home - return_ordered
            if not new:
                continue
            return_ordered.update(new)
            returns.append(
                {
                    "loop": tick,
                    "ability": command["ability"],
                    "target": point,
                    "target_tag": command.get("target"),
                    "new_return_tags": sorted(new),
                    "ordered_wave_tags_already_home": sorted(actors & already_home),
                    "wave_tags_already_home": sorted(already_home),
                    "wave_tags_at_defender_halls": sorted(at_defender_halls),
                    "visible_defender_units": [
                        {
                            "tag": t,
                            "kind": u[2],
                            "point": u[3:5],
                            "distance_to_host_start": math.dist(home, u[3:5]),
                        }
                        for t, u in enemies.items()
                    ],
                }
            )
    return {
        "return_scope": "none"
        if not return_ordered
        else "whole"
        if return_ordered == tags
        else "partial",
        "return_orders": returns,
        "return_ordered_tags": sorted(return_ordered),
        "observed_back_at_host_start": observed_back,
        "first_arrival_loop": min((r["loop"] for r in arrivals.values()), default=None),
        "arrivals": arrivals,
    }


def wave_exchange(game, tags, cutoff):
    """Enemy-credited deaths involving an original wave member on either side."""
    if "unit_deaths" not in game or not tags:
        return None
    launched = {tag & LIVE_TAG_MASK for tag in tags}
    kills, losses = Counter(), Counter()
    for event in game["unit_deaths"]:
        if event["loop"] > cutoff:
            continue
        if event["tag"] in launched:
            losses[event["killer_kind"] or "unknown"] += 1
        if event["killer_tag"] in launched:
            kills[event["kind"]] += 1
    return {"killed_by_type": dict(kills), "lost_to_type": dict(losses)}


def worker_line(worker, halls, patches):
    """Identify the patch side of the closest live, grounded hall."""
    point = worker[3:5]
    hall = min(halls, key=lambda h: (math.dist(point, h[3:5]), h[0]), default=None)
    if hall is None:
        return None
    distance = math.dist(point, hall[3:5])
    if distance <= MINERAL_RADIUS and any(
        math.dist(patch, hall[3:5]) <= MINERAL_RADIUS
        and math.dist(patch, point) < distance
        for patch in patches
    ):
        return hall[0]
    return None


def wave_targets(attempt, cutoff):
    """Accepted direct targets, observed worker proximity, and exact foundation tags."""
    evidence, report, game, tags = attempt
    if not tags or evidence["launch"]["tick"] > cutoff:
        return None
    start = evidence["launch"]["tick"]
    guest = report["guest"]
    worker_kind = WORKER_IDS[guest["race"]]
    guest_frames = {f["tick"]: f for f in guest["study"]["frames"]}
    patches = game.get("minerals", [])
    foundations = game.get("foundations", {})
    wave_tags = {tag & LIVE_TAG_MASK for tag in tags}
    site_deaths = {
        d["tag"]: d
        for d in game.get("unit_deaths", [])
        if d["side"] == guest["player_id"] and start <= d["loop"] <= cutoff
    }
    first_targets, sites, prior_durability = {}, {}, {}
    worker_contact = mineral_contact = first_worker_order = first_mineral_order = None
    for frame in report["host"]["study"]["frames"]:
        tick = frame["tick"]
        if not start <= tick <= cutoff:
            continue
        wave = {tag: u for tag, u in own_units(frame).items() if tag in tags}
        visible = {t for t, status in frame.get("enemy_cells", []) if status == 2}
        if not wave or not visible:
            continue
        enemies = {
            u[0]: u for u in frame["units"] if u[1] and u[0] in visible and u[5] > 0
        }
        halls = [
            u
            for u in own_units(guest_frames.get(tick, {})).values()
            if u[2] in HALL_IDS
        ]
        workers = {tag: u for tag, u in enemies.items() if u[2] == worker_kind}
        line = {tag: worker_line(u, halls, patches) for tag, u in workers.items()}
        if workers and (
            worker_contact is None or (patches and mineral_contact is None)
        ):
            close = sorted(
                (math.dist(worker[3:5], u[3:5]), tag, actor)
                for tag, worker in workers.items()
                for actor, u in wave.items()
            )
            for distance, tag, actor in close:
                if distance > MELEE_PROXIMITY:
                    break
                contact = {
                    "loop": tick,
                    "worker_tag": tag,
                    "worker_point": workers[tag][3:5],
                    "actor_tag": actor,
                    "actor_point": wave[actor][3:5],
                    "distance": distance,
                    "hall_tag": line[tag],
                }
                if worker_contact is None:
                    worker_contact = contact
                if mineral_contact is None and line[tag] is not None:
                    mineral_contact = contact
                    break
        for tag, site in sites.items():
            u = enemies.get(tag)
            if u is None:
                continue
            previous = prior_durability[tag]
            if (
                site["first_observed_durability_drop_after_order"] is None
                and previous is not None
                and previous[0] == tick - 4
                and u[5] < previous[1]
            ):
                site["first_observed_durability_drop_after_order"] = tick
            prior_durability[tag] = (tick, u[5])
        if tick == cutoff:
            continue
        for order in frame["commands"]:
            tag = order.get("target")
            if (
                order["code"] != 1
                or order.get("queue")
                or order.get("ability") not in ATTACK
                or tag not in enemies
            ):
                continue
            actors = sorted(set(order["tags"]) & wave.keys())
            if not actors:
                continue
            victim = enemies[tag]
            kind = victim[2]
            role = (
                "worker"
                if kind == worker_kind
                else "building"
                if kind in BUILDING_IDS
                else "unit"
            )
            target = {
                "loop": tick,
                "target_tag": tag,
                "kind": kind,
                "role": role,
                "point": victim[3:5],
                "distance_to_target": {
                    actor: math.dist(wave[actor][3:5], victim[3:5]) for actor in actors
                },
            }
            for actor in actors:
                first_targets.setdefault(actor, target)
            if role == "worker":
                if first_worker_order is None:
                    first_worker_order = {**target, "hall_tag": line[tag]}
                if first_mineral_order is None and line[tag] is not None:
                    first_mineral_order = {**target, "hall_tag": line[tag]}
            if role != "building":
                continue
            if tag in sites:
                for actor in actors:
                    sites[tag]["first_order_by_wave_tag"].setdefault(actor, tick)
                continue
            foundation = foundations.get(tag & LIVE_TAG_MASK)
            if foundation and foundation["side"] == guest["player_id"]:
                foundation = {
                    k: value if value is not None and value <= cutoff else None
                    for k, value in foundation.items()
                    if k in ("started", "completed", "removed")
                }
            else:
                foundation = None
            death = site_deaths.get(tag & LIVE_TAG_MASK)
            sites[tag] = {
                **target,
                "first_order_by_wave_tag": dict.fromkeys(actors, tick),
                "durability_at_first_order": victim[5],
                "visible_defenders_near_target": [
                    {"tag": e[0], "kind": e[2], "point": e[3:5]}
                    for e in enemies.values()
                    if e[2] in ARMY_TYPES
                    and math.dist(e[3:5], victim[3:5]) <= HOME_RADIUS
                ],
                "foundation": foundation,
                "enemy_credited_death": (
                    {
                        **death,
                        "killed_by_first_wave": (
                            death["killer_tag"] in wave_tags
                            if death["killer_tag"] is not None
                            else None
                        ),
                    }
                    if death is not None
                    else None
                ),
                "unfinished_at_first_order": (
                    foundation["completed"] is None or foundation["completed"] > tick
                    if foundation is not None
                    else None
                ),
                "first_observed_durability_drop_after_order": None,
            }
            prior_durability[tag] = (tick, victim[5])
    return {
        "first_direct_target_by_wave_tag": first_targets,
        "direct_building_targets": list(sites.values()),
        "first_direct_worker_target": first_worker_order,
        "first_direct_mineral_line_worker_target": first_mineral_order,
        "first_worker_proximity": worker_contact,
        "first_mineral_line_worker_proximity": mineral_contact,
        "mineral_geometry_available": bool(patches),
        "worker_proximity_radius": MELEE_PROXIMITY,
    }


def pressure_evidence(attempt, cutoff):
    evidence, report, game, tags = attempt
    guest = report["guest"]
    frames = guest["study"]["frames"]
    first_contact = next(
        (
            f["tick"]
            for f in frames
            if f["tick"] <= cutoff
            and any(status == 2 for _, status in f.get("enemy_cells", []))
        ),
        None,
    )
    wave = next(
        (
            f
            for f in frames
            if f["tick"] <= cutoff
            and any(
                tag in tags and status == 2 for tag, status in f.get("enemy_cells", [])
            )
        ),
        None,
    )
    wave_tick = wave["tick"] if wave is not None else None
    routes = departure(
        frames, evidence["starts"]["host"]["home"], first_contact, wave, cutoff
    )
    in_flight = {r["tag"] for r in routes if r["last_order_toward_start_at_wave_sight"]}
    return {
        "through_loop": cutoff,
        "first_enemy_sight": first_contact,
        "first_wave_sight": wave_tick,
        "first_wave_tags": sorted(tags),
        "first_wave_exchange": wave_exchange(game, tags, cutoff),
        "first_wave_routes": wave_routes(attempt, cutoff),
        "first_wave_targets": wave_targets(attempt, cutoff),
        "routes_before_wave_sight": routes,
        "mineral_lines_at_wave_sight": mineral_lines(
            wave,
            game.get("minerals"),
            evidence["starts"]["guest"]["home"],
            in_flight,
        ),
        "local_radius_from_hall": HOME_RADIUS,
        "economy": {
            side: economic_outcome(
                report[side],
                game,
                wave_tick,
                cutoff,
                {t & LIVE_TAG_MASK for t in tags} if side == "guest" else set(),
            )
            for side in ("host", "guest")
        },
    }
