"""Check whether delaying fresh reinforcements changed a fixed-clock ZvP drill."""

import argparse
import json
from pathlib import Path

from assault_study import frames, replay, score
from cohesion_review import MATCH_KEYS, POLICY_KEYS, first_change
from duel_review import lobby_seed
from pool_review import MIN_LINGS, MIN_TICK


def compare(base, batch):
    keys = (*MATCH_KEYS, *POLICY_KEYS, "cohesion")
    start = base["study"]["start"]
    if (
        any(base.get(k) != batch.get(k) for k in keys)
        or start != batch["study"]["start"]
    ):
        raise ValueError("different match settings")
    for arm, enabled in ((base, False), (batch, True)):
        if (
            arm["batch_waves"] is not enabled
            or arm["twelve_pool"] is not True
            or arm["race"] != "Zerg"
            or arm["opponent"] != "Protoss"
            or "siege" in arm
            or arm["stats"]["rejected"]
            or arm["stats"]["delayed_errors"]
        ):
            raise ValueError("expected two clean 12 Pool computer drills")
    games = [replay(arm) for arm in (base, batch)]
    seeds = [lobby_seed(arm["replay_path"]) for arm in (base, batch)]
    if seeds[0] != seeds[1] or any(
        games[0][k] != games[1][k] for k in ("patch", "bases")
    ):
        raise ValueError("replay seeds, patches or starts differ")
    trace = frames(base)
    change = first_change(trace, frames(batch), start)
    launch = base["stats"]["cheese_launch"]
    if (
        not launch
        or launch != batch["stats"]["cheese_launch"]
        or change["tick"] is None
        or not max(start, MIN_TICK) <= launch["tick"] < change["tick"]
        or launch["tick"] % 4
        or launch["live_lings"] < MIN_LINGS
        or any(
            a["unit"][2] != 105
            or a["group"] is not None
            or not a["solo"]
            or a["solo"]["ability"] != 23
            or "target: Point {" not in a["solo"]["action"]
            for a in change["actors"]
        )
    ):
        raise ValueError(
            "expected a shared launch followed by a withheld Zergling route"
        )
    # A scheduler may take several frames to dispatch the initial roster.
    # Delaying one of those actors changes the opening itself.
    initial = {
        u[0]
        for u in trace[launch["tick"] // 4]["units"]
        if not u[1] and u[2] == 105 and u[5] > 0
    }
    if len(initial) != launch["live_lings"] or any(
        a["tag"] in initial for a in change["actors"]
    ):
        raise ValueError("first wave was incomplete or an original member was withheld")
    result = {
        "map": base["map"],
        "seed": base["seed"],
        "lobby_seed": seeds[0],
        "binary_sha256": base["binary_sha256"],
        "through_tick": base["end_tick"],
        "launch": launch,
        "first_change": change,
    }
    side = base["player_id"]
    for name, match, game in zip(("base", "batch"), (base, batch), games, strict=True):
        result[name] = {
            "opening_exit": match["opening_exit"],
            "replay_sha256": match["replay_sha256"],
            "ours": score(game["kills"], side),
            "enemy": score(game["kills"], 3 - side),
        }
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("batch", type=Path)
    args = parser.parse_args()
    print(
        json.dumps(
            compare(
                json.loads(args.base.read_text()), json.loads(args.batch.read_text())
            ),
            indent=2,
        )
    )
