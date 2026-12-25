"""Compare frozen pro targeting models on captured short duels or paired opening drills."""

import argparse
import json
from collections import Counter
from pathlib import Path

from duel_advisor import sample
from focus_advisor import compare, frozen, samples
from focus_features import ATTACKS
from map_orders import AIRBORNE, GROUND_WEAPONS, drill_inputs
from motion_advisor import drill_rows
from native_opening import sha256
from play_review import save


def duel_cases(game, excluded):
    base = drill_rows([game], contact=True)
    for row, item in zip(base, game["samples"], strict=True):
        if row[4] not in ATTACKS:
            continue
        evidence = item["at_command"]
        if not evidence:
            excluded["ambiguous_or_missing"] += 1
            continue
        if item["unit"] in GROUND_WEAPONS and evidence["target_type"] in AIRBORNE:
            excluded["incompatible"] += 1
            continue
        yield (
            [*row[:5], None, item["focus"], 1, item["tick"], item["tag"], item["at"]],
            {
                "command": evidence,
                "exchange": item["exchange"],
                "first_event": item["first_event"],
            },
        )


def duels(paths, excluded, after_order=None):
    for path in paths:
        # Only context, motion and orders are needed from the duel scorer.
        game = sample(path, ({}, {}), 4, focus=True, after_order=after_order)
        (run,) = json.loads(path.read_bytes())["scenarios"]
        meta = {k: game[k] for k in ("bot", "replay", "scenario", "matchup")}
        meta.update(
            path=str(path),
            winner=run["winner"],
            trade=run["p2_lost_val"] - run["p1_lost_val"],
        )
        yield meta, duel_cases(game, excluded)


def paired(paths):
    from blocked_expansion import review

    for before, after in paths:
        seed = json.loads(before.read_bytes())["seed"]
        pair = review(seed, [before, after])
        for key, path in (("before", before), ("after", after)):
            run = json.loads(path.read_bytes())
            if (
                path.with_suffix(".SC2Replay").resolve()
                != Path(run["replay_path"]).resolve()
            ):
                raise ValueError("replay path differs from study")
            data, actions = drill_inputs(path, run, observed=True)
            digest = run["replay_sha256"]
            rows = samples(
                data, actions, run["player_id"], "ZvZ", pair["through"], "drill", digest
            )
            yield (
                {
                    "path": str(path),
                    "replay": digest,
                    "seed": seed,
                    "arm": key,
                    "through": pair["through"],
                },
                ((r, {}) for r in rows),
            )


def evaluate(games, models, motion):
    inputs = {}
    rows = []
    details = []
    for meta, cases in games:
        digest = meta["replay"]
        if digest in inputs:
            raise ValueError("duplicate drill replay")
        inputs[digest] = meta
        for row, evidence in cases:
            if row[1] != digest:
                raise ValueError("mismatched drill")
            rows.append(row)
            details.append(
                dict(
                    replay=digest,
                    unit=row[2][1],
                    location=row[2][-1],
                    nearest=row[2][5],
                    band=row[2][6],
                    tag=row[9],
                    tick=row[8],
                    issued=row[10],
                    order=row[4],
                    **evidence,
                )
            )
    report, probabilities = compare(rows, models, motion)
    reference = {tuple(k): v for k, v in motion["contact_counts"]}
    for i, item in enumerate(details):
        mu, actor, previous, _, _, nearest, band, *_ = rows[i][2]
        item["previous"] = previous
        item["pro_contact"] = reference.get((mu, actor, previous, nearest, band))
        item["direct_probability"] = {k: v[i] for k, v in probabilities.items()}
    events = Counter(x["first_event"]["result"] for x in details if "first_event" in x)
    report.update(inputs=inputs, decisions=details, first_events=events)
    return report


def main():
    import torch

    torch.set_num_threads(3)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("motion", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--after-order", choices=("blink", "move", "hold", "attack", "target")
    )
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--duels", type=Path, nargs="+")
    group.add_argument(
        "--blocked-pair",
        type=Path,
        nargs=2,
        action="append",
        metavar=("BEFORE", "AFTER"),
    )
    args = parser.parse_args()
    if args.after_order and not args.duels:
        parser.error("--after-order requires --duels")
    validation = sha256(args.folder / "validation.json")
    models, motion = frozen(args.folder, args.motion)
    excluded = Counter()
    games = (
        duels(args.duels, excluded, args.after_order)
        if args.duels
        else paired(args.blocked_pair)
    )
    report = evaluate(games, models, motion)
    report.update(
        validation_sha256=validation,
        duel_exclusions=excluded,
        after_order=args.after_order,
    )
    save(args.output, json.dumps(report, indent=2))
    print(
        "scored",
        report["games"],
        "of",
        len(report["inputs"]),
        "captures",
        len(report["decisions"]),
        "recipients",
    )


if __name__ == "__main__":
    main()
