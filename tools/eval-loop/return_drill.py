"""Seed a pull drill around the first Zergling to change its movement order."""

import argparse
import json
import math
from pathlib import Path

from pull_drill import write_json

NEXUS, HATCHERY, ZERGLING = 59, 86, 105
ARMY_SOURCE, MOVE, ACCEPTED = 2, 16, 1
SETTINGS = (
    "map",
    "map_sha256",
    "race",
    "opponent",
    "seed",
    "caps",
    "difficulty",
    "gas",
    "expand",
)


def frame_at(report, tick):
    frame = next((f for f in report["study"]["frames"] if f["tick"] == tick), None)
    if frame is None or "units" not in frame:
        raise ValueError(f"missing player-vision units at loop {tick}")
    return frame


def own_start(report):
    # Loop zero captures orders only. Loop four is the first sample of units.
    halls = [u for u in frame_at(report, 4)["units"] if not u[1] and u[2] == HATCHERY]
    if len(halls) != 1:
        raise ValueError("expected a single starting Hatchery at loop 4")
    return halls[0][3:5]


def first_mover(control, candidate):
    if any(
        not control.get(key) or control[key] != candidate.get(key)
        for key in ("digest", "neutral_tags")
    ):
        raise ValueError("decision observations differ between arms")
    moves = [
        cmd
        for cmd in candidate["commands"]
        if (cmd["source"], cmd["ability"], cmd["code"]) == (ARMY_SOURCE, MOVE, ACCEPTED)
        and not cmd.get("queue", "queue: true" in cmd.get("action", ""))
        and cmd not in control["commands"]
    ]
    for move in moves:
        if len(move["tags"]) == 1:
            tag = move["tags"][0]
            if any(u[:3] == [tag, False, ZERGLING] for u in control["units"]):
                return tag, move
    raise ValueError("no new accepted single-Zergling army move at the decision loop")


def generate(
    control,
    candidate,
    opposite,
    *,
    decision_tick,
    source_tick=None,
    spawn_tick=None,
    radius=6.0,
    duration=384,
):
    source_tick = decision_tick if source_tick is None else source_tick
    spawn_tick = source_tick if spawn_tick is None else spawn_tick
    if (
        any(
            type(t) is not int or t < 4 or t % 4
            for t in (decision_tick, source_tick, spawn_tick, duration)
        )
        or source_tick > decision_tick
        or not math.isfinite(radius)
        or radius <= 0
    ):
        raise ValueError(
            "use positive four-loop ticks, source at or before decision, and a positive radius"
        )
    if (control["race"], control["opponent"]) != ("Zerg", "Protoss") or any(
        control[key] != candidate[key] for key in SETTINGS
    ):
        raise ValueError("expected matching Zerg versus Protoss decision reports")
    if opposite["race"] != "Zerg" or any(
        control[key] != opposite[key] for key in ("map", "map_sha256")
    ):
        raise ValueError("expected an opposite Zerg start on the same map hash")
    home, anchor = own_start(control), own_start(opposite)
    if math.dist(home, anchor) <= 20:
        raise ValueError("the opposing capture must start at a different main")

    for key in (
        "binary_sha256",
        "model_sha256",
        "player_id",
        "loop_limit",
        "twelve_pool",
    ):
        if control.get(key) != candidate.get(key):
            raise ValueError(f"paired settings differ at {key}")

    # A later matching observation does not repair a previously different command.
    def prefix(report):
        return [
            (f["tick"], f["digest"], f["neutral_tags"], f["commands"])
            for f in report["study"]["frames"]
            if f["tick"] < decision_tick
        ]

    if prefix(control) != prefix(candidate):
        raise ValueError(
            "observations or commands differ before the requested decision"
        )
    decision = frame_at(control, decision_tick)
    tag, move = first_mover(decision, frame_at(candidate, decision_tick))
    source = frame_at(control, source_tick)
    actor = next((u for u in source["units"] if u[:3] == [tag, False, ZERGLING]), None)
    if actor is None or math.dist(actor[3:5], anchor) > 24:
        raise ValueError(
            "first mover is absent or outside the opponent main approach at the source loop"
        )
    group = [
        u
        for u in source["units"]
        if not u[1] and u[2] == ZERGLING and math.dist(u[3:5], actor[3:5]) <= radius
    ]
    if len(group) > 64:
        raise ValueError("local group exceeds the siege wave limit")
    group.sort(key=lambda u: (u[0] != tag, math.dist(u[3:5], actor[3:5]), u[0]))
    waves = [
        {
            "tick": spawn_tick,
            "kind": ZERGLING,
            "count": 1,
            "ally": True,
            "dx": u[3] - anchor[0],
            "dy": u[4] - anchor[1],
        }
        for u in group
    ]
    return {
        **{key: control[key] for key in SETTINGS},
        "anchor": anchor,
        "study_from": max(4, spawn_tick - 4),
        "limit": spawn_tick + duration,
        "waves": waves,
        "trace": {
            "control_replay_sha256": control["replay_sha256"],
            "candidate_replay_sha256": candidate["replay_sha256"],
            "anchor_replay_sha256": opposite["replay_sha256"],
            "anchor_visible_at_source": any(
                u[1] and u[2] == NEXUS and u[3:5] == anchor for u in source["units"]
            ),
            "source_tick": source_tick,
            "decision_tick": decision_tick,
            "actor": tag,
            "accepted_move": move,
            "radius": radius,
            "allies": group,
            "visible_near_actor": [
                u
                for u in source["units"]
                if u[1] and math.dist(u[3:5], actor[3:5]) <= radius
            ],
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument(
        "opposite",
        type=Path,
        help="capture with the other starting Hatchery on the same two-start map",
    )
    parser.add_argument("output", type=Path)
    parser.add_argument("--decision-tick", type=int, required=True)
    parser.add_argument(
        "--source-tick",
        type=int,
        help="derive positions from an earlier control observation",
    )
    parser.add_argument(
        "--spawn-tick", type=int, help="schedule the debug spawn at a different loop"
    )
    parser.add_argument("--radius", type=float, default=6.0)
    parser.add_argument(
        "--duration", type=int, default=384, help="loops to run after spawning"
    )
    args = parser.parse_args()
    try:
        spec = generate(
            *(
                json.loads(path.read_text())
                for path in (args.control, args.candidate, args.opposite)
            ),
            decision_tick=args.decision_tick,
            source_tick=args.source_tick,
            spawn_tick=args.spawn_tick,
            radius=args.radius,
            duration=args.duration,
        )
        write_json(args.output, spec)
    except (KeyError, TypeError, OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
