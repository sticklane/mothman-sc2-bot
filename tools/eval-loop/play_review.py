"""Build local replay comparisons for both sides of every arena fixture."""

import hashlib
import json
import math
import re
from pathlib import Path

from clips import WORKERS
from pro import DEFAULT_REFERENCE, _replay_tools

ROOT = Path(__file__).resolve().parent / "runtime"
FPS = 22.4
TRACKER_VERSION = 2
WARP_INS = {
    "Adept",
    "Archon",
    "DarkTemplar",
    "HighTemplar",
    "Sentry",
    "Stalker",
    "Zealot",
}
BASE = {"Nexus": "P", "CommandCenter": "T", "Hatchery": "Z"}
PROS = {
    "Bly",
    "Bunny",
    "Classic",
    "Cloudy",
    "Dark",
    "DnS",
    "Elazer",
    "FalconsSolar",
    "GuMiho",
    "Harstem",
    "Has",
    "HeroMarine",
    "JonSnow",
    "LiquidClem",
    "MaNa",
    "PiLiPiLi",
    "Reynor",
    "Rogue",
    "SHIN",
    "Serral",
    "ShoWTimE",
    "SpeCial",
    "Stats",
    "TRUE",
    "TooDming",
    "VITmaru",
    "Zanster",
    "Zest",
    "herO",
    "sOs",
    "trigger",
    "Creator",
    "soO",
    "Oliveira",
    "SKillous",
    "Nina",
    "MaSa",
    "LiquidSnute",
    "Clem",
    "DRG",
    "ByuN",
    "TIME",
    "Vindicta",
    "Astrea",
}
OMIT = {
    "Larva",
    "Egg",
    "Cocoon",
    "Interceptor",
    "Broodling",
    "MULE",
    "KD8Charge",
    "ReaperPlaceholder",
    "AdeptPhaseShift",
    "DisruptorPhased",
    "LocustMP",
    "LocustMPFlying",
}
PRODUCTION = {
    "Gateway",
    "Barracks",
    "Factory",
    "Starport",
    "Stargate",
    "RoboticsFacility",
    "SpawningPool",
    "RoachWarren",
    "BanelingNest",
    "PhotonCannon",
    "SpineCrawler",
    "Bunker",
}


def clean(raw):
    return raw.decode(errors="replace") if isinstance(raw, bytes) else str(raw)


def separate_warp_ins(game):
    """SC2 sends init and done for both structures and units warping in."""
    warps = [row for row in game["buildings"] if row[2] in WARP_INS]
    if not warps:
        return False
    game["buildings"] = [row for row in game["buildings"] if row[2] not in WARP_INS]
    for _, side, unit, x, y, done, _, idx in warps:
        if done is not None:
            game["born"].append([done, side, unit, x, y, idx])
    game["born"].sort(key=lambda row: row[0])
    for death in game["kills"]:
        if death[2] in WARP_INS:
            death[-1] = False
    return True


