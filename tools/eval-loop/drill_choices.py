"""Compare drill decisions with local pro evidence, retaining missing and contrary evidence."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import lru_cache
from pathlib import Path

from choice_contacts import (
    BLINK_SIGNALS,
    TECH,
    WINDOW,
    consequences,
    decode,
    evidence,
    positions,
    pro_index,
)
from choice_coverage import Coverage, signals
from choice_report import write_report
from clips import _streams
from drill_comparison import UPGRADES, dice, role, unit
from drill_gallery import TOOLS, arena, digest, save
from interactions import form
from league_practice import displaced_start
from pair_events import extract, tag


@lru_cache(maxsize=2)
def report(path):
    return {r["id"]: r for r in json.loads(path.read_text())["scenarios"]}


def detail(g):
    p = Path(g["report"])
    if p.name == "stream.jsonl":
        row = json.loads(p.read_text())
        p = p.with_name("duel.json")
        if p.exists():
            candidate = report(p).get(g["name"])
            if candidate and candidate.get("end_loop") == g["end"]:
                row.update(candidate)
    else:
        row = report(p)[g["name"]]
    if row["id"] != g["name"] or (
        row.get("end_loop")
        and (row["end_loop"] != g["end"] or row["start_loop"] != g["start"])
    ):
        raise ValueError("Recording/report mismatch: " + g["name"])
    return row


@lru_cache
def kinds():
    return {value: unit(name) for name, value in arena().UNIT_IDS.items()}


def decision_loop(row, fallback):
    """Delayed setup samples can identify a decision only from their own tick."""
    t = row.get("start_loop")
    if t is None:
        return fallback
    sample = (row.get("fight_snapshots") or {}).get("start") or {}
    if (
        row.get("concurrent")
        or sample.get("p2_source") != "owner"
        or sample.get("loop", t) <= t
    ):
        return t
    for key in ("p1", "p2"):
        observed = Counter(unit(u["type"]) for u in sample.get(key, []))
        planned = Counter(
            {unit(k): v for k, v in (row.get(key + "_start_types") or {}).items()}
        )
        if not planned or observed != planned:
            return t
    return sample["loop"]


def roster_tags(data, tick, side, army):
    """Recover membership only. A worker born before the attack may have moved."""
    matched = {
        k: unit(form(u, tick))
        for k, u in data["units"].items()
        if u[0] == side
        and u[1] <= tick
        and (u[5] is None or tick < u[5])
        and unit(form(u, tick)) in army
    }
    return set(matched) if Counter(matched.values()) == army else set()


def actors(row, fight, side, tick):
    """Only bind an API tag to a replay tag at the exact initial snapshot."""
    if fight:
        positions = fight["positions"][side - 1]
        tags = (fight.get("starting_tags") or [[], []])[side - 1]
        army = Counter(kinds().get(i, str(i)) for i, *_ in positions)
        if len(tags) != len(positions):
            return army, {}
        return army, {
            t & 0xFFFFFFFF: (kinds().get(i, str(i)), x, y)
            for t, (i, x, y) in zip(tags, positions)
        }
    key = f"p{side}"
    start = (row.get("fight_snapshots") or {}).get("start") or {}
    team = {
        u["tag"] & 0xFFFFFFFF: (unit(u["type"]), u["x"], u["y"])
        for u in start.get(key, [])
        if start.get("loop") == tick and start.get("p2_source") != "stale"
    }
    return Counter(
        {unit(k): v for k, v in (row.get(key + "_start_types") or {}).items()}
    ), team


def ability(row, fight):
    spec = fight["source"] if fight else row
    expected = spec.get("expected_abilities") or []
    if not expected:
        return None
    if fight:
        counts = fight.get("accepted_abilities")
        passed = (
            None
            if counts is None
            else sum(counts.values()) >= spec.get("min_expected_casts", 1)
        )
    else:
        counts = row.get("expected_ability_accepted")
        passed = row.get("spell_verified")
    return {
        "ids": expected,
        "accepted": counts,
        "passed": passed,
        "patch_gate": bool(row.get("spell_patch_gated")),
    }


def front_end(row, fight, end):
    if (
        fight
        and fight.get("end_loop") is not None
        and row.get("start_loop") is not None
    ):
        return min(end, row["start_loop"] + fight["end_loop"])
    return end


def availability(row, fight=None):
    """A sampled offer, a request and a successful receipt are different facts."""
    samples = row.get("p1_ability_windows")
    if not samples or row.get("start_loop") is None or row.get("end_loop") is None:
        return None
    tags = set((fight.get("starting_tags") or [[]])[0]) if fight else None
    if tags == set():
        return None
    end = front_end(row, fight, row["end_loop"])
    offered = defaultdict(set)
    unknown = known = 0
    for w in samples:
        if not row["start_loop"] <= w["loop"] <= end:
            continue
        for g in w["groups"]:
            actors = {a[0] for a in g["actors"]}
            if tags is not None:
                actors &= tags
            if not actors:
                continue
            if g["available"] is None:
                unknown += len(actors)
                continue
            known += len(actors)
            for ability_id in g["available"]:
                offered[ability_id].add(w["loop"])
    issued = defaultdict(Counter)
    targets = {v["command"]: v for v in row.get("p1_target_views", [])}
    targeting = Counter()
    for index, (tick, ability_id, result, actors, *_) in enumerate(
        row.get("p1_command_log", [])
    ):
        if row["start_loop"] <= tick <= end and (
            tags is None or tags.intersection(actors)
        ):
            issued[ability_id][str(result) if result is not None else "unknown"] += 1
            view = targets.get(index)
            if view and view["alliance"] == 4:
                targeting[
                    ability_id, view["display"], view["tile"], view["on_screen"], result
                ] += 1
    return {
        "enemy_targets": [
            {
                "ability": a,
                "display": d,
                "tile": t,
                "on_screen": on,
                "response": r,
                "orders": n,
            }
            for (a, d, t, on, r), n in targeting.items()
        ]
        if "p1_target_views" in row
        else None,
        "actor_samples": known,
        "missing": unknown,
        "offers": {str(k): [min(v), len(v)] for k, v in offered.items()},
        "receipts": {str(k): v for k, v in issued.items()},
    }


def later_samples(item, pts, orders, effects, teams, start, end, units=None):
    """Follow only the two original groups. No spawning reinforcements or borrowed tags."""
    if not all(teams) or orders is None:
        return
    for t, d in sorted(pts.items()):
        if t < start + (WINDOW if item["evidence"] else 1) or t + WINDOW > end:
            continue
        a, b = [
            {k: d[k][1:] for k in group if k in d and d[k][0] == side}
            for side, group in enumerate(teams, 1)
        ]
        if not a or not b:
            continue
        ev = evidence(a, b, [o for o in orders if t <= o[0] < t + WINDOW], 1)
        if ev["gap"] > 22:
            continue
        missing = []
        for group, located in zip(teams, (a, b)):
            missing.append(
                Counter(
                    unit(form(units[k], t))
                    for k in group
                    if k not in located
                    and k in units
                    and (units[k][5] is None or t < units[k][5])
                )
                if units is not None
                else None
            )
        yield dict(
            item,
            unlocated=missing,
            tick=t,
            start_offset=item.get("start_offset", 0) + t - start,
            window=WINDOW,
            own=Counter(u[0] for u in a.values()),
            enemy=Counter(u[0] for u in b.values()),
            evidence=ev,
            after=consequences(effects, t, 1, a, b),
        )


def local_file(task):
    g, plan = task
    row = detail(g)
    if row.get("win_type") == "invalid_setup" or displaced_start(row, plan):
        return []
    path = Path(g["replay"])
    if digest(path) != g["sha"]:
        raise ValueError("Replay changed: " + g["key"])
    with _streams(path) as (archive, h, protocol):
        tr = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        game = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        orders = decode(tr, game, h["m_version"]["m_baseBuild"])
    t = decision_loop(row, g["start"])
    # The API accepts commands on the observation tick. Replay orders occur
    # on the next loop. Exclude setup and everything after the fixed window.
    actions = (
        None
        if orders is None
        else [o for o in orders if t < o[0] <= min(t + WINDOW, g["end"])]
    )
    spawns = {}
    for e in tr:
        if (
            e["_event"].endswith(("SUnitBornEvent", "SUnitInitEvent"))
            and t - 12 <= e["_gameloop"] <= t
        ):
            spawns[tag(e)] = (
                e.get("m_controlPlayerId"),
                unit(e["m_unitTypeName"].decode()),
                e["m_x"],
                e["m_y"],
            )
    data = extract(tr, [], scenario=True)
    effects = data["events"]
    pts = positions(data)
    result = []
    fights = (row.get("concurrent") or {}).get("fights") or [None]
    for i, f in enumerate(fights):
        end = front_end(row, f, g["end"])
        teams = []
        for side in (1, 2):
            army, team = actors(row, f, side, t)
            if not army:
                army = Counter(
                    {unit(k): v for k, v in (g["p" + str(side)] or {}).items()}
                )
            if not team and t == row.get("start_loop"):
                xy = f["site"] if f else g["center"]
                if all(v is not None for v in xy):
                    nearby = {
                        k: u[1:]
                        for k, u in spawns.items()
                        if u[0] == side and u[1] in army and math.dist(u[2:], xy) <= 16
                    }
                    if Counter(v[0] for v in nearby.values()) == army:
                        team = nearby
            teams.append((army, team))
        (our, a), (enemy, b) = teams
        source = f["source"] if f else {}
        where = {"protect_workers": "defend", "kill_workers": "raid"}.get(
            source.get("objective"), role(plan or row)
        )
        ev = (
            evidence(
                a,
                b,
                [o for o in actions if o[0] <= end] if actions is not None else None,
                1,
            )
            if row.get("start_loop") is not None
            else None
        )
        item = {
            "key": g["key"],
            "name": g["name"],
            "front": i + 1 if f else None,
            "series": g["collection"],
            "rev": g.get("rev"),
            "match": g["race"][0] + "v" + g["enemy"][0],
            "role": where,
            "own": our,
            "enemy": enemy,
            "source": source.get("key"),
            "outcome": f["result"] if f else g["result"].lower(),
            "expected": ability(row, f),
            "availability": availability(row, f),
            "tick": t,
            "start_offset": t - g["start"],
            "evidence": ev,
            "start_verified": row.get("start_loop") is not None,
            "window": min(end - t, WINDOW),
            "end_reason": g.get("reason"),
            "noncombat": row.get("scoring_mode") == "non-combat",
            "parallel": len(g["fronts"]) > 1,
            "after": consequences(effects, t, 1, a, b)
            if ev and t + WINDOW <= end
            else None,
        }
        for p, side in [("p1", "own"), ("p2", "enemy")]:
            ids = row.get("applied_" + p + "_upgrade_ids")
            item[side + "_ids"] = ids
            item[side + "_upgrades"] = row.get(p + "_upgrades")
        result.append(item)
        members = (a, b)
        if not f and not ev and item["start_verified"]:
            members = (roster_tags(data, t, 1, our), roster_tags(data, t, 2, enemy))
        if all(members):
            result.extend(
                later_samples(
                    dict(item, phase="later"),
                    pts,
                    orders,
                    effects,
                    members,
                    t,
                    end,
                    data["units"],
                )
            )
    for item in result:
        item["active_fronts"] = sum(
            front_end(row, fight, g["end"]) > item["tick"] for fight in fights
        )
    return result


def local_index(gallery, output, jobs):
    rows = json.loads((gallery / "index.json").read_text())["clips"]
    catalog = {
        r["id"]: r
        for r in json.loads((TOOLS / "arena-scenarios.json").read_text())["scenarios"]
    }
    with (
        ProcessPoolExecutor(jobs) as pool,
        open(output, "w") as f,
        open(output.with_name("later.jsonl"), "w") as later,
    ):
        for i, fronts in enumerate(
            pool.map(local_file, ((g, catalog.get(g["name"])) for g in rows)), 1
        ):
            for r in fronts:
                (later if r.get("phase") else f).write(json.dumps(r) + "\n")
            if i % 100 == 0:
                print("drills", i, flush=True)


def compatible(drill, scene):
    """Do not borrow a charged Zealot's decision for an uncharged Zealot."""
    for p, field in [("own", "upgrades"), ("enemy", "opposing")]:
        for actors, uid, name in TECH:
            if actors.intersection(drill[p]):
                ids = drill[p + "_ids"]
                if ids is None or (uid in ids) != (name in scene[field]):
                    return False
        requested = drill[p + "_upgrades"]
        if requested is None:
            return False
        for u in requested:
            if UPGRADES.get(u, u) not in scene[field]:
                return False
    return True


