"""Print first-six-minute replay evidence for the paired Rust and Racket release games."""

import argparse
import json
from collections import Counter
from itertools import pairwise
from pathlib import Path

from clips import _streams
from replay_apm import EVENTS
from scorecard import ENGINES

MINUTE = 1344
WORKER = {"Terran": "SCV", "Protoss": "Probe", "Zerg": "Drone"}
GAS = {"Refinery", "Assimilator", "Extractor"}
ARMY = {
    "Marine",
    "Marauder",
    "Reaper",
    "Ghost",
    "Hellion",
    "HellionTank",
    "Cyclone",
    "SiegeTank",
    "WidowMine",
    "Thor",
    "VikingFighter",
    "Medivac",
    "Liberator",
    "Raven",
    "Banshee",
    "Battlecruiser",
    "Zealot",
    "Stalker",
    "Sentry",
    "Adept",
    "HighTemplar",
    "DarkTemplar",
    "Archon",
    "Immortal",
    "Colossus",
    "Disruptor",
    "Phoenix",
    "VoidRay",
    "Oracle",
    "Tempest",
    "Carrier",
    "Mothership",
    "Zergling",
    "Queen",
    "Roach",
    "Ravager",
    "Baneling",
    "Hydralisk",
    "LurkerMP",
    "Infestor",
    "SwarmHostMP",
    "Ultralisk",
    "Mutalisk",
    "Corruptor",
    "BroodLord",
    "Viper",
}


def seconds(loop):
    return round(loop / 22.4, 2)


def gap(loops, end):
    lo, hi = max(
        pairwise([0, *[t for t in loops if 0 < t < end], end]),
        key=lambda pair: pair[1] - pair[0],
    )
    return seconds(lo), seconds(hi), seconds(hi - lo)


