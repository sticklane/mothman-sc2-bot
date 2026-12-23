"""Compare matched native siege drills at their last common sampled tick."""

import argparse
import json
import math
import re
from collections import Counter
from dataclasses import asdict
from pathlib import Path

from assault_study import replay, score
from clips import WORKERS
from construction_losses import Foundations
from play_review import HALLS, clean, parse

HOME_RADIUS = 15
RECALL_HOME_RADIUS = 14.5
WORKER_TYPES = {45, 84, 104}
CONSTRUCTION = {
    318,
    319,
    320,
    321,
    880,
    881,
    882,
    883,
    894,
    1152,
    1154,
    1155,
    1165,
}
CANCEL = {314, 3659}
SETTINGS = (
    "map",
    "map_sha256",
    "source_replay",
    "binary_sha256",
    "seed",
    "requested",
    "race",
    "caps",
    "opponent",
    "difficulty",
    "player_id",
    "loop_limit",
    "gas",
    "expand",
    "cohesion",
    "neural",
    "model_sha256",
    "counterattack",
    "detachment",
)
OUTCOMES = {"Victory": 1, "Defeat": 2, "Tie": 3}


def trace(match):
    start = match["study"]["start"]
    end = match["end_tick"]
    samples = match["study"]["frames"]
    if not 0 < start < match["loop_limit"] or start % 4:
        raise ValueError("invalid siege window")
    if not start <= end <= match["loop_limit"]:
        raise ValueError("end outside siege window")
    if match["result"] == "Limit":
        if end != match["loop_limit"]:
            raise ValueError("limit result has the wrong clock")
    elif match["result"] not in OUTCOMES:
        raise ValueError("missing terminal result")
    if not samples or samples[-1]["tick"] != end:
        raise ValueError("missing final observation")
    for index, sample in enumerate(samples):
        tick = sample["tick"]
        terminal = index == len(samples) - 1 and match["result"] != "Limit"
        if (
            (
                tick != index * 4
                if not terminal
                else not index * 4 - 4 < tick <= index * 4
            )
            or not sample["digest"]
            or not isinstance(sample["commands"], list)
            or (tick >= start and not isinstance(sample.get("units"), list))
        ):
            raise ValueError(f"incomplete observation trace at {tick}")
    return {sample["tick"]: sample for sample in samples}


def point_attack(command):
    return (
        command["source"] == 2
        and command["ability"] == 23
        and bool(command["tags"])
        and command["target"] is None
        and "target: Point" in command["action"]
        and "queue: false" in command["action"]
    )


def reductions(before, after, tick, home, *, steady=False, actors=None):
    """Match commands in sequence, allowing only withheld outbound actors."""
    old, new = [], []
    index = 0
    for command in before:
        next_command = after[index] if index < len(after) else None
        if command == next_command:
            index += 1
            continue
        if command["code"] != 1:
            break
        if steady:
            if not (
                command["source"] == 2
                and command["ability"] == 23
                and command["target"]
                and command["tags"]
                and "queue: false" in command["action"]
            ):
                break
        else:
            if not point_attack(command):
                break
            point = re.search(
                r"target: Point \{ x: ([-+0-9.eE]+), y: ([-+0-9.eE]+) \}",
                command["action"],
            )
            if (
                point is None
                or math.dist(home, tuple(map(float, point.groups())))
                <= RECALL_HOME_RADIUS
            ):
                break
        old.append(command)
        omitted = set(command["tags"])
        if next_command is not None:
            tags = next_command["tags"]
            kept = [tag for tag in command["tags"] if tag in tags]
            reduced = {
                **command,
                "tags": kept,
                "action": command["action"].replace(
                    f"tags: {command['tags']}", f"tags: {kept}"
                ),
            }
            if kept and len(kept) < len(command["tags"]) and reduced == next_command:
                new.append(next_command)
                index += 1
                omitted.difference_update(kept)
        if steady and not any(
            tag in actors
            and actors[tag][6] > 0
            and actors[tag][7]
            and actors[tag][7] != command["target"]
            for tag in omitted
        ):
            break
    else:
        if index == len(after):
            return old, new
    kind = "reload" if steady else "outbound"
    raise ValueError(
        f"first changed commands did not reduce accepted {kind} attacks at {tick}"
    )