def group(rows):
    idx = defaultdict(list)
    for game in rows:
        for scene in game["rows"]:
            scene.update({k: game[k] for k in ("key", "year", "patch")})
            idx[scene["match"], scene["role"]].append(scene)
    return idx


def neighbors(drill, scenes):
    """Rank by local rosters, never by a future action or its outcome."""
    if drill["noncombat"] or not drill["own"] or not drill["enemy"]:
        return
    own, enemy = [Counter(drill[k]) for k in ("own", "enemy")]
    for s in scenes:
        # Generated field cases carry their original replay in the ID,
        # including variants with an upgrade probe prefix.
        if drill.get("source") == s["key"] or f"contact-{s['key']}-" in drill.get("name", ""):
            continue
        if not own.keys() <= s["own"].keys() or not enemy.keys() <= s["enemy"].keys():
            continue
        score = min(dice(own, Counter(s["own"])), dice(enemy, Counter(s["enemy"])))
        if score >= 2 / 3:
            yield score, s


def outcomes(rows):
    """Counts are descriptive, conditioned on the available commands and roster."""
    pairs = [s["after"]["deaths"] for s in rows]
    return {
        "games": len(pairs),
        **{
            key: (
                [sum(r["after"][key][i] for r in rows) for i in (0, 1)]
                if all(key in r["after"] for r in rows) else None
            )
            for key in ("by_roster", "by_other", "by_unknown")
        },
        "own_deaths": sum(x for x, _ in pairs),
        "enemy_deaths": sum(y for _, y in pairs),
        "no_deaths": sum(x == y == 0 for x, y in pairs),
    }