def read(path, config_root):
    with _streams(path) as (archive, header, protocol):
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        if details["m_gameSpeed"] != 4 or len(details["m_playerList"]) != 2:
            raise ValueError(f"{path}: expected a two-player Faster game")
        metadata = json.loads(archive.read_file("replay.gamemetadata.json"))
        apm = {p["PlayerID"]: p["APM"] for p in metadata["Players"]}
        players = {}
        for pid, player in enumerate(details["m_playerList"], 1):
            name = player["m_name"].decode()
            if name not in ENGINES:
                raise ValueError(f"{path}: unknown account {name}")
            cfg = json.loads((config_root / name / "bot_config.json").read_text())
            players[pid] = {
                "name": name,
                "race": player["m_race"].decode(),
                "selected_race": cfg["BotRace"],
                "apm": apm[pid],
                "implementation": "Racket"
                if cfg["BotPath"].endswith(".rkt")
                else "Rust",
                "opening": cfg.get("CheeseProfile", "standard"),
                "sample": [],
                "workers": [],
                "gas": [],
                "army": [],
                "orders": [],
                "first_worker_lost": None,
            }
        users, gas_tags, worker_tags = {}, {}, {}
        end = min(header["m_elapsedGameLoops"], 6 * MINUTE)
        for event in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            loop = event["_gameloop"]
            if loop > end:
                break
            kind = event["_event"].split(".")[-1]
            if kind == "SPlayerSetupEvent":
                users[event["m_userId"]] = event["m_playerId"]
            if kind == "SPlayerStatsEvent" and event["m_playerId"] in players:
                stats = event["m_stats"]
                players[event["m_playerId"]]["sample"].append(
                    (
                        loop,
                        stats["m_scoreValueWorkersActiveCount"],
                        stats["m_scoreValueFoodUsed"] / 4096,
                        stats["m_scoreValueFoodMade"] / 4096,
                        stats["m_scoreValueMineralsCurrent"],
                        stats["m_scoreValueVespeneCurrent"],
                    )
                )
            if kind not in {
                "SUnitInitEvent",
                "SUnitBornEvent",
                "SUnitDoneEvent",
                "SUnitDiedEvent",
            }:
                continue
            tag = (event["m_unitTagIndex"], event["m_unitTagRecycle"])
            if kind == "SUnitDoneEvent" and tag in gas_tags:
                pid, index = gas_tags.pop(tag)
                players[pid]["gas"][index]["completion"] = seconds(loop)
            if kind == "SUnitDiedEvent" and tag in worker_tags:
                pid = worker_tags.pop(tag)
                if (
                    event["m_killerPlayerId"] == 3 - pid
                    and players[pid]["first_worker_lost"] is None
                ):
                    players[pid]["first_worker_lost"] = seconds(loop)
            pid = event.get("m_controlPlayerId")
            if kind not in {"SUnitInitEvent", "SUnitBornEvent"} or pid not in players:
                continue
            row = players[pid]
            unit = event["m_unitTypeName"].decode()
            if kind == "SUnitInitEvent" and unit in GAS:
                gas_tags[tag] = pid, len(row["gas"])
                row["gas"].append(
                    {"unit": unit, "start": seconds(loop), "completion": None}
                )
            if kind == "SUnitBornEvent" and unit == WORKER[row["race"]]:
                worker_tags[tag] = pid
                if loop:
                    row["workers"].append(loop)
            if kind == "SUnitBornEvent" and unit in ARMY:
                row["army"].append((loop, unit))
        for event in protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        ):
            loop = event["_gameloop"]
            if loop >= end:
                break
            pid = users.get(event["_userid"]["m_userId"])
            kind = event["_event"].split(".")[-1]
            if pid in players and EVENTS.get(kind) in {"command", "target_update"}:
                players[pid]["orders"].append(loop)
        if set(users.values()) != set(players):
            raise ValueError(f"{path}: missing player mapping")
        for row in players.values():
            row["samples"] = {}
            for minute in [2, 3, 4, 6]:
                target = minute * MINUTE
                candidates = [
                    item for item in row["sample"] if target - 160 <= item[0] <= target
                ]
                if target <= header["m_elapsedGameLoops"] and candidates:
                    loop, workers, supply, cap, minerals, gas = candidates[-1]
                    row["samples"][minute] = {
                        "time": seconds(loop),
                        "workers": workers,
                        "supply": supply,
                        "cap": cap,
                        "minerals": minerals,
                        "gas": gas,
                    }
            row["early_worker_gap"] = gap(row["workers"], min(end, 3 * MINUTE))
            row["early_order_gap"] = gap(row["orders"], min(end, 2 * MINUTE))
            counts = Counter(loop // MINUTE for loop in row["orders"])
            row["orders_by_minute"] = [counts[minute] for minute in range(6)]
            row["worker_births"] = [seconds(loop) for loop in row.pop("workers")]
            row["army_births"] = [
                (seconds(loop), unit) for loop, unit in row.pop("army")
            ]
            row.pop("sample")
            row.pop("orders")
        return {
            "replay": path.name,
            "map": details["m_title"].decode(),
            "duration": seconds(header["m_elapsedGameLoops"]),
            "build": header["m_version"]["m_baseBuild"],
            "players": list(players.values()),
        }


def verify_pairs(games):
    seen = set()
    for game in games:
        rust, control = sorted(
            game["players"], key=lambda p: p["implementation"], reverse=True
        )
        name = rust["name"]
        expected = name[:-1] + "C" if name.endswith("R") else name + "2"
        if (
            rust["implementation"] != "Rust"
            or control["implementation"] != "Racket"
            or control["name"] != expected
            or name in seen
        ):
            raise ValueError(f"Unexpected release pair in {game['replay']}")
        seen.add(name)
    if seen != {f"Mothman-{race}{suffix}" for race in "ZTPX" for suffix in ("", "R")}:
        raise ValueError("Incomplete Rust release roster")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    options = parser.parse_args()
    replays = sorted((options.release / "runs/verified/replays").glob("*.SC2Replay"))
    if not replays:
        parser.error("there are no release replays")
    root = options.release / "cache/mothman_zip"
    games = [read(path, root) for path in replays]
    verify_pairs(games)
    print(json.dumps(games, indent=2))
