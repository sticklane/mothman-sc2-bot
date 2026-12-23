"""Compare calm second-batch completion from the same frozen SC2 opening."""

import argparse
import json
from pathlib import Path

from raid_comparison import supply_completion, tags


def timings(report, forecast):
    cycle = report["second_cycle"]
    army = cycle["army"]
    start = cycle["started"]
    end = report["end_tick"]
    first = report["first_army"]
    completed = tags(army["completed_tags"])
    if (
        report.get("forecast_supply", False) is not forecast
        or report["status"] != "verified"
        or "raid" in report
        or report["fronts"]
        or not report["recover_workers"]
        or report["completed"] != end
        or not first["accepted"] <= first["observed"] <= first["completed"] <= start
        or not start <= army["accepted"] <= army["observed"] <= army["completed"] <= end
        or army["count"] != len(completed)
        or not completed
        or army["kind"] != first["kind"]
        or army["count"] != first["count"]
        or cycle["worker_tag"] in completed
        or not start <= cycle["worker_accepted"] <= end
        or report["workers"] != cycle["workers_before"] + 1
        or report["worker_orders"] != cycle["orders_before"] + 1
    ):
        raise ValueError("invalid second production cycle")
    provider = cycle["supply"]
    ready = supply_completion(provider, first["observed"] if forecast else start, end)
    if provider is not None and (
        ready is None
        or provider["start_cap"] + provider["capacity"] != report["food_cap"]
    ):
        raise ValueError("unconfirmed capacity increase")
    return {
        "checkpoint": start,
        "supply_ready": ready,
        "army_order": army["accepted"],
        "army_complete": army["completed"],
        "opening_complete": end,
    }


def compare(control, forecast):
    for key in (
        "map",
        "map_sha256",
        "binary_sha256",
        "race",
        "requested",
        "seed",
        "caps",
        "started",
        "first_supply",
        "first_production",
        "spawning_pool",
        "first_army",
    ):
        if control[key] != forecast[key]:
            raise ValueError(f"unmatched {key}")
    for key in ("workers_before", "orders_before", "demand_halves"):
        if control["second_cycle"][key] != forecast["second_cycle"][key]:
            raise ValueError(f"unmatched {key}")
    a, b = timings(control, False), timings(forecast, True)
    return {
        "race": control["race"],
        "seed": control["seed"],
        "map": control["map"],
        "control": a,
        "forecast": b,
        "loops_saved": {
            k: a[k] - b[k] if a[k] is not None and b[k] is not None else None for k in a
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("forecast", type=Path)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                compare(
                    json.loads(args.control.read_text()),
                    json.loads(args.forecast.read_text()),
                ),
                indent=2,
            )
        )
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))
