"""Compare focus choices with sampled alternatives, including point attacks."""

import argparse
import gzip
import json
from collections import Counter, defaultdict
from pathlib import Path


def summary(rows):
    """One exposure per sampled type and order. Keep repeated orders visible."""
    by_type = defaultdict(list)
    for r in rows:
        if r["sample"] != "order" or r["count"] < 2 or len(r["nearby"]) < 2:
            continue
        if r["target_class"] != "local_ground" and not (
            r["kind"] == "attack" and r["near_point"]
        ):
            continue
        for unit in r["nearby"]:
            by_type[r["role"], unit].append(r)
    for (role, unit), choices in sorted(by_type.items()):
        direct = [r for r in choices if r["kind"] == "target"]
        chosen = [r for r in direct if r["target"] == unit]
        # Compare once per game as a sensitivity check against repeated clicks.
        first = {}
        for r in sorted(direct, key=lambda x: (x["at"], x["side"])):
            first.setdefault(r["id"], r)
        yield {
            "role": role,
            "unit": unit,
            "chosen": len(chosen),
            "direct": len(direct),
            "point_attacks": len(choices) - len(direct),
            "games": len(first),
            "first_choice": sum(r["target"] == unit for r in first.values()),
            "others": dict(Counter(r["target"] for r in direct if r["target"] != unit)),
            "examples": [
                [r["id"], r["side"], r["at"], r["target"]] for r in first.values()
            ],
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("orders", type=Path, help="Compressed role_orders.py output")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with gzip.open(args.orders) as stream:
        report = list(summary(json.loads(line) for line in stream))
    args.output.write_text(json.dumps(report, indent=2) + "\n")
