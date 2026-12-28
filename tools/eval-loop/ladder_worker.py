"""Run one manifest arm through the native SC2 ladder runner using frozen source."""

import hashlib
import json
import re
import shutil
import sys
from argparse import ArgumentParser
from collections import Counter
from contextlib import contextmanager
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

from storage_guard import stage_asset

ARENA = Path(__file__).resolve().parents[1]
LIVE_REPO = Path.home() / "repos/mothman-sc2-bot"
RUN_ID = "ladder"
RUNS = Path(__file__).resolve().parent / "runtime/runs"
NAME = re.compile(r"[\w][\w .-]*", re.ASCII)


def match_limits(manifest):
    # Older in-flight pairs used a 25 minute game and a 720 second process.
    minutes = manifest.get("game_minutes", 25)
    if type(minutes) is not int or minutes not in (25, 30, 45):
        raise ValueError("Unexpected paired game duration")
    return minutes * 1344, {25: 720, 30: 900, 45: 1350}[minutes]  # 22.4 loops/s


def mark_timeouts(folder, summary):
    """The proxy can save a replay and exit successfully on its own wall timer."""
    for row in summary.get("matches", []):
        if row.get("raw_result") != "Tie" or row.get("timed_out"):
            continue
        if row.get("wall_timeout_tie") or row.get("tie_cause") == "cpu_wall_timeout":
            row["timed_out"] = True
            continue
        # Frozen runners predating the structured field still log the proxy event.
        slug = row.get("slug")
        if not slug or Path(slug).name != slug:
            continue
        log = folder / "arena/runs/ladder/logs" / (slug + "_controller.log")
        if log.is_file() and "Graceful wall timeout (" in log.read_text(
            errors="replace"
        ):
            row.update(
                timed_out=True, wall_timeout_tie=True, tie_cause="cpu_wall_timeout"
            )


def replay_players(path):
    from clips import _streams

    with _streams(path) as (archive, _, protocol):
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        return [
            (player["m_name"].decode(), player["m_race"].decode())
            for player in details["m_playerList"]
        ]


def check_matchup(row):
    """Verify both roster slots after play, including games from frozen runners."""
    players = replay_players(Path(row["replay_path"]))
    if [name for name, _ in players] != [row["bot1"], row["bot2"]]:
        return "Replay player mismatch"
    row["replay_races"] = [race for _, race in players]
    for slot, (_, race) in enumerate(players, 1):
        requested = row[f"bot{slot}_race"]
        if race not in ("Protoss", "Terran", "Zerg") or requested not in (
            "R",
            "Random",
            race,
            race[0],
        ):
            return "Replay race mismatch"
    if row["our_telemetry"]["actual_race_played"] != players[0][1]:
        return "Replay race mismatch"
    return None


def check_participation(summary):
    from clips import check_commands

    for row in summary["matches"]:
        missing = None
        try:
            missing = check_commands(Path(row["replay_path"]))
            if not missing and (issue := check_matchup(row)):
                row["command_issue"] = issue
        except Exception as error:  # noqa: BLE001 - a bad replay should only exclude its own game.
            row["command_issue"] = (
                "Unverified commands" if missing is None else "Unverified matchup"
            )
            row["command_error"] = str(error)[:240]
        else:
            if missing:
                row["command_issue"] = {
                    (1,): "No bot commands",
                    (2,): "No opponent commands",
                    (1, 2): "No player commands",
                }[tuple(missing)]


def archived_commands(folder, summary):
    """Apply an offline audit only to the exact arm that was reviewed."""
    evidence = folder / "command-checks.json"
    if evidence.is_file():
        audit = _read(evidence)
        if audit["summary_sha256"] == _sha(folder / "summary.json"):
            for row in summary["matches"]:
                issue = audit["issues"].get(row["slug"])
                if issue:
                    row["command_issue"] = issue


