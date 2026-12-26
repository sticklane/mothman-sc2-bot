"""Compare replay-indexed direct enemy contacts over the first five minutes."""

import argparse
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from itertools import takewhile
from pathlib import Path
from statistics import median

from clips import WORKERS, ReplayCueError, _streams
from loss_sources import UNITS
from maxout_production import PROD_FACILITY_GROUP, REACTOR_SLOT_GROUP
from native_opening import sha256
from play_review import FPS
from replay_commands import COMMAND, expand_commands, record_player

STOP = round(5 * 60 * FPS)
WINDOW = round(30 * FPS)
PRODUCTION = (set(PROD_FACILITY_GROUP) | set(REACTOR_SLOT_GROUP)) - {
    "Queen",
    "QueenBurrowed",
}
PRODUCTION |= {
    "Armory",
    "BanelingNest",
    "CyberneticsCore",
    "DarkShrine",
    "FleetBeacon",
    "FusionCore",
    "GhostAcademy",
    "GreaterSpire",
    "HydraliskDen",
    "InfestationPit",
    "LurkerDenMP",
    "RoachWarren",
    "RoboticsBay",
    "SpawningPool",
    "Spire",
    "TemplarArchive",
    "TwilightCouncil",
}
ARMY = set(UNITS) - WORKERS - {"Interceptor", "Overlord", "OverlordTransport"}
ECONOMY = WORKERS | {
    "Assimilator",
    "AssimilatorRich",
    "Extractor",
    "ExtractorRich",
    "Refinery",
    "RefineryRich",
    "MULE",
}
CATEGORIES = {"production": PRODUCTION, "army": ARMY, "economy": ECONOMY}
SOURCES = ("target", "kill")


def before_stop(events):
    return takewhile(lambda event: event["_gameloop"] < STOP, events)


def snapshot_targets(commands, users):
    """Read the opponent unit tag and owner recorded by the issuing client."""
    for event in expand_commands(before_stop(commands)):
        if event["_event"] != COMMAND:
            continue
        side = users.get((event.get("_userid") or {}).get("m_userId"))
        target = event["m_data"].get("TargetUnit")
        if side is None or not target:
            continue
        if target.get("m_snapshotControlPlayerId") != 3 - side:
            continue
        if not (target.get("m_tag") and target.get("m_snapshotUnitLink")):
            continue
        yield event["_gameloop"], "target", side, None, target["m_tag"]


def raw_targets(task):
    sha, path, build = task
    try:
        path = Path(path)
        if sha256(path) != sha:
            raise ValueError(f"{path}: replay hash mismatch")
        with _streams(path) as (archive, header, protocol):
            if header["m_version"]["m_baseBuild"] != build:
                raise ValueError(f"{path}: disagreeing replay build")
            if header["m_elapsedGameLoops"] < STOP:
                return sha, [], "short_replay", 0
            tracker = archive.read_file("replay.tracker.events")
            commands = archive.read_file("replay.game.events")
            if not tracker or not commands:
                return sha, [], "missing_replay_stream", 0
            users = {}
            for event in before_stop(protocol.decode_replay_tracker_events(tracker)):
                if event["_event"].endswith(".SPlayerSetupEvent"):
                    record_player(users, event)
                elif event["_gameloop"] > 0:
                    break
            if len(users) != 2 or set(users.values()) != {1, 2}:
                return sha, [], "missing_unique_player_setup", 0
            seen = set()

            def player_commands():
                for event in before_stop(protocol.decode_replay_game_events(commands)):
                    if event["_event"] == COMMAND:
                        user = (event.get("_userid") or {}).get("m_userId")
                        if user in users:
                            seen.add(users[user])
                    yield event

            targets = list(snapshot_targets(player_commands(), users))
            return sha, targets, None, len(seen)
    except (ReplayCueError, ModuleNotFoundError, FileNotFoundError) as error:
        return sha, [], type(error).__name__, 0
    except Exception as error:
        if type(error).__module__ == "s2protocol.decoders":
            return sha, [], "game_event_decode_error", 0
        raise


