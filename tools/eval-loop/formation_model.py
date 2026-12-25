"""Estimate the effect of replacing a single reload order, including the choice to do nothing."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path
from statistics import mean

from native_opening import sha256

ACTIONS = ("control", "forward", "back")


def fit(pro, training):
    counts = defaultdict(Counter)
    with pro.open() as f:
        for line in f:
            r = json.loads(line)
            if r["method"] == "front" and r["split"] == "train":
                counts[r["nearest"]][r["angle"][0]] += 1
    examples = []
    hashes = set()
    for file in sorted(training.glob("*.json")):
        game = json.loads(file.read_bytes())
        rows = game["rows"]
        hashes.add(tuple(game["hashes"]))
        if set(rows) != set(ACTIONS):
            raise ValueError("need all action branches")
        ref = rows["control"]["decision"]
        if any(rows[k]["decision"]["features"] != ref["features"] for k in ACTIONS):
            raise ValueError("different decisions")
        results = {k: v["checks"]["48"]["net"] for k, v in rows.items()}
        if None in results.values():
            continue
        examples.append(
            {
                "features": ref["features"],
                "values": {k: v - results["control"] for k, v in results.items()},
            }
        )
    if len(hashes) != 1 or not examples:
        raise ValueError("expected one training controller and map")
    return {
        "pro": counts,
        "source": sha256(pro),
        "examples": examples,
        "hashes": list(hashes.pop()),
    }


def choose(model, row):
    # One local contact, never the case name, scripted enemy policy or future movement.
    f = row["features"]
    counts = model["pro"].get(row["nearest"], {})
    prior = (
        max(("forward", "back", "across"), key=lambda k: counts.get(k, 0))
        if counts
        else "across"
    )
    if prior == "across":
        prior = "control"
    scales = {
        "range": 1,
        "incoming": 1,
        "cooldown": 8,
        "enemy_shift": 0.25,
        "range_gap": 1,
        "spread": 1,
        "eligible": 0.5,
        "speed": 1,
    }

    def distance(x):
        return sum(((f[k] - x["features"][k]) / v) ** 2 for k, v in scales.items())

    # Smooth within similar engagement geometry. An unseen region or mixed
    # evidence retains the controller's attack, even if pros moved.
    neighbors = sorted(model["examples"], key=distance)[:2]
    effects = {a: mean(x["values"][a] for x in neighbors) for a in ACTIONS}
    support = [a for a in ACTIONS if all(x["values"][a] >= 0 for x in neighbors)]
    selected = max(support, key=lambda k: (effects[k], k == "control", k == prior))
    if len(neighbors) < 2 or distance(neighbors[-1]) > 4 or not f["eligible"]:
        selected = "control"
    # A second policy requires agreement with professional direction and
    # a strictly positive trade in both neighbors. Ties cannot authorize a move.
    conservative = (
        selected
        if selected == prior and all(x["values"][selected] > 0 for x in neighbors)
        else "control"
    )
    return {
        "agreement": conservative,
        "pro": prior,
        "learned": selected,
        "estimates": effects,
        "distance": distance(neighbors[-1]),
    }


def report(folder):
    trials = [json.loads(file.read_bytes()) for file in sorted(folder.glob("*.json"))]
    if not trials or len({tuple(r["hashes"]) for r in trials}) != 1:
        raise ValueError("missing trials or mixed controllers")
    rows = [r["rows"] for r in trials]
    res = {}
    for key in rows[0]:
        if key == "control":
            continue
        changes = 0
        for game in rows:
            base, candidate = game["control"], game[key]
            a, b = dict(base["orders"]), dict(candidate["orders"])
            changed = [k for k in set(a) | set(b) if a.get(k) != b.get(k)]
            if not changed:
                if base["frames"] != candidate["frames"]:
                    raise ValueError("diverged without a changed command")
                continue
            if min(changed) != candidate["decision"]["tick"]:
                raise ValueError("unexpected first change")
            changes += 1
        item = {
            "changed": changes,
            "actions": Counter(r[key]["decision"]["choice"] for r in rows),
        }
        for h in ("24", "48", "120"):
            pairs = [(r[key]["checks"][h], r["control"]["checks"][h]) for r in rows]
            delta = [
                a["net"] - b["net"]
                for a, b in pairs
                if None not in (a["net"], b["net"])
            ]
            item[h] = {
                "n": len(delta),
                "sum": sum(delta),
                "mean": mean(delta) if delta else None,
                "improved": sum(d > 0 for d in delta),
                "worse": sum(d < 0 for d in delta),
                "total_shot_difference": sum(a["shots"] - b["shots"] for a, b in pairs),
            }
        res[key] = item
    return {"starts": len(rows), "results": res}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument(
        "--fit", type=Path, help="Pro all.jsonl. Write fitted model to stdout."
    )
    args = parser.parse_args()
    print(
        json.dumps(
            fit(args.fit, args.folder) if args.fit else report(args.folder), indent=2
        )
    )
