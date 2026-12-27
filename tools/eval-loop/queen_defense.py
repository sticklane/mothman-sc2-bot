"""Run or review paired air-defense trials with frozen siege binaries."""

import argparse
import json
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from clips import _streams, hallucinated
from native_match import run_match
from native_opening import resolve_map, sha256
from opening_resilience import mining
from rust_outcome import compare_pair

MAP = "PylonAIE_v4.SC2Map"
HOME = [175.5, 76.5]
SEED = 5239179
CAPS = [540, 260, 900]
QUEEN = 126
TRAIN_QUEEN = 1632
BANSHEE = 55
TEMPEST = 496
MUTALISK = 108
FLYERS = {BANSHEE: "Banshee", TEMPEST: "Tempest", MUTALISK: "Mutalisk"}
MOBILE_AA = ("Hydralisk", "Corruptor", "Mutalisk")
READINESS = ("Lair", "HydraliskDen", "Spire", "SporeCrawler", *MOBILE_AA)
TOWN_HALLS = ("Hatchery", "Lair", "Hive")
TERRAN_HALLS = (
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "CommandCenterFlying",
    "OrbitalCommandFlying",
)
TERRAN_DEFENSES = ("EngineeringBay", "MissileTurret")
INCOME_FIELDS = {
    "minerals_per_minute": "m_scoreValueMineralsCollectionRate",
    "vespene_per_minute": "m_scoreValueVespeneCollectionRate",
    "active_workers": "m_scoreValueWorkersActiveCount",
}
# Difficulty, loop limit, arrival ticks, unit type, number per wave and offset.
CASES = {
    "fast": (1, 6980, (4280, 4880), TEMPEST, 1, -33, -2),
    "tempest": (1, 9728, (6792, 7784), TEMPEST, 1, -33, -2),
    "twice": (1, 9728, (6792, 7784), TEMPEST, 2, -33, -2),
    "main": (1, 9728, (6792, 7784), TEMPEST, 1, -8, 4),
    "banshee": (1, 9728, (6792, 7784), BANSHEE, 1, -33, -2),
    "approach": (3, 10752, (6792, 7784), TEMPEST, 1, -31.5, 8.5),
    "split": (3, 10752, (6792, 7784), TEMPEST, 1, -33, -2),
    "economy": (3, 10752, (6792, 7784), TEMPEST, 1, -26, -10),
    "duo": (3, 10752, (6792, 7784), TEMPEST, 2, -33, 5),
    "marine": (3, 10752, (4300, 5900), 48, 5, -26, 6),
    "stalker": (3, 10752, (4300, 5900), 74, 1, -26, 6),
    # Keep the first contact and vary the time available to bring up tech.
    "stream": (3, 14784, (6792, 7784, 8776, 9768, 10760, 11752), TEMPEST, 1, -33, 5),
    "heavy": (3, 14784, (6792, 7784, 10760), TEMPEST, 2, -33, 5),
    "return": (3, 14784, (6792, 9784, 11752), BANSHEE, 2, -33, -2),
    "flock": (3, 14784, (6792, 9144), MUTALISK, 4, -26, -10),
    "forward": (3, 14784, (5376, 7784, 9776), TEMPEST, 2, -33, 5),
    "crossfire": (3, 14784, (6792, 8480, 10760), TEMPEST, 2, -33, 5),
    "flank": (3, 14784, (6792, 8480, 10760), TEMPEST, 2, -8, 4),
    "line": (3, 10752, (5376, 7168), BANSHEE, 2, -22, -9),
    "edge": (3, 10752, (5376, 7168), BANSHEE, 2, 6, -6),
    "mining": (3, 10752, (5376, 7168), MUTALISK, 4, 6, -6),
    "scouted_main": (3, 10752, (4480, 6048, 7840), BANSHEE, 2, 6, -6),
    "scouted_natural": (3, 10752, (4480, 6048, 7840), BANSHEE, 2, -22, -9),
}


TERRAN_LIMIT = 13440
WARNING = (6048, 1, -29.5, 9.5)
NATURAL_RAID = (7888, 2, -24.5, -7.5)
OUTER_RAIDS = (
    (8768, 2, -16.5, 23.5),
    (9648, 2, 7.5, 43.5),
    (11408, 2, -53.5, -11.5),
)
TERRAN_CASES = {
    # Siege requires a wave. This spawn is outside vision on the final step.
    "quiet": ((TERRAN_LIMIT - 4, 1, -95, 75),),
    "warn_natural": (WARNING, NATURAL_RAID, *OUTER_RAIDS[:2]),
    "warn_outer": (WARNING, *OUTER_RAIDS),
    "surprise_outer": OUTER_RAIDS,
}


