"""Compare player-vision and tracker evidence in two saved native PvT studies."""

import argparse
import json
import math
from bisect import bisect_right
from pathlib import Path

from duel_review import lobby_seed
from pull_review import differences
from reinforcement_review import SETTINGS, casualties, replay, trace

NEXUS, PROBE, REAPER = 59, 84, 49
# Mobile Protoss units that can take part in a ground defense.
DEFENDERS = {4, 10, 73, 74, 75, 76, 77, 79, 80, 83, 141, 311, 495, 496, 694}
SUPPORT = {66, 82, 1910}
ATTACK = {23, 3674}


def nearest(point, sites, radius):
    distance, tag = min(
        ((math.dist(point, xy), tag) for tag, xy in sites.items()),
        default=(math.inf, None),
    )
    return tag if distance <= radius else None


def describe(unit):
    tag, _, kind, x, y, hp, cooldown, _ = unit
    return {
        "tag": tag,
        "kind": kind,
        "position": [x, y],
        "health_plus_shields": hp,
        "cooldown": cooldown,
    }


def rate_samples(events, player):
    rows = []
    for event in events:
        if (
            not event["_event"].endswith(".SPlayerStatsEvent")
            or event["m_playerId"] != player
        ):
            continue
        stats = event["m_stats"]
        rows.append(
            {
                "tick": event["_gameloop"],
                "mineral_collection_rate": stats.get(
                    "m_scoreValueMineralsCollectionRate"
                ),
                "vespene_collection_rate": stats.get(
                    "m_scoreValueVespeneCollectionRate"
                ),
            }
        )
    return rows


def evidence(match, sites, first_seen, radius):
    if not match.get("replay_path"):
        return None
    game, events = replay(match)
    player = match["player_id"]
    own = [row for row in game["kills"] if row[1] == player]
    local = {tag: [] for tag in sites}
    for death in own:
        point = death[3:5]
        available = {
            tag: xy for tag, xy in sites.items() if first_seen[tag] <= death[0]
        }
        if None not in point and (tag := nearest(point, available, radius)) is not None:
            local[tag].append(death)
    return {
        "game": game,
        "own": own,
        "local": local,
        "rates": rate_samples(events, player),
    }


def snapshot(tick, units, members, site):
    local = [unit for tag, unit in units.items() if members.get(tag) == site]
    return {
        "tick": tick,
        "nexus_observed": describe(units[site]) if site in units else None,
        "observed_probes": sum(not u[1] and u[2] == PROBE for u in local),
        "defenders": [describe(u) for u in local if not u[1] and u[2] in DEFENDERS],
        "support": [describe(u) for u in local if not u[1] and u[2] in SUPPORT],
        "visible_reapers": [describe(u) for u in local if u[1] and u[2] == REAPER],
    }


def damage(previous, previous_membership, unit, site, tick):
    old = previous.get(unit[0])
    if old is None or previous_membership.get(unit[0]) != site or old[5] <= unit[5]:
        return None
    return {
        "tick": tick,
        "site": site,
        "tag": unit[0],
        "before": old[5],
        "after": unit[5],
    }


def shared_sample_ticks(arms, radius):
    def first_contact(frames):
        sites = set()
        for frame in frames:
            units = frame.get("units", ())
            sites.update(tuple(u[3:5]) for u in units if not u[1] and u[2] == NEXUS)
            if any(
                math.dist(u[3:5], site) <= radius
                for u in units
                if u[1] and u[2] == REAPER
                for site in sites
            ):
                return frame["tick"]
        return None

    contact = min(
        (tick for frames in arms if (tick := first_contact(frames)) is not None),
        default=None,
    )
    observed = [
        {frame["tick"] for frame in frames if "units" in frame} for frames in arms
    ]
    common = set.intersection(*observed)
    ticks = {
        str(offset): contact + offset
        if contact is not None and contact + offset in common
        else None
        for offset in (-224, 0, 224, 448)
    }
    ticks["end"] = max(common, default=None)
    return ticks


