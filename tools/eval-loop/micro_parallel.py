"""Compare solo and simultaneous combat from the same starting rosters."""

import argparse
import csv
import math
from collections import Counter
from pathlib import Path

from fight_history import check_opening, read_replay
from micro_duels import basename, select_cases, write_json
from micro_receipts import capture_games
from mix_drills import arena_module, isolated_drill


def controls(cases):
    solos = {}
    for case in cases:
        for index, fight in enumerate(case["fights"], 1):
            name = fight["source"]["drill_id"]
            if not basename(name) or name in solos:
                raise ValueError(f"invalid or duplicate solo reference {name}")
            solo = isolated_drill(case, index)
            solo.update(id=name, start_from_id=case["id"])
            solos[name] = solo
    return {"schema_version": 3, "scenarios": list(solos.values())}


def recorded(folder):
    # capture_games checks the saved replay digest against the input capture.
    captures = list(capture_games(folder))
    if len(captures) != 1:
        raise ValueError(
            f"expected one completed duel with a replay and inputs in {folder}"
        )
    game_map, row, game, frames = captures[0]
    replay = read_replay(
        frames.parent.parent / (frames.parent.name.split(".inputs-")[0] + ".SC2Replay")
    )
    if (
        row.get("error")
        or row["id"] != folder.name
        or replay.end != row["end_loop"]
        or replay.end <= game["start"]
        or not row.get("rival_sha256")
    ):
        raise ValueError(f"invalid combat recording in {folder}")
    check_opening(replay, game["start"])
    return game_map, row, replay


def cohort(arena, recording, site=None):
    _, row, replay = recording
    snap = row["fight_snapshots"]["start"]
    sides = []
    seen = set()
    for side, key in enumerate(("p1", "p2")):
        units = {u["tag"]: u for u in snap[key]}
        tags = site["starting_tags"][side] if site else units
        members = []
        for tag in tags:
            # Raw API tags include a high word absent from replay tracker tags.
            tracker = tag & 0xFFFFFFFF
            born, owner, *_ = replay.births[tracker]
            if (
                tracker in seen
                or born > row["start_loop"]
                or owner != side + 1
                or replay.deaths.get(tracker, replay.end + 1) <= row["start_loop"]
            ):
                raise ValueError(f"invalid starting tag {tag} in {row['id']}")
            seen.add(tracker)
            unit = units[tag]
            kind = arena.UNIT_IDS[unit["type"]]
            members.append((kind, tracker, (unit["x"], unit["y"])))
        if not members:
            raise ValueError(f"empty {key} roster in {row['id']}")
        sides.append(members)
    return sides


def setup(recording, sides):
    game_map, row, replay = recording
    return (
        game_map,
        replay.engine,
        row["rival_sha256"],
        row["p1_bot"],
        row["p2_bot"],
        row["duel_seed"],
        sorted(row["applied_p1_upgrade_ids"]),
        sorted(row["applied_p2_upgrade_ids"]),
        [Counter(kind for kind, _, _ in side) for side in sides],
    )


def points(arena, ours, theirs):
    if not ours:
        return "win" if theirs else "draw"
    ratio = round(theirs / ours, 2)
    if ratio >= arena.POINTS_WIN_TRADE:
        return "win"
    return "loss" if ratio <= arena.POINTS_LOSS_TRADE else "draw"


def grade(arena, recording, sides, horizon):
    _, row, replay = recording
    start = row["start_loop"]
    if not 0 < horizon <= replay.end - start:
        raise ValueError("requested horizon exceeds a recording")
    losses = [
        sum(
            arena.UNIT_VALUES[kind]
            for kind, tag, _ in side
            if start < replay.deaths.get(tag, replay.end + 1) <= start + horizon
        )
        for side in sides
    ]
    return {"lost": losses[0], "killed": losses[1], "points": points(arena, *losses)}


