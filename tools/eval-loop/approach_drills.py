"""Build paired first-contact drills from tracker samples or a player capture."""

import argparse
import gzip
import hashlib
import json
import math
from collections import Counter
from pathlib import Path

from pool_drills import launch_duels

WALL = {"Pylon": "pylon", "Gateway": "gateway", "CyberneticsCore": "cybernetics-core"}


def tracker(game):
    """Use a single observed sample. Never fill absent units from old positions."""
    bases = game["bases"]
    if sorted(b[0] for b in bases.values()) != ["P", "Z"]:
        raise ValueError("expected PvZ")
    side = int(next(k for k, b in bases.items() if b[0] == "P"))
    home = [v + 0.5 for v in bases[str(side)][1:3]]
    buildings = sorted(b for b in game["buildings"] if b[1] == side and b[2] in WALL)
    anchor = next((b[3:5] for b in buildings if b[2] == "Pylon"), None)
    if anchor is None:
        raise ValueError("no observed Pylon")
    births = sorted(b[0] for b in game["born"] if b[1:3] == [side, "Zealot"])
    if len(births) < 2:
        raise ValueError("need two observed Zealot births")
    samples = {}
    for loop, owner, kind, x, y, *_ in game["positions"]:
        if (
            births[0] <= loop < births[1]
            and math.dist((x, y), anchor) <= 12
            and (owner, kind) in ((side, "Zealot"), (3 - side, "Zergling"))
        ):
            samples.setdefault(loop, []).append([kind, x, y])
    for loop, units in sorted(samples.items()):
        if sum(u[0] == "Zealot" for u in units) == 1 and len(units) >= 3:
            rows = []
            for start, _, kind, x, y, done, lost, *_ in buildings:
                if (
                    start <= loop
                    and (not lost or lost > loop)
                    and math.dist((x, y), anchor) <= 12
                ):
                    offset = 0 if kind == "Pylon" else 0.5
                    rows.append(
                        [kind, x + offset, y + offset, bool(done and done <= loop)]
                    )
            return {
                "loop": loop,
                "relief": births[1],
                "anchor": anchor,
                "home": home,
                "buildings": rows,
                "units": units,
            }
    raise ValueError("no contemporaneous first guard and approaching pack")


def capture(frames, loop):
    """Use only visible units in the requested player frame."""
    units = next((f["units"] for f in frames if f["tick"] == loop), None)
    if units is None:
        raise ValueError("missing capture tick")
    homes = [u[3:5] for u in units if not u[1] and u[2] == "Nexus"]
    if len(homes) != 1:
        raise ValueError("expected one Nexus")
    home = homes[0]
    guards = [u for u in units if not u[1] and u[2] == "Zealot"]
    if len(guards) != 1:
        raise ValueError("expected one initial Zealot")
    pylons = [u[3:5] for u in units if not u[1] and u[2] == "Pylon"]
    if not pylons:
        raise ValueError("missing Pylon")
    anchor = min(pylons, key=lambda p: math.dist(p, guards[0][3:5]))
    local = [u for u in units if math.dist(anchor, u[3:5]) <= 12]
    rows = [[*u[2:5], bool(u[7])] for u in local if not u[1] and u[2] in WALL]
    pack = [u[2:5] for u in local if u[1] and u[2] == "Zergling"]
    relief = next(
        (
            f["tick"]
            for f in frames
            if f["tick"] > loop
            and any(
                not u[1] and u[2] == "Zealot" and u[0] != guards[0][0]
                for u in f["units"]
            )
        ),
        None,
    )
    if relief is None:
        raise ValueError("missing next Zealot")
    return {
        "loop": loop,
        "relief": relief,
        "anchor": anchor,
        "home": home,
        "buildings": rows,
        "units": [guards[0][2:5], *pack],
    }


def relocate(sample, wall):
    """Change only the wall and defender, in source coordinates."""
    anchor = wall["anchor"]
    rows = wall["buildings"]
    if Counter(row[0] for row in rows) != Counter(
        row[0] for row in sample["buildings"]
    ):
        raise ValueError("alternate wall needs the same buildings")
    if ["Pylon", *anchor] not in rows:
        raise ValueError("anchor must be a Pylon")
    for i, (kind, x, y) in enumerate(rows):
        half = 1 if kind == "Pylon" else 1.5
        if not ((x - half) % 1 == (y - half) % 1 == 0):
            raise ValueError("misaligned building")
        for other, u, v in rows[:i]:
            if max(abs(x - u), abs(y - v)) < half + (1 if other == "Pylon" else 1.5):
                raise ValueError("overlapping buildings")
    if len(wall["guard"]) != 2 or not math.dist(anchor, wall["guard"]) <= 12:
        raise ValueError("guard must start near the alternate wall")
    return {
        **sample,
        "anchor": anchor,
        "buildings": [[*row, True] for row in rows],
        "units": [u for u in sample["units"] if u[0] != "Zealot"]
        + [["Zealot", *wall["guard"]]],
    }


