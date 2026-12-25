"""Screen captured drills and combine matching SC2 intervention studies."""

import argparse
import json
import re
from collections import Counter
from pathlib import Path

from play_review import save
from scheduled_formation import formation


def screen(archive):
    selected = {}
    reasons = Counter()
    for duel in archive["duels"]:
        if duel["scenario"] in selected:
            continue
        try:
            row, _ = formation(Path(duel["path"]), enemy_race=None)
        except (OSError, ValueError) as error:
            reasons[str(error)] += 1
            continue
        if row["id"] != duel["scenario"]:
            raise ValueError("scenario does not match archive")
        selected[row["id"]] = duel["path"]
    return selected, reasons


def group(name):
    """Never split two moments or drill variants from the same source replay."""
    source = re.match(r"(?:contact-pro|sc2-pair-)([a-f0-9]{12})", name)
    if source:
        return "replay-" + source[1]
    return name.removesuffix("again")


def collect(paths):
    rows = {}
    inputs = set()
    seen = set()
    for path in paths:
        raw = json.loads(path.read_bytes())
        row = raw["example"]
        if set(row["outcomes"]) != {"hold", "step", "switch"}:
            raise ValueError("incomplete action set")
        inputs.add(
            (
                raw["build"],
                raw["before_sha256"],
                raw["map_sha256"],
                tuple(raw["caps"]),
                "continuations" in row,
            )
        )
        key = (row["scenario"], row["seed"], row["relative"])
        if key in seen:
            raise ValueError("duplicate scenario, seed and decision")
        seen.add(key)
        row["formation"] = group(row["scenario"])
        rows[str(path)] = row
    if len(inputs) != 1:
        raise ValueError("mixed builds, dispatchers, maps, budgets or horizons")
    return rows


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output", type=Path)
    p.add_argument(
        "--archive", type=Path, help="Screen archive instead of assembling trials"
    )
    p.add_argument("trials", nargs="*", type=Path)
    args = p.parse_args()
    if bool(args.archive) == bool(args.trials):
        p.error("provide an archive or trial files")
    if args.archive:
        data, excluded = screen(json.loads(args.archive.read_bytes()))
        print("Capture exclusions", excluded)
    else:
        data = collect(args.trials)
        print("Source groups", len({r["formation"] for r in data.values()}))
    save(args.output, json.dumps(data, allow_nan=False))
    print("Saved", len(data))
