"""Run and review matched ZvZ Drone-pull defenses at two recorded starts."""

import argparse
from collections import Counter
from dataclasses import dataclass
from math import dist

from clips import WORKERS
from front_drill import checked_front, run_cases
from loss_sources import UNITS
from pair_events import tag
from play_review import HALLS, clean
from pro import _replay_tools

CASES = (
    "mass",
    "fast",
    "late",
    "push",
    "contact",
    "scout",
    "half",
    "slow",
    "alone",
    "unopposed",
    "lings",
    "pair",
)
LIMITS = (4032, 5376, 3360)
DRONE, ZERGLING, QUEEN = 104, 105, 126
HATCHERY, CANCEL = 86, 314
RAIDER_KINDS = {DRONE: "Drone", ZERGLING: "Zergling"}
GUEST_ORDER_FIELDS = ("base_targets", "advance_targets", "withdrawals")


@dataclass(frozen=True)
class Start:
    arena: str
    seed: int
    home: tuple
    natural: tuple
    drone: tuple
    ling: tuple
    guest: tuple
    pull: int

    def settings(self):
        return {
            "arena": self.arena,
            "seed": self.seed,
            "race": "Zerg",
            "host_wait_for_support": True,
        }


STARTS = {
    "torches": Start(
        "TorchesAIE_v4.SC2Map",
        5238515,
        (124.5, 159.5),
        (95.5, 157.5),
        (93, 155),
        (98.2, 148.7),
        (124.5, 48.5),
        2300,
    ),
    "ultra": Start(
        "UltraloveAIE_v2.SC2Map",
        5238454,
        (42.5, 46.5),
        (68.5, 42.5),
        (72, 42.4),
        (68.5, 49.48),
        (141.5, 137.5),
        2312,
    ),
}


def scenario(start, case):
    def wave(tick, kind, count, point):
        dx, dy = (round(p - h, 3) for p, h in zip(point, start.home, strict=True))
        return {
            "kind": kind,
            "count": count,
            "tick": tick,
            "dx": dx,
            "dy": dy,
            "ally": False,
        }

    if case not in CASES:
        raise ValueError(f"unknown pull defense case {case}")
    spec = {
        "home": list(start.home),
        "natural": list(start.natural),
        "waves": [],
        "focus": False,
        "advance": True,
    }
    if case == "unopposed":
        x, y = start.guest
        # Spawn across the map from the defended front and move back to the guest main.
        scout = (x, y + (8 if start.home[1] > y else -8))
        return dict(
            spec, withdraw=list(start.guest), front=[wave(start.pull, DRONE, 1, scout)]
        )

    front = []
    if case != "lings":
        count = {"scout": 1, "half": 6, "pair": 2}.get(case, 12)
        front.append(wave(start.pull, DRONE, count, start.drone))
    if case not in ("scout", "alone"):
        delay = 208 if case == "slow" else 0
        front.extend(
            wave(tick + delay, ZERGLING, count, start.ling)
            for tick, count in ((2544, 6), (2784, 2), (3024, 2), (3264, 2))
        )
    if case in ("push", "contact", "lings"):
        if case != "contact":
            spec["natural"] = [start.home[0] + 1, start.home[1]]
        return dict(spec, front=front, attack_base=False)
    breach = {"fast": 2376, "late": 2532}.get(case, 2464)
    return dict(spec, front=front, attack_base=True, breach_at=breach)


def tracker_rows(path):
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    tracker = archive.read_file("replay.tracker.events")
    if tracker is None:
        raise ValueError("missing replay tracker stream")
    return list(tools.StdlibS2Protocol.decode_replay_tracker_events(tracker))


