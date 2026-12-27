#!/usr/bin/env python3
"""Audit completed live drills from saved SC2 replays and the local pro index."""

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
import fcntl
from functools import cache
import gzip
import hashlib
import json
import math
from pathlib import Path
import sys


HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent
SCHEMA = 2
sys.path[:0] = [str(HERE), str(TOOLS)]

from clips import _streams
from choice_contacts import consequences, decode, evidence, WINDOW
from drill_comparison import dice, role, unit, WORKER_NAMES
from league_practice import displaced_start
from interactions import form
from pair_events import extract
from replay_commands import COMMAND, expand_commands, record_player
from replay_fronts import actors, compatible, decision_loop, front_end, runner_unit_kinds
from spell_timeline import ability_catalog


CONTACT_ABILITIES = {
    "Abduct", "Anti-Armor Missile", "Assault Mode", "Auto-Turret", "Blinding Cloud",
    "Burrow", "Charge", "Cloak", "Corrosive Bile", "Decloak", "Defender Mode",
    "Detonate", "EMP Round", "Enable Fire", "Feedback", "Fighter Mode", "Force Field",
    "Fungal Growth", "Graviton Beam", "Guardian Shield", "High Impact Payload", "Hold Fire",
    "Ignite Afterburners", "Interference Matrix", "KD8 Charge", "Lock On", "Mass Recall",
    "Microbial Shroud", "Neural Parasite", "Parasitic Bomb", "Phasing Mode",
    "Prismatic Alignment", "Psionic Storm", "Psionic Transfer", "Pulsar Beam On",
    "Purification Nova", "Shadow Stride", "Siege Mode", "Spawn Locusts", "Stasis Ward",
    "Steady Targeting", "Stimpack", "Swoop", "Tactical Jump", "Transfuse", "Transport Mode",
    "Unburrow", "Unload", "Unload All", "Unsiege", "Widow Mine Target", "Yamato Cannon",
}


def read(path):
    return json.loads(path.read_bytes())


def file_stamp(path):
    try:
        stat = path.stat()
    except FileNotFoundError:
        return None
    return [stat.st_size, stat.st_mtime_ns]


def identity_signature(path, replay_paths, settings):
    return [
        settings,
        *[[name, file_stamp(path / name)] for name in ("status.json", "arena.json", "case.json")],
        *[[str(replay), file_stamp(replay)] for replay in replay_paths],
    ]


def get_replays(folder, status):
    paths = sorted((folder / "replays").glob("*.SC2Replay"))
    if status.get("replay"):
        requested = Path(status["replay"])
        if any(path.name == requested.name for path in paths):
            return paths
        candidate = requested if requested.is_absolute() else folder / requested
        if candidate.is_file():
            paths.append(candidate)
    return sorted({path.resolve() for path in paths})


def named_scenario(path, case):
    rows = [row for row in read(path)["scenarios"] if row["id"] == case]
    if len(rows) != 1:
        raise ValueError("Expected a unique arena scenario for " + str(case))
    return rows[0]


@dataclass(frozen=True)
class Order:
    tick: int
    side: int
    tags: tuple
    kind: str
    target: int | None
    point: tuple | None
    destination: tuple | None
    ability: str
    repeated_target: bool


def open_replay(path, end):
    with _streams(path) as (archive, header, protocol):
        build = header["m_version"]["m_baseBuild"]
        elapsed = header["m_elapsedGameLoops"]
        detail = protocol.decode_replay_details(archive.read_file("replay.details"))
        names = [p["m_name"].decode() for p in detail["m_playerList"]]
        tracker = list(protocol.decode_replay_tracker_events(archive.read_file("replay.tracker.events")))
        users = {}
        for event in tracker:
            if event["_event"].endswith("SPlayerSetupEvent"):
                record_player(users, event)

        game = []
        for event in protocol.decode_replay_game_events(archive.read_file("replay.game.events")):
            if event["_gameloop"] > end:
                break
            game.append(event)
        raw = [
            e for e in expand_commands(game)
            if e["_event"] == COMMAND and (e.get("_userid") or {}).get("m_userId") in users
        ]
        decoded = decode(tracker, game, build)
        abilities = ability_catalog(build)
        if decoded is None:
            # Per-front attribution requires the existing selection decoder.
            commands = None
        else:
            commands = []
            for event, (tick, side, tags, kind, target, point) in zip(raw, decoded, strict=True):
                command = event.get("m_abil") or {}
                code = command.get("m_abilLink"), command.get("m_abilCmdIndex")
                ability = abilities[code].name if code in abilities else {
                    "attack": "Attack", "target": "Attack", "move": "Move",
                    "hold": "Hold", "mineral": "Gather or smart mineral command",
                }.get(kind, "Smart" if not command else f"Link {code[0]}.{code[1]}")
                if not command and kind == "target":
                    ability = "Smart enemy target"
                if not command and kind == "move":
                    ability = "Smart point"
                target_snapshot = ((event.get("m_data") or {}).get("TargetUnit") or {}).get("m_snapshotPoint")
                destination = point
                if target_snapshot and "x" in target_snapshot and "y" in target_snapshot:
                    destination = (target_snapshot["x"] / 4096, target_snapshot["y"] / 4096)
                commands.append(Order(
                    tick, side, tags, kind, target, point, destination,
                    ability, bool(event.get("_target_update")),
                ))
    return build, elapsed, names, commands, extract(tracker, [], scenario=True)


