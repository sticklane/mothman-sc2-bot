"""Replay the Acropolis approach with three waves and optional detection."""

import argparse
import json
from collections import Counter
from pathlib import Path

from assault_study import frames, replay, score
from native_match import resolve_map, run_match


def waves(army, detector):
    # Relative to the defending main, on the approach in the ZvZ replay.
    def spawn(tick, kind, count, dx, dy, ally=False):
        return {
            "tick": tick,
            "kind": kind,
            "count": count,
            "dx": dx,
            "dy": dy,
            "ally": ally,
        }

    result = [spawn(40, 503, 3, -23.5, 37.5), spawn(40, 107, 4, -23.5, 36.5)]
    if detector:
        result.append(spawn(40, 129, 1, -27.5, 40.5, True))
    kind, count = {"lings": (105, 26), "roaches": (110, 9)}[army]
    result.extend(spawn(t, kind, count, -38.5, 46.5, True) for t in (40, 144, 248))
    return result


def summarize(match, army, detector):
    setup = match["siege"]
    if (
        not setup.get("at_opponent")
        or setup["anchor"] != [142.5, 33.5]
        or setup["waves"] != waves(army, detector)
    ):
        raise ValueError("different approach or spawn schedule")
    samples = frames(match)
    spines = [
        f["tick"] for f in samples if any(z[:2] == [12, 4] for z in f.get("zones", []))
    ]

    def observations(enemy, kind):
        return sum(
            any(u[1] == enemy and u[2] == kind for u in f.get("units", []))
            for f in samples
        )

    overseer = observations(False, 129)
    if bool(overseer) != detector or not spines:
        raise ValueError("missing spine contact or incorrect Overseer setup")
    rows = replay(match)["kills"]
    side = match["player_id"]
    return {
        "army": army,
        "overseer_frames": overseer,
        "burrowed_lurker_frames": observations(True, 503),
        "spine_frames": len(spines),
        "first_spines": spines[0],
        "last_spines": spines[-1],
        "own_losses": score(rows, side),
        "enemy_losses": score(rows, 3 - side),
        "killed_by_spines": Counter(
            r[2] for r in rows if r[1] == side and r[5] == "LurkerMPBurrowed"
        ),
        "replay_sha256": match["replay_sha256"],
        "binary_sha256": match["binary_sha256"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("siege", type=Path)
    parser.add_argument("arena", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("army", choices=("lings", "roaches"))
    parser.add_argument("--overseer", action="store_true")
    args = parser.parse_args()
    arena = args.arena.resolve()
    out = args.output.resolve()
    if not out.is_relative_to(arena):
        parser.error("use a new directory under the arena")
    out.mkdir(parents=True)
    trial = run_match(
        args.siege.resolve(),
        resolve_map(arena, "AcropolisAIE.SC2Map"),
        "Zerg",
        6796,
        [540, 260, 900],
        "Zerg",
        1,
        704,
        gas=True,
        expand=True,
        study_from=4,
        at_opponent=True,
        waves=waves(args.army, args.overseer),
        replay=out / "game.SC2Replay",
    )
    (out / "trial.json").write_text(json.dumps(trial))
    result = summarize(trial, args.army, args.overseer)
    (out / "result.json").write_text(json.dumps(result, indent=2))
    print(json.dumps(result))
