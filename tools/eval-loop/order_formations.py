"""Mine both direct and point attacks from a specific local pro contact."""

import argparse
import gzip
import json
from collections import Counter, defaultdict
from pathlib import Path

from drill_comparison import unit
from expansion_review import tracker_index
from map_orders import pro_games, records
from mine_formations import ALL_UNIT_IDS, ANCHORS, MATCHUPS, formations
from play_review import exclusion
from replay_archive import load


def attacks(rows, actor, opponent, band, prior):
    """The enemy is the nearest mobile contact when sampled, not necessarily the target."""
    for row, _ in rows:
        _, name, _, tick, _, tag, at, previous, _, _, labels = row
        order = labels.get("order")
        nearest, distance = labels["contact"][:2]
        if (
            name == actor
            and (prior is None or prior == previous)
            and nearest == opponent
            and distance == band
            and order in ("attack", "target")
        ):
            yield (
                tick,
                tracker_index(tag),
                at,
                order,
                labels.get("target_kind"),
                labels.get("incompatible_target", False),
            )


def mine(runtime, output, matchup, actor, opponent, band, prior=None):
    if actor not in ANCHORS[matchup[0]]:
        raise ValueError("Unsupported actor for this race")
    output.mkdir(parents=True)
    totals = Counter()
    evidence = []
    for digest, sides, data, path in pro_games(runtime):
        selected = [s for s in sides if s[1] == matchup]
        if not selected:
            continue
        with gzip.open(path) as stream:
            orders = json.load(stream)
        actors = defaultdict(dict)
        for side, mu, split, duration in selected:
            rows = records(data, orders, side, duration, mu, with_motion=True)
            for tick, index, at, order, victim, incompatible in attacks(
                rows, unit(actor), unit(opponent), band, prior
            ):
                totals[split, order] += 1
                event = {
                    "replay": digest,
                    "split": split,
                    "side": side,
                    "tick": tick,
                    "index": index,
                    "issued": at,
                    "order": order,
                    "target_kind": victim,
                    "incompatible_target": incompatible,
                }
                if not incompatible:
                    actors[tick][side, index] = event
                evidence.append(event)
        if not actors:
            continue
        key = "pro" + digest
        game = load(runtime / "play", key)
        if exclusion(game):
            continue
        for anchor, row in formations(
            key,
            game,
            through_loop=max(actors),
            matchup=matchup,
            max_side=64,
            actors=actors,
        ):
            tick, side = row["tick"], row["side"]
            if row["units"][0][1] != ALL_UNIT_IDS[actor]:
                continue
            event = actors[tick][side, anchor]
            folder = output / event["split"]
            folder.mkdir(exist_ok=True)
            name = f"{key}-{tick}-{side}-{anchor}.json"
            (folder / name).write_text(json.dumps(row) + "\n")
            event["fixture"] = name
    (output / "events.json").write_text(json.dumps(evidence, indent=2) + "\n")
    for split in ("train", "validation"):
        cases = [e for e in evidence if e["split"] == split]
        print(
            split,
            len({e["replay"] for e in cases}),
            "games",
            totals[split, "attack"],
            "point",
            totals[split, "target"],
            "direct clicks",
            sum(e["incompatible_target"] for e in cases),
            "incompatible",
            sum("fixture" in e for e in cases),
            "formations",
        )


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("matchup", choices=MATCHUPS)
    p.add_argument("actor", choices=sorted(set.union(*ANCHORS.values())))
    p.add_argument("opponent", choices=sorted(ALL_UNIT_IDS))
    p.add_argument(
        "--band",
        type=int,
        choices=range(6),
        default=0,
        help="Two-unit distance band, zero is within two map units",
    )
    p.add_argument("--prior", choices=["unknown", "move", "attack", "target", "hold"])
    a = p.parse_args()
    mine(a.runtime, a.output, a.matchup, a.actor, a.opponent, a.band, a.prior)