def parse(path):
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    details = protocol.decode_replay_details(archive.read_file("replay.details"))
    players = [p for p in details["m_playerList"] if p["m_observe"] == 0]
    if len(players) != 2:
        raise ValueError("Expected two players")
    names = [clean(p["m_name"]).split("<sp/>")[-1] for p in players]
    raw_details, _ = tools.decode_versioned(archive.read_file("replay.details"), 0)
    game = {
        "speed": raw_details.get(12),
        "map": clean(details["m_title"]),
        "names": names,
        "result": [p["m_result"] for p in players],
        "build": header["m_version"]["m_baseBuild"],
        "end": header["m_elapsedGameLoops"],
        "buildings": [],
        "born": [],
        "kills": [],
        "positions": [],
        "upgrades": [],
        "bases": {},
    }
    units = {}
    buildings = {}
    for event in protocol.decode_replay_tracker_events(
        archive.read_file("replay.tracker.events")
    ):
        kind = event["_event"].split(".")[-1]
        tick = event["_gameloop"]
        if kind == "SUnitPositionsEvent":
            idx = event["m_firstUnitIndex"]
            items = event["m_items"]
            for j in range(0, len(items) - 2, 3):
                idx += items[j]
                if idx in units:
                    side, name, _ = units[idx]
                    if name not in OMIT:
                        game["positions"].append(
                            [tick, side, name, items[j + 1], items[j + 2], idx]
                        )
            continue
        if kind == "SUpgradeEvent":
            game["upgrades"].append(
                [tick, event["m_playerId"], clean(event["m_upgradeTypeName"])]
            )
            continue
        idx = event.get("m_unitTagIndex")
        tag = (idx, event.get("m_unitTagRecycle"))
        x, y = event.get("m_x"), event.get("m_y")
        if kind in ("SUnitInitEvent", "SUnitBornEvent"):
            side = event["m_controlPlayerId"]
            if side not in (1, 2):
                continue
            name = clean(event["m_unitTypeName"])
            units[idx] = (side, name, tag)
            if tick == 0 and name in BASE:
                game["bases"][str(side)] = [BASE[name], x, y]
            if (
                kind == "SUnitInitEvent"
                or name in BASE
                or name.startswith("CreepTumor")
                or name in ("AutoTurret", "NydusCanal")
            ):
                row = [
                    tick,
                    side,
                    name,
                    x,
                    y,
                    tick if kind == "SUnitBornEvent" else None,
                    None,
                    idx,
                ]
                buildings[tag] = row
                game["buildings"].append(row)
            elif name not in OMIT:
                game["born"].append([tick, side, name, x, y, idx])
        elif idx in units and units[idx][2] == tag:
            side, name, _ = units[idx]
            if kind == "SUnitDoneEvent" and tag in buildings:
                buildings[tag][5] = tick
            elif kind == "SUnitTypeChangeEvent":
                new = clean(event["m_unitTypeName"])
                units[idx] = (side, new, tag)
                if tag in buildings:
                    game["upgrades"].append([tick, side, name + " → " + new])
                elif new not in OMIT:
                    game["born"].append([tick, side, new, None, None, idx])
            elif kind == "SUnitOwnerChangeEvent":
                units[idx] = (event["m_controlPlayerId"], name, tag)
            elif kind == "SUnitDiedEvent":
                killer = event.get("m_killerPlayerId")
                k = units.get(event.get("m_killerUnitTagIndex"))
                if tag in buildings:
                    buildings[tag][6] = tick
                if killer in (1, 2) and side == 3 - killer and name not in OMIT:
                    attacker = (
                        k[1]
                        if k and k[2][1] == event.get("m_killerUnitTagRecycle")
                        else ""
                    )
                    game["kills"].append(
                        [tick, side, name, x, y, attacker, tag in buildings]
                    )
                del units[idx]
    if not game["born"] and not game["buildings"] and not game["positions"]:
        raise ValueError("No usable tracker data")
    separate_warp_ins(game)
    return game


def norm_map(s):
    return re.sub(r"(aie(_v\d+)?| le)$", "", s.lower().strip()).strip()


