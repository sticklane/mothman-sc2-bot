"""Compare matched maxout matrices using their original four-loop traces."""

import argparse
import json
import re
import sys
from pathlib import Path

import maxout_duel
from clips import _streams
from maxout import LOOPS_PER_MINUTE, capped_interval, elapsed
from maxout_review import analyze, production_readiness
from native_opening import sha256

CASE_FIELDS = ("id", "profile", "race", "opponent", "policy")
INPUT_FIELDS = ("map", "map_sha256", "seed", "limit")
RACES = ("Terran", "Protoss", "Zerg")
TOWN_HALL = {"Terran": b"CommandCenter", "Protoss": b"Nexus", "Zerg": b"Hatchery"}


def start_position(replay, host):
    """The same requested seed can still put the host on opposite sides."""
    player = host["player_id"]
    if type(player) is not int or player not in (1, 2):
        raise ValueError(f"{replay}: invalid host player")
    with _streams(replay) as (archive, _, protocol):
        events = protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        )
        for event in events:
            if event["_gameloop"] > 0:
                break
            if (
                event["_event"].endswith(".SUnitBornEvent")
                and event.get("m_controlPlayerId") == player
                and event.get("m_unitTypeName") == TOWN_HALL[host["race"]]
            ):
                return event["m_x"], event["m_y"]
    raise ValueError(f"{replay}: missing starting town hall")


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
        "spawn": start_position(folder / f"{name}.SC2Replay", host),
        "clean": review["clean"],
        "capped": review["supply_at_cap"]["total_loops"],
        "first_capped": review["supply_at_cap"]["first"],
        "maxout": tick,
        **{f"used_{m['supply']}": m["tick"] for m in review["supply_milestones"]},
        "one_slot": review["one_slot_army_wait"]["total_loops"],
        **production_readiness(host),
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


def mean_time(group, key):
    old = sum(pair["baseline"][key] for pair in group) / len(group)
    new = sum(pair["candidate"][key] for pair in group) / len(group)
    return paired_time(old, new)


def markdown(pairs):
    matched = [p for p in pairs if p["baseline"]["spawn"] == p["candidate"]["spawn"]]
    lines = [
        "# Paired maxout supply comparison",
        "",
        "A clean case reaches 200/200 and spends zero observed loops at or above the active cap below 200. First 200 uses committed supply, including queued units. Deltas are candidate minus baseline and counts use unrounded game loops. Random profiles are grouped by their pinned race.",
        "",
        f"Starting town halls matched in {len(matched)} of {len(pairs)} pairs. The full groups include both sides of the map. The same-start row includes only pairs with identical starting coordinates. Mining paths can still differ.",
        "",
        "| Group | Pairs | Mean capped per game | Fewer capped | Mean first 200 | Faster | Total capped | Total first 200 | Mean one-slot army wait | Clean cases |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    groups = [
        (
            f"{race} {'rush' if rush else 'standard'}",
            [pair for pair in pairs if pair["race"] == race and pair["rush"] == rush],
        )
        for race in RACES
        for rush in (False, True)
    ]
    for label, group in [*groups, ("All", pairs), ("Same start", matched)]:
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
        clean_old, clean_new = (
            sum(pair[side]["clean"] for pair in group)
            for side in ("baseline", "candidate")
        )
        lines.append(
            f"| {label} | {size} | {mean['capped']} | {fewer}/{size} | {mean['maxout']} | {faster}/{size} | "
            f"{paired_time(*totals['capped'])} | {paired_time(*totals['maxout'])} | {mean['one_slot']} | "
            f"{clean_old}/{size} → {clean_new}/{size} |"
        )
    lines += [
        "",
        "## Did production keep up?",
        "",
        "Mean time to first reach each used supply level in the same paired games. A change can reduce time at cap by producing fewer units.",
        "",
        "| Group | 60 supply | 100 supply | 160 supply | 200 supply |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for label, group in groups:
        if not group:
            continue
        cells = [label] + [mean_time(group, f"used_{s}") for s in (60, 100, 160, 200)]
        lines.append("| " + " | ".join(cells) + " |")
    lines += [
        "",
        "## Could a producer use the supply?",
        "",
        "Mean time per game with enough minerals for a basic army order or a worker below target. Ready counts a free producer at cap. When both are ready that time counts once. The two Larva columns cover Zerg waits with and without supply room. Book priorities and resource reservations can still prevent an order.",
        "",
        "| Group | Ready at cap | Army only | Worker only | Both | Capped without Larva | Room without Larva |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, group in groups:
        if not group:
            continue
        cells = [label]
        for key in (
            "cap_ready_loops",
            "cap_army_only_loops",
            "cap_worker_only_loops",
            "cap_both_loops",
            "cap_no_larva_loops",
            "room_no_larva_loops",
        ):
            if "larva" in key and group[0]["race"] != "Zerg":
                cells.append("n/a")
            else:
                cells.append(mean_time(group, key))
        lines.append("| " + " | ".join(cells) + " |")
    for label, group in groups:
        if not group:
            continue
        lines += [
            "",
            f"## {label}",
            "",
            "| Case | Capped time | First 200 | One-slot army wait | Ready at cap | Starting town hall | First capped interval |",
            "| --- | ---: | ---: | ---: | ---: | --- | --- |",
        ]
        for pair in group:
            old, new = pair["baseline"], pair["candidate"]
            lines.append(
                f"| {pair['id']} | {paired_time(old['capped'], new['capped'])} | "
                f"{paired_time(old['maxout'], new['maxout'])} | {paired_time(old['one_slot'], new['one_slot'])} | "
                f"{paired_time(old['cap_ready_loops'], new['cap_ready_loops'])} | "
                f"{old['spawn']} → {new['spawn']} | "
                f"{capped_interval(old['first_capped'])} → {capped_interval(new['first_capped'])} |"
            )
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    sys.path.append(str(Path.home() / "sc2-local-arena" / "pylibs"))
    try:
        print(markdown(compare(args.baseline, args.candidate)))
    except ModuleNotFoundError as exc:
        parser.error(f"SC2 replay decoding needs mpyq and s2protocol ({exc})")
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