def first_change(
    base, shelter, start, end, *, recall=False, reserve=False, steady=False, home=None
):
    decision = "army attack moves" if recall else "construction"
    key = (
        "steady"
        if steady
        else "reserve"
        if reserve
        else "recall"
        if recall
        else "shelter"
    )
    churn = 0
    for tick, a in base.items():
        if tick > end:
            break
        b = shelter[tick]
        churn += a["neutral_tags"] != b["neutral_tags"]
        if a["digest"] != b["digest"] or a.get("units") != b.get("units"):
            raise ValueError(f"observation changed before any command at {tick}")
        if a["commands"] == b["commands"]:
            continue
        if reserve or steady:
            if steady and tick < start:
                raise ValueError("reload policy changed orders before the study")
            old, new = reductions(
                a["commands"],
                b["commands"],
                tick,
                home,
                steady=steady,
                actors={u[0]: u for u in a.get("units", []) if not u[1]},
            )
            return {
                "tick": tick,
                "base": old,
                key: new,
                "neutral_tag_differences": churn,
            }
        actors = {u[0] for u in a.get("units", []) if not u[1] and u[2] in WORKER_TYPES}

        def affected(c, actors=actors):
            if recall:
                return point_attack(c)
            return (
                c["source"] == 1
                and c["ability"] in CONSTRUCTION
                and bool(c["tags"])
                and all(tag in actors for tag in c["tags"])
            )

        other = [[c for c in frame["commands"] if not affected(c)] for frame in (a, b)]
        old, new = ([c for c in frame["commands"] if affected(c)] for frame in (a, b))
        if (
            tick < start
            or other[0] != other[1]
            or old == new
            or any(c["code"] != 1 for c in old + new)
        ):
            raise ValueError(
                f"first changed commands were not accepted {decision} at {tick}"
            )
        return {
            "tick": tick,
            "base": old,
            key: new,
            "neutral_tag_differences": churn,
        }
    return {"tick": None, "base": [], key: [], "neutral_tag_differences": churn}


class EndTracker:
    def __init__(self, side, end):
        self.side = side
        self.end = end
        self.foundations = Foundations()
        self.workers = set()
        self.bank = None

    def observe(self, event):
        tick = event["_gameloop"]
        if tick > self.end:
            return
        self.foundations.observe(event)
        event_type = event["_event"].rsplit(".", 1)[-1]
        if event_type == "SPlayerStatsEvent" and event["m_playerId"] == self.side:
            stats = event["m_stats"]
            self.bank = {
                "tick": tick,
                "minerals": stats["m_scoreValueMineralsCurrent"],
                "gas": stats["m_scoreValueVespeneCurrent"],
                "source": "replay stats",
            }
        index = event.get("m_unitTagIndex")
        if index is None:
            return
        tag = (index, event["m_unitTagRecycle"])
        if event_type == "SUnitDiedEvent":
            self.workers.discard(tag)
        elif event_type in ("SUnitBornEvent", "SUnitTypeChangeEvent"):
            name = clean(event["m_unitTypeName"])
            if name in WORKERS and (
                event.get("m_controlPlayerId") == self.side or tag in self.workers
            ):
                self.workers.add(tag)
            elif name not in WORKERS:
                self.workers.discard(tag)


def construction_status(row, cancels):
    if row.death is None:
        return "complete_surviving" if row.done is not None else "unfinished_surviving"
    if row.done is not None:
        return "complete_lost"
    if row.credit == "enemy":
        return "enemy_destroyed_unfinished"
    # Raw tags contain 18 recycle bits. Compare to an accepted cancel after
    # the foundation started and before its removal.
    if any(row.start <= tick <= row.death for tick in cancels.get(row.tag, ())):
        return "canceled_unfinished"
    return "unfinished_removed_" + row.credit


def end_state(match, samples, game, start, end, home):
    side = match["player_id"]
    tracker = EndTracker(side, end)
    parse(Path(match["replay_path"]), on_tracker_event=tracker.observe)
    stats = match["stats"]
    cancels = {}
    for tick, frame in samples.items():
        if tick > end:
            break
        for c in frame["commands"]:
            if c["ability"] in CANCEL and c["code"] == 1:
                for tag in c["tags"]:
                    raw = (tag >> 18, tag & ((1 << 18) - 1))
                    cancels.setdefault(raw, []).append(tick)
    foundations = [
        dict(asdict(row), status=construction_status(row, cancels))
        for row in tracker.foundations.rows.values()
        if row.side == side
        and start <= row.start <= end
        and math.dist(row.xy, home) <= HOME_RADIUS
    ]
    losses = score(
        [
            r
            for r in game["kills"]
            if start <= r[0] <= end and math.dist(r[3:5], home) <= HOME_RADIUS
        ],
        side,
    )
    checkpoint = next((p for p in match["checkpoints"] if p["tick"] == end), None)
    bank = tracker.bank
    if checkpoint is not None:
        bank = {k: checkpoint[k] for k in ("tick", "minerals", "gas")}
        bank["source"] = "observation"
    units = samples[end]["units"]
    halls = [
        {"tag": tag, "kind": kind, "xy": [x, y], "health_and_shield": hp}
        for tag, enemy, kind, x, y, hp, *_ in units
        if not enemy and kind in (18, 36, 59, 86, 100, 101, 130, 132, 134) and hp > 0
    ]
    return {
        "terminal": {"tick": match["end_tick"], "result": match["result"]},
        "losses": losses,
        "foundations": foundations,
        "foundation_statuses": dict(Counter(r["status"] for r in foundations)),
        "workers_alive": len(tracker.workers),
        "workers_observed": sum(
            not u[1] and u[2] in WORKER_TYPES and u[5] > 0 for u in units
        ),
        "army_orders": stats["army_orders"]
        if end == match["end_tick"]
        else (checkpoint["orders"] if checkpoint is not None else None),
        "bank": bank,
        "halls": halls,
        "local_halls_lost": [
            [lost, unit]
            for _, owner, unit, x, y, _, lost, *_ in game["buildings"]
            if owner == side
            and unit in HALLS
            and lost is not None
            and start <= lost <= end
            and math.dist((x, y), home) <= HOME_RADIUS
        ],
        "reported_delayed_errors_whole_run": stats["delayed_errors"],
    }


