"""Check whether two controllers issued different commands on either side of a drill pair."""

import argparse
import json
from collections import defaultdict
from pathlib import Path

from drill_orders import command_signature, plan, run
from fight_report import load_games, mismatch


def audit_history(game, fights, sent, original, alternate):
    """Compare both builds from setup. Check live requests from release until the last step."""
    start = game["start"]
    changes = []
    mismatched = []
    local = [None] * len(fights)

    def signatures(commands, tags=None):
        if tags is None:
            return list(map(command_signature, commands))
        return [
            command_signature(dict(c, units=tags.intersection(c["units"])))
            for c in commands
            if not tags.isdisjoint(c["units"])
        ]

    for tick, a, b in zip(game["ticks"], original, alternate, strict=True):
        if tick == game["ticks"][-1]:
            continue
        # The arena can suppress setup requests. Differences between
        # controllers in that window still invalidate a play comparison.
        if tick >= start and signatures(a) != signatures(sent.get(str(tick), [])):
            mismatched.append(tick)
        if signatures(a) == signatures(b):
            continue
        changes.append(tick)
        for i, fight in enumerate(fights):
            end = fight.get("end_loop")
            if (
                local[i] is not None
                or tick < start
                or (end is not None and tick - start >= end)
            ):
                continue
            tags = set(fight["starting_tags"][0])
            if signatures(a, tags) != signatures(b, tags):
                local[i] = tick

    return {
        "start": start,
        "compared": sum(t >= start for t in game["ticks"][:-1]),
        "mismatched": mismatched,
        "changed": changes,
        "first_by_site": local,
    }


def verdict(a, b):
    if a["mismatched"] or b["mismatched"]:
        return "reproduction_failed"
    if any(t < h["start"] for h in (a, b) for t in h["changed"]):
        return "setup_changed"
    if not a["changed"] and not b["changed"]:
        return "same_commands"
    return "different_commands"


def captures(path, step):
    rows = {}
    for r in load_games([path]):
        if r["id"] in rows:
            raise ValueError(f"duplicate exercise {r['id']}")
        root = path.parent / "replays" / r["duel_inputs"]
        (game,) = plan(root, None, r["race"], step, r["end_loop"])["games"]
        if (
            "proxy_macro" not in game
            or game["name"] != r["id"]
            or game["start"] != r["start_loop"]
        ):
            raise ValueError(f"need a matching proxy capture for {r['id']}")
        if game["start"] >= game["ticks"][-1]:
            raise ValueError("no playable observations")
        rows[r["id"]] = (r, game)
    return rows


def compare(baseline, candidate, before, after, step=4):
    arms = [captures(path, step) for path in (before, after)]
    if arms[0].keys() != arms[1].keys():
        raise ValueError("unpaired exercises")
    batches = defaultdict(list)
    for key, (left, before_game) in arms[0].items():
        right, after_game = arms[1][key]
        if [f["source"] for f in left["concurrent"]["fights"]] != [
            f["source"] for f in right["concurrent"]["fights"]
        ]:
            raise ValueError(f"{key} differs in scenario source")
        reason = mismatch(left, right)
        if reason:
            raise ValueError(f"{key} differs in {reason}")
        # The driver starts one runtime per game with a shared macro
        # setting. Preserve it even in a suite mixing both drill modes.
        macro = before_game["proxy_macro"]
        if macro != after_game["proxy_macro"]:
            raise ValueError(f"{key} differs in macro mode")
        batches[left["race"], macro].append(key)

    for (race, macro), keys in batches.items():
        pairs = [arm[key] for key in keys for arm in arms]
        inputs = {
            "race": race,
            "allow_macro": macro,
            "games": [game for _, game in pairs],
        }
        old, new = (run(repo, inputs) for repo in (baseline, candidate))
        histories = []
        for i, ((r, game), one, two) in enumerate(zip(pairs, old, new, strict=True)):
            sent = json.loads((Path(game["path"]) / "sent.json").read_text())
            fights = r["concurrent"]["fights"]
            a, b = (two, one) if i % 2 else (one, two)
            history = audit_history(game, fights, sent, a, b)
            histories.append(
                dict(
                    history,
                    results=[f["result"] for f in fights],
                    revision=r["revision"],
                )
            )
            if i % 2:
                yield {
                    "exercise": r["id"],
                    "status": verdict(*histories),
                    "baseline": histories[0],
                    "candidate": histories[1],
                }
                histories = []


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path, help="frozen baseline controller")
    parser.add_argument("candidate", type=Path, help="frozen candidate controller")
    parser.add_argument("before", type=Path, help="baseline arena result.json")
    parser.add_argument("after", type=Path, help="candidate arena result.json")
    parser.add_argument("--step", type=int, default=4)
    args = parser.parse_args()
    print(json.dumps(list(compare(**vars(args))), indent=2))