def member_tags(report, fight, side, tick, site, units, unit_kinds):
    """Separate known starting membership from usable positional evidence."""
    army, observed = actors(report, fight, side, tick, unit_kinds)
    if not army:
        return {}, {}, {}, "empty_roster"

    sample = (report.get("fight_snapshots") or {}).get("start") or {}
    method = "arena_front_tags" if fight else "same_tick_owner_snapshot"
    if not fight and not observed:
        sample_tick = sample.get("loop") if side == 1 else sample.get("p2_loop")
        if sample_tick == tick:
            observed = {
                u["tag"] & 0xFFFFFFFF: (unit(u["type"]), u["x"], u["y"])
                for u in sample.get(f"p{side}", [])
            }
            method = "same_tick_snapshot_with_caveat"

    def live(tag):
        row = units.get(tag)
        return row is not None and row[0] == side and row[1] <= tick and (
            row[5] is None or row[5] > tick
        )

    observed = {tag: entry for tag, entry in observed.items() if live(tag)}
    if Counter(entry[0] for entry in observed.values()) == army:
        return army, observed, observed, method

    if not fight:
        listed = {
            tag & 0xFFFFFFFF for tag in report.get(f"p{side}_start_tags", [])
            if live(tag & 0xFFFFFFFF)
        }
        recorded = {tag: (unit(form(units[tag], tick)), None, None) for tag in listed}
        if Counter(entry[0] for entry in recorded.values()) == army:
            return army, recorded, {}, "arena_start_tags_only"

    if site is not None and tick == report["start_loop"]:
        spawned = {
            tag: (unit(form(row, tick)), row[3], row[4])
            for tag, row in units.items()
            if tick - 12 <= row[1] <= tick
            and live(tag)
            and unit(form(row, tick)) in army
            and math.dist(row[3:5], site) <= 18
        }
        if Counter(entry[0] for entry in spawned.values()) == army:
            # Birth points can be retained as coverage evidence for tag-only
            # auditing, while comparison still needs observed start positions.
            return army, spawned, {}, "recent_compatible_spawn_tags"

    return army, observed, {}, "unverified_roster"


def command_summary(orders, anchor):
    by_ability = Counter()
    by_kind = Counter()
    first_by_ability = {}
    samples = []
    for event in orders:
        by_ability[event.ability] += 1
        by_kind[event.kind] += 1
        first_by_ability.setdefault(event.ability, event.tick)
        if len(samples) < 5:
            samples.append({
                "loop": event.tick, "offset": event.tick - anchor,
                "ability": event.ability, "kind": event.kind,
                "actor_tags": sorted(event.tags), "target_tag": event.target,
                "target_xy": event.destination, "retarget": event.repeated_target,
            })
    return {
        "commands": len(orders),
        "first_loop": orders[0].tick if orders else None,
        "unselected": sum(not e.tags for e in orders),
        "retargets": sum(e.repeated_target for e in orders),
        "abilities": by_ability, "first_by_ability": first_by_ability, "kinds": by_kind,
        "first_commands": samples,
    }


def destinations(orders, sites, front_members):
    tag_site = {}
    for index, members in enumerate(front_members):
        for team in members:
            for tag in team:
                tag_site[tag] = index if tag not in tag_site else None
    result = {}
    for event in orders:
        dest = tag_site.get(event.target)
        if dest is None and len(sites) > 1 and event.destination:
            distances = sorted(
                (math.dist(event.destination, site), i)
                for i, site in enumerate(sites) if site is not None
            )
            if distances and distances[0][0] <= 12 and (
                len(distances) == 1 or distances[1][0] - distances[0][0] >= 2
            ):
                dest = distances[0][1]
        result[event] = dest
    return result


def tactical_order(event, tracked, destination, i, worker_contact):
    local = tracked.keys() & set(event.tags)
    if not local or (destination is not None and destination != i):
        return False
    if destination is None and (
        not tracked.keys() >= set(event.tags) or event.kind == "target"
    ):
        return False
    if event.kind in {"target", "attack", "blink"} or event.ability in CONTACT_ABILITIES:
        return True
    if event.kind in {"move", "hold"}:
        return worker_contact or any(tracked[tag][0] not in WORKER_NAMES for tag in local)
    return False


