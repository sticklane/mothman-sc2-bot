"""Follow the first changed order on live trial inputs through the worker's next exchange."""

import argparse
import json
from collections import Counter, defaultdict
from math import hypot
from pathlib import Path

from drill_orders import command_signature, observation, plan, run
from worker_exits import FOLLOW, GATHER, WORKERS, index


def first_change(start, ticks, reference, trial, sent):
    """Only attribute a command if the trial reproduces the recorded requests."""

    def signatures(commands):
        return [command_signature(c) for c in commands]

    for tick, old, new in zip(ticks, reference, trial, strict=True):
        if tick < start:
            continue
        recorded = sent.get(str(tick), [])
        if signatures(new) != signatures(recorded):
            return {"tick": tick, "status": "trial_mismatch"}
        if signatures(old) == signatures(new):
            continue

        # A split can keep one worker on its prior course without sending
        # it a replacement. Compare per tag, preserving duplicate requests.
        def orders(commands):
            for cmd in commands:
                for tag in cmd["units"]:
                    yield command_signature(dict(cmd, units=[tag])), cmd

        def difference(commands, other):
            existing = Counter(sig for sig, _ in orders(other))
            for sig, cmd in orders(commands):
                if existing[sig]:
                    existing[sig] -= 1
                elif sig[0] in GATHER | {16}:
                    yield dict(cmd, tag=sig[1][0])

        return {
            "tick": tick,
            "status": "changed",
            "additions": list(difference(recorded, old)),
            "removals": list(difference(old, recorded)),
        }
    return {"status": "unchanged"}


def follow(change, ticks, workers):
    """Use positions from trial observations only. Missing samples stay missing."""
    if change["status"] != "changed":
        return change
    tick = change["tick"]
    initial = workers(ticks[0])
    current = workers(tick)
    later = workers(tick + FOLLOW) if tick + FOLLOW in ticks else None
    end = workers(ticks[-1])

    def observed(command):
        tag = command["tag"]
        if tag not in initial or tag not in current:
            return None
        unit = current[tag]
        out = {
            "command": command,
            "alive_at_end": tag in end,
            "health": unit.health + unit.shield,
            "order_before": unit.orders[0].ability_id if unit.orders else 0,
        }
        if later is not None:
            out["alive_after_20"] = tag in later
            if tag in later:
                u = later[tag]
                out["displacement"] = round(
                    hypot(unit.pos.x - u.pos.x, unit.pos.y - u.pos.y),
                    3,
                )
                out["observed_order"] = u.orders[0].ability_id if u.orders else 0
                out["health_after_20"] = u.health + u.shield
        return out

    # Removed requests are hypothetical. Their follow-up still describes
    # the trial, where no such order was sent.
    return {
        "tick": tick,
        "status": "changed",
        "workers": [row for cmd in change["additions"] if (row := observed(cmd))],
        "omitted": [row for cmd in change["removals"] if (row := observed(cmd))],
    }


def analyze(paths, reference, trial):
    by_race = defaultdict(list)
    for key, (_, path, row) in sorted(index(paths).items()):
        root = path.parent / "replays" / row["duel_inputs"]
        (capture,) = json.loads((root / "contacts.json").read_text())["games"]
        race = capture["race"]
        ticks = capture["wire_ticks"]
        (game,) = plan(root, None, race, ticks[1] - ticks[0], row["end_loop"])["games"]
        if "proxy_macro" not in game or game["start"] != row["start_loop"]:
            raise ValueError(
                f"{root}: expected a duel proxy capture at the reported start"
            )
        by_race[race].append((key, game))
    output = []
    for race, rows in by_race.items():
        inputs = {
            "race": race,
            "games": [g for _, g in rows],
            "include_setup_deaths": False,
        }
        before, after = (run(repo, inputs) for repo in [reference, trial])
        for ((name, seed), game), a, b in zip(rows, before, after, strict=True):
            sent = json.loads((Path(game["path"]) / "sent.json").read_text())
            change = first_change(game["start"], game["ticks"], a, b, sent)

            def workers(tick, game=game):
                units = observation(game, tick).observation.raw_data.units
                return {
                    u.tag: u
                    for u in units
                    if u.alliance == 1 and u.unit_type in WORKERS
                }

            ticks = [t for t in game["ticks"] if t >= game["start"]]
            output.append(dict(id=name, seed=seed, **follow(change, ticks, workers)))
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("trial", type=Path)
    parser.add_argument("arenas", type=Path, nargs="+", help="trial arena.json files")
    args = parser.parse_args()
    print(json.dumps(analyze(args.arenas, args.reference, args.trial), indent=2))
