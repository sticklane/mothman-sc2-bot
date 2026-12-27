"""Compare an earlier mineral walk with the original policy on train-only drills."""

import argparse
import json
import math
from collections import defaultdict
from pathlib import Path

from guard_progress import WORKERS
from micro_contrast import paired_reports
from micro_receipts import capture_games, load, observation
from micro_transfer import front
from worker_cohorts import outcome


def added_walk(change, trial):
    """Require a single extra immediate Gather with all other orders unchanged."""
    left, right = (
        change[side].get("action", {}).get("actions", [])
        for side in ("recorded", "alternate")
    )
    original, candidate = (right, left) if trial else (left, right)
    if len(candidate) != len(original) + 1:
        return None
    for index, action in enumerate(candidate):
        cmd = action.get("action_raw", {}).get("unit_command", {})
        if (
            cmd.get("ability_id") == 3666
            and cmd.get("target_unit_tag")
            and cmd.get("unit_tags")
            and not cmd.get("queue_command")
            and candidate[:index] + candidate[index + 1 :] == original
        ):
            tags = {int(t) for t in cmd["unit_tags"]}
            for other in original:
                prior = other.get("action_raw", {}).get("unit_command", {})
                if not tags.isdisjoint(map(int, prior.get("unit_tags", []))):
                    return None
            return tags, int(cmd["target_unit_tag"])
    return None


def walk(folder, report, trial):
    change = report["runs"][1]["first_difference"]
    if not change or not (order := added_walk(change, trial)):
        return None
    tags, target = order
    ((_, run, game, frames),) = capture_games(folder)
    tick = change["tick"]
    if not run["start_loop"] <= tick < run["end_loop"]:
        return None

    def units(t):
        return {u.tag: u for u in observation(frames / f"{t}.pb", t).raw_data.units}

    def site(unit):
        return front(run, (unit.pos.x, unit.pos.y))

    opening, current = units(run["start_loop"]), units(tick)
    patch = current.get(target)
    if not patch or patch.alliance != 3 or patch.mineral_contents <= 0:
        return None
    destination = site(patch)
    setup = run["two_base_setup"][destination]
    pads = sorted(
        (math.dist(setup["xy"], (unit.pos.x, unit.pos.y)), unit.tag)
        for unit in current.values()
        if unit.alliance == 3
        and unit.mineral_contents > 0
        and site(unit) == destination
    )
    if target not in {tag for _, tag in pads[: setup["mining_line"]["patches"]]}:
        return None

    def mining(worker):
        if not worker.orders:
            return False
        field = current.get(worker.orders[0].target_unit_tag)
        return (
            field
            and field.alliance == 3
            and field.mineral_contents > 0
            and site(field) == site(worker)
        )

    if not tags.issubset(run["p1_start_tags"]) or any(
        tag not in opening
        or tag not in current
        or opening[tag].alliance != 1
        or opening[tag].unit_type not in WORKERS
        or site(opening[tag]) == destination
        or site(current[tag]) == destination
        or not mining(current[tag])
        or any(o.target_unit_tag == target for o in current[tag].orders)
        for tag in tags
    ):
        return None
    if trial:
        sent = load(frames / "sent.json").get(str(tick), [])
        if not any(
            type(o["result"]) is int
            and o["result"] == 1
            and not o["queued"]
            and o["ability"] == 3666
            and o["target"] == target
            and set(o["units"]) == tags
            for o in sent
        ):
            return None
        later = next(
            (t for t in game["wire_ticks"] if tick < t <= run["end_loop"]), None
        )
        if later is None:
            return None
        after = units(later)
        if any(
            t not in after
            or not after[t].orders
            or after[t].orders[0].target_unit_tag != target
            for t in tags
        ):
            return None

    # SC2 assigns different tags across games. Identify recipients by
    # their unique placement in the common release formation.
    def identity(unit):
        return (unit.unit_type, unit.pos.x, unit.pos.y)

    workers = [
        identity(u)
        for u in opening.values()
        if u.alliance == 1 and u.unit_type in WORKERS
    ]
    if len(workers) != len(set(workers)):
        return None
    return {
        "origin": site(opening[min(tags)]),
        "recipients": sorted(identity(opening[tag]) for tag in tags),
        "patch": [patch.pos.x, patch.pos.y],
        "workers": len(tags),
        "offset": tick - run["start_loop"],
    }