def front_orders(orders, tracked, marked, i, start, worker_contact):
    member_tags = set(tracked)
    touched = [event for event in orders if member_tags.intersection(event.tags)]
    result = command_summary(touched, start)
    scoped = Counter()
    local_tactics = []
    for event in touched:
        if marked[event] is not None and marked[event] != i:
            scope = "outside_front_destination"
        elif not member_tags.issuperset(event.tags):
            scope = "mixed_selection"
        elif marked[event] == i:
            scope = "local_destination"
        else:
            scope = "local_actor_only"
        scoped[scope] += 1
        if tactical_order(event, tracked, marked[event], i, worker_contact):
            local_tactics.append(event)
    incoming = [
        event for event in orders
        if marked[event] == i and event.tags and not member_tags.intersection(event.tags)
    ]
    return result | {
        "scope": scoped, "outside_roster_to_front": len(incoming),
        "tactical_orders": len(local_tactics),
        "first_tactical_order": local_tactics[0].tick if local_tactics else None,
        "first_outside_roster_to_front": incoming[0].tick if incoming else None,
    }


def front_status(full, side_orders, army, source, mode, side, damage):
    if not army:
        return "no_starting_actors"
    if mode == "non-combat" and side == 2 and not full["commands"]:
        return "noncombat_counterpart"
    if not side_orders["commands"]:
        return "no_side_commands"
    if not full["commands"]:
        if source == "unverified_roster" or side_orders["unselected"]:
            return "unverified_front_orders"
        return "passive_or_automatic" if damage is not None else "no_front_commands"
    if full["commands"] == full["scope"].get("outside_front_destination", 0):
        return "outside_front_commands_only"
    if set(full["kinds"]) <= {"mineral"} and mode != "non-combat":
        return "gather_commands_only"
    return "front_commands_observed"


@dataclass
class ProCatalog:
    games: int
    scenes: dict


@cache
def pro_catalog(path):
    index = defaultdict(list)
    games = set()
    with gzip.open(path, "rt") as file:
        for line in file:
            game = json.loads(line)
            games.add(game["key"])
            if not game.get("commands"):
                continue
            meta = {k: game[k] for k in ("key", "year", "patch")}
            for scene in game["rows"]:
                ev = scene.get("evidence")
                if ev and ev.get("selected"):
                    key = scene["match"], scene["role"], scene["parallel"]
                    index[key].append(scene | meta)
    return ProCatalog(len(games), index)


def pro_comparison(catalog, report, plan, view, opponent, context, limit):
    feeds = {
        "match": view["match"], "role": view["role"], "parallel": context["active_fronts"],
        "window_loops": WINDOW,
    }
    if report["scoring_mode"] == "non-combat":
        status = "noncombat"
    elif context["validity"] in {"invalid_setup", "incomplete_run"}:
        status = "unusable_run"
    elif context["window_loops"] != WINDOW:
        status = "truncated_window"
    elif not plan:
        status = "missing_case_spec"
    elif not view["evidence"] or not opponent["evidence"]:
        status = "missing_start_positions_or_commands"
    elif not view["evidence"]["selected"]:
        status = "no_local_opening_order_evidence"
    elif any(side["roster_source"] == "same_tick_snapshot_with_caveat"
             for side in (view, opponent)):
        status = "snapshot_caveat"
    elif any(plan.get(key) for key in (
        "p1_loaded_transports", "p2_loaded_transports", "focus_check", "formation_check",
        "opening_condition", "breach_anchor", "p1_energy", "p2_energy",
        "p1_pre_cloaked", "p2_pre_cloaked", "p1_pre_burrowed", "p2_pre_burrowed", "high_ground_side",
    )) or report.get("p1_hp_override_tags"):
        status = "setup_state_not_indexed"
    else:
        status = None
    if status:
        return feeds | {"status": status, "peer_games": 0, "peers": []}

    side = view["side"]
    gap = view["evidence"]["gap"]
    drill = {"own": view["roster"], "enemy": opponent["roster"]}
    for label, slot in (("own", side), ("enemy", 3 - side)):
        drill[label + "_ids"] = report.get(f"applied_p{slot}_upgrade_ids")
        drill[label + "_upgrades"] = report.get(f"p{slot}_upgrades")
    origins = set(context["origin_keys"])
    peers = {}
    restrictions = Counter()
    for scene in catalog.scenes.get((view["match"], view["role"], context["active_fronts"]), []):
        key = scene["key"]
        digest = key.removeprefix("pro")
        if key in origins or digest in origins or digest[:12] in report["id"]:
            restrictions["origin_excluded"] += 1
            continue
        ours, theirs = drill["own"], drill["enemy"]
        if not ours.keys() <= scene["own"].keys() or not theirs.keys() <= scene["enemy"].keys():
            continue
        score = min(dice(ours, Counter(scene["own"])), dice(theirs, Counter(scene["enemy"])))
        if score < 2 / 3:
            continue
        restrictions["comparable_roster"] += 1
        delta_gap = abs(gap - scene["evidence"]["gap"])
        if delta_gap > 4:
            continue
        restrictions["comparable_gap"] += 1
        if not compatible(drill, scene):
            continue
        restrictions["comparable_tech"] += 1
        rank = (-score, delta_gap, scene["t"], tuple(scene["xy"]), scene["side"])
        if scene["key"] not in peers or peers[scene["key"]][0] > rank:
            peers[scene["key"]] = rank, scene

    actions = set(view["evidence"]["actions"])
    chosen = []
    peer_actions = Counter()
    ranked = sorted(peers.values(), key=lambda item: (*item[0], item[1]["key"]))
    for rank, scene in ranked:
        signals = set(scene["evidence"]["actions"])
        peer_actions.update(signals)
        if len(chosen) < limit:
            chosen.append({
                "key": scene["key"], "loop": scene["t"], "side": scene["side"], "xy": scene["xy"],
                "year": scene["year"], "patch": scene["patch"], "own": scene["own"], "enemy": scene["enemy"],
                "roster_similarity": round(-rank[0], 3), "gap_delta": round(rank[1], 3),
                "actions": sorted(signals), "shared_actions": sorted(actions & signals),
                "drill_actions_only": sorted(actions - signals), "peer_actions_only": sorted(signals - actions),
                "after": scene["after"],
            })
    return feeds | {
        "status": "matched_local_contacts" if peers else "no_comparable_contact",
        "peer_games": len(peers), "filters": restrictions, "peers": chosen,
        "peer_action_game_counts": peer_actions,
    }


