"""Count each mined pro contact once, before mixing it into concurrent drills."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from mine_fights import contact_history, contacts, position_samples
from play_review import exclusion
from replay_archive import OUTPUT, load


def audit(folder, out, since):
    keys = {r["key"] for r in json.loads((folder / "players.json").read_text())["rows"]}
    counts = defaultdict(Counter)
    for key in sorted(keys):
        game = load(folder, key)
        if exclusion(game) or game["year"] < since:
            continue
        stats = counts[game["year"], game["patch"]]
        stats["games"] += 1
        samples = position_samples(game)
        found = False
        for matchup, site in contacts(game, key, samples=samples):
            src = site["source"]
            if src["side"] != 1:
                continue
            found = True
            stats["contacts"] += 1
            players = [contact_history(game, samples, site, side) for side in (1, 2)]
            for phase in ("before", "after"):
                if all(phase in p for p in players):
                    stats[phase] += 1
                    for kind in ("same_local", "same_elsewhere", "other_local", "unmatched"):
                        if any(p[phase][kind] for p in players):
                            stats[f"{phase}_{kind}"] += 1
            print(json.dumps(dict(source=src, matchup=matchup, players=players)), file=out)
        stats["games_with_contacts"] += int(found)
    return counts


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="per-contact JSON Lines file")
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--since", type=int, choices=[2024, 2025, 2026], default=2025)
    args = parser.parse_args()
    with args.output.open("w") as out:
        rows = audit(args.play, out, args.since)
    for (year, patch), stats in sorted(rows.items()):
        print(year, patch, json.dumps(stats, sort_keys=True))
