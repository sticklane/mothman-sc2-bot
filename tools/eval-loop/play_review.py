"""Build local replay comparisons for both sides of every arena fixture."""

import hashlib
import json
import math
import re
from datetime import UTC, datetime
from pathlib import Path

from clips import WORKERS, hallucinated
from pro import DEFAULT_REFERENCE, _replay_tools

ROOT = Path(__file__).resolve().parent / "runtime"
FPS = 22.4
# Earlier tracker records lack the identity of a lifting town hall.
TRACKER_VERSION = 6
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
HALLS = set(BASE) | {
    "Lair",
    "Hive",
    "OrbitalCommand",
    "PlanetaryFortress",
    "CommandCenterFlying",
    "OrbitalCommandFlying",
}
FLYING_HALLS = {"CommandCenterFlying", "OrbitalCommandFlying"}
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
    # Preserve starts and incomplete arrivals before normalizing the birth list.
    # Archon merges use the same tracker events but do not use a power field.
    game["warp_ins"] = [row for row in warps if row[2] != "Archon"]
    for _, side, unit, x, y, done, _, idx in warps:
        if done is not None:
            game["born"].append([done, side, unit, x, y, idx])
    game["born"].sort(key=lambda row: row[0])
    for death in game["kills"]:
        if death[2] in WARP_INS:
            death[-1] = False
    return True


def warp_arrivals(game, side):
    """Measure each warp at a live base separately, including simultaneous fights."""
    bases = [r for r in game["buildings"] if r[1] == side and r[2] == "Nexus"]
    main = next((r for r in bases if r[0] == 0), None)
    workers = [r for r in game["kills"] if r[1] == side and r[2] in WORKERS]
    # Mode switches have no birth location. A newly built Prism does.
    transport = {t for t, s, name, x, *_ in game.get("born", [])
                 if s == side and name == "WarpPrism" and x is None}
    enemy_kills = {(t, name, x, y) for t, s, name, x, y, *_ in game["kills"] if s == side}
    for tick, owner, unit, x, y, done, gone, _ in game.get("warp_ins", []):
        if owner != side:
            continue
        live = [
            r for r in bases
            if r[5] is not None and r[5] <= tick and (r[6] is None or r[6] > tick)
        ]
        def distance(r, x=x, y=y):
            # Tracker cells for an odd-width building reference its center tile.
            return math.hypot(x - r[3] - 0.5, y - r[4] - 0.5)

        base = min(live, key=distance, default=None)
        # Keep both versions observable for a full slow warp. A Nexus
        # completed on loop zero is live until its actual death.
        expansion = (
            len(live) == 2 and main in live and base is not main
            and distance(main) > 22 and distance(base) <= 14
            and math.hypot(base[3] - main[3], base[4] - main[4]) > 18
            and tick + 256 <= game["end"]
        )
        loops = None if done is None else done - tick
        after_switch = (
            done is None and gone is not None and gone > tick
            and gone - 1 in transport and (gone, unit, x, y) not in enemy_kills
        )
        yield {
            "start": tick, "unit": unit, "at": [x, y], "loops": loops,
            "duration": {81: "fast", 256: "slow", None: "unfinished"}.get(loops, "other"),
            "prism_switch_loop": gone - 1 if after_switch else None,
            "near_nexus": bool(base and distance(base) <= 22),
            "two_base_expansion": expansion,
            "nearby_worker_losses": [
                r[0] for r in workers
                if done is not None and tick <= r[0] < done
                and math.hypot(x - r[3], y - r[4]) <= 14
            ],
        }


def played_year(filetime):
    try:
        return datetime.fromtimestamp(filetime / 10**7 - 11644473600, UTC).year
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def standard_start(game):
    workers = [0, 0]
    for tick, side, name, *_ in game["born"]:
        if tick == 0 and side in (1, 2) and name in WORKERS:
            workers[side - 1] += 1
    return workers == [12, 12] and game.get("patch") != "5.0.16"


