"""Follow original combatants through the end of a simultaneous SC2 exercise."""

import hashlib
import json
import math
from collections import Counter
from functools import cache
from pathlib import Path

from fight_history import canonical, read_replay

FIELDS = (
    "tracking_loops",
    "loops_after_result",
    "our_deaths",
    "death_events",
    "original_worker_deaths",
    "our_friendly_fire_deaths",
    "friendly_fire_events",
    "enemy_deaths",
    "our_late_deaths",
    "enemy_late_deaths",
    "our_tracked_value_lost",
    "enemy_tracked_value_lost",
    "our_late_value_lost",
    "enemy_late_value_lost",
    "tracked_trade",
    "late_trade",
    "our_kills_here",
    "our_kills_elsewhere",
    "our_losses_to_other_sites",
    "our_deaths_unattributed",
    "enemy_deaths_unattributed",
    "our_losses_by_enemy_site",
    "our_kills_by_enemy_site",
    "tracker_sha256",
    "checksum_verified",
)


@cache
def arena_values():
    from mix_drills import arena_module

    arena = arena_module()
    return {
        canonical(name): arena.UNIT_VALUES[uid]
        for name, uid in arena.UNIT_IDS.items()
        if uid in arena.UNIT_VALUES
    }


def tracked_losses(front, group, replay, deaths):
    """Price original units at release, including losses after conceding ground."""
    prices = arena_values()
    result = {}
    for side, label in enumerate(("our", "enemy")):
        initial = front.get(("ours_start", "enemy_start")[side])
        roster = [replay.births[tag & 0xFFFFFFFF][2] for tag in group[side]]
        # An older arena may have used different costs. Never mix the two
        # scales or silently give an unknown unit a value of zero.
        priced = (
            initial is not None
            and all(unit in prices for unit in roster)
            and sum(prices[unit] for unit in roster) == initial
        )
        for window in ("tracked", "late"):
            result[f"{label}_{window}_value_lost"] = (
                sum(
                    prices[event["starting_unit"]]
                    for event in deaths
                    if event["side"] == label and (window == "tracked" or event["late"])
                )
                if priced
                else None
            )
    for window in ("tracked", "late"):
        ours = result[f"our_{window}_value_lost"]
        theirs = result[f"enemy_{window}_value_lost"]
        result[f"{window}_trade"] = (
            None if ours is None or theirs is None else theirs - ours
        )
    return result


def archived_tags(game, fronts):
    """Old reports have unit tags only on the initial owner snapshots."""
    snap = game.get("fight_snapshots", {}).get("start")
    start = game["start_loop"]
    if (
        not snap
        or snap.get("p2_source") != "owner"
        or not start <= snap["loop"] == snap["p2_loop"] <= start + 4
    ):
        raise ValueError("missing aligned opening snapshots")
    groups = [[[], []] for _ in fronts]
    for side, name in enumerate(("p1", "p2")):
        for unit in snap[name]:
            point = unit["x"], unit["y"]
            i = min(
                range(len(fronts)), key=lambda i: math.dist(point, fronts[i]["site"])
            )
            if math.dist(point, fronts[i]["site"]) > 13:
                raise ValueError("ambiguous opening group")
            groups[i][side].append(unit["tag"])
    return groups