def roster_outcome(report, fight):
    if fight:
        return {
            key: fight.get(key) for key in (
                "result", "reason", "first_damage", "last_damage",
                "ours_first_hp_drop", "enemy_first_hp_drop", "ours_hp_drop", "enemy_hp_drop",
                "ours_lost", "enemy_lost", "ours_alive", "enemy_alive",
            )
        }
    return {
        key: report[key] for key in (
            "winner", "win_type", "end_reason", "p1_lost_val", "p2_lost_val",
            "p1_end_types", "p2_end_types", "enemy_workers_killed",
            "non_combat_objective", "non_combat_score", "non_combat_metrics",
            "focus", "player_contact", "mining_line",
        ) if key in report
    }


def origin_keys(report, plan, fights):
    values = [report.get("origin_match_id"), plan.get("origin_match_id")]
    values.extend(((fight or {}).get("source") or {}).get("key") for fight in fights)
    for field in ("replay_origin", "breach_anchor", "reference", "evidence"):
        value = plan.get(field) or {}
        if isinstance(value, dict):
            candidates = [value, value.get("pro") or {}]
            for candidate in candidates:
                if isinstance(candidate, dict):
                    values.extend(candidate.get(k) for k in ("key", "match", "match_id"))
    return sorted({value for value in values if isinstance(value, str) and value})


