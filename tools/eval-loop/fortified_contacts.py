"""Screen replay tracker samples for opposing ground units near a fixed structure."""

import argparse
import json
import math
import sqlite3
from collections import Counter
from dataclasses import asdict, dataclass
from itertools import groupby
from pathlib import Path

from clips import WORKERS
from fortified_formations import NEXUS
from mine_formations import ALL_UNIT_IDS, SUPPORT
from play_review import FPS, parse, save
from study_formations import write_json


@dataclass(frozen=True)
class Screen:
    attacker: str = "Zergling"
    defender: str = "Zealot"
    building: str = "Nexus"
    base_radius: float = 14
    contact_radius: float = 6
    window: int = 515


EARLY = round(4 * 60 * FPS)
EARLY_POOL = round(30 * FPS)
FIXTURE_RADIUS = 7
NEXUS_PRESSURE_RADIUS = 4
AIR_OR_HIDDEN = set(SUPPORT) | {
    "BroodLord",
    "Carrier",
    "Corruptor",
    "DarkTemplar",
    "LurkerMPBurrowed",
    "Mutalisk",
    "Observer",
    "ObserverSiegeMode",
    "Oracle",
    "Overlord",
    "OverlordTransport",
    "Overseer",
    "OverseerSiegeMode",
    "Phoenix",
    "Tempest",
    "Viper",
    "VoidRay",
    "WarpPrism",
    "WarpPrismPhasing",
    "WidowMineBurrowed",
}


def follow(game, event, building, side, screen):
    start = event["tick"]
    end = min(game["end"], start + screen.window)
    lost = building[6]
    removed = lost is not None and start < lost <= end
    casualties = Counter(
        (owner, unit)
        for tick, owner, unit, x, y, *_ in game["kills"]
        if start < tick <= end and math.dist((x, y), event["xy"]) <= screen.base_radius
    )
    return {
        "through": end,
        "complete": end == start + screen.window,
        "building_removed": removed,
        "building_destroyed": removed
        and any(
            tick == lost
            and owner == side
            and unit == screen.building
            and structure
            and math.dist((x, y), event["xy"]) <= 2
            for tick, owner, unit, x, y, _, structure in game["kills"]
        ),
        "attacker_losses": casualties[3 - side, screen.attacker],
        "defender_losses": casualties[side, screen.defender],
        "worker_kills": sum(casualties[side, worker] for worker in WORKERS),
    }


def study(game, side, screen=Screen()):
    """Use fresh same-loop positions and group repeated observations by structure."""
    buildings = [b for b in game["buildings"] if b[1:3] == [side, screen.building]]
    attacker = (3 - side, screen.attacker)
    defender = (side, screen.defender)
    positions = game.get("positions", [])
    samples = [p for p in positions if tuple(p[1:3]) in (attacker, defender)]
    coverage = Counter()
    episodes = []
    current = {}
    for tick, points in groupby(samples, key=lambda p: p[0]):
        attack, defense = {}, {}
        for _, owner, _, x, y, index in points:
            (defense if owner == side else attack)[index] = (x, y)
        coverage["attacker_loops"] += bool(attack)
        coverage["defender_loops"] += bool(defense)
        coverage["both_loops"] += bool(attack and defense)
        if tick <= EARLY:
            coverage["early_attacker_loops"] += bool(attack)
            coverage["early_defender_loops"] += bool(defense)
            coverage["early_both_loops"] += bool(attack and defense)
        if not attack or not defense:
            continue

        # Building rows have a start, a completed loop, and an optional death.
        live = [b for b in buildings if b[0] <= tick and (b[6] is None or tick < b[6])]
        matches = {}
        for ai, a in attack.items():
            for di, d in defense.items():
                if math.dist(a, d) > screen.contact_radius:
                    continue
                nearby = [
                    (math.dist(a, b[3:5]), b[0], b[7], b)
                    for b in live
                    if math.dist(a, b[3:5]) <= screen.base_radius
                    and math.dist(d, b[3:5]) <= screen.base_radius
                ]
                if nearby:
                    building = min(nearby)[-1]
                    key = (building[7], building[0])
                    entry = matches.setdefault(key, (building, set(), set()))
                    entry[1].add(ai)
                    entry[2].add(di)

        for key, (building, attackers, defenders) in matches.items():
            event = current.get(key)
            if event is None or tick - event["last_seen"] > screen.window:
                event = {
                    "tick": tick,
                    "last_seen": tick,
                    "samples": 0,
                    "sample_loops": [],
                    "building_index": building[7],
                    "building_start": building[0],
                    "building_completed": building[5] is not None
                    and building[5] <= tick,
                    "xy": building[3:5],
                    "attackers_at_start": len(attackers),
                    "defenders_at_start": len(defenders),
                }
                event["outcome"] = follow(game, event, building, side, screen)
                current[key] = event
                episodes.append(event)
            event["last_seen"] = tick
            event["samples"] += 1
            event["sample_loops"].append(tick)

    return {
        "position_rows": len(positions),
        "coverage": dict(coverage),
        "early_pool_loop": min(
            (b[0] for b in game["buildings"] if b[1:3] == [3 - side, "SpawningPool"]),
            default=None,
        ),
        "episodes": episodes,
    }


