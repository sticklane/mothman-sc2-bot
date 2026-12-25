"""Measure when a local main-army volley change affects an entire SC2 opening."""

import argparse
import json
from pathlib import Path

from assault_study import frames, replay, score

SETTINGS = (
    "binary_sha256",
    "map_sha256",
    "seed",
    "caps",
    "difficulty",
    "requested",
    "race",
    "opponent",
    "opponent_requested",
    "player_id",
    "wait_for_support",
    "expand",
    "gas",
    "neural",
    "auto_opening",
    "cohesion",
    "counterattack",
    "detachment",
    "twelve_pool",
)


def intervention(base, candidate, start, end):
    """Retain other layers' displacements, including a missing army command."""
    churn = 0
    for left, right in zip(base[: end // 4], candidate[: end // 4], strict=True):
        tick = left["tick"]
        churn += left["neutral_tags"] != right["neutral_tags"]
        if (
            tick != right["tick"]
            or left["digest"] != right["digest"]
            or left["bank"] != right["bank"]
        ):
            raise ValueError(f"state changed before commands at {tick}")
        if tick >= start and left["units"] != right["units"]:
            raise ValueError(f"units changed before commands at {tick}")
        if left["commands"] == right["commands"]:
            continue
        if tick < start:
            raise ValueError(f"commands changed before activation at {tick}")

        def commands(row, army):
            return [c for c in row["commands"] if (c["source"] == 2) == army]

        if commands(left, True) == commands(right, True):
            raise ValueError(f"first difference has no main army order at {tick}")
        if any(c["code"] != 1 for row in (left, right) for c in commands(row, True)):
            raise ValueError("rejected army order")
        return {
            "tick": tick,
            "other_commands_changed": commands(left, False) != commands(right, False),
            "control": left["commands"],
            "trial": right["commands"],
            "neutral_tag_differences": churn,
        }
    return {"tick": None, "neutral_tag_differences": churn}


def measure(source, paths, start, end):
    control = json.loads(source.read_bytes())
    if control.get("ranged_volley") or control["study"]["start"] != 4:
        raise ValueError("use the unmodified control traced from loop four")
    if not 0 <= start < end <= control["end_tick"] or start % 4 or end % 4:
        raise ValueError("invalid comparison interval")
    baseline = frames(control, allow_terminal=True)
    game = replay(control)
    rows = []
    for path in [source, *paths]:
        run = json.loads(path.read_bytes())
        if (
            any(run.get(k) != control.get(k) for k in SETTINGS)
            or run["end_tick"] < end
            or ("support_tech" in run) != ("support_tech" in control)
        ):
            raise ValueError(f"mismatched run {path}")
        if path != source and run.get("ranged_volley") is not True:
            raise ValueError(f"missing ranged volley acknowledgement in {path}")
        active = run["study"]["start"]
        if active >= end:
            raise ValueError("activation outside observed interval")
        observed = frames(run, allow_terminal=True)
        change = intervention(baseline, observed, active, end)
        data = replay(run) if path != source else game
        stop = change["tick"] or end
        if [r for r in data["kills"] if r[0] <= stop] != [
            r for r in game["kills"] if r[0] <= stop
        ]:
            raise ValueError("casualties changed before commands")
        events = [r for r in data["kills"] if start < r[0] <= end]
        side = run["player_id"]
        ours, theirs = (score(events, i) for i in (side, 3 - side))
        rows.append(
            {
                "replay": run["replay_sha256"],
                "path": str(path),
                "enabled_from": active if path != source else None,
                "change": change,
                "ours": ours,
                "enemy": theirs,
                "trade": theirs["known_value"] - ours["known_value"],
            }
        )
    return {
        "start": start,
        "end": end,
        "binary": control["binary_sha256"],
        "runs": rows,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("trials", type=Path, nargs="+")
    parser.add_argument("--start", type=int, required=True)
    parser.add_argument("--end", type=int, required=True)
    args = parser.parse_args()
    print(
        json.dumps(measure(args.control, args.trials, args.start, args.end), indent=2)
    )
