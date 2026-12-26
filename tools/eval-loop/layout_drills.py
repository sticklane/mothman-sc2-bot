"""Compare placement across the same frozen split used for maxout timing."""

import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from layout_review import OPEN, activity, attach, decode, placement
from maxout_manifest import hash_matches
from play_review import encode, save


def reference_sides(row):
    path = Path(row["path"])
    if not hash_matches(path, row["sha"]):
        raise ValueError(f"Changed layout reference {path}")
    game = decode(path)
    return [
        dict(placement(game, side), sha=row["sha"], side=side, split=row["split"])
        for side in (1, 2)
    ]


def layout_cohort(records, quiet, split):
    # A pro can demonstrate a useful wall without playing our production
    # sequence. Keep the original replay split and relax only that prefix.
    if {r["sha"] for r in records} & {r["sha"] for r in quiet}:
        raise ValueError("A drill replay is also a professional reference")
    if len({r["sha"] for r in records}) != len(records):
        raise ValueError("Repeated professional replay in layout reference")
    return [r for r in records if r["split"] == split]


def compare_sites(quiet, reference, out, split, jobs):
    refs = layout_cohort(json.loads(reference.read_bytes()), quiet, split)
    sides = []
    for row in quiet:
        side = row["side"]
        sample = placement(decode(Path(row["path"])), side)
        if sample["matchup"] != row["matchup"]:
            raise ValueError("Placement review disagrees with starting races")
        # An inactive opponent has no opening to match. Avoid preferring
        # pro opponents whose opening could not be classified.
        sample["against"] = None
        sides.append(
            dict(sample, id=row["id"], sha=row["sha"], side=side, split="drill")
        )
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        for pair in pool.map(reference_sides, refs, chunksize=4):
            sides.extend(pair)
    attach(sides, reference=split, subject="drill")
    openings = {
        (p["sha"], p["side"]): p["opening"] for p in sides if p["split"] == split
    }
    save(out / "layouts.json", encode(sides))
    text = [
        "# Placement and wall control",
        "",
        (
            f"All {len(refs)} {split} replays from the same frozen reference as the "
            "[roster comparison](report.md). Placement allows other openings. "
            "Each opening site requires three distinct pro games with the same matchup, type, "
            "occurrence and map side. Forward displacement is measured from the nearest existing "
            "base toward the enemy start. A positive difference is farther forward."
        ),
        "",
        (
            "The opening covers the first six minutes. Depot transitions and contact samples cover "
            "the full replay. A quiet guest cannot test a defensive response. "
            "[Site coordinates, reference IDs and sampled doors](layouts.json)"
        ),
        "",
        "| Case | Matchup | Graded / starts | Peers matching our opening | Forward difference | Face contacts difference | Lower / raise | Closed / nearby | Occupied / gap samples |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for g in sides[: len(quiet)]:
        opening = [b for b in g["locations"] if b["tick"] <= OPEN]
        matched = [b for b in opening if "pro" in b]
        peers = [openings[tuple(p)] for b in matched for p in b["peers"]]
        _, lower, raise_count, contact, closed, gaps, guards = activity(g)
        diffs = []
        for key in ("forward", "faces"):
            difference = sum(b[key] - b["pro"][key] for b in matched)
            diffs.append(f"{difference / len(matched):+.2f}" if matched else "unscored")
        text.append(
            f"| {g['id']} | {g['matchup']} | {len(matched)}/{len(opening)} | "
            f"{peers.count(g['opening'])}/{len(peers)} | "
            f"{diffs[0]} | {diffs[1]} | {lower}/{raise_count} | {closed}/{contact} | {guards}/{gaps} |"
        )
    save(out / "layouts.md", "\n".join(text) + "\n")
    with (out / "report.md").open("a") as file:
        file.write("\n[Placement and wall control](layouts.md)\n")
