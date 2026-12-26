"""Select a real five-minute continuation per named opening from training only."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from maxout_books import BOOK_SOURCE, _references
from maxout_pace import snapshot
from maxout_roster import category
from maxout_targets import load_pro
from play_review import FPS


def composition(counts):
    # Supply, worker and structure placement goals have their own controllers.
    # Preserve attached labs and the base upgrade needed for these openings.
    return Counter(
        {
            k: v
            for k, v in counts.items()
            if (category(k) == "units" and k != "Overlord")
            or (k.endswith("TechLab") and k != "TechLab")
            or k == "OrbitalCommand"
        }
    )


def representative(rows, samples):
    """Prefer an observed combination covering many peer armies together."""

    def rank(i):
        own = samples[i]
        return (
            -sum(peer <= own for peer in samples),
            sum((peer - own).total() for peer in samples),
            own.total(),
            rows[i]["sha"],
            rows[i]["side"],
        )

    return min(range(len(rows)), key=rank)


def train(rows, books, symbols):
    groups = defaultdict(list)
    for row in rows:
        groups[row["matchup"]].append(row)
    model = {}
    audit = {}
    names = {name.replace("-", ""): name for _, name in symbols["units"]}
    commands = dict(symbols["commands"])
    operations = dict(symbols["order_kinds"])
    available = {
        k: v
        for k, v in names.items()
        if operations.get(commands.get(v)) in ("train", "addon")
        or v == "orbital-command"
    }
    for matchup, group in sorted(groups.items()):
        book = books[matchup]["id"]
        rosters = [composition(row["counts"]) for row in group]
        samples = [
            Counter(
                {
                    available[k.lower()]: v
                    for k, v in roster.items()
                    if k.lower() in available
                }
            )
            for roster in rosters
        ]
        pick = representative(group, samples)
        omitted = {k: v for k, v in rosters[pick].items() if k.lower() not in available}
        model[book] = samples[pick]
        audit[book] = {
            "training_sides": len(group),
            "selected": group[pick],
            "omitted": omitted,
        }
    return model, audit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("model", type=Path)
    parser.add_argument("audit", type=Path)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    tick = round(300 * FPS)
    rows = [
        {k: r[k] for k in ("sha", "side", "matchup")}
        | {"counts": dict(snapshot(r["frames"], tick))}
        for r in load_pro(args.reference, split="train", since=2025, jobs=args.jobs)
        if r["end"] >= tick
    ]
    books, _ = _references()
    symbols = json.loads((BOOK_SOURCE / "books/symbols.json").read_bytes())
    model, audit = train(rows, books, symbols)
    if not model:
        raise ValueError("no matching opening in training")
    for path, data in [(args.model, model), (args.audit, audit)]:
        path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
