"""Score a frozen pro motion model on simultaneous SC2 mining and combat drills."""

import argparse
import json
from collections import Counter
from math import dist
from pathlib import Path

from clips import _streams
from construction_contact import FIRST_PRODUCTION
from duel_advisor import command_pair, history
from expansion_raid import checked, groups, scenario
from formation_advisor import NAMES
from map_orders import MOBILE, contact, motion, zone
from motion_advisor import drill_rows, infer, metrics
from native_opening import sha256
from pair_events import extract
from pair_events import tag as tracker_tag
from play_review import save
from worker_risk import deaths, neighborhood, outcome

# The formation catalogue omits workers. The motion model includes them.
UNITS = NAMES | {45: "scv", 104: "drone", 84: "probe"}


def visible(frame):
    cells = dict(frame.get("enemy_cells", ()))
    return {u[0]: u for u in frame["units"] if u[1] and cells.get(u[0]) == 2}


def orders(frames, *, minerals=None):
    enemies = {f["tick"]: visible(f) for f in frames}
    log = [
        (f["tick"], c["ability"], c["code"], c["tags"], c.get("point") or c["target"])
        for f in frames
        for c in f["commands"]
    ]
    return history(log, enemies.get, minerals=minerals)


def position(actor, frame):
    return next(
        (u[3:5] for u in frame if u[0] == actor[0] and u[2] == actor[2] and not u[1]),
        None,
    )


def window(tick, frames, sites, commands, miners, away, *, worker_commands=None):
    """Only earlier points and this observation are inputs. Later events label them."""
    frame = frames[tick]
    allies = [
        (u[0], UNITS[u[2]], u[3:5])
        for u in frame["units"]
        if not u[1] and UNITS.get(u[2]) in MOBILE
    ]
    friends = [(tag, pos) for tag, _, pos in allies]
    opponents = [
        (UNITS[u[2]], u[3:5])
        for u in visible(frame).values()
        if UNITS.get(u[2]) in MOBILE
    ]
    for actor in frame["units"]:
        tag, enemy, kind, x, y = actor[:5]
        if enemy or (tag not in miners and tag not in away and kind != 48):
            continue
        point = x, y
        (_, previous, prior), (at, actual, _) = command_pair(
            commands.get(tag, ()), tick
        )
        here = zone(point, 1, tick, sites)
        past = position(actor, frames.get(tick - 240, {}).get("units", ()))
        future = position(actor, frames.get(tick + 240, {}).get("units", ()))
        local = contact(point, tag, friends, opponents)
        extra = {}
        if tag in miners and worker_commands is not None:
            (_, last, goal), (when, order, _) = command_pair(
                worker_commands.get(tag, ()), tick
            )
            extra["worker_command"] = {
                "previous": last,
                "prior_goal": zone(goal, 1, tick, sites) if goal is not None else None,
                "motion": motion(point, past, goal, 1, sites),
                "actual": order,
                "order_tick": when,
            }
        yield {
            **extra,
            "tick": tick,
            "tag": tag,
            "unit": UNITS[kind],
            "role": "miner" if tag in miners else "forward" if tag in away else "guard",
            "zone": here,
            "previous": previous,
            "prior_goal": zone(prior, 1, tick, sites) if prior is not None else None,
            "nearby": bool(local[3]),
            "contact": local,
            **(
                {"neighborhood": neighborhood(point, tag, allies, opponents)}
                if tag in miners
                else {}
            ),
            "motion": motion(point, past, prior, 1, sites),
            "actual": actual,
            "order_tick": at,
            "spatial": {"arrival": {"actual": zone(future, 1, tick, sites)}}
            if future is not None
            else {},
        }


def built_pool(tag, frames):
    """Require a matching accepted build and a new pool when the Drone disappears."""
    ability, structure, worker = FIRST_PRODUCTION["Zerg"]
    point = None
    for tick, frame in frames.items():
        for cmd in frame["commands"]:
            if tag in cmd["tags"] and cmd["code"] == 1:
                point = cmd["point"] if cmd["ability"] == ability else None
        if not point or tick + 4 not in frames:
            continue
        before = frame["units"]
        after = frames[tick + 4]["units"]
        if not any(
            u[:3] == [tag, False, worker] and dist(u[3:5], point) < 2 for u in before
        ):
            continue
        if any(u[0] == tag for u in after):
            continue
        return any(
            not u[1]
            and u[2] == structure
            and u[3:5] == point
            and all(v[0] != u[0] for v in before)
            for u in after
        )
    return False


