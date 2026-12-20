"""Follow selected defenders from live proposals to the attacker's next target."""

import argparse
import gzip
import hashlib
import json
import math
import shutil
from collections import Counter
from pathlib import Path

from mine_defense import player_frames
from mine_exposure import ATTACK
from observe_workers import BUILD
from pair_vision import STEP, visible
from play_review import parse, save

MOVE = {16, 3794}


def targets(units):
    """Only a visible opponent targeted by the player's active attack."""
    result = {}
    for tag, actor in units.items():
        if actor[1] or not actor[14]:
            continue
        ability, victim = actor[14][0]
        other = units.get(victim)
        if ability in ATTACK and visible(other) and other[1]:
            result[tag] = victim
    return result


def actors(row):
    return {u["tag"]: u for u in row["ally"]}


def read_game(folder):
    """A single completed drill, both observations and exactly one nonempty trace."""
    (replay,) = folder.glob("*/replays/*.SC2Replay")
    trial = replay.parent.parent
    (path,) = (p for p in trial.glob("stream.p1.orders.*.jsonl") if p.stat().st_size)
    record = json.loads((trial / "stream.jsonl").read_text())
    game = parse(replay)
    start = record["start_loop"]
    stop = game["end"] - 1
    if record["id"] != trial.name or game["names"] != [record["bot"], record["p2_bot"]]:
        raise ValueError(f"wrong replay or side at {folder}")
    sides = []
    for side, root in enumerate((folder, folder / "attacker"), 1):
        frames = player_frames(root, replay, game["build"], stop, side=side)
        if not frames:
            raise ValueError(f"missing player {side} capture")
        sides.append({t: {u[0]: u for u in units} for t, units in frames.items()})
    with path.open() as stream:
        rows = [json.loads(line) for line in stream]
    validate(rows, sides[0], start, start + record["elapsed_frames"])
    return rows, {t: targets(units) for t, units in sides[1].items()}, sides[0]


def validate(rows, frames, start, end):
    ticks = [row["frame"] for row in rows]
    if (
        not ticks
        or end - max(frames) > 2 * STEP
        or ticks != list(range(start, min(end, max(frames) + STEP), STEP))
    ):
        raise ValueError("incomplete or overlapping drill trace")
    for row in rows:
        if row["event"] != "orders" or (row["frame"] > start and row["reset"]):
            raise ValueError("unexpected trace boundary")
        for u in row["ally"]:
            v = frames[row["frame"]].get(u["tag"])
            orders = [[o["ability"], o["target"]] for o in u["observed"]["orders"]]
            if not v or v[1] or orders != v[14]:
                raise ValueError(f"trace and defender orders differ at {row['frame']}")


def delivery(row, tag):
    """Record transformations separately. A changed point is still a move."""
    stages = {}
    for stage in ("proposal", "admitted", "wire"):
        moves = [
            c
            for c in row[stage]
            if tag in c["tags"] and c["ability"] in MOVE and not c["queue"]
        ]
        if len(moves) > 1:
            return "ambiguous", stages
        if not moves:
            return f"no {stage} move", stages
        stages[stage] = moves[0]["point"]
    result = moves[0]["result"]
    if type(result) is not int:
        return "unknown response", stages
    return ("accepted" if result == 1 else "rejected"), stages


def active(unit):
    orders = unit["observed"]["orders"]
    return orders[0]["ability"] if orders else 0


def follow_switch(rows, units, pressure, i, tag, enemy):
    """Use the first cooldown increase as a firing proxy. Never bridge a gap."""
    for j in range(i + 1, len(rows)):
        if pressure[rows[j]["frame"]].get(enemy) != tag:
            break
        if tag not in units[j] or tag not in units[j - 1]:
            break
        before, after = (units[k][tag]["observed"]["cooldown"] for k in (j - 1, j))
        if before is False or after is False:
            break
        if after > before:
            return rows[j]["frame"]
    return None


def switches(rows, units, pressure, i, tag, attackers):
    """Stop at a new command, interrupted movement or loss of the original target."""
    peers = {t for s in rows[i]["squads"] if tag in s["tags"] for t in s["tags"]}
    following = set(attackers)
    result = []
    for j in range(i + 1, len(rows)):
        if not following or tag not in units[j] or active(units[j][tag]) not in MOVE:
            break
        tick = rows[j]["frame"]
        for enemy in sorted(following):
            victim = pressure[tick].get(enemy)
            if victim == tag:
                continue
            following.remove(enemy)
            if victim in peers and victim in units[j]:
                result.append(
                    {
                        "frame": tick,
                        "enemy": enemy,
                        "teammate": victim,
                        "cooldown_rise": follow_switch(
                            rows, units, pressure, j, victim, enemy
                        ),
                    }
                )
        if any(tag in c["tags"] and not c["queue"] for c in rows[j]["wire"]):
            break
    return result