def summarize(rows, *, early=False, completed=None):
    stats = Counter(games=len(rows))
    for row in rows:
        if "error" in row:
            stats["errors"] += 1
            continue
        stats["games_with_positions"] += bool(row["position_rows"])
        prefix = "early_" if early else ""
        for label in ("attacker", "defender", "both"):
            stats[f"games_with_{label}_sample"] += bool(
                row["coverage"].get(f"{prefix}{label}_loops")
            )
        events = [
            e
            for e in row["episodes"]
            if (not early or e["tick"] <= EARLY)
            and (completed is None or e["building_completed"] == completed)
        ]
        stats["games_with_exposure"] += bool(events)
        stats["episodes"] += len(events)
        stats["single_sample"] += sum(e["samples"] == 1 for e in events)
        for event in events:
            outcome = event["outcome"]
            if not outcome["complete"]:
                stats["incomplete_followup"] += 1
                continue
            stats["complete_followup"] += 1
            labels = (
                "building_removed",
                "building_destroyed",
                "attacker_losses",
                "defender_losses",
                "worker_kills",
            )
            stats["no_recorded_loss"] += not any(outcome[label] for label in labels)
            for label in labels:
                stats[f"episodes_with_{label}"] += bool(outcome[label])
                stats[label] += outcome[label]
    return dict(stats)