def audit_fronts(report, plan, commands, tracker, validity, catalog, peer_limit, unit_kinds):
    start, end = report["start_loop"], report["end_loop"]
    anchor = decision_loop(report, start)
    fights = (report.get("concurrent") or {}).get("fights") or [None]
    sites = [
        f["site"] if f else [report.get("arena_cx"), report.get("arena_cy")]
        for f in fights
    ]
    sites = [site if site and all(value is not None for value in site) else None for site in sites]
    rosters = [
        [member_tags(report, f, side, anchor, sites[i], tracker["units"], unit_kinds) for side in (1, 2)]
        for i, f in enumerate(fights)
    ]
    positions = [[entry[2] for entry in front] for front in rosters]
    members = [[set(entry[1]) for entry in front] for front in rosters]
    # Reject overlapping membership. A selected unit cannot assign the same
    # command to two front rosters just because their areas overlap.
    for side in (0, 1):
        duplicates = {
            tag for tag, n in Counter(tag for front in members for tag in front[side]).items() if n > 1
        }
        for i, sides in enumerate(members):
            if sides[side] & duplicates:
                sides[side].difference_update(duplicates)
                army, tracked, _, _ = rosters[i][side]
                rosters[i][side] = (
                    army, {k: v for k, v in tracked.items() if k not in duplicates}, {}, "unverified_roster",
                )
                positions[i][side] = {}
    ongoing = [front_end(report, f, end) for f in fights]
    active_fronts = sum(e > anchor for e in ongoing)
    origins = origin_keys(report, plan, fights)

    full = [event for event in commands if start < event.tick <= end]
    full_by_side = [[event for event in full if event.side == side] for side in (1, 2)]
    side_orders = [command_summary(events, start) for events in full_by_side]
    marked = destinations(full, sites, members)
    result = []
    race = [report["race"][0], report["enemy_race"][0]]
    for i, fight in enumerate(fights):
        stop = ongoing[i]
        close = min(stop, anchor + WINDOW)
        events = [event for event in full if anchor < event.tick <= close]
        sequence = [(e.tick, e.side, e.tags, e.kind, e.target, e.point) for e in events]
        source = (fight or {}).get("source") or {}
        perspective = {"protect_workers": "defend", "kill_workers": "raid"}.get(source.get("objective"))
        if not perspective:
            perspective = "field" if fight else role(plan if plan else report)
            # A combat drill may use a hall as terrain with no exposed workers.
            if perspective in {"defend", "raid"} and report["scoring_mode"] == "combat":
                defender = int(perspective == "raid")
                if not rosters[i][defender][0].keys() & WORKER_NAMES:
                    perspective = "field"
        if report["scoring_mode"] == "non-combat":
            perspective = "field"
        reverse = {"defend": "raid", "raid": "defend", "field": "field"}[perspective]
        context = {
            "front": i + 1, "site": sites[i], "source": source,
            "origin_keys": origins, "active_fronts": active_fronts,
            "start": start, "decision_loop": anchor, "end": stop,
            "window_end": close, "window_loops": max(0, close - anchor), "validity": validity,
            "outcome": roster_outcome(report, fight),
        }
        views = []
        for side, own_role in enumerate((perspective, reverse), 1):
            ours, theirs = positions[i][side - 1], positions[i][2 - side]
            army, tracked, _, method = rosters[i][side - 1]
            opening_orders = [event for event in events if event.side == side]
            full_orders = [event for event in full_by_side[side - 1] if event.tick <= stop]
            worker_contact = own_role in {"defend", "raid"}
            early = front_orders(opening_orders, tracked, marked, i, anchor, worker_contact)
            local = front_orders(full_orders, tracked, marked, i, start, worker_contact)
            damage = (fight or {}).get("first_damage")
            if damage is None and local["commands"] == 0:
                # Weapon telemetry is P1-only in these report versions.
                if not fight and side == 1:
                    damage = next((
                        data.get("first_rise_loop")
                        for data in report.get("p1_weapon_activity", {}).values()
                        if data.get("first_rise_loop") is not None
                    ), None)
            views.append({
                "side": side, "bot": report[f"p{side}_bot"], "role": own_role,
                "match": f"{race[side - 1]}v{race[2 - side]}",
                "roster": army, "roster_source": method, "tracked_tags": sorted(tracked),
                "status": front_status(
                    local, command_summary(full_orders, start), army, method, report["scoring_mode"], side, damage,
                ),
                "opening_status": (
                    front_status(early, command_summary(opening_orders, anchor), army, method,
                                 report["scoring_mode"], side, damage)
                    if close > anchor else "no_window"
                ),
                "full": local, "opening": early,
                "evidence": evidence(ours, theirs, sequence, side) if close > anchor else None,
                "after": consequences(tracker["events"], anchor, side, ours, theirs)
                if close == anchor + WINDOW and ours and theirs else None,
            })
        if catalog is not None:
            for i_view, view in enumerate(views):
                view["pro"] = pro_comparison(catalog, report, plan, view, views[1 - i_view], context, peer_limit)
        result.append(context | {"sides": views})
    return side_orders, result


def resolve_replay(status, report, paths):
    # A receipt reference wins over other artifacts only when it is unique.
    named = [report.get("fight_replay"), status.get("replay")]
    names = {Path(p).name for p in named if p}
    if len(names) > 1:
        return None, "evidence_mismatch"
    if not paths:
        return None, "missing_replay"
    candidates = [path for path in paths if not names or path.name in names]
    if not candidates:
        return None, "missing_replay"
    if len(candidates) > 1:
        return None, "ambiguous_replay"
    return candidates[0], None


def controller_evidence(report):
    first = report.get("p1_ability_accepted")
    second = report.get("rival_accepted")
    p1_accepted = (
        sum(first.values())
        if isinstance(first, dict) and all(type(value) is int and value >= 0 for value in first.values())
        else None
    )
    p2_accepted = second if type(second) is int and second >= 0 else None
    return {
        "accepted_commands": [p1_accepted, p2_accepted],
        "live_pair_verified": bool(
            report.get("opponent_mode") == "self"
            and report.get("p1_bot") not in (None, "", "MicroDummy")
            and report.get("p2_bot") not in (None, "", "MicroDummy")
            and report.get("challenger") in (None, report.get("p1_bot"))
            and report.get("rival_sha256")
        ),
    }