def exclusion(game):
    if not game.get("patch") or not game.get("build"):
        return "unknown build"
    if game["patch"] == "5.0.16":
        return "5.0.16"
    if game.get("year") not in (2024, 2025, 2026):
        return "outside 2024 to 2026 or undated"
    if not standard_start(game):
        return "nonstandard start"
    return ""


def peer_priority(build, other):
    # Prefer the same rules, then recent play among comparably close scenes.
    return (build != other["baseBuild"], 0.35 if other["year"] == 2024 else 0)


def peer_limit(ranked, build):
    # Never dilute a sufficient same-build sample with other patches.
    exact = [p for p in ranked if p[-2]["baseBuild"] == build]
    return (exact if len(exact) >= 3 else ranked)[:8]


class MissingReplayStream(ValueError):
    """The replay may still have orders or partial tracker evidence."""


class NonDuel(ValueError):
    def __init__(self, players, title):
        super().__init__("Expected two players")
        self.players = players
        self.title = title


def parse(path, *, include_uncredited_halls=False, on_tracker_event=None):
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    details_data = archive.read_file("replay.details")
    if details_data is None:
        raise MissingReplayStream("missing replay details")
    details = protocol.decode_replay_details(details_data)
    players = [p for p in details["m_playerList"] if p["m_observe"] == 0]
    if len(players) != 2:
        raise NonDuel(len(players), clean(details["m_title"]))
    names = [clean(p["m_name"]).split("<sp/>")[-1] for p in players]
    raw_details, _ = tools.decode_versioned(details_data, 0)
    version = header["m_version"]
    parts = [version.get(k) for k in ("m_major", "m_minor", "m_revision")]
    game = {
        "year": played_year(raw_details.get(5)),
        "patch": ".".join(map(str, parts)) if None not in parts else None,
        "speed": raw_details.get(12),
        "map": clean(details["m_title"]),
        "names": names,
        "result": [p["m_result"] for p in players],
        "build": header["m_version"]["m_baseBuild"],
        "end": header["m_elapsedGameLoops"],
        "buildings": [],
        "born": [],
        "kills": [],
        "siege_fire": [],
        "shades": [],
        "hallucinations": [],
        "positions": [],
        "upgrades": [],
        "bases": {},
    }
    if include_uncredited_halls:
        game["uncredited_halls"] = []
    units = {}
    retired = {}
    untagged = []
    buildings = {}
    shades = {}
    illusions = {}
    tracker = archive.read_file("replay.tracker.events")
    if tracker is None:
        raise MissingReplayStream("missing replay tracker stream")
    for event in protocol.decode_replay_tracker_events(tracker):
        if on_tracker_event is not None:
            on_tracker_event(event)
        kind = event["_event"].split(".")[-1]
        tick = event["_gameloop"]
        if kind == "SUnitPositionsEvent":
            idx = event["m_firstUnitIndex"]
            items = event["m_items"]
            for j in range(0, len(items) - 2, 3):
                idx += items[j]
                if idx in units:
                    side, name, live_tag = units[idx]
                    if live_tag in illusions:
                        illusions[live_tag][10].append([tick, items[j + 1], items[j + 2]])
                    elif name not in OMIT:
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
            if kind == "SUnitBornEvent" and hallucinated(event):
                # Keep the path and endpoint for scouting review, separate from
                # paid units and combat. Recycled indices can later be real units.
                row = [tick, side, name, x, y, idx, None, None, None, None, []]
                illusions[tag] = row
                game["hallucinations"].append(row)
                continue
            if name == "AdeptPhaseShift":
                # Expiration and cancellation have no enemy killer. Keep both
                # out of casualty counts and match endpoints by recycled tag.
                shades[tag] = [tick, side, x, y, None, None, None]
                game["shades"].append(shades[tag])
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
            if tag in illusions:
                if kind == "SUnitDiedEvent":
                    # The caster is often credited for expiration.
                    enemy = event.get("m_killerPlayerId") == 3 - side
                    illusions.pop(tag)[6:10] = [tick, x, y, enemy]
                    del units[idx]
                continue
            if kind == "SUnitDoneEvent" and tag in buildings:
                buildings[tag][5] = tick
            elif kind == "SUnitTypeChangeEvent":
                new = clean(event["m_unitTypeName"])
                units[idx] = (side, new, tag)
                if tag in buildings:
                    game["upgrades"].append([tick, side, name + " → " + new])
                    if new in FLYING_HALLS:
                        # A type change has no destination. Wait for a grounded
                        # position before assigning another defense to this hall.
                        game.setdefault("hall_moves", []).append([tick, side, idx, None, None])
                elif new not in OMIT:
                    game["born"].append([tick, side, new, None, None, idx])
            elif kind == "SUnitOwnerChangeEvent":
                units[idx] = (event["m_controlPlayerId"], name, tag)
            elif kind == "SUnitDiedEvent":
                if tag in shades:
                    shades.pop(tag)[4:] = [tick, x, y]
                killer = event.get("m_killerPlayerId")
                killer_tag = (event.get("m_killerUnitTagIndex"), event.get("m_killerUnitTagRecycle"))
                k = units.get(killer_tag[0])
                # Detonations and projectiles can resolve after the attacker's
                # death. Only live units may contribute positions or be victims.
                if not k or k[2] != killer_tag:
                    k = retired.get(killer_tag)
                if tag in buildings:
                    buildings[tag][6] = tick
                    if name in HALLS and name not in FLYING_HALLS and buildings[tag][2] == "CommandCenter":
                        # A grounded death may be the first location after a
                        # lift. It can anchor this loop and subsequent losses.
                        game.setdefault("hall_moves", []).append([tick, side, idx, x, y])
                # Keep friendly splash out of enemy-kill scores. A cancelled
                # structure can also report its own player as the killer.
                if (
                    side in (1, 2) and killer in (1, 2) and name not in OMIT
                    and k and k[0] == killer and k[1] == "SiegeTankSieged"
                    and k[2] != tag and k[2] not in illusions
                ):
                    game["siege_fire"].append(
                        [tick, side, name, x, y, killer, f"{k[2][0]}.{k[2][1]}"]
                    )
                if killer in (1, 2) and side == 3 - killer and name not in OMIT:
                    attacker = k[1] if k and k[2] not in illusions else ""
                    death = [tick, side, name, x, y, attacker, tag in buildings]
                    game["kills"].append(death)
                    if killer_tag[0] is None:
                        untagged.append(death)
                elif (include_uncredited_halls and side in (1, 2) and name in HALLS
                      and tag in buildings and buildings[tag][5] is not None):
                    # A completed hall can die without enemy credit. Keep its
                    # final form and location, excluding construction cancels.
                    game["uncredited_halls"].append([tick, side, name, x, y, idx])
                retired[tag] = units.pop(idx)
    if not game["born"] and not game["buildings"] and not game["positions"]:
        raise ValueError("No usable tracker data")
    separate_warp_ins(game)
    # Warp-ins look like structures until the shared death records are normalized.
    game["untagged_losses"] = [death[:5] for death in untagged if not death[-1]]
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
        "year": game.get("year"),
        "patch": game.get("patch"),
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
        "played-2024-26-standard-v1",
    ]
    if cache.exists() and json.loads(cache.read_text())["stamp"] == stamp:
        return json.loads(cache.read_text())["rows"]
    rows = []
    seen = set()
    excluded = {}

    def record(game, digest, source):
        key = "pro" + digest
        seen.add(digest)
        game["source"] = source
        save(out / (key + ".js"), f"storeGame({encode(key)},{encode(game)})")
        reason = exclusion(game)
        if reason:
            excluded[digest] = reason
        else:
            rows.extend([dict(profile(game, i), key=key) for i in (1, 2)])

    for line in DEFAULT_REFERENCE.read_text().splitlines():
        r = json.loads(line)
        if r["pid"] != 1 or not {r["player_name"], r["opponent_name"]} <= PROS:
            continue
        path = Path(r["replay_path"])

        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest in seen:
            continue
        record(parse(path), digest, path.name)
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
        record(game, path.stem, path.parent.name)
    save(cache, encode({"stamp": stamp, "rows": rows, "excluded": excluded}))
    return rows
