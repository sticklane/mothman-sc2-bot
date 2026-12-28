"""Compare starting actors' first three observed weapon rises at matched sites.

Timing columns are sampled, release-relative game loops. A missing reset with
complete cooldown coverage means no rise was observed before death or cutoff.
Partial or unavailable coverage leaves gaps in the firing history.
"""

import argparse
import csv
import math
from collections import defaultdict
from itertools import pairwise
from pathlib import Path
from statistics import mode as most_common_stride

from micro_duels import select_cases
from micro_parallel import bundles, cohort, comparison, grade, paired_recordings, setup
from micro_receipts import ATTACK, capture_games, load, observation
from mix_drills import arena_module

SITE_RADIUS = 12


def formation(arena, recording, site):
    """Index the arena's parallel position and tag arrays by side and position."""
    actors = {}
    for side, units in enumerate(cohort(arena, recording, site), 1):
        positions = site["positions"][side - 1]
        tags = site["starting_tags"][side - 1]
        for position, tag, (kind, tracker, _) in zip(
            positions, tags, units, strict=True
        ):
            key = (side, *position)
            if position[0] != kind or tag & 0xFFFFFFFF != tracker or key in actors:
                raise ValueError(f"ambiguous formation for {recording[1]['id']}: {key}")
            actors[key] = tag
    return actors


def sample_frames(folder, limit):
    ((_, _, game, frames),) = capture_games(folder)
    start = game["start"]
    ticks = sorted(set(game["wire_ticks"]))
    if len(ticks) < 2:
        raise ValueError(f"missing observation cadence in {folder}")
    stride = most_common_stride(b - a for a, b in pairwise(ticks))
    sent = load(frames / "sent.json")
    samples = []
    for tick in ticks:
        if not start <= tick <= start + limit:
            continue
        frame = observation(frames / f"{tick}.pb", tick)
        units = {u.tag: u for u in frame.raw_data.units if u.display_type == 1}
        commands = defaultdict(list)
        for order in sent.get(str(tick), []):
            if (
                order["ability"] in ATTACK
                and order.get("result") == 1
                and not order.get("queued")
            ):
                for tag in order["units"]:
                    commands[tag].append(order)
        samples.append((tick - start, units, commands))
    return stride, samples


def distance(unit, center):
    return math.dist((unit.pos.x, unit.pos.y), center)


def trace(tag, center, start, tracker_death, limit, stride, samples):
    death = tracker_death - start if tracker_death is not None else None
    if death is not None and death > limit:
        death = None
    resets = []
    previous = last = visible = exit_loop = distant = None
    n_cooldown = 0
    regular = True
    for tick, units, commands in samples:
        if tick > limit or (death is not None and tick >= death):
            break
        unit = units.get(tag)
        if unit is None:
            continue
        visible = tick
        if exit_loop is None and distance(unit, center) > SITE_RADIUS:
            exit_loop = tick
        if distant is None:
            for order in commands.get(tag, ()):
                target = order.get("target")
                if target:
                    enemy = units.get(target)
                    far = enemy is not None and distance(enemy, center) > SITE_RADIUS
                else:
                    far = math.dist((order["x"], order["y"]), center) > SITE_RADIUS
                if far:
                    distant = tick
                    break
        if not unit.HasField("weapon_cooldown"):
            continue
        cooldown = unit.weapon_cooldown
        if tick != n_cooldown * stride:
            regular = False
        n_cooldown += 1
        if last is not None and tick - last == stride and cooldown > previous:
            resets.append(tick)
        last, previous = tick, cooldown

    expected_until = min(limit, death - 1) if death is not None else limit
    expected_samples = expected_until // stride + 1
    coverage = "unavailable"
    if n_cooldown:
        coverage = (
            "complete" if regular and n_cooldown == expected_samples else "partial"
        )
    return {
        "reset1": resets[0] if len(resets) >= 1 else None,
        "reset2": resets[1] if len(resets) >= 2 else None,
        "reset3": resets[2] if len(resets) >= 3 else None,
        "cooldown_coverage": coverage,
        "last_cooldown": last,
        "last_visible": visible,
        "death": death,
        "exit": exit_loop,
        "distant_attack": distant,
    }


