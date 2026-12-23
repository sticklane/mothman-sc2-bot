"""Prepare matched starts for the three replay-derived Probe rush defenses.

Run the same cases.json and starts.json on both builds with --mode duel
--opponent dummy --step-size 4 --capture-inputs --map AcropolisAIE.SC2Map
--duel-seed SEED --scenarios cases.json --start-file starts.json.
"""

import argparse
import json
from pathlib import Path

STARTS = {"se": [142.5, 33.5], "nw": [33.5, 138.5]}
ORIGINS = {"Zerg": "prod-5138248", "Terran": "prod-5140013", "Protoss": "prod-5140055"}


def prepare(folder, race):
    source = Path(__file__).resolve().parents[1] / "arena-scenarios.json"
    originals = json.loads(source.read_text())["scenarios"]
    (case,) = [
        row for row in originals
        if row.get("origin_match_id") == ORIGINS[race]
        and row["our_race"] == race and not row.get("allow_macro")
        and "worker-rush-defense" in row.get("patterns", [])
    ]
    ((unit, count, dx, dy),) = case["p2_units"]
    rows, starts = [], {}
    for side, xy in STARTS.items():
        for size, policy in ((count, "brawl"), (count - 1, "brawl"), (count, "cooldown-weave-kite")):
            key = f"rush-{race.lower()}-{size}-{policy}-{side}"
            starts[key] = xy
            rows.append(dict(
                case, id=key, paired_mining=True, scoring_mode="mineral-defense",
                mining_setup_loop=128, p2_worker_micro=policy,
                description=f"{race} mineral line against {size} Probes ({policy}, {side})",
                p2_units=[[unit, size, dx, dy]], fast_core=False,
            ))
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "cases.json").write_text(json.dumps(dict(schema_version=3, scenarios=rows), indent=2) + "\n")
    (folder / "starts.json").write_text(json.dumps(starts, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--race", choices=ORIGINS, default="Zerg")
    args = parser.parse_args()
    prepare(args.folder, args.race)