def tracker_economy(events, ticks, end):
    """Count live workers by full tracker tag, including workers inside gas."""
    live, hall_tags, hall_deaths = {}, {}, {}
    income = {1: [], 2: []}
    workers = {}
    ticks = iter(ticks)
    checkpoint = next(ticks, None)
    for event in events:
        tick = event["_gameloop"]
        while checkpoint is not None and checkpoint < tick:
            workers[checkpoint] = Counter(live.values())
            checkpoint = next(ticks, None)
        if tick > end:
            break
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent":
            side = event["m_playerId"]
            if side in income:
                stats = event["m_stats"]
                income[side].append(
                    {
                        "tick": tick,
                        "minerals_per_minute": stats.get(
                            "m_scoreValueMineralsCollectionRate"
                        ),
                        "vespene_per_minute": stats.get(
                            "m_scoreValueVespeneCollectionRate"
                        ),
                    }
                )
            continue
        if "m_unitTagIndex" not in event:
            continue
        idx = event["m_unitTagIndex"]
        tag = (idx, event["m_unitTagRecycle"])
        if kind in ("SUnitBornEvent", "SUnitInitEvent"):
            owner = event["m_controlPlayerId"]
            name = clean(event["m_unitTypeName"])
            if name in WORKERS and kind == "SUnitBornEvent":
                live[tag] = owner
            elif name in HALLS:
                hall_tags[tag] = (owner, idx, tick)
        elif kind == "SUnitTypeChangeEvent":
            if clean(event["m_unitTypeName"]) not in WORKERS:
                live.pop(tag, None)
        elif kind == "SUnitOwnerChangeEvent" and tag in live:
            live[tag] = event["m_controlPlayerId"]
        elif kind == "SUnitDiedEvent":
            live.pop(tag, None)
            if tag in hall_tags:
                hall_deaths[hall_tags[tag]] = (tick, event.get("m_killerPlayerId"))
    while checkpoint is not None:
        workers[checkpoint] = Counter(live.values())
        checkpoint = next(ticks, None)
    return workers, income, hall_deaths


def hall_outcomes(game, death_credit, cancellations, side):
    result = []
    for start, owner, kind, x, y, done, gone, idx in game["buildings"]:
        if owner != side or kind not in HALLS:
            continue
        credit = death_credit.get((owner, idx, start))
        status = "completed" if done is not None else "under_construction"
        cancel_tick = None
        if gone is not None:
            if done is not None:
                status = "completed_lost"
            elif credit == (gone, 3 - side):
                status = "destroyed_under_construction"
            else:
                cancel_tick = next(
                    (
                        tick
                        for tick, xy in cancellations
                        if start <= tick <= gone <= tick + 4 and dist(xy, (x, y)) <= 1
                    ),
                    None,
                )
                status = (
                    "canceled"
                    if cancel_tick is not None
                    else "removed_unfinished_unknown"
                )
        result.append(
            {
                "phase": "main" if start == 0 else "expansion",
                "kind": kind,
                "tracker_xy": [x, y],
                "started": start,
                "completed": done,
                "removed": gone,
                "status": status,
                "cancel_order": cancel_tick,
                "killer_player": credit[1] if credit is not None else None,
            }
        )
    return result


def host_orders(samples, pull):
    cancels, first = [], {}
    for sample in samples:
        tick = sample["tick"]
        allied = {u[0]: u for u in sample.get("units", ()) if not u[1]}
        for command in sample["commands"]:
            if command["code"] != 1:
                continue
            ability = command["ability"]
            actors = [allied[t] for t in command["tags"] if t in allied]
            kinds = {u[2] for u in actors}
            if ability == CANCEL and HATCHERY in kinds:
                cancels.extend((tick, u[3:5]) for u in actors if u[2] == HATCHERY)
            if tick < pull or ability is None:
                continue
            for label, kind, abilities in (
                ("drone_move", DRONE, (16,)),
                ("drone_attack", DRONE, (23, 3674)),
                ("ling_attack", ZERGLING, (23, 3674)),
                ("queen_attack", QUEEN, (23, 3674)),
                ("hatchery_cancel", HATCHERY, (CANCEL,)),
            ):
                if label not in first and kind in kinds and ability in abilities:
                    first[label] = {
                        "tick": tick,
                        "ability": ability,
                        "source": command["source"],
                        "target": command["target"],
                        "point": command.get("point"),
                        "tags": [u[0] for u in actors if u[2] == kind],
                    }
    return cancels, first


def enemy_casualties(game, side):
    workers, combat, other = Counter(), Counter(), Counter()
    for _, owner, name, _, _, _, structure in game["kills"]:
        if owner == side and not structure:
            if name in WORKERS:
                workers[name] += 1
            elif name in UNITS and not name.startswith(("Overlord", "Overseer")):
                combat[name] += 1
            else:
                other[name] += 1
    return {
        "workers": dict(workers),
        "combat": dict(combat),
        "other_units": dict(other),
    }


