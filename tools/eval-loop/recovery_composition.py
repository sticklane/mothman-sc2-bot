"""Compare observed army composition at the opening recovery checkpoint."""

from collections import Counter
from importlib.util import module_from_spec, spec_from_file_location
from itertools import pairwise
from pathlib import Path

from clips import NON_COMBAT_UNIT_NAMES, WORKERS
from loss_sources import BUILDINGS, FREE, MORPHS, UNITS


def unit_types():
    path = Path(__file__).resolve().parents[2] / "data" / "proto" / "unit_typeid.py"
    spec = spec_from_file_location("recovery_unit_types", path)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.UnitTypeId


UnitTypeId = unit_types()
EXCLUDED = (
    set(BUILDINGS) | FREE | WORKERS | set(MORPHS) | NON_COMBAT_UNIT_NAMES | {"Overlord"}
)
ARMY_TYPES = {
    unit.value: name
    for name in UNITS.keys() - EXCLUDED
    if (unit := UnitTypeId.__members__.get(name.upper())) is not None
}
EXCLUDED_IDS = {
    unit.value
    for name in EXCLUDED
    if (unit := UnitTypeId.__members__.get(name.upper())) is not None
}


def observed_armies(game, tick):
    # Older or shortened saves may lack a roster at the comparison tick.
    samples = game.get("study", {}).get("frames", [])
    index = tick // 4
    if index >= len(samples) or samples[index]["tick"] != tick:
        return None
    sample = samples[index].get("units")
    if sample is None:
        return None

    result = {}
    for side, is_enemy in (("ours", False), ("observed_enemy", True)):
        counts = Counter()
        durability = Counter()
        unclassified = Counter()
        for _, enemy, kind, _, _, hp, *_ in sample:
            if enemy != is_enemy or hp <= 0 or kind in EXCLUDED_IDS:
                continue
            name = ARMY_TYPES.get(kind)
            if name is None:
                unclassified[kind] += 1
                continue
            counts[name] += 1
            durability[name] += hp
        result[side] = {
            "by_type": {
                name: {
                    "count": counts[name],
                    "observed_health_and_shields": round(durability[name], 2),
                    "known_replacement_value": counts[name] * UNITS[name],
                }
                for name in sorted(counts)
            },
            "known_replacement_value": sum(
                counts[name] * UNITS[name] for name in counts
            ),
            "unclassified_type_ids": dict(sorted(unclassified.items())),
        }
    return result


def compare_composition(games, tick):
    """Use intact replacement cost as a proxy, alongside observed durability.

    Counts include mobile combat and support in the observation. Enemy
    coverage depends on vision. The trace lacks cargo and build progress.
    Health and shields are current totals. Neither measure accounts for
    upgrades, counters, positioning, or availability for a specific fight.
    """
    arms = [observed_armies(game, tick) for game in games]
    changes = []
    for before, after in pairwise(arms):
        if before is None or after is None:
            changes.append(None)
            continue
        a, b = before["ours"], after["ours"]
        # The difference covers the priced roster. Unknown rows stay visible.
        types = a["by_type"].keys() | b["by_type"].keys()
        counts = {
            name: (
                b["by_type"].get(name, {}).get("count", 0)
                - a["by_type"].get(name, {}).get("count", 0)
            )
            for name in sorted(types)
        }
        changes.append(
            {
                "unit_counts": {name: diff for name, diff in counts.items() if diff},
                "known_replacement_value": b["known_replacement_value"]
                - a["known_replacement_value"],
            }
        )
    return {"arms": arms, "ours_change_vs_previous": changes}