def qualify(row):
    controller = row.get("controllers", {})
    accepted = controller.get("accepted_commands", [None, None])
    mode = row.get("scoring_mode", row.get("runner", {}).get("mode"))
    checks = {
        "status": "excluded", "eligible": False, "reasons": [],
        "accepted_commands": accepted,
        "combat_fronts": 0, "qualified_fronts": 0, "fronts_failing_gate": [],
    }
    reasons = checks["reasons"]
    if mode == "non-combat":
        checks["status"] = "noncombat"
        reasons.append("noncombat_diagnostic")
    if row["audit_status"] != "audited":
        reasons.append(row["audit_status"])
    if reasons:
        return checks

    if row.get("validity") != "finished":
        reasons.append(row.get("validity") or "unverified_validity")
    if row.get("two_base_valid") is False:
        reasons.append("two_base_pressure_unverified")
    if not controller.get("live_pair_verified"):
        reasons.append("unverified_live_controllers")
    for slot, count in enumerate(accepted, 1):
        if not count:
            reasons.append(f"p{slot}_no_accepted_commands" if count == 0 else f"p{slot}_missing_accept_receipt")

    fronts = row.get("fronts", [])
    if not fronts:
        reasons.append("no_combat_fronts")
    for front in fronts:
        active = front["end"] > front["start"]
        checks["combat_fronts"] += active
        sides = []
        for view in front["sides"]:
            count = view["full"]["tactical_orders"]
            blockers = []
            if not view["roster"]:
                blockers.append("no_starting_actors")
            elif view["roster_source"] == "unverified_roster":
                blockers.append("unverified_starting_actors")
            if not count:
                blockers.append("no_local_tactical_orders")
            sides.append({"side": view["side"], "tactical_orders": count, "reasons": blockers})

        qualified = active and len(sides) == 2 and not any(side["reasons"] for side in sides)
        front["training"] = {
            "status": "qualified" if qualified else "excluded" if active else "inactive",
            "eligible": qualified,
            "sides": sides,
        }
        if qualified:
            checks["qualified_fronts"] += 1
        else:
            checks["fronts_failing_gate"].append(front["front"])
    if checks["fronts_failing_gate"]:
        reasons.append("one_or_more_fronts_failed")
    if not reasons:
        checks.update(status="qualified", eligible=True)
    return checks


def audit(task):
    row = inspect_attempt(task)
    row["training"] = qualify(row)
    return row


def inspect_attempt(task):
    base, folder, paths, pro_path, peer_limit, unit_kinds = task
    try:
        status = read(folder / "status.json")
        base["runner"] = status
        if status.get("state") != "recorded":
            return base | {"audit_status": "not_recorded"}
        if not (folder / "arena.json").is_file():
            return base | {"audit_status": "missing_arena"}
        report = named_scenario(folder / "arena.json", status["case"])
        case_file = folder / "case.json"
        plan = named_scenario(case_file, status["case"]) if case_file.is_file() else {}
        base["case"] = report["id"]
        base["scoring_mode"] = report["scoring_mode"]
        base["controllers"] = controller_evidence(report)
        wanted = [status["first"], status["second"]]
        start, end = report["start_loop"], report["end_loop"]
        if not isinstance(start, int) or not isinstance(end, int):
            return base | {"audit_status": "missing_arena_window"}
        if (
            wanted != [report["p1_bot"], report["p2_bot"]]
            or report.get("duel_seed") != status.get("seed")
            or (start, end) != (status.get("start"), status.get("end"))
        ):
            return base | {"audit_status": "evidence_mismatch", "detail": "Status and arena receipt disagree"}
        path, problem = resolve_replay(status, report, paths)
        if problem:
            return base | {"audit_status": problem}
        return inspect_recording(base, report, plan, path, unit_kinds, pro_catalog(pro_path), peer_limit)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        return base | {"audit_status": "input_error", "detail": f"{type(exc).__name__}: {exc}"}