def labeled_windows(host, frames, sites, miners, away, start, worker):
    side = host["player_id"]
    end = host["end_tick"]
    final = {u[0] for u in frames[end]["units"] if not u[1]}
    commands = orders(frames.values())
    with _streams(Path(host["replay_path"])) as (archive, _, proto):
        events = list(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        tracker = extract(events, ())
        minerals = {
            tracker_tag(e)
            for e in events
            if "MineralField" in str(e.get("m_unitTypeName", ""))
        }
    worker_commands = orders(frames.values(), minerals=minerals)
    # The API tag includes high bits absent from the tracker. Keep recycle bits.
    killed = deaths(tracker["events"])
    killers = {
        victim: tracker["units"].get(killer, [None, None, "unknown"])[2]
        for _, kind, _, killer, victim, *_ in tracker["events"]
        if kind == "kill"
    }
    for tag in miners:
        key = tag & 0xFFFFFFFF
        unit = tracker["units"].get(key)
        if not unit or unit[0] != side or unit[2] != worker:
            raise ValueError("miner identity mismatch")
        if (tag in final) == (key in killed):
            if worker == "Drone" and key not in killed and built_pool(tag, frames):
                continue
            raise ValueError("worker outcome disagrees with final SC2 observation")
    rows = []
    for tick in range(start, end - 89, 92):
        for row in window(
            tick, frames, sites, commands, miners, away, worker_commands=worker_commands
        ):
            key = row["tag"] & 0xFFFFFFFF
            row["killed"] = outcome(tick, end, killed.get(key))
            if tick == start and row["role"] == "miner":
                row["death_tick"] = killed.get(key)
                row["killer_initial_type"] = killers.get(key)
            rows.append(row)
    return rows


def sample(path, *, spawn_only=False):
    host, game, samples = checked(path)
    miners, away = groups(samples[:43], path.stem)
    side = host["player_id"]
    # Use only spawn information about the opponent, plus our observed halls.
    _, x, y = game["bases"][str(3 - side)]
    halls = {}
    for frame in samples[1:43]:
        for u in frame["units"]:
            if not u[1] and u[2] == 18:
                halls.setdefault(u[0], (frame["tick"], u[3:5]))
    sites = {1: list(halls.values()), 2: [(0, (x + 0.5, y + 0.5))]}
    base = list(halls)[1]
    expansion = halls[base][1]
    if dist(sites[1][0][1], game["bases"][str(side)][1:]) > 1:
        raise ValueError("wrong starting hall")
    frames = {s["tick"]: s for s in samples[1:]}
    # Anchor both arms at the first visible ground raider near the expansion.
    threats = {w["kind"] for w in scenario(path.stem)["front"] if not w["ally"]}
    start = next(
        (
            s["tick"]
            for s in samples[45:]
            if any(
                u[2] in threats and dist(u[3:5], expansion) <= 12
                for u in visible(s).values()
            )
        ),
        None,
    )
    if start is None:
        raise ValueError(f"no visible raid at expansion in {path}")
    end = host["end_tick"]
    final = {u[0] for u in frames[end]["units"] if not u[1]}
    last = host["checkpoints"][-1]
    if last["tick"] != end:
        raise ValueError("missing final staffing checkpoint")
    if spawn_only:
        sites[1] = sites[1][:1]
    rows = labeled_windows(host, frames, sites, miners, away, start, "SCV")
    return {
        "case": path.stem,
        "map": host["map"],
        "map_sha256": host["map_sha256"],
        "binary": host["binary_sha256"],
        "raider": host["opponent_binary_sha256"],
        "replay": host["replay_sha256"],
        "matchup": "TvZ",
        "start": start,
        "miners_alive": len(final & miners),
        "hall_alive": base in final,
        "assigned": next(
            (b["assigned"] for b in last["bases"] if b["base"] == base), None
        ),
        "minerals": host["score"]["collected_minerals"],
        "losses": Counter(k[2] for k in game["kills"] if k[1] == side),
        "redirected": len(
            {
                tag
                for f in samples[45:]
                for c in f["commands"]
                if c["code"] == 1 and c["ability"] == 3666
                for tag in c["tags"]
                if tag in miners
            }
        ),
        "samples": rows,
    }


def evaluate(weights, games):
    model = json.loads(weights.read_bytes())
    if model.get("worker_orders"):
        raise ValueError("use worker_orders.py score for mineral orders")
    if set(model["train_games"]) & {g["replay"] for g in games}:
        raise ValueError("drill overlaps training")
    rows = list(drill_rows(games, contact=model.get("contact", False)))
    predictions, _ = infer(model, rows)
    roles = {}
    for (game, sample), pred, row in zip(
        ((g, s) for g in games for s in g["samples"]), predictions, rows, strict=True
    ):
        sample.update(predicted_order=pred[0], predicted_arrival=pred[1])
        roles.setdefault(sample["role"], []).append((row, pred))
        if sample["role"] == "miner" and sample["tick"] == game["start"]:
            roles.setdefault("first_contact", []).append((row, pred))
    summary = {}
    for role, pairs in roles.items():
        data, preds = zip(*pairs, strict=True)
        summary[role] = {
            "windows": len(data),
            "predicted_orders": Counter(p[0] for p in preds),
            "actual_orders": Counter(r[4] for r in data if r[4]),
            **metrics(data, preds),
        }
    return {"weights": sha256(weights), "summary": summary, "games": games}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("trials", type=Path, nargs="+")
    args = parser.parse_args()
    spawn_only = json.loads(args.weights.read_bytes()).get("spawn_only", False)
    result = evaluate(
        args.weights, [sample(p, spawn_only=spawn_only) for p in args.trials]
    )
    save(args.output, json.dumps(result, indent=2))
