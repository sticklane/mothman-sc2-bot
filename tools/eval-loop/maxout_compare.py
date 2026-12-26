"""Compare matched maxout matrices using their original four-loop traces."""

import argparse
import json
import re
from pathlib import Path

import maxout_duel
from maxout import LOOPS_PER_MINUTE, elapsed
from maxout_review import analyze
from native_opening import sha256

CASE_FIELDS = ("id", "profile", "race", "opponent", "policy")
INPUT_FIELDS = ("map", "map_sha256", "seed", "limit")
RACES = ("Terran", "Protoss", "Zerg")


def read_matrix(path):
    matrix = json.loads(path.read_bytes())
    if not isinstance(matrix, list) or not matrix:
        raise ValueError(f"{path}: expected a nonempty matrix")
    cases = {}
    for row in matrix:
        name = row["id"]
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9-]+", name):
            raise ValueError(f"{path}: invalid case ID")
        if name in cases:
            raise ValueError(f"{path}: duplicate case {name}")
        cases[name] = row
    if len({row["binary_sha256"] for row in cases.values()}) != 1:
        raise ValueError(f"{path}: mixed executable builds")
    return cases


def measure(folder, row):
    case = {key: row[key] for key in CASE_FIELDS}
    name = case["id"]
    policy = case["policy"]
    if (
        not isinstance(policy, dict)
        or policy.keys() - set(maxout_duel.POLICY_FLAGS)
        or any(type(enabled) is not bool for enabled in policy.values())
    ):
        raise ValueError(f"{name}: invalid maxout policy")
    report = json.loads((folder / f"{name}.json").read_bytes())
    host, guest = report["host"], report["guest"]
    if (
        case != report["case"]
        or row["race"] not in RACES
        or any(
            row[key] != report[key]
            for key in ("map", "map_sha256", "binary_sha256", "replay_sha256")
        )
        or sha256(folder / f"{name}.SC2Replay") != row["replay_sha256"]
    ):
        raise ValueError(f"{name}: matrix and saved trace or replay disagree")
    maxout_duel.verify(
        host, guest, row["seed"], case["race"], case["opponent"], row["limit"]
    )
    if host["opponent_requested"] != case["opponent"] or any(
        bool(host.get(flag)) != policy.get(flag, False)
        for flag in maxout_duel.POLICY_FLAGS
    ):
        raise ValueError(
            f"{name}: trace was produced with a different policy or opponent"
        )
    if row["result"] != "Maxed" or host["result"] != "Maxed":
        raise ValueError(f"{name}: incomplete maxout")
    review = analyze(host)
    tick = review["first_used_200"]
    if (
        tick != host["end_tick"]
        or tick != row["end_tick"]
        or row["final"] != host["checkpoints"][-1]
    ):
        raise ValueError(f"{name}: trace did not end at its first maxout")
    return {
        "capped": review["supply_at_cap"]["total_loops"],
        "maxout": tick,
        "one_slot": review["one_slot_army_wait"]["total_loops"],
    }


def compare(baseline, candidate):
    base, trial = read_matrix(baseline), read_matrix(candidate)
    if base.keys() != trial.keys():
        raise ValueError(
            "case sets differ "
            f"(baseline only {sorted(base.keys() - trial.keys())}, "
            f"candidate only {sorted(trial.keys() - base.keys())})"
        )
    pairs = []
    for name, old in base.items():
        new = trial[name]
        mismatch = [
            key for key in (*CASE_FIELDS, *INPUT_FIELDS) if old[key] != new[key]
        ]
        if mismatch:
            raise ValueError(f"{name}: inputs differ in {', '.join(mismatch)}")
        pairs.append(
            {
                "id": name,
                "race": old["race"],
                "rush": old["policy"].get("rush_goal", False),
                "baseline": measure(baseline.parent, old),
                "candidate": measure(candidate.parent, new),
            }
        )
    return pairs


def paired_time(old, new):
    seconds = 60 * (new - old) / LOOPS_PER_MINUTE
    return f"{elapsed(old)} → {elapsed(new)} ({seconds:+.1f}s)"


def markdown(pairs):
    lines = [
        "# Paired maxout supply comparison",
        "",
        "Capped time counts intervals at the active cap below 200. First 200 uses committed supply, including queued units. Deltas are candidate minus baseline and counts use unrounded game loops. Random profiles are grouped by their pinned race.",
        "",
        "| Group | Pairs | Mean capped per game | Fewer capped | Mean first 200 | Faster | Total capped | Total first 200 | Mean one-slot army wait |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    groups = [
        (
            f"{race} {'rush' if rush else 'standard'}",
            [pair for pair in pairs if pair["race"] == race and pair["rush"] == rush],
        )
        for race in RACES
        for rush in (False, True)
    ]
    for label, group in [*groups, ("All", pairs)]:
        if not group:
            continue
        size = len(group)
        totals = {
            metric: [
                sum(pair[side][metric] for pair in group)
                for side in ("baseline", "candidate")
            ]
            for metric in ("capped", "maxout", "one_slot")
        }
        mean = {
            metric: paired_time(old / size, new / size)
            for metric, (old, new) in totals.items()
        }
        fewer, faster = (
            sum(pair["candidate"][metric] < pair["baseline"][metric] for pair in group)
            for metric in ("capped", "maxout")
        )
        lines.append(
            f"| {label} | {size} | {mean['capped']} | {fewer}/{size} | {mean['maxout']} | {faster}/{size} | "
            f"{paired_time(*totals['capped'])} | {paired_time(*totals['maxout'])} | {mean['one_slot']} |"
        )
    for label, group in groups:
        if not group:
            continue
        lines += [
            "",
            f"## {label}",
            "",
            "| Case | Capped time | First 200 | One-slot army wait |",
            "| --- | ---: | ---: | ---: |",
        ]
        for pair in group:
            old, new = pair["baseline"], pair["candidate"]
            lines.append(
                f"| {pair['id']} | {paired_time(old['capped'], new['capped'])} | "
                f"{paired_time(old['maxout'], new['maxout'])} | {paired_time(old['one_slot'], new['one_slot'])} |"
            )
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    try:
        print(markdown(compare(args.baseline, args.candidate)))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
