"""Select defender drills by distinct external games, separately by pro era."""

import argparse
import gzip
import json
from collections import Counter, defaultdict
from pathlib import Path

from play_review import save


def identity(peer):
    return peer["key"], peer["loop"], peer["side"], tuple(peer["tags"])


def practice(drills, rows, cohort, per_matchup):
    """Use at most one drill per pro game per matchup."""
    candidates = {
        identity(p): drill
        for drill in drills
        if (p := drill["reference"]["pro"])["cohort"] == cohort
    }
    support = defaultdict(dict)
    for row in rows:
        if row["group"] not in ("win", "loss", "tie") or row["role"] != "field":
            continue
        peer = row["peers"].get(cohort, {}).get("direct")
        if not peer or identity(peer) not in candidates:
            continue
        key = identity(peer)
        game = row["mid"].rsplit("-", 1)[0]
        support[key][game] = row["group"]
    ranked = sorted(support, key=lambda k: (-len(support[k]), k))
    counts = Counter()
    used = set()
    for key in ranked:
        drill = candidates[key]
        matchup = drill["our_race"][0] + "v" + drill["enemy_race"][0]
        source = matchup, key[0]
        if source in used or counts[matchup] >= per_matchup:
            continue
        used.add(source)
        counts[matchup] += 1
        yield (
            drill,
            {
                "id": drill["id"],
                "matchup": matchup,
                "games": len(support[key]),
                "results": Counter(support[key].values()),
            },
        )


def select(folder, cohort, per_matchup):
    drills = json.loads((folder / "pair-drills.json").read_text())["scenarios"]
    with gzip.open(folder / "incoming.jsonl.gz", "rt") as stream:
        chosen = list(practice(drills, map(json.loads, stream), cohort, per_matchup))
    stem = f"practice-{cohort}"
    save(
        folder / f"{stem}.json",
        json.dumps(
            {"schema_version": 3, "scenarios": [d for d, _ in chosen]}, indent=2
        ),
    )
    save(folder / f"{stem}-support.json", json.dumps([s for _, s in chosen], indent=2))
    for _, summary in chosen:
        print(summary["matchup"], summary["id"], summary["games"], "games")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--cohort", choices=["recent", "2024"], default="recent")
    parser.add_argument("--per-matchup", type=int, default=1)
    args = parser.parse_args()
    if args.per_matchup < 1:
        parser.error("--per-matchup must be positive")
    select(args.folder, args.cohort, args.per_matchup)
