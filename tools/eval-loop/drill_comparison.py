"""Audit local SC2 drills against the reviewed replay pool, one contact at a time."""

import argparse
import hashlib
import json
import math
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import WORKERS
from interactions import STRIDE, Evidence, indexed_windows, sample_tick, signature
from mine_fights import ROSTER, position_samples
from play_review import clean, exclusion, parse, save
from replay_archive import OUTPUT, load
from situations import STATIC, hall_sites


def sources(play):
    inputs = play.parent.parent / "inputs"
    paths = list((inputs / "pro-packs").glob("*/*.SC2Replay"))
    reference = inputs / "reference.jsonl"
    if reference.is_file():
        paths.extend(
            Path(row["replay_path"])
            for line in reference.read_text().splitlines()
            if (row := json.loads(line))["pid"] == 1
        )
    return {
        "pro" + hashlib.sha256(p.read_bytes()).hexdigest(): p
        for p in paths
        if p.is_file()
    }


def extract(task):
    key, path = task
    effects = []

    def record(e):
        if not e["_event"].endswith(".SUnitBornEvent") or not e.get(
            "m_creatorAbilityName"
        ):
            return
        effects.append(
            [
                e["_gameloop"],
                e["m_controlPlayerId"],
                clean(e["m_creatorAbilityName"]),
                clean(e["m_unitTypeName"]),
                e["m_x"],
                e["m_y"],
            ]
        )

    game = parse(path, on_tracker_event=record)
    return key, {"build": game["build"], "events": effects}


def index_effects(play, keys, cache, workers):
    data = json.loads(cache.read_text()) if cache.is_file() else {}
    needed = set(keys) - data.keys()
    if needed:
        paths = sources(play)
        tasks = [(key, paths[key]) for key in sorted(needed) if key in paths]
        with ProcessPoolExecutor(workers) as pool:
            data.update(pool.map(extract, tasks))
        save(cache, json.dumps(data, separators=(",", ":")))
    return data


# Arena API identifiers, not replay ability links. Only compare abilities
# whose product the tracker names. A relay or a spawned child is not a cast.
EFFECTS = {
    "AdeptPhaseShift": 2544,
    "KD8Charge": 2588,
    "PurificationNovaTargeted": 2346,
    "ParasiticBomb": 2542,
    "BuildAutoTurret": 1764,
    "ForceField": 1526,
    "HallucinationPhoenix": 154,
}
RADIUS = 11
HALF = 120
# Compare combatants separately from workers. Sixteen miners should never
# swamp a missing defender or compensate for a different attacking army.
WORKER_NAMES = {s.lower() for s in WORKERS}
HALLS = {"nexus", "hatchery", "lair", "hive", "commandcenter", "orbitalcommand"}


# Match only known tracker spellings. Unknown prerequisites stay unverified.
UPGRADES = {
    "Blink": "BlinkTech",
    "Stim": "Stimpack",
    "CombatShield": "ShieldWall",
    "ConcussiveShells": "PunisherGrenades",
    "PsiStorm": "PsiStormTech",
    "GroovedSpines": "EvolveGroovedSpines",
    "MuscularAugments": "EvolveMuscularAugments",
    "CentrifugalHooks": "CentrificalHooks",
    "MetabolicBoost": "zerglingmovementspeed",
    "AdrenalGlands": "zerglingattackspeed",
    "ThermalLance": "ExtendedThermalLance",
    "ShadowStride": "DarkTemplarBlinkUpgrade",
    "ResonatingGlaives": "AdeptPiercingAttack",
    "DrillingClaws": "DrillClaws",
    "OverlordSpeed": "overlordspeed",
    "AdaptiveTalons": "DiggingClaws",
    "WarpGate": "WarpGateResearch",
    "AnionPulseCrystals": "PhoenixRangeUpgrade",
    "FluxVanes": "VoidRaySpeedUpgrade",
    **{
        f"{family}{i}": f"{family}Level{i}"
        for family in (
            "TerranInfantryWeapons",
            "TerranInfantryArmors",
            "ProtossGroundWeapons",
            "ProtossGroundArmors",
            "ProtossShields",
            "ZergMeleeWeapons",
            "ZergGroundArmors",
            "ZergMissileWeapons",
        )
        for i in range(1, 4)
    },
}


def unit(name):
    name = name.lower().replace("-", "")
    return {
        "helliontank": "hellbat",
        "swarmhostmp": "swarmhost",
        "thorahighimpactmode": "thorap",
        "lurker": "lurkermp",
    }.get(name, name)