def reviewed_pairs(folder, comparison, docs=None):
    """Filter archived scores in memory. Never add a previously rejected game."""
    if not isinstance(comparison, dict) or "pairs" not in comparison:
        return comparison
    if docs is None:
        docs = {
            arm: _read(folder / arm / "summary.json")
            for arm in ("baseline", "candidate")
        }
    excluded = {}
    for arm, summary in docs.items():
        mark_timeouts(folder / arm, summary)
        archived_commands(folder / arm, summary)
        for row in summary.get("matches", []):
            issue = "Timeout" if row.get("timed_out") else row.get("command_issue")
            if issue:
                key = tuple(row[k] for k in ("bot1", "bot2", "map", "random_seed"))
                excluded[key] = issue
    removed = [
        [p["fixture"], excluded[tuple(p["fixture"])]]
        for p in comparison["pairs"]
        if tuple(p["fixture"]) in excluded
    ]
    if not removed:
        return comparison
    kept = [p for p in comparison["pairs"] if tuple(p["fixture"]) not in excluded]
    return dict(
        comparison,
        pairs=kept,
        valid=len(kept),
        gained=sum(p["delta"] > 0 for p in kept),
        lost=sum(p["delta"] < 0 for p in kept),
        delta=sum(p["delta"] for p in kept) / len(kept) if kept else None,
        missing_or_invalid=comparison["missing_or_invalid"] + removed,
    )


