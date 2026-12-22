"""Compare first-use opportunities after a unit or structure appears in each matchup."""

import argparse
from collections import defaultdict
import json
from pathlib import Path

from play_review import FPS, encode, save


def compare(index, seconds=90, year=2025):
    """Measure distinct games with an order. Repeated clicks count once per window."""
    if seconds <= 0:
        raise ValueError("Require a positive observation window")
    window = round(seconds * FPS)
    samples = defaultdict(lambda: [[], []])
    examples = {}
    kills = defaultdict(list)
    for cohort, games in enumerate([index["games"], index["pro"]["games"]]):
        by_side = {(g["key"], g["side"]): g for g in games} if cohort else {}
        for g in games:
            if cohort and g["year"] < year or g["opening"] == "Unknown":
                continue
            spells = g.get("spells")
            if not spells or not spells["commands"]:
                continue
            # Pro loss data describes the other side's production.
            own = by_side.get((g["key"], 3 - g["side"])) if cohort else g.get("attacks")
            if own is None:
                continue
            starts = {k: min(v) for k, v in own["seen"].items() if v}
            used = defaultdict(set)
            for tick, ability, caster, kind, target, rel, x, y, evidence, *origin in spells["events"]:
                first = starts.get(caster)
                if first is None or not first <= tick < first + window <= g["end"]:
                    continue
                key = (g["matchup"], g["opening"], caster)
                # An order for an area does not establish which units it hit.
                aim = (kind, target if kind == "unit" else None, rel if kind == "unit" else None)
                for label in ((ability, None), (ability, aim)):
                    used[caster].add(label)
                    where = key, cohort, label
                    if where not in examples:
                        examples[where] = dict(key=g["key"], side=g.get("side"), loop=tick,
                                               point=[x, y] if x is not None else None,
                                               evidence=evidence, caster_from=origin[0] if origin else "selection")
            for caster, first in starts.items():
                if first + window <= g["end"]:
                    key = g["matchup"], g["opening"], caster
                    samples[key][cohort].append(used[caster])
                    # Count a worker once per last hit. The outcome belongs to
                    # the entire unit type, never to a particular spell order.
                    kills[key, cohort].append(sum(
                        workers for tick, _, workers, *_ in own.get("events", {}).get(caster, ())
                        if first <= tick < first + window
                    ))
    rows = []
    outcomes = []
    for key, pair in sorted(samples.items()):
        outcome = dict(zip(("matchup", "opening", "caster"), key))
        for cohort, name in enumerate(("bot", "pro")):
            values = kills[key, cohort]
            outcome[name] = dict(games=len(values), kills=sum(values),
                                 successful=sum(n > 0 for n in values))
        outcomes.append(outcome)
        for label in set().union(*pair[0], *pair[1]):
            ability, aim = label
            row = dict(zip(("matchup", "opening", "caster"), key), ability=ability, target=aim)
            for cohort, name in enumerate(("bot", "pro")):
                group = pair[cohort]
                n = len(group)
                positive = sum(label in seen for seen in group)
                row[name] = dict(used=positive, games=n, rate=positive/n if n else None,
                                 example=examples.get((key, cohort, label)))
            a, b = row["bot"], row["pro"]
            support = min(a["games"], b["games"])
            row["pro_minus_bot"] = b["rate"] - a["rate"] if support else None
            row["support"] = support
            rows.append(row)
    rows.sort(key=lambda r: (-abs(r["pro_minus_bot"] or 0) * r["support"],
                             r["matchup"], r["opening"], r["caster"], r["ability"], str(r["target"])))
    return dict(seconds=seconds, pro_from=year, rows=rows, outcomes=outcomes)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--seconds", type=int, default=90)
    parser.add_argument("--year", type=int, default=2025)
    args = parser.parse_args()
    save(args.output, encode(compare(json.loads(args.index.read_text()), args.seconds, args.year)))
