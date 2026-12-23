"""Identify the inputs of the Racket target suite, separately from provenance."""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

# These entry points, tests and fixture run separate Rust experiments. Keep
# every other frozen path by default, including new or unclassified tooling.
_NATIVE_EXPERIMENTS = {
    "native_archive_smoke.py",
    "native_duel.py",
    "raid_defense_drill.py",
    "raid_defense_review.py",
    "raid_waves.py",
    "test_raid_defense_drill.py",
    "test_raid_defense_review.py",
    "test_raid_waves.py",
    "native_match.py",
    "pair_timeline.py",
    "battery_review.py",
    "test_battery_review.py",
    "test_pair_timeline.py",
    "objective_capture.py",
    "test_objective_capture.py",
    "pull_drill.py",
    "pull_review.py",
    "siege_drill.py",
    "test_native_archive_smoke.py",
    "test_native_duel.py",
    "test_native_match.py",
    "test_pull_drill.py",
    "test_pull_review.py",
    "test_siege_drill.py",
    "worker-pull.json",
    "return_drill.py",
    "return_review.py",
    "test_return_drill.py",
    "test_return_review.py",
}
_SNAPSHOT_EXCLUSIONS = {f"tools/eval-loop/{name}" for name in _NATIVE_EXPERIMENTS}
_MATCH_PLANS = {
    "attack.json",
    "confirm.json",
    "defense.json",
    "external.json",
    "screen.json",
}


def _sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _json(path):
    return json.loads(path.read_bytes())


def _snapshot(snapshot):
    files = _json(snapshot / "identity.json")
    if (
        not isinstance(files, dict)
        or not files
        or any(
            not isinstance(value, str) or len(value) != 64 for value in files.values()
        )
    ):
        raise ValueError(f"invalid frozen identity: {snapshot}")
    return {
        path: value for path, value in files.items() if path not in _SNAPSHOT_EXCLUSIONS
    }


def _plan(plan):
    if not (plan / "ready").is_file():
        raise ValueError(f"target plan is not ready: {plan}")
    details = _json(plan / "details.json")
    files = {path.name: path for path in plan.iterdir() if path.is_file()}
    for name in ("drills.json", "shards.json"):
        if name not in files:
            raise ValueError(f"target plan is missing {name}: {plan}")
    if "replay_evidence" not in details:
        # The legacy worker regenerates the plan and checks the full changes
        # list and match manifests. Keep every byte for that path.
        return {name: _sha(path) for name, path in files.items()}
    # The planned IDs, evidence, and reasons reflect any routing effects.
    # Only their diagnostic list of known standalone source changes can drop
    # those paths. Unknown plan fields and files still affect the identity.
    details["changes"] = [
        path for path in details["changes"] if path not in _SNAPSHOT_EXCLUSIONS
    ]
    return {
        "details.json": details,
        **{
            name: _sha(path)
            for name, path in files.items()
            if name != "details.json" and name not in _MATCH_PLANS
        },
    }


