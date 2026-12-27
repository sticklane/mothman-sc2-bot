"""Compare mixed attacks on a Terran ramp under a normal rush opening."""

import argparse
import json
from collections import Counter
from functools import partial
from pathlib import Path

from front_drill import checked_front, run_cases

STARTS = json.loads(Path(__file__).with_suffix(".json").read_text())
CASES = ("combat", "worker", "advance", "early", "late", "zealots", "probes", "scout")
MARINE, ZEALOT, PROBE = 48, 73, 84


def settings(start):
    return {
        "arena": start["map"],
        "seed": start["replay"],
        "race": "Terran",
        "rush": True,
    }


def scenario(start, case):
    """Place each attacker at its first visible position in the recorded wave."""
    if case not in CASES:
        raise ValueError("unknown ramp case")
    x, y = start["home"]
    delay = {"early": -128, "late": 128}.get(case, 0)
    front = []
    for tick, kind, px, py in start["arrivals"]:
        if case == "zealots" and kind != ZEALOT:
            continue
        if case in ("probes", "scout") and kind != PROBE:
            continue
        # Guest debug spawn appears on the next four-loop observation.
        front.append(
            {
                "tick": (tick - 1) // 4 * 4 + delay,
                "kind": kind,
                "count": 1,
                "dx": round(px - x, 2),
                "dy": round(py - y, 2),
                "ally": False,
            }
        )
        if case == "scout":
            break
    raid = {
        "home": start["home"],
        "natural": [x + 1, y],
        "focus": False,
        "advance": True,
        "front": front,
        "waves": [],
    }
    if case in ("combat", "worker"):
        raid["worker_focus"] = case
    return raid


def participation(frames, start_tick, first_loss):
    """Count distinct participants. A cooldown rise suggests a shot, not a hit."""
    prior = {}
    shots = set()
    focused = Counter()
    first = {}
    for frame in frames:
        tick = frame["tick"]
        if first_loss is not None and tick >= first_loss:
            break
        units = frame.get("units", [])
        enemies = {tag: kind for tag, enemy, kind, *_ in units if enemy}
        friends = {
            tag: cooldown
            for tag, enemy, kind, _, _, _, cooldown, _ in units
            if not enemy and kind == MARINE
        }
        if tick >= start_tick:
            for tag, cooldown in friends.items():
                if tag in prior and cooldown > prior[tag]:
                    shots.add(tag)
            for command in frame["commands"]:
                if command["code"] != 1 or command["ability"] not in (23, 3674):
                    continue
                target = command["target"]
                if type(target) is not int:
                    continue
                kind = enemies.get(target)
                recipients = friends.keys() & set(command["tags"])
                if recipients and kind in (PROBE, ZEALOT):
                    name = "Probe" if kind == PROBE else "Zealot"
                    first.setdefault(name, tick)
                    focused[name] += len(recipients)
        prior = friends
    return {
        "first_marine_loss": first_loss,
        "marines_firing": len(shots),
        "first_target": first,
        "ordered_recipients": dict(focused),
    }


def review(path, limit, hashes, start):
    spec = scenario(start, path.stem)
    host, game, frames, raid = checked_front(
        path, limit, hashes, spec, **settings(start)
    )
    side = host["player_id"]
    deaths = {
        label: dict(Counter(k for _, owner, k, *_ in game["kills"] if owner == pid))
        for label, pid in (("friendly", side), ("enemy", 3 - side))
    }
    first_loss = min(
        (
            t
            for t, owner, kind, *_ in game["kills"]
            if owner == side and kind == "Marine"
        ),
        default=None,
    )
    checkpoint = host["checkpoints"][-1]
    if checkpoint["tick"] != limit:
        raise ValueError("incomplete final economy sample")
    return dict(
        case=path.stem,
        seed=start["replay"],
        **deaths,
        before_loss=participation(frames, spec["front"][0]["tick"], first_loss),
        charged=host["stats"]["charged_events"],
        caps=host["caps"],
        change=((host.get("shadow") or {}).get("first_difference") or {}).get("tick"),
        workers=checkpoint["workers"],
        mining=sum(b["assigned"] for b in checkpoint["bases"]),
        minerals=host["score"]["collected_minerals"],
        focus_orders=len(raid.get("worker_focus_targets", [])),
    )


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__,
        usage="%(prog)s {pylon,north,south} binary raider out --arena-dir ARENA [options]",
        epilog="Run with a start and --help for the full list of drill options.",
    )
    parser.add_argument("start", choices=STARTS)
    # Send the selected start's remaining options to the common front runner.
    parser.add_argument("options", nargs=argparse.REMAINDER)
    selected = parser.parse_args(argv)
    start = STARTS[selected.start]
    run_cases(
        __doc__,
        partial(scenario, start),
        partial(review, start=start),
        cases=CASES,
        limits=[4032, 4480, 4928],
        argv=selected.options,
        **settings(start),
    )


if __name__ == "__main__":
    main()