def build_fixture(game, row, event, tick, points):
    side = row["side"]
    anchor = event["xy"]
    owners = {3 - side: 1, side: 2}
    units = [[2, NEXUS, 0, 0]]
    roster = [
        {
            "source_tracker_index": event["building_index"],
            "source_xy": anchor,
            "source_player": side,
            "type": "Nexus",
        }
    ]
    excluded = []
    for _, owner, name, x, y, index in points:
        dx, dy = x - anchor[0], y - anchor[1]
        if max(abs(dx), abs(dy)) > 12 or owner not in owners:
            continue
        entry = {
            "source_tracker_index": index,
            "source_xy": [x, y],
            "source_player": owner,
            "type": name,
        }
        if name == "Nexus" and index == event["building_index"]:
            continue
        if name in WORKERS:
            reason = "workers omitted from combat fixture"
        elif name in AIR_OR_HIDDEN:
            reason = "airborne or hidden unit type"
        elif name not in ALL_UNIT_IDS:
            reason = "unsupported unit type"
        elif math.hypot(dx, dy) > FIXTURE_RADIUS:
            reason = "outside local fixture radius"
        elif max(abs(dx), abs(dy)) < 2.5:
            reason = "rounded position within Nexus footprint"
        else:
            units.append([owners[owner], ALL_UNIT_IDS[name], dx, dy])
            roster.append(entry)
            continue
        excluded.append(dict(entry, reason=reason))

    lings = [
        u[2:] for u, r in zip(units, roster) if u[0] == 1 and r["type"] == "Zergling"
    ]
    zealots = [
        u[2:] for u, r in zip(units, roster) if u[0] == 2 and r["type"] == "Zealot"
    ]
    if not any(
        math.hypot(*ling) <= NEXUS_PRESSURE_RADIUS and math.dist(ling, zealot) <= 6
        for ling in lings
        for zealot in zealots
    ):
        return None, "no tight retained Zergling and Zealot pair"
    if any(sum(u[0] == owner for u in units) > 64 for owner in (1, 2)):
        return None, "native side limit"

    omitted_structures = [
        {
            "type": name,
            "source_xy": [x, y],
            "source_player": owner,
            "source_tracker_index": index,
            "completed": done is not None and done <= tick,
        }
        for start, owner, name, x, y, done, gone, index in game["buildings"]
        if (index, start) != (event["building_index"], event["building_start"])
        and start <= tick
        and (gone is None or tick < gone)
        and max(abs(x - anchor[0]), abs(y - anchor[1])) <= 12
    ]
    variant = "completed" if event["building_completed"] else "unfinished"
    return {
        "key": f"{row['key']}-nexus-{event['building_index']}-{tick}-{variant}",
        "tick": tick,
        "side": 3 - side,
        "patch": game["patch"],
        "matchup": "ZvP",
        "units": units,
        "contact": {
            "provenance": {
                "replay_sha256": row["key"][3:],
                "map": row["map"],
                "split": "train",
                "visibility": "Rounded tracker positions. Player vision was not captured.",
                "episode_start": event["tick"],
            },
            "variant": variant,
            "geometry": "Nexus-relative tracker offsets translated to open terrain",
            "live_setup": "Fresh spawns with default health, cooldowns, upgrades and orders. "
            "The Nexus spawns completed even when it was unfinished in the replay.",
            "anchor": {
                "source_tracker_index": event["building_index"],
                "type_id": NEXUS,
                "xy": anchor,
                "source_completed": event["building_completed"],
            },
            "radius": FIXTURE_RADIUS,
            "pressure_radius": NEXUS_PRESSURE_RADIUS,
            "roster": roster,
            "excluded_tracker_rows_within_12": excluded,
            "excluded_other_structures_within_12": omitted_structures,
            "rounded_tile_collisions": sum(
                n - 1 for n in Counter(tuple(u[2:]) for u in units).values()
            ),
        },
    }, None


def export_game_fixtures(game, row, output, counts):
    positions = {
        tick: list(points)
        for tick, points in groupby(game.get("positions", []), key=lambda p: p[0])
    }
    buildings = {(b[7], b[0]): b for b in game["buildings"]}
    completed_exported = False
    for event in row["episodes"]:
        completed = event["building_completed"]
        status = "completed" if completed else "unfinished"
        counts[f"{status}_episodes"] += 1
        if completed and completed_exported:
            counts["completed_skipped_per_game_cap"] += 1
            continue
        done = buildings[event["building_index"], event["building_start"]][5]
        source_loops = [
            tick
            for tick in event["sample_loops"]
            if completed or done is None or tick < done
        ]
        for tick in source_loops:
            fixture, rejection = build_fixture(game, row, event, tick, positions[tick])
            if fixture is None:
                counts[rejection] += 1
                continue
            write_json(output / (fixture["key"] + ".json"), fixture)
            counts[f"{status}_fixtures"] += 1
            completed_exported |= completed
            break
        else:
            counts[f"{status}_without_usable_sample"] += 1