def target_identity(baseline, candidate, plan, *, worker=None, inputs=None):
    """Hash frozen arms, the target plan, and optional pinned worker inputs.

    Pass the installed evaluator directory as worker when scheduling. It is
    checked separately because the evaluator launches from that directory.
    Use inputs for stable additional assets such as map files or for a
    separate execution identity with frozen selection and retest artifacts.
    The rotating seed and previous job must stay out of the scheduling key.
    """
    parts = {
        "schema": 1,
        "baseline": _snapshot(Path(baseline)),
        "candidate": _snapshot(Path(candidate)),
        "plan": _plan(Path(plan)),
    }
    if worker is not None:
        parts["worker"] = {
            path.name: _sha(path)
            for path in Path(worker).iterdir()
            if path.is_file() and path.name not in _NATIVE_EXPERIMENTS
        }
    if inputs is not None:
        parts["inputs"] = {name: _sha(Path(path)) for name, path in inputs.items()}
    contents = json.dumps(parts, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(contents.encode()).hexdigest()


def observation(row):
    # Tags vary across starts. Sort equal unit types by recorded position.
    start = row.get("fight_snapshots", {}).get("start") or {}
    geometry = None
    if start.get("p1") and start.get("p2"):
        geometry = tuple(
            sorted(
                tuple(unit[k] for k in ("type", "x", "y", "hp", "shield", "energy"))
                for unit in start[side]
            )
            for side in ("p1", "p2")
        )
    commands = [
        (
            o["loop"] - row["start_loop"],
            o["ability"],
            o.get("caster_type"),
            o.get("tag_count"),
            o.get("queued"),
            o.get("target"),
            o.get("point"),
        )
        for o in row.get("p1_order_samples", [])
        if o["result"] == 1
    ]
    timing = None
    if start.get("p2_source") == "owner" and start.get("p2_loop") is not None:
        timing = (
            start["loop"] - row["start_loop"],
            start["p2_loop"] - row["start_loop"],
        )
    opening = None
    if "p1_opening_orders" in row:
        opening = [
            {**order, "loop": order["loop"] - row["start_loop"]}
            for order in row["p1_opening_orders"]
        ]
    return geometry, commands, timing, opening


def record_retest(path, build, by_run, totals, changes, divergences):
    if not (path / "retest.json").is_file():
        return
    report = _json(path / "retest.json")
    prior = by_run.get(Path(report["previous"]).resolve())
    if prior is None:
        totals["outside_window"] += 1
        return
    previous_build, previous_rows = prior
    current_rows = by_run[path.resolve()][1]
    if previous_build != build:
        totals["changed_build_batches"] += 1
        return
    totals["unchanged_build_batches"] += 1
    for row in report["rows"]:
        if row["delta"] is None or row["control_delta"] is None or row["excluded"]:
            totals["excluded"] += 1
            continue
        totals["matched"] += 1
        old, new = previous_rows[row["id"]], current_rows[row["id"]]
        if any(obs[0] is None or obs[2] is None for obs in (old, new)):
            group = "snapshot_unavailable"
        elif old[2] != new[2]:
            group = "different_observation_offsets"
        elif old[0] != new[0]:
            group = "same_offsets_different_state"
        else:
            group = "same_offsets_same_state"
        totals[group] += 1
        if row["control_delta"] != 0:
            totals["control_changed"] += 1
        if row["delta"] != 0:
            totals["candidate_changed"] += 1
            changes[row["id"]] += 1
            totals[group + "_changed"] += 1
            rich = old[3] is not None and new[3] is not None
            left, right = (old[3], new[3]) if rich else (old[1], new[1])
            if group == "same_offsets_same_state":
                i = next(
                    (idx for idx, (a, b) in enumerate(zip(left, right)) if a != b),
                    min(len(left), len(right)),
                )
                divergences.append(
                    {
                        "id": row["id"],
                        "run": path.name,
                        "previous": Path(report["previous"]).name,
                        "evidence": "opening_orders" if rich else "ability_samples",
                        "prior_samples_equal": i,
                        "captured_orders_equal": left == right,
                        "previous_order": left[i] if i < len(left) else None,
                        "current_order": right[i] if i < len(right) else None,
                    }
                )
            if not left or not right:
                totals["first_order_signature_missing"] += 1
            elif left[0] != right[0]:
                totals["first_order_signature_different"] += 1
            else:
                totals["first_order_signature_same"] += 1
        if row["delta"] != row["control_delta"]:
            totals["relative_score_changed"] += 1


def exposure(runs, snapshots):
    """Count candidate exposures. Grouping does not certify equivalent matches."""
    revisions, plans, builds, situations, starts, seeds = (set() for _ in range(6))
    totals = {"completed": 0, "with_retest_plan": 0, "rows": 0}
    omitted = []
    by_run = {}
    retests = Counter()
    changes = Counter()
    divergences = []
    for path in sorted(set(runs)):
        if not (path / "comparison.json").is_file():
            omitted.append(path.name)
            continue
        job = _json(path / "job.json")
        if job["lane"] != "target":
            raise ValueError(f"expected a target job in {path}")
        candidate = snapshots / job["candidate"]
        baseline = snapshots / job["baseline"]
        plan = target_identity(baseline, candidate, job["plan"])
        report = path / "candidate/arena.json"
        manifest = _json(path / "candidate/manifest.json")
        if manifest["status"] != "complete" or manifest["report_sha256"] != _sha(
            report
        ):
            raise ValueError(f"unverified candidate report in {path}")
        arena = _json(report)
        if arena["rev_id"] != job["candidate"]:
            raise ValueError(f"candidate identity differs in {path}")
        # Count saved bot-file versions separately from all harness changes.
        files = _snapshot(candidate)
        build = tuple(
            sorted(
                (k, v)
                for k, v in files.items()
                if not k.startswith(("tools/", "ladder/.cache/"))
            )
        )
        if not build:
            raise ValueError("missing bot files")
        build = hashlib.sha256(json.dumps(build).encode()).hexdigest()
        by_run[path.resolve()] = (
            build,
            {r["id"]: observation(r) for r in arena["scenarios"]},
        )
        record_retest(path, build, by_run, retests, changes, divergences)
        revisions.add(job["revision"])
        plans.add(plan)
        builds.add(build)
        totals["completed"] += 1
        totals["with_retest_plan"] += int((path / "retest-plan.json").is_file())
        for row in arena["scenarios"]:
            totals["rows"] += 1
            scenario = (build, row["bot"], row["id"])
            start = (
                scenario,
                arena["engine"],
                arena["runner_sha256"],
                arena["catalog_sha256"],
                row["scenario_sha256"],
                arena["map_sha256"],
                row["effective_map"],
                tuple(row["p1_start_xy"]),
                row["arena_cx"],
                row["arena_cy"],
            )
            situations.add(scenario)
            starts.add(start)
            seeds.add((start, row["duel_seed"]))
    return {
        **totals,
        "retests": dict(retests),
        "changed_result_same_observed_start": divergences,
        "candidate_changes_on_unchanged_build": dict(changes.most_common()),
        "omitted_without_comparison": omitted,
        "revisions": len(revisions),
        "snapshot_plan_keys": len(plans),
        "bot_file_versions": len(builds),
        "version_bot_scenarios": len(situations),
        "including_starts_and_harness": len(starts),
        "including_requested_seed": len(seeds),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("--after", type=str, help="run directory name, excluded")
    args = parser.parse_args()
    root = args.arena / "eval-loop/runtime/runs"
    if not root.is_dir() or (args.after and not (root / args.after).is_dir()):
        parser.error("missing run directory")
    paths = [p for p in root.glob("*-target") if not args.after or p.name > args.after]
    print(json.dumps(exposure(paths, args.arena / "snapshots/eval-loop"), indent=2))


if __name__ == "__main__":
    main()
