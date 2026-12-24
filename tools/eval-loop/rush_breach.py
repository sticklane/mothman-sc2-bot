"""Test an attack on the Zerg mineral line before or after the first wave leaves."""

import argparse
import json
from pathlib import Path

from native_match import run_match
from native_opening import sha256

TIMES = (2304, 3120, 4096)
SEEDS = (6791, 6793)


def wave(tick):
    return {"tick": tick, "kind": 105, "count": 10, "dx": 6.0, "dy": 2.0, "ally": False}


def summarize(report, tick):
    if not report["rush_goal"] or report["siege"]["waves"] != [wave(tick)]:
        raise ValueError("unexpected profile or attack")
    frames = {
        f["tick"]: f["units"] for f in report["study"]["frames"] if f["tick"] >= tick
    }
    if report["end_tick"] != min(5376, tick + 1300) or report["end_tick"] not in frames:
        raise ValueError("incomplete defense window")

    def tags(t, kind, enemy=False):
        return {u[0] for u in frames[t] if u[1] is enemy and u[2] == kind and u[5] > 0}

    # SC2 creates the debug wave after the current observation.
    if len(tags(tick + 4, 105, True) - tags(tick, 105, True)) < 10:
        raise ValueError("did not observe all ten new attackers")
    end = report["end_tick"]
    home = report["siege"]["home"]
    original = tags(tick, 104)
    remaining = tags(end, 104)
    last = report["checkpoints"][-1]
    return {
        "spawn": home,
        "launch": (report["rush"]["exit"] or {}).get("launched"),
        "lings": len(tags(tick, 105)),
        "workers_before": len(original),
        "original_workers_seen_at_end": len(original & remaining),
        "workers_seen_at_end": len(remaining),
        "hatcheries_at_end": len(tags(end, 86)),
        "economy_loss_minerals": report["score"]["lost_minerals"]["economy"],
        "collected_minerals": report["score"]["collected_minerals"],
        "last_checkpoint": last["tick"],
        "assigned_miners": sum(b["assigned"] for b in last["bases"]),
    }


def compare(folder, level, base, trial):
    folder.mkdir(parents=True, exist_ok=True)
    rows = []
    for tick in TIMES:
        for seed in SEEDS:
            row = {"tick": tick, "seed": seed}
            for name, binary in (("base", base), ("trial", trial)):
                path = folder / f"{name}-{tick}-{seed}.json"
                if path.is_file():
                    report = json.loads(path.read_bytes())
                else:
                    report = run_match(
                        binary,
                        level,
                        "Zerg",
                        seed,
                        [540, 260, 900],
                        "Zerg",
                        1,
                        min(5376, tick + 1300),
                        gas=True,
                        expand=True,
                        rush_goal=True,
                        study_from=960,
                        waves=[wave(tick)],
                    )
                    path.write_text(json.dumps(report))
                if (
                    report["binary_sha256"] != sha256(binary)
                    or report["map_sha256"] != sha256(level)
                    or report["seed"] != seed
                ):
                    raise ValueError(f"inputs changed for {path}")
                row[name] = summarize(report, tick)
            row["same_spawn"] = row["base"]["spawn"] == row["trial"]["spawn"]
            rows.append(row)
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("folder", "map", "base", "trial"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    results = compare(args.folder, args.map, args.base, args.trial)
    (args.folder / "summary.json").write_text(json.dumps(results, indent=2) + "\n")
    for r in results:
        print(
            r["tick"],
            r["seed"],
            r["same_spawn"],
            r["base"]["workers_seen_at_end"],
            r["trial"]["workers_seen_at_end"],
        )
