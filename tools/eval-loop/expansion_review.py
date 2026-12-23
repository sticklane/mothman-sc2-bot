"""Audit native expansion completion and mineral assignments at the cutoff."""

import argparse
import json
from pathlib import Path

from assault_study import replay, score

HALL = {"Protoss": "Nexus", "Terran": "CommandCenter", "Zerg": "Hatchery"}
ALL_HALLS = {*HALL.values(), "OrbitalCommand", "PlanetaryFortress", "Lair", "Hive"}


def tracker_index(tag):
    # Local SC2 raw tags carry a high word outside the replay unit ID.
    return (tag & 0xFFFFFFFF) >> 18


def review(match):
    if (
        match["expand"] is not True
        or match["result"] != "Limit"
        or match["end_tick"] != match["loop_limit"]
    ):
        raise ValueError(
            "expected an unfinished expansion match at its requested cutoff"
        )
    game = replay(match)
    side = match["player_id"]
    stats = match["stats"]
    final = match["checkpoints"][-1]
    if final["tick"] != game["end"] or stats["rejected"] or stats["delayed_errors"]:
        raise ValueError("missing final observation or SC2 rejected orders")

    halls = [row for row in game["buildings"] if row[1] == side and row[2] in ALL_HALLS]
    if len(halls) != 2 or any(row[2] != HALL[match["race"]] for row in halls):
        raise ValueError("expected only the starting hall and one expansion")
    home, expansion = sorted(halls, key=lambda row: row[0])
    start, _, _, x, y, completed, lost, index = expansion
    ordered = stats["expansion_order"]
    observed = stats["expansion_complete"]
    orders = stats["expansion_orders"]
    tag = match["expansion_base"]
    if (
        home[0] != 0
        or home[5] is None
        or home[6] is not None
        or [x, y] == home[3:5]
        or lost is not None
        or type(tag) is not int
        or tag <= 0
        or tracker_index(tag) != index
        or type(orders) is not int
        or orders != 1
        or any(type(t) is not int for t in (ordered, start, completed, observed))
        or not 0 < ordered <= start < completed <= observed <= game["end"]
        or observed - completed >= 4
    ):
        raise ValueError(
            "expansion receipt, completion, location or tracker id disagrees"
        )

    bases = final["bases"]
    if not isinstance(bases, list) or len(bases) != 2:
        raise ValueError("expected two observed mineral lines")
    indexed = {}
    for base in bases:
        key = base["base"]
        if (
            type(key) is not int
            or key <= 0
            or key in indexed
            or any(
                type(base[field]) is not int or base[field] < 0
                for field in (
                    "patches",
                    "ideal",
                    "assigned",
                    "in_transit",
                    "idle_nearby",
                )
            )
            or base["in_transit"] > base["assigned"]
        ):
            raise ValueError("invalid final mineral line counts")
        indexed[key] = base
    if tag not in indexed or {tracker_index(key) for key in indexed} != {home[7], index}:
        raise ValueError("final mineral lines do not match tracked town halls")
    natural = indexed[tag]
    local = natural["assigned"] - natural["in_transit"]
    if natural["patches"] == 0 or local <= 0:
        raise ValueError("no local mineral jobs at the new base")

    own, enemy = (score(game["kills"], player) for player in (side, 3 - side))
    return {
        "binary": match["binary_sha256"],
        "replay": match["replay_sha256"],
        "map": match["map"],
        "seed": match["seed"],
        "race": match["race"],
        **({"model_sha256": match["model_sha256"]} if "model_sha256" in match else {}),
        "structure": expansion[2],
        "base": tag,
        "xy": [x, y],
        "ordered": ordered,
        "started": start,
        "completed": completed,
        "observed_completed": observed,
        "through": game["end"],
        "bases": bases,
        "expansion_local_workers": local,
        "workers": final["workers"] + final["hidden_workers"],
        "own": own,
        "enemy": enemy,
        "trade": enemy["known_value"] - own["known_value"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="+", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                [review(json.loads(path.read_text())) for path in args.reports],
                indent=2,
            )
        )
    except (ValueError, TypeError, KeyError, IndexError, OSError) as error:
        parser.error(str(error))
