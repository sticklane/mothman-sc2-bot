"""Run one rotating tactical shard against a frozen bot snapshot."""

import argparse
import hashlib
import json
import math
import os
import shutil
import subprocess
import sys
from pathlib import Path

from tactics import summarize

HERE = Path(__file__).resolve().parent
DEFAULT_PLAN = HERE / "breadth" / "drills.json"
DEFAULT_MAP = "AcropolisAIE.SC2Map"
DEFAULT_IMAGE = "docker.io/aiarena/arenaclient-combined:v0.8.0"


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def object_digest(value):
    return digest(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def write_json(path, value):
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(
        json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    temporary.replace(path)


def prepare(snapshot, arena, plan_path, catalog_path, shard, image, ids_path=None):
    if shard < 0:
        raise ValueError("shard must be nonnegative")
    runner = snapshot / "tools" / "sc2-tactics-arena.py"
    if not runner.is_file():
        raise ValueError(f"snapshot arena runner is missing: {runner}")
    data = catalog_path.read_bytes()
    records = json.loads(data)["scenarios"]
    catalog = {row["id"]: row for row in records}
    if len(catalog) != len(records):
        raise ValueError("catalog contains duplicate scenario IDs")
    if ids_path is not None:
        plan = load(ids_path)
        selected_ids = plan["scenario_ids"]
        shard_index, shard_count = None, None
    else:
        plan = load(plan_path)
        if digest(data) != plan["catalog_sha256"]:
            raise ValueError(
                "catalog differs from the shard plan; supply its pinned file via --catalog"
            )
        shards = plan["shards"]
        if not shards or any(
            not isinstance(group, list) or not group for group in shards
        ):
            raise ValueError("shard plan is empty or contains an empty shard")
        planned = [sid for group in shards for sid in group]
        if len(planned) != len(catalog) or set(planned) != set(catalog):
            raise ValueError(
                "shard plan must assign each catalog scenario exactly once"
            )
        shard_count = len(shards)
        shard_index = shard % shard_count
        selected_ids = shards[shard_index]
    if (
        not isinstance(selected_ids, list)
        or not selected_ids
        or any(not isinstance(sid, str) or sid not in catalog for sid in selected_ids)
        or len(selected_ids) != len(set(selected_ids))
    ):
        raise ValueError(
            "selected scenario IDs must be nonempty, unique and present in the catalog"
        )
    selected = {sid: catalog[sid] for sid in selected_ids}
    map_names = {row.get("map") or DEFAULT_MAP for row in selected.values()} | {
        DEFAULT_MAP
    }
    map_digests = {}
    for name in sorted(map_names):
        maps_dir = arena / "maps"
        if Path(name).name != name:
            raise ValueError(f"invalid map name: {name}")
        map_digests[name] = digest((maps_dir / name).read_bytes())
    meta_path = snapshot / ".snapshot_meta.json"
    metadata = load(meta_path) if meta_path.is_file() else {}
    return (
        {
            "snapshot": str(snapshot),
            "snapshot_revision": {
                key: metadata.get(key) for key in ("rev_id", "commit_id")
            },
            "runner_sha256": digest(runner.read_bytes()),
            "catalog_sha256": digest(data),
            "plan_sha256": object_digest(plan),
            "image": image,
            "opponent_mode": "self",
            "step_size": 4,
            "map_sha256": map_digests,
            "requested_shard": shard if ids_path is None else None,
            "shard_index": shard_index,
            "shard_count": shard_count,
            "selection": "targeted" if ids_path is not None else "breadth",
            "scenario_ids": list(selected),
        },
        selected,
        data,
    )


def scenario_digest(manifest, spec):
    return object_digest(
        {
            "spec": spec,
            "map_sha256": manifest["map_sha256"][spec.get("map") or DEFAULT_MAP],
            "image": manifest["image"],
            "step_size": manifest["step_size"],
        }
    )


def paired_starts(reference, manifest):
    """Transfer only initial locations. The runner never sees baseline outcomes."""
    if reference["catalog_sha256"] != manifest["catalog_sha256"]:
        raise ValueError("different paired catalog")
    if reference["runner_sha256"] != manifest["runner_sha256"]:
        raise ValueError("different paired runner")
    starts = {}
    for row in reference["scenarios"]:
        key = row["id"]
        if key in starts or key not in manifest["scenario_ids"]:
            raise ValueError("unexpected paired drill")
        if row.get("duel_seed") != manifest["duel_seed"]:
            raise ValueError("different paired seed")
        xy = row.get("p1_start_xy")
        if not valid_start(xy):
            raise ValueError("missing paired spawn")
        starts[key] = xy
    if set(starts) != set(manifest["scenario_ids"]):
        raise ValueError("incomplete paired starts")
    return starts


def valid_start(xy):
    return (
        isinstance(xy, list)
        and len(xy) == 2
        and all(type(v) in (int, float) and math.isfinite(v) for v in xy)
    )


def repeat_starts(path, manifest):
    starts = load(path)
    if (
        manifest["selection"] != "targeted"
        or "duel_seed" not in manifest
        or not isinstance(starts, dict)
        or not starts
        or not starts.keys() <= set(manifest["scenario_ids"])
        or not all(map(valid_start, starts.values()))
    ):
        raise ValueError("invalid retest starts")
    return starts


def qualification_helper(runner):
    path = runner.resolve()
    folder = HERE if path == HERE / "live-arena.py" else path.parent / "eval-loop"
    helper = folder / "drill_decision_audit.py"
    if helper.is_symlink():
        raise ValueError("Redirected decision auditor")
    return helper


def qualification_tool_digest(helper, source):
    if b'"--runner-sha256"' not in source:
        return digest(source)
    folder = helper.parent
    paths = [folder / f"{name}.py" for name in (
        "choice_contacts", "clips", "drill_comparison", "interactions", "league_practice",
        "mine_fights", "pair_events", "play_review", "replay_archive", "replay_fronts",
        "situations", "spell_timeline", "volley_timing",
    )]
    commands = folder / "replay_commands.py"
    paths.append(commands if commands.is_file() else folder.parent / commands.name)
    return object_digest({helper.name: digest(source), **{p.name: digest(p.read_bytes()) for p in paths}})


def qualify_combat_fronts(result, selected, runner, raw_report, catalog, manifest):
    rows = {
        row["id"]: row for row in result["scenarios"]
        if row.get("rival_sha256") and row.get("scoring_mode") != "non-combat"
        and (selected[row["id"]].get("fights") or row.get("concurrent"))
    }
    if not rows:
        return
    receipt = raw_report.with_name("decision-training.json")
    try:
        helper = qualification_helper(runner)
        source = helper.read_bytes()
        helper_hash = qualification_tool_digest(helper, source)
        runner_hash = digest(runner.read_bytes())
        if manifest.get("runner_sha256") not in (None, runner_hash):
            raise ValueError("Arena runner changed before qualification")
        command = [
            sys.executable, "-B", str(helper), "--arena-report", str(raw_report),
            "--catalog", str(catalog), "--out", str(receipt),
        ]
        if b'"--runner-sha256"' in source:
            command.extend(["--runner", str(runner), "--runner-sha256", runner_hash])
        elif runner.name != "sc2-tactics-arena.py":
            raise ValueError("Qualification tool does not identify the installed arena runner")
        subprocess.run(command, check=True, capture_output=True, text=True, timeout=75)
        if digest(runner.read_bytes()) != runner_hash:
            raise ValueError("Arena runner changed during qualification")
        if qualification_tool_digest(helper, helper.read_bytes()) != helper_hash:
            raise ValueError("Qualification tool changed during the audit")
        qualifications = load(receipt)
        if (
            not isinstance(qualifications, dict) or qualifications.keys() != rows.keys()
            or not all(isinstance(item, dict) for item in qualifications.values())
        ):
            raise ValueError("Qualification receipt does not match the combat scenarios")
        manifest["decision_training_sha256"] = digest(receipt.read_bytes())
        manifest["decision_auditor_sha256"] = helper_hash
        result["decision_auditor_sha256"] = helper_hash
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        manifest["decision_training_error"] = str(exc)
        if isinstance(exc, subprocess.CalledProcessError):
            manifest["decision_training_error"] += " " + (exc.stderr or "")[-500:]
        qualifications = {
            sid: {"status": "excluded", "eligible": False, "reasons": ["qualification_unavailable"]}
            for sid in rows
        }
    for sid, row in rows.items():
        row["decision_training"] = qualifications[sid]


def run(
    snapshot, out, arena, manifest, selected, catalog_data, reference=None, repeat=None
):
    if out == arena or not out.is_relative_to(arena):
        raise ValueError(
            "live output must be in a dedicated directory under the arena directory"
        )
    if out.is_relative_to(snapshot):
        raise ValueError("output directory must be outside the snapshot")
    if not any(manifest["snapshot_revision"].values()):
        raise ValueError("live worker requires a revision-attributed snapshot")
    out.mkdir(parents=True, exist_ok=True)
    manifest_path = out / "manifest.json"
    if any(out.iterdir()):
        raise ValueError(f"output directory must be empty: {out}")
    with manifest_path.open("x", encoding="utf-8") as handle:
        manifest["status"] = "running"
        json.dump(manifest, handle, indent=2, sort_keys=True)
        handle.write("\n")

    try:
        catalog = out / "catalog.json"
        catalog.write_bytes(catalog_data)
        raw_report = out / "arena.raw.json"
        report = out / "arena.json"
        stream_dir = out / "stream"
        stream_dir.mkdir()
        stream = stream_dir / "scenarios.jsonl"
        runner = Path(
            manifest.get("paired_runner", snapshot / "tools" / "sc2-tactics-arena.py")
        )
        benchmark = runner.with_name("fight_benchmark.py")
        if digest(runner.read_bytes()) != manifest["runner_sha256"]:
            raise ValueError("arena runner changed before launch")
        if '"--rival-arena"' not in runner.read_text():
            # Archived gameplay snapshots predate two-slot support. Pin one
            # installed live harness for both arms and record its actual hash.
            runner = HERE / "live-arena.py"
            if not runner.is_file():
                runner = HERE.parent / "sc2-tactics-arena.py"
            if not runner.is_file():
                raise ValueError("This snapshot requires the live arena runner")
            manifest["paired_runner"] = str(runner)
            manifest["runner_sha256"] = digest(runner.read_bytes())
        command = [
            sys.executable,
            str(runner),
            "--mode",
            "duel",
            "--opponent",
            "self",
            "--rival",
            "rotate",
            "--suite",
            "all",
            "--scenario-ids",
            ",".join(selected),
            "--workers",
            str(manifest["workers"]),
            "--step-size",
            str(manifest["step_size"]),
            "--map",
            DEFAULT_MAP,
            "--image",
            manifest["image"],
            "--repo-dir",
            str(snapshot),
            "--arena-dir",
            str(arena),
            "--maps-dir",
            str(arena / "maps"),
            "--scenarios",
            str(catalog),
            "--out",
            str(raw_report),
            "--stream-jsonl",
            str(stream),
            "--save-replays-dir",
            str(out / "replays"),
        ]
        bank = arena / "live-rivals"
        if (bank / "live-rivals.json").is_file():
            manifest["live_pool_sha256"] = digest((bank / "live-rivals.json").read_bytes())
            command.extend(["--rival-arena", str(bank.resolve())])
        if "duel_seed" not in manifest:
            manifest["duel_seed"] = int(manifest["plan_sha256"][:7], 16) or 1
        if "duel_seed" in manifest:
            command.extend(["--duel-seed", str(manifest["duel_seed"])])
        if "opening_trial" in manifest:
            command.extend(["--opening-trial", manifest["opening_trial"]])
        if reference:
            raw = reference.read_bytes()
            starts = paired_starts(json.loads(raw), manifest)
            manifest["paired_reference_sha256"] = digest(raw)
        elif repeat:
            starts = repeat_starts(repeat, manifest)
            manifest["repeat_starts_sha256"] = object_digest(starts)
        if reference or repeat:
            write_json(out / "starts.json", starts)
            command.extend(["--start-file", str(out / "starts.json")])
        manifest["command"] = command
        write_json(manifest_path, manifest)
        if shutil.which("podman") is None:
            raise ValueError("Podman executable is unavailable")
        with (out / "runner.log").open("w", encoding="utf-8") as log:
            completed = subprocess.run(
                command,
                check=False,
                cwd=out,
                stdout=log,
                stderr=subprocess.STDOUT,
                env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
            )
        manifest["runner_returncode"] = completed.returncode
        if completed.returncode:
            raise ValueError(
                f"arena runner exited {completed.returncode}; see runner.log"
            )
        result = load(raw_report)
        if not isinstance(result, dict) or not isinstance(
            result.get("scenarios"), list
        ):
            raise TypeError("malformed arena report")
        if (
            result.get("opponent_mode") != manifest["opponent_mode"]
            or result.get("map") != DEFAULT_MAP
        ):
            raise ValueError(
                "arena report describes a different opponent mode or default map"
            )
        for key, value in manifest["snapshot_revision"].items():
            if value and result.get(key) != value:
                raise ValueError(f"arena revision disagrees with snapshot {key}")
        for name, expected in manifest["map_sha256"].items():
            if digest((arena / "maps" / name).read_bytes()) != expected:
                raise ValueError(f"map changed during the run: {name}")
        if digest(runner.read_bytes()) != manifest["runner_sha256"]:
            raise ValueError("arena runner changed during the run")
        result["runner_sha256"] = manifest["runner_sha256"]
        result["catalog_sha256"] = manifest["catalog_sha256"]
        result["map_sha256"] = manifest["map_sha256"][DEFAULT_MAP]
        for row in result["scenarios"]:
            sid = row["id"]
            if sid not in selected:
                raise ValueError(f"unexpected scenario in report: {sid}")
            if "duel_seed" in manifest and (
                row.get("duel_seed") != manifest["duel_seed"]
                or not valid_start(row.get("p1_start_xy"))
            ):
                raise ValueError(
                    f"missing or inconsistent starting conditions for {sid}"
                )
            if not row.get("rival_sha256") or row.get("p2_bot") in (None, "", "MicroDummy"):
                raise ValueError("Missing live rival identity")
            spec = selected[sid]
            for field, expected in (
                ("race", spec["our_race"]),
                ("enemy_race", spec["enemy_race"]),
                ("category", spec["category"]),
            ):
                if row.get(field) != expected:
                    raise ValueError(
                        f"scenario {sid} has a different {field} from the plan"
                    )
            effective_map = spec.get("map") or DEFAULT_MAP
            row["effective_map"] = effective_map
            # Mining and vision exercises can explicitly start without opponents.
            row["empty_opposition"] = (
                spec.get("scoring_mode") == "non-combat"
                and not spec.get("p2_units")
                and not spec.get("p2_loaded_transports")
            )
            row["scenario_sha256"] = scenario_digest(manifest, spec)
        qualify_combat_fronts(result, selected, runner, raw_report, catalog, manifest)
        write_json(report, result)
        from squad_outcomes import publish as publish_contacts

        publish_contacts(report)
        # Both arms use the same frozen forecaster. Keep failures and model
        # discrepancies out of game scoring and promotion decisions.
        if benchmark.is_file() and any(r.get("fight_snapshots") for r in result["scenarios"]):
            try:
                audit = subprocess.run(
                    [sys.executable, str(benchmark), str(report)],
                    capture_output=True, text=True, timeout=75, check=True,
                )
                write_json(out / "fight-forecast.json", json.loads(audit.stdout))
                manifest["forecast"] = "fight-forecast.json"
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                manifest["forecast_error"] = str(error)
                if isinstance(error, subprocess.CalledProcessError):
                    manifest["forecast_error"] += " " + error.stderr[-500:]
        diagnostics = summarize(report)
        write_json(out / "diagnostics.json", diagnostics)
        manifest["missing_scenarios"] = sorted(
            set(selected) - {row["id"] for row in diagnostics}
        )
        manifest["fault_scenarios"] = sorted(
            row["id"] for row in diagnostics if row["result"] == "fault"
        )
        manifest["report_sha256"] = digest(report.read_bytes())
        manifest["status"] = (
            "partial"
            if manifest["missing_scenarios"] or manifest["fault_scenarios"]
            else "complete"
        )
        return 2 if manifest["status"] == "partial" else 0
    except (OSError, ValueError, KeyError, TypeError, KeyboardInterrupt) as error:
        manifest["status"] = "failed"
        manifest["error"] = str(error) or "interrupted"
        print(manifest["error"], file=sys.stderr)
        return 130 if isinstance(error, KeyboardInterrupt) else 1
    finally:
        write_json(manifest_path, manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("outdir", type=Path)
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument("--shard", type=int, help="zero-based rotation index")
    selection.add_argument(
        "--ids", type=Path, help="targeted plan with a scenario_ids list"
    )
    parser.add_argument("--arena-dir", type=Path, default=HERE.parent)
    parser.add_argument(
        "--plan",
        type=Path,
        default=DEFAULT_PLAN,
        help="breadth plan with catalog_sha256 and shards",
    )
    parser.add_argument("--catalog", type=Path, help="catalog pinned by the shard plan")
    parser.add_argument("--image", default=DEFAULT_IMAGE)
    parser.add_argument("--paired-runner", type=Path)
    parser.add_argument("--duel-seed", type=int)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--paired-reference", type=Path)
    source.add_argument("--repeat-starts", type=Path)
    parser.add_argument(
        "--plan-only",
        action="store_true",
        help="verify inputs and print the selected fixtures",
    )
    parser.add_argument("--workers", type=int, choices=range(1, 33), default=1)
    args = parser.parse_args()
    snapshot = args.snapshot.resolve()
    arena = args.arena_dir.resolve()
    catalog = args.catalog or snapshot / "tools" / "arena-scenarios.json"
    try:
        manifest, selected, data = prepare(
            snapshot,
            arena,
            args.plan,
            catalog,
            args.shard or 0,
            args.image,
            args.ids,
        )
        manifest["workers"] = min(len(selected), args.workers)
        if args.paired_runner:
            runner = args.paired_runner.resolve()
            if runner != catalog.resolve().with_name("sc2-tactics-arena.py"):
                raise ValueError(
                    "paired runner must belong to the pinned catalog snapshot"
                )
            if args.duel_seed is None or not 0 < args.duel_seed < 2**32:
                raise ValueError("paired duels need a nonzero uint32 seed")
            manifest.update(
                paired_runner=str(runner),
                runner_sha256=digest(runner.read_bytes()),
                duel_seed=args.duel_seed,
            )
        elif args.paired_reference or args.duel_seed is not None:
            raise ValueError("paired duels need a shared runner")
        if args.repeat_starts:
            manifest["repeat_count"] = len(repeat_starts(args.repeat_starts, manifest))
        if args.plan_only:
            print(json.dumps(manifest, indent=2, sort_keys=True))
            return 0
        return run(
            snapshot,
            args.outdir.resolve(),
            arena,
            manifest,
            selected,
            data,
            args.paired_reference,
            args.repeat_starts,
        )
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