def review_arm(match, frames, radius, shared_ticks):
    observed = [(f, {u[0]: u for u in f["units"]}) for f in frames if "units" in f]
    sites, first_seen = {}, {}
    for frame, units in observed:
        for tag, unit in units.items():
            if not unit[1] and unit[2] == NEXUS:
                sites[tag] = unit[3:5]
                first_seen.setdefault(tag, frame["tick"])
    tracker = evidence(match, sites, first_seen, radius)
    checkpoints = match.get("checkpoints", ())
    checkpoint_ticks = [row["tick"] for row in checkpoints]
    rate_ticks = [row["tick"] for row in tracker["rates"]] if tracker else []
    site_rows = {tag: {"tag": tag, "position": xy} for tag, xy in sites.items()}
    samples = {tag: {} for tag in sites}
    shared_samples = {tag: {} for tag in sites}
    common_ticks = {tick for tick in shared_ticks.values() if tick is not None}
    shared_start = min(common_ticks, default=None)
    active = {}
    previous = {}
    previous_membership = {}
    previous_tick = None
    first_contact = None
    for frame, units in observed:
        tick = frame["tick"]
        active.update({tag: xy for tag, xy in sites.items() if tag in units})
        membership = {
            tag: nearest(unit[3:5], active, radius) for tag, unit in units.items()
        }
        for site in active:
            row = site_rows[site]
            sample = snapshot(tick, units, membership, site)
            sample["defender_count"] = len(sample["defenders"])
            if tick in common_ticks:
                shared_samples[site][tick] = sample
            if sample["visible_reapers"] and "first_contact_tick" not in row:
                row["first_contact_tick"] = tick
                first_contact = tick if first_contact is None else first_contact
            if "first_contact_tick" in row:
                start = row["first_contact_tick"]
                if sample["defenders"] and "first_defender_tick" not in row:
                    row["first_defender_tick"] = tick
                for group, label in (
                    ("defenders", "first_observed_defender_damage"),
                    ("visible_reapers", "first_observed_reaper_damage"),
                ):
                    if label not in row and previous_tick == tick - 4:
                        for seen in sample[group]:
                            event = damage(
                                previous,
                                previous_membership,
                                units[seen["tag"]],
                                site,
                                tick,
                            )
                            if event is not None:
                                row[label] = event
                                break
                if tick in (start, start + 224, start + 448):
                    samples[site][str(tick - start)] = sample
                if "first_accepted_attack_on_reaper" not in row:
                    reapers = {u["tag"] for u in sample["visible_reapers"]}
                    for cmd in frame["commands"]:
                        if (
                            cmd["code"] == 1
                            and cmd["ability"] in ATTACK
                            and cmd["target"] in reapers
                        ):
                            row["first_accepted_attack_on_reaper"] = {
                                "tick": tick,
                                "command": cmd,
                            }
                            break
            if tick == match["end_tick"]:
                samples[site]["end"] = sample
        previous, previous_membership, previous_tick = units, membership, tick

    for site, row in site_rows.items():
        start = row.get("first_contact_tick")
        row["first_contact_tick"] = start
        for key in (
            "first_defender_tick",
            "first_observed_defender_damage",
            "first_observed_reaper_damage",
            "first_accepted_attack_on_reaper",
        ):
            row.setdefault(key, None)
        arrival = row.get("first_defender_tick")
        row["first_defender_delay_loops"] = (
            arrival - start if arrival is not None else None
        )
        row["samples"] = {
            key: samples[site].get(key) for key in ("0", "224", "448", "end")
        }
        row["enemy_credited_structure_losses"] = (
            [death for death in tracker["local"][site] if death[6]] if tracker else None
        )
        sampled = {sample["tick"]: sample for sample in samples[site].values()}
        sampled.update(shared_samples[site])
        for sample in sampled.values():
            tick = sample["tick"]
            idx = bisect_right(checkpoint_ticks, tick) - 1
            checkpoint = checkpoints[idx] if idx >= 0 else None
            base = (
                next(
                    (
                        base
                        for base in checkpoint.get("bases", ())
                        if base["base"] == site
                    ),
                    None,
                )
                if checkpoint is not None
                else None
            )
            sample["mining_assignments_at_checkpoint"] = (
                {**base, "tick": checkpoint["tick"]} if base is not None else None
            )
            idx = bisect_right(rate_ticks, tick) - 1
            sample["gamewide_collection_rate_at_or_before"] = (
                tracker["rates"][idx] if idx >= 0 else None
            )
            sample["enemy_credited_probe_losses_since_contact"] = (
                sum(
                    death[2] == "Probe" and start <= death[0] <= tick
                    for death in tracker["local"][site]
                )
                if tracker and start is not None
                else None
            )
        row["shared_samples"] = {}
        for key, tick in shared_ticks.items():
            sample = shared_samples[site].get(tick)
            row["shared_samples"][key] = (
                {
                    **sample,
                    "enemy_credited_probe_losses_since_shared_start": (
                        sum(
                            death[2] == "Probe" and shared_start <= death[0] <= tick
                            for death in tracker["local"][site]
                        )
                        if tracker and shared_start is not None
                        else None
                    ),
                }
                if sample is not None
                else None
            )

    trade = None
    if tracker:
        game, player, end = tracker["game"], match["player_id"], match["end_tick"]
        own, enemy = (casualties(game, side, 0, end) for side in (player, 3 - player))
        trade = {
            "lost": own,
            "inflicted": enemy,
            "net_known_replacement_value": enemy["known_replacement_value"]
            - own["known_replacement_value"],
            "enemy_credited_structure_losses": [
                death for death in tracker["own"] if death[6]
            ],
            "gamewide_collection_rates": tracker["rates"],
        }
    collected = {
        key: match.get("score", {}).get(f"collected_{key}")
        for key in ("minerals", "vespene")
    }
    return {
        "first_contact_tick": first_contact,
        "end_tick": match["end_tick"],
        "sites": list(site_rows.values()),
        "replay_tracker": trade,
        "gamewide_end_collected": collected,
    }


