"""Find first defenses worth repeating even when the game result did not change."""

import json
import math
import re
import sqlite3
from contextlib import closing
from pathlib import Path

from clips import RENDERER_BUILD
from loop import read
from play_review import FPS, parse
from replay_archive import digest as replay_digest
from replay_archive import load
from situations import WINDOW


def verified_replays(docs, defense):
    """Pin the evidence to the actual two replays, even for unchanged wins."""
    keys = ("bot1", "bot2", "map", "random_seed")
    results = set()
    for arm, doc in docs.items():
        games = [
            g for g in doc["matches"] if [g.get(k) for k in keys] == defense["fixture"]
        ]
        if len(games) != 1:
            return False
        results.add(games[0].get("raw_result"))
        try:
            if replay_digest(Path(games[0]["replay_path"])) != defense[arm]["sha"]:
                return False
        except (OSError, KeyError, TypeError):
            return False
    return results in ({"Player1Win"}, {"Player2Win"})


def first_defense(db, sha):
    rows = db.execute(
        """SELECT matchup, tick, threat, context, outcome
           FROM cases JOIN sides USING (sha, side) JOIN games USING (sha)
           WHERE sha=? AND side=1 AND role='defend' AND complete=1
             AND source='loop' AND split='train' AND error='' AND threat!='Unknown'
           ORDER BY tick, seq""",
        (sha,),
    )
    for matchup, tick, threat, context, outcome in rows:
        ctx = json.loads(context)
        if ctx.get("scout") or ctx["site"] == "fallen base":
            continue
        return {
            "matchup": matchup,
            "threat": threat,
            "site": ctx["site"],
            "tick": tick,
            "workers": json.loads(outcome)["worker"][0],
            "sha": sha,
        }


def compare_first_defenses(db, row):
    if row["delta"] != 0 or row.get("differences") != []:
        return None
    if not re.fullmatch(r"[0-9]+-(external|screen)", row["run"]):
        return None
    fixture = row["fixture"]
    if (
        not isinstance(fixture, list)
        or len(fixture) != 4
        or not all(isinstance(x, (str, int)) for x in fixture)
    ):
        return None
    a, b = (first_defense(db, row[k]["sha"]) for k in ("candidate", "baseline"))
    if not a or not b or abs(a["tick"] - b["tick"]) > WINDOW:
        return None
    if any(a[k] != b[k] for k in ("matchup", "site", "threat")):
        return None
    if a["workers"] <= b["workers"]:
        return None
    return {"run": row["run"], "fixture": fixture, "candidate": a, "baseline": b}


DEFENSE_FILES = (
    "lib/perception/worker-route.rkt",
    "lib/tactics/worker-intercept.rkt",
    "lib/tactics/worker-retreat.rkt",
    "lib/tactics/mineral-line-defense.rkt",
    "lib/tactics/air-cover.rkt",
)


def defense_changed(prior, current):
    return any(
        k in prior and k in current and prior[k] != current[k] for k in DEFENSE_FILES
    )


def persistent_loss(original, repeat):
    """Check the same opening contact twice before allowing one post-change test."""
    if repeat["fixture"] != original["fixture"]:
        return False
    a, b = original["candidate"], repeat["candidate"]
    hashes = {
        d[arm]["sha"] for d in (original, repeat) for arm in ("baseline", "candidate")
    }
    return (
        all(a[k] == b[k] for k in ("matchup", "site", "threat"))
        and abs(a["tick"] - b["tick"]) <= WINDOW
        and len(hashes) == 4
    )


