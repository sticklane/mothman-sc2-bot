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


def mixed_contact(frames, loop, anchor, window):
    """Rebuild local defenders, other bases and first sightings of incoming Zerglings."""
    if not 120 <= window <= 672 or window % 4:
        raise ValueError("mixed window must be 120 to 672 loops on four-loop steps")
    first = next((f for f in frames if f["tick"] == loop), None)
    if first is None:
        raise ValueError("missing capture tick")
    if frames[-1]["tick"] < loop + window:
        raise ValueError("capture ends before the wave")
    allies = [u for u in first["units"] if not u[1]]
    if not any(u[2] == "Pylon" and u[3:5] == anchor for u in allies):
        raise ValueError("choose a visible wall Pylon")
    # Only the original main maps to the arena start. The closest hall may
    # be an expansion when the action takes place at the natural.
    homes = [
        u[3:5] for u in frames[0]["units"] if not u[1] and u[2] == "Nexus" and u[7]
    ]
    if len(homes) != 1 or not any(
        u[2] == "Nexus" and u[3:5] == homes[0] and u[7] for u in allies
    ):
        raise ValueError("need an unambiguous starting Nexus still present at contact")
    home = homes[0]
    # The arena creates the main Nexus and its miners. Preserve other halls
    # even during construction so the defense sees the same base count.
    sites = {
        **WALL,
        "Nexus": "nexus",
        "WarpGate": "warp-gate",
        "ShieldBattery": "shield-battery",
    }
    structures = []
    escorts = []
    units = []
    for u in allies:
        kind, x, y = u[2:5]
        local = math.dist(anchor, (x, y)) <= 16
        if kind in sites and (local or kind in ("Nexus", "Pylon")) and u[3:5] != home:
            structures.append([sites[kind], 1, x - anchor[0], y - anchor[1]])
        if local and u[7]:
            if kind == "Zealot":
                units.append(u[2:5])
            elif kind.lower() in FIGHTERS:
                escorts.append([kind.lower(), 1, x - anchor[0], y - anchor[1]])
    if len(units) != 1 or not escorts:
        raise ValueError("need one completed Zealot and nearby support")
    seen = set()
    arrivals = []
    for f in frames:
        elapsed = f["tick"] - loop
        if not 0 <= elapsed < window:
            continue
        for u in f["units"]:
            if (
                not u[1]
                or u[2] != "Zergling"
                or u[0] in seen
                or math.dist(anchor, u[3:5]) > 16
            ):
                continue
            if elapsed % 4:
                raise ValueError("wave requires four-loop timing")
            seen.add(u[0])
            if elapsed:
                arrivals.append([elapsed, u[3] - anchor[0], u[4] - anchor[1]])
            else:
                units.append(u[2:5])
    return {
        "loop": loop,
        "relief": loop + window,
        "anchor": anchor,
        "home": home,
        "buildings": structures,
        "escorts": escorts,
        "arrivals": arrivals,
        "units": units,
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
            or not 8 <= math.dist(source_anchor, (hx, hy)) <= 64
        ):
            raise ValueError(
                "expected an integral crop offset and a wall 8 to 64 tiles from home"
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
    mixed = "escorts" in sample
    if mixed:
        if not map_home or wall:
            raise ValueError("mixed cases need the original map and structures")
        defenders = sample["buildings"] + sample["escorts"]
        geometry["breach_arrivals"] = sample["arrivals"]
    else:
        defenders = [
            [WALL[k], 1, x - ax, flip * (y - ay)] for k, x, y, _ in sample["buildings"]
        ]
    attackers = []
    for kind, x, y in sample["units"]:
        if kind == "Zealot":
            defenders.append(["zealot", 1, x - ax, flip * (y - ay)])
        elif kind == "Zergling":
            attackers.append(["zergling", 1, x - ax, flip * (y - ay)])
    # The leading Zergling can be visible before the rest of the wave.
    # Preserve first sighting, without spawning the later units early.
    if not attackers or (len(attackers) == 1 and not geometry.get("breach_arrivals")):
        raise ValueError("no pack near wall")
    if not any(k == "pylon" and x == y == 0 for k, _, x, y in defenders):
        raise ValueError("reference Pylon already gone")
    if guard_at is not None:
        if not math.isfinite(math.hypot(*guard_at)) or math.hypot(*guard_at) > 12:
            raise ValueError("guard must start near the Pylon")
        defenders[-1] = ["zealot", 1, *guard_at]
    for mode in ("run", "attack" if mixed else "fight"):
        yield (
            {
                "id": f"approach-{label}-{mode}",
                "our_race": "Protoss",
                "enemy_race": "Zerg",
                "category": "early-rush-defense",
                "tier": "canonical",
                "description": "Defend the ramp against successive arrivals"
                if mixed
                else "Hold until the next Zealot birth",
                "max_loops": duration,
                "terrain": "open",
                "allow_macro": True,
                "home_workers": True,
                "breach_mining": True,
                "p1_units": defenders,
                "p2_units": attackers,
                "p2_breach": [mode, *path],
                **geometry,
            },
            start,
        )


STRUCTURES = {
    "pylon": 60,
    "gateway": 62,
    "cybernetics-core": 72,
    "nexus": 59,
    "warp-gate": 133,
    "shield-battery": 1910,
}
FIGHTERS = {"zealot": 73, "stalker": 74, "adept": 311, "sentry": 77}


def matches(expected, actual):
    """Match one unit per site, within a tile, with the same type or arrival loop."""
    matched = {}

    def assign(key, seen):
        kind, x, y = actual[key]
        for i, (k, u, v) in enumerate(expected):
            if i not in seen and kind == k and math.dist((x, y), (u, v)) <= 1:
                seen.add(i)
                if i not in matched or assign(matched[i], seen):
                    matched[i] = key
                    return True
        return False

    return len(actual) == len(expected) and all(
        assign(k, set()) for k in range(len(actual))
    )


def order_samples(track, changes):
    """Expand order transitions only over the unit's observed lifetime."""
    index = 0
    for sample in track:
        while index + 1 < len(changes) and changes[index + 1]["elapsed"] <= sample[0]:
            index += 1
        yield sample, changes[index]


def hold_observations(track, changes):
    """Count observations, not orders issued or time spent sealing a gap."""
    active = queued = 0
    first = None
    if (
        not changes
        or changes[0]["elapsed"] != 0
        or any("queued" not in c for c in changes)
    ):
        return None
    for (tick, *_), order in order_samples(track, changes):
        if order["command"][0] == 18:
            active += 1
        elif 18 in order["queued"]:
            queued += 1
        else:
            continue
        if first is None:
            first = tick
    return {
        "first_loop": first,
        "active": active,
        "queued": queued,
        "samples": len(track),
    }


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
    if case.get("breach_mining"):
        require(
            economy.get("mining_start") == economy["workers_start"],
            "incomplete mining warmup",
        )
    buildings = sorted(
        [STRUCTURES[k], x, y] for k, _, x, y in case["p1_units"] if k in STRUCTURES
    )
    require(evidence["structures"] == buildings, "shifted buildings")
    guard = next(u[2:] for u in case["p1_units"] if u[0] == "zealot")
    defenders = [
        [FIGHTERS[k], x, y]
        for k, n, x, y in case["p1_units"]
        if k in FIGHTERS
        for _ in range(n)
    ]
    tracks = evidence.get("defenders", {})
    require(len(evidence["spawn"]) == len(defenders), "wrong guard count")
    if tracks or len(defenders) > 1:
        require(set(tracks) == set(evidence["spawn"]), "missing defender tracks")
        for track in tracks.values():
            require(
                track
                and all(
                    t[0] == 4 * i and t[1] == track[0][1] for i, t in enumerate(track)
                ),
                "incomplete defender track",
            )
        require(
            matches(defenders, [t[0][1:4] for t in tracks.values()]),
            "shifted defenders",
        )
    else:
        pos = next(iter(evidence["spawn"].values()))
        xy = [pos["x"] - row["arena_cx"], pos["y"] - row["arena_cy"]]
        require(math.dist(xy, guard) <= 1, "shifted guard")
    actual = evidence["attackers"]
    expected = [[0, *u[2:]] for u in case["p2_units"]]
    expected.extend(case.get("breach_arrivals", []))
    require(
        all(depth < 3 for _, _, _, depth in actual.values()), "already inside attackers"
    )
    require(
        matches(expected, [[t, x, y] for x, y, t, _ in actual.values()]),
        "shifted or missing pack",
    )
    route = evidence.get("route", [])
    mode, dx, dy = case["p2_breach"]
    point = (row["arena_cx"] + dx, row["arena_cy"] + dy)
    attacks = [
        tag for _, ability, tag in route if ability == 23 and not isinstance(tag, list)
    ]
    require(
        route
        and (mode == "fight") == bool(attacks)
        and all(
            (ability == 23 and mode == "fight" and str(target) in evidence["spawn"])
            or (
                ability == (23 if mode == "attack" else 16)
                and isinstance(target, list)
                and math.dist(point, target) < 1e-4
            )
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
                track
                and all(
                    t == actual[tag][2] + 4 * i for i, (t, _, _) in enumerate(track)
                ),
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
    if len(defenders) > 1:
        orders = evidence.get("defender_orders", {})
        initial = []
        for tag, track in tracks.items():
            require(
                orders.get(tag) and orders[tag][0]["elapsed"] == 0,
                "missing initial order",
            )
            ability, target, point = orders[tag][0]["command"]
            # Tags are local to one game. Identify a target by its spawn.
            destination = actual.get(str(target), [target])[:2] if target else point
            initial.append([*track[0][1:], ability, destination])
        extra["initial_defense"] = sorted(initial)
        extra["hold_observations"] = [
            {
                "unit": track[0][1],
                "spawn": track[0][2:4],
                "hold": hold_observations(track, orders[tag]),
            }
            for tag, track in sorted(tracks.items(), key=lambda item: item[1][0][1:4])
        ]
    if tracks:
        survivors = [
            track[-1] for track in tracks.values() if track[-1][0] == case["max_loops"]
        ]
        extra["defenders_alive"] = len(survivors)
        extra["defender_hp"] = sum(t[-1] for t in survivors)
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
        **{
            key: economy[key]
            for key in (
                "mining_start",
                "first_mining_loop",
                "first_income_loop",
                "mining_end",
                "mined_at_8s",
                "mined_at_20s",
            )
            if key in economy
        },
        **extra,
    }


def start_conditions(directory, row):
    """The requested seed does not identify a multiplayer lobby."""
    state = {"loop": row["start_loop"], "requested_seed": row["duel_seed"]}
    evidence = row["raid_orders"]
    contact = evidence.get("contact")
    if contact is not None:
        for side in ("defenders", "attackers"):
            roster = contact[side]
            state[side] = {
                "facing": [u[5] for u in roster],
                "cooldown": [u[4] for u in roster],
                "orders": [u[6:] for u in roster],
                "hp": [u[3] for u in roster],
            }
        routes = evidence.get("grid_routes")
        if routes is not None:
            if (
                not routes
                or len(routes) != len(contact["attackers"])
                or any(type(r) is not bool for r in routes)
            ):
                raise ValueError("invalid ground route counts")
            state["reachable"] = sum(routes)
            state["initial_attackers"] = len(routes)
    if row.get("breach_replay"):
        from clips import _streams

        name = row["breach_replay"]
        replay = directory / "replays" / name
        if (
            name != Path(name).name
            or hashlib.sha256(replay.read_bytes()).hexdigest()
            != row["breach_replay_sha256"]
        ):
            raise ValueError("wrong breach replay")
        with _streams(replay) as (archive, _, protocol):
            lobby = protocol.decode_replay_initdata(
                archive.read_file("replay.initData")
            )
            state["lobby_seed"] = lobby["m_syncLobbyState"]["m_lobbyState"][
                "m_randomSeed"
            ]
    return state


def start_differences(scores):
    """Report missing observations separately from matching observations."""
    starts = [s["start"] for s in scores]
    keys = ["loop", "lobby_seed", "reachable"]
    keys += [
        f"{side}.{field}"
        for side in ("defenders", "attackers")
        for field in ("facing", "cooldown", "orders", "hp")
    ]
    result = {"different": [], "unobserved": []}
    for key in keys:
        side, _, field = key.partition(".")
        values = [s.get(side, {}).get(field) if field else s.get(side) for s in starts]
        if None in values:
            result["unobserved"].append(key)
        if len({json.dumps(v) for v in values if v is not None}) > 1:
            result["different"].append(key)
    return result


def defender_trace(evidence):
    """Identify fighters by observed type and spawn, never by cross-game tag."""
    tracks = evidence.get("defenders", {})
    orders = evidence.get("defender_orders", {})
    if len(tracks) < 2:
        return {}
    trace = {}
    for tag, track in tracks.items():
        key = tuple(track[0][1:4])
        if key in trace:
            raise ValueError("ambiguous defender spawn")
        trace[key] = [
            (t, [x, y], order["command"][0], order["command"][2], hp)
            for (t, _, x, y, hp), order in order_samples(track, orders[tag])
        ]
    return trace


def first_differences(left, right):
    """Find where to start watching. A difference may also occur on the same build."""
    found = {}
    for key in sorted(left):
        for (tick, xy, ability, point, hp), (_, other, action, target, health) in zip(
            left[key], right[key]
        ):
            for field, a, b, changed in (
                ("ability", ability, action, ability != action),
                (
                    "target_one_tile",
                    point,
                    target,
                    point is not None
                    and target is not None
                    and math.dist(point, target) >= 1,
                ),
                ("position_one_tile", xy, other, math.dist(xy, other) >= 1),
                ("hp_shield", hp, health, hp != health),
            ):
                if changed and (field not in found or tick < found[field]["loop"]):
                    found[field] = {
                        "loop": tick,
                        "unit": key[0],
                        "spawn": list(key[1:]),
                        "left": a,
                        "right": b,
                    }
    return found


def review(directory, *, setups=None, traces=None):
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
    scores = {s["id"]: metrics(rows[s["id"]], s, starts[s["id"]]) for s in specs}
    for key, score in scores.items():
        score["start"] = start_conditions(directory, rows[key])
        if traces is not None:
            traces[key] = defender_trace(rows[key]["raid_orders"])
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
                sorted(track[0][1:4] for track in evidence["defenders"].values())
                if len(evidence["spawn"]) > 1
                else list(evidence["spawn"].values()),
                # Collision resolution can shift later arrivals as the fight
                # evolves. metrics() verifies each scheduled time and site.
                sorted(pt for pt in evidence["attackers"].values() if pt[2] == 0),
            )
    return {
        "build": data["rev_id"],
        "engine": data["engine"],
        "cases": scores,
    }


def compare(before, after, repeats=(), candidate_repeats=()):
    """Reject different realized starting positions even if both were within setup tolerance."""
    original, current = {}, {}
    left, right = {}, {}
    control = review(before, setups=original, traces=left)
    trial = review(after, setups=current, traces=right)

    def collect(first, expected, directories, side):
        # Re-run only the uncertain cases. A different formation or clock is
        # a separate experiment, even when the scenario names match.
        runs = {k: [v] for k, v in first["cases"].items()}
        traces = {k: [] for k in runs}
        for directory in directories:
            setups, trace = {}, {}
            repeat = review(directory, setups=setups, traces=trace)
            if (
                repeat["build"] != first["build"]
                or not setups
                or any(expected.get(k) != setup for k, setup in setups.items())
            ):
                raise ValueError(f"repeat needs the {side} build and identical starts")
            for k, score in repeat["cases"].items():
                runs[k].append(score)
                if trace.get(k):
                    traces[k].append(trace[k])
        return runs, traces

    references, base_traces = collect(control, original, repeats, "baseline")
    candidates, trial_traces = collect(trial, current, candidate_repeats, "candidate")
    if original.keys() != current.keys():
        raise ValueError("different case sets")
    pairs = {}
    for k, setup in current.items():
        if setup != original[k]:
            raise ValueError(f"{k} changed setup")
        if setup[0].get("breach_hold"):
            raise ValueError("forced hold controls cannot score bot changes")
        scores, trials = references[k], candidates[k]
        result = trials[0]
        group = scores + trials
        pair = {"before": scores[0], "after": result}
        if "start" in result:
            if any(s["start"].get("reachable") == 0 for s in group):
                raise ValueError(
                    f"{k} has no grid route to the first wave, review as a layout control"
                )
            if any(s["start"]["loop"] != result["start"]["loop"] for s in group):
                raise ValueError(
                    f"{k} changed setup clock, rerun controls with the same warmup"
                )
            pair["start_check"] = start_differences(group)
        if "initial_defense" in result:
            pair["same_initial_defense"] = all(
                s["initial_defense"] == result["initial_defense"] for s in group
            )
        if len(group) > 2 and "reached_main" in result:
            base = [s["reached_main"] for s in scores]
            new = [s["reached_main"] for s in trials]
            pair["baseline_arrivals"] = base
            pair["candidate_arrivals"] = new
            pair["arrival_ranges_overlap"] = max(min(base), min(new)) <= min(
                max(base), max(new)
            )
        if left.get(k) and right.get(k):
            pair["first_differences"] = {
                "between_builds": first_differences(left[k], right[k]),
                "baseline_repeats": [
                    first_differences(left[k], t) for t in base_traces[k]
                ],
                "candidate_repeats": [
                    first_differences(right[k], t) for t in trial_traces[k]
                ],
            }
        pairs[k] = pair
    return {"baseline": control["build"], "candidate": trial["build"], "cases": pairs}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument(
        "replays", nargs="*", type=Path, help="decoded replay_archive JSON files"
    )
    p.add_argument("--capture", type=Path, help="player frames in json.gz")
    p.add_argument(
        "--loop",
        type=int,
        action="append",
        help="capture tick, repeat to test several mixed defense starts",
    )
    p.add_argument(
        "--mixed-anchor",
        type=float,
        nargs=2,
        metavar=("X", "Y"),
        help="wall Pylon in capture coordinates for a mixed defense",
    )
    p.add_argument("--window", type=int, help="length of the mixed defense in loops")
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
    p.add_argument(
        "--repeat",
        type=Path,
        action="append",
        default=[],
        help="additional run of the --against build with the same starts",
    )
    p.add_argument(
        "--candidate-repeat",
        type=Path,
        action="append",
        default=[],
        help="additional run of the candidate on some or all of the same starts",
    )
    args = p.parse_args()
    repeats = args.repeat + args.candidate_repeat
    if repeats and (
        not args.against
        or len({d.resolve() for d in [args.directory, args.against, *repeats]})
        != len(repeats) + 2
    ):
        p.error("repeats need --against and distinct run directories")
    if (args.mixed_anchor or args.window is not None) and (
        not (args.mixed_anchor and args.window and args.map_home and args.capture)
        or args.wall
    ):
        p.error("mixed defense needs a capture, anchor, window and original map")
    if args.against and not (args.review or args.snapshot):
        p.error("--against needs --review or --snapshot")

    def report():
        result = (
            compare(args.against, args.directory, args.repeat, args.candidate_repeat)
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
        if len(args.loop) != len(set(args.loop)) or (
            len(args.loop) > 1 and not args.mixed_anchor
        ):
            p.error(
                "use distinct --loop values with --mixed-anchor for multiple starts"
            )
        for tick in args.loop:
            label = str(tick) if len(args.loop) > 1 else "local"
            samples[label] = (
                mixed_contact(game["frames"], tick, args.mixed_anchor, args.window)
                if args.mixed_anchor
                else capture(game["frames"], tick)
            )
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
