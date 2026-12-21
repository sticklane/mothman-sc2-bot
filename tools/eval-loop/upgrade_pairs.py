"""Build paired arena probes, varying one side's technology at a time."""

import argparse
import json
from collections import Counter
from pathlib import Path

from drill_choices import TECH, TOOLS, arena, availability, save
from drill_comparison import UPGRADES, roster


def pairs(rows):
    """Only toggle research already present in the design.

    Removing technology preserves a feasible prerequisite timeline for early
    rushes. These synthetic probes have no scripted spell requirement.
    """
    for r in rows:
        if r.get("scoring_mode") == "non-combat" or r.get("concurrent_fights"):
            continue
        for side in ("p1", "p2"):
            key = side + "_upgrades"
            for actors, uid, name in TECH:
                tech = next(
                    (k for k in r.get(key, []) if UPGRADES.get(k, k) == name), None
                )
                if tech is None or not actors.intersection(roster(r, side)):
                    continue
                probe = {
                    k: v
                    for k, v in r.items()
                    if k not in {"expected_abilities", "min_expected_casts"}
                }
                base = r["id"]
                probe.update(
                    fast_core=False,
                    id=f"probe-{side}-{uid}-{base}",
                    description=f"{base} with {side} {tech} varied",
                )
                yield (
                    {
                        "id": probe["id"],
                        "base": base,
                        "side": side,
                        "upgrade": tech,
                        "uid": uid,
                    },
                    {**probe, key: [u for u in r[key] if u != tech]},
                    probe,
                )


def generate(out, catalog):
    cases = list(pairs(json.loads(catalog.read_text())["scenarios"]))
    if not cases:
        raise ValueError("No supported upgrade treatments")
    out.mkdir(exist_ok=True, parents=True)
    for i, file in enumerate(["manifest", "off", "on"]):
        path = out / (file + ".json")
        rows = [p[i] for p in cases]
        save(path, {"scenarios": rows})
        if i:
            errors = arena().validate_scenarios(arena().load_scenarios(str(path)))
            if errors:
                raise ValueError(errors[:5])
    print(Counter(p[0]["upgrade"] for p in cases))


def first_snapshot(r):
    sample = (r.get("fight_snapshots") or {}).get("start") or {}
    if not sample.get("p1") or not sample.get("p2"):
        return None
    return (
        sample["loop"] - r["start_loop"],
        sample.get("p2_source"),
        sorted(
            (side, u["type"], u["x"], u["y"], u["hp"], u["shield"], u["energy"])
            for side in ("p1", "p2")
            for u in sample[side]
        ),
    )


def summarize(r):
    return {
        "winner": r["winner"],
        "reason": r["end_reason"],
        "start": r["start_loop"],
        "estimated_losses": [r.get("p1_lost_val"), r.get("p2_lost_val")],
        "actions": availability(r),
    }


def compare_pair(pair, a, b):
    reasons = []
    for k in (
        "duel_seed",
        "p1_start_xy",
        "arena_cx",
        "arena_cy",
        "p1_start_types",
        "p2_start_types",
    ):
        if a.get(k) is None or a[k] != b.get(k):
            reasons.append(k)
    for side in ("p1", "p2"):
        field = "applied_" + side + "_upgrade_ids"
        extra = {pair["uid"]} if pair["side"] == side else set()
        if (
            a.get(field) is None
            or b.get(field) is None
            or extra.intersection(a[field])
            or set(a[field]) | extra != set(b[field])
        ):
            reasons.append(field)
    x, y = first_snapshot(a), first_snapshot(b)
    return {
        **pair,
        "mismatch": reasons,
        "same_first_snapshot": x == y if x and y else None,
        "same_start_loop": a["start_loop"] == b["start_loop"],
        "off": summarize(a),
        "on": summarize(b),
    }


def compare(out, paths):
    manifest = json.loads((out / "manifest.json").read_text())["scenarios"]
    off, on = [json.loads(path.read_text()) for path in paths]
    for key in ("rev_id", "map", "engine", "opponent_mode"):
        if off[key] != on[key]:
            raise ValueError("Different " + key)

    def table(report):
        index = {r["id"]: r for r in report["scenarios"]}
        if len(index) != len(report["scenarios"]):
            raise ValueError("Duplicate result")
        return index

    a, b = table(off), table(on)
    if a.keys() != b.keys() or not a or not a.keys() <= {p["id"] for p in manifest}:
        raise ValueError("Check both arms against the same manifest")
    results = [
        compare_pair(p, a[p["id"]], b[p["id"]]) for p in manifest if p["id"] in a
    ]
    save(out / "pairs.json", {"results": results})
    print(
        "Pairs",
        len(results),
        "setup mismatches",
        sum(bool(r["mismatch"]) for r in results),
        "identical first snapshots",
        sum(r["same_first_snapshot"] is True for r in results),
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--catalog", type=Path, default=TOOLS / "arena-scenarios.json")
    parser.add_argument("--results", nargs=2, type=Path, metavar=("OFF", "ON"))
    args = parser.parse_args()
    if args.results:
        compare(args.out, args.results)
    else:
        generate(args.out, args.catalog)
