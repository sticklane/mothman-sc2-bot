"""Audit natural Shield Battery support and Reaper defense in saved PvT reports."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from pair_timeline import NATURAL_RADIUS, REAPER, STALKER, local_timeline
from raid_defense_review import DEFENDERS, PROBE
from reinforcement_review import replay, trace

PYLON, BATTERY = 60, 1910
BUILD = {881: "Pylon", 895: "ShieldBattery"}


def support_orders(frames, center):
    rows = []
    for frame in frames:
        for cmd in frame["commands"]:
            point = cmd.get("point")
            if cmd["code"] != 1 or cmd["ability"] not in BUILD or point is None:
                continue
            distance = math.dist(center, point)
            if distance <= NATURAL_RADIUS:
                rows.append(
                    {
                        "tick": frame["tick"],
                        "kind": BUILD[cmd["ability"]],
                        "position": point,
                        "nexus_distance": round(distance, 3),
                    }
                )
    return rows


def tracker_identity(event):
    return (event["m_unitTagIndex"] << 18) | event["m_unitTagRecycle"]


def battery_completions(events, player):
    completed = {}
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        if (
            kind in ("SUnitInitEvent", "SUnitBornEvent")
            and event.get("m_controlPlayerId") == player
            and event.get("m_unitTypeName") == b"ShieldBattery"
        ):
            completed[tracker_identity(event)] = (
                event["_gameloop"] if kind == "SUnitBornEvent" else None
            )
        elif kind == "SUnitDoneEvent" and (tag := tracker_identity(event)) in completed:
            completed[tag] = event["_gameloop"]
    return completed


def tracker_summary(match, parsed, center, probe_tags, contact):
    if parsed is None:
        return None
    game, events = parsed
    player = match["player_id"]
    buildings = []
    for start, owner, name, x, y, completed, died, *_ in game["buildings"]:
        if (
            owner == player
            and name in BUILD.values()
            and math.dist(center, (x, y)) <= NATURAL_RADIUS
        ):
            buildings.append(
                {
                    "kind": name,
                    "started": start,
                    "completed": completed,
                    "died": died,
                    "tracker_position": [x, y],
                    "nexus_distance": round(math.dist(center, (x, y)), 3),
                }
            )
    credited = [
        {"tick": tick, "kind": name}
        for tick, owner, name, x, y, _, _ in game["kills"]
        if owner == player
        and name in {"Probe", "Nexus"}
        and None not in (x, y)
        and math.dist(center, (x, y)) <= NATURAL_RADIUS
    ]
    # The native wire adds a high bit to the tracker index/recycle identity.
    identities = {tag & 0xFFFFFFFF for tag in probe_tags}
    known, deaths = set(), {}
    for event in events:
        if "m_unitTagIndex" not in event:
            continue
        tag = tracker_identity(event)
        if tag not in identities:
            continue
        if (
            event["_event"].endswith(".SUnitBornEvent")
            and event.get("m_controlPlayerId") == player
            and event.get("m_unitTypeName") == b"Probe"
        ):
            known.add(tag)
        if event["_event"].endswith(".SUnitDiedEvent"):
            deaths[tag] = event["_gameloop"]
    survival = None
    if contact is not None:
        end = match["end_tick"]
        survival = {
            "tracked_at_contact": len(known),
            "unmatched_at_contact": len(identities - known),
            "surviving_at_plus_448": (
                sum(deaths.get(tag, end + 1) > contact + 448 for tag in known)
                if end >= contact + 448
                else None
            ),
            "surviving_at_end": sum(deaths.get(tag, end + 1) > end for tag in known),
        }
    return {
        "buildings": buildings,
        "credited_site_losses": credited,
        "contact_probe_cohort": survival,
    }


def follow_stalkers(rows, frame, stalkers, batteries, powered):
    """Record visible positions and accepted orders independently of order inference."""
    tick = frame["tick"]
    queues = dict(frame.get("queued", ()))
    for u in stalkers:
        tag = u[0]
        state = {
            "tick": tick,
            "position": u[3:5],
            "health_plus_shields": u[5],
            "cooldown": u[6],
            "observed_unit_target": u[7],
            "observed_queue_abilities": queues.get(tag),
        }
        row = rows.setdefault(
            tag,
            {
                "tag": tag,
                "first_observation": state,
                "last_observation": None,
                "first_accepted_orders": [],
                "first_observed_unit_target": None,
                "internal_observation_gaps": [],
                "closest_observed_battery": None,
                "closest_powered_completed_battery": None,
                "first_within_six_of_powered_completed_battery": None,
                "first_vital_drop_before_or_at_entry": None,
            },
        )
        previous = row["last_observation"]
        if previous and previous["tick"] != tick - 4:
            row["internal_observation_gaps"].append(
                {"from_tick": previous["tick"] + 4, "through_tick": tick - 4}
            )
        for label, candidates in (
            ("closest_observed_battery", batteries),
            ("closest_powered_completed_battery", powered),
        ):
            nearest = min(
                ((math.dist(u[3:5], b[3:5]), other) for other, b in candidates.items()),
                default=None,
            )
            if nearest is None:
                continue
            distance, battery_tag = nearest
            sample = {
                "tick": tick,
                "battery_tag": battery_tag,
                "center_distance": distance,
            }
            if row[label] is None or distance < row[label]["center_distance"]:
                row[label] = sample
            if (
                label == "closest_powered_completed_battery"
                and distance <= 6
                and row["first_within_six_of_powered_completed_battery"] is None
            ):
                row["first_within_six_of_powered_completed_battery"] = sample
        entry = row["first_within_six_of_powered_completed_battery"]
        if (
            row["first_vital_drop_before_or_at_entry"] is None
            and (entry is None or entry["tick"] == tick)
            and previous is not None
            and previous["tick"] == tick - 4
            and previous["health_plus_shields"] > u[5]
        ):
            row["first_vital_drop_before_or_at_entry"] = {
                **state,
                "previous_health_plus_shields": previous["health_plus_shields"],
            }
        if u[7] is not None and row["first_observed_unit_target"] is None:
            row["first_observed_unit_target"] = {"tick": tick, "target": u[7]}
        row["last_observation"] = state

    for command in frame["commands"]:
        if command["code"] != 1 or command["ability"] is None:
            continue
        order = {
            key: command.get(key)
            for key in ("ability", "point", "target", "queue", "source")
        }
        for tag in command["tags"]:
            row = rows.get(tag)
            if row is None or row["last_observation"]["tick"] != tick:
                continue
            accepted = row["first_accepted_orders"]
            if len(accepted) < 3 and all(
                {k: old[k] for k in order} != order for old in accepted
            ):
                accepted.append({"tick": tick, **order})


def reaper_volleys(frames, center, contact):
    """Use adjacent observations only. Attribute cooldown rises to sampled targets."""
    if contact is None:
        return None
    rises = []
    counts = Counter()
    low = {}
    previous = {}
    previous_tick = None
    for frame in frames:
        tick = frame["tick"]
        if not contact - 4 <= tick <= contact + 448 or "units" not in frame:
            continue
        units = {u[0]: u for u in frame["units"] if u[5] > 0}
        nearby = {
            tag
            for tag, unit in units.items()
            if math.dist(center, unit[3:5]) <= NATURAL_RADIUS
        }
        if tick >= contact:
            for tag, unit in units.items():
                if unit[1] or unit[2] != STALKER:
                    continue
                target_tag = unit[7]
                old = previous.get(tag) if previous_tick == tick - 4 else None
                if (
                    tag not in nearby
                    and (old is None or math.dist(center, old[3:5]) > NATURAL_RADIUS)
                    and target_tag not in nearby
                ):
                    continue
                if old is None or old[6] is None or unit[6] is None:
                    counts["unavailable_comparisons"] += 1
                    continue
                counts["adjacent_comparisons"] += 1
                if unit[6] <= max(old[6], 0) + 0.05:
                    continue
                target = units.get(target_tag)
                known = target is not None and target[1]
                local_reaper = known and target[2] == REAPER and target_tag in nearby
                outcome = (
                    "visible_local_reaper"
                    if local_reaper
                    else "other_observed_target"
                    if target is not None
                    else "unknown_target"
                )
                counts[outcome] += 1
                row = {
                    "tick": tick,
                    "stalker_tag": tag,
                    "target_tag": target_tag,
                    "previous_target_tag": old[7],
                    "target_class": outcome,
                    "cooldown_before": old[6],
                    "cooldown_after": unit[6],
                }
                if local_reaper:
                    row["target_vitals"] = target[5]
                    prior_target = previous.get(target_tag)
                    row["previous_target_vitals"] = (
                        prior_target[5] if prior_target else None
                    )
                    if target[5] <= 13:
                        low.setdefault(target_tag, []).append(row)
                rises.append(row)
        previous, previous_tick = units, tick

    groups = []
    for target, events in sorted(low.items()):
        start = 0
        while start < len(events):
            stop = start + 1
            while (
                stop < len(events) and events[stop]["tick"] - events[start]["tick"] <= 8
            ):
                stop += 1
            if len({row["stalker_tag"] for row in events[start:stop]}) >= 2:
                groups.append(
                    {
                        "reaper_tag": target,
                        "samples": [
                            {
                                "tick": row["tick"],
                                "stalker_tag": row["stalker_tag"],
                                "target_vitals": row["target_vitals"],
                            }
                            for row in events[start:stop]
                        ],
                    }
                )
            start = stop
    return {
        "from_tick": contact,
        "through_tick": contact + 448,
        "adjacent_comparisons": counts["adjacent_comparisons"],
        "unavailable_comparisons": counts["unavailable_comparisons"],
        "cooldown_rises": len(rises),
        "visible_local_reaper_rises": counts["visible_local_reaper"],
        "other_observed_target_rises": counts["other_observed_target"],
        "unknown_target_rises": counts["unknown_target"],
        "rises": rises,
        "possible_wasted_volley_groups": groups,
        "evidence_limits": (
            "Cooldown rises and current order targets are sampled every four loops. "
            "A rise can reflect an attack between samples, and the visible target can have changed. "
            "Current target vitals combine health and shields and can already reflect damage. "
            "Groups require different Stalkers sampling the same Reaper with "
            "at most 13 combined health and shields within eight loops. "
            "They do not establish hits, lethal damage, or wasted shots."
        ),
    }


def summarize(match):
    if (match.get("race"), match.get("opponent"), match.get("guard_expansion")) != (
        "Protoss",
        "Terran",
        True,
    ):
        return {"status": "skipped", "reason": "expected a native PvT expansion guard"}
    if not match.get("study"):
        return {"status": "skipped", "reason": "study unavailable"}
    frames = trace(match)
    natural = match.get("expansion_base")
    center, contact_info, _ = local_timeline(frames, natural)
    if center is None:
        return {"status": "skipped", "reason": "natural Nexus was not observed"}
    contact = contact_info["tick"] if contact_info else None
    parsed = replay(match) if match.get("replay_path") else None
    completed = battery_completions(parsed[1], match["player_id"]) if parsed else {}
    structures = {}
    operational = Counter()
    operational_energies = []
    battery = Counter()
    energies = []
    previous_energy = {}
    first_power = first_drop = None
    drops = 0.0
    recovery = Counter()
    first_recovery = {}
    coverage = Counter()
    support_gap = 0
    longest = None
    proximity = Counter()
    approaches = {}
    observed_ticks = []
    snapshots = {}
    cohort = set()
    previous_tick, previous = None, {}
    gap = 0
    for frame in frames:
        if "units" not in frame:
            continue
        tick = frame["tick"]
        observed_ticks.append(tick)
        local = {
            u[0]: u
            for u in frame["units"]
            if u[5] > 0 and math.dist(center, u[3:5]) <= NATURAL_RADIUS
        }
        allies = {tag: u for tag, u in local.items() if not u[1]}
        pylons = [u for u in frame["units"] if not u[1] and u[2] == PYLON and u[5] > 0]
        for tag, u in allies.items():
            if u[2] not in (PYLON, BATTERY) or tag in structures:
                continue
            row = {
                "tag": tag,
                "kind": u[2],
                "first_seen": tick,
                "position": u[3:5],
                "nexus_distance": round(math.dist(center, u[3:5]), 3),
            }
            if u[2] == BATTERY:
                row["nearest_observed_pylon_distance"] = min(
                    (round(math.dist(u[3:5], p[3:5]), 3) for p in pylons), default=None
                )
            structures[tag] = row
        ready, completed_ready, completed_powered = {}, {}, {}
        for tag, powered, energy in frame.get("batteries", ()):
            if tag not in allies or allies[tag][2] != BATTERY:
                continue
            identity = tag & 0xFFFFFFFF
            if identity in completed:
                operational["tracker_matched_samples"] += 1
                finished = completed[identity]
                if finished is not None and tick >= finished:
                    operational["completed_samples"] += 1
                    operational["known_power_samples"] += isinstance(powered, bool)
                    operational["powered_samples"] += powered is True
                    if powered is True:
                        completed_powered[tag] = allies[tag]
                    if energy is not None:
                        operational_energies.append(energy)
                        operational["positive_energy_samples"] += energy > 0
                        operational["powered_with_energy_samples"] += (
                            powered is True and energy > 0
                        )
                        if powered is True:
                            completed_ready[tag] = energy
                else:
                    operational["without_completion_by_sample"] += 1
            battery["samples"] += 1
            battery["known_power_samples"] += isinstance(powered, bool)
            battery["powered_samples"] += powered is True
            if energy is not None:
                energies.append(energy)
                if powered is True:
                    ready[tag] = energy
                    if first_power is None:
                        first_power = tick
                    if (
                        previous_tick == tick - 4
                        and previous_energy.get(tag, energy) > energy
                    ):
                        drops += previous_energy[tag] - energy
                        if first_drop is None:
                            first_drop = tick
                battery["positive_energy_samples"] += energy > 0
                battery["powered_with_energy_samples"] += powered is True and energy > 0
        follow_stalkers(
            approaches,
            frame,
            [u for u in frame["units"] if not u[1] and u[2] == STALKER and u[5] > 0],
            {tag: u for tag, u in allies.items() if u[2] == BATTERY},
            completed_powered,
        )
        previous_energy = ready
        probes = {tag for tag, u in allies.items() if u[2] == PROBE}
        defenders = {tag for tag, u in allies.items() if u[2] in DEFENDERS}
        visible = sum(u[1] and u[2] == REAPER for u in local.values())
        # Measure center distance only. Missing power/energy or discontinuous
        # observations must break the interval, even if a later frame agrees.
        if completed_ready and contact is not None and tick >= contact:
            nearby = {
                u[0]
                for u in frame["units"]
                if not u[1]
                and u[2] == STALKER
                and u[5] > 0
                and any(
                    math.dist(u[3:5], allies[tag][3:5]) <= 6 for tag in completed_ready
                )
            }
            proximity["powered_samples"] += 1
            proximity["no_stalker_samples"] += not nearby
            proximity["two_or_more_stalker_samples"] += len(nearby) >= 2
            proximity["no_stalker_with_visible_reaper_samples"] += (
                not nearby and visible > 0
            )
            support_gap = (
                (support_gap if previous_tick == tick - 4 else 0) + 1
                if not nearby
                else 0
            )
            if support_gap and (longest is None or support_gap > longest["samples"]):
                longest = {
                    "first": tick - 4 * (support_gap - 1),
                    "last": tick,
                    "samples": support_gap,
                }
        else:
            support_gap = 0
        if tick == contact:
            cohort = probes
        in_contact_window = contact is not None and contact <= tick <= contact + 448
        if in_contact_window:
            coverage["samples"] += 1
            coverage["no_defender_samples"] += not defenders
            coverage["visible_reaper_samples"] += visible > 0
            has_gap = visible > 0 and not defenders
            coverage["visible_reaper_without_defender_samples"] += has_gap
            gap = (gap if previous_tick == tick - 4 else 0) + 1 if has_gap else 0
            coverage["longest_visible_reaper_gap_samples"] = max(
                gap, coverage["longest_visible_reaper_gap_samples"]
            )
            if previous_tick == tick - 4:
                for label, tags in (("probe", probes), ("defender", defenders)):
                    for tag in sorted(tags):
                        if tag in previous and allies[tag][5] > previous[tag][5]:
                            recovery[label] += 1
                            first_recovery.setdefault(
                                label,
                                {
                                    "tick": tick,
                                    "tag": tag,
                                    "gain": round(allies[tag][5] - previous[tag][5], 3),
                                },
                            )
        if tick == match["end_tick"] or (
            in_contact_window and (tick - contact) in (0, 224, 448)
        ):
            snapshots[str(tick)] = {
                "observed_probes": len(probes),
                "observed_defenders": len(defenders),
                "visible_reapers": visible,
                "nexus_observed": natural in allies,
                "powered_battery_energy": list(ready.values())
                if frame.get("batteries")
                else None,
                "completed_powered_battery_energy": list(completed_ready.values())
                if parsed is not None
                and frame.get("batteries")
                and all(
                    (tag & 0xFFFFFFFF) in completed
                    and (powered is False or (powered is True and energy is not None))
                    for tag, powered, energy in frame["batteries"]
                    if tag in allies and allies[tag][2] == BATTERY
                )
                else None,
            }
        previous_tick, previous = tick, allies
    for row in approaches.values():
        last_tick = row["last_observation"]["tick"]
        row["first_frame_without_stalker_after_last_observation"] = next(
            (tick for tick in observed_ticks if tick > last_tick),
            None,
        )
        for key in (
            "closest_observed_battery",
            "closest_powered_completed_battery",
            "first_within_six_of_powered_completed_battery",
        ):
            if row[key] is not None:
                row[key]["center_distance"] = round(row[key]["center_distance"], 3)
    return {
        "status": "ok",
        "natural": {"tag": natural, "center": center, "radius": NATURAL_RADIUS},
        "first_contact_tick": contact,
        "stalker_approaches": list(approaches.values()),
        "reaper_volleys": reaper_volleys(frames, center, contact),
        "support_orders": support_orders(frames, center),
        "observed_support": list(structures.values()),
        "stalkers_within_six_after_contact": (
            {**proximity, "longest_gap": longest} if proximity else None
        ),
        "snapshots": snapshots,
        "coverage_through_contact_plus_448": dict(coverage)
        if contact is not None
        else None,
        "recovery_through_contact_plus_448": {
            "combined_vital_increase_samples": dict(recovery),
            "first": first_recovery,
        }
        if contact is not None
        else None,
        "battery_telemetry": (
            {
                **battery,
                "first_powered_energy_observation": first_power,
                "first_powered_energy_drop": first_drop,
                "sum_powered_energy_drops": round(drops, 3)
                if first_power is not None
                else None,
                "known_energy_samples": len(energies),
                "min_energy": min(energies, default=None),
                "max_energy": max(energies, default=None),
            }
            if battery
            else None
        ),
        "tracker_confirmed_battery_telemetry": (
            {
                "tracker_matched_samples": operational["tracker_matched_samples"],
                "unmatched_samples": battery["samples"]
                - operational["tracker_matched_samples"],
                "without_completion_by_sample": operational[
                    "without_completion_by_sample"
                ],
                "completed_samples": operational["completed_samples"],
                "known_power_samples": operational["known_power_samples"],
                "powered_samples": operational["powered_samples"],
                "known_energy_samples": len(operational_energies),
                "positive_energy_samples": operational["positive_energy_samples"],
                "powered_with_energy_samples": operational[
                    "powered_with_energy_samples"
                ],
                "min_energy": min(operational_energies, default=None),
                "max_energy": max(operational_energies, default=None),
            }
            if parsed is not None and operational["tracker_matched_samples"]
            else None
        ),
        "battery_buff_samples": None,
        "replay_tracker": tracker_summary(match, parsed, center, cohort, contact),
        "evidence_limits": "A rise in health plus shields does not identify its source. Energy drops compare adjacent powered samples, including any regeneration. Raw Battery telemetry can include construction. Tracker-confirmed telemetry joins the ownership and full tracker identity and counts samples at or after completion. It excludes unmatched samples. Stalker distances use unit centers. An absent Stalker sample does not identify what happened to it. The study does not expose Battery buffs.",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    if len(args.reports) > 2:
        parser.error("expected one or two reports")
    try:
        print(
            json.dumps(
                [
                    {"report": str(path), **summarize(json.loads(path.read_text()))}
                    for path in args.reports
                ],
                indent=2,
            )
        )
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