def inspect_recording(base, report, plan, path, unit_kinds, catalog=None, peer_limit=0):
    start, end = report["start_loop"], report["end_loop"]
    wanted = [report["p1_bot"], report["p2_bot"]]
    if not isinstance(start, int) or not isinstance(end, int):
        return base | {"audit_status": "missing_arena_window"}
    base["replay"] = str(path)
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    base["replay_sha256"] = digest
    if report.get("fight_replay_sha256") not in (None, digest):
        return base | {"audit_status": "evidence_mismatch", "detail": "Arena replay SHA-256 disagrees"}
    try:
        build, elapsed, names, commands, tracker = open_replay(path, end)
    except Exception as exc:
        return base | {"audit_status": "decode_error", "detail": f"{type(exc).__name__}: {exc}"}
    base.update(replay_build=build, replay_elapsed_loops=elapsed, replay_players=names)
    if wanted != names or elapsed < end:
        return base | {"audit_status": "evidence_mismatch", "detail": "Replay names or duration disagree"}
    if commands is None:
        return base | {"audit_status": "unsupported_commands"}
    if (
        report["win_type"] == "invalid_setup"
        or (report.get("concurrent") or {}).get("valid") is False
        or displaced_start(report, plan)
    ):
        validity = "invalid_setup"
    elif (
        report["end_reason"] in {"early_match_end", "error", "timeout"}
        or report["win_type"] in {"error", "timeout"} or end <= start or report.get("error")
    ):
        validity = "incomplete_run"
    elif report["end_reason"] == "no_damage_stalemate":
        validity = "no_damage_stalemate"
    else:
        validity = "finished"

    sides, fronts = audit_fronts(report, plan, commands, tracker, validity, catalog, peer_limit, unit_kinds)
    return base | {
        "audit_status": "audited", "validity": validity, "scoring_mode": report["scoring_mode"],
        "start": start, "end": end, "scenario_source": report.get("source"),
        "two_base_valid": report.get("two_base_valid"),
        "pro_corpus_games": catalog.games if catalog is not None else None,
        "sides": sides, "fronts": fronts,
    }


def qualify_batch(report_path, catalog_path, unit_kinds=None):
    report = read(report_path)
    plans = {row["id"]: row for row in read(catalog_path)["scenarios"]}
    replays = report_path.parent / "replays"
    qualifications = {}
    for row in report["scenarios"]:
        sid = row["id"]
        plan = plans[sid]
        if row.get("scoring_mode") == "non-combat" or not (
            row.get("rival_sha256") and (plan.get("fights") or row.get("concurrent"))
        ):
            continue
        inspected = {
            "case": sid, "scoring_mode": row.get("scoring_mode"),
            "controllers": controller_evidence(row),
        }
        replay_name = row.get("fight_replay")
        recorded_fronts = (row.get("concurrent") or {}).get("fights") or []
        planned_fronts = plan.get("fights") or []
        if not recorded_fronts or len(recorded_fronts) != len(planned_fronts):
            inspected["audit_status"] = "missing_or_inconsistent_fronts"
        elif not replay_name or not row.get("fight_replay_sha256"):
            inspected["audit_status"] = "missing_replay_receipt"
        else:
            path = replays / Path(replay_name).name
            try:
                if unit_kinds is None:
                    unit_kinds = runner_unit_kinds(default_runner())
                inspected = inspect_recording(inspected, row, plan, path, unit_kinds)
            except FileNotFoundError:
                inspected["audit_status"] = "missing_replay"
            except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
                inspected.update(audit_status="input_error", detail=f"{type(exc).__name__}: {exc}")
        training = qualify(inspected)
        qualifications[sid] = training | {
            "audit_status": inspected["audit_status"], "replay_sha256": inspected.get("replay_sha256"),
            "detail": inspected.get("detail"),
            "fronts": [f["training"] for f in inspected.get("fronts", []) if "training" in f],
        }
    return qualifications


def existing_rows(file):
    newest = {}
    file.seek(0)
    size = file.seek(0, 2)
    file.seek(0)
    while line := file.readline():
        if not line.strip():
            if file.tell() == size and not line.endswith(b"\n"):
                file.truncate(size - len(line))
            continue
        try:
            row = json.loads(line)
        except ValueError:
            if file.tell() != size or line.endswith(b"\n"):
                raise
            # The previous process stopped in the middle of its final write.
            file.truncate(size - len(line))
            break
        newest[row["root"], row["run"]] = row
        if file.tell() == size and not line.endswith(b"\n"):
            file.write(b"\n")
    return newest


def discover(root, groups):
    paths = sorted(root.glob("*/*/status.json"))
    return [path for path in paths if not groups or path.parent.parent.name in groups]


def default_runner():
    sibling = HERE / "live-arena.py"
    return sibling if sibling.is_file() else TOOLS / "sc2-tactics-arena.py"