def review(rows, pressure, defenders, unit):
    """Start from a live target lock. Count one move decision per unit and frame."""
    units = [actors(row) for row in rows]
    events = []
    seen = {}
    locks = {}
    for i, row in enumerate(rows):
        tick = row["frame"]
        # Work backwards only through uninterrupted observations. Sight here
        # is player vision, which can also come from a scouting teammate.
        seen = {
            t: seen.get(t, tick)
            for t, u in defenders[tick].items()
            if u[1] and visible(u)
        }
        locks = {pair: locks.get(pair, tick) for pair in pressure[tick].items()}
        for tag, actor in units[i].items():
            if actor["type"] != unit:
                continue
            attackers = sorted(
                t for t, target in pressure[tick].items() if target == tag
            )
            if not attackers:
                continue
            moves = [
                c
                for c in row["proposal"]
                if tag in c["tags"] and c["ability"] in MOVE and not c["queue"]
            ]
            if not moves:
                continue
            status, points = delivery(row, tag)
            leads = [
                {
                    "enemy": t,
                    "visible_since": seen.get(t),
                    "targeted_since": locks[t, tag],
                }
                for t in attackers
            ]
            pos = defenders[tick][tag][3:5]
            displacement = None
            obs = None
            changes = []
            if i + 1 < len(rows):
                after = defenders[rows[i + 1]["frame"]]
                if tag in after:
                    end = after[tag][3:5]
                    displacement = math.dist(pos, end)
                    for lead in leads:
                        enemy = lead["enemy"]
                        if enemy in seen and visible(after.get(enemy)):
                            gap = math.dist(pos, defenders[tick][enemy][3:5])
                            lead["gap"] = gap
                            lead["gap_change"] = math.dist(end, after[enemy][3:5]) - gap
                nxt = units[i + 1].get(tag)
                if nxt:
                    obs = active(nxt)
                if status == "accepted" and obs in MOVE:
                    changes = switches(rows, units, pressure, i, tag, attackers)
            events.append(
                {
                    "frame": tick,
                    "tag": tag,
                    "hp": actor["hp"],
                    "position": pos,
                    "displacement": displacement,
                    "cooldown": actor["observed"]["cooldown"],
                    "attackers": leads,
                    "points": points,
                    "active_before": active(actor),
                    "source": [m["source"] for m in moves],
                    "delivery": status,
                    "next_ability": obs,
                    "switches": changes,
                }
            )
    return events


def path_game(folder, mid, events):
    (replay,) = folder.glob("*/replays/*.SC2Replay")
    moves = {}
    for event in events:
        if event["delivery"] == "accepted" and event["points"]["wire"]:
            moves.setdefault(str(event["frame"]), []).append(
                ["move", event["tag"], event["points"]["wire"]]
            )
    return replay, {
        "mid": mid,
        "sha": hashlib.sha256(replay.read_bytes()).hexdigest(),
        "side": 1,
        "capture_forces": True,
        "moves": moves,
        "sample_ticks": sorted(map(int, moves)),
    }


def stage_paths(dest, folders, cases):
    games = []
    for mid, folder in enumerate(folders):
        replay, game = path_game(folder, mid, cases[folder.name])
        if game["moves"]:
            games.append((replay, game))
    if not games:
        raise ValueError("no accepted point moves")
    src = dest / "in"
    src.mkdir(parents=True)
    (dest / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), src)
    for replay, game in games:
        shutil.copy(replay, src / f"{game['mid']}.SC2Replay")
    save(src / "contacts.json", json.dumps({"games": [g for _, g in games]}))


def attach_paths(root, folder, mid, events):
    _, game = path_game(folder, mid, events)
    if not game["moves"]:
        return
    with gzip.open(root / "out" / f"{mid}.json.gz") as stream:
        doc = json.load(stream)
    if (
        doc["game"] != game
        or doc["build"] != BUILD
        or [f["tick"] for f in doc["frames"]] != game["sample_ticks"]
    ):
        raise ValueError("mismatched move capture")
    by_actor = {(e["frame"], e["tag"]): e for e in events}
    for frame in doc["frames"]:
        tick = frame["tick"]
        commands = game["moves"][str(tick)]
        for (_, tag, _), distance in zip(commands, frame["distances"], strict=True):
            by_actor[tick, tag]["path_distance"] = distance


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("folders", type=Path, nargs="+")
    parser.add_argument("--unit", required=True)
    paths = parser.add_mutually_exclusive_group()
    paths.add_argument("--stage-paths", type=Path)
    paths.add_argument("--paths", type=Path)
    args = parser.parse_args()
    cases = {}
    replays = set()
    for mid, folder in enumerate(args.folders):
        if folder.name in cases:
            parser.error("duplicate trial name")
        (replay,) = folder.glob("*/replays/*.SC2Replay")
        sha = hashlib.sha256(replay.read_bytes()).hexdigest()
        if sha in replays:
            parser.error("duplicate replay")
        replays.add(sha)
        events = review(*read_game(folder), args.unit)
        if args.paths:
            attach_paths(args.paths, folder, mid, events)
        cases[folder.name] = events
        success = [e for e in events if e["delivery"] == "accepted"]
        changes = [c for e in events for c in e["switches"]]
        print(
            folder.name,
            dict(Counter(e["delivery"] for e in events)),
            "next",
            dict(Counter(e["next_ability"] for e in success)),
            "zero paths",
            sum(e.get("path_distance") == 0 for e in success)
            if args.paths
            else "unmeasured",
            "switches",
            len(changes),
            "cooldown rises",
            sum(c["cooldown_rise"] is not None for c in changes),
        )
    if args.stage_paths:
        stage_paths(args.stage_paths, args.folders, cases)
    save(args.output, json.dumps({"unit": args.unit, "trials": cases}, indent=2))


if __name__ == "__main__":
    main()
