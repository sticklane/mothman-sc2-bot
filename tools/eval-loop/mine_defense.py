"""Compare mining and cleanup after an isolated mine or a supported raid."""

import argparse
import gzip
import hashlib
import json
import shutil
from collections import Counter
from pathlib import Path

from clips import WORKERS, _streams
from interactions import impacts, windows
from mine_exposure import encounters
from mix_drills import arena_module
from pair_events import extract, tag
from pair_vision import LOOKBACK, STEP, leadup, visible
from play_review import parse, save
from raid_targets import main_pressure
from replay_archive import OUTPUT
from tactics import _verdict
from worker_redirects import drill_moves
from worker_routes import recovery, reinforcement_timing

DEFENDERS = {
    "Protoss": ("probe", "observer"),
    "Zerg": ("drone", "overseer"),
    "Terran": ("scv", "raven"),
}
MINE = "widow-mine-burrowed"


# Combat power at the same supply varies across races.
SUPPORT = {"Protoss": ("stalker", 2), "Terran": ("marine", 1), "Zerg": ("roach", 2)}


def scenarios(
    long=False, paired_mining=False, guards=False, marines=3, shelter=False, support=0
):
    if support and (not shelter or support not in (2, 4, 6, 10)):
        raise ValueError(
            "reinforcements require a shelter drill with 2, 4, 6 or 10 supply"
        )
    if shelter and paired_mining:
        raise ValueError("paired mining needs a single base")
    # The first mine in 5212975 stopped 5.5 tiles from the last Nexus.
    # Rotate the approach away from minerals and vary the second mine's flank.
    rear = [MINE, 1, 7.25, -2] if long else [MINE, 1, 8, 2]
    for race, (worker, detector) in DEFENDERS.items():
        for case, companions in (
            ("two", [rear]),
            ("one", []),
            ("guard", [["marine", marines, 4, 2]]),
        ):
            if (guards or shelter) and case != "guard":
                continue
            mode = "shelter" if shelter else "mine"
            description = (
                "Guarded mine raid with an unopposed natural."
                if shelter
                else "Workers defending a single mining base against a mine with or without support."
            )
            natural = [[worker, 8, -4, 0]]
            if support:
                unit, cost = SUPPORT[race]
                natural.append([unit, support // cost, 4, 0])
                mode = "shelter-backup"
                description = f"{support} supply of ground defenders start at the natural during a guarded mine raid at the main."
            yield {
                "paired_mining": paired_mining,
                "id": f"sc2-def-{mode}-{race[0].lower()}-{case}",
                "our_race": race,
                "enemy_race": "Terran",
                "description": description,
                **({"p1_natural_units": natural} if shelter else {}),
                "tier": "econ-harass",
                "category": "runby-defense",
                "fast_core": False,
                "source": "replay-review",
                "terrain": "mineral-line-harass",
                "scoring_mode": "mineral-defense",
                "pass_net_econ_min": 250,
                "use_main_base": True,
                "patterns": ["mineral-defense-uptime"],
                "p1_units": [[worker, 16, -4, 0], [detector, 1, 1, 0]],
                "p2_units": [[MINE, 1, 5.5, 0], *companions],
                "max_loops": 1120 if long else 672,
            }


# Fixed synthetic probes. Keep the historical case letter in the replay ID.
APPROACHES = {
    "roach": ("a", "roach", 5, 1, 11.5, 0),
    "stalker": ("b", "stalker", 4, 1, 11.5, 0),
    "marine": ("c", "marine", 8, 1, 11.5, 0),
    "reinforced": ("d", "roach", 5, 1, 11.5, 4),
    "six": ("s", "roach", 5, 1, 11.5, 6),
    "ten": ("t", "roach", 5, 1, 11.5, 10),
    "front": ("e", "roach", 5, 10, 4, 0),
    "opposite": ("f", "roach", 5, 1, -11.5, 0),
    "hydralisk": ("h", "hydralisk", 5, 1, 11.5, 0),
    "marauder": ("m", "marauder", 5, 1, -11.5, 0),
}


def approaches(case, *, extended=False, race=None):
    letter, unit, count, x, y, support = APPROACHES[case]
    enemy = {
        "roach": "Zerg",
        "stalker": "Protoss",
        "marine": "Terran",
        "hydralisk": "Zerg",
        "marauder": "Terran",
    }[unit]
    for spec in scenarios(long=True, shelter=True, support=support):
        if race and race != spec["our_race"]:
            continue
        yield dict(
            spec,
            id=spec["id"].replace("guard", letter + unit)
            + ("-90s" if extended else ""),
            max_loops=2016 if extended else spec["max_loops"],
            enemy_race=enemy,
            p2_units=[[unit, count, x, y]],
            description="A ranged group approaches the main while a second base is mining.",
        )


def stage(folder, rows, *, attackers=False):
    """Use the same player view as pair_vision with one replay per exercise."""
    # A rejected spawn produces no replay. Leave the stage reusable for the
    # played lobby, even when a later scenario in the batch is missing.
    sources = []
    for spec in sorted(rows, key=lambda s: s["id"]):
        paths = list((folder / spec["id"] / "replays").glob("*.SC2Replay"))
        if len(paths) != 1:
            raise ValueError(f"need one completed replay for {spec['id']} in {folder}")
        sources.append((spec, paths[0]))
    capture = folder / "attacker" if attackers else folder
    if attackers:
        capture.mkdir()
    dest = capture / "in"
    dest.mkdir()
    (capture / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    games = []
    for mid, (spec, replay) in enumerate(sources):
        data = replay.read_bytes()
        (dest / f"{mid}.SC2Replay").write_bytes(data)
        stop = spec["max_loops"]
        shelter = spec["id"].startswith("sc2-def-shelter-")
        if spec.get("paired_mining") or shelter:
            stop = parse(replay)["end"] - 1
        games.append(
            {
                "mid": mid,
                "sha": hashlib.sha256(data).hexdigest(),
                "side": 2 if attackers else 1,
                "capture_forces": True,
                "capture_pairs": True,
                **({"capture_cargo": True} if shelter else {}),
                "sample_ticks": list(range(0, stop + 1, 4)),
            }
        )
        if shelter and not attackers and spec["p2_units"][0][0] != MINE:
            row = json.loads((folder / spec["id"] / "stream.jsonl").read_text())
            games[-1].update(
                crossing_tick=row["start_loop"],
                sites={k: v["xy"] for k, v in row["two_base_setup"].items()},
            )
    save(dest / "contacts.json", json.dumps({"games": games}))


def player_capture(folder, replay, build, stop, *, side=1):
    path = folder / "in/contacts.json"
    if not path.exists():
        return None, None
    sha = hashlib.sha256(replay.read_bytes()).hexdigest()
    (game,) = [g for g in json.loads(path.read_text())["games"] if g["sha"] == sha]
    with gzip.open(folder / "out" / f"{game['mid']}.json.gz") as stream:
        doc = json.load(stream)
    frames = doc["frames"]
    if (
        game["side"] != side
        or not game.get("capture_pairs")
        or game != doc["game"]
        or doc["build"] != build
        or [f["tick"] for f in frames] != list(range(0, stop + 1, 4))
    ):
        raise ValueError(f"incomplete or mismatched player capture for {replay}")
    crossings = [(f["tick"], f["crossing"]) for f in frames if "crossing" in f]
    crossing = None
    if "crossing_tick" in game:
        if len(crossings) != 1 or crossings[0][0] != game["crossing_tick"]:
            raise ValueError("missing crossing check at setup")
        crossing = crossings[0][1]
    return {f["tick"]: f["units"] for f in frames}, crossing


def player_frames(folder, replay, build, stop, *, side=1):
    return player_capture(folder, replay, build, stop, side=side)[0]


def worker_orders(folder, replay, build, stop):
    return mining_at(player_frames(folder, replay, build, stop), stop)


def mining_at(frames, stop):
    if not frames or stop not in frames:
        return None
    workers = [u for u in frames[stop] if not u[1] and u[2] in WORKERS]
    mining = sum(
        bool(u[14])
        and u[14][0][0] in (166, 167, 295, 296, 298, 299, 1183, 1184, 3666, 3667)
        for u in workers
    )
    return {"loop": stop, "workers": len(workers), "mining_orders": mining}


def guard_losses(index, tracker, start, end):
    """A mine can kill its own escort. Do not attribute those kills to workers."""
    units = index["units"]
    for event in tracker:
        loop = event["_gameloop"]
        if not start <= loop <= end or not event["_event"].endswith(".SUnitDiedEvent"):
            continue
        source, target = tag(event, "m_killerUnit"), tag(event)
        victim, killer = units.get(target), units.get(source)
        if not victim or victim[0] != 2 or victim[2] != "Marine":
            continue
        credit = event.get("m_killerPlayerId")
        name = killer[2] if killer and killer[0] == credit else None
        yield {"loop": loop, "tags": [source, target], "source": name, "side": credit}


def mine_impacts(events):
    for impact in impacts(events, {"WidowMine", "WidowMineBurrowed"}, WORKERS):
        # Only count Marines on the same side as the mine. The tracker
        # coordinates describe the target and cannot locate the shooter.
        impact["escort"] = [
            e
            for e in impact["prior"]
            if e["source" if e["side"] == impact["side"] else "target"] == "Marine"
        ]
        yield impact


def pro_impacts(folder, players):
    years = {r["key"]: r["year"] for r in json.loads(players.read_text())["rows"]}
    for path in sorted(folder.glob("pro*.json")):
        year = years.get(path.stem)
        if year not in (2024, 2025, 2026):
            continue
        data = json.loads(path.read_text())
        # Only tracker kills are available across all supported builds.
        events = [e for e in data["events"] if e[1] == "kill"]
        evidence = windows(dict(data, events=events, positions=[]), 11)
        yield {
            "key": path.stem,
            "year": year,
            "build": data["build"],
            "impacts": list(mine_impacts(evidence)),
        }


def contacts(events, frames, start, end):
    """Use the same two full unit tags and player vision as pro replay review."""
    result = []
    for e in events:
        if (
            e["kind"] != "kill"
            or not start <= e["loop"] <= end
            or (e["target"] if e["side"] == 2 else e["source"]) not in WORKERS
        ):
            continue
        if frames and e["side"] == 2:
            # Arena captures run on an absolute four-loop grid. Never sample
            # the impact itself, even if it falls exactly on that grid.
            ticks = range(0, e["loop"], STEP)[-(LOOKBACK // STEP) :]
            e = dict(e, leadup=leadup(e, frames, samples=ticks))
        result.append(e)
    return result


def start_identity(replay, frames, tick, requested):
    """Separate comparable formations from identical game instances."""
    with _streams(replay) as (archive, _, protocol):
        data = protocol.decode_replay_initdata(archive.read_file("replay.initData"))
        lobby = data["m_syncLobbyState"]["m_lobbyState"]

    def digest(units, tagged):
        rows = sorted(
            ([u[0] & 0xFFFFFFFF] if tagged else []) + u[1:]
            for u in units
            if not u[1] or visible(u)
        )
        return hashlib.sha256(json.dumps(rows).encode()).hexdigest()

    return {
        "requested_seed": requested,
        "lobby_seed": lobby["m_randomSeed"],
        "tagged_start": digest(frames[tick], True),
        "next_state": digest(frames[tick + STEP], False)
        if tick + STEP in frames
        else None,
    }


def trial(folder, spec):
    shelter = bool(spec.get("p1_natural_units"))
    path = folder / spec["id"]
    (record,) = (path / "stream.jsonl").read_text().splitlines()
    row = json.loads(record)
    verdict, _ = _verdict({"opponent_mode": "dummy"}, row)
    if verdict not in ("win", "loss") or row["id"] != spec["id"] or row["allow_macro"]:
        raise ValueError(f"wrong trial at {path}")
    (replay,) = (path / "replays").glob("*.SC2Replay")
    tracker = []
    game = parse(replay, on_tracker_event=tracker.append)
    if (
        game["names"] != [row["bot"], row["p2_bot"]]
        or game["bases"]["1"][0] != spec["our_race"][0]
    ):
        raise ValueError(f"wrong sides at {path}")
    attacker = spec["p2_units"][0][0].replace("-", "")
    (start,) = {
        t for t, p, n, *_ in game["born"] if p == 2 and n.lower() == attacker and t
    }
    spawns = sorted(
        (t, side, n, x, y)
        for t, side, n, x, y, _ in game["born"]
        if 0 < t <= start and side in (1, 2)
    )
    expected = Counter()
    for side in (1, 2):
        for name, count, *_ in spec[f"p{side}_units"] + spec.get(
            f"p{side}_natural_units", []
        ):
            expected[side, name.replace("-", "")] += count
    if Counter((p, n.lower()) for t, p, n, *_ in spawns) != expected:
        raise ValueError(f"unexpected spawn at {path}")
    end = start + spec["max_loops"]
    deaths = [d for d in game["kills"] if start <= d[0] <= end]
    causes = Counter(d[5] or "unknown" for d in deaths if d[1] == 1 and d[2] in WORKERS)
    workers = sum(causes.values())
    worker = DEFENDERS[spec["our_race"]][0]
    wipe = workers == expected[1, worker] > 0
    early = game["end"] < end or row["elapsed_frames"] < spec["max_loops"]
    if not 0 < row["elapsed_frames"] <= spec["max_loops"] + 8 or (
        early
        and not (
            wipe
            and row["end_reason"] == "ko_eliminated"
            and row.get("workers_lost") == workers
        )
    ):
        raise ValueError(f"wrong duration at {path}")
    setup = row.get("mining_setup")
    if bool(spec.get("paired_mining")) != bool(setup):
        raise ValueError(f"wrong mining setup mode at {path}")
    full = spec.get("paired_mining") or shelter
    cutoff = game["end"] - 1 if full else spec["max_loops"]
    frames, crossing = player_capture(folder, replay, game["build"], cutoff)
    extra = {}
    if shelter:
        tick = row["start_loop"]
        if not frames or tick not in frames or not start <= tick <= start + STEP:
            raise ValueError("need a complete shelter replay at the observed start")
        if attacker != MINE.replace("-", "") and not row.get("two_base_valid"):
            raise ValueError(f"invalid two-base setup at {path}")
        sites = row["two_base_setup"]
        extra = {
            # Compare the observed forces and orders independently of the
            # game-specific high word of each unit's own tag.
            "shelter_setup": [
                tick,
                sites,
                sorted(u[1:] for u in frames[tick] if not u[1] or visible(u)),
            ],
            "identity": start_identity(replay, frames, tick, row.get("duel_seed")),
            "lines": row["two_base"],
            "recovery": recovery(frames, tick, cutoff, sites, row["two_base"]),
        }
        if attacker != MINE.replace("-", ""):
            extra["moves"] = drill_moves(replay, tick, cutoff)
            other = folder / "attacker"
            attacks = (
                player_frames(other, replay, game["build"], cutoff, side=2)
                if other.exists()
                else None
            )
            if other.exists() and attacks is None:
                raise ValueError("missing attacker capture")
            extra["pressure"] = main_pressure(
                frames,
                tick,
                sites["main"]["xy"],
                row["two_base"]["main"]["hall"],
                attacks,
                attacker,
            )
            extra["window"] = spec["max_loops"]
            extra["crossing"] = crossing
            if crossing is not None:
                guards = sum(u[1] for u in spec["p1_natural_units"][1:])
                for lane, n in [
                    ("escape", sites["main"]["workers"]),
                    ("backup", guards),
                ]:
                    check = crossing[lane]
                    if check["tested"] != n or not 0 <= check["reachable"] <= n:
                        raise ValueError(f"incomplete {lane} check at {path}")
    index = extract(tracker, [])
    events = [
        e
        for e in windows(index, 11)
        if e["kind"] == "kill" and start <= e["loop"] <= end
    ]
    if shelter and len(spec["p1_natural_units"]) > 1:
        unit, count, *_ = spec["p1_natural_units"][1]
        extra["reinforcements"] = reinforcement_timing(
            frames, row, unit, count, index, end
        )
    pairs = contacts(events, frames if full else None, start, end)
    early_losses = sum(
        d[0] <= start + LOOKBACK and d[1] == 1 and d[2] in WORKERS for d in deaths
    )
    deaths = [(d[1], d[2]) for d in deaths]
    cleared = sum(p == 2 and n.startswith("WidowMine") for p, n in deaths)
    hall_lost = any(
        p == 1 and n in ("Nexus", "Hatchery", "CommandCenter") for p, n in deaths
    )
    if shelter:
        # A missing kill credit can hide a destroyed hall in the tracker.
        hall_lost = any(
            v["hall"][-1]["state"] == "destroyed" for v in extra["lines"].values()
        )
        if workers != row["workers_lost"]:
            raise ValueError(f"worker death credits disagree with arena at {path}")
    return {
        **extra,
        "revision": row["rev_id"],
        "map": game["map"],
        "build": game["build"],
        "base": game["bases"]["1"][1:],
        "spawns": spawns,
        "lost": workers,
        "lost_224": early_losses,
        "attackers_lost": sum(p == 2 for p, _ in deaths),
        "marines": expected[2, "marine"],
        "orders": mining_at(frames, max(frames) if shelter else spec["max_loops"]),
        "mining_setup": setup,
        "early_wipe": early,
        "causes": causes,
        "contacts": pairs,
        "encounters": list(
            encounters(
                ({"tick": t, "units": u} for t, u in frames.items() if t >= start),
                index,
                1,
                STEP,
            )
        )
        if frames and full
        else None,
        "impacts": list(mine_impacts(events)),
        "guard_losses": list(guard_losses(index, tracker, start, end)),
        "minerals": row.get("minerals_gathered"),
        "cleared": cleared,
        "hall_lost": hall_lost,
        "net": row["net_econ_score"],
        "duration": row["elapsed_frames"],
    }


def valid_dispatch(row):
    setup = row.get("mining_setup") or {}
    issued = setup.get("dispatch") or {}
    orders = issued.get("orders")
    return bool(
        orders
        and issued.get("loop") is not None
        and setup.get("seed") is not None
        and setup.get("step")
        and len(orders) == len(setup.get("miners", []))
        and all(order[-1] for order in orders)
    )


def same_dispatch(a, b):
    """Earlier Gather commands can match even when the engine redirects workers."""
    if not valid_dispatch(a) or not valid_dispatch(b):
        return None
    return all(a[k] == b[k] for k in ("map", "build", "base", "spawns")) and all(
        a["mining_setup"][k] == b["mining_setup"][k]
        for k in ("seed", "step", "dispatch")
    )


def compare(a, b):
    # Tracker coordinates are whole tiles. Do not claim identical sub-tile
    # starts or equal mining windows when the game advances an extra step.
    diff = {
        k: [a[k], b[k]]
        for k in ("map", "build", "base", "spawns", "duration")
        if a[k] != b[k]
    }

    for arm in (a, b):
        crossing = arm.get("crossing")
        if crossing is None:
            # Historical 50s reports predate path queries. Never pool them
            # with a newly checked arm or admit unchecked 90s trials.
            if arm.get("window") == 2016 or a.get("crossing") or b.get("crossing"):
                diff["missing_crossing"] = True
        else:
            for key in ("escape", "backup"):
                if crossing[key]["tested"] != crossing[key]["reachable"]:
                    diff["blocked_" + key] = True
    if a.get("window") != b.get("window"):
        diff["window"] = [a.get("window"), b.get("window")]
    if a.get("early_wipe") or b.get("early_wipe"):
        diff["early_wipe"] = [a["early_wipe"], b["early_wipe"]]
    # Different lobby seeds are possible even when the two clients requested
    # the same seed. Keep those trials as separate samples of the same setup.
    seeds = [arm.get("identity", {}).get("requested_seed") for arm in (a, b)]
    if seeds[0] != seeds[1]:
        diff["requested_seed"] = seeds
    if a.get("shelter_setup") != b.get("shelter_setup"):
        diff["shelter_setup"] = True
    x, y = a.get("mining_setup"), b.get("mining_setup")
    if x is not None or y is not None:
        if not all(valid_dispatch(r) for r in (a, b)):
            diff["missing_setup"] = True
        else:
            if x["errors"] or y["errors"]:
                diff["errors"] = [x["errors"], y["errors"]]
            for key in (
                "loop",
                "step",
                "seed",
                "dispatch",
                "minerals",
                "miners",
                "defenders",
                "attackers",
                "visible",
                "retargeted",
            ):
                if x.get(key) != y.get(key):
                    diff[key] = True
    return diff


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument(
        "--pro-pairs",
        type=Path,
        help="summarize earlier contacts around pro mine kills",
    )
    parser.add_argument("--players", type=Path, default=OUTPUT / "players.json")
    parser.add_argument(
        "--approach", choices=APPROACHES, help="two-base ranged raid with no mines"
    )
    parser.add_argument(
        "--extended", action="store_true", help="follow a ranged raid for 90 seconds"
    )
    parser.add_argument(
        "--race", choices=DEFENDERS, help="limit a ranged raid to one defending race"
    )
    parser.add_argument("--long", action="store_true")
    parser.add_argument("--paired-mining", action="store_true")
    parser.add_argument(
        "--shelter",
        action="store_true",
        help="guarded raid at the main with a second mining base",
    )
    parser.add_argument(
        "--support",
        type=int,
        choices=[2, 4, 6],
        default=0,
        help="supply of defenders starting at the natural",
    )
    parser.add_argument(
        "--marines", type=int, default=3, help="Marine count for the guarded variant"
    )
    parser.add_argument(
        "--guards", action="store_true", help="only Marine-supported raids"
    )
    parser.add_argument(
        "--stage", type=Path, help="prepare player captures for a trial folder"
    )
    parser.add_argument(
        "--stage-attacker",
        type=Path,
        help="prepare a second replay pass from the attacking side",
    )
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--candidate", type=Path)
    args = parser.parse_args()
    if args.candidate and not args.baseline:
        parser.error("--candidate requires --baseline")
    args.folder.mkdir(parents=True, exist_ok=True)
    if args.pro_pairs:
        games = list(pro_impacts(args.pro_pairs, args.players))
        if not games:
            raise ValueError("no dated pro replays in the pair index")
        save(args.folder / "pro-mines.json", json.dumps(games))
        for year in (2024, 2025, 2026):
            subset = [g for g in games if g["year"] == year]
            hits = [h for g in subset for h in g["impacts"]]
            print(
                year,
                len(subset),
                "games",
                len(hits),
                "impacts",
                sum(bool(h["escort"]) for h in hits),
                "with nearby Marine events",
            )
        return
    if args.marines < 1:
        parser.error("--marines must be positive")
    if args.support and not args.shelter:
        parser.error("--support requires --shelter")
    if (args.extended or args.race) and not args.approach:
        parser.error("--extended and --race require --approach")
    if args.approach and (
        args.paired_mining or args.guards or args.support or args.marines != 3
    ):
        parser.error("--approach defines its own armies and mining setup")
    rows = list(
        approaches(args.approach, extended=args.extended, race=args.race)
        if args.approach
        else scenarios(
            args.long,
            args.paired_mining,
            args.guards,
            args.marines,
            args.shelter,
            args.support,
        )
    )
    if args.stage_attacker:
        if not args.approach or args.stage:
            parser.error("use --stage-attacker with --approach and without --stage")
        stage(args.stage_attacker, rows, attackers=True)
        return
    if args.stage:
        stage(args.stage, rows)
        return
    if not args.baseline:
        out = args.folder / ("approaches.json" if args.approach else "mines.json")
        save(out, json.dumps({"schema_version": 3, "scenarios": rows}, indent=2))
        arena = arena_module()
        errors = arena.validate_scenarios(arena.load_scenarios(str(out)))
        if errors:
            raise ValueError(errors)
        for row in rows:
            print(row["id"])
        return
    base = {s["id"]: trial(args.baseline, s) for s in rows}
    if not args.candidate:
        save(
            args.folder / "starts.json",
            json.dumps({sid: [v + 0.5 for v in r["base"]] for sid, r in base.items()}),
        )
        return
    results = {}
    for spec in rows:
        sid = spec["id"]
        a, b = base[sid], trial(args.candidate, spec)
        diff = compare(a, b)
        results[sid] = {
            "baseline": a,
            "candidate": b,
            "differences": diff,
            "same_dispatch": same_dispatch(a, b),
        }
        if args.approach:
            results[sid].update(case=args.approach, race=spec["our_race"])
        print(
            sid,
            "worker losses",
            a["lost"],
            b["lost"],
            "attackers lost" if args.approach else "mines cleared",
            a["attackers_lost" if args.approach else "cleared"],
            b["attackers_lost" if args.approach else "cleared"],
            "net",
            a["net"],
            b["net"],
            "differences",
            ",".join(diff) or "none",
        )
    filename = "approach-results.json" if args.approach else "mine-results.json"
    save(args.folder / filename, json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
