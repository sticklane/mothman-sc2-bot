"""Audit the first native gas transition against the saved SC2 tracker."""

import argparse
import json
from pathlib import Path

from assault_study import replay, score

# Local game build recipes. Keep admitted orders separate from completed units.
RECIPES = {
    "Terran": ("Refinery", None, "Reaper", 49),
    "Protoss": ("Assimilator", "CyberneticsCore", "Stalker", 74),
    "Zerg": ("Extractor", "RoachWarren", "Roach", 110),
}


def review(match):
    if (
        not match["gas"]
        or match["result"] != "Limit"
        or match["end_tick"] != match["loop_limit"]
    ):
        raise ValueError("expected an unfinished gas opening at its requested cutoff")
    game = replay(match)
    side = match["player_id"]
    field, tech, soldier, kind = RECIPES[match["race"]]
    stats = match["stats"]
    final = match["checkpoints"][-1]
    if final["tick"] != game["end"] or stats["rejected"] or stats["delayed_errors"]:
        raise ValueError("missing final observation or SC2 rejected orders")

    def completion(name):
        sites = [r for r in game["buildings"] if r[1] == side and r[2] == name]
        if len(sites) != 1 or sites[0][5] is None:
            raise ValueError(f"expected one completed {name}")
        return sites[0][5]

    ready = completion(field)
    unlocked = completion(tech) if tech else ready
    income = stats["first_gas_income"]
    births = [r[0] for r in game["born"] if r[1] == side and r[2] == soldier]
    orders = stats["army_by_kind"].get(str(kind), 0)
    if (
        stats["gas_orders"] != 1
        or stats["peak_gas_workers"] != 3
        or not income
        or stats["last_gas_order"] is None
        or stats["first_advanced"] is None
        or not births
        or not (
            stats["last_gas_order"] <= ready <= income <= births[0]
            and unlocked <= births[0]
        )
        or len(births) > orders
        or not 0 <= stats["first_advanced"] - births[0] < 4
    ):
        raise ValueError(
            "gas receipt, saturation, income or training disagrees with replay"
        )
    own, enemy = (score(game["kills"], p) for p in (side, 3 - side))
    return {
        "binary": match["binary_sha256"],
        "replay": match["replay_sha256"],
        "map": match["map"],
        "seed": match["seed"],
        "race": match["race"],
        "structure": field,
        "completed": ready,
        "income": income,
        "unit": soldier,
        "ordered": orders,
        "born": len(births),
        "first": births[0],
        "contact": stats["first_contact"],
        "through": game["end"],
        "workers": final["workers"] + final["hidden_workers"],
        "own": own,
        "enemy": enemy,
        "trade": enemy["known_value"] - own["known_value"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    print(
        json.dumps([review(json.loads(p.read_text())) for p in args.reports], indent=2)
    )
