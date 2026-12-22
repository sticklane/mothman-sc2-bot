"""Compare captured mineral defense drills and trace the first response to damage.

Movement is displacement in map tiles. A request is not evidence of intent or
of a successful escape. Count each original worker once per drill, even if
it takes damage repeatedly. Use one unchanged scenario catalog for both runs.
"""

import argparse
import json
from math import dist
from pathlib import Path

from drill_orders import observation
from observe_workers import WORKERS

GATHER = {295, 298, 1183, 3666}
HARVEST = GATHER | {296, 299, 1184, 3667}
RESPONSE = 24
FOLLOW = 20


def trace(frames, sent):
    """Frames contain our live workers by tag, with total health, position and order."""
    start, previous = next(frames)
    cohort = set(previous)
    affected = {}
    end = start
    for tick, current in frames:
        if tick <= end:
            raise ValueError("worker observations out of order")
        end = tick
        for tag in sorted(previous.keys() & cohort):
            before = previous[tag]
            now = current.get(tag)
            if tag not in affected and (not now or now[0] < before[0]):
                affected[tag] = {"tag": tag, "hit": tick, "response": None}
            if tag not in affected:
                continue
            item = affected[tag]
            if not now:
                item["lost"] = tick
                continue
            if item["response"] and tick == item["issued"] + FOLLOW:
                item["displacement"] = round(dist(item["origin"], now[1]), 3)
                item["observed_order"] = now[2]
        for cmd in sent.get(str(tick), []):
            ability = cmd["ability"]
            for tag in set(cmd["units"]) & affected.keys() & current.keys():
                item = affected[tag]
                if cmd.get("result") != 1:
                    continue
                if item["response"]:
                    if item["issued"] < tick <= item["issued"] + FOLLOW:
                        item.setdefault("next_command", [tick, ability])
                elif tick - item["hit"] <= RESPONSE and ability in GATHER | {16}:
                    item.update(
                        response="move" if ability == 16 else "gather",
                        issued=tick,
                        origin=current[tag][1],
                        health=current[tag][0],
                    )
        previous = current
    for tag, item in affected.items():
        item["alive"] = tag in previous
        if not item["response"]:
            item["response"] = (
                "incomplete"
                if end < item["hit"] + RESPONSE and item["alive"]
                else "none"
            )
    return {
        "start": start,
        "end": end,
        "workers": len(cohort),
        "alive": len(cohort & previous.keys()),
        "harvesting": sum(previous[t][2] in HARVEST for t in cohort & previous.keys()),
        "first_damage": list(affected.values()),
    }


def review(path, row):
    root = path.parent / "replays" / row["duel_inputs"]
    (game,) = json.loads((root / "contacts.json").read_text())["games"]
    game["path"] = root / game["mid"]
    sent = json.loads((game["path"] / "sent.json").read_text())

    def frames():
        for tick in game["wire_ticks"]:
            if row["start_loop"] <= tick <= row["end_loop"]:
                units = observation(game, tick).observation.raw_data.units
                yield (
                    tick,
                    {
                        u.tag: (
                            u.health + u.shield,
                            (u.pos.x, u.pos.y),
                            u.orders[0].ability_id if u.orders else 0,
                        )
                        for u in units
                        if u.alliance == 1 and u.unit_type in WORKERS
                    },
                )

    result = trace(frames(), sent)
    if (
        result["start"] != row["start_loop"]
        or result["end"] != row["end_loop"]
        or not result["workers"]
        or result["workers"] - result["alive"] != row["workers_lost"]
    ):
        raise ValueError(f"{root}: incomplete worker capture or losses disagree")
    return dict(
        result,
        source=str(path),
        minerals=row["minerals_gathered"],
        passed=row["win_type"] == "econ_pass",
    )


def index(paths):
    rows = {}
    for path in paths:
        run = json.loads(path.read_text())
        for row in run["scenarios"]:
            if row.get("scoring_mode") != "mineral-defense":
                continue
            key = row["id"], row["duel_seed"]
            if key in rows or key[1] is None:
                raise ValueError(f"duplicate or unseeded drill {key}")
            rows[key] = run, path, row
    return rows


def compare(before, after):
    pairs, skipped = [], []
    for key in sorted(before.keys() | after.keys()):
        if key not in before or key not in after:
            skipped.append([key, "missing arm"])
            continue
        a, b = before[key], after[key]
        fields = ("map", "engine", "opponent_mode")
        setup = (
            "p1_start_xy",
            "p1_start_types",
            "p2_start_types",
            "allow_macro",
            "pass_net_econ_min",
        )
        diff = [k for k in fields if a[0][k] != b[0][k]]
        diff.extend(k for k in setup if a[2][k] != b[2][k])
        if diff or not a[2]["p1_start_xy"]:
            skipped.append([key, diff or ["unknown start"]])
            continue
        pairs.append(
            {
                "id": key[0],
                "seed": key[1],
                "spawn": a[2]["p1_start_xy"],
                "before": review(*a[1:]),
                "after": review(*b[1:]),
            }
        )
    totals = {
        arm: {
            k: sum(p[arm][k] for p in pairs)
            for k in ("workers", "alive", "harvesting", "minerals", "passed")
        }
        for arm in ("before", "after")
    }
    return {"totals": totals, "skipped": skipped, "pairs": pairs}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("--before", "--after"):
        parser.add_argument(
            flag, type=Path, nargs="+", required=True, help="arena.json files"
        )
    args = parser.parse_args()
    print(json.dumps(compare(index(args.before), index(args.after)), indent=2))
