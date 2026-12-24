"""Compare Rust Hold targeting on recorded SC2 duel observations."""

import argparse
import json
import subprocess
from pathlib import Path

from drill_orders import observation, plan
from native_opening import sha256


def attacks(commands, roster):
    """Count one assignment per actor, target and loop, regardless of batching."""
    return {
        (tick, tag, target)
        for tick, ability, code, tags, target, *_ in commands
        if code == 1 and ability in (23, 3674) and isinstance(target, int) and target
        for tag in tags
        if tag in roster
    }


def load_capture(path, step):
    from s2clientprotocol import sc2api_pb2 as sc

    (row,) = json.loads(path.read_bytes())["scenarios"]
    root = path.parent / "replays"
    (replay,) = root.glob("*.SC2Replay")
    inputs = (root / row["duel_inputs"]).resolve()
    if inputs.parent != root.resolve():
        raise ValueError("unexpected capture directory")
    (game,) = plan(inputs, None, row["race"], step, row["end_loop"])["games"]
    wire = Path(game["path"])
    if (
        "proxy_macro" not in game
        or game["side"] != 1
        or game["name"] != row["id"]
        or game["start"] != row["start_loop"]
        or wire.name != sha256(replay) + "-1"
    ):
        raise ValueError("capture does not match duel")
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    kinds = {u.unit_id for u in catalog.units}
    if not kinds:
        raise ValueError("missing unit data, recapture the duel")
    roster = {u["tag"] for u in row["fight_snapshots"]["start"]["p1"]}
    if not roster or len(roster) != row["p1_start_cnt"]:
        raise ValueError("missing starting group")
    frames = {}
    for tick in game["ticks"]:
        if tick < game["start"]:
            continue
        units = observation(game, tick).observation.raw_data.units
        group = {u.tag: u for u in units if u.alliance == 1 and u.tag in roster}
        if tick == game["start"] and group.keys() != roster:
            raise ValueError("starting tags differ from player observation")
        if any(u.unit_type not in kinds for u in group.values()):
            raise ValueError("missing unit type")
        frames[tick] = group
    return wire, frames, attacks(row["p1_command_log"], roster)


def replay_orders(binary, wire, frames):
    stream = "".join(
        json.dumps({"tick": t, "tags": sorted(group)}) + "\n"
        for t, group in frames.items()
    )
    output = subprocess.run(
        [binary.resolve(), wire],
        input=stream,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    assignments = set()
    for tick, line in zip(frames, output.stdout.splitlines(), strict=True):
        for cmd in json.loads(line):
            if not set(cmd["units"]) <= frames[tick].keys():
                raise ValueError("order outside starting group")
            if cmd["ability"] in (23, 3674) and cmd["target"]:
                assignments.update((tick, tag, cmd["target"]) for tag in cmd["units"])
    return assignments


def compare(frames, actual, base, trial):
    def describe(item):
        tick, tag, target = item
        unit = frames[tick][tag]
        return {
            "loop": tick,
            "actor": tag,
            "kind": unit.unit_type,
            "target": target,
            "cooldown": unit.weapon_cooldown,
            "current_target": unit.orders[0].target_unit_tag if unit.orders else None,
        }

    changes = sorted(base ^ trial)
    first = changes[0][0] if changes else None
    return {
        "frames": len(frames),
        "actual": len(actual),
        "reproduced": len(base & actual),
        "unrecorded": len(base - actual),
        "removed": len(base - trial),
        "added": len(trial - base),
        "first_change": [
            dict(describe(item), added=item in trial, recorded=item in actual)
            for item in changes
            if item[0] == first
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("arenas", type=Path, nargs="+")
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    for path in args.arenas:
        wire, frames, actual = load_capture(path, args.step)
        base = replay_orders(args.before, wire, frames)
        trial = replay_orders(args.after, wire, frames)
        print(json.dumps({"arena": str(path), **compare(frames, actual, base, trial)}))


if __name__ == "__main__":
    main()
