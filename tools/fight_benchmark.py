"""Compare frozen combat forecasts to realized value trades. Run from a snapshot.

The observed policy may disengage. These are discrepancies for review, never
labels for an unplayed action. Tracker deaths and owner HP are separate studies.
"""

import argparse
from collections import Counter
import json
import math
from pathlib import Path
from statistics import mean
import subprocess

HERE = Path(__file__).resolve().parent
SIDES = ("p1", "p2")


def unit(row):
    return dict(id=row["tag"], type=row["type"], hp=row["hp"],
                shield=row["shield"], energy=row["energy"], flying=row["flying"],
                x=row["x"], y=row["y"], **{"max-hp": row["hp_max"], "max-shield": row["shield_max"]})


def observed(row):
    data = row["fight_snapshots"]
    if row.get("allow_macro"):
        raise ValueError("production enabled")
    if data["version"] != 1 or data["horizon_loops"] != 180:
        raise ValueError("unsupported snapshot")
    # These two flags move the start to the first observation after setup.
    # Stale enemy telemetry, incomplete armies and pre-setup samples still fail.
    flags = set(data["flags"]) - {"health_override", "energy_override"}
    if flags:
        raise ValueError(", ".join(sorted(flags)))
    start, end = data["start"], data["end"]
    if not start or not end:
        raise ValueError("missing end")
    loops = end["loop"] - start["loop"]
    if loops <= 0 or (loops < 180 and row["win_type"] != "ko"):
        raise ValueError("short window")
    if any(s["p2_source"] != "owner" for s in (start, end)):
        raise ValueError("missing owner")
    result = dict(setup=data["flags"], id=row["id"], category=row["category"], loops=loops,
                  winner=("win" if row["winner"] in ("Mothman", "Mothman-P1") else
                          "loss" if row["winner"] in ("MicroDummy", "Mothman-P2") else "draw"),
                  terrain=row["terrain"], matchup=row["race"][0]+"v"+row["enemy_race"][0])
    for side in SIDES:
        units = result[side] = [unit(u) for u in start[side]]
        result[side+"_upgrades"] = row[side+"_upgrades"]
        if len(row["applied_"+side+"_upgrade_ids"]) != len(result[side+"_upgrades"]):
            raise ValueError("unconfirmed upgrade set")
        before = {u["id"]: u["type"] for u in units}
        after = {u["tag"]: u["type"] for u in end[side]}
        if not units or len(before) != len(units) or len(after) != len(end[side]):
            raise ValueError("invalid roster")
        if any(before.get(k) != v for k, v in after.items()):
            raise ValueError("reinforcement or morph")
        if len(units) != row[side+"_start_cnt"]:
            raise ValueError("incomplete roster")
        result[side+"_remaining"] = {u["tag"]: u["hp"] + u["shield"] for u in end[side]}
    return result


def score(row, pred, tracker=False):
    if "error" in pred:
        raise ValueError(pred["error"])
    totals, losses = [], []
    for side in SIDES:
        units, values = row[side], pred[side+"_values"]
        if not units or len(values) != len(units) or any(
                not math.isfinite(v) or v <= 0 for v in values):
            raise ValueError("unsupported unit value")
        totals.append(sum(values))
        if tracker:
            dead = set(row[side+"_dead"])
            if not dead.issubset({u["id"] for u in units}):
                raise ValueError("unknown casualty")
            losses.append(sum(v for u, v in zip(units, values) if u["id"] in dead))
        else:
            # The rollout pools HP and shields by type, pricing each bucket
            # relative to its starting health and capping recovery at that level.
            initial, final, full = Counter(), Counter(), Counter()
            for u, value in zip(units, values):
                kind = u["type"]
                initial[kind] += u["hp"] + u["shield"]
                final[kind] += row[side+"_remaining"].get(u["id"], 0)
                full[kind] += value
            losses.append(sum(full[k] * max(0, 1 - final[k] / initial[k]) for k in full))
    scale = sum(totals)
    actual = round(losses[1] - losses[0], 8)
    estimate = round(pred["commit"], 8)
    if not math.isfinite(estimate):
        raise ValueError("invalid estimate")
    return {**{k: row.get(k) for k in ("id", "run", "category", "matchup", "terrain", "loops", "winner")},
            "setup": row.get("setup"), "unmodeled_upgrades": pred.get("unmodeled_upgrades", []),
            "action": pred["action"], "commit": estimate, "retreat": pred["retreat"],
            "actual": actual, "starting_advantage": totals[0] - totals[1],
            "total_value": scale, "error_fraction": (estimate - actual) / scale}


