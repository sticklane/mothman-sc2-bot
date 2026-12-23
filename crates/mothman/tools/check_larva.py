"""Compare every Zerg opening snapshot with the production Racket Larva expressions."""

import argparse
import json
import math
import os
import subprocess
import tempfile
from collections import Counter
from pathlib import Path

import freeze_models as models


def snapshots(report, digests, control=None):
    if report["status"] != "verified" or report["race"] != "Zerg":
        raise ValueError("expected a verified Zerg opening")
    if report["model_sha256"] != digests:
        raise ValueError("model weights disagree with this checkout")
    if control is not None:
        extra = {"shadow", "shadow_scope", "model_sha256"}
        if {k: v for k, v in report.items() if k not in extra} != control:
            raise ValueError("gameplay report differs from control")
    rows = report["shadow"]
    ticks = range(report["completed"], report["end_tick"], 4)
    if not rows or [row["tick"] for row in rows] != list(ticks):
        raise ValueError("incomplete opening trace")
    return rows


def request(row):
    allocation = row["larva"]
    return {
        "name": str(row["tick"]),
        "inputs": {
            "workers": row["workers_with_orders"],
            "minerals": row["minerals"],
            "free_supply": row["supply_halves"] / 2,
            "open_larvae": len(row["open_producers"]),
            "larva_quota": allocation["quota"],
            "normalized_features": list(map(float, row["goal_features"])),
            **{
                key: allocation[key]
                for key in (
                    "ally_supply",
                    "ally_value",
                    "safe_supply",
                    "survival_value_floor",
                    "early_survival_deficit",
                    "worker_deficit",
                )
            },
        },
    }


def compare(rows, answers):
    counts = Counter(
        frames=0,
        survival_frames=0,
        worker_opportunities=0,
        worker_purchases=0,
        accepted_drones=0,
        changed_purchases=0,
        deferred_drones=0,
        changed_during_deficit=0,
        changed_zero_quota=0,
    )
    first = None
    worst = 0.0
    for row, answer in zip(rows, answers, strict=True):
        tick = row["tick"]
        if answer["name"] != str(tick):
            raise ValueError(f"out of order at {tick}")
        a = row["larva"]
        model, ref = answer["inputs"], answer["expected"]
        for name, native, expected in (
            ("worker", row["activations"][0], model["worker_goal"]),
            ("army", row["activations"][5], model["army_goal"]),
            ("worker flow", row["flow"][0], model["flow_workers"]),
            ("army flow", row["flow"][2], model["flow_army"]),
            ("raw", a["raw_fraction"], ref["raw_fraction"]),
            ("effective", a["effective_fraction"], ref["effective_fraction"]),
        ):
            error = abs(native - expected)
            if not math.isfinite(error) or error > 1e-12:
                raise ValueError(f"{name} mismatch at {tick}: {native} vs {expected}")
            worst = max(worst, error)
        # Base quota before posture or army-specific overrides.
        slots = row["open_producers"]
        quota = math.floor(0.5 + len(slots) * ref["effective_fraction"])
        if len(slots) >= 2 and ref["effective_fraction"] >= 0.30:
            quota = max(quota, 1)
        if a["quota"] != quota:
            raise ValueError(f"base quota mismatch at {tick}")
        if len(a["proposal"]) != ref["drones"]:
            raise ValueError(f"Drone count mismatch at {tick}")
        if (
            len(set(slots)) != len(slots)
            or row["unrestricted"] != slots[: len(row["unrestricted"])]
            or a["proposal"] != row["unrestricted"][: ref["drones"]]
        ):
            raise ValueError(f"invalid producer selection at {tick}")
        counts["frames"] += 1
        counts["survival_frames"] += a["early_survival_deficit"]
        counts["worker_opportunities"] += bool(row["unrestricted"])
        counts["purchase_" + row["purchase"]] += 1
        if row["purchase"] != "worker" or not row["accepted_producers"]:
            continue
        accepted = row["accepted_producers"]
        if accepted != row["unrestricted"][: len(accepted)]:
            raise ValueError(f"unexpected accepted producers at {tick}")
        counts["worker_purchases"] += 1
        counts["accepted_drones"] += len(accepted)
        deferred = len(accepted) - ref["drones"]
        if deferred > 0:
            counts["changed_purchases"] += 1
            counts["deferred_drones"] += deferred
            counts["changed_during_deficit"] += a["early_survival_deficit"]
            counts["changed_zero_quota"] += quota == 0
            if first is None:
                first = {
                    "tick": tick,
                    "accepted": accepted,
                    "proposed": a["proposal"],
                    "workers": row["workers_with_orders"],
                    "open_larvae": len(slots),
                    "quota": quota,
                    "share": a["effective_fraction"],
                    "deficit": a["early_survival_deficit"],
                }
    return {"counts": dict(counts), "first_change": first, "max_absolute_error": worst}


def run(files, controls):
    digests = None
    results = {}
    total = Counter()
    seen = set()
    traces = {}
    for path in files:
        report = models.finite_json(path.read_bytes())
        control = (
            models.finite_json((controls / path.name).read_bytes())
            if controls
            else None
        )
        if digests is None:
            # Legacy runs remain auditable. Keep one model set per comparison.
            keys = report.get("model_sha256")
            if not isinstance(keys, dict) or set(keys) not in (
                {"neural", "owm"},
                set(models.MODELS),
            ):
                raise ValueError("unknown opening model set")
            digests = {
                name: models.digest(models.export(name, "weights"))
                for name in sorted(keys)
            }
        rows = snapshots(report, digests, control)
        signature = models.digest(json.dumps(report, sort_keys=True).encode())
        if signature in seen:
            raise ValueError(f"duplicate opening {path}")
        seen.add(signature)
        traces[path] = rows
    requests = [request(row) for rows in traces.values() for row in rows]
    output = subprocess.run(
        ["racket", str(models.TOOLS / "export-larva.rkt"), "--rows"],
        input=json.dumps(requests).encode(),
        stdout=subprocess.PIPE,
        check=True,
    )
    answers = models.finite_json(output.stdout)
    if len(answers) != len(requests):
        raise ValueError("incomplete Racket reference")
    offset = 0
    for path, rows in traces.items():
        result = compare(rows, answers[offset : offset + len(rows)])
        offset += len(rows)
        results[str(path)] = result
        total.update(result["counts"])
    return {
        "model_sha256": digests,
        "paired": controls is not None,
        "totals": dict(total),
        "games": results,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="+", type=Path)
    parser.add_argument(
        "--controls", type=Path, help="Plain runs with identical filenames"
    )
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        os.environ.update(TMPDIR=temp, PLTCOMPILEDROOTS=temp + os.pathsep)
        print(json.dumps(run(args.files, args.controls), indent=2))