def defense_drops(runtime, reviews=None):
    """Use training replays only. Missing or busy archives should never stop play."""
    archive = runtime / "play/decisions/decisions.sqlite"
    openings = runtime / "opening-pairs.json"
    if not archive.is_file() or not openings.is_file():
        return []
    drops, repeats, openings_by_sha = [], [], {}
    try:
        with closing(
            sqlite3.connect(
                archive.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.1
            )
        ) as db:
            for row in read(openings):
                try:
                    drop = compare_first_defenses(db, row)
                    if not drop:
                        continue
                    if drop["candidate"]["workers"] - drop["baseline"]["workers"] >= 5:
                        drops.append(drop)
                    if reviews:
                        candidate = row["candidate"]
                        openings_by_sha[candidate["sha"]] = tuple(
                            candidate.get(k)
                            for k in ("opening", "production", "forward", "expanded")
                        )
                        source = reviews.get(row["run"])
                        if source and persistent_loss(source, drop):
                            repeats.append((source, drop))
                except (KeyError, TypeError, ValueError, IndexError, AttributeError):
                    continue
    except (OSError, sqlite3.Error, ValueError, TypeError):
        return []
    ordered = sorted(
        drops,
        key=lambda d: (
            d["candidate"]["tick"],
            d["baseline"]["workers"] - d["candidate"]["workers"],
            d["run"],
        ),
    )
    # The original must still qualify against the current training split. Never
    # use another follow-up as the source of a new test.
    for source, repeat in repeats:
        if source not in drops:
            continue
        old = openings_by_sha.get(source["candidate"]["sha"])
        new = openings_by_sha.get(repeat["candidate"]["sha"])
        if old == new and old and None not in old:
            ordered.append(dict(repeat, original_run=source["run"]))
    return ordered


GATEWAY = "lib/macro/bo-executor.rkt"
WALL = "lib/tactics/mineral-line-defense.rkt"


INTERCEPT = "lib/tactics/worker-intercept.rkt"
CLOCK = "lib/sc2-protobuf-ws.rkt"


def natural_defense(game):
    """Compare the first wave at a Hatchery started before Pool in ZvZ."""
    # The raw ability link in drone_orders is specific to the local SC2 build.
    if game.get("build") != RENDERER_BUILD or game["end"] < 180 * FPS:
        return None
    buildings = game["buildings"]
    pool = next(
        (t for t, i, u, *_ in buildings if i == 2 and u == "SpawningPool"), None
    )
    if not pool or pool > 30 * FPS:
        return None
    wave = [
        t
        for t, i, u, *_ in game["born"]
        if i == 2 and u == "Zergling" and t <= 105 * FPS
    ]
    if len(wave) < 6:
        return None
    natural = next((r for r in buildings if r[0] and r[1:3] == [1, "Hatchery"]), None)
    if not natural or natural[0] > 120 * FPS:
        return None
    start, _, _, x, y, done, died, *_ = natural
    if any(t <= start and i == 1 and u == "SpawningPool" for t, i, u, *_ in buildings):
        return None
    _, a, b = game["bases"]["1"]

    def distance(u, v):
        return min(math.hypot(u - x, v - y), math.hypot(u - a, v - b))

    # A hostile Spine on our creep is a different situation.
    if any(
        i == 2 and name == "SpineCrawler" and t <= 180 * FPS and distance(u, v) <= 22
        for t, i, name, u, v, *_ in buildings
    ):
        return None
    contacts = {}
    for t, i, name, u, v, tag in game["positions"]:
        if (
            i == 2
            and name == "Zergling"
            and start <= t <= 150 * FPS
            and math.hypot(u - x, v - y) <= 10
        ):
            contacts.setdefault(t, set()).add(tag)
    contact = next((t for t in sorted(contacts) if len(contacts[t]) >= 4), None)
    if contact is None or (died and died <= contact):
        return None
    losses = [
        t
        for t, i, name, u, v, killer, *_ in game["kills"]
        if i == 1
        and name == "Drone"
        and killer == "Zergling"
        and t <= 180 * FPS
        and distance(u, v) <= 14
    ]
    killed = any(
        t == died
        and i == 1
        and name == "Hatchery"
        and killer == "Zergling"
        and (u, v) == (x, y)
        for t, i, name, u, v, killer, *_ in game["kills"]
    )
    spine = min(
        (r[5] for r in buildings if r[1:3] == [1, "SpineCrawler"] and r[5]),
        default=None,
    )
    return {
        "module": INTERCEPT,
        "context": ["Z", "Z", x, y, len(wave)],
        "start": start,
        "completed": done,
        "died": died,
        "pool": pool,
        "contact": contact,
        "attackers": len(contacts[contact]),
        "drones_lost": len(losses),
        "loss_ticks": losses,
        "first_spine": spine,
        "flagged": bool(done and killed and died <= 210 * FPS and len(losses) >= 5),
    }