def scripted_losses(spec, raid, events, host, end):
    """Match wave births and deaths using full tracker tags, including recycle IDs."""
    orders = {}
    for field in GUEST_ORDER_FIELDS:
        for tick, raw_tag, _ in raid.get(field, ()):
            orders.setdefault(raw_tag & 0xFFFFFFFF, []).append(tick)
    births, deaths, duplicate_tags = {}, {}, set()
    for event in events:
        tick = event["_gameloop"]
        if tick > end:
            break
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SUnitBornEvent" and event["m_controlPlayerId"] == 3 - host:
            name = clean(event["m_unitTypeName"])
            if (
                name in RAIDER_KINDS.values()
                and event.get("m_creatorUnitTagIndex") is None
            ):
                identity = tag(event)
                if identity in births:
                    duplicate_tags.add(identity)
                births[identity] = (tick, name, (event["m_x"], event["m_y"]))
        elif kind == "SUnitDiedEvent":
            identity = tag(event)
            if identity in deaths:
                duplicate_tags.add(identity)
            deaths[identity] = (tick, event.get("m_killerPlayerId"))

    matched, waves, issues = set(), [], []
    for wave in spec["front"]:
        if wave["ally"]:
            continue
        spawn = wave["tick"]
        count = wave["count"]
        name = RAIDER_KINDS[wave["kind"]]
        x, y = spec["home"]
        xy = (x + wave["dx"], y + wave["dy"])
        # Debug creates appear before the next four-loop observation. The
        # tracker reports whole tiles and the engine spreads simultaneous births.
        candidates = {
            actor
            for actor, (tick, unit, at) in births.items()
            if spawn < tick <= spawn + 4 and unit == name and dist(xy, at) <= 3
        }
        witnessed = candidates & orders.keys()
        if len(candidates) > count and len(witnessed) == count:
            candidates = witnessed
        if (
            len(candidates) != count
            or bool(candidates & (matched | duplicate_tags))
            or None in candidates
        ):
            issues.append(
                f"cannot identify {count} scripted {name} births for wave {spawn}"
            )
            continue
        units = []
        for actor in sorted(candidates):
            born, _, at = births[actor]
            died, killer = deaths.get(actor, (None, None))
            if any(
                tick < born or (died is not None and tick > died)
                for tick in orders.get(actor, ())
            ):
                issues.append(
                    f"scripted {name} {actor} received orders outside its tracker lifespan"
                )
            if died is not None and died < born:
                issues.append(f"scripted {name} {actor} died before its tracker birth")
            units.append(
                {
                    "tracker_tag": actor,
                    "born": born,
                    "tracker_xy": at,
                    "died": died,
                    "killer_player": killer,
                }
            )
        matched.update(candidates)
        waves.append({"spawn": spawn, "kind": name, "units": units})
    if not orders.keys() <= matched:
        issues.append(
            "guest order receipts include actors outside matched scripted births"
        )
    if len(matched) != raid.get("observed"):
        issues.append("scripted tracker birth count differs from guest observations")
    if len(matched & deaths.keys()) != raid.get("observed_deaths"):
        issues.append("scripted tracker death count differs from guest observations")

    totals = {}
    for wave in waves:
        counts = totals.setdefault(wave["kind"], Counter())
        counts["spawned"] += len(wave["units"])
        counts["dead"] += sum(u["died"] is not None for u in wave["units"])
        counts["killed_by_host"] += sum(
            u["killer_player"] == host for u in wave["units"]
        )
    return {
        "complete": not issues,
        "issues": issues,
        "cleared": all(n["killed_by_host"] == n["spawned"] for n in totals.values())
        if not issues
        else None,
        "by_kind": totals,
        "waves": waves,
        "order_receipt_tags": len(orders),
    }