def combat(roster):
    return Counter({n: c for n, c in roster.items() if n not in WORKER_NAMES | HALLS})


def roster(row, prefix):
    units = Counter()
    for name, count, *_ in row[prefix + "_units"]:
        units[unit(name)] += count
    for transport in row.get(prefix + "_loaded_transports", []):
        units[unit(transport["transport"])] += 1
        for name, count in transport["cargo"]:
            units[unit(name)] += count
    return units


def role(row):
    scoring = row.get("scoring_mode")
    if scoring == "mineral-defense" or row.get("use_main_base"):
        return "defend"
    if scoring == "worker-runby" or row.get("use_p2_main_base"):
        return "raid"
    return "field"


def trades(events, armies):
    """Report credited losses and evidence of units outside the snapshot."""
    losses = [Counter(), Counter()]
    absent = [set(), set()]
    for owner, victim, killer in events:
        if owner not in (1, 2) or not killer:
            continue
        losses[owner - 1][victim] += 1
        for i, name in ((owner - 1, victim), (2 - owner, killer)):
            if unit(name) not in armies[i]:
                absent[i].add(name)
    return {"losses": losses, "absent": [sorted(group) for group in absent]}


def local_context(game, positions, defenses, halls, tick, xy):
    local = {
        tag: (side, name)
        for tag, (side, name, ux, uy) in positions.items()
        if math.dist(xy, (ux, uy)) <= RADIUS
    }
    for b in defenses:
        if (
            b[5] is not None
            and b[5] <= tick
            and (b[6] is None or tick < b[6])
            and math.dist(xy, b[3:5]) <= RADIUS
        ):
            local.setdefault(b[7] if len(b) > 7 else tuple(b[:5]), (b[1], b[2]))
    armies = [
        Counter(unit(n) for side, n in local.values() if side == p) for p in (1, 2)
    ]
    bases = {
        b[1]
        for start, stop, b in halls
        if start <= tick < stop
        and (b[6] is None or tick < b[6])
        and math.dist(xy, b[3:5]) <= 12
    }
    upgrades = [
        sorted(
            {
                n
                for t, player, n in game.get("upgrades", [])
                if player == p
                and 0 < t <= tick
                and "→" not in n
                and not n.startswith("Spray")
            }
        )
        for p in (1, 2)
    ]
    return armies, sorted(bases), upgrades


def prior_pairs(key, game, pairs, counts):
    """Recover a local setup before an order, a kill or a change in separation."""
    samples = position_samples(game)
    defenses = [b for b in game["buildings"] if b[2] in STATIC]
    halls = list(hall_sites(game))
    seen = set()
    for e in pairs:
        movement = e["kind"] == "near"
        if movement:
            if not e["range"] or e["range"][1] == e["range"][2]:
                continue
        elif e["kind"] not in ("target", "kill"):
            continue
        prefix = "movement_" if movement else ""
        counts[prefix + "events"] += 1
        # The archive stores slot numbers. Only join after both full tags
        # supplied coordinates for exactly this loop in the pair index.
        paths = [{t: (x, y) for t, x, y in path} for path in e["before"]]
        tick = max(paths[0].keys() & paths[1].keys(), default=None)
        if tick is None or not 0 < e["loop"] - tick <= STRIDE:
            continue
        counts[prefix + "synchronized"] += 1
        a, b = [path[tick] for path in paths]
        if math.dist(a, b) > 2 * RADIUS:
            continue
        counts[prefix + "local"] += 1
        positions = samples.get(tick, {})
        p = e["side"]
        first, second = e["tags"]
        if positions.get(first >> 18) != (p, e["source"], *a) or positions.get(
            second >> 18
        ) != (3 - p, e["target"], *b):
            continue
        counts[prefix + "confirmed"] += 1
        identity = movement, tick, first, second
        if identity in seen:
            continue
        seen.add(identity)
        counts[prefix + "pair_samples"] += 1
        xy = tuple((i + j) / 2 for i, j in zip(a, b))
        armies, bases, upgrades = local_context(
            game, positions, defenses, halls, tick, xy
        )
        yield {
            "key": key,
            "players": game["names"],
            "map": game["map"],
            "patch": game["patch"],
            "loop": tick,
            "xy": xy,
            "armies": armies,
            "bases": bases,
            "upgrades": upgrades,
            "interaction": e,
        }


