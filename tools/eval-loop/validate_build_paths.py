"""Check cross-patch next-building predictions using the pro validation split."""

import argparse
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path

from build_paths import BuildPaths, steps
from play_review import encode
from replay_archive import load
from situations import WINDOW


def top(rows):
    counts = Counter(tuple(r["next"]) for r in rows)
    return min(counts, key=lambda n: (-counts[n], n))


def validate(play):
    with closing(
        sqlite3.connect(
            (play / "decisions/decisions.sqlite").resolve().as_uri() + "?mode=ro",
            uri=True,
        )
    ) as db:
        games = db.execute("""select sha,split from games
             where source='pro' and split in ('train','validation') and error='' order by sha""").fetchall()
    model = BuildPaths()
    for sha, split in games:
        if split == "train":
            model.add(sha, load(play, sha))
    clock = defaultdict(list)
    for k, rows in model.rows.items():
        for ref, side, patch, step in rows:
            clock[k[0], step["tick"] // WINDOW].append((ref, patch, step))
    results = defaultdict(Counter)
    for sha, split in games:
        if split != "validation":
            continue
        game = load(play, sha)
        for side in (1, 2):
            match = game["bases"][str(side)][0] + "v" + game["bases"][str(3 - side)][0]
            for step in steps(game, side):
                if not step["next"]:
                    results["all"]["no_observed_next"] += 1
                    continue
                results["all"]["eligible"] += 1
                peers = model.find(sha, match, game["build"], step, exclude_patch=True)
                if not peers:
                    continue
                assert len({r["sha"] for r in peers}) == len(peers)
                assert all(
                    r["sha"] != sha and r["build"] != game["build"] for r in peers
                )
                # One start per game closest to this time within its half minute.
                near = {}
                anchored = {}
                for ref, patch, row in clock[match, step["tick"] // WINDOW]:
                    if patch == game["build"] or ref == sha:
                        continue
                    for group in (near, anchored):
                        if group is anchored and row["anchor"] != step["anchor"]:
                            continue
                        if ref not in group or abs(row["tick"] - step["tick"]) < abs(
                            group[ref]["tick"] - step["tick"]
                        ):
                            group[ref] = row
                if len(near) < 3:
                    results["all"]["no_baseline"] += 1
                    continue
                a = top(near.values()) == step["next"]
                b = top(peers) == step["next"]
                if len(anchored) >= 3:
                    results["same_start"].update(
                        windows=1,
                        clock=int(a),
                        anchor=int(top(anchored.values()) == step["next"]),
                        path=int(b),
                    )
                else:
                    results["sparse_start"].update(windows=1, clock=int(a), path=int(b))
                for name in (
                    "all",
                    match,
                    "first_three_minutes" if step["tick"] < 6 * WINDOW else "later",
                ):
                    results[name].update(windows=1, clock=int(a), path=int(b))
    return dict(results)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("play", type=Path)
    print(encode(validate(parser.parse_args().play)))