def _read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def _write(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def _sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def record_random_starts(summary, replays):
    """Verify opponent Random rolls after the game, including on older runners."""
    from play_review import parse, standard_start

    for row in summary["matches"]:
        if row.get("bot2_race") not in ("R", "Random"):
            continue
        row.pop("random_start", None)
        row.pop("random_start_error", None)
        try:
            path = _within(Path(row["replay_path"]), replays)
            game = parse(path)
            bases = game["bases"]
            races = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
            if (
                not standard_start(game)
                or game["names"] != [row["bot1"], row["bot2"]]
                or races[bases["1"][0]] != row["our_telemetry"]["actual_race_played"]
            ):
                raise ValueError("unverified player perspective or starting workers")
            row["random_start"] = {
                "opponent": races[bases["2"][0]],
                "bases": [bases["1"], bases["2"]],
                "sha256": _sha(path),
            }
        except Exception as exc:  # noqa: BLE001 - decoder failure excludes only this pair
            row["random_start_error"] = str(exc)


def _frozen(path):
    path = Path(path).resolve()
    if not (path / ".snapshot_meta.json").is_file():
        raise ValueError(f"Expected a daemon snapshot with .snapshot_meta.json: {path}")
    return path


def _within(path, root):
    path = path.resolve()
    if not path.is_relative_to(root) or not path.is_file():
        raise ValueError(f"Missing snapshot file or symlink outside snapshot: {path}")
    return path


def _runner(snapshot):
    path = _within(snapshot / "tools/run-local-sc2-arena.py", snapshot)
    spec = spec_from_file_location("_frozen_ladder_runner", path)
    module = module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    # deploy-aiarena.yml repackages each standard build under a distinct
    # v2 name. Resolve it from this arm's own snapshot, including older
    # runners. A native v2 definition always takes precedence.
    variants = module.MOTHMAN_VARIANTS
    for race in "PTZX":
        base = f"Mothman-{race}"
        if base in variants:
            variants.setdefault(base + "2", {**variants[base], "base_zip": base})
    return module


def _validate_rows(doc, runner):
    rows = doc.get("matches") if isinstance(doc, dict) else None
    if not isinstance(rows, list) or not rows:
        raise ValueError("Manifest must have a non-empty matches array")
    effective = []
    for i, row in enumerate(rows, 1):
        if not isinstance(row, dict):
            raise TypeError(f"Match {i}: expected a match object")
        for field in ("bot", "opponent", "map"):
            if not isinstance(row.get(field), str) or not NAME.fullmatch(row[field]):
                raise ValueError(f"Match {i}: invalid {field}")
        if row["bot"] not in runner.MOTHMAN_VARIANTS:
            raise ValueError(f"Match {i}: snapshot does not support {row['bot']}")
        seed = row.get("random_seed")
        if type(seed) is not int or not 0 < seed < 2**32:
            raise ValueError(f"Match {i}: a nonzero explicit uint32 seed is required")
        if row.get("p1_alias") or row.get("p2_alias"):
            raise ValueError(
                f"Match {i}: generated fixture manifests use canonical names"
            )
        if (
            row.get("p2_mode", "zip") != "zip"
            and row["opponent"] in runner.MOTHMAN_VARIANTS
        ):
            raise ValueError(f"Match {i}: frozen Mothman opponents must use ZIP mode")
        for field in ("cheese_profile", "p2_cheese_profile"):
            profile = row.get(field)
            if profile not in (None, "") and (
                not isinstance(profile, str)
                or not re.fullmatch(r"[a-zA-Z0-9_-]+", profile)
            ):
                raise ValueError(f"Match {i}: invalid {field}")
        name = row["map"]
        if name.lower().endswith(".sc2map"):
            name = name[:-7]
        fixture = {**row, "p1_mode": "source", "map": name}
        if row["opponent"] in runner.MOTHMAN_VARIANTS:
            fixture["p2_mode"] = "zip"
        effective.append(fixture)
    keys = {(r["bot"], r["opponent"], r["map"], r["random_seed"]) for r in effective}
    if len(keys) != len(effective):
        raise ValueError("Manifest repeats the same bot, opponent, map and seed")
    return effective


def _baseline_zips(baseline, rows, runner):
    opponents = {
        r["opponent"] for r in rows if r["opponent"] in runner.MOTHMAN_VARIANTS
    }
    if not opponents:
        return {}
    if baseline is None:
        raise ValueError("Mothman opponent fixtures require --baseline SNAPSHOT")
    pins = {}
    for bot in sorted(opponents):
        destination = baseline / "ladder" / f"{bot}.zip"
        if not destination.is_file():
            base = runner.MOTHMAN_VARIANTS[bot].get("base_zip")
            if base:
                destination = baseline / "ladder" / f"{base}.zip"
        archive = _within(destination, baseline)
        pins[bot] = {"path": str(archive), "sha256": _sha(archive)}
    return pins


def _stage_assets(assets, arena, rows, runner):
    maps = arena / "maps"
    bots = arena / "bots"
    maps.mkdir(parents=True)
    bots.mkdir()
    roster = assets / "bots/roster.json"
    shutil.copy2(roster, bots / roster.name)
    map_pins = {}
    for name in sorted({r["map"] for r in rows}):
        path = assets / "maps" / f"{name}.SC2Map"
        staged = maps / path.name
        stage_asset(path, staged)
        map_pins[name] = _sha(staged)
    bot_pins = {}
    for name in sorted({r["opponent"] for r in rows} - runner.MOTHMAN_VARIANTS.keys()):
        staged_bot = bots / name
        shutil.copytree(assets / "bots" / name, staged_bot, copy_function=stage_asset)
        files = [
            (file.relative_to(staged_bot).as_posix(), _sha(file))
            for file in sorted(staged_bot.rglob("*"))
            if file.is_file()
        ]
        bot_pins[name] = hashlib.sha256(json.dumps(files).encode()).hexdigest()
    return {
        "roster_sha256": _sha(bots / roster.name),
        "maps": map_pins,
        "opponents": bot_pins,
    }


def screening_order(runs, rows):
    """Estimate costs using completed screens only, before either arm starts."""
    times = {}
    # Keep recent samples across builds, without reading scores or changing
    # which games run. Most opponents occur once per arm in a screen.
    for folder in sorted(runs.glob("*-screen"), reverse=True)[:24]:
        if not (folder / "comparison.json").is_file():
            continue
        for arm in ("candidate", "baseline"):
            try:
                summary = _read(folder / arm / "summary.json")
                if summary["max_game_time"] != 30 * 1344:
                    continue
                for match in summary["matches"]:
                    seconds = match["wall_sec"]
                    if isinstance(seconds, (int, float)) and 0 < seconds < float("inf"):
                        samples = times.setdefault(match["bot2"], [])
                        if len(samples) < 16:
                            samples.append(seconds)
            except (OSError, ValueError, KeyError, TypeError):
                continue  # A missing history can only affect queue order.
    costs = {name: sum(v) / len(v) for name, v in times.items()}
    fallback = sum(costs.values()) / len(costs) if costs else 0
    return sorted(
        range(1, len(rows) + 1),
        key=lambda i: -costs.get(rows[i - 1]["opponent"], fallback),
    )


def launch_order(manifest, rows, workers, reference):
    """The challenger inherits the exact queue, including older sequential jobs."""
    natural = list(range(1, len(rows) + 1))
    if reference is not None:
        order = reference["ladder_worker"].get("launch_order", natural)
        if (
            not isinstance(order, list)
            or any(type(i) is not int for i in order)
            or sorted(order) != natural
        ):
            raise ValueError("Invalid paired launch order")
        return order
    if workers <= 1 or workers >= len(rows):
        return natural
    # Only rotation jobs can use archive timings. Standalone invocations
    # and reserved confirmation games keep the submitted order.
    parent = manifest.parent
    if (
        manifest.name == "fixtures.json"
        and parent.parent in (RUNS, RUNS.parent / "release/trials/runs")
        and re.fullmatch(r"[0-9]+-(screen|external)", parent.name)
    ):
        return screening_order(RUNS, rows)
    return natural


@contextmanager
def _native_args(module, args, baseline, pins, order=None):
    original_argv = sys.argv
    original_stage = module.stage_mothman_cache

    def stage(bot_name, mode, arena_dir, repo_dir, cheese_profile=None):
        if mode == "zip":
            if bot_name not in pins:
                raise ValueError(f"No pinned frozen opponent ZIP for {bot_name}")
            repo_dir = baseline
        return original_stage(
            bot_name, mode, arena_dir, repo_dir, cheese_profile=cheese_profile
        )

    # Match-file mode bypasses the native duration scheduler. Reorder
    # submission only, after IDs, paths, map, seed and starts are assigned.
    if order:
        execute = module.execute_arena_matches

        def submit(tasks, *pos, **kwargs):
            indexed = {task.index: task for task in tasks}
            if len(indexed) != len(tasks) or sorted(indexed) != sorted(order):
                raise ValueError("Runner task indices differ from the launch plan")
            return execute([indexed[i] for i in order], *pos, **kwargs)

        module.execute_arena_matches = submit
    module.stage_mothman_cache = stage
    sys.argv = [module.__file__, *args]
    try:
        yield
    finally:
        sys.argv = original_argv
        module.stage_mothman_cache = original_stage
        if order:
            module.execute_arena_matches = execute


def run(
    snapshot,
    outdir,
    manifest,
    *,
    baseline=None,
    assets=ARENA,
    dry_run=False,
    paired_reference=None,
    workers=1,
):
    snapshot = _frozen(snapshot)
    baseline = _frozen(baseline) if baseline else None
    outdir, manifest, assets = (Path(p).resolve() for p in (outdir, manifest, assets))
    protected = [snapshot, LIVE_REPO.resolve()]
    if baseline:
        protected.append(baseline)
    if any(outdir.is_relative_to(root) for root in protected):
        raise ValueError("Output must be outside the repository and snapshots")
    runner = _runner(snapshot)
    manifest_bytes = manifest.read_bytes()
    schedule = json.loads(manifest_bytes)
    rows = _validate_rows(schedule, runner)
    loops, timeout = match_limits(schedule)
    pins = _baseline_zips(baseline, rows, runner)
    if not dry_run:
        _within(snapshot / "ladder/.cache/racket_runtime/bin/racket", snapshot)
        _within(snapshot / "tools/sc2-match-proxy.py", snapshot)
        for row in rows:
            _within(
                snapshot / runner.MOTHMAN_VARIANTS[row["bot"]]["bot_path"], snapshot
            )
    outdir.mkdir(parents=True, exist_ok=True)
    if any(outdir.iterdir()):
        raise ValueError(f"Output directory must be empty: {outdir}")
    arena = outdir / "arena"
    asset_pins = _stage_assets(assets, arena, rows, runner)
    match_file = outdir / "matches.json"
    previous = _read(paired_reference) if paired_reference else None
    order = launch_order(manifest, rows, workers, previous)
    effective = {"matches": rows}
    if order != list(range(1, len(rows) + 1)):
        effective["launch_order"] = order
    _write(match_file, effective)
    effective_sha = _sha(match_file)
    args = [
        "--repo-dir",
        str(snapshot),
        "--arena-dir",
        str(arena),
        "--match-file",
        str(match_file),
        "--mothman-mode",
        "source",
        "--maps",
        "all",
        "--run-id",
        RUN_ID,
        "--concurrency",
        str(min(len(rows), workers)),
        "--schedule-order",
        "sequential",
        "--max-game-time",
        str(loops),
        "--timeout-sec",
        str(timeout),
    ]
    reference_sha = None
    if paired_reference and hasattr(runner, "reference_starts"):
        reference = Path(paired_reference).resolve()
        if (
            previous["ladder_worker"]["effective_manifest_sha256"] != effective_sha
            or previous["max_game_time"] != loops
            or previous["timeout_sec"] != timeout
        ):
            raise ValueError("Paired reference uses a different schedule")
        reference_sha = _sha(reference)
        args += ["--paired-reference", str(reference)]
    if dry_run:
        args.append("--dry-run")
    if "launch_order" in effective:
        print("Submitting match IDs in order", order, flush=True)
    with _native_args(runner, args, baseline, pins, effective.get("launch_order")):
        status = runner.main()
    if status:
        raise RuntimeError(f"Native ladder runner exited with status {status}")
    if dry_run:
        return None

    summary = _read(arena / "runs" / RUN_ID / "summary.json")
    if (summary["max_game_time"], summary["timeout_sec"]) != (loops, timeout):
        raise RuntimeError("Native ladder did not honor the paired game limits")
    mark_timeouts(outdir, summary)
    check_participation(summary)
    record_random_starts(summary, arena / "runs" / RUN_ID / "replays")
    expected = Counter(
        (r["bot"], r["opponent"], r["map"], r["random_seed"]) for r in rows
    )
    actual = Counter(
        (r["bot1"], r["bot2"], r["map"], r["random_seed"]) for r in summary["matches"]
    )
    if actual != expected or summary.get("mothman_mode") != "source":
        raise RuntimeError(
            "Native ladder summary does not match the effective source-mode manifest"
        )
    for pin in pins.values():
        if _sha(Path(pin["path"])) != pin["sha256"]:
            raise RuntimeError(
                f"Frozen opponent ZIP changed during evaluation: {pin['path']}"
            )
    summary["ladder_worker"] = {
        "snapshot": str(snapshot),
        "snapshot_metadata": _read(snapshot / ".snapshot_meta.json"),
        "baseline_snapshot": str(baseline) if baseline else None,
        "baseline_zip_pins": pins,
        "manifest_sha256": hashlib.sha256(manifest_bytes).hexdigest(),
        "effective_manifest_sha256": effective_sha,
        "paired_reference_sha256": reference_sha,
        "asset_pins": asset_pins,
        "launch_order": order,
    }
    temporary = outdir / ".summary.json.tmp"
    _write(temporary, summary)
    final = outdir / "summary.json"
    temporary.replace(final)
    from squad_outcomes import publish as publish_contacts

    publish_contacts(final)
    try:
        from resource_evidence import publish as publish_resources

        publish_resources(final)
    except (OSError, ValueError, TypeError, KeyError) as exc:
        print("Gas evidence unavailable", exc, file=sys.stderr)
    return final


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("outdir", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument(
        "--baseline", type=Path, help="Frozen snapshot supplying Mothman opponent ZIPs"
    )
    parser.add_argument("--arena-assets", type=Path, default=ARENA)
    parser.add_argument("--paired-reference", type=Path)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--workers", type=int, choices=range(1, 33), default=1)
    opts = parser.parse_args()
    try:
        path = run(
            opts.snapshot,
            opts.outdir,
            opts.manifest,
            baseline=opts.baseline,
            assets=opts.arena_assets,
            paired_reference=opts.paired_reference,
            dry_run=opts.dry_run,
            workers=opts.workers,
        )
    except (OSError, ValueError, TypeError, RuntimeError) as exc:
        parser.exit(1, f"{exc}\n")
    if path:
        print(path)