def compare(cases, arms, limit):
    arena = arena_module()
    names_by_kind = {kind: name for name, kind in arena.UNIT_IDS.items()}
    for case in cases:
        bundle = case["id"]
        parallel_frames = {}
        for name, pairs in paired_recordings(case, arms):
            checks = list(comparison(arena, bundle, name, pairs, limit))
            for check in checks:
                arm = check["arm"]
                if not check["placement_verified"]:
                    raise ValueError(f"missing anchored solo control for {name}")
                solo, run, site = pairs[arm]
                (isolated,) = solo[1]["concurrent"]["fights"]
                if isolated["site"] != site["site"]:
                    raise ValueError(f"mismatched center for {name}")
                solo_actors = formation(arena, solo, isolated)
                parallel_actors = formation(arena, run, site)
                if arm not in parallel_frames:
                    parallel_frames[arm] = sample_frames(arms[arm][1] / bundle, limit)
                solo_frames = sample_frames(arms[arm][0] / name, limit)
                for key, solo_tag in solo_actors.items():
                    side, kind, x, y = key
                    parallel_tag = parallel_actors[key]
                    row = {
                        "arm": arm,
                        "bundle": bundle,
                        "site": name,
                        "side": side,
                        "kind": names_by_kind[kind],
                        "formation_x": x,
                        "formation_y": y,
                        "loops": limit,
                    }
                    for mode, rec, front, tag, frames in (
                        ("solo", solo, isolated, solo_tag, solo_frames),
                        ("parallel", run, site, parallel_tag, parallel_frames[arm]),
                    ):
                        start = rec[1]["start_loop"]
                        row[f"{mode}_start"] = start
                        row[f"{mode}_tag"] = tag
                        row[f"{mode}_step"] = frames[0]
                        result = trace(
                            tag,
                            front["site"],
                            start,
                            rec[2].deaths.get(tag & 0xFFFFFFFF),
                            limit,
                            *frames,
                        )
                        row.update(
                            (f"{mode}_{key}", value) for key, value in result.items()
                        )
                    yield row


def site_score(arena, rec, site, frames, limit, horizon):
    """Keep the early actor window separate from common-horizon losses."""
    _, game, replay = rec
    sides = cohort(arena, rec, site)
    events = [
        trace(
            tag,
            site["site"],
            game["start_loop"],
            replay.deaths.get(tag & 0xFFFFFFFF),
            limit,
            *frames,
        )
        for tag in site["starting_tags"][0]
    ]
    measures = {
        key: sum(row[key] is not None for row in events)
        for key in ("reset1", "reset2", "reset3", "distant_attack", "exit", "death")
    }
    return {
        "start": game["start_loop"],
        "result": site["result"],
        "reason": site.get("reason", ""),
        "actors": len(events),
        "complete": sum(row["cooldown_coverage"] == "complete" for row in events),
        **measures,
        **grade(arena, rec, sides, horizon),
    }


def compare_versions(cases, arms, limit):
    arena = arena_module()
    for label, (control, trial) in arms.items():
        for case in cases:
            folders = {"control": control, "trial": trial}
            names, games = bundles(case, folders)
            horizon = min(r.end - row["start_loop"] for _, row, r in games.values())
            if not 0 < limit <= horizon:
                raise ValueError(f"short observation for {case['id']}")
            frames = {
                mode: sample_frames(root / case["id"], limit)
                for mode, root in folders.items()
            }
            for i, name in enumerate(names):
                row = {
                    "pair": label,
                    "bundle": case["id"],
                    "site": name,
                    "early_loops": limit,
                    "trade_loops": horizon,
                }
                reference = None
                for mode, rec in games.items():
                    site = rec[1]["concurrent"]["fights"][i]
                    signature = (
                        setup(rec, cohort(arena, rec, site)),
                        site["site"],
                        formation(arena, rec, site).keys(),
                    )
                    if reference is not None and signature != reference:
                        raise ValueError(f"incompatible starts for {label} {name}")
                    reference = signature
                    measures = site_score(
                        arena, rec, site, frames[mode], limit, horizon
                    )
                    row.update({f"{mode}_{key}": v for key, v in measures.items()})
                yield row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundles", type=Path)
    parser.add_argument("output", type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--pair",
        nargs=3,
        action="append",
        metavar=("LABEL", "CONTROL", "TRIAL"),
        help="Compare two simultaneous runs by site.",
    )
    mode.add_argument(
        "--arm",
        nargs=3,
        action="append",
        metavar=("LABEL", "SOLO", "PARALLEL"),
    )
    parser.add_argument("--loops", type=int, default=128)
    args = parser.parse_args()
    inputs = args.pair or args.arm
    arms = {label: (Path(a), Path(b)) for label, a, b in inputs}
    if len(arms) != len(inputs) or args.loops <= 0:
        parser.error("provide distinct arm labels and a positive observation window")
    score = compare_versions if args.pair else compare
    rows = list(score(select_cases(args.bundles, []), arms, args.loops))
    if not rows:
        parser.error("no matched sites")
    with args.output.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
