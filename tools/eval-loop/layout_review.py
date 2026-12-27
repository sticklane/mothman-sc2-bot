"""Compare ladder building sites and passage evidence with replay peers."""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from layout_choices import TIMING_BUILDINGS, match_choices
from layout_geometry import home_geometry
from maxout_manifest import manifest
from play_review import BASE, FPS, clean, encode, norm_map, parse, profile, save
from wall_drills import GROUND, GUARDS, SIZES, lanes, tiles, touches

# Widths in build tiles. Unknown footprints stay in coverage counts.
WIDTHS = (
    SIZES
    | dict.fromkeys(
        [
            "ExtractorRich",
            "RefineryRich",
            "AssimilatorRich",
            "Armory",
            "FusionCore",
            "GhostAcademy",
            "TemplarArchive",
            "FleetBeacon",
            "RoboticsBay",
            "InfestationPit",
            "HydraliskDen",
            "BanelingNest",
            "UltraliskCavern",
            "NydusNetwork",
            "LurkerDenMP",
        ],
        3,
    )
    | dict.fromkeys(
        [
            "SensorTower",
            "AutoTurret",
            "BarracksReactor",
            "BarracksTechLab",
            "FactoryTechLab",
            "FactoryReactor",
            "StarportTechLab",
            "StarportReactor",
        ],
        2,
    )
    | {"NydusCanal": 3}
)
OPEN = round(360 * FPS)
TIMING_SITE_TOLERANCE = 5
WALL_EXPOSURE = {"depot": 0, "contact": 3, "gap": 5}
WALL_WINDOWS = {"wall": None, "wall_opening": OPEN}


def decode(path):
    moves = []

    def observe(event):
        if event["_event"].endswith("SUnitTypeChangeEvent"):
            name = clean(event["m_unitTypeName"])
            if name in {"SupplyDepot", "SupplyDepotLowered"} or name.endswith(
                ("Flying", "Uprooted")
            ):
                moves.append([event["_gameloop"], event["m_unitTagIndex"], name])

    game = parse(path, on_tracker_event=observe)
    game["moves"] = moves
    game["profiles"] = [profile(game, i) for i in (1, 2)]
    return game