def summary(rows):
    # Exact ties are abstentions. Compare on the same directional contests.
    valid = [r for r in rows if r["actual"] != 0]
    common = [r for r in valid if r["commit"] and r["starting_advantage"]]
    def correct(key, cohort):
        return sum(r[key] * r["actual"] > 0 for r in cohort)
    return dict(paired_negative=sum(r["actual"] < 0 for r in common),
                predicted_gain=sum(r["commit"] > 0 for r in common),
                false_gain=sum(r["commit"] > 0 > r["actual"] for r in common),
                predicted_loss=sum(r["commit"] < 0 for r in common),
                false_loss=sum(r["commit"] < 0 < r["actual"] for r in common),
                n=len(rows), nonzero=len(valid), correct=correct("commit", valid),
                abstained=sum(not r["commit"] for r in valid), paired=len(common),
                paired_sim=correct("commit", common), paired_value=correct("starting_advantage", common),
                mean_absolute_error=mean(abs(r["error_fraction"]) for r in rows) if rows else None,
                zero_trade_error=mean(abs(r["actual"]) / r["total_value"] for r in rows) if rows else None)


def forecasts(inputs):
    """Only opening observations go to the simulator. Bound memory per batch."""
    for i in range(0, len(inputs), 256):
        batch = inputs[i:i + 256]
        requests = [{k: r[k] for s in SIDES for k in (s, s+"_upgrades")} for r in batch]
        run = subprocess.run(["racket", HERE / "forecast-fights.rkt"], check=True,
                             input="".join(json.dumps(r)+"\n" for r in requests),
                             text=True, stdout=subprocess.PIPE, timeout=60)
        for row, line in zip(batch, run.stdout.splitlines(), strict=True):
            yield row, json.loads(line)


def evaluate(source, tracker=False):
    inputs, excluded = [], []
    for row in source:
        if not tracker and row["scoring_mode"] != "combat":
            continue
        try:
            inputs.append(row if tracker else observed(row))
        except (KeyError, TypeError, ValueError) as error:
            excluded.append(dict(id=row["id"], reason=str(error)))
    rows = []
    for row, pred in forecasts(inputs):
        try:
            rows.append(score(row, pred, tracker))
        except (ValueError, KeyError, TypeError, ZeroDivisionError) as error:
            excluded.append(dict(id=row["id"], reason=str(error)))
    breakdown = {}
    for field in ("category", "matchup", "action", "winner"):
        breakdown[field] = {
            key: summary([r for r in rows if r[field] == key])
            for key in sorted({r[field] for r in rows if r[field]})
        }
    return dict(breakdown=breakdown, measure="tracker deaths only" if tracker else "owner health and shields",
                summary=summary(rows), excluded=excluded,
                fights=sorted(rows, key=lambda r: -abs(r["error_fraction"])))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="arena.json or reconstructed tracker JSONL")
    parser.add_argument("--tracker", action="store_true")
    args = parser.parse_args()
    with args.source.open() as stream:
        data = (json.loads(line) for line in stream) if args.tracker else json.load(stream)["scenarios"]
        report = evaluate(data, args.tracker)
    meta = HERE.parent / ".snapshot_meta.json"
    report["forecast_revision"] = json.loads(meta.read_text())["rev_id"] if meta.exists() else None
    print(json.dumps(report, indent=2, allow_nan=False))

