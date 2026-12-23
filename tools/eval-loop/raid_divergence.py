"""Find where two recorded raid or artillery drills first diverged."""

import argparse
import json
from pathlib import Path

import artillery_drill
from assault_study import frames
from reload_drill import RAIDS, front_center, location, review, scenario


def local(frame, zone, home, front):
    units = {u[0]: u for u in frame["units"] if location(u[3:5], home, front) == zone}
    # Preserve order, queueing, point targets and acceptance. Ignore camera
    # motion and commands for units at the other location.
    commands = []
    keys = ("source", "ability", "target", "point", "queue", "code")
    for c in frame["commands"]:
        tags = sorted(t for t in c["tags"] if t in units)
        if tags:
            commands.append({"tags": tags, **{k: c.get(k) for k in keys}})
    return units, commands


def observation_changes(a, b):
    if a.keys() != b.keys():
        return {"tags": [sorted(a.keys() - b.keys()), sorted(b.keys() - a.keys())]}
    fields = ("enemy", "kind", "x", "y", "hp_and_shields", "cooldown")
    return {
        name: [
            [tag, a[tag][i], b[tag][i]] for tag in sorted(a) if a[tag][i] != b[tag][i]
        ]
        for i, name in enumerate(fields, 1)
        if any(a[t][i] != b[t][i] for t in a)
    }


def compare(left, right, spec):
    """A frame's observation precedes its commands, including at the same tick."""
    home, front = spec["home"], front_center(spec)
    result = {}
    for zone in ("home", "front") if front else ("home",):
        state = order = None
        for x, y in zip(left, right, strict=True):
            tick = x["tick"]
            if tick != y["tick"]:
                raise ValueError("different observation clocks")
            if not tick:
                continue
            a, ca = local(x, zone, home, front)
            b, cb = local(y, zone, home, front)
            if not state and (changes := observation_changes(a, b)):
                state = {"tick": tick, "changes": changes}
            if not order and ca != cb:
                order = {"tick": tick, "control": ca, "candidate": cb}
        result[zone] = {
            "first_observation_difference": state,
            "first_command_difference": order,
        }
    return result


def compare_files(control, candidate):
    cases = RAIDS | artillery_drill.CASES
    if control.stem != candidate.stem or control.stem.split("-")[0] not in cases:
        raise ValueError("expected the same raid and spawn")
    paths = control, candidate
    hosts = [json.loads(p.read_bytes())["host"] for p in paths]
    first = json.loads(control.with_suffix(".raid").read_bytes())["front"][0]
    start = first["tick"] - scenario(control.stem, 0)["front"][0]["tick"]
    if start < 4 or start % 4:
        raise ValueError("invalid start")
    if any(h["study"]["start"] != 4 for h in hosts):
        raise ValueError("need unit observations from loop 4")
    limit = hosts[0]["loop_limit"]
    left, right = [review(p, limit, start) for p in paths]
    if left["settings"] != right["settings"]:
        raise ValueError("different settings or opponent")
    seeds = [left["lobby_seed"], right["lobby_seed"]]
    for host, other in ((left, right), (right, left)):
        if "shadow" in host and host["shadow"]["binary_sha256"] != other["binary"]:
            raise ValueError("shadow was a different build")
    return {
        "case": control.stem,
        "requested_seed": left["settings"]["seed"],
        "lobby_seeds": seeds,
        "same_lobby_seed": seeds[0] == seeds[1],
        "shadows": [left.get("shadow"), right.get("shadow")],
        "start": start,
        "builds": [left["binary"], right["binary"]],
        "outcomes": [left["locations"], right["locations"]],
        "differences": compare(*map(frames, hosts), scenario(control.stem, start)),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    print(json.dumps(compare_files(args.control, args.candidate), indent=2))