def profile(game, side):
    other = 3 - side
    race, x, y = game["bases"][str(side)]
    enemy, ex, ey = game["bases"][str(other)]

    def near(row):
        return math.hypot(row[3] - x, row[4] - y)

    enemy_builds = [r for r in game["buildings"] if r[1] == other and r[0] > 0]
    starts = {}
    for r in enemy_builds:
        starts.setdefault(r[2], r[0])
    pool = starts.get("SpawningPool")
    h = starts.get("Hatchery", float("inf"))
    forward = next(
        (
            r
            for r in enemy_builds
            if r[0] < 180 * FPS
            and r[2] in PRODUCTION
            and near(r) < math.hypot(r[3] - ex, r[4] - ey)
        ),
        None,
    )
    if forward:
        opening = "Forward " + forward[2]
    elif pool is not None and pool <= 30 * FPS and pool < h:
        opening = "Pool by 0:30"
    elif enemy == "Z":
        opening = (
            "Hatchery first"
            if h < (pool or math.inf)
            else "Pool first"
            if pool
            else "Unknown"
        )
    elif enemy == "T":
        early = sum(
            r[2] == "Barracks"
            and r[0] < min(starts.get("CommandCenter", math.inf), 120 * FPS)
            for r in enemy_builds
        )
        opening = (
            "Multiple early Barracks"
            if early >= 2
            else "Factory before expansion"
            if starts.get("Factory", math.inf) < starts.get("CommandCenter", math.inf)
            else "Terran expansion"
            if "CommandCenter" in starts
            else "Unknown"
        )
    else:
        early = sum(
            r[2] == "Gateway" and r[0] < min(starts.get("Nexus", math.inf), 120 * FPS)
            for r in enemy_builds
        )
        opening = (
            "Multiple early Gateways"
            if early >= 2
            else "Forge first"
            if starts.get("Forge", math.inf) < starts.get("Gateway", math.inf)
            else "Nexus first"
            if starts.get("Nexus", math.inf) < starts.get("Gateway", math.inf)
            else "Gateway first"
            if "Gateway" in starts
            else "Unknown"
        )
    kills = game["kills"]
    lost = [r for r in kills if r[1] == side and r[0] < 300 * FPS]
    troops = [
        r
        for r in game["born"]
        if r[1] == side
        and r[2] not in WORKERS | {"Overlord", "OverlordTransport", "Observer"}
        and r[0] > 0
        and r[3] is not None
    ]
    contact = next((r[0] for r in kills if near(r) <= 40), None)
    first = next(
        (r for r in game["buildings"] if r[1] == side and r[2] in PRODUCTION), None
    )
    return {
        "base": [x, y],
        "side": side,
        "match": race + "v" + enemy,
        "opening": opening,
        "pool": pool,
        "workers": sum(r[2] in WORKERS for r in lost),
        "structures": sum(r[6] for r in lost),
        "contact": contact,
        "production": first[0] if first else None,
        "distance": round(near(first), 1) if first else None,
        "first": troops[0][0] if troops else None,
        "unit": troops[0][2] if troops else None,
        "map": game["map"],
        "name": game["names"][side - 1],
        "opp": game["names"][other - 1],
        "end": game["end"],
        "build": game["build"],
    }


def save(path, data):
    tmp = path.with_suffix(".part")
    tmp.write_text(data)
    tmp.replace(path)


def encode(data):
    return json.dumps(data, ensure_ascii=False, separators=(",", ":")).replace(
        "<", "\\u003c"
    )


def references(out):
    cache = out / "players.json"
    packs = sorted((out.parent.parent / "inputs/pro-packs").glob("*/*.SC2Replay"))
    stamp = [
        DEFAULT_REFERENCE.stat().st_mtime_ns,
        [[p.stem, p.stat().st_mtime_ns] for p in packs],
        TRACKER_VERSION,
    ]
    if cache.exists() and json.loads(cache.read_text())["stamp"] == stamp:
        return json.loads(cache.read_text())["rows"]
    rows = []
    seen = set()
    for line in DEFAULT_REFERENCE.read_text().splitlines():
        r = json.loads(line)
        if r["pid"] != 1 or not {r["player_name"], r["opponent_name"]} <= PROS:
            continue
        path = Path(r["replay_path"])

        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest in seen:
            continue
        seen.add(digest)
        game = parse(path)
        key = "pro" + digest
        game["source"] = path.name
        save(out / (key + ".js"), f"storeGame({encode(key)},{encode(game)})")
        rows.extend([dict(profile(game, i), key=key) for i in (1, 2)])
    for path in packs:
        if path.stem in seen:
            continue
        if (
            not re.fullmatch("[0-9a-f]{64}", path.stem)
            or hashlib.sha256(path.read_bytes()).hexdigest() != path.stem
        ):
            continue
        game = parse(path)
        if game["speed"] != 4 or len(game["bases"]) != 2 or game["build"] < 38215:
            continue
        key = "pro" + path.stem
        game["source"] = path.parent.name
        seen.add(path.stem)
        save(out / (key + ".js"), f"storeGame({encode(key)},{encode(game)})")
        rows.extend([dict(profile(game, i), key=key) for i in (1, 2)])
    save(cache, encode({"stamp": stamp, "rows": rows}))
    return rows
