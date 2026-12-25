"""Compare allied deaths with enemy kills and nearby orders in professional games."""

import argparse
import gzip
import json
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from math import dist
from pathlib import Path

from friendly_fire import SOURCES, VERSION, report
from interactions import form
from map_orders import AIRBORNE, MOBILE, positions, pro_games
from play_review import OMIT, save


def index(tag):
    number, recycle = map(int, tag.split("."))
    return (number << 18) | recycle


def incidents(data, friendly):
    """Group deaths credited to one weapon on one loop. Do not infer unobserved shots."""
    groups = defaultdict(lambda: [[], []])
    for tick, side, name, x, y, source, actor, tag, _ in friendly:
        groups[tick, side, source, index(actor)][0].append((name, index(tag), x, y))
    for tick, event, owner, actor, tag, x, y, _ in data["events"]:
        if event != "kill":
            continue
        shooter = data["units"].get(str(actor))
        victim = data["units"].get(str(tag))
        if not shooter or not victim or shooter[0] != owner:
            continue
        source = form(shooter, tick)
        name = form(victim, tick)
        if source in SOURCES and name not in OMIT and not name.endswith("Dummy"):
            groups[tick, owner, source, actor][1].append((name, tag, x, y))
    return groups


def choices(data, orders):
    """Look for an alternate of the same type near the ordered target.
    Sampled positions only approximate proximity and cannot establish a legal shot.
    """
    frames = positions(data)
    seen = set()
    units = data["units"]
    for tick, side, tags, kind, target, _ in orders:
        sample = tick // 240 * 240
        if kind != "target" or tick - sample > 45 or (sample, side, target) in seen:
            continue
        guns = {
            k
            for k in tags
            if str(k) in units and form(units[str(k)], tick) == "SiegeTankSieged"
        }
        if not guns:
            continue
        frame = frames.get(sample, {})
        dest = frame.get(target)
        if not dest or dest[0] == side or dest[1] not in MOBILE or dest[1] in AIRBORNE:
            continue
        seen.add((sample, side, target))
        location = dest[2:]
        friends = [
            v[2:]
            for k, v in frame.items()
            if v[0] == side
            and k not in guns
            and v[1] in MOBILE
            and v[1] not in AIRBORNE
        ]
        others = [
            v[2:]
            for k, v in frame.items()
            if v[0] == dest[0]
            and v[1] == dest[1]
            and k != target
            and dist(v[2:], location) <= 6
        ]
        if not friends or not others:
            continue
        gaps = [min(dist(p, ally) for ally in friends) for p in [location, *others]]
        if min(gaps) <= 1.5 < max(gaps):
            yield {
                "tick": tick,
                "age": tick - sample,
                "side": side,
                "unit": dest[1],
                "near": gaps[0] <= 1.5,
                "fraction": sum(g <= 1.5 for g in gaps) / len(gaps),
                "gaps": gaps,
            }


def analyze(runtime):
    path = runtime / "play/friendly.sqlite"
    totals = defaultdict(Counter)
    examples = []
    alternatives = []
    games = 0
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        for sha, sides, data, commands in pro_games(runtime):
            raw = db.execute(
                "select data from records where version=? and sha=?", (VERSION, sha)
            ).fetchone()
            if not raw or raw[0] is None:
                raise ValueError(f"No friendly tracker for {sha}")
            one, two, friendly = report(json.loads(raw[0]))
            matchup = {side: mu for side, mu, *_ in sides}
            games += 1
            for side, seen in enumerate((one, two), 1):
                for weapon in seen:
                    totals[matchup[side], weapon]["player_games"] += 1
            if not one and not two:
                continue
            with gzip.open(commands) as stream:
                orders = json.load(stream)
            if "SiegeTankSieged" in one or "SiegeTankSieged" in two:
                for example in choices(data, orders):
                    alternatives.append(
                        dict(example, sha=sha, matchup=matchup[example["side"]])
                    )
            by_actor = defaultdict(list)
            for at, player, tags, kind, target, point in orders:
                if kind not in ("move", "attack", "target", "hold"):
                    continue
                for tag in tags:
                    by_actor[tag].append((at, player, kind, target, point))
            for (tick, side, weapon, actor), (allies, enemies) in incidents(
                data, friendly
            ).items():
                stats = totals[matchup[side], weapon]
                stats.update(
                    events=1,
                    allies=len(allies),
                    enemies=len(enemies),
                    friendly_events=int(bool(allies)),
                    mixed=int(bool(allies and enemies)),
                )
                if weapon == "SiegeTankSieged":
                    prior = [
                        o
                        for o in by_actor[actor]
                        if 0 < tick - o[0] <= 45 and o[1] == side
                    ]
                    clicked = bool(
                        prior and max(prior, key=lambda r: r[0])[2] == "target"
                    )
                    stats["recent_direct"] += clicked
                    stats["recent_direct_friendly"] += int(clicked and bool(allies))
                if not allies:
                    continue
                orders_before = []
                for name, tag, x, y in allies:
                    stats["victim_" + name] += 1
                    moves = [
                        o
                        for o in by_actor[tag]
                        if o[1] == side and 0 < tick - o[0] <= 45
                    ]
                    if moves:
                        latest = max(moves, key=lambda r: r[0])
                        stats["victim_order_" + latest[2]] += 1
                        orders_before.append(latest)
                if len(allies) >= 2:
                    examples.append(
                        {
                            "sha": sha,
                            "matchup": matchup[side],
                            "tick": tick,
                            "source": weapon,
                            "allies": allies,
                            "enemies": enemies,
                            "orders": orders_before,
                        }
                    )
    return {
        "games": games,
        "counts": {
            mu + "/" + weapon: counts for (mu, weapon), counts in sorted(totals.items())
        },
        "examples": examples,
        "alternatives": alternatives,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    save(args.output, json.dumps(analyze(args.runtime), indent=2))