def prior_match(row, setups):
    """Keep this diagnostic independent of casualty sites and promotion scores."""
    own, enemy = (roster(row, prefix) for prefix in ("p1", "p2"))
    candidates = [
        scene
        for a in sorted(own)
        for b in sorted(enemy)
        for scene in setups.get((a, b), ())
    ]
    ours, theirs = combat(own), combat(enemy)
    matched = [
        s
        for score, _, _, s in match_drill(row, candidates)
        if score >= 2 / 3
        and ours.keys() <= s["our"].keys()
        and theirs.keys() <= s["enemy"].keys()
        and workers_present(row, s)
    ]
    if not matched:
        return None
    ready = [s for s in matched if not missing_upgrades(row, s)]
    best = (ready or matched)[0]
    return {
        "pairs": len(matched),
        "games": len({s["key"] for s in matched}),
        "frames": len({(s["key"], s["loop"]) for s in matched}),
        "example": best,
        "missing_upgrades": missing_upgrades(row, best),
    }


def contacts(key, game, effects, pairs=()):
    """Keep the old loss sites, then add disjoint interaction sites. Never invent a position from a kill."""
    if effects and game["build"] != effects["build"]:
        raise ValueError(f"{key}: mismatched effect index")
    events = defaultdict(list)
    creators = defaultdict(set)
    for e in pairs:
        if e["kind"] == "product":
            creators[e["loop"], e["target"], *e["xy"]].add(e["side"])
    for t, owner, ability, _, x, y in (effects or {}).get("events", []):
        if ability in EFFECTS and x is not None and y is not None:
            owners = creators.get((t, ability, x, y), set())
            if owner == 0 and len(owners) == 1:
                owner = next(iter(owners))
            events[((t + HALF) // (2 * HALF)) * 2 * HALF].append((owner, ability, x, y))
    losses = defaultdict(list)
    for t, owner, victim, x, y, killer, _ in game["kills"]:
        if owner in (1, 2) and killer:
            losses[((t + HALF) // (2 * HALF)) * 2 * HALF].append(
                (t, owner, victim, x, y, killer)
            )
    anchors = defaultdict(list)
    for e in pairs:
        anchors[sample_tick(e["loop"])].append(e)
    halls = list(hall_sites(game))
    defenses = [b for b in game["buildings"] if b[2] in STATIC]
    for tick, positions in position_samples(game).items():
        sites = []
        seeds = [("loss", None, *loss) for loss in losses.get(tick, ())]
        for e in sorted(
            anchors.get(tick, ()),
            key=lambda r: {"target": 0, "product": 1, "kill": 2, "near": 3}[r["kind"]],
        ):
            seeds.append((e["kind"], e, None, None, None, *e["xy"], None))
        for origin, pair, when, owner, victim, x, y, killer in seeds:
            xy = (x, y)
            if any(
                math.dist(xy, s["xy"]) < 32
                if origin == "loss"
                else math.dist(xy, s["xy"]) <= 2 * RADIUS
                for s in sites
            ):
                continue
            armies, bases, upgrades = local_context(
                game, positions, defenses, halls, tick, xy
            )
            if not all(armies):
                continue
            dead = [
                (who, n, k)
                for _, who, n, px, py, k in losses[tick]
                if math.dist(xy, (px, py)) <= RADIUS
            ]
            after = trades(
                (
                    (who, n, k)
                    for t, who, n, px, py, k in losses[tick]
                    if t >= tick and math.dist(xy, (px, py)) <= RADIUS
                ),
                armies,
            )
            workers = [
                sum(who == p and n in WORKERS for who, n, _ in dead) for p in (1, 2)
            ]
            nearby = [
                (p, a)
                for p, a, px, py in events[tick]
                if math.dist(xy, (px, py)) <= RADIUS
            ]
            sites.append(
                {
                    "key": key,
                    "year": game["year"],
                    "patch": game["patch"],
                    "map": game["map"],
                    "players": game["names"],
                    "loop": tick,
                    "loss_loop": when,
                    "xy": xy,
                    "armies": armies,
                    "bases": bases,
                    "upgrades": upgrades,
                    "worker_losses": workers,
                    "origin": origin,
                    "interaction": pair,
                    "loss": [owner, victim, killer] if when is not None else None,
                    "after": after,
                    "effects": nearby if effects else None,
                }
            )
        for site in sites:
            yield dict(
                site,
                parallel=1 + sum(math.dist(site["xy"], s["xy"]) >= 32 for s in sites),
            )


def perspective(site, side):
    a, b = side - 1, 2 - side
    bases = site["bases"]
    # A recorded worker casualty also identifies a raid away from a hall.
    defended = bases or [p for p in (1, 2) if site.get("worker_losses", (0, 0))[p - 1]]
    place = (
        "contested"
        if len(defended) > 1
        else "field"
        if not defended
        else "defend"
        if side in defended
        else "raid"
    )
    return dict(
        site,
        side=side,
        role=place,
        our=combat(site["armies"][a]),
        enemy=combat(site["armies"][b]),
    )


def dice(left, right):
    if not left or not right:
        return float(left == right)
    return (
        2
        * sum(min(n, right.get(k, 0)) for k, n in left.items())
        / (left.total() + right.total())
    )


def match_drill(row, scenes):
    ours, enemy = [combat(roster(row, p)) for p in ("p1", "p2")]
    want = role(row)
    results = []
    if not ours and not enemy:
        return []
    for scene in scenes:
        if scene["role"] != want:
            continue
        # Require a shared type on each populated side. A worker-only line
        # can match only a worker-only line. Empty field samples are not armies.
        if (not ours or not enemy) and want == "field":
            continue
        a = dice(ours, scene["our"])
        if not a:
            continue
        b = dice(enemy, scene["enemy"])
        if not b:
            continue
        same = (
            ours.keys() == scene["our"].keys() and enemy.keys() == scene["enemy"].keys()
        )
        results.append((min(a, b), same, a + b, scene))
    results.sort(key=lambda r: r[:3], reverse=True)
    return results


def recent_runs(folder, catalog):
    """Last scored candidate observation per unchanged drill, retaining its build."""
    from tactics import _verdict

    last = {}
    for path in sorted(folder.glob("*-drill/candidate/manifest.json"), reverse=True):
        if len(last) == len(catalog):
            break
        meta = json.loads(path.read_text())
        if meta["status"] != "complete":
            continue
        base = path.parent
        if not (set(meta["scenario_ids"]) - last.keys()) & catalog.keys():
            continue
        files = []
        for name in ("catalog", "report"):
            content = (
                base / ("catalog.json" if name == "catalog" else "arena.json")
            ).read_bytes()
            if hashlib.sha256(content).hexdigest() != meta[name + "_sha256"]:
                raise ValueError(f"{path}: changed {name}")
            files.append(json.loads(content))
        original = {r["id"]: r for r in files[0]["scenarios"]}
        report = files[1]
        for r in report["scenarios"]:
            sid = r["id"]
            if sid in last or sid not in catalog or original.get(sid) != catalog[sid]:
                continue
            result, _ = _verdict(report, r)
            if result not in ("win", "loss", "draw"):
                continue
            last[sid] = {
                "result": result,
                "revision": report["rev_id"],
                "run": base.parent.name,
                "verified": r.get("spell_verified"),
                "accepted": r.get("p1_ability_accepted"),
                "gated": r.get("spell_patch_gated"),
                "unconfirmed": r.get("spell_unconfirmed"),
            }
    return last


def cohort(play, keys, index, pair_dir=None, *, trace_pairs=False):
    paths = []
    evidence = Evidence()
    setups = defaultdict(lambda: defaultdict(list))
    setup_counts = Counter()
    counts = Counter()
    stats = Counter()
    coverage = Counter()
    effects = Counter()
    local_effects = Counter()
    samples = defaultdict(list)
    for key in keys:
        game = load(play, key)
        if exclusion(game):
            continue
        stats["games"] += 1
        races = [game["bases"][str(i)][0] for i in (1, 2)]
        raw = index.get(key)
        if raw:
            stats["with_effect_stream"] += 1
            effects.update(e[2] for e in raw["events"] if e[2] in EFFECTS)
        pairs = []
        if pair_dir:
            pairs, has_orders = indexed_windows(pair_dir, key, game, RADIUS)
            if has_orders is not None:
                counts["games"] += 1
                counts["with_commands"] += has_orders
        if trace_pairs:
            paths.extend(
                dict(
                    e,
                    key=key,
                    players=game["names"],
                    map=game["map"],
                    patch=game["patch"],
                )
                for e in pairs
                if len(e.get("separation", [])) == 2
            )
        for setup in prior_pairs(key, game, pairs, setup_counts):
            for side in (1, 2):
                sig = signature(setup["interaction"], side, unit)
                if not sig:
                    continue
                kind, a, b = sig
                scene = perspective(setup, side)
                if scene["role"] == "defend" and a not in WORKER_NAMES:
                    continue
                if scene["role"] == "raid" and b not in WORKER_NAMES:
                    continue
                if scene["role"] == "field" and (
                    a in WORKER_NAMES or b in WORKER_NAMES
                ):
                    continue
                matchup = races[side - 1] + "v" + races[2 - side]
                setups[matchup, kind == "distance"][a, b].append(scene)
        sites = list(contacts(key, game, raw, pairs))
        evidence.record(key, game, pairs, sites, unit, counts, RADIUS)
        for scene in sites:
            stats["origin_" + scene["origin"]] += 1
            stats["sites"] += 1
            stats["incomplete_sites"] += any(scene["after"]["absent"])
            stats["parallel_sites"] += scene["parallel"] > 1
            stats["worker_loss_sites"] += any(scene["worker_losses"])
            coverage.update({name: 1 for army in scene["armies"] for name in army})
            local_effects.update({a for _, a in scene["effects"] or []})
            stats["effect_sites"] += bool(scene["effects"])
            stats["outside_miner_roster"] += any(
                combat(army).keys() - set(ROSTER[r].values())
                for r, army in zip(races, scene["armies"])
            )
            for side in (1, 2):
                matchup = races[side - 1] + "v" + races[2 - side]
                samples[matchup].append(perspective(scene, side))
    return (
        samples,
        evidence,
        setups,
        {
            "prior_pairs": setup_counts,
            "interactions": counts,
            "paths": paths,
            "counts": stats,
            "products": effects,
            "local_effect_sites": local_effects,
            "unit_sides": coverage,
        },
    )


def missing_upgrades(row, scene):
    missing = []
    for prefix, side in [("p1", scene["side"]), ("p2", 3 - scene["side"])]:
        for u in row.get(prefix + "_upgrades", []):
            if UPGRADES.get(u, u) not in scene["upgrades"][side - 1]:
                missing.append(prefix + " " + u)
    return missing


def site_id(s):
    return (s["key"], s["loop"], *s["xy"])


def workers_present(row, scene):
    for prefix, side in [("p1", scene["side"]), ("p2", 3 - scene["side"])]:
        if (
            roster(row, prefix).keys() & WORKER_NAMES
            and not scene.get("worker_losses", (0, 0))[side - 1]
            and not scene["armies"][side - 1].keys() & WORKER_NAMES
        ):
            return False
    return True


def compare(row, group, covered):
    if row.get("scoring_mode") == "non-combat":
        return {"status": "non-combat"}
    if not group:
        return {"status": "no matchup sample"}
    options = match_drill(row, group)
    # The overlap score alone can call Roach vs Marine a match for
    # Ravager vs Bunker. Require every specified type on its own side.
    ours, enemy = [combat(roster(row, p)) for p in ("p1", "p2")]
    overlap = [s for score, _, _, s in options if score >= 2 / 3]
    typed = [
        s
        for s in overlap
        if ours.keys() <= s["our"].keys() and enemy.keys() <= s["enemy"].keys()
    ]
    close = [s for s in typed if workers_present(row, s)]
    covered.update(site_id(s) for s in close)
    ready = [s for s in close if not missing_upgrades(row, s)]

    status = "close" if close else "weak" if options else "no shared roster"
    res = {
        "status": status,
        "close_sites": len(close),
        "original_sites": sum(s["origin"] == "loss" for s in close),
        "direct_sites": sum(s["origin"] != "near" for s in close),
        "without_missing_actors": sum(not any(s["after"]["absent"]) for s in close),
        "overlap_sites": len(overlap),
        "typed_sites": len(typed),
        "upgrades_supported": len(ready),
        "worker_loss_sites": sum(any(s["worker_losses"]) for s in close),
        "close_games": len({s["key"] for s in close}),
        "exact_types": any(types for _, types, _, _ in options),
        "exact_counts": any(s["our"] == ours and s["enemy"] == enemy for s in close),
        "parallel_sites": sum(s["parallel"] > 1 for s in close),
    }
    if options:
        scene = (ready or close or typed or [options[0][-1]])[0]
        score = min(dice(ours, scene["our"]), dice(enemy, scene["enemy"]))
        res.update(
            best=scene,
            workers_present=workers_present(row, scene),
            similarity=round(score, 4),
            missing_upgrades=missing_upgrades(row, scene),
            missing_our=sorted(ours.keys() - scene["our"].keys()),
            missing_enemy=sorted(enemy.keys() - scene["enemy"].keys()),
        )
    # Neutral products (e.g. Force Fields) don't identify the caster.
    for ability, raw in EFFECTS.items():
        if raw not in row.get("expected_abilities", []):
            continue
        observable = [s for s in close if s["effects"] is not None]
        observed = [s for s in observable if (s["side"], ability) in s["effects"]]
        res.setdefault("effects", {})[ability] = {
            "observed": len(observed),
            "checked": len(observable),
            "neutral": sum((0, ability) in s["effects"] for s in observable),
            "example": observed[0] if observed else None,
        }
    return res


def audit(catalog, play, index, runs, pair_dir=None):
    keys = {
        r["key"]: r["year"]
        for r in json.loads((play / "players.json").read_text())["rows"]
    }
    latest = recent_runs(runs, catalog) if runs else {}
    result = {"drills": {}, "cohorts": {}}
    for sid, row in catalog.items():
        result["drills"][sid] = {
            "matchup": row["our_race"][0] + "v" + row["enemy_race"][0],
            "category": row["category"],
            "role": role(row),
            "terrain": row.get("terrain"),
            "our": roster(row, "p1"),
            "enemy": roster(row, "p2"),
            "expected": row.get("expected_abilities", []),
            "expected_effects": [
                name
                for name, ability in EFFECTS.items()
                if ability in row.get("expected_abilities", [])
            ],
            "local": latest.get(sid),
            "our_upgrades": row.get("p1_upgrades", []),
            "enemy_upgrades": row.get("p2_upgrades", []),
        }
    for label, years in (("recent", (2025, 2026)), ("2024", (2024,))):
        group, evidence, setups, stats = cohort(
            play,
            sorted(k for k, y in keys.items() if y in years),
            index,
            pair_dir,
            trace_pairs=label == "recent",
        )
        result["cohorts"][label] = stats
        stats["matchups"] = {m: len(sites) for m, sites in group.items()}
        covered = set()
        for sid, row in catalog.items():
            item = result["drills"][sid]
            item[label] = compare(row, group.get(item["matchup"], []), covered)
            if item[label]["status"] != "non-combat":
                item[label].update(evidence.lookup(item, WORKER_NAMES, HALLS))
                item[label]["setup"] = prior_match(row, setups[item["matchup"], False])
                item[label]["movement_setup"] = prior_match(
                    row, setups[item["matchup"], True]
                )
        stats["counts"]["covered_sites"] = len(covered)
        unsampled = Counter()
        examples = {}
        for scenes in group.values():
            for site in scenes:
                if site_id(site) in covered:
                    continue
                for player, name in set(site["effects"] or []):
                    if player != site["side"]:
                        continue
                    unsampled[name] += 1
                    if (
                        name not in examples
                        or site["parallel"] > examples[name]["parallel"]
                    ):
                        examples[name] = site
        stats["uncovered_effect_sites"] = unsampled
        stats["examples"] = examples
    if pair_dir:
        from pair_followup import add_followups

        add_followups(result, pair_dir, play)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument(
        "--catalog",
        type=Path,
        default=Path(__file__).resolve().parents[1] / "arena-scenarios.json",
    )
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--runs", type=Path)
    parser.add_argument("--workers", type=int, default=2)
    args = parser.parse_args()
    args.out.mkdir(exist_ok=True, parents=True)
    catalog = {r["id"]: r for r in json.loads(args.catalog.read_text())["scenarios"]}
    keys = {
        r["key"] for r in json.loads((args.play / "players.json").read_text())["rows"]
    }
    index = index_effects(args.play, keys, args.out / "effects.json", args.workers)
    from pair_events import index_games

    pair_dir = args.out / "pairs"
    if any(not (pair_dir / (key + ".json")).exists() for key in keys):
        paths = sources(args.play)
        index_games(
            pair_dir, {k: paths[k] for k in sorted(keys) if k in paths}, args.workers
        )
    result = audit(catalog, args.play, index, args.runs, pair_dir)
    save(args.out / "comparison.json", json.dumps(result, indent=2, sort_keys=True))
    for label, stats in result["cohorts"].items():
        print(label, stats["counts"])
        print(Counter(r[label]["status"] for r in result["drills"].values()))


if __name__ == "__main__":
    main()