def review(control, candidate, *, radius=14):
    if not math.isfinite(radius) or radius <= 0:
        raise ValueError("radius must be finite and positive")
    for match in (control, candidate):
        if match.get("race") != "Protoss" or match.get("opponent") != "Terran":
            raise ValueError("expected a native Protoss versus Terran report")
        if match["study"]["start"] != 4:
            raise ValueError("expected --study-from 4")
    for key in (
        *SETTINGS,
        "siege",
        "shadow_models",
        "reinforce_models",
        "raid_sha256",
        "opponent_binary_sha256",
    ):
        if control.get(key) != candidate.get(key):
            raise ValueError(f"paired settings differ at {key}")
    frames = [trace(match) for match in (control, candidate)]
    accepted = [
        [
            {
                **frame,
                "commands": [
                    # Group ownership can change without changing the SC2 order.
                    {key: value for key, value in cmd.items() if key != "source"}
                    for cmd in frame["commands"]
                    if cmd["ability"] is not None and cmd["code"] == 1
                ],
            }
            for frame in arm
        ]
        for arm in frames
    ]
    changes = differences(*accepted)
    first = changes.get("commands")
    shared_ticks = shared_sample_ticks(frames, radius)
    before, after = (
        review_arm(match, arm, radius, shared_ticks)
        for match, arm in zip((control, candidate), frames, strict=True)
    )
    for arm, match in ((before, control), (after, candidate)):
        arm["lobby_seed"] = (
            lobby_seed(match["replay_path"]) if match.get("replay_path") else None
        )
    prefix_match = (
        all(
            changes.get(key, first["tick"] + 1) > first["tick"]
            for key in ("digest", "neutral_tags")
        )
        if first
        else None
    )
    same_lobby_seed = (
        before["lobby_seed"] is not None and before["lobby_seed"] == after["lobby_seed"]
    )
    collection_delta = {}
    for key in ("minerals", "vespene"):
        a, b = (arm["gamewide_end_collected"][key] for arm in (before, after))
        collection_delta[key] = (
            b - a
            if before["end_tick"] == after["end_tick"] and None not in (a, b)
            else None
        )
    return {
        "radius": radius,
        "shared_sample_ticks": shared_ticks,
        "evidence_limits": [
            "Nearest sites within the radius partition units and deaths. A previously observed site remains a location after its Nexus is gone.",
            "Visible Reaper counts can fall under fog. Damage is a decrease in combined health and shields on adjacent local samples and does not identify a source.",
            "Replay casualties are enemy-credited. Collection rates and final collection are gamewide. Site mining assignments come from the last recorded checkpoint and do not measure deliveries.",
        ],
        "first_differences": changes,
        "matched_through_first_accepted_order_change": prefix_match,
        "same_verified_lobby_seed": same_lobby_seed,
        "comparison": "matched prefix and seed"
        if (
            same_lobby_seed and prefix_match and before["end_tick"] == after["end_tick"]
        )
        else "independent runs",
        "first_unpaired_tick": min(map(len, frames)) * 4
        if len(frames[0]) != len(frames[1])
        else None,
        "before": before,
        "after": after,
        "net_collection_candidate_minus_control": collection_delta,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--radius", type=float, default=14)
    args = parser.parse_args()
    try:
        result = review(
            json.loads(args.control.read_text()),
            json.loads(args.candidate.read_text()),
            radius=args.radius,
        )
        print(json.dumps(result, indent=2))
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
