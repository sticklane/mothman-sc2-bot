"""Compare two selection decoders and their fitted models on the same commands."""

import argparse
import gzip
import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from choice_contacts import decode
from map_orders import pro_games
from order_sequence import ACTIONS, LABELS, WINDOW
from sequence_advisor import compare, partitions


def anchors(commands):
    """A player issuing several direct orders on one loop is ambiguous in old extracts."""
    by_side = {}
    for tick, side, tags, kind, victim, _ in commands:
        if kind != "target":
            continue
        seen = by_side.setdefault(str(side), {})
        key = str(tick)
        seen[key] = (
            [victim, sorted(tags)] if key not in seen and victim and tags else None
        )
    return by_side


def extract(task):
    digest, build, path = task
    with gzip.open(path) as stream:
        tracker, events = json.load(stream)
    orders = decode(tracker, events, build)
    if orders is None:
        raise ValueError(f"Unsupported protocol in {digest}")
    return digest, anchors(orders)


def index(runtime, out, jobs):
    cache = runtime / "checks/route-0722/events"
    tasks = (
        (digest, data["build"], cache / path.name)
        for digest, sides, data, path in pro_games(runtime)
        if any(s[2] == "validation" for s in sides)
    )
    with ProcessPoolExecutor(jobs) as pool:
        inventory = dict(pool.map(extract, tasks, chunksize=2))
    with gzip.open(out, "xt") as stream:
        json.dump(inventory, stream, separators=(",", ":"))


def aligned(before, after):
    """Each input is (games, validation anchors). Keep the validation cohort fixed."""

    def games(records):
        _, validation = partitions(records)
        sides = {(g["digest"], g["side"]): g for g in validation}
        if len(sides) != len(validation):
            raise ValueError("Repeated validation side")
        return sides

    old, new = games(before[0]), games(after[0])
    if not old or old.keys() != new.keys():
        raise ValueError("Expected identical held-out replay sides")
    sets = {
        "original": [],
        "corrected": [],
        "identical_inputs": [],
        "additional": [],
        "all_corrected": [],
    }
    for (digest, side), a in old.items():
        b = new[digest, side]
        if a["matchup"] != b["matchup"]:
            raise ValueError("Matchup changed")
        left = before[1][digest].get(str(side), {})
        right = after[1][digest].get(str(side), {})

        def rows(game, left=left, right=right):
            keep = {}
            for row in game["rows"]:
                tick = str(row[0])
                if left.get(tick) and left[tick] == right.get(tick):
                    if tick in keep:
                        raise ValueError("Repeated order for a unique anchor")
                    keep[tick] = row
            return keep

        x, y = rows(a), rows(b)
        common = [
            k for k, r in x.items() if k in y and r[:3] == y[k][:3] and r[4] == y[k][4]
        ]
        shared = set(common)
        sets["original"].append(dict(a, rows=[x[k] for k in common]))
        sets["corrected"].append(dict(b, rows=[y[k] for k in common]))
        sets["identical_inputs"].append(
            dict(b, rows=[y[k] for k in common if x[k] == y[k]])
        )
        sets["additional"].append(
            dict(b, rows=[r for r in b["rows"] if str(r[0]) not in shared])
        )
        sets["all_corrected"].append(b)
    return sets


def load(paths):
    source, inventory, model = paths
    with gzip.open(source) as stream, gzip.open(inventory) as tags:
        games, keys = json.load(stream), json.load(tags)
    d = json.loads(model.read_bytes())
    if (
        tuple(d["labels"]) != LABELS
        or tuple(d["actions"]) != ACTIONS
        or d["window"] != WINDOW
    ):
        raise ValueError("Order model schema changed")
    return (games, keys), d["models"]["timing"]


def score(models, cohorts):
    import torch

    torch.set_num_threads(2)
    for name, games in cohorts.items():
        report = compare(models, games)
        yield (
            name,
            {
                "samples": report["samples"],
                **{
                    key: {
                        "correct": report[key]["correct"],
                        "change_brier": report[key]["changed"]["brier"],
                    }
                    for key in models
                    if key in report
                },
            },
        )


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="command", required=True)
    inv = sub.add_parser("index")
    inv.add_argument("runtime", type=Path)
    inv.add_argument("out", type=Path)
    inv.add_argument("--jobs", type=int, default=4)
    diff = sub.add_parser("compare")
    for key in ("before", "after"):
        diff.add_argument(
            "--" + key,
            nargs=3,
            metavar=("EXTRACT", "INDEX", "MODEL"),
            type=Path,
            required=True,
        )
    args = p.parse_args()
    if args.command == "index":
        index(args.runtime, args.out, args.jobs)
    else:
        before, old = load(args.before)
        after, new = load(args.after)
        print(
            json.dumps(
                dict(score({"current": old, "retrained": new}, aligned(before, after))),
                indent=2,
            )
        )