def decoder_libraries(runner):
    for parent in runner.parents:
        candidate = parent / "pylibs"
        if (candidate / "mpyq.py").is_file() and (candidate / "s2protocol").is_dir():
            sys.path.append(str(candidate))
            return


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    inputs = cli.add_mutually_exclusive_group(required=True)
    inputs.add_argument("--root", type=Path, help="Batch root with GROUP/ID/status.json")
    inputs.add_argument("--arena-report", type=Path, help="Worker arena JSON to qualify for practice")
    cli.add_argument("--catalog", type=Path, help="Frozen scenario catalog for --arena-report")
    cli.add_argument("--runner", type=Path, default=default_runner(), help="Arena script supplying unit IDs")
    cli.add_argument("--runner-sha256", help="Require the supplied arena script digest")
    cli.add_argument("--pro", type=Path, help="Gzipped local pro contact index for --root")
    cli.add_argument("--out", type=Path, required=True, help="Resumable JSONL ledger")
    cli.add_argument("--group", action="append", help="Only examine this directory name")
    cli.add_argument("--run", action="append", metavar="GROUP/ID")
    cli.add_argument("--jobs", choices=(1, 2), type=int, default=1)
    cli.add_argument("--limit", type=int, help="Process at most this many pending attempts")
    cli.add_argument("--peer-limit", type=int, choices=range(0, 21), default=3)
    cli.add_argument("--force", action="store_true", help="Revisit cached attempts in the selection")
    opts = cli.parse_args()

    runner = opts.runner.resolve()
    decoder_libraries(runner)
    try:
        unit_kinds = runner_unit_kinds(runner, opts.runner_sha256)
    except (OSError, ValueError, SyntaxError) as exc:
        cli.error(str(exc))
    if opts.arena_report:
        if opts.catalog is None or opts.pro is not None:
            cli.error("--arena-report requires --catalog")
        result = qualify_batch(opts.arena_report, opts.catalog, unit_kinds)
        opts.out.write_text(json.dumps(result, sort_keys=True) + "\n", encoding="utf-8")
        return
    if opts.pro is None or opts.catalog is not None:
        cli.error("--root requires --pro")
    root = opts.root.resolve()
    pro = opts.pro.resolve()
    if not root.is_dir() or not pro.is_file():
        cli.error("Missing live root or local pro index")
    if opts.limit is not None and opts.limit < 1:
        cli.error("--limit must be positive")
    paths = discover(root, opts.group)
    wanted = set(opts.run or [])
    if wanted:
        paths = [p for p in paths if p.parent.relative_to(root).as_posix() in wanted]
        if wanted != {p.parent.relative_to(root).as_posix() for p in paths}:
            cli.error("A requested run is missing a status.json or falls outside --group")

    deps = [Path(__file__), runner]
    deps.extend(Path(sys.modules[name].__file__) for name in (
        "choice_contacts", "clips", "replay_fronts", "drill_comparison",
        "league_practice", "pair_events", "replay_commands", "spell_timeline",
    ))
    signature_settings = [SCHEMA, str(pro), file_stamp(pro), opts.peer_limit, *map(file_stamp, deps)]
    opts.out.parent.mkdir(parents=True, exist_ok=True)
    with opts.out.open("a+b") as output:
        try:
            fcntl.flock(output, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            cli.error("The JSONL ledger is already open for audit")
        latest = existing_rows(output)
        tasks = []
        for path in paths:
            folder = path.parent
            key = folder.relative_to(root).as_posix()
            try:
                status = read(path)
            except (OSError, ValueError):
                status = {}
            replays = get_replays(folder, status)
            signature = identity_signature(folder, replays, signature_settings)
            if opts.force or latest.get((str(root), key), {}).get("inputs") != signature:
                item = {
                    "schema": SCHEMA, "root": str(root), "run": key, "group": folder.parent.name,
                    "inputs": signature, "status_path": str(path),
                }
                tasks.append((item, folder, replays, pro, opts.peer_limit, unit_kinds))
        pending = len(tasks)
        tasks = tasks[:opts.limit]
        statuses = Counter()
        qualifications = Counter()

        def write(rows):
            for row in rows:
                root_key = row["root"], row["run"]
                latest[root_key] = row
                statuses[row["audit_status"]] += 1
                qualifications[row["training"]["status"]] += 1
                output.write((json.dumps(row, separators=(",", ":"), sort_keys=True) + "\n").encode())
                output.flush()
                if statuses.total() % 100 == 0:
                    print(f"Audited {statuses.total()} of {len(tasks)} pending", file=sys.stderr, flush=True)

        if opts.jobs == 2 and len(tasks) > 1:
            with ProcessPoolExecutor(2) as pool:
                write(pool.map(audit, tasks, chunksize=2))
        else:
            write(map(audit, tasks))
    seen = [latest.get((str(root), path.parent.relative_to(root).as_posix())) for path in paths]
    audited = sum(row is not None and row["audit_status"] == "audited" for row in seen)
    print(json.dumps({
        "discovered": len(paths), "reused": len(paths) - pending, "updated": len(tasks),
        "still_pending": pending - len(tasks), "audited_in_selection": audited,
        "updated_statuses": statuses, "updated_training": qualifications, "output": str(opts.out.resolve()),
    }))


if __name__ == "__main__":
    main()
