"""Compare standard and rush openings using paired arena replays."""

import argparse
import json
import re
from collections import defaultdict
from itertools import zip_longest
from pathlib import Path

from play_review import WORKERS, parse

PROFILE = re.compile(r"Mothman-([PTZX])(R?)")
SUPPORT = {"Overlord", "OverlordTransport", "Overseer", "Observer", "WarpPrism"}
ARMS = ("standard", "rush")


def milestones(loops):
    return {
        "first": min(loops, default=None),
        "count": len(loops),
        "loops": sorted(loops),
    }


def player(game, side, through):
    race, x, y = game["bases"][str(side)]
    buildings = [
        {
            "kind": kind,
            "start": start,
            "complete": complete
            if complete is not None and complete <= through
            else None,
            "death": death if death is not None and death <= through else None,
            "x": bx,
            "y": by,
        }
        for start, owner, kind, bx, by, complete, death, *_ in sorted(
            game["buildings"], key=lambda row: (row[0], row[2], row[3], row[4])
        )
        if owner == side and start <= through
    ]
    births = defaultdict(list)
    for tick, owner, kind, bx, by, *_ in game["born"]:
        # Type changes have no tracker birth position. Warp-ins have been normalized.
        if owner == side and 0 < tick <= through and bx is not None and by is not None:
            births[kind].append(tick)
    trained = [tick for kind in births.keys() & WORKERS for tick in births[kind]]
    killed = [
        tick
        for tick, owner, kind, *_ in game["kills"]
        if owner == side and kind in WORKERS and tick <= through
    ]
    army = {
        kind: milestones(births[kind])
        for kind in sorted(births.keys() - WORKERS - SUPPORT)
    }
    return {
        "race": race,
        "spawn": [x, y],
        "buildings": buildings,
        "workers": {"born": milestones(trained), "enemy_kills": milestones(killed)},
        "army": {
            "first": min((row["first"] for row in army.values()), default=None),
            "count": sum(row["count"] for row in army.values()),
            "by_kind": army,
        },
        "support_births": {
            kind: milestones(births[kind]) for kind in sorted(births.keys() & SUPPORT)
        },
        "upgrades": [
            {"loop": tick, "kind": kind}
            for tick, owner, kind in game["upgrades"]
            if owner == side and 0 < tick <= through and not kind.startswith("Spray")
        ],
    }


def construction(standard, rush):
    def starts(rows):
        sequence = defaultdict(list)
        by_kind = defaultdict(list)
        for row in rows:
            if row["start"] > 0:
                sequence[row["start"]].append(row["kind"])
                by_kind[row["kind"]].append(row["start"])
        return [(tick, sorted(sequence[tick])) for tick in sorted(sequence)], by_kind

    left, left_by_kind = starts(standard)
    right, right_by_kind = starts(rush)
    first_change = next(
        (
            {"standard": a, "rush": b}
            for a, b in zip_longest(left, right)
            if a is None or b is None or a[1] != b[1]
        ),
        None,
    )
    return {
        "same_sequence": first_change is None,
        "first_sequence_change": first_change,
        "starts_by_kind": {
            kind: {
                "standard": left_by_kind[kind],
                "rush": right_by_kind[kind],
                "loop_deltas": [
                    b - a for a, b in zip(left_by_kind[kind], right_by_kind[kind])
                ],
            }
            for kind in sorted(left_by_kind.keys() | right_by_kind.keys())
        },
    }


def build_report(run, matches, read_replay=parse):
    grouped = defaultdict(lambda: {arm: [] for arm in ARMS})
    unpaired = []
    for row in sorted(matches, key=lambda match: match["index"]):
        profile = PROFILE.fullmatch(row["bot1"])
        if profile is None:
            continue
        arm = "rush" if profile[2] else "standard"
        info = {
            "match": row["index"],
            "bot": row["bot1"],
            "opponent": row["bot2"],
            "map": row["map"],
            "seed": row["random_seed"],
            "outcome": row["outcome"],
        }
        path = Path(row["replay_path"] or f"{row['slug']}.SC2Replay")
        local = run / "replays" / path.name
        if not local.is_file() and not path.is_absolute():
            path = run / path
        if local.is_file():
            path = local
        if not path.is_file():
            unpaired.append({**info, "arm": arm, "reason": "missing replay"})
            continue
        game = read_replay(path)
        if set(game["bases"]) != {"1", "2"}:
            unpaired.append({**info, "arm": arm, "reason": "missing starting base"})
            continue
        info["replay"] = str(path.resolve())
        info["end_loop"] = min(game["end"], row["game_steps"] or game["end"])
        starts = tuple(tuple(game["bases"][side]) for side in ("1", "2"))
        fixture = (
            info["opponent"],
            info["map"],
            info["seed"],
            starts[0][0],
            starts[1][0],
        )
        grouped[fixture][arm].append((info, game, starts))

    pairs = []
    for (opponent, level, seed, race, opponent_race), arms in grouped.items():
        standard, rush = (arms[name] for name in ARMS)
        # Match repeated starts first before pairing the remaining runs by index.
        matched = []
        unmatched_standard = []
        for left in standard:
            right = next((r for r in rush if r[2] == left[2]), None)
            if right is None:
                unmatched_standard.append(left)
            else:
                rush.remove(right)
                matched.append((left, right))
        count = min(len(unmatched_standard), len(rush))
        matched.extend(zip(unmatched_standard[:count], rush[:count]))
        for arm, extra in zip(
            ARMS, (unmatched_standard[count:], rush[count:]), strict=True
        ):
            unpaired.extend(
                {**info, "arm": arm, "reason": "missing paired arm"}
                for info, _, _ in extra
            )
        for left, right in matched:
            through = min(left[0]["end_loop"], right[0]["end_loop"])
            pair = {
                "opponent": opponent,
                "map": level,
                "seed": seed,
                "race": race,
                "opponent_race": opponent_race,
                "spawn_match": left[2] == right[2],
                "through_loop": through,
            }
            for arm, (info, game, _) in zip(ARMS, (left, right), strict=True):
                pair[arm] = {
                    **info,
                    "players": {
                        str(side): player(game, side, through) for side in (1, 2)
                    },
                }
            pair["differences"] = {
                side: construction(
                    pair["standard"]["players"][side]["buildings"],
                    pair["rush"]["players"][side]["buildings"],
                )
                for side in ("1", "2")
            }
            pairs.append(pair)

    return {
        "schema_version": 1,
        "pairs": sorted(pairs, key=lambda pair: pair["standard"]["match"]),
        "unpaired": sorted(unpaired, key=lambda row: row["match"]),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "run", type=Path, help="arena run directory containing summary.json"
    )
    parser.add_argument("output", type=Path, help="JSON report path")
    args = parser.parse_args()
    summary = json.loads((args.run / "summary.json").read_text())
    report = build_report(args.run, summary["matches"])
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print(f"{len(report['pairs'])} pairs, {len(report['unpaired'])} unpaired")


if __name__ == "__main__":
    main()
