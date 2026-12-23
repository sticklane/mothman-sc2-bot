"""Audit a matched native game pair with the book gas override off and on."""

import argparse
import json
from collections import Counter
from pathlib import Path

from assault_study import replay, score
from book_review import CATALOG, affordable
from loss_sources import UNITS
from native_match import validate_book_trace
from siege_review import OUTCOMES, trace

GAS_COMMANDS = {320: "refinery", 882: "assimilator", 1154: "extractor"}
GAS_BUILDINGS = {"Refinery", "Assimilator", "Extractor"}
OUTCOME_FIELDS = {
    "book_trace",
    "study",
    "checkpoints",
    "stats",
    "score",
    "result",
    "end_tick",
    "player_results",
    "opening_exit",
    "worker_cap_release",
    "expansion_base",
    "expansion_plan",
    "strategy",
    "replay_path",
    "replay_sha256",
}


def check_settings(control, treatment):
    if (
        control.get("book_gas", False) is not False
        or treatment.get("book_gas") is not True
    ):
        raise ValueError("expected book gas off in control and on in treatment")
    for report in (control, treatment):
        if (
            any(
                not report.get(k)
                for k in ("map", "map_sha256", "binary_sha256", "replay_sha256")
            )
            or type(report.get("seed")) is not int
            or type(report.get("player_id")) is not int
            or report["player_id"] not in (1, 2)
            or report.get("gas") is not True
            or not report.get("book_trace")
            or any(
                report.get(key)
                for key in ("neural", "shadow_models", "reinforce_models")
            )
            and not report.get("model_sha256")
        ):
            raise ValueError("missing paired study settings or provenance")

    keys = (control.keys() | treatment.keys()) - OUTCOME_FIELDS - {"book_gas"}
    mismatches = [
        key
        for key in sorted(keys)
        if type(control.get(key)) is not type(treatment.get(key))
        or control.get(key) != treatment.get(key)
        or (key in control) != (key in treatment)
    ]
    shared = control["book_trace"][0]["id"]
    if (
        mismatches
        or {k: v for k, v in control["study"].items() if k != "frames"}
        != {k: v for k, v in treatment["study"].items() if k != "frames"}
        or shared != treatment["book_trace"][0]["id"]
    ):
        raise ValueError(f"unmatched settings: {', '.join(mismatches) or 'study/book'}")
    for report in (control, treatment):
        validate_book_trace(report, shared)
    return shared


def approved_step(row, command, books):
    target = GAS_COMMANDS.get(command.get("ability"))
    if (
        row is None
        or target is None
        or command.get("source") != 1
        or command.get("code") != 1
        or command.get("queue") is not False
        or not command.get("tags")
        or not command.get("target")
        or row["front"]["handoff"]
    ):
        return None
    for step, ready in zip(
        books[row["front"]["active_id"].lower()], row["readiness"], strict=True
    ):
        if (
            step["index"] in row["front"]["steps"]
            and step["kind"] == "build"
            and step["target_sym"] == target
            and ready == [True, True]
            and affordable(step, row["world"])
        ):
            return step["index"]
    return None


def first_change(control, treatment, frames, books, end):
    left, right = frames
    shadow = [
        {row["world"]["frame"]: row for row in arm["book_trace"]}
        for arm in (control, treatment)
    ]
    neutral_changes = 0
    for tick in sorted(left.keys() & right.keys()):
        a, b = left[tick], right[tick]
        neutral_changes += a.get("neutral_tags") != b.get("neutral_tags")
        if {k: v for k, v in a.items() if k not in ("commands", "neutral_tags")} != {
            k: v for k, v in b.items() if k not in ("commands", "neutral_tags")
        }:
            raise ValueError(
                f"observations diverged before the intervention at loop {tick}"
            )
        old, new = a["commands"], b["commands"]
        old_row, new_row = (arm.get(tick) for arm in shadow)
        if old == new:
            if old_row != new_row:
                raise ValueError(
                    f"book traces diverged before the intervention at loop {tick}"
                )
            continue
        if (
            old_row is None
            or new_row is None
            or {k: v for k, v in old_row.items() if k != "orders"}
            != {k: v for k, v in new_row.items() if k != "orders"}
        ):
            raise ValueError(
                f"book traces diverged before the intervention at loop {tick}"
            )
        index = next(
            (i for i, (x, y) in enumerate(zip(old, new)) if x != y),
            min(len(old), len(new)),
        )
        previous = old[index] if index < len(old) else None
        proposed = new[index] if index < len(new) else None
        step = approved_step(new_row, proposed, books) if proposed else None
        if (
            tick < treatment["study"]["start"]
            or step is None
            or previous is not None
            and {k: v for k, v in previous.items() if k != "code"}
            == {k: v for k, v in proposed.items() if k != "code"}
        ):
            raise ValueError(
                f"first changed command is not an approved gas purchase at loop {tick}"
            )
        return {
            "tick": tick,
            "command_index": index,
            "book_step": step,
            "symbol": GAS_COMMANDS[proposed["ability"]],
            "control": old[index:],
            "treatment": new[index:],
        }, neutral_changes
    if left.keys() != right.keys() or control["result"] != treatment["result"]:
        raise ValueError(
            f"outcomes or clocks diverged without an intervention through loop {end}"
        )
    return None, neutral_changes