def blink_decoded(drill, peers):
    # Older indexes lumped Blink in with unclassified orders.
    return all("blink_orders" in (r["evidence"] or {}) for r in [drill, *peers])


def action_comparison(drill, peers):
    if not peers:
        return {}
    local = signals(drill)
    result = {}
    actions = local.union(*(signals(s) for s in peers))
    if not blink_decoded(drill, peers):
        actions -= BLINK_SIGNALS
    for action in sorted(actions):
        seen = [s for s in peers if action in signals(s)]
        unseen = [s for s in peers if action not in signals(s)]
        result[action] = {
            "local": action in local,
            "seen": outcomes(seen),
            "unseen": outcomes(unseen),
        }
    return result


def review(drill, index, coverage=None):
    groups = defaultdict(dict)
    rejected = Counter()
    local = drill["evidence"]
    parallel = drill.get("active_fronts", 1 + drill["parallel"]) > 1
    for score, s in neighbors(drill, index.get((drill["match"], drill["role"]), ())):
        tech = compatible(drill, s)
        distance = (
            abs(local["gap"] - s["evidence"]["gap"])
            if local and s["evidence"]
            else math.inf
        )
        aligned = parallel == (s["parallel"] > 1) and distance <= 4
        if coverage is not None:
            coverage.observe(s, drill, tech, aligned, score, distance)
        if not tech:
            rejected["research"] += 1
            continue
        if not s["evidence"] or not s["evidence"]["selected"]:
            rejected["unknown_command"] += 1
            continue
        patch = s["patch"]
        game = s["key"]
        # One vote per game, per patch. Prefer the same concurrency, then
        # roster overlap. Selection is independent of which action won.
        rank = (
            parallel == (s["parallel"] > 1),
            distance <= 4,
            score,
            -distance,
            -s["t"],
        )
        if game not in groups[patch] or rank > groups[patch][game][0]:
            groups[patch][game] = (rank, s)
    result = []
    observed = local and local["selected"] and drill["window"] == WINDOW
    for patch, candidates in sorted(groups.items()):
        peers = [s for rank, s in candidates.values()]
        counts = Counter(a for s in peers for a in s["evidence"]["actions"])
        products = Counter(a for s in peers for a in s["after"]["products"])
        angles = sorted(
            s["evidence"]["arc"] for s in peers if s["evidence"]["arc"] is not None
        )
        n = len(peers)
        same = [s for s in peers if parallel == (s["parallel"] > 1)]
        close = [
            s for s in same if local and abs(local["gap"] - s["evidence"]["gap"]) <= 4
        ]
        decisions = action_comparison(drill, close) if observed else {}
        flags = []
        if observed and len(close) >= 5:
            # Diagnostics only. No reward for copying a frequent action.
            for action, summary in decisions.items():
                votes = summary["seen"]["games"]
                if (votes / len(close) >= 0.8 and not summary["local"]) or (
                    votes / len(close) <= 0.2 and summary["local"]
                ):
                    flags.append(
                        {
                            "action": action,
                            "local": summary["local"],
                            "pro": votes,
                            "games": len(close),
                        }
                    )
        result.append(
            {
                "patch": patch,
                "games": n,
                "actions": counts,
                "products": products,
                "arcs": angles,
                "same_concurrency": len(same),
                "aligned": len(close),
                "blink_decoded": blink_decoded(drill, close),
                "review": flags,
                "comparison": decisions,
                "examples": [
                    {
                        "game": s["key"],
                        "tick": s["t"],
                        "side": s["side"],
                        "xy": s["xy"],
                        "parallel": s["parallel"],
                        "year": s["year"],
                        "own": s["own"],
                        "enemy": s["enemy"],
                        "upgrades": s["upgrades"],
                        "opposing": s["opposing"],
                        "aligned": s in close,
                        "decisions": s["evidence"],
                        "participants": s.get("participants"),
                        "after": s["after"],
                    }
                    for s in peers
                ],
            }
        )
    return {
        "peers": result,
        "rejected": rejected,
        "comparable": bool(observed and result),
    }