def setup(case, race="Zerg"):
    if race == "Terran":
        return (
            3,
            TERRAN_LIMIT,
            [
                {
                    "tick": tick,
                    "kind": BANSHEE,
                    "count": count,
                    "dx": dx,
                    "dy": dy,
                    "ally": False,
                }
                for tick, count, dx, dy in TERRAN_CASES[case]
            ],
        )
    difficulty, limit, arrivals, kind, count, dx, dy = CASES[case]
    waves = [
        {"tick": tick, "kind": kind, "count": count, "dx": dx, "dy": dy, "ally": False}
        for tick in arrivals
    ]
    if case == "forward":
        # Give the outbound Zerglings a chance to see the first pair.
        waves[0].update(dx=-74, dy=92)
    if case in ("scouted_main", "scouted_natural"):
        waves[0].update(count=1, dx=-74, dy=90)
    if case == "crossfire":
        # Split the second and third pairs across the main and natural.
        for wave in waves[1:]:
            wave["count"] = 1
            waves.append(dict(wave, dx=-8, dy=4))
        waves.sort(key=lambda w: w["tick"])
    if case == "split":
        waves.append(
            {
                "tick": arrivals[0],
                "kind": BANSHEE,
                "count": 1,
                "dx": -5,
                "dy": -3,
                "ally": False,
            }
        )
    return difficulty, limit, waves


def verify(path, expected, siege):
    game = json.loads(path.read_bytes())
    for key, value in expected.items():
        if game.get(key) != value:
            raise ValueError(f"{path}: unexpected {key}")
    if game.get("siege") != siege:
        raise ValueError(f"{path}: different siege home, waves or options")
    if game["study"]["start"] != 4:
        raise ValueError(f"{path}: expected study from tick 4")
    replay = path.with_suffix(".SC2Replay")
    if Path(game["replay_path"]).resolve() != replay.resolve():
        raise ValueError(f"{path}: replay must be beside the trial")
    if game["replay_sha256"] != sha256(replay):
        raise ValueError(f"{path}: replay hash mismatch")
    return game


def trial(arm, case, map_path, map_digest, review, race="Zerg"):
    directory, binary_digest = arm
    difficulty, limit, waves = setup(case, race)
    path = directory / case / "trial.json"
    if not review and not path.parent.exists():
        path.parent.mkdir()
        game = run_match(
            directory / "siege",
            map_path,
            race,
            SEED,
            CAPS,
            "Protoss",
            difficulty,
            limit,
            timeout=320,
            replay=path.with_suffix(".SC2Replay"),
            gas=True,
            expand=True,
            wait_for_support=True,
            study_from=4,
            waves=waves,
        )
        with path.open("x") as stream:
            json.dump(game, stream)
    expected = {
        "binary_sha256": binary_digest,
        "map": MAP,
        "map_sha256": map_digest,
        "race": race,
        "requested": race,
        "opponent_requested": "Protoss",
        "opponent": "Protoss",
        "player_id": 1,
        "seed": SEED,
        "caps": CAPS,
        "difficulty": difficulty,
        "loop_limit": limit,
        "gas": True,
        "expand": True,
        "wait_for_support": True,
    }
    siege = {
        "home": HOME,
        "waves": waves,
        "recall": False,
        "reserve": False,
        "shelter": False,
        "steady": False,
    }
    receipt = sha256(path)
    return path, receipt, verify(path, expected, siege)


def queens_at(frame):
    return [u for u in frame["units"] if not u[1] and u[2] == QUEEN and u[5] > 0]


def positions(units):
    return [{"tag": u[0], "kind": u[2], "xy": u[3:5], "hp": u[5]} for u in units]


