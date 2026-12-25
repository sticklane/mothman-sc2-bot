"""Score frozen pro order frequencies on captured pre-command SC2 observations."""

import argparse
import json
from collections import Counter, defaultdict
from math import dist
from pathlib import Path

from clips import _streams
from drill_orders import observation
from guard_focus import load_capture
from map_orders import MOBILE, features, landmarks, normalize_unit, probabilities, zone
from native_opening import sha256
from pair_events import extract


def freeze(weights):
    """Duel setup time is arbitrary. Pool the coarse prior over all game phases."""
    prior = defaultdict(Counter)
    table = {}
    for task, key, counts, games in weights:
        if task != "order":
            continue
        if len(key) == 2:
            prior[key[0]].update(counts)
        elif len(key) == 5:
            table[tuple(key)] = Counter(counts), games
        else:
            raise ValueError("unexpected order features")
    if not prior or not table:
        raise ValueError("missing order weights")
    return prior, table


def forecast(model, matchup, name, location, previous, nearby):
    prior, table = model
    _, key = features(
        "order", matchup, name, None, previous, None, nearby, {"location": location}
    )
    ref, games = table.get(key, (None, 0))
    base = prior.get(matchup)
    if not base or not ref or games < 5:
        return None
    probs = probabilities(ref, base)
    return {
        "predicted": max(probs, key=lambda k: (probs[k], k)),
        "baseline": base.most_common(1)[0][0],
        "target_probability": probs.get("target", 0),
        "games": games,
    }


def history(log, enemies):
    by_actor = defaultdict(list)
    for tick, ability, code, tags, target, *_ in sorted(log, key=lambda c: c[0]):
        if code != 1:
            continue
        if isinstance(target, int) and ability in (1, 23, 3674):
            kind = "target" if target in enemies(tick) else None
        elif isinstance(target, list):
            kind = {
                1: "move",
                16: "move",
                23: "attack",
                3674: "attack",
                1442: "blink",
                3687: "blink",
            }.get(ability)
        else:
            kind = "hold" if ability == 18 else None
        if kind:
            for tag in tags:
                by_actor[tag].append((tick, kind))
    return by_actor


def window(commands, tick):
    """SC2 observations precede commands on the same loop."""
    previous = "unknown"
    for at, kind in commands:
        if tick - 90 <= at < tick:
            previous = kind
        if tick <= at < tick + 90:
            return previous, kind, at
    return previous, None, None


def sample(path, model, step):
    from s2clientprotocol import sc2api_pb2 as sc

    wire, frames, _ = load_capture(path, step)
    (row,) = json.loads(path.read_bytes())["scenarios"]
    replay = next((path.parent / "replays").glob("*.SC2Replay"))
    with _streams(replay) as (archive, _, proto):
        units = extract(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            (),
        )["units"]
    sites = landmarks(units)
    if (
        any(not team or team[0][0] != 0 for team in sites.values())
        or sites[1][0][1] == sites[2][0][1]
    ):
        raise ValueError("missing distinct start locations")
    # Use spawn locations only. Later replay construction would reveal hidden information.
    sites = {side: team[:1] for side, team in sites.items()}
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    names = {u.unit_id: normalize_unit(u.name) for u in catalog.units}
    matchup = row["race"][0] + "v" + row["enemy_race"][0]

    def visible(tick):
        obs = observation({"path": wire, "side": 1}, tick).observation
        return {
            u.tag: u
            for u in obs.raw_data.units
            if u.alliance == 4 and u.display_type == 1
        }

    orders = history(row["p1_command_log"], visible)
    stride = ((90 + step - 1) // step) * step
    rows = []
    for tick in range(row["start_loop"], row["end_loop"] - 89, stride):
        enemies = [
            (u.pos.x, u.pos.y)
            for u in visible(tick).values()
            if names.get(u.unit_type) in MOBILE
        ]
        for tag, actor in frames[tick].items():
            name = names[actor.unit_type]
            if name not in MOBILE:
                continue
            point = (actor.pos.x, actor.pos.y)
            location = zone(point, 1, tick, sites)
            nearby = any(dist(point, p) <= 12 for p in enemies)
            previous, actual, at = window(orders[tag], tick)
            prediction = forecast(model, matchup, name, location, previous, nearby)
            rows.append(
                {
                    "tick": tick,
                    "tag": tag,
                    "unit": name,
                    "zone": location,
                    "nearby": nearby,
                    "previous": previous,
                    "actual": actual,
                    "at": at,
                    "forecast": prediction,
                }
            )
    return {
        "scenario": row["id"],
        "bot": row["p1_bot"],
        "matchup": matchup,
        "replay": sha256(replay),
        "samples": rows,
    }


def score(games):
    if len({g["replay"] for g in games}) != len(games):
        raise ValueError("duplicate duel replay")
    samples = [s for g in games for s in g["samples"]]
    known = [s for s in samples if s["actual"]]
    scored = [s for s in known if s["forecast"]]
    return {
        "games": len(games),
        "samples": len(samples),
        "known": len(known),
        "scored": len(scored),
        "correct": sum(s["actual"] == s["forecast"]["predicted"] for s in scored),
        "baseline": sum(s["actual"] == s["forecast"]["baseline"] for s in scored),
        "direct": sum(s["actual"] == "target" for s in scored),
        "expected_direct": sum(s["forecast"]["target_probability"] for s in scored),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("arena", nargs="+", type=Path)
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    if args.step <= 0:
        parser.error("step must be positive")
    digest = sha256(args.weights)
    model = freeze(json.loads(args.weights.read_bytes()))
    games = [sample(p, model, args.step) for p in args.arena]
    if sha256(args.weights) != digest:
        raise ValueError("weights changed while scoring")
    print(json.dumps({"weights": digest, "summary": score(games), "duels": games}))


if __name__ == "__main__":
    main()
