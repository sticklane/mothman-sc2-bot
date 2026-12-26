"""Run complete mineral rushes into the same Queen line with varied support."""

import argparse
from collections import Counter
from functools import partial
from math import dist

from front_drill import checked_front, run_cases
from static_contact import HOME, POST, SETTINGS

WAVE = {"Zerg": 105, "Terran": 48, "Protoss": 73}
CASES = ["queens", "spine", "roaches", "both"]


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown screen")
    front = []

    def add(tick, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
                "ally": False,
            }
        )

    # Keep the same terrain and creep across arms. Spawn completed units.
    # The first two defenses are in place before the fastest rush can land.
    add(4, 137, 1, 71.5, 47.5)
    if key in ("spine", "both"):
        add(2688, 98, 1, *POST)
    add(2760, 126, 2, 70, 49)
    if key in ("roaches", "both"):
        add(3100, 110, 3, 70, 49)
    return {"home": HOME, "natural": POST, "focus": False, "waves": [], "front": front}


def contact(samples, kind):
    """Return the first local overlap in player vision. A shot can come later."""
    for frame in samples:
        if frame["tick"] < 2688:
            continue
        units = [u for u in frame["units"] if u[5] > 0 and dist(u[3:5], POST) <= 12]
        visible = sorted(u[2] for u in units if u[1] and u[2] in (98, 126, 110))
        attackers = [u[0] for u in units if not u[1] and u[2] == kind]
        if visible and attackers:
            return frame["tick"], visible, attackers
    return None, [], []


def first_exchange(game, side, tick):
    """Separate a delayed loss from survival through the whole drill."""
    if tick is None or game["end"] < tick + 672:
        return None
    losses = [(s, k) for t, s, k, *_ in game["kills"] if tick <= t < tick + 672]
    return {
        "own": Counter(k for s, k in losses if s == side),
        "enemy": Counter(k for s, k in losses if s == 3 - side),
    }


def review(path, limit, hashes, *, race):
    host, game, samples, _ = checked_front(
        path,
        limit,
        hashes,
        scenario(path.stem),
        **(SETTINGS | {"race": race}),
        rush=True,
        allow_terminal=True,
    )
    tick, visible, attackers = contact(samples, WAVE[race])
    live = {u[0] for u in samples[-1]["units"] if not u[1] and u[5] > 0}
    side = host["player_id"]
    change = host.get("shadow", {}).get("first_difference")
    return {
        "case": path.stem,
        "race": race,
        "exit": host["rush"]["exit"],
        "end": host["end_tick"],
        "outcome": host["result"],
        "first_proximity": tick,
        "visible": visible,
        "nearby": len(attackers),
        "nearby_surviving": len(live.intersection(attackers)),
        "first_changed_order": change["tick"] if change else None,
        "first_30s": first_exchange(game, side, tick),
        "own_losses": Counter(k for _, s, k, *_ in game["kills"] if s == side),
        "enemy_losses": Counter(k for _, s, k, *_ in game["kills"] if s == 3 - side),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--race", choices=WAVE, default="Zerg")
    args, remaining = parser.parse_known_args()
    run_cases(
        __doc__ + " Choose --race Zerg (default), Terran or Protoss.",
        scenario,
        partial(review, race=args.race),
        **(SETTINGS | {"race": args.race}),
        rush=True,
        cases=CASES,
        limits=[6272, 7168],
        argv=remaining,
    )