def preference(cohorts, scores, origin):
    """Only credit survival gains consistent with the net result of both fights."""
    saved = cohorts[0][origin]["dead"] - cohorts[1][origin]["dead"]
    delta = scores[1] - scores[0]
    losses = [sum(group["dead"] for group in side.values()) for side in cohorts]
    if saved * delta <= 0 or (losses[0] - losses[1]) * saved < 0:
        return None
    return "earlier" if saved > 0 else "original"


def fit(audit):
    """Fit the binary choice with one equally weighted vote per source replay."""
    votes = defaultdict(list)
    for row in audit:
        if "preference" in row:
            votes[row["origin"]].append(1 if row["preference"] == "earlier" else -1)
    means = {key: sum(group) / len(group) for key, group in votes.items()}
    return {
        "by_origin": means,
        "choice": "earlier" if sum(means.values()) > 0 else "original",
        "pairs": audit,
    }


def same_layout(a, b):
    """Require the same formations and active mining jobs. Facing can vary."""
    setup = a.get("two_base_setup")
    if not setup or setup != b.get("two_base_setup"):
        return False
    if not a.get("category") == b.get("category") == "runby-defense":
        return False
    for site in ("main", "natural"):
        line = setup.get(site, {})
        if not line.get("positions") or not line.get("miners"):
            return False
        mining = line.get("mining_line", {})
        if not mining.get("all_mining") or not mining.get("patches"):
            return False
    return True


def feedback(pairs, splits):
    from micro_feedback import RESERVED, verified_pairs

    reserved = {r["origin_match_id"] for r in load(RESERVED)["scenarios"]}
    used, audit = set(), []
    for left, right, *arenas in pairs:
        # Use team scores. Guard line scores deliberately exclude transferred miners.
        for dirs, _, scenes, outcomes, note in verified_pairs(
            [(left, right)], splits, reserved, audit, used
        ):
            if not same_layout(*scenes):
                note["skip"] = "different_release"
                continue
            try:
                cohorts = [
                    outcome(s, o["replay"])
                    for s, o in zip(scenes, outcomes, strict=True)
                ]
            except ValueError as exc:
                note.update(skip="unverified_workers", error=str(exc))
                continue
            note["matchup"] = scenes[0]["race"][0] + "v" + scenes[0]["enemy_race"][0]
            note["cohorts"] = cohorts
            reports = paired_reports(dirs, arenas, scenes, note)
            if [r["sha"] for r in reports] != note["replays"]:
                raise ValueError("replay and capture disagree")
            walks = [walk(dirs[i], reports[i], i == 1) for i in range(2)]
            note["walks"] = walks
            if not all(walks) or walks[0] != walks[1]:
                note["skip"] = "unconfirmed_transfer"
                continue
            used.update(note["replays"])
            direction = preference(cohorts, note["scores"], walks[0]["origin"])
            if direction:
                note["worker_front"] = walks[0]["origin"]
                note["preference"] = direction
            else:
                note["skip"] = "no_joint_gain"
    return audit


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("splits", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument(
        "--contrast",
        action="append",
        nargs=4,
        type=Path,
        required=True,
        metavar=("BASE", "TRIAL", "BASE_ARENA", "TRIAL_ARENA"),
    )
    args = p.parse_args()
    audit = feedback(args.contrast, load(args.splits))
    result = fit(audit)
    args.out.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    for row in audit:
        print(row["case"], row.get("preference") or row["skip"], row.get("scores"))
    print(result["choice"], "distinct origins", len(result["by_origin"]))