def compare(base, shelter, *, recall=False, reserve=False, steady=False):
    """Verify a matched prefix before comparing local replay and trace evidence."""
    for field in SETTINGS:
        if base.get(field) != shelter.get(field):
            raise ValueError(f"unmatched settings: {field}")
    if (
        any(not base.get(k) for k in ("map", "map_sha256", "binary_sha256"))
        or "seed" not in base
    ):
        raise ValueError("missing map, seed or frozen binary identity")
    if sum((recall, reserve, steady)) > 1:
        raise ValueError("compare one intervention at a time")
    a, b = base["siege"], shelter["siege"]
    key = (
        "steady"
        if steady
        else "reserve"
        if reserve
        else "recall"
        if recall
        else "shelter"
    )
    if a.get(key, False) is not False or b.get(key, False) is not True:
        raise ValueError(f"expected {key} off in baseline and on in experiment")
    switches = ("shelter", "recall", "reserve", "steady")
    settings = {}
    for fixed in switches:
        if fixed != key:
            value = a.get(fixed, False)
            if not isinstance(value, bool) or b.get(fixed, False) is not value:
                raise ValueError(f"unmatched siege {fixed} setting")
            settings[fixed] = value
    if {k: v for k, v in a.items() if k not in switches} != {
        k: v for k, v in b.items() if k not in switches
    }:
        raise ValueError("unmatched siege settings")
    home = a["home"]
    start = base["study"]["start"]
    first_wave = min(w["tick"] for w in a["waves"])
    if (
        start != shelter["study"]["start"]
        or first_wave < start
        or first_wave >= base["loop_limit"]
    ):
        raise ValueError("unmatched siege start")
    x, y = trace(base), trace(shelter)
    end = max(x.keys() & y.keys())
    change = first_change(
        x, y, first_wave, end, recall=recall, reserve=reserve, steady=steady, home=home
    )
    if change["tick"] is None and (
        x.keys() != y.keys() or base["result"] != shelter["result"]
    ):
        raise ValueError("clocks or outcomes diverged without a changed command")
    games = [replay(m) for m in (base, shelter)]
    for field in ("patch", "build", "map", "speed", "bases"):
        if games[0][field] != games[1][field]:
            raise ValueError(f"replays disagree on {field}")
    side = base["player_id"]
    if [math.floor(p) for p in home] != games[0]["bases"][str(side)][1:3]:
        raise ValueError("siege home differs from the replay start")
    for match, game in zip((base, shelter), games, strict=True):
        expected = OUTCOMES.get(match["result"], 0)
        if game["result"][side - 1] != expected:
            raise ValueError("terminal result disagrees with replay")
    prefix_end = change["tick"] if change["tick"] is not None else end
    prefix_kills = [
        [row for row in game["kills"] if row[0] <= prefix_end] for game in games
    ]
    if prefix_kills[0] != prefix_kills[1]:
        raise ValueError("replay losses diverged before the changed command")
    return {
        "start": start,
        "end": end,
        "home": home,
        "radius": HOME_RADIUS,
        "change": change,
        "base": end_state(base, x, games[0], start, end, home),
        "intervention": key,
        **settings,
        key: end_state(shelter, y, games[1], start, end, home),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("experiment", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--recall", action="store_true")
    modes.add_argument("--reserve", action="store_true")
    modes.add_argument("--steady", action="store_true")
    args = parser.parse_args()
    result = compare(
        json.loads(args.base.read_text()),
        json.loads(args.experiment.read_text()),
        recall=args.recall,
        reserve=args.reserve,
        steady=args.steady,
    )
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
