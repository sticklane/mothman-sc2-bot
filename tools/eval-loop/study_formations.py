"""Run and resume paired native formation drills from mined JSON fixtures."""

import argparse
import hashlib
import json
import os
import subprocess
import tempfile
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

from engagement_comparison import compare
from native_opening import (
    DEFAULT_ALTERNATIVE,
    IMAGE,
    MAP,
    SC2,
    STUDY_ALTERNATIVES,
    run_opening,
)

RACES = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
MATCHUPS = {f"{own}v{enemy}": race for own, race in RACES.items() for enemy in RACES}
DEFAULT_MATCHUP = "TvT"
BATCH_ERRORS = (
    OSError,
    subprocess.SubprocessError,
    TypeError,
    ValueError,
    KeyError,
    IndexError,
)


def identity(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def write_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(value, stream, indent=2, allow_nan=False)
            stream.write("\n")
            stream.close()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def fixtures(folder, matchup):
    selected, invalid = {}, []
    for path in sorted(folder.glob("*.json")):
        try:
            obj = json.loads(path.read_text())
            if (
                not isinstance(obj, dict)
                or not {"key", "tick", "side", "patch", "units"} <= obj.keys()
            ):
                raise ValueError("expected a mined formation object")
            actual = obj.get("matchup", DEFAULT_MATCHUP)
            if actual != matchup:
                raise ValueError(f"fixture matchup {actual!r} does not match {matchup}")
            key = identity(obj)
        except (OSError, ValueError, TypeError) as exc:
            invalid.append({"sources": [str(path)], "error": str(exc)})
            continue
        selected.setdefault(key, {"fixture": obj, "sources": []})["sources"].append(
            str(path)
        )
    return selected, invalid


def summarize_trial(row, fixture_key, config):
    if row.get("error") is not None:
        return {"error": str(row["error"])}
    alternative = config.get("alternative", DEFAULT_ALTERNATIVE)
    if set(STUDY_ALTERNATIVES).intersection(row) != {alternative}:
        raise ValueError(f"native trial must report only the {alternative} alternative")
    reports = []
    for policy in ("defend", alternative):
        report = row[policy]
        if (
            report["policy"] != policy
            or identity(report["fixture"]) != fixture_key
            or report["seed"] != config["seed"]
            or report["race"] != config["race"]
            or report["requested"] != config["race"]
            or list(map(str, report["caps"])) != list(map(str, config["caps"]))
            or len(report["fronts"]) != config["fronts"]
            or report["end_tick"] < config["observe_until"]
            or report.get("binary_sha256", config["binary_sha256"])
            != config["binary_sha256"]
        ):
            raise ValueError(f"{policy} report does not match the frozen trial")
        reports.append(
            {
                **report,
                "binary_sha256": config["binary_sha256"],
                "caps": config["caps"],
            }
        )
    (group,) = compare(reports)
    if group["policies"][alternative]["matched_prefix"]["coverage"] != "player_history":
        raise ValueError("missing decision history, rebuild the opening binary")
    # Distinct policy studies can share the same nominal seed yet see
    # different baselines. Keep the entire observed control trajectory
    # comparable, even beyond the first intervention in either study.
    group["defend_history_sha256"] = hashlib.sha256(
        identity(reports[0]["decisions"]).encode()
    ).hexdigest()
    return {"comparison": json.loads(identity(group))}


def batch(run, binary, map_path, selected, config, timeout):
    response = None
    try:
        response = run(
            binary,
            map_path,
            config["race"],
            config["seed"],
            config["caps"],
            timeout,
            config["fronts"],
            observe_until=config["observe_until"],
            study=[item["fixture"] for item in selected.values()],
            **(
                {"alternative": config["alternative"]}
                if "alternative" in config
                else {}
            ),
        )
        try:
            identity(response)
        except (TypeError, ValueError) as exc:
            response = {"invalid_response": repr(response)}
            raise ValueError("native response is not valid JSON") from exc
        if (
            response["binary_sha256"] != config["binary_sha256"]
            or sha(map_path) != config["map_sha256"]
        ):
            raise ValueError("binary or map fingerprint changed")
        matched = defaultdict(list)
        for row in response["trials"]:
            key = identity(row["fixture"])
            if key not in selected:
                raise ValueError("returned an unexpected formation identity")
            matched[key].append(row)
    except BATCH_ERRORS as exc:
        return response, {key: {"error": str(exc)} for key in selected}

    results = {}
    for key in selected:
        rows = matched[key]
        if len(rows) != 1:
            results[key] = {
                "error": "missing trial" if not rows else "duplicate returned trial"
            }
            continue
        try:
            results[key] = summarize_trial(rows[0], key, config)
        except BATCH_ERRORS as exc:
            results[key] = {"error": str(exc)}
    return response, results


def net_trade(score, *, include_friendly_fire=False):
    """Change in kills minus losses, weighting gas and minerals equally."""
    total = 0
    for resource in ("minerals", "vespene"):
        killed = score.get(f"killed_{resource}")
        lost = score.get(f"lost_{resource}")
        if not killed or not lost or killed.keys() != lost.keys():
            return None
        if include_friendly_fire:
            friendly = score.get(f"friendly_fire_{resource}")
            if not friendly or friendly.keys() != killed.keys():
                return None
            if any(value is None for value in friendly.values()):
                return None
            total -= sum(friendly.values())
        for category in killed:
            if killed[category] is None or lost[category] is None:
                return None
            total += killed[category] - lost[category]
    return total


def aggregate(records, alternative=DEFAULT_ALTERNATIVE):
    def collect(values):
        known = [value for value in values if value is not None]
        if known and isinstance(known[0], dict):
            # A resumed study can contain cached rows from before a counter
            # was decoded. Preserve missing observations in either order.
            keys = dict.fromkeys(key for row in known for key in row)
            return {key: collect([row.get(key) for row in known]) for key in keys}
        return {
            "n": len(known),
            "sum": sum(known) if known else None,
            f"{alternative}_higher": sum(value > 0 for value in known),
            "defend_higher": sum(value < 0 for value in known),
            "ties": sum(value == 0 for value in known),
        }

    valid = [r["comparison"] for r in records if "comparison" in r]
    if not valid:
        return {"paired": 0, "changed_commands": 0, "deltas": None}
    pairs = [item["paired_deltas"][0] for item in valid]
    return {
        "paired": len(valid),
        "changed_commands": sum(
            item["policies"][alternative]["first_divergence"] is not None
            for item in valid
        ),
        "deltas": {
            "net_trade": collect([net_trade(pair["score"]) for pair in pairs]),
            "net_trade_including_friendly_fire": collect(
                [net_trade(pair["score"], include_friendly_fire=True) for pair in pairs]
            ),
            "score": collect([pair["score"] for pair in pairs]),
            "totals": collect([pair["totals"] for pair in pairs]),
        },
    }


def run_study(
    binary,
    formation_dir,
    output,
    *,
    map_path,
    seed,
    caps,
    fronts,
    observe_until,
    matchup=DEFAULT_MATCHUP,
    alternative=DEFAULT_ALTERNATIVE,
    chunk_size=4,
    jobs=1,
    timeout=180,
    retry_errors=False,
    runner=run_opening,
):
    if matchup not in MATCHUPS:
        raise ValueError(f"unsupported matchup {matchup!r}")
    if alternative not in STUDY_ALTERNATIVES:
        raise ValueError(f"unsupported native study alternative {alternative!r}")
    selected, invalid = fixtures(formation_dir, matchup)
    if not selected and not invalid:
        raise ValueError("no formation JSON files")
    config = {
        "schema": 2,
        "image": IMAGE,
        "engine": SC2,
        "binary_sha256": sha(binary),
        "map_sha256": sha(map_path),
        "map": MAP,
        "seed": seed,
        "caps": list(caps),
        "fronts": fronts,
        "observe_until": observe_until,
        "matchup": matchup,
        "race": MATCHUPS[matchup],
    }
    # Schema 2 requires a complete pre-intervention history across all sites.
    if alternative != DEFAULT_ALTERNATIVE:
        config["alternative"] = alternative
    freeze = hashlib.sha256(identity(config).encode()).hexdigest()
    store = output / freeze
    store.mkdir(parents=True, exist_ok=True)
    raw_dir = store / "batches"
    raw_dir.mkdir(exist_ok=True)
    records, pending, paths = {}, {}, {}
    for key, entry in selected.items():
        digest = hashlib.sha256(key.encode()).hexdigest()
        path = store / f"{digest}.json"
        paths[key] = path
        try:
            saved = json.loads(path.read_text())
            comparison = saved.get("comparison") if isinstance(saved, dict) else None
            policies = (
                comparison.get("policies") if isinstance(comparison, dict) else None
            )
            if (
                saved["config"] == config
                and identity(saved["fixture"]) == key
                and (
                    (
                        isinstance(policies, dict)
                        and policies.keys() == {"defend", alternative}
                        and isinstance(comparison.get("defend_history_sha256"), str)
                        and len(comparison["defend_history_sha256"]) == 64
                        and policies[alternative]["matched_prefix"]["coverage"]
                        == "player_history"
                    )
                    or ("error" in saved and not retry_errors)
                )
            ):
                records[key] = {**saved, "sources": entry["sources"]}
                continue
        except (OSError, TypeError, ValueError, KeyError):
            pass
        pending[key] = entry

    pending = list(pending.items())
    chunks = [
        dict(pending[start : start + chunk_size])
        for start in range(0, len(pending), chunk_size)
    ]
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        active = {
            pool.submit(batch, runner, binary, map_path, chunk, config, timeout): chunk
            for chunk in chunks
        }
        for future in as_completed(active):
            chunk = active[future]
            raw, completed = future.result()
            with tempfile.NamedTemporaryFile(
                prefix="batch-", suffix=".json", dir=raw_dir, delete=False
            ) as stream:
                raw_path = Path(stream.name)
            write_json(
                raw_path,
                {
                    "config": config,
                    "requested": list(chunk.values()),
                    "response": raw,
                    "errors": [
                        {"fixture": chunk[key]["fixture"], "error": record["error"]}
                        for key, record in completed.items()
                        if "error" in record
                    ],
                },
            )
            for key, record in completed.items():
                complete = {
                    **chunk[key],
                    **record,
                    "config": config,
                    "raw_batch": str(raw_path),
                }
                write_json(paths[key], complete)
                records[key] = complete
    trials = [records[key] for key in selected] + invalid
    summary = {
        "config": config,
        "trials": trials,
        "aggregate": aggregate(trials, alternative),
        "errors": sum("error" in row for row in trials),
    }
    write_json(output / "summary.json", summary)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("formations", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument(
        "--caps", nargs=3, type=int, required=True, metavar=("APM", "EPM", "BURST")
    )
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--fronts", type=int, required=True, choices=range(1, 6))
    parser.add_argument("--observe-until", type=int, required=True)
    parser.add_argument("--matchup", choices=MATCHUPS, default=DEFAULT_MATCHUP)
    parser.add_argument(
        "--alternative", choices=STUDY_ALTERNATIVES, default=DEFAULT_ALTERNATIVE
    )
    parser.add_argument("--chunk-size", type=int, default=4)
    parser.add_argument("--jobs", type=int, default=1, choices=range(1, 4))
    parser.add_argument(
        "--timeout", type=int, default=180, help="seconds per native batch"
    )
    parser.add_argument(
        "--retry-errors", action="store_true", help="rerun cached unsuccessful fixtures"
    )
    args = parser.parse_args()
    if (
        not 0 < args.seed < 2**32
        or min(args.caps) <= 0
        or args.chunk_size <= 0
        or args.timeout <= 0
        or not 0 <= args.observe_until <= 560
        or args.observe_until % 4
    ):
        parser.error("invalid seed, caps, chunk size, timeout or observation horizon")
    try:
        result = run_study(
            args.binary.resolve(),
            args.formations.resolve(),
            args.output.resolve(),
            map_path=(args.arena_dir / "maps" / MAP).resolve(),
            seed=args.seed,
            caps=args.caps,
            fronts=args.fronts,
            observe_until=args.observe_until,
            matchup=args.matchup,
            alternative=args.alternative,
            chunk_size=args.chunk_size,
            jobs=args.jobs,
            timeout=args.timeout,
            retry_errors=args.retry_errors,
        )
    except BATCH_ERRORS as exc:
        parser.error(str(exc))
    print(
        json.dumps(
            {
                "summary": str(args.output / "summary.json"),
                "paired": result["aggregate"]["paired"],
                "errors": result["errors"],
            }
        )
    )
    return int(result["errors"] > 0)


if __name__ == "__main__":
    raise SystemExit(main())