def outcomes(game, replay):
    start, stop = game["start_loop"], game["end_loop"]
    report = game["concurrent"]
    if (
        not report["valid"]
        or stop <= start
        or replay.end < stop
        or replay.engine != game["engine"]
    ):
        raise ValueError("invalid exercise, engine or replay duration")
    if (
        tuple(replay.bases.get(side, (None,))[0] for side in (1, 2))
        != (game["race"], game["enemy_race"])
        or math.dist(replay.bases[1][1:], game["p1_start_xy"]) > 1.5
    ):
        raise ValueError("wrong replay start")
    fronts = report["fights"]
    groups = [f.get("starting_tags") for f in fronts]
    if all(g is None for g in groups):
        groups = archived_tags(game, fronts)
    tags = {}
    for i, (f, group) in enumerate(zip(fronts, groups, strict=True)):
        if not group or len(group) != 2:
            raise ValueError("missing original tags")
        for side, army in enumerate(group):
            if not army or len(army) != len(f["positions"][side]):
                raise ValueError("incomplete original roster")
            for raw in army:
                # The tracker stores the index and recycle count in the low 32 bits.
                tag = raw & 0xFFFFFFFF
                if tag in tags or tag not in replay.births:
                    raise ValueError("duplicate or missing starting unit")
                born, owner, _, x, y = replay.births[tag]
                if (
                    not (born <= start < replay.deaths.get(tag, math.inf))
                    or owner != side + 1
                    or math.dist((x, y), f["site"]) > 13
                ):
                    raise ValueError("wrong unit, owner or spawn")
                tags[tag] = (i, side)
    if any(start < t <= stop and tag in tags for t, tag in replay.transfers):
        raise ValueError("starting unit changed sides")
    if any(
        start < t <= stop and name == "archon"
        for t, _, name, *_ in replay.births.values()
    ):
        raise ValueError("cannot follow merged units")
    # A worker can leave the economy without a recorded death. Count deaths
    # only while the starting tag is still a worker, including burrowed Drones.
    workers = {"drone", "droneburrowed", "probe", "scv"}
    forms = {tag: replay.births[tag][2] for tag in tags}
    for tick, tag, name in replay.changes:
        if tag in tags and tick <= min(stop, replay.deaths.get(tag, stop)):
            forms[tag] = name
    counts = [Counter() for f in fronts]
    deaths = [[] for f in fronts]
    friendly = [[] for f in fronts]
    losses = [Counter() for f in fronts]
    kills = [Counter() for f in fronts]
    for victim, (i, side) in tags.items():
        death = replay.deaths.get(victim)
        if death is None or death > stop:
            continue
        label = "our" if side == 0 else "enemy"
        counts[i][label + "_deaths"] += 1
        late = death - start > fronts[i].get("end_loop", stop - start)
        if late:
            counts[i][label + "_late_deaths"] += 1
        if (
            side == 0
            and replay.births[victim][2] in workers
            and forms[victim] in workers
        ):
            counts[i]["original_worker_deaths"] += 1
        killer = replay.killers.get(victim)
        actor = tags.get(killer)
        deaths[i].append(
            {
                "loop": death - start,
                "late": late,
                "side": label,
                "tag": victim,
                "starting_unit": replay.births[victim][2],
                "unit": forms[victim],
                "killer_site": actor[0] + 1 if actor else None,
                "killer_side": ("our" if actor[1] == 0 else "enemy") if actor else None,
                "starting_killer": replay.births[killer][2] if actor else None,
            }
        )
        if side == 0 and actor and actor[1] == side and killer != victim:
            # A subset of deaths without credit to an opposing starting group.
            counts[i]["our_friendly_fire_deaths"] += 1
            friendly[i].append(
                {
                    "loop": death - start,
                    "from_site": actor[0] + 1,
                    "starting_killer": replay.births[killer][2],
                    "starting_victim": replay.births[victim][2],
                }
            )
        if actor is None or actor[1] == side:
            counts[i][label + "_deaths_unattributed"] += 1
        elif side == 1:
            kills[actor[0]][i + 1] += 1
            counts[actor[0]][
                "our_kills_here" if actor[0] == i else "our_kills_elsewhere"
            ] += 1
        else:
            losses[i][actor[0] + 1] += 1
            if actor[0] != i:
                counts[i]["our_losses_to_other_sites"] += 1
    for i, (f, c) in enumerate(zip(fronts, counts, strict=True)):
        if not 0 <= f.get("end_loop", 0) <= stop - start:
            raise ValueError("site result outside exercise")
        for key, value in tracked_losses(f, groups[i], replay, deaths[i]).items():
            c[key] = value
        c["death_events"] = json.dumps(
            sorted(deaths[i], key=lambda event: (event["loop"], event["tag"]))
        )
        c["friendly_fire_events"] = json.dumps(
            sorted(friendly[i], key=lambda event: event["loop"])
        )
        c["our_losses_by_enemy_site"] = json.dumps(losses[i], sort_keys=True)
        c["our_kills_by_enemy_site"] = json.dumps(kills[i], sort_keys=True)
        c["tracking_loops"] = stop - start
        c["loops_after_result"] = (
            stop - start - f["end_loop"] if "end_loop" in f else None
        )
    return counts


def follow(game, folder):
    path = game.get("fight_replay")
    expected = game.get("fight_replay_sha256")
    if path:
        if not expected:
            raise ValueError("missing replay checksum")
        path = Path(path)
    else:
        # Isolated older captures kept one replay next to each duel report.
        paths = list((folder / "replays").glob("*.SC2Replay"))
        if len(paths) != 1:
            raise ValueError("expected one sibling replay per exercise")
        path = paths[0]
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if expected and expected != digest:
        raise ValueError("changed fight replay")
    for front, counts in zip(
        game["concurrent"]["fights"], outcomes(game, read_replay(path)), strict=True
    ):
        front["outcomes"] = {k: counts[k] for k in FIELDS}
        front["outcomes"]["tracker_sha256"] = digest
        front["outcomes"]["checksum_verified"] = bool(expected)