def cases(label, sample, guard_at=None, map_home=None, wall=None, hold=False):
    if (hold or wall is not None) and map_home is None:
        raise ValueError("alternate layout and hold control require the original map")
    source_anchor = sample["anchor"]
    if wall is not None:
        sample = relocate(sample, wall)
    ax, ay = sample["anchor"]
    hx, hy = sample["home"]
    distance = math.hypot(hx - ax, hy - ay)
    duration = (sample["relief"] - sample["loop"]) // 4 * 4
    if not distance or not 120 <= duration <= 672:
        raise ValueError("unsupported first-contact interval or direction")
    # Reflect vertically so the drill Nexus and the source Nexus lie in the
    # same quadrant. Keep all relative distances, gaps and angles intact.
    geometry = {}
    if map_home is None:
        flip = -1 if (hx - ax) * (hy - ay) > 0 else 1
        start = [142.5, 33.5] if hx > ax else [33.5, 138.5]
        travel = 8
    else:
        # Player captures can use cropped coordinates. Translate the entire
        # scene by the difference between the two Nexus positions.
        flip = 1
        start = list(map_home)
        offset = [start[0] - hx, start[1] - hy]
        if (
            any(not math.isfinite(d) or int(d) != d for d in offset)
            or not 9 <= math.dist(source_anchor, (hx, hy)) <= 64
        ):
            raise ValueError(
                "expected an integral crop offset and a wall 9 to 64 tiles from home"
            )
        geometry["breach_anchor"] = [ax + offset[0], ay + offset[1]]
        if hold:
            geometry["breach_hold"] = True
        # Leave the target fixed when testing a different wall.
        travel = math.dist(source_anchor, (hx, hy))
    if map_home:
        path = [
            hx - ax - 4 * (hx - source_anchor[0]) / travel,
            hy - ay - 4 * (hy - source_anchor[1]) / travel,
        ]
    else:
        path = [travel * (hx - ax) / distance, travel * flip * (hy - ay) / distance]
    defenders = [
        [WALL[k], 1, x - ax, flip * (y - ay)] for k, x, y, _ in sample["buildings"]
    ]
    attackers = []
    for kind, x, y in sample["units"]:
        if kind == "Zealot":
            defenders.append(["zealot", 1, x - ax, flip * (y - ay)])
        elif kind == "Zergling":
            attackers.append(["zergling", 1, x - ax, flip * (y - ay)])
    if len(attackers) < 2:
        raise ValueError("no pack near wall")
    if not any(k == "pylon" and x == y == 0 for k, _, x, y in defenders):
        raise ValueError("reference Pylon already gone")
    if guard_at is not None:
        if not math.isfinite(math.hypot(*guard_at)) or math.hypot(*guard_at) > 12:
            raise ValueError("guard must start near the Pylon")
        defenders[-1] = ["zealot", 1, *guard_at]
    for mode in ("run", "fight"):
        yield (
            {
                "id": f"approach-{label}-{mode}",
                "our_race": "Protoss",
                "enemy_race": "Zerg",
                "category": "early-rush-defense",
                "tier": "canonical",
                "description": "Hold until the next Zealot birth",
                "max_loops": duration,
                "terrain": "open",
                "allow_macro": True,
                "home_workers": True,
                "p1_units": defenders,
                "p2_units": attackers,
                "p2_breach": [mode, *path],
                **geometry,
            },
            start,
        )