def evidence(game, outcome, until):
    frames = [frame for frame in game["study"]["frames"] if 4 <= frame["tick"] <= until]
    natural = game["stats"]["expansion_complete"]
    natural = natural if natural and natural <= until else None
    waves = game["siege"]["waves"]
    arrivals = {}
    for wave in waves:
        if not wave.get("ally"):
            kind = wave["kind"]
            arrivals[kind] = min(arrivals.get(kind, wave["tick"]), wave["tick"])
    ready = {}
    train = []
    contact = None
    for frame in frames:
        tick = frame["tick"]
        queens = queens_at(frame)
        for queen in queens:
            ready.setdefault(queen[0], tick)
        for command in frame["commands"]:
            if command["ability"] == TRAIN_QUEEN and command["code"] == 1:
                train.append({"tick": tick, "halls": command["tags"]})
        enemies = [
            u
            for u in frame["units"]
            if u[1] and u[2] in arrivals and tick >= arrivals[u[2]] and u[5] > 0
        ]
        if contact is None and enemies:
            contact = {
                "tick": tick,
                "queens": positions(queens),
                "enemies": positions(enemies),
            }
    return {
        "natural_complete_tick": natural,
        "accepted_train_queen": train,
        "queen_ready": [
            {
                "tag": tag,
                "tick": tick,
                "ticks_after_natural": None if natural is None else tick - natural,
                "ticks_before_contact": None
                if contact is None
                else contact["tick"] - tick,
            }
            for tag, tick in ready.items()
        ],
        "first_visible_wave_type_at_or_after_arrival": contact,
        "enemy_credited_losses": {
            unit: outcome["ours"]["losses"].get(unit, 0)
            for unit in ("Drone", "Queen", *TOWN_HALLS)
        },
        "wave_flyer_kills": {
            FLYERS[kind]: outcome["enemy"]["losses"].get(FLYERS[kind], 0)
            for kind in sorted(arrivals.keys() & FLYERS.keys())
        },
        "trade": outcome["trade"],
    }


def air_tracker(events, unit_tag, side, until, terran=None):
    """Get tech completions, full-tag deaths and sampled collection rates."""
    units, deaths, income = {}, {}, {}
    town_halls = TOWN_HALLS if terran is None else TERRAN_HALLS
    readiness = READINESS if terran is None else TERRAN_DEFENSES
    completed = {name: {} for name in readiness}
    foundations, terran_unit_types = {}, {}
    finished_halls, hall_deaths = set(), []
    for event in events:
        tick = event["_gameloop"]
        if tick > until:
            break
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent" and event["m_playerId"] == side:
            income[tick] = {
                key: event["m_stats"].get(field) for key, field in INCOME_FIELDS.items()
            }
        if "m_unitTagIndex" not in event:
            continue
        tag = unit_tag(event["m_unitTagIndex"], event["m_unitTagRecycle"])
        owner, name = units.get(tag, (None, ""))
        if kind == "SUnitDiedEvent":
            killer = event.get("m_killerPlayerId")
            if owner == 3 - side and name in FLYERS.values():
                deaths[tag] = (tick, killer)
            if (
                terran is not None
                and owner == side
                and (name in town_halls or name == "SCV")
            ):
                index = event.get("m_killerUnitTagIndex")
                recycle = event.get("m_killerUnitTagRecycle")
                killer_type = (
                    terran_unit_types.get(unit_tag(index, recycle))
                    if (index is not None and recycle is not None)
                    else None
                )
                if name == "SCV" and killer == 3 - side and killer_type == "Banshee":
                    terran["banshee_scv_deaths"].append({"tag": tag, "tick": tick})
            if owner == side and name in town_halls:
                hall_deaths.append(
                    {
                        "tag": tag,
                        "tick": tick,
                        "form": name,
                        "previously_completed": tag in finished_halls,
                        "enemy_credited": killer == 3 - side,
                    }
                )
                if terran is not None:
                    hall_deaths[-1]["killer_type"] = killer_type
            finished_halls.discard(tag)
            units.pop(tag, None)
        elif kind in (
            "SUnitInitEvent",
            "SUnitBornEvent",
            "SUnitTypeChangeEvent",
            "SUnitOwnerChangeEvent",
            "SUnitDoneEvent",
        ):
            owner = event.get("m_controlPlayerId", owner)
            if "m_unitTypeName" in event:
                name = event["m_unitTypeName"].decode()
            units[tag] = (owner, name)
            if terran is not None:
                terran_unit_types[tag] = name
            if kind in ("SUnitBornEvent", "SUnitTypeChangeEvent", "SUnitDoneEvent"):
                if name in town_halls:
                    finished_halls.add(tag)
                if owner == side and name in completed and not hallucinated(event):
                    completed[name].setdefault(tag, tick)
            if (
                terran is not None
                and owner == side
                and name in TERRAN_DEFENSES
                and kind in ("SUnitBornEvent", "SUnitInitEvent")
            ):
                foundations.setdefault(
                    tag,
                    {
                        "tag": tag,
                        "type": name,
                        "start_tick": tick,
                        "point": [event["m_x"], event["m_y"]],
                    },
                )
    if terran is not None:
        terran["construction"] = [
            {**row, "complete_tick": completed[row["type"]].get(tag)}
            for tag, row in foundations.items()
        ]
    return completed, deaths, income, hall_deaths