def drone_orders(path, scene):
    """Read explicit orders with same-loop full selections and nearby mining samples."""
    from clips import _streams

    _, _, x, y, _ = scene["context"]
    users, drones, samples = {}, set(), []
    stop = min(180 * FPS, scene["died"] or 180 * FPS)
    groups = []
    with _streams(path) as (archive, _, protocol):
        for e in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            tick = e["_gameloop"]
            if tick > 180 * FPS:
                break
            if "m_userId" in e:
                users[e["m_userId"]] = e["m_playerId"]
            if e.get("m_controlPlayerId") == 1 and e.get("m_unitTypeName") == b"Drone":
                drones.add(
                    protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
                )
            if e.get("m_playerId") == 1 and "m_stats" in e and tick >= 150 * FPS:
                stats = e["m_stats"]
                samples.append(
                    {
                        "tick": tick,
                        "workers": stats["m_scoreValueWorkersActiveCount"],
                        "mineral_rate": stats["m_scoreValueMineralsCollectionRate"],
                    }
                )
        selection, selected = set(), None
        for e in protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        ):
            tick = e["_gameloop"]
            if tick >= stop:
                break
            if users.get((e.get("_userid") or {}).get("m_userId")) != 1:
                continue
            if (
                e["_event"].endswith("SSelectionDeltaEvent")
                and e["m_controlGroupId"] == 10
            ):
                delta = e["m_delta"]
                selected = (
                    tick if delta["m_removeMask"] == {"ZeroIndices": []} else None
                )
                selection = drones.intersection(delta["m_addUnitTags"])
            if (
                tick != selected
                or len(selection) < 5
                or tick < 90 * FPS
                or not e["_event"].endswith("SCmdEvent")
            ):
                continue
            ability = e.get("m_abil") or {}
            if (ability.get("m_abilLink"), ability.get("m_abilCmdIndex")) != (45, 0):
                continue
            data = e["m_data"]
            pt = data.get("TargetPoint") or data.get("TargetUnit", {}).get(
                "m_snapshotPoint"
            )
            if pt and math.hypot(pt["x"] / 4096 - x, pt["y"] / 4096 - y) <= 10:
                groups.append({"tick": tick, "drones": len(selection)})
    return {"orders": groups, "economy": samples}


def reaper_opening(game, early, racks):
    """Compare defensive production against two early Barracks at home."""
    if len(racks) != 2 or sum(r[2] in ("Refinery", "RefineryRich") for r in early) < 2:
        return None
    if any(
        r[2]
        in {
            "CommandCenter",
            "Factory",
            "Starport",
            "BarracksTechLab",
            "BarracksReactor",
            "TechLab",
            "Reactor",
        }
        for r in early
    ):
        return None
    # Require a full scoring interval. A quick end cannot imply zero losses.
    stop = round(300 * FPS)
    if game["end"] < stop:
        return None
    reapers = [
        t
        for t, side, unit, *_ in game["born"]
        if side == 2 and unit == "Reaper" and t <= 210 * FPS
    ]
    if len(reapers) < 3:
        return None

    def first(name, field):
        return min(
            (
                r[field]
                for r in game["buildings"]
                if r[1] == 1
                and r[2] == name
                and r[0] > 0
                and r[field]
                and r[field] <= stop
            ),
            default=None,
        )

    defenders = ("Stalker", "Adept")
    ranged = sorted(
        t
        for t, side, unit, *_ in game["born"]
        if side == 1 and unit in defenders and t <= stop
    )
    losses = [
        (side, unit, killer)
        for t, side, unit, _, _, killer, _ in game["kills"]
        if t <= stop
    ]
    nexus = first("Nexus", 0)
    core = first("CyberneticsCore", 0)
    return {
        "module": GATEWAY,
        "context": [
            "P",
            "T",
            "home Barracks",
            "Reaper",
            *game["bases"]["1"][1:],
            *game["bases"]["2"][1:],
        ],
        "third_reaper": sorted(reapers)[2],
        "reapers_by_210s": len(reapers),
        "nexus_start": nexus,
        "core_start": core,
        "core": first("CyberneticsCore", 5),
        "first_ranged": ranged[0] if ranged else None,
        "battery_ready": first("ShieldBattery", 5),
        "ranged_ready_by_300s": len(ranged),
        "ranged_lost_by_300s": sum(s == 1 and u in defenders for s, u, _ in losses),
        "probes_lost_by_300s": sum(s == 1 and u == "Probe" for s, u, _ in losses),
        "probes_to_reapers_by_300s": losses.count((1, "Probe", "Reaper")),
        "reapers_lost_by_300s": sum(s == 2 and u == "Reaper" for s, u, _ in losses),
        "flagged": nexus is not None and (core is None or nexus < core),
    }