def comparison(arena, bundle, name, pairs, limit=None):
    # Match elapsed time across every arm, even if one solo ended in an early KO.
    horizon = min(
        rep.end - row["start_loop"]
        for pair in pairs.values()
        for _, row, rep in pair[:2]
    )
    if limit is not None:
        if not 0 < limit <= horizon:
            raise ValueError(f"{name} lacks the requested observation window")
        horizon = limit
    reference = None
    for arm, (solo, parallel, site) in pairs.items():
        isolated = (solo[1].get("concurrent") or {}).get("fights", [])
        control = None
        if isolated:
            (control,) = isolated
            if control["source"]["drill_id"] != name:
                raise ValueError(f"wrong isolated control for {name}")
            if (
                control["positions"] != site["positions"]
                or solo[1]["p1_start_xy"] != parallel[1]["p1_start_xy"]
            ):
                raise ValueError(f"mismatched starting positions for {arm}, {name}")
        result = {
            "arm": arm,
            "bundle": bundle,
            "solo": name,
            "loops": horizon,
            "placement_verified": bool(control),
            "solo_winner": solo[1]["winner"],
            "solo_site_result": control["result"] if control else "",
            "site_result": site["result"],
            "site_reason": site.get("reason", ""),
            "site_end": site.get("end_loop"),
            "solo_first_reset": control.get("ours_first_reset") if control else None,
            "parallel_first_reset": site.get("ours_first_reset"),
            "first_local_order": site.get("first_local_order"),
            "distant_attacks": site["distant_attack_moves"],
        }
        for label, rec, front in (("solo", solo, None), ("parallel", parallel, site)):
            sides = cohort(arena, rec, front)
            signature = setup(rec, sides)
            if reference is not None and signature != reference:
                raise ValueError(f"incompatible {label} for {arm}, {name}")
            reference = signature
            gap = min(math.dist(a[2], b[2]) for a in sides[0] for b in sides[1])
            measurements = dict(
                start=rec[1]["start_loop"],
                spawn=rec[1]["p1_start_xy"],
                gap=round(gap, 2),
                **grade(arena, rec, sides, horizon),
            )
            result.update({f"{label}_{k}": v for k, v in measurements.items()})
        yield result


def bundles(case, folders):
    """Load each bundle once and validate site membership before either score."""
    bundle = case["id"]
    names = [f["source"]["drill_id"] for f in case["fights"]]
    if (
        not basename(bundle)
        or not names
        or not all(map(basename, names))
        or len(set(names)) != len(names)
    ):
        raise ValueError(f"invalid solo references in {bundle}")
    runs = {arm: recorded(path / bundle) for arm, path in folders.items()}
    if len({tuple(r["p1_start_xy"]) for _, r, _ in runs.values()}) != 1:
        raise ValueError(f"controller starts differ for {bundle}")
    for _, row, _ in runs.values():
        fights = row["concurrent"]["fights"]
        if [f["source"]["drill_id"] for f in fights] != names:
            raise ValueError(f"site list differs from {bundle}")
        tags = [tag for f in fights for side in f["starting_tags"] for tag in side]
        if len(tags) != len(set(tags)):
            raise ValueError(f"repeated starting tag in {bundle}")
    return names, runs


def paired_recordings(case, arms):
    names, runs = bundles(case, {arm: path for arm, (_, path) in arms.items()})
    for index, name in enumerate(names):
        pairs = {
            arm: (
                recorded(arms[arm][0] / name),
                rec,
                rec[1]["concurrent"]["fights"][index],
            )
            for arm, rec in runs.items()
        }
        yield name, pairs


def compare(cases, arms, limit):
    arena = arena_module()
    for case in cases:
        for name, pairs in paired_recordings(case, arms):
            yield from comparison(arena, case["id"], name, pairs, limit)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundles", type=Path)
    parser.add_argument("output", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument(
        "--isolate",
        action="store_true",
        help="Write solo controls at their bundle locations.",
    )
    action.add_argument(
        "--arm",
        nargs=3,
        action="append",
        metavar=("LABEL", "SOLO", "PARALLEL"),
    )
    parser.add_argument(
        "--loops", type=int, help="Require a common fixed window for all sites."
    )
    args = parser.parse_args()
    cases = select_cases(args.bundles, [])
    if args.isolate:
        if args.loops is not None:
            parser.error("--loops is for scoring")
        write_json(args.output, controls(cases))
        return
    arms = {label: (Path(solo), Path(parallel)) for label, solo, parallel in args.arm}
    if len(arms) != len(args.arm):
        parser.error("provide a distinct label for each controller")
    rows = list(compare(cases, arms, args.loops))
    with args.output.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    for arm in arms:
        results = [r for r in rows if r["arm"] == arm]
        same = [r for r in results if r["placement_verified"]]
        if same:
            print(
                arm,
                "site transitions",
                dict(Counter((r["solo_site_result"], r["site_result"]) for r in same)),
            )
            print(
                arm,
                "release clock differs",
                sum(r["solo_start"] != r["parallel_start"] for r in same),
            )
        for mode in ("solo", "parallel"):
            counts = Counter(r[f"{mode}_points"] for r in results)
            net = sum(r[f"{mode}_killed"] - r[f"{mode}_lost"] for r in results)
            print(arm, mode, dict(counts), "net", net)


if __name__ == "__main__":
    main()
