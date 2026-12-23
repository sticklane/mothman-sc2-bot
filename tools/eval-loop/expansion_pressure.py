"""Compare archived, matched expansion-pressure siege runs."""

import argparse
import json
import math
from pathlib import Path

from assault_study import replay, score
from siege_review import OUTCOMES, SETTINGS, trace

REQUIRED_SETTINGS = set(SETTINGS) - {"source_replay", "neural"}
OPTIONAL_SETTINGS = (
    "source_replay",
    "opponent_requested",
    "auto_opening",
    "batch_waves",
    "twelve_pool",
    "potential_model",
    "reinforce_models",
    "finish_site",
    "guard_expansion",
    "guard_step",
    "pylon_only",
    "natural_battery",
    "escort_battery",
    "pair_supply",
    "pair_budget",
    "early_pair",
    "boost_pair",
    "break_chase",
    "yield_ground",
    "pursue_worker",
    "split_fire",
    "intercept",
)
STRATEGY = ("owm_features", "goal_features", "prediction", "activations", "flow")


def settings(control, treatment):
    shared = {}
    for key in sorted(REQUIRED_SETTINGS):
        if key not in control or key not in treatment or control[key] != treatment[key]:
            raise ValueError(f"missing or unequal setting {key}")
        shared[key] = control[key]
    for key in OPTIONAL_SETTINGS:
        if (key in control) != (key in treatment) or control.get(key) != treatment.get(
            key
        ):
            raise ValueError(f"unequal setting {key}")
    if not all(control.get(key) for key in ("binary_sha256", "map_sha256")):
        raise ValueError("missing binary or map hash")
    if not all(control["model_sha256"].get(key) for key in ("neural", "owm")):
        raise ValueError("missing neural or OWM model hash")
    if bool(control.get("potential_model")) != bool(
        control["model_sha256"].get("potential")
    ):
        raise ValueError("potential model and hash disagree")
    if control["expand"] is not True or treatment.get("neural") is not True:
        raise ValueError("expected expansion with the live model in the treatment")
    if treatment.get("shadow_models") or control.get("reinforce_models"):
        raise ValueError("conflicting model settings")
    if (
        control.get("neural") is False
        and control.get("shadow_models") is True
        and "mineral_support" not in control
        and "mineral_support" not in treatment
    ):
        intervention = "models"
    elif (
        control.get("neural") is True
        and not control.get("shadow_models")
        and "mineral_support" not in control
        and treatment.get("mineral_support") is True
    ):
        intervention = "mineral_support"
    else:
        raise ValueError(
            "expected a shadow-model control or an untreated model control"
        )
    siege = control["siege"]
    if siege != treatment["siege"] or not siege.get("waves"):
        raise ValueError("unequal or missing injected siege waves")
    start = control["study"]["start"]
    first_wave = min(wave["tick"] for wave in siege["waves"])
    if (
        start != treatment["study"]["start"]
        or not start <= first_wave < control["loop_limit"]
    ):
        raise ValueError("unequal study window or invalid first wave")
    return shared, intervention


def strategy_at(match):
    rows = match["strategy"]
    lookup = {row["tick"]: row for row in rows}
    if len(lookup) != len(rows):
        raise ValueError("duplicate strategy tick")
    return lookup


def outgoing(command):
    return {key: value for key, value in command.items() if key != "code"}


def prefix(control, treatment, traces):
    before, after = traces
    samples = zip(before.items(), after.items())
    strategies = [strategy_at(match) for match in (control, treatment)]
    neutral_differences = 0
    for (tick, a), (other_tick, b) in samples:
        if tick != other_tick:
            raise ValueError(
                f"observation clock diverged before a changed command at {tick}"
            )
        if (
            a["digest"] != b["digest"]
            or a.get("units") != b.get("units")
            or a.get("queued") != b.get("queued")
        ):
            raise ValueError(f"observation diverged before a changed command at {tick}")
        neutral_differences += a.get("neutral_tags") != b.get("neutral_tags")
        old, new = a["commands"], b["commands"]
        if tick < min(control["end_tick"], treatment["end_tick"]) or old or new:
            left, right = (rows.get(tick) for rows in strategies)
            if (
                left is None
                or right is None
                or any(key not in left or key not in right for key in STRATEGY)
            ):
                raise ValueError(f"missing shared strategy evidence at {tick}")
            if left != right:
                raise ValueError(f"strategy evidence or prediction diverged at {tick}")
        for index, (ca, cb) in enumerate(zip(old, new)):
            if outgoing(ca) != outgoing(cb):
                break
            if ca["code"] != cb["code"]:
                raise ValueError(
                    f"command result diverged before a changed command at {tick}"
                )
        else:
            index = min(len(old), len(new))
        if index < max(len(old), len(new)):
            return {
                "tick": tick,
                "command_index": index,
                "control": old[index:],
                "treatment": new[index:],
                "neutral_tag_differences": neutral_differences,
            }
    if before.keys() != after.keys() or control["result"] != treatment["result"]:
        raise ValueError("clocks or outcomes diverged without a changed command")
    return {"tick": None, "neutral_tag_differences": neutral_differences}