def observations(index, side):
    """One window per category and evidence source, irrespective of command volume."""
    result = defaultdict(set)
    first = {}
    for tick, source, player, _, target, *_ in index["events"]:
        if player != side or source not in SOURCES or not 0 <= tick < STOP:
            continue
        unit = index["units"].get(str(target))
        if unit is None:
            continue
        owner, born, name, _, _, end, changes = unit
        if owner != 3 - side or tick < born or (end is not None and tick > end):
            continue
        for changed, new_name in changes:
            if changed > tick:
                break
            name = new_name
        for category, types in CATEGORIES.items():
            if name in types:
                key = source, category
                result[key].add(tick // WINDOW)
                first.setdefault(key, tick)
    return result, first


def summary(rows):
    if not rows:
        return {"sides": 0}
    result = {
        "sides": len(rows),
        "games": len({row["sha"] for row in rows}),
        "target_indexed_sides": sum(row["orders"] for row in rows),
    }
    for source in SOURCES:
        available = [r for r in rows if source != "target" or r["orders"]]
        result[source] = {}
        for category in CATEGORIES:
            key = source, category
            contacts = [r["first"][key] for r in available if key in r["first"]]
            result[source][category] = {
                "any_sides": len(contacts),
                "eligible_sides": len(available),
                "windows": sum(len(r["windows"].get(key, ())) for r in available),
                "eligible_windows": len(available) * (STOP // WINDOW),
                "first_median_seconds": (
                    round(median(contacts) / FPS, 1) if contacts else None
                ),
            }
    return result


def standardize(matchups, weights, source):
    """Weight each directed matchup by its share of qualifying Rust games."""
    missing = sorted(
        k
        for k in weights
        if k not in matchups or not matchups[k][source]["army"]["eligible_sides"]
    )
    if missing:
        return {"missing_matchups": missing}
    total = sum(weights.values())
    return {
        category: {
            field: sum(
                count
                * matchups[matchup][source][category][numerator]
                / matchups[matchup][source][category][denominator]
                for matchup, count in weights.items()
            )
            / total
            for field, numerator, denominator in (
                ("side_fraction", "any_sides", "eligible_sides"),
                ("window_fraction", "windows", "eligible_windows"),
            )
        }
        for category in CATEGORIES
    }


def comparison(pro, ladder, archive, raw=None):
    cohorts = defaultdict(list)
    excluded = Counter()
    decoder = defaultdict(Counter)

    def read(row, sides):
        sha = row["sha"]
        path = archive / f"{sha}.json"
        if not path.is_file():
            excluded["missing_index_games"] += 1
            return
        index = json.loads(path.read_bytes())
        if index["build"] != row["build"]:
            raise ValueError(f"build mismatch in {path}")
        if raw is not None:
            targets, error, command_sides = raw[sha]
            cohort = sides[0]["group"]
            decoder[cohort][f"build_{index['build']}:{error or 'decoded'}"] += 1
            decoder[cohort][f"command_sides_{command_sides}"] += 1
            if error is None:
                keys = {(event[0], event[2], event[4]) for event in targets}
                cached = {
                    (event[0], event[2], event[4])
                    for event in index["events"]
                    if event[1] == "target" and event[0] < STOP
                }
                decoder[cohort]["cached_target_keys"] += len(cached)
                decoder[cohort]["cached_target_keys_recovered"] += len(cached & keys)
                decoder[cohort]["client_target_keys"] += len(keys)
                decoder[cohort]["client_target_tags_in_index"] += sum(
                    str(target) in index["units"] for _, _, target in keys
                )
            index["orders"] = error is None
            index["events"] = sorted(
                [event for event in index["events"] if event[1] != "target"] + targets,
                key=lambda event: event[0],
            )
        for side in sides:
            windows, first = observations(index, side["side"])
            cohort = side["group"]
            cohorts[cohort].append(
                {
                    "sha": sha,
                    "matchup": side["matchup"],
                    "orders": index["orders"],
                    "windows": windows,
                    "first": first,
                }
            )

    for row in pro:
        if len(row["sides"]) != 2:
            # The pro reference requires longevity from both players.
            excluded["incomplete_pro_games"] += 1
            continue
        (year,) = {s["year"] for s in row["sides"]}
        group = "pro_2025_plus" if year >= 2025 else "pro_older"
        read(row, [{**s, "group": group} for s in row["sides"]])
    for row in ladder:
        if row["end"] < STOP:
            excluded["short_rust_games"] += 1
            continue
        read(row, [{**row, "group": "rust"}])

    result = {
        "excluded": excluded,
        "target_source": "raw_client_snapshot"
        if raw is not None
        else "archive_single_actor",
        "target_decoder_games": decoder,
        "cohorts": {},
    }
    for label, rows in sorted(cohorts.items()):
        matchups = defaultdict(list)
        for row in rows:
            matchups[row["matchup"]].append(row)
        result["cohorts"][label] = {
            **summary(rows),
            "matchups": {
                matchup: summary(group) for matchup, group in sorted(matchups.items())
            },
        }
    rust = result["cohorts"].get("rust")
    if rust:
        result["rust_first_targets"] = {
            row["sha"]: {
                category: row["first"].get(("target", category))
                for category in CATEGORIES
            }
            for row in cohorts["rust"]
            if row["orders"]
        }
        weights = {
            matchup: group["sides"] for matchup, group in rust["matchups"].items()
        }
        for cohort in result["cohorts"].values():
            for source in SOURCES:
                cohort[source + "s_at_rust_matchup_mix"] = standardize(
                    cohort["matchups"], weights, source
                )
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pro_reference", type=Path)
    parser.add_argument("rust_manifest", type=Path)
    parser.add_argument("pair_index", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--target-workers", type=int, default=0)
    args = parser.parse_args()
    pro = json.loads(args.pro_reference.read_bytes())
    with args.rust_manifest.open() as file:
        ladder = [json.loads(line) for line in file]
    for cohort in (pro, ladder):
        if len({row["sha"] for row in cohort}) != len(cohort):
            raise ValueError("duplicate replay in manifest")
    raw = None
    if args.target_workers:
        tasks = [
            (row["sha"], row["path"], row["build"])
            for row in pro
            if len(row["sides"]) == 2
        ] + [
            (row["sha"], row["path"], row["build"])
            for row in ladder
            if row["end"] >= STOP
        ]
        with ProcessPoolExecutor(max_workers=args.target_workers) as pool:
            raw = {
                sha: (targets, error, sides)
                for sha, targets, error, sides in pool.map(
                    raw_targets, tasks, chunksize=4
                )
            }
    result = comparison(pro, ladder, args.pair_index, raw)
    args.output.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
