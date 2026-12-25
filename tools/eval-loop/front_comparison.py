"""Compare each group's commands against its own run with all other groups passive."""

import argparse
import json
from itertools import zip_longest
from pathlib import Path


def charges_match(report):
    """Single-worker drills charged that worker only in historical reports."""
    expected = sum(f["commands"] for f in report["fronts"])
    if "production_orders" in report:
        if (
            type(report["production_orders"]) is not int
            or report["production_orders"] != 1
        ):
            return False
    else:
        expected += 1
    return report["charged_events"] == expected


def validate(report):
    fronts = report["fronts"]
    if (
        report["status"] != "verified"
        or not 1 <= len(fronts) <= 5
        or report["workers"] != report["started"] + 1
        or not charges_match(report)
    ):
        raise ValueError("incomplete opening or inconsistent charges")
    guards, attackers = report.get("forces", [2, 3])
    fixture = report.get("fixture")
    limit = (
        64
        if isinstance(fixture, dict) and isinstance(fixture.get("contact"), dict)
        else 5
    )
    if not (1 <= guards <= limit and 1 <= attackers <= limit):
        raise ValueError("invalid force size")
    for i, f in enumerate(fronts, 1):
        if (
            len(set(f["guards"])) != guards
            or len(set(f["attackers"])) != attackers
            or len(f["initial"]) != guards + attackers
            or f["camera_visits"] < 1
            or (f["first_damage"] is None and not f.get("samples"))
            or len(f["orders"]) != f["commands"]
            or f["first_order"] != (f["orders"][0][0] if f["orders"] else None)
            or not set(f["guards_lost"]) <= set(f["guards"])
            or not set(f["confirmed_kills"]) <= set(f["attackers"])
            or (report["active_site"] not in (None, i) and f["commands"])
        ):
            raise ValueError(f"invalid evidence for front {i}")


def signature(report):
    trial = (
        "binary_sha256",
        "seed",
        "requested",
        "race",
        "caps",
        "issued",
        "completed",
        "started",
    )
    return (
        [report[k] for k in trial],
        report.get("production_orders"),
        report.get("gap", 4),
        report.get("forces", [2, 3]),
        report.get("end_tick", report["completed"]),
        report.get("fixture", "line"),
        [f["samples"][0] if f.get("samples") else None for f in report["fronts"]],
        [
            [f[k] for k in ("center", "guards", "attackers", "initial")]
            for f in report["fronts"]
        ],
    )


def difference(control, live):
    for a, b in zip_longest(control["orders"], live["orders"]):
        if a != b:
            return {"one": a, "all": b}
    return None


def compare(live, controls):
    validate(live)
    if live["active_site"] is not None:
        raise ValueError("first run must command every front")
    n = len(live["fronts"])
    selected = {}
    for run in controls:
        validate(run)
        site = run["active_site"]
        if type(site) is not int or not 1 <= site <= n or site in selected:
            raise ValueError("expected one distinct control per front")
        if run.get("policy", "defend") != live.get("policy", "defend"):
            raise ValueError("different control policy")
        if signature(run) != signature(live):
            raise ValueError(f"different opening or initial units for control {site}")
        selected[site] = run["fronts"][site - 1]
    if len(selected) != n:
        raise ValueError("missing control")
    rows = []
    for site, group in enumerate(live["fronts"], 1):
        alone = selected[site]
        row = {"site": site, "first_order_change": difference(alone, group)}
        for k in (
            "first_proposal",
            "first_order",
            "first_cooldown",
            "first_damage",
            "unfunded_or_filtered_frames",
            "commands",
            "camera_visits",
        ):
            row[k] = [alone[k], group[k]]
        for k in ("guards_lost", "confirmed_kills"):
            row[k] = [len(alone[k]), len(group[k])]
        rows.append(row)
    return {
        "race": live["race"],
        "seed": live["seed"],
        "binary_sha256": live["binary_sha256"],
        "columns": ["one active group", "all groups"],
        "sites": rows,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("live", type=Path)
    parser.add_argument("controls", type=Path, nargs="+")
    args = parser.parse_args()
    print(
        json.dumps(
            compare(
                json.loads(args.live.read_text()),
                [json.loads(p.read_text()) for p in args.controls],
            ),
            indent=2,
        )
    )