def end_metrics(match, frames, game):
    tick = match["end_tick"]
    cp = max(
        (point for point in match["checkpoints"] if point["tick"] <= tick),
        key=lambda p: p["tick"],
    )
    bases = cp["bases"]
    side = match["player_id"]
    stats = match["stats"]
    return {
        "replay_path": match["replay_path"],
        "replay_sha256": match["replay_sha256"],
        "terminal": {"tick": tick, "result": match["result"]},
        "economy": {
            "tick": cp["tick"],
            "halls": cp["halls"],
            "mining_halls": sum(
                base["assigned"] > base["in_transit"] for base in bases
            ),
            "mineral_workers": sum(
                base["assigned"] - base["in_transit"] for base in bases
            ),
            "gas_workers": cp["gas_workers"],
            "workers": cp["workers"] + cp["hidden_workers"],
            "mineral_bank": cp["minerals"],
            "gas_bank": cp["gas"],
            "bases": bases,
            "collected_minerals": (match.get("score") or {}).get("collected_minerals"),
            "collected_vespene": (match.get("score") or {}).get("collected_vespene"),
        },
        "expansion_order": stats["expansion_order"],
        "expansion_complete": stats["expansion_complete"],
        "expansion_base": match["expansion_base"],
        "losses": score(game["kills"], side),
        "opponent_losses": score(game["kills"], 3 - side),
        "rejected": stats["rejected"],
        "delayed_errors": stats["delayed_errors"],
        "rejected_commands": [
            {"tick": loop, **command}
            for loop, frame in frames.items()
            for command in frame["commands"]
            if command["code"] != 1
        ],
    }


def compare(control, treatment):
    shared, intervention = settings(control, treatment)
    runs = (control, treatment)
    frames = [trace(match) for match in runs]
    change = prefix(control, treatment, frames)
    games = [replay(match) for match in runs]
    for key in ("patch", "build", "map", "speed", "bases"):
        if games[0][key] != games[1][key]:
            raise ValueError(f"replay setting differs on {key}")
    side = control["player_id"]
    if [math.floor(point) for point in control["siege"]["home"]] != games[0]["bases"][
        str(side)
    ][1:3]:
        raise ValueError("siege home differs from replay start")
    for match, game in zip(runs, games, strict=True):
        if game["result"][side - 1] != OUTCOMES.get(match["result"], 0):
            raise ValueError("terminal result differs from replay")
    until = max(frames[0]) if change["tick"] is None else change["tick"]
    prior_kills = [[row for row in game["kills"] if row[0] <= until] for game in games]
    if prior_kills[0] != prior_kills[1]:
        raise ValueError("replay losses diverged before a changed command")
    shared_end = min(match["end_tick"] for match in runs)
    same_clock = {}
    for label, game in zip(("control", "treatment"), games, strict=True):
        kills = [row for row in game["kills"] if row[0] <= shared_end]
        same_clock[label] = {
            "losses": score(kills, side),
            "opponent_losses": score(kills, 3 - side),
        }
    return {
        "matched_losses": {"tick": shared_end, **same_clock},
        "equal_end_tick": control["end_tick"] == treatment["end_tick"],
        "intervention": intervention,
        "settings": shared,
        "siege": control["siege"],
        "first_command_change": change,
        **{
            label: end_metrics(match, sample, game)
            for label, match, sample, game in zip(
                ("control", "treatment"), runs, frames, games, strict=True
            )
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "control", type=Path, help="shadow-model or untreated model report"
    )
    parser.add_argument(
        "treatment", type=Path, help="live model or mineral-support report"
    )
    args = parser.parse_args()
    try:
        result = compare(
            json.loads(args.control.read_text()), json.loads(args.treatment.read_text())
        )
    except (OSError, KeyError, TypeError, ValueError) as error:
        parser.exit(1, f"invalid expansion-pressure pair: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