def scout_frame(replay, bot, scene):
    """The tracker sees both armies. Require the bot's own earlier scout report."""
    if not re.fullmatch(r"Mothman-[PX]2?", bot) or replay.parent.name != "replays":
        return None
    log = replay.parents[1] / "logs" / f"{replay.stem}_{bot}.log"
    if not log.is_file():
        return None
    with log.open(errors="replace") as stream:
        for line in stream:
            match = re.match(
                r"^\[SCBOT_OWM\] f=(\d+) b=1/\d+ g=2/\d+ .*?prod=\(([^)]*)\)", line
            )
            if match and "barracks:2" in match[2].split(","):
                tick = int(match[1])
                if tick <= 100 * FPS and all(
                    t is None or tick < t
                    for t in (scene["core_start"], scene["nexus_start"])
                ):
                    return tick
    return None


def reaper_result(before, after, replay, bot):
    tick = scout_frame(replay, bot, after)
    if tick is None:
        return "scout unverified", {}
    if abs(before["third_reaper"] - after["third_reaper"]) > 10 * FPS:
        return "different wave timing", {"scout_frame": tick}
    delta = {
        key: after[key] - before[key]
        for key in (
            "core_start",
            "core",
            "first_ranged",
            "battery_ready",
            "ranged_ready_by_300s",
            "ranged_lost_by_300s",
            "probes_lost_by_300s",
            "probes_to_reapers_by_300s",
            "reapers_lost_by_300s",
        )
        if before[key] is not None and after[key] is not None
    }
    return "matched opening", {"scout_frame": tick, "delta": delta}


def opening_pressure(game):
    """Measure the local decision and its context, even when the game was won."""
    own = game["bases"]["1"][0]
    enemy, x, y = game["bases"]["2"]
    if (own, enemy) == ("Z", "Z"):
        return natural_defense(game)
    structures = [r for r in game["buildings"] if r[1] == 1 and r[0] > 0]
    if own == "T":
        # Proximity is observable. Whether the dead SCV was building is not.
        for start, _, name, a, b, done, died, *_ in structures:
            if name != "Barracks" or start > 120 * FPS:
                continue
            stop = min(done or game["end"], died or game["end"], 180 * FPS)
            workers = ("SCV", "Drone", "Probe")
            hits = [
                (t, killer)
                for t, side, unit, u, v, killer, building in game["kills"]
                if side == 1
                and unit == "SCV"
                and not building
                and killer in workers
                and start <= t < stop
                and math.hypot(u - a, v - b) <= 3
            ]
            contact = hits or [
                (t, unit)
                for t, side, unit, u, v, *_ in game["positions"]
                if side == 2
                and unit in workers
                and start <= t < stop
                and math.hypot(u - a, v - b) <= 3
            ]
            if contact:
                return {
                    "module": WALL,
                    "context": [own, enemy, name, a, b, contact[0][1]],
                    "start": start,
                    "completed": done,
                    "contact": contact[0][0],
                    "nearby_scv_deaths": [t for t, _ in hits],
                    "flagged": bool(hits),
                }
        return None

    if (own, enemy) != ("P", "T"):
        return None
    early = [r for r in game["buildings"] if r[1] == 2 and 0 < r[0] <= 100 * FPS]
    racks = [r for r in early if r[2] == "Barracks"]
    if not racks or not any(r[2] == "Refinery" for r in early):
        return None
    if all(math.hypot(r[3] - x, r[4] - y) <= 44 for r in racks):
        return reaper_opening(game, early, racks)
    if any(math.hypot(r[3] - x, r[4] - y) <= 44 for r in racks):
        return None
    core = next((r[5] for r in structures if r[2] == "CyberneticsCore"), None)
    if not core or core > 180 * FPS:
        return None
    gates = [
        r
        for r in structures
        if r[2] == "Gateway" and r[5] and r[5] <= core and (not r[6] or r[6] > core)
    ]
    nexus = next((r[0] for r in structures if r[2] == "Nexus"), None)
    if len(gates) != 1:
        return None
    zealots = [
        t for t, side, unit, *_ in game["born"] if side == 1 and unit == "Zealot"
    ]
    if not zealots or zealots[0] >= core:
        return None
    second = zealots[1] if len(zealots) > 1 else None
    ranged = next(
        (
            t
            for t, side, unit, *_ in game["born"]
            if side == 1 and unit in ("Adept", "Stalker")
        ),
        None,
    )
    threat = next(
        (
            unit
            for t, side, unit, *_ in game["born"]
            if side == 2 and t <= 180 * FPS and unit in ("Reaper", "Marine", "Marauder")
        ),
        None,
    )
    if not threat:
        return None
    return {
        "module": GATEWAY,
        "context": [own, enemy, len(racks), threat],
        "core": core,
        "nexus_start": nexus,
        "second_zealot": second,
        "first_ranged": ranged,
        "ranged_delay": ranged - core if ranged else None,
        "probes_lost": sum(
            1
            for t, side, unit, *_ in game["kills"]
            if side == 1 and unit == "Probe" and t < (ranged or game["end"])
        ),
        "flagged": nexus is not None
        and nexus < core
        and second is not None
        and core < second <= core + 27 * FPS
        and (ranged is None or second < ranged),
    }