def footprint(kind, x, y):
    if kind in SIZES:
        return tiles(kind, x, y)
    width = WIDTHS[kind]
    return {
        (x + i - width // 2, y + j - width // 2)
        for i in range(width)
        for j in range(width)
    }


def links(now, pieces):
    """Return touching neighbors and whether this site joins a chain of three."""
    adjacent = [a for a in pieces if touches(now, a)]
    return len(adjacent), len(adjacent) > 1 or any(
        a != b and touches(a, b) for a in adjacent for b in pieces
    )


def building_history(game, side):
    # A lift ends evidence for this site. A tracker type change alone does
    # not supply the new coordinates after landing.
    changes = defaultdict(list)
    for tick, idx, name in game["moves"]:
        changes[idx].append((tick, name))
    for tick, owner, kind, x, y, done, lost, idx in game["buildings"]:
        if owner != side:
            continue
        end = lost if lost is not None else game["end"]
        switches = []
        for t, name in changes[idx]:
            if not tick <= t < end:
                continue
            if name.endswith(("Flying", "Uprooted")):
                end = t
                break
            if (
                kind == "SupplyDepot"
                and done is not None
                and t >= done
                and name in {"SupplyDepotLowered", "SupplyDepot"}
            ):
                switches.append([t, name == "SupplyDepotLowered"])
        yield tick, kind, x, y, done, end, switches


def placement(game, side):
    own = game["profiles"][side - 1]
    other = game["profiles"][2 - side]
    home, enemy = [[v + 0.5 for v in p["base"]] for p in (own, other)]
    length = dist(home, enemy)
    if not length:
        raise ValueError("coincident starts")
    ux, uy = [(b - a) / length for a, b in zip(home, enemy)]
    locations, depots, placed = [], [], []
    serial, missing = Counter(), Counter()
    for t, kind, x, y, done, end, switches in building_history(game, side):
        if kind not in WIDTHS:
            missing[kind] += 1
            continue
        half = WIDTHS[kind] / 2
        point = x + half % 1, y + half % 1
        pad = footprint(kind, x, y)
        prev = [z for z in placed if z[0] < t < z[1]]
        if t:
            halls = [z[3] for z in prev if z[2] in BASE]
            anchor = min(halls or [home], key=lambda p: dist(p, point))
            nearby = [
                z[4]
                for z in prev
                if z[2] not in BASE
                and max(abs(z[3][i] - point[i]) for i in (0, 1)) <= 9
            ]
            faces, chain = links(pad, nearby)
            dx, dy = point[0] - anchor[0], point[1] - anchor[1]
            serial[kind] += 1
            locations.append(
                {
                    "kind": kind,
                    "n": serial[kind],
                    "tick": t,
                    "point": point,
                    "base": anchor,
                    "forward_proxy": dist(point, enemy) < dist(point, home),
                    "distance": round(dist(point, anchor), 2),
                    "forward": round(dx * ux + dy * uy, 2),
                    "lateral": round(abs(dx * uy - dy * ux), 2),
                    "faces": faces,
                    "chain": chain,
                    "completed": done,
                    "until": end,
                }
            )
        if kind == "SupplyDepot" and done is not None and end > done:
            depots.append(
                {"point": point, "done": done, "end": end, "switches": switches}
            )
        placed.append((t, end, kind, point, pad, done, switches))
    return dict(
        matchup=own["match"],
        opening=other["opening"],
        against=own["opening"],
        map=game["map"],
        build=game["build"],
        year=game["year"],
        home=home,
        end=game["end"],
        locations=locations,
        unknown=dict(missing),
        depots=depots,
        **passage(game, side, placed),
    )


def lowered(switches, t):
    return next((down for tick, down in reversed(switches) if tick <= t), False)


def passage(game, side, placed):
    """Simultaneous tracker samples only. A missing defender is unobserved."""
    frames = defaultdict(list)
    for t, owner, kind, x, y, *_ in game["positions"]:
        if kind in GROUND:
            frames[t].append((owner, kind, (x, y)))
    guards, contacts = [], []
    for t, frame in frames.items():
        foes = [p for s, _, p in frame if s == 3 - side]
        if not foes:
            continue
        occupied = set()
        for _, end, kind, point, pad, done, switches in placed:
            if done is None or not done <= t < end or kind in BASE:
                continue
            down = lowered(switches, t)
            if kind == "SupplyDepot" and any(dist(p, point) <= 10 for p in foes):
                contacts.append([t, point, down])
            if not down:
                occupied.update(pad)
        if not occupied:
            continue
        # Count a gap at most once per frame even if multiple foes are near.
        ours = {p: k for s, k, p in frame if s == side and k in GUARDS}
        points = {next(iter(gap)) for gap in lanes(occupied, 1)}
        for point in sorted(points):
            if any(dist(p, point) <= 10 for p in foes):
                guards.append([t, point, ours.get(point)])
    return {"guards": guards, "contacts": contacts}


def extract(job):
    path, sha, cache, revision = job
    try:
        target = cache / f"{sha}.json"
        if target.is_file():
            try:
                saved = json.loads(target.read_bytes())
                if saved["revision"] == revision:
                    return sha, saved["profiles"], None
            except (ValueError, TypeError, KeyError):
                pass
        game = decode(path)
        sides = {game["names"][i - 1]: dict(placement(game, i), side=i) for i in (1, 2)}
        if len(sides) != 2:
            raise ValueError("ambiguous side names")
        save(target, encode({"revision": revision, "profiles": sides}))
        return sha, sides, None
    except Exception as exc:  # noqa: BLE001 - isolate corrupt recordings
        return sha, {}, str(exc) or type(exc).__name__


def read_games(runtime, root, metadata, cache, jobs, revision):
    pro = {p["sha"]: p for p in manifest(runtime)}
    paths = {key: Path(p["path"]) for key, p in pro.items()}
    files = {}
    for src in [root, *sorted(root.parent.glob(root.name + "-*"))]:
        for path in src.glob("[0-9]*.SC2Replay"):
            files.setdefault(int(path.stem), path)
    ladder = defaultdict(list)
    errors = []
    digests = {}
    for row in metadata:
        name, match = row["name"], row["id"]
        if match not in files:
            errors.append([match, name, "Missing replay"])
            continue
        if match not in digests:
            digests[match] = hashlib.sha256(files[match].read_bytes()).hexdigest()
        sha = digests[match]
        if sha in pro:
            raise ValueError("Ladder replay overlaps professional split")
        ladder[sha].append(row)
        paths[sha] = files[match]
    cache.mkdir(parents=True, exist_ok=True)
    sides = []
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        for sha, profiles, error in pool.map(
            extract, [(p, k, cache, revision) for k, p in paths.items()], chunksize=5
        ):
            if error:
                errors.append([sha, None, error])
                continue
            if sha in pro:
                sides.extend(
                    dict(g, sha=sha, name=n, split=pro[sha]["split"])
                    for n, g in profiles.items()
                )
            for row in ladder[sha]:
                name = row["name"]
                g = profiles.get(name)
                if g is None or g["matchup"] != row["matchup"]:
                    errors.append([row["id"], name, "Side mismatch"])
                    continue
                info = {
                    k: row.get(k)
                    for k in (
                        "id",
                        "time",
                        "name",
                        "key",
                        "enemy",
                        "outcome",
                        "build_tag",
                    )
                }
                sides.append(dict(g, **info, sha=sha, split="ladder"))
    return sides, errors


def opening_timing(game):
    """Read an observed construction prefix and first production pair."""
    race = game["matchup"][0]
    anchor, producer = TIMING_BUILDINGS[race]
    starts = sorted(
        (b for b in game["locations"] if 0 < b["tick"] <= OPEN),
        key=lambda b: (b["tick"], b["kind"]),
    )
    sites = {b["kind"]: b for b in starts if b["n"] == 1}
    if anchor not in sites or producer not in sites:
        return None
    a, b = sites[anchor], sites[producer]
    if any(z["completed"] is None or z["completed"] > OPEN for z in (a, b)):
        return None
    prefix_starts = [s for s in starts if s["tick"] <= max(a["tick"], b["tick"])]
    # Simultaneous foundations leave the construction order ambiguous.
    times = {s["tick"] for s in prefix_starts}
    prefix = ()
    if len(times) == len(prefix_starts):
        prefix = tuple(s["kind"] for s in prefix_starts)
    baseline = a["tick"] if race == "Z" else a["completed"]
    return {
        "prefix": prefix,
        "stages": (starts.index(a), starts.index(b)),
        "roles": tuple(
            (z["forward_proxy"], tuple(z["base"]) == tuple(game["home"]))
            for z in (a, b)
        ),
        "sites": [(z["forward"], z["lateral"]) for z in (a, b)],
        "separation": dist(a["point"], b["point"]),
        "anchor": baseline,
        "production": b["tick"],
        "interval": b["tick"] - baseline,
    }


def timing_key(game, opening):
    if opening is None or not opening["prefix"]:
        return None
    return (
        game["matchup"],
        opening["prefix"],
        opening["stages"],
    )


def comparable_sites(a, b):
    return abs(a["separation"] - b["separation"]) <= TIMING_SITE_TOLERANCE and all(
        dist(p, q) <= TIMING_SITE_TOLERANCE
        for p, q in zip(a["sites"], b["sites"], strict=True)
    )


def match_timing(game, pools, distinct):
    opening = opening_timing(game)
    if opening is None:
        return None, "incomplete_pair"
    opening["peers"] = []
    if not opening["prefix"]:
        return opening, "unverified_prefix"
    candidates = pools.get(timing_key(game, opening), [])
    if not candidates:
        return opening, "unseen_prefix"
    same_role = [(p, t) for p, t in candidates if t["roles"] == opening["roles"]]
    if not same_role:
        return opening, "different_role"
    comparable = {
        (p["sha"], p["side"]): t for p, t in same_role if comparable_sites(opening, t)
    }
    if not comparable:
        return opening, "different_sites"

    def same_opponent(p):
        return game["against"] not in (None, "", "Unknown") and (
            p["against"] == game["against"]
        )

    def rank(p):
        record = comparable[p["sha"], p["side"]]
        return (
            not same_opponent(p),
            norm_map(game["map"]) != norm_map(p["map"]),
            sum(
                dist(a, b)
                for a, b in zip(opening["sites"], record["sites"], strict=True)
            ),
            p["build"] != game["build"],
            -p["year"],
            p["sha"],
            p["side"],
        )

    ranked = sorted(
        (p for p, _ in same_role if (p["sha"], p["side"]) in comparable),
        key=rank,
    )
    same = list(distinct(p for p in ranked if same_opponent(p)))
    opening["same_opponent_peers"] = len(same)
    selected = same if len(same) >= 3 else list(distinct(ranked))
    for p in selected:
        t = comparable[p["sha"], p["side"]]
        opening["peers"].append(
            {
                "sha": p["sha"],
                "side": p["side"],
                "map": p["map"],
                "against": p["against"],
                **{k: t[k] for k in ("anchor", "production", "interval")},
            }
        )
    if len(selected) < 3:
        return opening, "sparse"
    return opening, "matched" if len(same) >= 3 else "matched_mixed"


def same_openings(game, other):
    return all(
        game[k] not in (None, "", "Unknown") and game[k] == other[k]
        for k in ("opening", "against")
    )


def first_producer(game):
    """Use the first foundation even if it did not finish."""
    kind = TIMING_BUILDINGS[game["matchup"][0]][1]
    return next(
        (b for b in game["locations"] if b["kind"] == kind and b["n"] == 1),
        None,
    )


def producer_timing_key(game, site):
    return (
        game["matchup"],
        game["opening"],
        game["against"],
        site["kind"],
        "early" if site["tick"] <= OPEN else "later",
    )


def match_producer_timing(game, pools, rank, distinct):
    """Compare first foundations without requiring the same site or build order."""
    site = first_producer(game)
    if site is None:
        return None, "missing_producer"
    key = producer_timing_key(game, site)
    fields = ("tick", "distance", "forward")
    result = {
        "kind": site["kind"],
        "phase": key[-1],
        **{k: site[k] for k in fields},
        "same_map": 0,
        "peers": [],
        "pro": None,
        "delta": None,
    }
    if any(game[k] in (None, "", "Unknown") for k in ("opening", "against")):
        return result, "unknown_opening"
    candidates = {
        (p["sha"], p["side"]): (p, b)
        for p, b in pools.get(key, ())
        if p["sha"] != game["sha"]
    }
    ranked = sorted((p for p, _ in candidates.values()), key=rank)
    for p in distinct(ranked):
        _, b = candidates[p["sha"], p["side"]]
        result["same_map"] += norm_map(game["map"]) == norm_map(p["map"])
        result["peers"].append(
            {
                "sha": p["sha"],
                "side": p["side"],
                "map": p["map"],
                **{k: b[k] for k in fields},
            }
        )
    count = len(result["peers"])
    if count < 3:
        return result, "sparse"
    result["pro"] = {k: sum(p[k] for p in result["peers"]) / count for k in fields}
    result["delta"] = {k: result[k] - result["pro"][k] for k in fields}
    return result, "matched"


def nearer_second_hall(game, site):
    """Retrospective site context. A second hall may finish after the producer."""
    for hall in game["locations"]:
        if (
            BASE.get(hall["kind"]) == game["matchup"][0]
            and hall["n"] == 1
            and not hall["forward_proxy"]
            and hall["completed"] is not None
            and hall["completed"] <= OPEN
            and tuple(hall["point"]) != tuple(game["home"])
        ):
            return dist(site["point"], hall["point"]) < dist(
                site["point"], game["home"]
            )
    return None


def attach(sides, *, reference="train", subject="ladder", wall_windows=WALL_WINDOWS):
    # Each building and passage metric gets its own context and peers.
    cutoff = wall_windows.get("wall_opening")
    horizon = OPEN if cutoff is None else min(cutoff, OPEN)
    match_choices(sides, subject, horizon)
    pools = defaultdict(list)
    reference_sites = {}
    timing_pools = defaultdict(list)
    producer_timing_pools = defaultdict(list)
    observed = {key: {} for key in wall_windows}
    compare_timing_and_walls = subject in {"ladder", "practice"}
    geometry = {
        (g["sha"], g["side"]): home_geometry(g, WIDTHS, horizon)
        for g in sides
        if compare_timing_and_walls
        and g["split"] in (reference, subject)
        and g.get("end", 0) >= horizon
    }
    for g in sides:
        if (g["year"] or 0) < 2024:
            continue
        if compare_timing_and_walls and g["split"] == "train":
            producer = first_producer(g)
            if producer is not None:
                producer_timing_pools[producer_timing_key(g, producer)].append(
                    (g, producer)
                )
        if g["split"] == reference:
            pools[g["matchup"]].append(g)
            reference_sites[g["sha"], g["side"]] = [
                (placement_key(g, b), b) for b in g["locations"]
            ]
            if compare_timing_and_walls:
                for key, until in wall_windows.items():
                    observed[key][g["sha"], g["side"]] = activity(g, until=until)
                opening = opening_timing(g)
                key = timing_key(g, opening)
                if key is not None:
                    timing_pools[key].append((g, opening))
    for g in sides:
        if g["split"] != subject:
            continue

        def rank(p, g=g):
            return (
                p["opening"] != g["opening"],
                p["against"] != g["against"],
                norm_map(g["map"]) != norm_map(p["map"]),
                p["build"] != g["build"],
                p["year"] < 2025,
                p["sha"],
                p["side"],
            )

        pool = sorted(pools[g["matchup"]], key=rank)

        def peers(candidates):
            seen = set()
            for p in candidates:
                if p["sha"] not in seen:
                    yield p
                    seen.add(p["sha"])
                    if len(seen) == 8:
                        break

        def ref(p):
            return [p["sha"], p["side"]]

        g["peers"] = [ref(p) for p in peers(pool)]
        g["second_hall"] = None
        if compare_timing_and_walls:
            g["geometry"] = match_geometry(g, pool, peers, geometry)
            for key, until in wall_windows.items():
                g[key] = match_wall(g, pool, peers, observed[key], until=until)
            g["timing"], g["timing_status"] = match_timing(g, timing_pools, peers)
            g["producer_timing"], g["producer_timing_status"] = match_producer_timing(
                g, producer_timing_pools, rank, peers
            )
        available = defaultdict(list)
        for p in pool:
            for key, b in reference_sites[p["sha"], p["side"]]:
                available[key].append((p, b))
        for b in g["locations"]:
            selected = []
            seen = set()
            for p, site in available[placement_key(g, b)]:
                if p["sha"] in seen:
                    continue
                selected.append((p, site))
                seen.add(p["sha"])
                if len(selected) == 8:
                    break
            b["peers"] = [ref(p) for p, _ in selected]
            if (
                b["kind"] == TIMING_BUILDINGS[g["matchup"][0]][1]
                and b["n"] == 1
                and b["tick"] <= OPEN
                and (ours := nearer_second_hall(g, b)) is not None
            ):
                # Use the same distinct spatial peers as the site table. Never
                # turn a missing second hall into a main-side observation.
                g["second_hall"] = {
                    "nearer": ours,
                    "peers": [
                        {
                            "key": ref(p),
                            "nearer": closer,
                            "same": same_openings(g, p),
                        }
                        for p, site in selected
                        if (closer := nearer_second_hall(p, site)) is not None
                    ],
                }
            if len(selected) < 3:
                for key in ("same_openings", "same_map", "same_build", "pro"):
                    b.pop(key, None)
                continue
            b["same_openings"] = sum(same_openings(g, p) for p, _ in selected)
            b["same_map"] = sum(not rank(p)[2] for p, _ in selected)
            b["same_build"] = sum(not rank(p)[3] for p, _ in selected)
            b["pro"] = {
                k: round(sum(site[k] for _, site in selected) / len(selected), 2)
                for k in ("distance", "forward", "lateral", "faces", "chain")
            }


def placement_key(game, site):
    return (
        site["kind"],
        site["n"],
        site["tick"] <= OPEN,
        site["forward_proxy"],
        tuple(site["base"]) == tuple(game["home"]),
    )


def review(runtime, root, metadata, folder, jobs):
    code = hashlib.sha256()
    for name in ("layout_review", "wall_drills", "play_review"):
        code.update(Path(__file__).with_name(name + ".py").read_bytes())
    # Keep one replaceable summary per replay. A worker writes the
    # extractor revision into its cache file, so old code never accumulates
    # a separate copy of the whole corpus.
    cache = folder / "layout-cache"
    revision = code.hexdigest()[:16]
    sides, errors = read_games(runtime, root, metadata, cache, jobs, revision)
    attach(sides)
    return {"games": sides, "errors": errors, "requested": len(metadata)}


def activity(g, *, until=None):
    depots = g["depots"]
    contacts = g["contacts"]
    guards = g["guards"]
    if until is not None:
        depots = [d for d in depots if d["done"] <= until]
        contacts = [c for c in contacts if c[0] <= until]
        guards = [c for c in guards if c[0] <= until]
    switches = [
        down
        for depot in depots
        for t, down in depot["switches"]
        if until is None or t <= until
    ]
    # Keep raw numerators and exposure denominators. Zero exposure is
    # different from zero guards or zero toggles.
    return [
        len(depots),
        sum(switches),
        len(switches) - sum(switches),
        len(contacts),
        sum(not c[2] for c in contacts),
        len(guards),
        sum(bool(c[2]) for c in guards),
    ]


def exposed_peers(game, available, distinct):
    same = list(distinct(p for p in available if same_openings(game, p)))
    if len(same) >= 3:
        return same, "same_openings"
    selected = list(distinct(available))
    return selected, "wider" if len(selected) >= 3 else "sparse"


def match_geometry(game, ranked, distinct, geometry):
    """Compare the same observation window, even without enemy contact."""

    def summary(p):
        return geometry.get((p["sha"], p["side"]), {})

    result = {}
    for group, fields in (
        ("layout", ("touching_pair", "chain", "one_tile_gap")),
        ("depot", ("first_lower_adjacent",)),
    ):
        if summary(game).get(fields[0]) is None:
            continue
        available = [p for p in ranked if summary(p).get(fields[0]) is not None]
        selected, status = exposed_peers(game, available, distinct)
        result[group] = {
            "status": status,
            "us": {k: summary(game)[k] for k in fields},
            "peers": [[p["sha"], p["side"]] for p in selected],
            "pro": {
                k: sum(summary(p)[k] for p in selected) / len(selected) for k in fields
            }
            if status != "sparse"
            else {},
        }
        if group == "layout" and status != "sparse":
            # A repeated pair counts once per replay side. Keep the first
            # time our sites coexisted for a direct link into the replay.
            counts = Counter(key for p in selected for key in summary(p)["contacts"])
            result[group]["contacts"] = summary(game)["contacts"]
            result[group]["pro_contacts"] = {
                key: n / len(selected) for key, n in counts.items()
            }
    return result


def match_wall(game, ranked, distinct, observed, *, until):
    own = activity(game, until=until)
    result = {}
    for metric, exposure in WALL_EXPOSURE.items():
        if not own[exposure]:
            result[metric] = {"status": "no_sample", "peers": []}
            continue
        sampled = [p for p in ranked if observed[p["sha"], p["side"]][exposure]]
        selected, status = exposed_peers(game, sampled, distinct)
        result[metric] = {
            "status": status,
            "peers": [[p["sha"], p["side"]] for p in selected],
        }
    return result


def upload_window(runtime):
    """Bound game times by the last complete roster readback."""
    from scorecard import standings, utc_time

    snapshot = standings(runtime, snapshot={}) or {}
    at = utc_time(snapshot.get("at"))
    if not at or not snapshot.get("roster_size"):
        return {}
    return {
        "through": at.isoformat(),
        "since": {
            bot["name"]: start.isoformat()
            for bot in snapshot["bots"]
            if (start := utc_time(bot.get("updated"))) and start <= at
        },
    }


def cards(report):
    by_side = {(g["sha"], g["side"]): g for g in report["games"]}
    observed = {
        window: {key: activity(g, until=until) for key, g in by_side.items()}
        for window, until in WALL_WINDOWS.items()
    }
    games = []
    for g in report["games"]:
        if g["split"] != "ladder":
            continue
        game = {
            k: g[k]
            for k in (
                "name",
                "enemy",
                "matchup",
                "time",
                "key",
                "id",
                "outcome",
                "map",
                "opening",
                "against",
            )
        }
        for window, observations in observed.items():
            metrics = {}
            for metric, wall in g[window].items():
                status = wall["status"]
                means = []
                if status in {"same_openings", "wider"}:
                    peers = [observations[tuple(key)] for key in wall["peers"]]
                    means = [sum(c) / len(c) for c in zip(*peers)]
                metrics[metric] = {"status": status, "pro": means}
            game[window] = {"us": observations[g["sha"], g["side"]], "metrics": metrics}
        game["choices"] = g.get("choices", [])
        game["geometry"] = {
            group: {k: v for k, v in row.items() if k != "peers"}
            for group, row in g.get("geometry", {}).items()
        }
        game["timing"] = g.get("timing")
        game["second_hall"] = g.get("second_hall")
        game["timing_status"] = g.get("timing_status")
        producer = g.get("producer_timing")
        game["producer_timing"] = (
            {
                **{k: v for k, v in producer.items() if k != "peers"},
                "peer_count": len(producer["peers"]),
            }
            if producer is not None
            else None
        )
        game["producer_timing_status"] = g.get("producer_timing_status")
        game["sites"] = [
            [
                b["kind"],
                b["n"],
                b["tick"],
                b["distance"],
                b["forward"],
                b["faces"],
                int(b["chain"]),
                *(
                    b.get("pro", {}).get(k)
                    for k in ("distance", "forward", "faces", "chain")
                ),
                b.get("same_openings"),
                b.get("same_map"),
                len(b["peers"]),
            ]
            for b in g["locations"]
        ]
        games.append(game)
    return {
        "games": games,
        "uploads": report.get("uploads", {}),
        "errors": report["errors"],
        "requested": report["requested"],
        "training": len({g["sha"] for g in by_side.values() if g["split"] == "train"}),
        "unknown": dict(
            sum(
                (
                    Counter(g["unknown"])
                    for g in report["games"]
                    if g["split"] == "ladder"
                ),
                Counter(),
            )
        ),
    }


def publish(report, folder):
    info = cards(report)
    save(folder / "layouts.json", encode(report))
    html = Path(__file__).with_suffix(".html").read_text()
    save(folder / "layouts.html", html.replace("/*DATA*/", encode(info)))
    print(
        f"{len(info['games'])}/{info['requested']} ladder sides, {info['training']} training replays, {len(info['errors'])} errors"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path.home() / "sc2-local-arena/replay-review-867078a6",
    )
    parser.add_argument("--output", type=Path)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    folder = args.output or args.root / "situations"
    runtime = args.root.parent / "eval-loop/runtime"
    folder.mkdir(exist_ok=True, parents=True)
    index = args.root / "situations/index.json"
    # A rating refresh can leave the entire replay set unchanged.
    rows = json.loads(index.read_bytes())["games"]
    fingerprint = hashlib.sha256()
    for name in (
        "layout_review.py",
        "layout_choices.py",
        "layout_geometry.py",
        "layout_review.html",
        "wall_drills.py",
        "play_review.py",
        "maxout_manifest.py",
    ):
        fingerprint.update(Path(__file__).with_name(name).read_bytes())
    for split in ("train", "validation"):
        fingerprint.update((runtime / "pro-advisor" / f"{split}.json").read_bytes())
    for row in rows:
        fingerprint.update(
            encode(
                [
                    row.get(k)
                    for k in (
                        "stamp",
                        "id",
                        "name",
                        "time",
                        "key",
                        "enemy",
                        "outcome",
                        "build_tag",
                        "matchup",
                    )
                ]
            ).encode()
        )
    expected = {
        tuple(row)
        for row in json.loads((args.root / "coverage.json").read_bytes())["expected"]
    }
    fingerprint.update(encode(sorted(expected)).encode())
    uploads = upload_window(runtime)
    fingerprint.update(encode(uploads).encode())
    receipt = folder / "layouts.sha256"
    if (
        receipt.is_file()
        and receipt.read_text() == fingerprint.hexdigest()
        and all((folder / f"layouts.{ext}").is_file() for ext in ("html", "json"))
    ):
        print("Layout review is current")
        return 0
    report = review(runtime, args.root, rows, folder, args.jobs)
    report["uploads"] = uploads
    absent = expected - {(g["id"], g["name"]) for g in rows}
    report["errors"].extend(
        [match, name, "Awaiting replay review"] for match, name in sorted(absent)
    )
    report["requested"] += len(absent)
    publish(report, folder)
    save(receipt, "" if report["errors"] else fingerprint.hexdigest())
    return int(bool(report["errors"]))


if __name__ == "__main__":
    raise SystemExit(main())