def metrics(row, case, start):
    """Exclude failed spawns and interrupted obs before interpreting a defense."""
    evidence = row["raid_orders"]
    economy = evidence["economy"]

    def require(ok, reason):
        if not ok:
            raise ValueError(f"{case['id']} has {reason}")

    require(
        row["p1_start_xy"] == start and row["duel_seed"] == 1953, "wrong spawn or seed"
    )
    require(
        row["end_reason"] == "economy_window_complete"
        and economy["elapsed"] == case["max_loops"]
        and not evidence.get("missing")
        and economy["workers_start"] == 8,
        "incomplete observation",
    )
    ids = {"pylon": 60, "gateway": 62, "cybernetics-core": 72}
    buildings = sorted(
        [ids[k], x, y] for k, _, x, y in case["p1_units"] if k != "zealot"
    )
    require(evidence["structures"] == buildings, "shifted buildings")
    guard = next(u[2:] for u in case["p1_units"] if u[0] == "zealot")
    require(len(evidence["spawn"]) == 1, "wrong guard count")
    pos = next(iter(evidence["spawn"].values()))
    xy = [pos["x"] - row["arena_cx"], pos["y"] - row["arena_cy"]]
    require(math.dist(xy, guard) <= 1, "shifted guard")
    actual = evidence["attackers"]
    require(
        all(t == 0 and depth < 3 for _, _, t, depth in actual.values()),
        "late or already inside attackers",
    )
    # Rounded tracker coordinates can coincide. Match unique attackers within
    # one tile even when the engine spreads a pair in the opposite order.
    expected = [u[2:] for u in case["p2_units"]]
    matched = {}

    def assign(key, seen):
        for i, pt in enumerate(expected):
            if i not in seen and math.dist(actual[key][:2], pt) <= 1:
                seen.add(i)
                if i not in matched or assign(matched[i], seen):
                    matched[i] = key
                    return True
        return False

    require(
        len(actual) == len(expected) and all(assign(k, set()) for k in actual),
        "shifted or missing pack",
    )
    route = evidence.get("route", [])
    mode, dx, dy = case["p2_breach"]
    point = (row["arena_cx"] + dx, row["arena_cy"] + dy)
    attacks = [tag for _, ability, tag in route if ability == 23]
    require(
        route
        and (mode == "fight") == bool(attacks)
        and all(
            ability == 23 or (ability == 16 and math.dist(point, target) < 1e-4)
            for _, ability, target in route
        )
        and all(str(tag) in evidence["spawn"] for tag in attacks),
        "unexpected route",
    )
    extra = {}
    if "breach_anchor" in case:
        require(
            case["breach_anchor"] == [row["arena_cx"], row["arena_cy"]],
            "wrong map position",
        )
        require(set(evidence.get("tracks", {})) == set(actual), "missing route traces")
        observed = {}
        for tag, track in evidence["tracks"].items():
            require(
                track and all(t == 4 * i for i, (t, _, _) in enumerate(track)),
                "incomplete attacker track",
            )
            for t, x, y in track:
                if math.dist(start, (x + row["arena_cx"], y + row["arena_cy"])) <= 6:
                    observed.setdefault(tag, t)
        require(observed == evidence.get("main_arrivals", {}), "inconsistent arrivals")
        arrivals = list(observed.values())
        extra = {
            "reached_main": len(arrivals),
            "first_main": min(arrivals, default=None),
        }
        require(
            bool(evidence.get("hold_steps")) == bool(case.get("breach_hold")),
            "wrong control",
        )
        extra["guard_control"] = "bot"
        if case.get("breach_hold"):
            track = evidence.get("guard_track", [])
            require(
                track
                and evidence["hold_steps"]
                == (evidence.get("guard_lost", case["max_loops"]) // 4)
                and all(
                    t == 4 * i and math.dist(guard, (x, y)) <= 0.05
                    for i, (t, x, y) in enumerate(track)
                )
                and len(track)
                == evidence["hold_steps"] + int("guard_lost" not in evidence),
                "guard moved in the hold control",
            )
            extra["guard_control"] = "forced hold"
    crossed = list(evidence["crossings"].values())
    return {
        "attackers": len(actual),
        "crossed": len(crossed),
        "first_crossing": min(crossed, default=None),
        "remaining": evidence["remaining"],
        "guard_hp": evidence["guard_hp"],
        "guard_lost": evidence.get("guard_lost"),
        "mined": economy["mined"],
        "workers": economy["workers_end"],
        **extra,
    }


def review(directory, *, setups=None):
    def read(name):
        return json.loads((directory / f"{name}.json").read_text())

    data = read("result")
    config = read("cases")
    if (
        data["map"] != config.get("map", "AcropolisAIE.SC2Map")
        or data["mode"] != "duel"
        or data["opponent_mode"] != "dummy"
        or not data["engine"].startswith("SC2_x64_")
    ):
        raise ValueError("wrong engine, map or opponent")
    starts = read("starts")
    specs = config["scenarios"]
    rows = {r["id"]: r for r in data["scenarios"]}
    if (
        not specs
        or len(rows) != len(data["scenarios"])
        or len(rows) != len(specs)
        or set(rows) != {s["id"] for s in specs}
        or set(rows) != set(starts)
    ):
        raise ValueError("missing or duplicate results")
    if setups is not None:
        for spec in specs:
            k = spec["id"]
            row = rows[k]
            evidence = row["raid_orders"]
            setups[k] = (
                spec,
                data["map"],
                data["engine"],
                row["duel_seed"],
                row["p1_start_xy"],
                row["arena_cx"],
                row["arena_cy"],
                row["p1_bot"],
                row["p2_bot"],
                evidence["structures"],
                list(evidence["spawn"].values()),
                sorted(evidence["attackers"].values()),
            )
    return {
        "build": data["rev_id"],
        "engine": data["engine"],
        "cases": {s["id"]: metrics(rows[s["id"]], s, starts[s["id"]]) for s in specs},
    }


def compare(before, after):
    """Reject different realized spawns even if both were within setup tolerance."""
    original, current = {}, {}
    control = review(before, setups=original)
    trial = review(after, setups=current)
    if original.keys() != current.keys():
        raise ValueError("different case sets")
    for k, setup in current.items():
        if setup != original[k]:
            raise ValueError(f"{k} changed setup")
        if setup[0].get("breach_hold"):
            raise ValueError("forced hold controls cannot score bot changes")
    return {
        "baseline": control["build"],
        "candidate": trial["build"],
        "cases": {
            k: {"before": control["cases"][k], "after": trial["cases"][k]}
            for k in current
        },
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument(
        "replays", nargs="*", type=Path, help="decoded replay_archive JSON files"
    )
    p.add_argument("--capture", type=Path, help="player frames in json.gz")
    p.add_argument("--loop", type=int)
    p.add_argument(
        "--review", action="store_true", help="check a finished drill directory"
    )
    p.add_argument(
        "--snapshot", type=Path, help="run on this frozen bot after preparation"
    )
    p.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    p.add_argument(
        "--guard-at",
        nargs=2,
        type=float,
        metavar=("DX", "DY"),
        help="also test this guard offset from the Pylon in drill coordinates",
    )
    p.add_argument("--map-file", help="original SC2Map filename, with --map-home")
    p.add_argument(
        "--map-home",
        nargs=2,
        type=float,
        metavar=("X", "Y"),
        help="uncropped coordinates of the source Nexus",
    )
    p.add_argument(
        "--wall", type=Path, help="alternate wall JSON in player coordinates"
    )
    p.add_argument(
        "--hold",
        action="store_true",
        help="force Hold Position for placement controls only",
    )
    p.add_argument(
        "--against", type=Path, help="compare with the same cases on a previous build"
    )
    args = p.parse_args()
    if args.against and not (args.review or args.snapshot):
        p.error("--against needs --review or --snapshot")

    def report():
        result = (
            compare(args.against, args.directory)
            if args.against
            else review(args.directory)
        )
        print(json.dumps(result, indent=2))

    if (args.hold or args.wall) and not args.map_home:
        p.error("--hold and --wall need the original map")
    wall = json.loads(args.wall.read_text()) if args.wall else None
    if bool(args.map_file) != bool(args.map_home) or (
        args.map_file
        and (
            Path(args.map_file).name != args.map_file
            or not args.map_file.endswith(".SC2Map")
        )
    ):
        p.error("supply --map-file NAME.SC2Map and --map-home X Y together")
    if args.map_home and (args.review or not args.capture or args.replays):
        p.error("original map requires one player capture")
    map_file = args.map_file or "AcropolisAIE.SC2Map"
    if args.review:
        if (
            args.guard_at
            or args.snapshot
            or args.capture
            or args.replays
            or args.loop is not None
        ):
            p.error("--review takes a completed directory only")
        report()
        return
    if args.loop is not None and not args.capture:
        p.error("--loop requires --capture")
    samples = {}
    for source in args.replays:
        if source.stem in samples:
            p.error("duplicate replay label")
        samples[source.stem] = tracker(json.loads(source.read_text()))
    if args.capture:
        if args.loop is None or "local" in samples:
            p.error("capture needs --loop and a free local label")
        with gzip.open(args.capture) as stream:
            game = json.load(stream)
        if args.map_home and game.get("map_sha256"):
            level = args.arena / "maps" / map_file
            if (args.snapshot or level.is_file()) and hashlib.sha256(
                level.read_bytes()
            ).hexdigest() != game["map_sha256"]:
                p.error("map file does not match the player capture")
        samples["local"] = capture(game["frames"], args.loop)
    if not samples:
        p.error("supply replay files or --capture")
    scenarios = []
    starts = {}
    for label, sample in samples.items():
        variants = [(label, None)]
        if args.guard_at:
            variants.append((label + "-post", args.guard_at))
        for key, point in variants:
            for sc, start in cases(key, sample, point, args.map_home, wall, args.hold):
                if sc["id"] in starts:
                    p.error("duplicate scenario ID")
                scenarios.append(sc)
                starts[sc["id"]] = start
    args.directory.mkdir(parents=True, exist_ok=False)
    for key, data in (
        ("samples", samples),
        ("cases", {"schema_version": 3, "scenarios": scenarios, "map": map_file}),
        ("starts", starts),
    ):
        (args.directory / f"{key}.json").write_text(json.dumps(data, indent=2) + "\n")
    if args.snapshot:
        launch_duels(args, map_file)
        report()


if __name__ == "__main__":
    main()