def fixture_key(match):
    return tuple(match[k] for k in ("bot", "opponent", "map", "random_seed"))


def candidate_replay(doc, fixture):
    (row,) = [
        m
        for m in doc["matches"]
        if [m[k] for k in ("bot1", "bot2", "map", "random_seed")] == fixture
    ]
    if row["raw_result"] not in ("Player1Win", "Player2Win"):
        raise ValueError("unscored replay")
    return Path(row["replay_path"]), row["raw_result"]


def fixture_assets(doc, fixture):
    pins = doc["ladder_worker"]["asset_pins"]
    return {"map": pins["maps"][fixture[2]], "opponent": pins["opponents"][fixture[1]]}


def pressure_repeat(runtime, snapshots, identity, pool, scheduled, maps, policy):
    """Find one regular training fixture where the relevant code has changed."""
    from ladder_worker import reviewed_pairs

    archive = runtime / "play/decisions/decisions.sqlite"
    openings = runtime / "opening-pairs.json"
    if not archive.is_file() or not openings.is_file():
        return None

    def matchup(m):
        return m["bot"], m["opponent"], m.get("cheese_profile", "")

    eligible = {matchup(m) for m in pool} - {matchup(m) for m in scheduled}
    runs = runtime / "runs"
    used, last_bonus = set(), {}
    for path in runs.glob("*-external/fixtures.json"):
        if not re.fullmatch(r"[0-9]+-external", path.parent.name):
            continue
        number = int(path.parent.name.split("-")[0])
        for m in read(path)["matches"][4:]:
            key = fixture_key(m)
            last_bonus[key] = max(number, last_bonus.get(key, 0))
    # Rows are newest first. Require both training hashes before inspecting
    # a scene. Bonus games and repeated fixtures cannot keep refilling a slot.
    with closing(
        sqlite3.connect(archive.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.1)
    ) as db:
        for row in read(openings):
            try:
                run = row["run"]
                if not re.fullmatch(r"[0-9]+-(external|screen)", run):
                    continue
                key = tuple(row["fixture"])
                if key in used:
                    continue
                used.add(key)
                if last_bonus.get(key, -1) >= int(run.split("-")[0]):
                    continue
                if row["delta"] != 0 or row["differences"] != []:
                    continue
                _, opponent, arena, _ = key
                if (
                    arena not in maps
                    or arena in policy["confirmation_maps"]
                    or opponent in policy["confirmation_opponents"]
                    or arena in policy.get("map_replacements", {}).get(opponent, {})
                ):
                    continue
                hashes = {arm: row[arm]["sha"] for arm in ("candidate", "baseline")}
                if len(set(hashes.values())) != 2 or not all(
                    re.fullmatch("[0-9a-f]{64}", sha)
                    and db.execute(
                        "SELECT 1 FROM games WHERE sha=? AND source='loop' "
                        "AND split='train' AND error=''",
                        (sha,),
                    ).fetchone()
                    for sha in hashes.values()
                ):
                    continue
                scene = opening_pressure(load(runtime / "play", hashes["candidate"]))
                if not scene or not scene["flagged"]:
                    continue
                path = runs / run
                fixtures = read(path / "fixtures.json")["matches"]
                regular = fixtures[:4] if run.endswith("-external") else fixtures
                (match,) = [m for m in regular if fixture_key(m) == key]
                if matchup(match) not in eligible or match.get("p1_mode") != "source":
                    continue
                source = read(path / "job.json")["candidate"]
                if not re.fullmatch(r"candidate-[a-f0-9]+", source):
                    continue
                module = scene["module"]
                # An older bonus can only be superseded by a newer regular
                # observation of the natural, never by another bonus.
                if key in last_bonus and module != INTERCEPT:
                    continue
                prior = read(snapshots / source / "identity.json")
                files = (INTERCEPT, CLOCK) if module == INTERCEPT else (module,)
                changed = [
                    f
                    for f in files
                    if f in prior and f in identity and prior[f] != identity[f]
                ]
                if not changed:
                    continue
                docs = {arm: read(path / arm / "summary.json") for arm in hashes}
                if docs["candidate"]["repo_commit"] != source:
                    continue
                assets = fixture_assets(docs["candidate"], key)
                if assets["map"] != maps[arena] or assets != fixture_assets(
                    docs["baseline"], key
                ):
                    continue
                pairs = reviewed_pairs(path, read(path / "comparison.json"), docs)[
                    "pairs"
                ]
                if not any(
                    tuple(p["fixture"]) == key and p["delta"] == 0 for p in pairs
                ):
                    continue
                if not verified_replays(docs, row):
                    continue
                replay, result = candidate_replay(docs["candidate"], row["fixture"])
                if opening_pressure(parse(replay)) != scene:
                    continue
                evidence = {
                    "run": run,
                    "fixture": list(key),
                    "hashes": hashes,
                    "result": result,
                    "source": source,
                    "assets": assets,
                    "module": changed[0],
                    "before": prior[changed[0]],
                    "after": identity[changed[0]],
                    "changed": changed,
                    "scene": scene,
                }
                if "third_reaper" in scene:
                    tick = scout_frame(replay, match["bot"], scene)
                    if tick is None:
                        continue
                    evidence["scout_frame"] = tick
                if module == INTERCEPT:
                    evidence["defense"] = drone_orders(replay, scene)
                    if not evidence["defense"]["orders"]:
                        continue
                return match, evidence
            except (
                OSError,
                TypeError,
                KeyError,
                IndexError,
                ValueError,
                AttributeError,
            ):
                continue
    return None


