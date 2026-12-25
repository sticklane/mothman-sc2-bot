"""Compare predictions on held-out professional games to a broad matchup prior."""

import argparse
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path
from statistics import mean

from local_comparison import Comparisons, label, measure, observations
from play_review import encode, save
from replay_archive import load


def construction_error(counts, n, actual):
    """Sum of binary Brier errors for starting each type in the next window."""
    return sum(
        (counts[name] / n - (name in actual)) ** 2
        for name in sorted(counts.keys() | actual)
    )


def construction_summary(rows):
    if rows:
        return {
            "games": len({r[0] for r in rows}),
            "windows": len(rows),
            "matchup_time": mean(r[1] for r in rows),
            "local": mean(r[2] for r in rows),
            "conditional": mean(r[3] for r in rows),
        }


def validate(play, exclude_patch=False):
    path = play / "decisions/decisions.sqlite"
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        games = db.execute("""select sha,year,split from games join game_builds using(sha)
            where source='pro' and split in ('train','validation') and error='' order by sha""").fetchall()
    train = {sha for sha, _, split in games if split == "train"}
    errors = defaultdict(list)
    starts = defaultdict(list)
    builds = (
        {sha: load(play, sha)["build"] for sha, _, _ in games} if exclude_patch else {}
    )
    # Rebuild both the prior and the local index without the held-out patch.
    for held in (
        sorted({builds[sha] for sha, _, split in games if split == "validation"})
        if builds
        else [None]
    ):
        model = Comparisons()
        for sha, year, split in games:
            if split == "train" and (not exclude_patch or builds[sha] != held):
                model.add(sha, dict(load(play, sha), year=year))
        timeline = defaultdict(Counter)
        sizes = Counter()
        for k, rows in model.rows.items():
            if k[1] != "economy":
                continue
            for _, _, t, _, _, _, outcome in rows:
                timeline[k[0], t].update({b[0] for b in outcome["starts"]})
                sizes[k[0], t] += 1
        for sha, _, split in games:
            if split != "validation" or (exclude_patch and builds[sha] != held):
                continue
            assert sha not in train
            game = load(play, sha)
            for side, tick, ctx, y in observations(game):
                match = (
                    game["bases"][str(side)][0] + "v" + game["bases"][str(3 - side)][0]
                )
                role = ctx["role"]
                result = model.find(sha, match, tick, ctx, game["build"])
                if not result or result["median"] is None:
                    continue
                assert all(r["sha"] in train for r in result["peers"])
                if role == "economy" and result["construction"] is not None:
                    actual_starts = {b[0] for b in y["starts"]}
                    closest = Counter(
                        name for peer in result["peers"] for name in peer["starts"]
                    )
                    starts[result["close"] < 3, bool(result["situational"])].append(
                        (
                            sha,
                            construction_error(
                                timeline[match, tick], sizes[match, tick], actual_starts
                            ),
                            construction_error(
                                closest, len(result["peers"]), actual_starts
                            ),
                            construction_error(
                                Counter(result["construction"]), 1, actual_starts
                            ),
                        )
                    )
                broad = result["prior"]
                if broad is None:
                    continue
                actual = label(role, measure(role, y))
                local = mean(label(role, r["value"]) for r in result["peers"])
                larger = [label(role, value) for value in result["values"]]
                pooled = result["estimate"]
                power = 1 if role == "economy" else 2
                errors[
                    role,
                    result["basis"],
                    result["close"] < 3,
                    bool(result["situational"]),
                ].append(
                    (
                        sha,
                        abs(actual - broad) ** power,
                        abs(actual - local) ** power,
                        abs(actual - mean(larger)) ** power,
                        abs(actual - pooled) ** power,
                    )
                )
    return {
        "exclude_patch": exclude_patch,
        "construction": construction_summary(
            [r for group in starts.values() for r in group]
        ),
        "construction_by_support": [
            {"wider": wider, "situational": situational, **construction_summary(rows)}
            for (wider, situational), rows in sorted(starts.items())
        ],
        "train": len(train),
        "validation": len(games) - len(train),
        "results": [
            {
                "role": role,
                "basis": basis,
                "wider": wider,
                "situational": situational,
                "windows": len(v),
                "games": len({r[0] for r in v}),
                "metric": "worker MAE" if role == "economy" else "Brier",
                "broad": mean(r[1] for r in v),
                "local": mean(r[2] for r in v),
                "larger": mean(r[3] for r in v),
                "pooled": mean(r[4] for r in v),
            }
            for (role, basis, wider, situational), v in sorted(errors.items())
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("play", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--exclude-patch", action="store_true")
    args = parser.parse_args()
    save(args.output, encode(validate(args.play, args.exclude_patch)))
