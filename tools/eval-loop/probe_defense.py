"""Reconstruct the two Drone groups visible to Protoss in match 5238463."""

import json
from collections import Counter, defaultdict
from pathlib import Path

from front_drill import checked_front, run_cases
from ramp_defense import scenario as recorded_front

START = json.loads(Path(__file__).with_suffix(".json").read_text())
SETTINGS = {
    "arena": START["map"],
    "seed": START["replay"],
    "race": "Protoss",
    "rush": True,
}
CASES = (
    "shared",
    "early",
    "late",
    "pack",
    "nearest",
    "nearest-early",
    "nearest-late",
    "nearest-pack",
    "advance",
    "scouts",
)


def scenario(case):
    if case not in CASES:
        raise ValueError("unknown Probe defense case")
    variant = case.removeprefix("nearest-")
    arrivals = [] if variant == "pack" else list(START["scouts"])
    if case != "scouts":
        delay = {"early": -128, "late": 128}.get(variant, 0)
        arrivals.extend([t + delay, *unit] for t, *unit in START["pack"])
    nearest = case.startswith("nearest")
    mode = "advance" if nearest or case in ("advance", "scouts") else "worker"
    raid = recorded_front(START | {"arrivals": arrivals}, mode)
    raid["focus"] = nearest
    return raid


def peak_focus(raid):
    """Distinct attackers ordered onto one target in a single observation."""
    actors = defaultdict(set)
    for key in ("worker_targets", "worker_focus_targets"):
        for tick, actor, target, *_ in raid.get(key, []):
            actors[tick, target].add(actor)
    return max(map(len, actors.values()), default=0)


def review(path, limit, hashes, *, scenario_builder=scenario):
    host, game, _, raid = checked_front(
        path, limit, hashes, scenario_builder(path.stem), **SETTINGS
    )
    last = host["checkpoints"][-1]
    if last["tick"] != limit:
        raise ValueError("missing final mining sample")
    side = host["player_id"]
    deaths = Counter((pid, kind) for _, pid, kind, *_ in game["kills"])
    probes = [
        t for t, pid, kind, *_ in game["kills"] if pid == side and kind == "Probe"
    ]
    zealots = [
        t for t, pid, kind, *_ in game["born"] if pid == side and kind == "Zealot"
    ]
    return {
        "case": path.stem,
        "peak_focus": peak_focus(raid),
        "first_loss": min(probes, default=None),
        "lost": len(probes),
        "killed": deaths[3 - side, "Drone"],
        "first_zealot": min(zealots, default=None),
        "workers": last["workers"],
        "mining": sum(b["assigned"] for b in last["bases"]),
        "minerals": host["score"]["collected_minerals"],
        "charged": host["stats"]["charged_events"],
        "change": ((host.get("shadow") or {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


if __name__ == "__main__":
    run_cases(__doc__, scenario, review, cases=CASES, limits=[2688, 4032], **SETTINGS)
