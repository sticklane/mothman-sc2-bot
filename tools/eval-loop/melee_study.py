"""Repeat a matched mineral defense in isolated SC2 duels, outside release scoring."""

import argparse
import tempfile
from collections import Counter
from pathlib import Path

import drill_worker as worker
from clips import _streams
from freeze import index
from group_orders import review
from loop import digest, read, sha

CATALOG = Path(__file__).with_name("melee_defense.json")
SPAWN = [33.5, 138.5]
SEED = 5207786


def check_snapshot(arena, name):
    root = (arena / "snapshots/eval-loop").resolve()
    path = (root / name).resolve()
    if path.parent != root or path.name != name or not name.startswith("candidate-"):
        raise ValueError("Expected a frozen candidate name")
    identity = read(path / "identity.json")
    if name != "candidate-" + digest(identity)[:20] or identity != index(path):
        raise ValueError(f"Source changed in {name}")
    if not (path / "lib/compiled/bot-runtime_rkt.zo").is_file():
        raise ValueError(f"Compile the snapshot before staging {name}")
    return path


def birth_positions(path, start):
    positions = {}
    with _streams(path) as (archive, _, protocol):
        for e in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            if e["_gameloop"] > start:
                break
            if "m_unitTagIndex" not in e:
                continue
            tag = protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
            if e["_event"].endswith(".SUnitDiedEvent"):
                # Setup removes the original worker line before spawning the drill.
                positions.pop(tag, None)
            elif e["_event"].endswith(".SUnitBornEvent") and e["m_controlPlayerId"] in (
                1,
                2,
            ):
                name = e["m_unitTypeName"].decode()
                if name in ("Hatchery", "Drone", "Reaper", "Zergling"):
                    tick = e["_gameloop"]
                    # The initial Hatchery predates setup and starts at absolute loop zero.
                    positions[tag] = (
                        e["m_controlPlayerId"],
                        name,
                        e["m_x"],
                        e["m_y"],
                        tick if name == "Hatchery" else tick - start,
                    )
    return sorted(positions.values())


def score(path, row, spec):
    start, end = row["start_loop"], row["end_loop"]
    if (
        row["id"] != spec["id"]
        or row["duel_seed"] != SEED
        or row["p1_start_xy"] != SPAWN
        or end - start != spec["max_loops"]
    ):
        raise ValueError("Unmatched scenario, seed, spawn or duration")
    result = review(path, 1, "Zergling", start, end)
    expected = {
        (side, unit.capitalize()): n
        for side in (1, 2)
        for unit, n, *_ in spec[f"p{side}_units"]
    }
    for (side, unit), n in expected.items():
        before = row[f"p{side}_start_types"][unit.lower()]
        after = row[f"p{side}_end_types"].get(unit.lower(), 0)
        deaths = result["losses" if side == 1 else "kills"][unit]
        if before != n or before - after != deaths:
            raise ValueError(f"Tracker and scenario disagree for {unit}")
    result["positions"] = birth_positions(path, start)
    if Counter((p, k) for p, k, *_ in result["positions"]) != {
        **expected,
        (1, "Hatchery"): 1,
    }:
        raise ValueError("Unexpected starting units in replay")
    return result


def saved_duel(root, name, sid, runner, arena):
    """Read an archived single-container duel without launching the runner."""
    folder = root / name
    hashes = read(folder / "plan.json")["sha256"]
    for key, path in (
        ("catalog.json", CATALOG),
        (runner.name, runner),
        (worker.DEFAULT_MAP, arena / "maps" / worker.DEFAULT_MAP),
    ):
        if hashes[key] != sha(path):
            raise ValueError(f"Different archived input for {key}")
    report = read(folder / sid / "duel.json")
    if (
        report["rev_id"] != name
        or report["opponent_mode"] != "dummy"
        or report["map"] != worker.DEFAULT_MAP
    ):
        raise ValueError("Wrong snapshot, opponent or map")
    (row,) = report["scenarios"]
    (replay,) = (folder / sid).glob("*.SC2Replay")
    return row, replay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("baseline")
    parser.add_argument("candidate")
    parser.add_argument(
        "--scenario", choices=[s["id"] for s in read(CATALOG)["scenarios"]]
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--plan-only", action="store_true")
    mode.add_argument(
        "--from-duels", type=Path, help="Score archived single-container runs"
    )
    args = parser.parse_args()
    arena = args.arena.resolve()
    snapshots = [
        check_snapshot(arena, name) for name in (args.baseline, args.candidate)
    ]
    runner = snapshots[0] / "tools/sc2-tactics-arena.py"
    root = arena / "eval-loop/runtime/checks"
    root.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="melee-study-", dir=root))
    print(out, flush=True)
    for spec in read(CATALOG)["scenarios"]:
        sid = spec["id"]
        if args.scenario and args.scenario != sid:
            continue
        folder = out / sid
        folder.mkdir()
        ids = folder / "ids.json"
        starts = folder / "starts.json"
        worker.write_json(ids, {"scenario_ids": [sid]})
        worker.write_json(starts, {sid: SPAWN})
        pair = {}
        for arm, snapshot in zip(("baseline", "candidate"), snapshots):
            manifest, selected, data = worker.prepare(
                snapshot, arena, None, CATALOG, 0, worker.DEFAULT_IMAGE, ids
            )
            manifest.update(
                workers=1,
                paired_runner=str(runner),
                duel_seed=SEED,
                runner_sha256=worker.digest(runner.read_bytes()),
            )
            dest = folder / arm
            if args.plan_only:
                worker.write_json(folder / f"{arm}.json", manifest)
                continue
            if args.from_duels:
                row, replay = saved_duel(
                    args.from_duels, snapshot.name, sid, runner, arena
                )
                dest.mkdir()
            else:
                if worker.run(
                    snapshot, dest, arena, manifest, selected, data, repeat=starts
                ):
                    raise RuntimeError(f"Check {dest}/manifest.json")
                (row,) = read(dest / "arena.json")["scenarios"]
                (replay,) = (dest / "replays").glob("*.SC2Replay")
            result = score(replay, row, spec)
            worker.write_json(dest / "orders.json", result)
            pair[arm] = {
                key: result[key]
                for key in ("sha256", "base_build", "positions", "losses", "kills")
            }
            first = next(iter(result["orders"]), None)
            pair[arm]["opening"] = first and [
                first["loop"] - result["start"],
                first["action"],
                first["mode"],
                first["count"],
            ]
        if pair:
            if pair["baseline"]["sha256"] == pair["candidate"]["sha256"]:
                raise ValueError(f"Duplicate replay in {sid}")
            for field in ("positions", "base_build"):
                if pair["baseline"][field] != pair["candidate"][field]:
                    raise ValueError(f"Unmatched {field} in {sid}")
            for arm, row in pair.items():
                print(
                    sid,
                    arm,
                    row["opening"],
                    dict(row["losses"]),
                    dict(row["kills"]),
                    flush=True,
                )
            worker.write_json(folder / "pair.json", pair)


if __name__ == "__main__":
    main()