def read_air_tracker(game, until, terran=None):
    with _streams(Path(game["replay_path"])) as (archive, _, protocol):
        raw = archive.read_file("replay.tracker.events")
        if not raw:
            raise ValueError(f"{game['replay_path']}: missing replay tracker events")
        return air_tracker(
            protocol.decode_replay_tracker_events(raw),
            protocol.unit_tag,
            game["player_id"],
            until,
            terran,
        )


def air_evidence(game, completed, deaths, until):
    """Report the fate of observed wave types using player vision and the replay."""
    arrivals = {}
    for wave in game["siege"]["waves"]:
        kind = wave["kind"]
        if kind in FLYERS and not wave.get("ally"):
            arrivals[kind] = min(arrivals.get(kind, wave["tick"]), wave["tick"])
    seen = {}
    for frame in game["study"]["frames"]:
        tick = frame["tick"]
        if tick > until:
            break
        for unit in frame.get("units", ()):
            tag, enemy, kind, _, _, hp, *_ = unit
            if enemy and kind in arrivals and tick >= arrivals[kind] and hp > 0:
                row = seen.setdefault(
                    tag, {"kind": FLYERS[kind], "first_seen_tick": tick}
                )
                row["last_seen_tick"] = tick
    for tag, row in seen.items():
        # Wire tags carry extra high bits. The tracker tag includes the recycle ID.
        death, killer = deaths.get(tag & 0xFFFFFFFF, (None, None))
        row["death_tick"] = death
        row["killer_player_id"] = killer
        if death is not None:
            row["status"] = (
                "killed_by_us" if killer == game["player_id"] else "other_death"
            )
        else:
            row["status"] = (
                "visible" if row["last_seen_tick"] == until else "out_of_view"
            )
    first_contact = min((r["first_seen_tick"] for r in seen.values()), default=None)
    milestones = {
        name: {
            "first_ready_tick": min(tags.values(), default=None),
            "total_ready": len(tags),
        }
        for name, tags in completed.items()
    }
    mobile = min(
        (tick for name in MOBILE_AA for tick in completed.get(name, {}).values()),
        default=None,
    )
    cleared = None
    if seen and all(row["death_tick"] is not None for row in seen.values()):
        cleared = max(row["death_tick"] for row in seen.values())
    return {
        "readiness": milestones,
        "first_mobile_aa_ready_tick": mobile,
        "mobile_aa_ticks_after_first_air_contact": None
        if mobile is None or first_contact is None
        else mobile - first_contact,
        "observed_wave_type_flyers": [{"tag": tag, **row} for tag, row in seen.items()],
        "all_observed_flyers_dead_tick": cleared,
    }


def paired_income(games, samples, until):
    """Sample both arms on the same replay loop, at or before each checkpoint."""
    shared = sorted(samples[0].keys() & samples[1].keys())
    checkpoints = {
        wave["tick"] for wave in games[0]["siege"]["waves"] if wave["tick"] <= until
    } | {until}
    result = []
    for tick in sorted(checkpoints):
        sample = max((t for t in shared if t <= tick), default=None)
        result.append(
            {
                "checkpoint_tick": tick,
                "tracker_sample_tick": sample,
                "before": samples[0].get(sample),
                "after": samples[1].get(sample),
                "collected": mining(games, tick),
            }
        )
    return result