def pressure_result(evidence, folder, comparison, docs):
    """Compare candidates across iterations. Never count a missing contact as a save."""
    from ladder_worker import reviewed_pairs

    fixture = evidence["fixture"]
    pairs = reviewed_pairs(folder, comparison, docs)["pairs"]
    if not any(tuple(p["fixture"]) == tuple(fixture) for p in pairs):
        return {"status": "unscored", "source": evidence}
    replay, result = candidate_replay(docs["candidate"], fixture)
    sha = replay_digest(replay)
    if (
        sha in evidence["hashes"].values()
        or docs["candidate"]["repo_commit"] == evidence["source"]
    ):
        return {"status": "reused evidence", "source": evidence}
    if fixture_assets(docs["candidate"], fixture) != evidence["assets"]:
        return {"status": "changed map or opponent", "source": evidence}
    scene = opening_pressure(parse(replay))
    details = {}
    status = "different or unobserved situation"
    if scene and scene["context"] == evidence["scene"]["context"]:
        if "third_reaper" in scene:
            status, details = reaper_result(evidence["scene"], scene, replay, fixture[0])
        elif scene["module"] == INTERCEPT:
            old = evidence["scene"]
            if (
                abs(scene["contact"] - old["contact"]) <= 10 * FPS
                and scene["attackers"] == old["attackers"]
            ):
                details["defense"] = drone_orders(replay, scene)
                details["drone_loss_delta"] = scene["drones_lost"] - old["drones_lost"]
                status = "matched wave"
        elif scene["module"] == GATEWAY and (
            scene["nexus_start"] is None or scene["nexus_start"] >= scene["core"]
        ):
            # A source case requires an expansion before Core completion.
            # Keep the new timings without crediting a change in opening.
            status = "different expansion timing"
        elif scene["flagged"]:
            status = "repeated"
        elif scene.get("first_ranged") or scene.get("completed"):
            status = "not repeated"
        else:
            status = "inconclusive"
    return {
        **details,
        "status": status,
        "source": evidence,
        "scene": scene,
        "result": result,
        "sha": sha,
    }