def mining_ticks(host):
    """A terminal observation can arrive between periodic mining reports."""
    end = host["end_tick"]
    ticks = [c["tick"] for c in host["checkpoints"]]
    if not ticks or ticks[-1] > end or (host["result"] == "Limit" and ticks[-1] != end):
        raise ValueError("missing final host mining checkpoint")
    if ticks != sorted(set(ticks)):
        raise ValueError("invalid host checkpoint clock")
    return ticks


def summarize(case, spec, host, game, samples, raid, events):
    side = host["player_id"]
    checkpoints = host["checkpoints"]
    end = host["end_tick"]
    ticks = mining_ticks(host)
    score = host.get("score") or {}
    workers, income, deaths = tracker_economy(events, sorted({*ticks, end}), end)
    cancels, orders = host_orders(samples, min(w["tick"] for w in spec["front"]))
    economy = []
    issues = []
    for key in ("collected_minerals", "collected_vespene"):
        if score.get(key) is None:
            issues.append(f"host score missing {key}")
    for point in checkpoints:
        bases = point.get("bases")
        if (
            bases is None
            or point.get("gas_workers") is None
            or point.get("workers") is None
        ):
            issues.append(f"missing host worker fields at {point['tick']}")
        economy.append(
            {
                "tick": point["tick"],
                "fielded": point.get("workers"),
                "alive_tracker": workers[point["tick"]][side],
                "minerals_assigned": sum(b["assigned"] for b in bases)
                if bases is not None
                else None,
                "gas_assigned": point.get("gas_workers"),
                "base_assignments": bases,
            }
        )
    sides = {}
    for name, player in (("host", side), ("guest", 3 - side)):
        halls = hall_outcomes(game, deaths, cancels if player == side else (), player)
        if any(h["status"] == "removed_unfinished_unknown" for h in halls):
            issues.append(f"{name} has an unfinished hall removal with unknown cause")
        if not income[player] or any(
            s["minerals_per_minute"] is None or s["vespene_per_minute"] is None
            for s in income[player]
        ):
            issues.append(f"{name} replay collection rate evidence incomplete")
        sides[name] = {
            "player": player,
            "workers_alive_at_end": workers[end][player],
            "enemy_credited_casualties": enemy_casualties(game, player),
            "town_halls": halls,
            "collection_rates": income[player],
            "workers": economy
            if player == side
            else [
                {
                    "tick": t,
                    "alive_tracker": workers[t][player],
                    "fielded": None,
                    "minerals_assigned": None,
                    "gas_assigned": None,
                }
                for t in ticks
            ],
        }
    sides["host"]["collected"] = {
        key: score.get(key) for key in ("collected_minerals", "collected_vespene")
    }
    shadow = host.get("shadow")
    if shadow is not None and "first_difference" not in shadow:
        issues.append("shadow present without first-difference evidence")
    scripted = scripted_losses(spec, raid, events, side, end)
    issues.extend(scripted["issues"])
    return {
        "case": case,
        "limit": host["loop_limit"],
        "end": end,
        "result": host["result"],
        "last_mining_tick": ticks[-1],
        "sides": sides,
        "host_charged_events": host["stats"]["charged_events"],
        "host_first_orders": orders,
        "guest_orders": {key: raid.get(key, []) for key in GUEST_ORDER_FIELDS},
        "scripted_guest_casualties": scripted,
        "guest_issued": raid["issued"],
        "guest_waves": spec["front"],
        "shadow": {
            "recorded": shadow is not None,
            "first_difference": (shadow or {}).get("first_difference"),
        },
        "evidence": {
            "complete": not issues,
            "issues": issues,
            "unavailable": ["guest fielded workers and mining assignments"],
        },
    }


def review(path, limit, hashes, start):
    spec = scenario(start, path.stem)
    host, game, samples, raid = checked_front(
        path, limit, hashes, spec, allow_terminal=True, **start.settings()
    )
    return summarize(
        path.stem, spec, host, game, samples, raid, tracker_rows(host["replay_path"])
    )


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("map", choices=STARTS)
    selected, rest = parser.parse_known_args(argv)
    start = STARTS[selected.map]
    run_cases(
        __doc__,
        lambda case: scenario(start, case),
        lambda path, limit, hashes: review(path, limit, hashes, start),
        cases=CASES,
        limits=LIMITS,
        argv=rest,
        **start.settings(),
    )


if __name__ == "__main__":
    main()