def state(report, game, player, cutoff):
    rows = [row for row in game["kills"] if row[0] <= cutoff]
    checkpoint = next(
        (row for row in report["checkpoints"] if row["tick"] == cutoff), None
    )
    income = report.get("score") if report["end_tick"] == cutoff else None
    commands = Counter(
        str(command["ability"])
        for frame in report["study"]["frames"]
        if frame["tick"] < cutoff
        for command in frame["commands"]
        if command["source"] == 1 and command["code"] == 1
    )
    stats = report["stats"]
    timings = {
        key: tick if isinstance(tick, int) and tick <= cutoff else None
        for key in (
            "first_gas_income",
            "last_gas_order",
            "first_army_order",
            "speed_order",
            "speed_complete",
        )
        for tick in [stats.get(key)]
    }
    return {
        "result": report["result"],
        "end_tick": report["end_tick"],
        "our_losses": score(rows, player),
        "enemy_losses": score(rows, 3 - player),
        "untagged_replay_losses": [
            row for row in game["untagged_losses"] if row[0] <= cutoff
        ],
        "income_at_cutoff": {
            key: income.get(key) for key in ("collected_minerals", "collected_vespene")
        }
        if income is not None
        else None,
        "checkpoint_at_cutoff": checkpoint,
        "accepted_production_by_ability": commands,
        "replay_trained_units": Counter(
            name
            for tick, side, name, *_ in game["born"]
            if side == player and 0 < tick <= cutoff and name in UNITS
        ),
        "replay_gas_structures": [
            {
                "symbol": name,
                "foundation_tick": tick,
                "complete_tick": done if done is not None and done <= cutoff else None,
            }
            for tick, side, name, _, _, done, *_ in game["buildings"]
            if side == player and 0 < tick <= cutoff and name in GAS_BUILDINGS
        ],
        "timings": timings,
        "replay_speed_complete": next(
            (
                tick
                for tick, side, name in game["upgrades"]
                if side == player
                and tick <= cutoff
                and name.lower() == "zerglingmovementspeed"
            ),
            None,
        ),
        "opening_exit": report["opening_exit"]
        if report["opening_exit"] and report["opening_exit"][0] <= cutoff
        else None,
    }


def review(control, treatment, catalog_path=CATALOG):
    opening = check_settings(control, treatment)
    frames = [trace(arm) for arm in (control, treatment)]
    cutoff = max(frames[0].keys() & frames[1].keys())
    catalog = json.loads(catalog_path.read_text())
    books = {
        book["id"].lower(): book["steps"]
        for book in catalog["books"] + catalog["followups"]
    }
    change, neutral_changes = first_change(control, treatment, frames, books, cutoff)
    prefix = change["tick"] if change else cutoff

    def prefix_checkpoints(arm):
        return [row for row in arm["checkpoints"] if row["tick"] <= prefix]

    if prefix_checkpoints(control) != prefix_checkpoints(treatment):
        raise ValueError("checkpoint state diverged before the changed command")
    if change is None and control.get("score") != treatment.get("score"):
        raise ValueError("final score diverged without an intervention")
    games = [replay(arm) for arm in (control, treatment)]
    for field in ("patch", "build", "map", "speed", "bases", "names"):
        if games[0][field] != games[1][field]:
            raise ValueError(f"replays disagree on {field}")
    player = control["player_id"]
    for arm, game in zip((control, treatment), games, strict=True):
        if game["result"][player - 1] != OUTCOMES.get(arm["result"], 0):
            raise ValueError("match outcome disagrees with the replay")
    for field in ("kills", "untagged_losses"):
        a, b = ([row for row in game[field] if row[0] <= prefix] for game in games)
        if a != b:
            raise ValueError(
                f"replay losses diverged before the changed command ({field})"
            )
    return {
        "opening": opening,
        "seed": control["seed"],
        "cutoff_tick": cutoff,
        "verified_through_loop": prefix,
        "prefix_neutral_digest_changes": neutral_changes,
        "change": change,
        "control": state(control, games[0], player, cutoff),
        "treatment": state(treatment, games[1], player, cutoff),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("treatment", type=Path)
    args = parser.parse_args()
    try:
        report = review(
            json.loads(args.control.read_text()), json.loads(args.treatment.read_text())
        )
    except (KeyError, TypeError, ValueError, OSError) as exc:
        parser.exit(2, f"{parser.prog}: {exc}\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