def scan(play, db_path, match, screen, fixture_output=None, fixture_counts=None):
    players = json.loads((play / "players.json").read_text())["rows"]
    with sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True) as db:
        train = {
            sha for (sha,) in db.execute("SELECT sha FROM games WHERE split='train'")
        }
    rows = []
    for player in players:
        key = player["key"]
        if (
            player["match"] != match
            or not key.startswith("pro")
            or key[3:] not in train
        ):
            continue
        row = {
            k: player[k]
            for k in ("key", "side", "name", "opp", "year", "map", "opening")
        }
        try:
            payload = (play / f"{key}.js").read_text().split(",", 1)[1].rstrip(")\n;")
            game = json.loads(payload)
            row.update(study(game, row["side"], screen))
        except (OSError, ValueError, IndexError, KeyError, TypeError) as exc:
            row["error"] = str(exc)
        else:
            if fixture_output is not None:
                export_game_fixtures(game, row, fixture_output, fixture_counts)
        rows.append(row)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("play", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--db", type=Path)
    parser.add_argument("--match", default="PvZ", help="Defender race first")
    parser.add_argument("--attacker", default=Screen.attacker)
    parser.add_argument("--defender", default=Screen.defender)
    parser.add_argument(
        "--building", default=Screen.building, help="Fixed structure type"
    )
    parser.add_argument("--base-radius", type=float, default=Screen.base_radius)
    parser.add_argument("--contact-radius", type=float, default=Screen.contact_radius)
    parser.add_argument("--window", type=int, default=Screen.window, help="Game loops")
    parser.add_argument(
        "--local", type=Path, help="Optional replay with the same matchup"
    )
    parser.add_argument("--local-defender-side", type=int, choices=(1, 2))
    parser.add_argument(
        "--fixtures",
        type=Path,
        help="Export pro ZvP native drills. Take all usable unfinished episodes and "
        "the first usable completed episode per game.",
    )
    args = parser.parse_args()
    if args.local and args.local_defender_side is None:
        parser.error("--local requires --local-defender-side")
    if not all(
        math.isfinite(x) and x > 0
        for x in (args.base_radius, args.contact_radius, args.window)
    ):
        parser.error("Radii and window must be positive")
    screen = Screen(
        args.attacker,
        args.defender,
        args.building,
        args.base_radius,
        args.contact_radius,
        args.window,
    )
    if args.fixtures and (
        args.match,
        screen.attacker,
        screen.defender,
        screen.building,
    ) != (
        "PvZ",
        "Zergling",
        "Zealot",
        "Nexus",
    ):
        parser.error("--fixtures requires PvZ Zergling, Zealot and Nexus contacts")
    fixture_counts = Counter()
    if args.fixtures:
        args.fixtures.mkdir(parents=True, exist_ok=True)
    rows = scan(
        args.play,
        args.db or args.play / "decisions/decisions.sqlite",
        args.match,
        screen,
        args.fixtures,
        fixture_counts,
    )
    early_pool = [
        row
        for row in rows
        if row.get("early_pool_loop") is not None
        and row["early_pool_loop"] <= EARLY_POOL
    ]
    summary = {
        "match": args.match,
        "screen": asdict(screen),
        "early_through_loop": EARLY,
        "early_pool_through_loop": EARLY_POOL,
        "whole_game": summarize(rows),
        "completed_at_contact": summarize(rows, completed=True),
        "under_construction_at_contact": summarize(rows, completed=False),
        "first_four_minutes": summarize(rows, early=True),
        "first_four_minutes_early_pool_only": summarize(early_pool, early=True),
    }
    if args.fixtures:
        summary["fixture_export"] = {"directory": str(args.fixtures), **fixture_counts}
    args.output.mkdir(parents=True, exist_ok=True)
    save(args.output / "summary.json", json.dumps(summary, indent=2) + "\n")
    save(args.output / "games.json", json.dumps(rows, indent=2) + "\n")
    if args.local:
        local = study(parse(args.local), args.local_defender_side, screen)
        save(args.output / "local.json", json.dumps(local, indent=2) + "\n")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
