"""Compare placement across the same frozen split used for maxout timing."""

import json
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from layout_review import OPEN, activity, attach, decode, placement
from maxout_manifest import hash_matches
from play_review import FPS, encode, save


def reference_sides(row):
    path = Path(row["path"])
    if not hash_matches(path, row["sha"]):
        raise ValueError(f"Changed layout reference {path}")
    game = decode(path)
    return [
        dict(placement(game, side), sha=row["sha"], side=side, split=row["split"])
        for side in (1, 2)
    ]


def practice_side(path, sha, matchup, *, participant=None):
    """Use the observed side and race, even for mirrors and Random profiles."""
    row = json.loads(path.read_bytes())
    if participant:
        row = row[participant]
    replay = path.with_suffix(".SC2Replay")
    side = row["player_id"]
    if (
        side not in (1, 2)
        or row["replay_sha256"] != sha
        or not hash_matches(replay, sha)
    ):
        raise ValueError(f"Changed practice replay or invalid player at {path}")
    layout = placement(decode(replay), side)
    if layout["matchup"] != matchup:
        raise ValueError(f"Unexpected matchup in {path}")
    return dict(
        layout,
        sha=sha,
        side=side,
        split="practice",
        arm=path.stem,
        profile=path.parent.name,
    )


def practice_layouts(out, pairs, reference):
    """Keep diagnostics separate from the signed-off gameplay comparison."""
    games = []
    for pair in pairs:
        matchup = pair["race"][0] + "v" + pair["opponent"][0]
        directory = out / pair["profile"]
        for arm, receipt in (("previous", "before"), ("candidate", "after")):
            games.append(
                practice_side(
                    directory / f"{arm}.json", pair[receipt]["replay"], matchup
                )
            )
    return compare_practice(games, reference)


def compare_practice(games, reference, *, until=OPEN):
    """Measure door use over the same window in practice and professional games."""
    matchups = {g["matchup"] for g in games}
    training = [
        g
        for g in json.loads(reference.read_bytes())["games"]
        if g["split"] == "train" and g["matchup"] in matchups
    ]
    if not training:
        raise ValueError("No professional training sides for these matchups")
    if {g["sha"] for g in games} & {p["sha"] for p in training}:
        raise ValueError("Practice replay in training data")
    attach(training + games, subject="practice", wall_windows={"wall_opening": until})
    # Keep the denominators and reference identities used for every rate.
    used = {
        tuple(key)
        for g in games
        for sample in g["wall_opening"].values()
        for key in sample["peers"]
    }
    peers = [
        {"sha": p["sha"], "side": p["side"], "activity": activity(p, until=until)}
        for p in training
        if (p["sha"], p["side"]) in used
    ]
    for g in games:
        g["activity"] = activity(g, until=until)
    return {"games": games, "opening_peers": peers, "until": until}


def layout_cohort(records, quiet, split):
    # A pro can demonstrate a useful wall without playing our production
    # sequence. Keep the original replay split and relax only that prefix.
    if {r["sha"] for r in records} & {r["sha"] for r in quiet}:
        raise ValueError("A drill replay is also a professional reference")
    if len({r["sha"] for r in records}) != len(records):
        raise ValueError("Repeated professional replay in layout reference")
    return [r for r in records if r["split"] == split]


def first_pair(game):
    """Keep the two locations and their timing together on one replay side."""
    race = game["matchup"][0]
    anchor, producer = {
        "T": ("SupplyDepot", "Barracks"),
        "P": ("Pylon", "Gateway"),
        "Z": ("Hatchery", "SpawningPool"),
    }[race]
    sites = {
        b["kind"]: b
        for b in game["locations"]
        if b["n"] == 1 and b["tick"] <= OPEN and b["completed"] is not None
    }
    if anchor not in sites or producer not in sites:
        return None
    a, b = sites[anchor], sites[producer]
    # Hatchery and Pool are independent. Pool first has a negative interval.
    start = a["tick"] if race == "Z" else a["completed"]
    return {
        "sha": game["sha"],
        "side": game["side"],
        "map": game["map"],
        "proxy": [a["forward_proxy"], b["forward_proxy"]],
        "tiles": round(dist(a["point"], b["point"]), 2),
        "anchor": start,
        "production": b["tick"],
        "interval": b["tick"] - start,
    }


def opening_pairs(sides, quiet, verified, split):
    index = {(g["sha"], g["side"], g["matchup"], g["split"]): g for g in sides}

    def pair(row, cohort):
        key = row["sha"], row["side"], row["matchup"], cohort
        return first_pair(index[key])

    pros = [(r["matchup"], pair(r, split)) for r in verified if r["context"]["prefix"]]
    for row in quiet:
        local = pair(row, "drill")
        peers = []
        if local and row["context"]["prefix"]:
            peers = [
                p
                for matchup, p in pros
                if matchup == row["matchup"] and p and p["proxy"] == local["proxy"]
            ]
        yield {
            "id": row["id"],
            "matchup": row["matchup"],
            "book": row["book"],
            "prefix": row["context"]["prefix"],
            "local": local,
            "peers": peers,
        }


def timing_table(rows):
    yield ""
    yield "## First production by race and matchup"
    yield ""
    yield (
        "Track the first Depot completion to Barracks start, Pylon completion to Gateway "
        "start, or natural Hatchery start to Pool start. Negative values mean production "
        "started first. Separation is center to center. Each pro side must pass the roster "
        "opening check and match the matchup and home or proxy placement of both buildings. "
        "Maps can differ. [Individual pairs in game loops](opening-pairs.json)"
    )
    yield ""
    yield (
        "The last column counts pro sides with **both** a shorter interval and an earlier "
        "production start. One or two examples are for review only. A missing prefix or "
        "incomplete first pair receives no comparison."
    )
    yield ""
    yield "| Case | Matchup | Opening verified | Tiles | Interval (s) | Production start (s) | Pros earlier on both / peers |"
    yield "| --- | --- | --- | ---: | ---: | ---: | ---: |"
    for r in rows:
        us, peers = r["local"], r["peers"]
        values = (
            "- | - | -"
            if not us
            else f"{us['tiles']:.1f} | {us['interval'] / FPS:.2f} | {us['production'] / FPS:.2f}"
        )
        earlier = sum(
            p["interval"] < us["interval"] and p["production"] < us["production"]
            for p in peers
        )
        coverage = f"{earlier}/{len(peers)}" if peers else "no comparison"
        yield f"| {r['id']} | {r['matchup']} | {'yes' if r['prefix'] else 'no'} | {values} | {coverage} |"


def compare_sites(quiet, reference, out, split, jobs, verified):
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
        "| Case | Matchup | Graded / starts | Peers with same broad opening label | Forward difference | Face contacts difference | Lower / raise | Closed / nearby | Occupied / gap samples |",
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
    pairs = list(opening_pairs(sides, quiet, verified, split))
    save(out / "opening-pairs.json", encode(pairs))
    text.extend(timing_table(pairs))
    save(out / "layouts.md", "\n".join(text) + "\n")
    with (out / "report.md").open("a") as file:
        file.write("\n[Placement and wall control](layouts.md)\n")