def compare(out):
    with gzip.open(out / "pro.gz", "rt") as f:
        games = [json.loads(line) for line in f]
    index = group(games)
    coverage = Coverage()
    rows = list(map(json.loads, (out / "local.jsonl").read_text().splitlines()))
    for r in rows:
        r.update(review(r, index, coverage))
    later = list(map(json.loads, (out / "later.jsonl").read_text().splitlines()))
    for r in later:
        r.update(review(r, index, coverage))
    save(
        out / "review.json",
        {
            "games": len(games),
            "rows": rows,
            "later": later,
            "sources": [{k: v for k, v in g.items() if k != "rows"} for g in games],
        },
    )

    write_report(out, rows, later, games=games)
    coverage.write(out, games)
    print(
        "Games",
        len(games),
        "command streams",
        sum(bool(g.get("commands")) for g in games),
        "pro perspectives",
        sum(len(v) for v in index.values()),
    )
    print(
        "Drills",
        len({r["key"] for r in rows}),
        "fronts",
        len(rows),
        "with peers",
        sum(bool(r["peers"]) for r in rows),
        "comparable",
        sum(r["comparable"] for r in rows),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--gallery", type=Path, required=True)
    parser.add_argument("--play", type=Path, required=True)
    parser.add_argument(
        "--index",
        type=Path,
        required=True,
        help="drill_comparison output with pairs and effects",
    )
    parser.add_argument("--events", type=Path, help="game and tracker event cache")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    args.out.mkdir(exist_ok=True, parents=True)
    pro_index(args.play, args.index, args.events, args.out / "pro.gz", args.jobs)
    local_index(args.gallery, args.out / "local.jsonl", args.jobs)
    compare(args.out)


if __name__ == "__main__":
    main()
