"""Recreate a ranged squad's first contact and score movement between shots."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

import artillery_drill
from assault_study import frames, replay, score
from construction_contact import construction
from duel_review import lobby_seed
from native_duel import run_duel, validate_front_evidence
from native_match import resolve_map
from native_opening import sha256

MAP = "AcropolisAIE.SC2Map"
# Player vision at loop 4304, Mothman-TR vs Mothman-XR, game 10.
# The six Marines and three Zealots within 12 tiles of (81, 88).
CONTACT = (
    (48, 78.94, 89.49),
    (48, 79.56, 89.19),
    (48, 77.13, 90.17),
    (73, 89.05, 85.56),
    (73, 88.10, 85.93),
    (73, 87.18, 86.28),
    (48, 79.67, 89.87),
    (48, 81.25, 88.60),
    (48, 77.78, 89.92),
)
# Friendly type and count, enemy type and count.
VARIANTS = {
    "sweep": (48, 6, 105, 9),
    "stalkers": (74, 3, 73, 3),
    "low": (48, 4, 73, 2),
    "roaches": (110, 4, 73, 3),
    "equal": (48, 6, 48, 6),
    "lead": (48, 9, 73, 2),
    "zealots": (73, 3, 105, 8),
    "range": (48, 6, 74, 3),
}
RACE = {
    23: "Terran",
    66: "Protoss",
    48: "Terran",
    73: "Protoss",
    74: "Protoss",
    110: "Zerg",
}


# Host race, raider type and count. The same home wave also runs beside
# a reserve squad or a simultaneous fight at the original contact.
HOME = {
    "home": ("Terran", 73, 2),
    "probes": ("Protoss", 73, 2),
    "drones": ("Zerg", 73, 2),
    "single": ("Terran", 73, 1),
    "lings": ("Terran", 105, 6),
    "probelings": ("Protoss", 105, 6),
    "dronelings": ("Zerg", 105, 6),
}
WITH_SQUAD = {"reserve": "home", "roadraid": "home", "roadlings": "lings"}
RAIDS = HOME.keys() | WITH_SQUAD.keys()


# A replay showed eight failed Depot orders at (137, 37) on Acropolis.
# Use same-size static structures so the fixture itself grants no supply.
SUPPLY_CASES = {
    building + layout: kind
    for building, kind in (("depot", 23), ("pylon", 66))
    for layout in ("closed", "open", "raid")
}


def supply_sites(name):
    sites = [
        (138, 33),
        (142, 38),
        (138, 35),
        (139, 37),
        (136, 35),
        (135, 37),
        (137, 39),
        (144, 39),
        (136, 33),
        (136, 31),
        (138, 31),
        (135, 39),
    ]
    # Shift one building by a tile to open a walkable gap.
    sites.append((140 if name.endswith("open") else 139, 39))
    return sites


def host_race(key, spec):
    name = key.split("-")[0]
    if name in artillery_drill.CASES:
        return RACE[next(w["kind"] for w in spec["front"] if w["ally"])]
    return HOME[name][0] if name in HOME else RACE[spec["front"][0]["kind"]]


def scenario(key, start=40):
    name, side = key.split("-")
    if side not in ("nw", "se"):
        raise ValueError("expected a northwest or southeast start")
    mirror = side == "se"
    home = [142.5, 33.5] if mirror else [33.5, 138.5]
    natural = [142.5, 58.5] if mirror else [33.5, 113.5]
    front = []

    def place(ally, kind, count, x, y, delay=0):
        if mirror:
            x, y = 176 - x, 172 - y
        front.append(
            {
                "ally": ally,
                "tick": start + delay,
                "kind": kind,
                "count": count,
                "dx": round(x - home[0], 2),
                "dy": round(y - home[1], 2),
            }
        )

    if name in artillery_drill.CASES:
        artillery_drill.setup(name, place)
    elif name in SUPPLY_CASES:
        for x, y in supply_sites(name):
            place(True, SUPPLY_CASES[name], 1, 176 - x, 172 - y)
        if name.endswith("raid"):
            place(False, 105, 2, 39.5, 128.5, 352)
    elif name in ("road", "roadplus") or name in RAIDS:
        for kind, x, y in CONTACT:
            if name not in HOME and (name != "reserve" or kind == 48):
                place(kind == 48, kind, 1, x, y)
        if name == "roadplus":
            place(False, 74, 1, 91, 85)
        if name in RAIDS:
            _, kind, count = HOME[WITH_SQUAD.get(name, name)]
            place(False, kind, count, 35, 136, 56)
    else:
        kind, count, enemy, defenders = VARIANTS[name]
        place(True, kind, count, 79, 89)
        place(False, enemy, defenders, 86, 86)
    return {
        "home": home,
        "natural": natural,
        "front": front,
        "focus": False,
        "waves": [],
    }


def seed_for(key):
    return 6791 if key.endswith("-se") else 6795


def cycles(samples, kind, squad):
    previous = {}
    ordered = set()
    shots = []
    moves = []
    for frame in samples:
        units = {
            u[0]: u
            for u in frame.get("units", ())
            if not u[1] and u[2] == kind and u[0] in squad
        }
        for tag, u in units.items():
            if u[6] > previous.get(tag, u[6]) + 0.5:
                shots.append((frame["tick"], tag))
        previous = {tag: u[6] for tag, u in units.items()}
        for cmd in frame["commands"]:
            if cmd["source"] != 2 or cmd["code"] != 1:
                continue
            if cmd["ability"] == 23:
                ordered.update(tag for tag in cmd["tags"] if tag in units)
            if cmd["ability"] == 16:
                for tag in cmd["tags"]:
                    if tag in units and units[tag][6] > 0:
                        moves.append((frame["tick"], tag, units[tag][6]))
    if not shots:
        raise ValueError("no observed firing cycle")
    if not ordered.intersection(tag for _, tag in shots):
        raise ValueError("no observed shooter received an attack order")
    return {
        "cooldown_rises": len(shots),
        "reload_moves": len(moves),
        "first_reload_move": moves[0] if moves else None,
        "shooters": len({tag for _, tag in shots}),
    }


def front_center(spec):
    home = spec["home"]
    squad = [w for w in spec["front"] if w["ally"]]
    if not squad:
        return None
    return [
        origin + sum(w[axis] for w in squad) / len(squad)
        for origin, axis in zip(home, ("dx", "dy"), strict=True)
    ]


def location(pos, home, front):
    if front is None or math.dist(pos, home) < math.dist(pos, front):
        return "home"
    return "front"


def by_location(kills, spec, side):
    # Attribute deaths by their location, independent of the killer or camera.
    front = front_center(spec)
    zones = {"home": []}
    if front is not None:
        zones["front"] = []
    for death in kills:
        zone = location(death[3:5], spec["home"], front)
        zones[zone].append(death)
    return {
        zone: {"own": score(rows, side), "enemy": score(rows, 3 - side)}
        for zone, rows in zones.items()
    }


def exchanges(samples, kills, spec, side):
    """Pair each tracker death with the last local observation before it."""
    home, front = spec["home"], front_center(spec)
    seen = {f["tick"]: f["units"] for f in samples if f.get("units") is not None}
    rows = []
    for tick, owner, kind, x, y, killer, _ in sorted(kills, key=lambda k: k[0]):
        zone = location((x, y), home, front)
        prior = (tick - 1) // 4 * 4
        row = {
            "tick": tick,
            "location": zone,
            "lost_by": "own" if owner == side else "enemy",
            "unit": kind,
            "killer": killer,
            "observation": None,
        }
        if prior in seen:
            local = [u for u in seen[prior] if location(u[3:5], home, front) == zone]
            # Orders can persist through a reload and may never deal damage.
            allies = [u for u in local if not u[1]]
            targets = (
                Counter(u[7] for u in allies if u[7])
                if all(len(u) > 7 for u in allies)
                else None
            )
            row["observation"] = {
                "tick": prior,
                "enemies": [
                    {
                        "tag": u[0],
                        "kind": u[2],
                        "hp_and_shields": u[5],
                        "friendly_orders": targets[u[0]]
                        if targets is not None
                        else None,
                    }
                    for u in local
                    if u[1]
                ],
            }
        rows.append(row)
    return rows


def worker_reloads(samples):
    """Follow a damaged defender from the gather command to its next swing."""
    previous = {}
    pending = {}
    moves = []
    for frame in samples:
        units = {u[0]: u for u in frame["units"]}
        workers = {
            tag: u for tag, u in units.items() if not u[1] and u[2] in (45, 84, 104)
        }
        if any(len(u) < 8 for u in workers.values()):
            return None  # Legacy traces lack current order targets.
        tick = frame["tick"]
        for tag in list(pending):
            if tag not in workers:
                pending.pop(tag)
            elif workers[tag][6] > previous[tag][6] + 0.5:
                pending.pop(tag)["next_swing"] = tick
        for c in frame["commands"]:
            if c["code"] != 1 or c["source"] != 7 or c["ability"] != 3666:
                continue
            for tag in c["tags"]:
                u = workers.get(tag)
                if u is None or tag not in previous or u[6] <= 0:
                    continue
                enemy = units.get(u[7])
                if enemy is None or not enemy[1] or u[5] >= previous[tag][5]:
                    continue
                row = {
                    "tick": tick,
                    "worker": tag,
                    "opponent": enemy[0],
                    "remaining": u[5],
                    "cooldown": u[6],
                    "next_swing": None,
                }
                moves.append(row)
                pending[tag] = row
        previous = workers
    return moves


def first_front_exchange(rows, start):
    """Report replay deaths relative to squad spawn, including simultaneous deaths."""
    times = {"own": None, "enemy": None}
    for row in rows:
        if row["location"] != "front" or row["tick"] < start:
            continue
        elapsed = row["tick"] - start
        side = row["lost_by"]
        if times[side] is None or elapsed < times[side]:
            times[side] = elapsed
    return {"loss_after": times["own"], "kill_after": times["enemy"]}


def first_worker_targets(support, tick):
    """Number assigned per target at the first accepted defense attack."""
    if tick is None:
        return []
    counts = Counter()
    for t, command in support:
        if t == tick and command["ability"] == 23:
            if not command.get("target"):
                return None
            counts[command["target"]] += len(command["tags"])
    return sorted(counts.values(), reverse=True)


def worker_contact(samples, first_attack, deaths):
    """Did the initial group get a swing before either side lost a unit at home?"""
    stop = min(
        (
            row["tick"]
            for row in deaths
            if row["location"] == "home" and row["tick"] >= samples[0]["tick"]
        ),
        default=None,
    )
    assigned = set()
    swings = {}
    previous = {}
    redirects = []
    known_targets = True
    for frame in samples:
        tick = frame["tick"]
        if first_attack is None or tick < first_attack:
            continue
        units = {u[0]: u for u in frame.get("units", ())}
        for cmd in frame["commands"]:
            if cmd["source"] != 7 or cmd["code"] != 1 or cmd["ability"] != 23:
                continue
            for tag in cmd["tags"]:
                worker = units.get(tag)
                if not worker or worker[1] or worker[2] not in (45, 84, 104):
                    continue
                if tick == first_attack:
                    assigned.add(tag)
                if len(worker) < 8 or "target" not in cmd:
                    known_targets = False
                    continue
                old, new = units.get(worker[7]), units.get(cmd.get("target"))
                if old and new and old[1] and new[1] and old[0] != new[0]:
                    redirects.append(
                        {
                            "tick": tick,
                            "worker": tag,
                            "from": old[0],
                            "to": new[0],
                            "old_hp_and_shields": old[5],
                            "new_hp_and_shields": new[5],
                            "old_distance": math.dist(worker[3:5], old[3:5]),
                            "new_distance": math.dist(worker[3:5], new[3:5]),
                            "cooldown": worker[6],
                        }
                    )
        if stop is None or tick < stop:
            for tag in assigned & units.keys() & previous.keys():
                if units[tag][6] > previous[tag][6] + 0.5:
                    swings.setdefault(tag, tick)
        previous = units
    return {
        "first_home_death": stop,
        "initial_workers": sorted(assigned),
        "first_swings": [
            {"worker": tag, "tick": swings[tag]} for tag in sorted(swings)
        ],
        "redirects": redirects if known_targets else None,
    }


def defense(samples, spec):
    wave = spec["front"][-1]
    index = wave["tick"] // 4 + 1
    local = [u for u in samples[index]["units"] if math.dist(u[3:5], spec["home"]) < 10]
    attackers = [u for u in local if u[1] and u[2] == wave["kind"]]
    if len(attackers) != wave["count"]:
        raise ValueError("missing visible raid at the base")
    # A fixed spawn and seed do not fix the miners' positions. Measure
    # exposure before the controller has a chance to respond to this wave.
    gaps = sorted(
        min(math.dist(worker[3:5], enemy[3:5]) for enemy in attackers)
        for worker in local
        if not worker[1] and worker[2] in (45, 84, 104)
    )
    active = samples[index:-1]
    support = [
        (f["tick"], c)
        for f in active
        for c in f["commands"]
        if c["source"] == 7 and c["code"] == 1
    ]
    first = next((t for t, c in support if c["ability"] == 23), None)
    return {
        "contact": samples[index]["tick"],
        "initial_worker_distances": gaps,
        "worker_reloads": worker_reloads(samples[index:]),
        "first_attack": first,
        "first_worker_targets": first_worker_targets(support, first),
        "workers_sent": len(
            {tag for _, c in support if c["ability"] == 23 for tag in c["tags"]}
        ),
        "scheduler_omissions": Counter(
            item["reason"]
            for f in active
            for item in f["omissions"]
            if item["source"] == 7
        )
        if active and all("omissions" in f for f in active)
        else None,
    }


def raid_window(samples, squad, kills, side, spec, start):
    # The reserve can cross the map and attack the opposite base. Compare a
    # fixed window and reject reserve contacts before that checkpoint.
    end = start + 440
    first_fire = next(
        (
            f["tick"]
            for f in samples
            if any(u[0] in squad and u[6] > 0 for u in f.get("units", ()))
        ),
        None,
    )
    return {
        "through": end,
        "first_squad_cooldown": first_fire,
        "losses": by_location([r for r in kills if r[0] <= end], spec, side)["home"],
    }


def review(path, limit=480, start=40, *, track_build=False):
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    name = path.stem.split("-")[0]
    supply = name in SUPPLY_CASES
    spec = scenario(path.stem, start)
    raid = path.with_suffix(".raid")
    if (
        json.loads(raid.read_bytes()) != spec
        or sha256(raid) != host["raid_sha256"]
        or host["raid_sha256"] != guest["raid_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or guest["opponent_binary_sha256"] != host["binary_sha256"]
        or guest["player_id"] != 3 - host["player_id"]
        or guest["race"] != "Zerg"
        or guest["end_tick"] != limit
        or guest["result"] != "Limit"
        or guest["map_sha256"] != host["map_sha256"]
        or guest["seed"] != host["seed"]
        or host["seed"] != seed_for(path.stem)
        or host["map"] != MAP
        or host["race"] != host_race(path.stem, spec)
        or host["loop_limit"] != limit
    ):
        raise ValueError("unexpected scenario or match settings")
    stats = host["stats"]
    if stats["rejected"] or (stats["delayed_errors"] and not (track_build or supply)):
        raise ValueError(
            f"{path}: rejected {stats['rejected']}, delayed {stats['delayed_errors']}"
        )
    validate_front_evidence(guest["raid"], spec["front"])
    game = replay(host)
    side = host["player_id"]
    if math.dist(game["bases"][str(side)][1:], spec["home"]) > 1:
        raise ValueError("reversed spawn")
    samples = frames(host)
    expected = sum(w["count"] for w in spec["front"] if w["ally"])
    index = start // 4 + 1
    metrics = {"lobby_seed": lobby_seed(host["replay_path"])}
    if name in artillery_drill.CASES:
        kind = next(w["kind"] for w in spec["front"] if w["ally"])
        squad, metrics["artillery"] = artillery_drill.review(samples, spec, game, side)
    else:
        kind = spec["front"][0]["kind"]
        existing = {u[0] for u in samples[index - 1]["units"]}
        squad = {
            u[0] for u in samples[index]["units"] if not u[1] and u[2] == kind
        } - existing
    if len(squad) != expected:
        raise ValueError("missing friendly units after spawn")
    if supply:
        expected_sites = {
            (spec["home"][0] + w["dx"], spec["home"][1] + w["dy"])
            for w in spec["front"]
            if w["ally"]
        }
        actual_sites = {(u[3], u[4]) for u in samples[index]["units"] if u[0] in squad}
        if actual_sites != expected_sites:
            raise ValueError("SC2 displaced a supply drill blocker")
    if "shadow" in host:
        metrics["shadow"] = host["shadow"]
    if track_build or supply:
        metrics["construction"] = construction(
            samples, host["race"], stats["delayed_errors"], supply=supply
        )
    rows = exchanges(samples, game["kills"], spec, side)
    if name in RAIDS or name in artillery_drill.RAIDS:
        metrics["defense"] = defense(samples, spec)
        start_index = metrics["defense"]["contact"] // 4
        metrics["defense"]["worker_contact"] = worker_contact(
            samples[start_index:], metrics["defense"]["first_attack"], rows
        )
        window = raid_window(samples, squad, game["kills"], side, spec, start)
        first_fire = window["first_squad_cooldown"]
        if (
            name == "reserve"
            and first_fire is not None
            and first_fire <= window["through"]
        ):
            raise ValueError("reserve fired inside the comparison window")
        metrics["window"] = window
    if not supply and name not in HOME and name != "reserve":
        metrics["first_front_exchange"] = first_front_exchange(rows, start)
        metrics.update(cycles(samples[index:], kind, squad))
    return metrics | {
        "start": start,
        "locations": by_location(game["kills"], spec, side),
        "exchanges": rows,
        "own": score(game["kills"], side),
        "enemy": score(game["kills"], 3 - side),
        "events": host["stats"]["charged_events"],
        "workers_ordered": host["stats"]["workers_ordered"],
        "economy": [
            {k: row[k] for k in ("tick", "workers", "used", "cap")}
            for row in host["checkpoints"]
        ],
        "minerals": host["score"]["collected_minerals"],
        "replay": host["replay_path"],
        "binary": host["binary_sha256"],
        "settings": {"rush_goal": host.get("rush_goal", False)}
        | {
            k: host[k]
            for k in (
                "seed",
                "map_sha256",
                "opponent_binary_sha256",
                "caps",
                "gas",
                "expand",
                "race",
                "loop_limit",
            )
        },
    }


def run(
    binary,
    raider,
    arena,
    out,
    key,
    limit,
    start,
    *,
    track_build=False,
    shadow=None,
    rush_goal=False,
):
    spec = scenario(key, start)
    out.mkdir(parents=True, exist_ok=True)
    raid = out / f"{key}.raid"
    path = out / f"{key}.json"
    if path.exists() or raid.exists():
        raise FileExistsError("choose a fresh output directory")
    raid.write_text(json.dumps(spec))
    match = run_duel(
        binary,
        resolve_map(arena, MAP),
        host_race=host_race(key, spec),
        guest_race="Zerg",
        seed=seed_for(key),
        loop_limit=limit,
        gas=True,
        expand=True,
        study_from=4,
        raid=raid,
        guest_binary=raider,
        shadow=shadow,
        host_rush_goal=rush_goal,
        replay=path.with_suffix(".SC2Replay"),
    )
    path.write_text(json.dumps(match))
    return review(path, limit, start, track_build=track_build)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("arena", "raider", "control", "candidate", "output"):
        parser.add_argument(arg, type=Path)
    parser.add_argument("case")
    parser.add_argument(
        "--rush-goal",
        action="store_true",
        help="run both hosts with the ladder rush opening",
    )
    parser.add_argument("--loops", type=int, choices=(480, 1024, 1344), default=480)
    parser.add_argument("--start", type=int, default=40)
    parser.add_argument(
        "--shadow",
        action="store_true",
        help="feed each host observation to the other build until its first different request",
    )
    parser.add_argument(
        "--track-build",
        action="store_true",
        help="score the first production site and retain invalid-site or unreachable-site failures",
    )
    args = parser.parse_args()
    if args.start < 4 or args.start % 4 or args.start + 440 > args.loops:
        parser.error("use a positive multiple of four with 440 loops left to observe")
    if args.case.split("-")[0] in SUPPLY_CASES and (
        args.loops != 1024 or args.start != 40 or args.track_build
    ):
        parser.error(
            "supply drills use --loops 1024 and default start, with automatic scoring"
        )
    if args.track_build and args.loops != 1344:
        parser.error("construction drills need --loops 1344")
    root = args.output.resolve()
    if not root.is_relative_to(args.arena.resolve()):
        parser.error("use an output directory under the arena")
    rows = [
        run(
            binary.resolve(),
            args.raider.resolve(),
            args.arena.resolve(),
            root / arm,
            args.case,
            args.loops,
            args.start,
            track_build=args.track_build,
            shadow=alternate.resolve() if args.shadow else None,
            rush_goal=args.rush_goal,
        )
        for arm, binary, alternate in (
            ("control", args.control, args.candidate),
            ("candidate", args.candidate, args.control),
        )
    ]
    if rows[0]["settings"] != rows[1]["settings"]:
        raise ValueError("settings differ between arms")
    print(json.dumps(rows, indent=2))