def run(arena, base, staffed, cases, *, jobs, review, race="Zerg"):
    directories = [path.resolve() for path in (base, staffed)]
    if directories[0] == directories[1]:
        raise ValueError("use separate arm directories")
    if len(set(cases)) != len(cases):
        raise ValueError("duplicate case")
    arms = [(path, sha256(path / "siege")) for path in directories]
    map_path = resolve_map(arena, MAP)
    map_digest = sha256(map_path)

    def pair(case):
        (before, base_receipt, baseline), (after, staffed_receipt, candidate) = [
            trial(arm, case, map_path, map_digest, review, race) for arm in arms
        ]
        receipts = [base_receipt, staffed_receipt]
        result = compare_pair(before, after)
        until = result["comparison_tick"]
        games = [baseline, candidate]
        terran = (
            [{"banshee_scv_deaths": []} for _ in games]
            if race == "Terran"
            else [None] * len(games)
        )
        trackers = [
            read_air_tracker(game, until, details)
            for game, details in zip(games, terran, strict=True)
        ]
        if receipts != [sha256(path) for path in (before, after)]:
            raise ValueError(f"{case}: trial receipt changed during review")
        replays = [game["replay_sha256"] for game in (baseline, candidate)]
        if replays != [
            sha256(path.with_suffix(".SC2Replay")) for path in (before, after)
        ]:
            raise ValueError(f"{case}: trial replay changed during review")
        pair_result = {
            "case": case,
            "waves": baseline["siege"]["waves"],
            "comparison_tick": until,
            "first_changed_orders": result["change"],
            "prefix_check": result["prefix_check"],
            "end_ticks": result["end_ticks"],
            "results": result["results"],
            "before": None,
            "after": None,
            "replay_sha256": replays,
            "trial_sha256": receipts,
            "mining_checkpoints": paired_income(games, [r[2] for r in trackers], until),
            "charged_apm_at_common_endpoint": all(
                game["end_tick"] == until for game in games
            ),
        }
        for arm, game, (completed, deaths, _, hall_deaths), details in zip(
            ("before", "after"), games, trackers, terran, strict=True
        ):
            if details is None:
                pair_result[arm] = evidence(game, result[arm], until)
            else:
                pair_result[arm] = {
                    "enemy_credited_losses": {
                        unit: result[arm]["ours"]["losses"].get(unit, 0)
                        for unit in ("SCV", *TERRAN_HALLS)
                    },
                    "wave_flyer_kills": {
                        "Banshee": result[arm]["enemy"]["losses"].get("Banshee", 0)
                    },
                    "trade": result[arm]["trade"],
                    "worker_count": result["workers"][0 if arm == "before" else 1],
                    "banshee_scv_losses": len(details["banshee_scv_deaths"]),
                    **details,
                }
            pair_result[arm]["air_transition"] = air_evidence(
                game, completed, deaths, until
            )
            pair_result[arm]["town_hall_losses"] = {
                "completed_lost": sum(
                    row["previously_completed"] for row in hall_deaths
                ),
                "enemy_credited": sum(row["enemy_credited"] for row in hall_deaths),
                "tracker_removals": hall_deaths,
            }
            if details is not None:
                pair_result[arm]["town_hall_losses"][
                    "enemy_credited_completed_lost"
                ] = sum(
                    row["previously_completed"] and row["enemy_credited"]
                    for row in hall_deaths
                )
            pair_result[arm]["whole_trial_camera_free_charged_apm"] = result[arm][
                "apm"
            ]["charged_events_per_minute"]
        return pair_result

    with ThreadPoolExecutor(jobs) as pool:
        pairs = list(pool.map(pair, cases))
    if sha256(map_path) != map_digest or any(
        sha256(path / "siege") != digest for path, digest in arms
    ):
        raise ValueError("map or binary changed during the batch")
    return {
        "map": MAP,
        "map_sha256": map_digest,
        "home": HOME,
        "seed": SEED,
        "caps": CAPS,
        "arm_binary_sha256": [digest for _, digest in arms],
        "pairs": pairs,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("base", type=Path)
    parser.add_argument("staffed", type=Path)
    parser.add_argument(
        "--review", action="store_true", help="review saved trials only"
    )
    parser.add_argument("--race", choices=("Zerg", "Terran"), default="Zerg")
    parser.add_argument("--cases", nargs="+")
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()
    available_cases = CASES if args.race == "Zerg" else TERRAN_CASES
    cases = args.cases if args.cases is not None else list(available_cases)
    if unknown := set(cases) - available_cases.keys():
        parser.error(f"unknown {args.race} cases: {', '.join(sorted(unknown))}")
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    # The replay decoder can also use the arena's local protocol packages.
    pylibs = args.arena.resolve() / "pylibs"
    if pylibs.is_dir():
        sys.path.append(str(pylibs))
    result = run(
        args.arena,
        args.base,
        args.staffed,
        cases,
        jobs=args.jobs,
        review=args.review,
        race=args.race,
    )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
