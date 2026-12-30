"""Recheck scheduled opening evidence against the exact staged Rust packages."""

import hashlib
import json
import zipfile
from pathlib import Path

from clips import _streams
from native_match import RESULTS, resolve_map
from native_opening import sha256
from rust_lane import STARTS
from rust_outcome import compare_pair
from rust_practice import ARENA, ARMS

from tools.native_refresh import RUST, select, slot_transition_kind

CAPS = ("apm", "epm", "burst_apm")
DIFFICULTY = 3
LOOP_LIMIT = 8064
DECISIVE_RESULTS = {"Victory": [1, 2], "Defeat": [2, 1]}


def read(path):
    return json.loads(path.read_bytes())


def package_manifests(folder, pins):
    select(folder, "refresh-" + pins["source"][:12])
    manifests = {}
    for name in RUST:
        transition = slot_transition_kind(folder, name)
        for side in ARMS:
            source = folder / side / f"{name}.zip"
            if side == "previous" and transition is not None:
                manifests[name, side] = {"transition": transition}
                continue
            with zipfile.ZipFile(source) as package:
                manifest = json.loads(package.read("native_manifest.json"))
                binary = hashlib.sha256(package.read("matchplay")).hexdigest()
            if binary != manifest["matchplay_sha256"]:
                raise ValueError(
                    f"{name}: {side} package executable differs from its manifest"
                )
            manifests[name, side] = manifest
    return manifests


def check_game(path, fixture, manifest, archive_hash):
    level, map_hash, opponent, seed = fixture
    game = read(path)
    replay = path.with_suffix(".SC2Replay")
    expected = {
        "archive_sha256": archive_hash,
        "binary_sha256": manifest["matchplay_sha256"],
        "requested": manifest["race"],
        "caps": [manifest["caps"][key] for key in CAPS],
        "player_id": 1,
        "map": level,
        "map_sha256": map_hash,
        "opponent": opponent,
        "opponent_requested": opponent,
        "seed": seed,
        "difficulty": DIFFICULTY,
        "loop_limit": LOOP_LIMIT,
    }
    for key, value in expected.items():
        if game.get(key) != value:
            raise ValueError(f"{path}: unexpected {key}")
    policy = manifest["policy"]
    policy_keys = (
        "gas",
        "expand",
        "wait_for_support",
        "rush_goal",
        "auto_opening",
        "macro_greed",
        "timing_attack",
        *([] if policy.get("auto_opening") else ["twelve_pool"]),
    )
    for key in policy_keys:
        if game.get(key, False) is not policy.get(key, False):
            raise ValueError(f"{path}: unexpected {key}")
    if isinstance(game.get("support_tech"), dict) != policy.get("support_tech", False):
        raise ValueError(f"{path}: unexpected support_tech")
    if manifest["race"] != "Random" and game["race"] != manifest["race"]:
        raise ValueError(f"{path}: unexpected race")
    end, result = game["end_tick"], game["result"]
    if (
        type(end) is not int
        or not 4 <= end <= LOOP_LIMIT
        or result not in RESULTS
        or (result == "Limit" and end != LOOP_LIMIT)
    ):
        raise ValueError(f"{path}: invalid game endpoint")
    if replay.is_symlink() or Path(game["replay_path"]).resolve() != replay.resolve():
        raise ValueError(f"{path}: replay is outside its evidence pair")

    with _streams(replay) as (data, _, protocol):
        lobby = protocol.decode_replay_initdata(data.read_file("replay.initData"))
        state = lobby["m_syncLobbyState"]
        slots = state["m_lobbyState"]["m_slots"]
        computers = [slot for slot in slots if slot["m_control"] == 3]
        if state["m_gameDescription"]["m_mapFileName"] != level.encode() or [
            slot["m_difficulty"] for slot in computers
        ] != [DIFFICULTY]:
            raise ValueError(f"{path}: replay map or computer difficulty differs")
        users = {slot["m_userId"] for slot in slots if slot["m_control"] == 2}
        events = protocol.decode_replay_game_events(
            data.read_file("replay.game.events")
        )
        if len(users) != 1 or not any(
            event["_event"].endswith(".SCmdEvent")
            and event["_userid"]["m_userId"] in users
            for event in events
        ):
            raise ValueError(f"{path}: replay lacks orders from the local player")
        if result in DECISIVE_RESULTS:
            details = protocol.decode_replay_details(data.read_file("replay.details"))
            results = [
                p["m_result"] for p in details["m_playerList"] if not p["m_observe"]
            ]
            if results != DECISIVE_RESULTS[result]:
                raise ValueError(f"{path}: decisive result differs from replay")


def pair_summary(row):
    before, after = (row[key] for key in ("before", "after"))
    counts = {key: row[key] for key in ("supply", "workers", "army_units")} | {
        "estimated_trade": [before["trade"], after["trade"]],
        "own_worker_losses": [arm["ours"]["worker_losses"] for arm in (before, after)],
        "enemy_worker_losses": [
            arm["enemy"]["worker_losses"] for arm in (before, after)
        ],
        "minerals_collected": row["mining"]["minerals"]["collected"],
        "vespene_collected": row["mining"]["vespene"]["collected"],
        **{key: [arm["apm"][key] for arm in (before, after)] for key in before["apm"]},
        "first_army_tick": [before["first_army_tick"], after["first_army_tick"]],
    }
    metrics = {
        key: {
            "previous": old,
            "candidate": new,
            "delta": None if old is None or new is None else round(new - old, 2),
        }
        for key, (old, new) in counts.items()
    }
    return {
        **{
            key: row[key]
            for key in ("map", "race", "opponent", "seed", "comparison_tick")
        },
        "first_changed_order": row["change"],
        "metrics": metrics,
        **{
            side: {
                "replay_sha256": arm["replay"],
                "end_tick": arm["end_tick"],
                "result": arm["result"],
                "rush_exit": arm["rush_exit"],
                "rejections": arm["whole_game_rejections"],
                "delayed_errors": arm["whole_game_delayed_errors"],
            }
            for side, arm in zip(ARMS, (before, after), strict=True)
        },
    }


def verify(folder, runs):
    """Require a matched opening for every scheduled opponent and Rust profile."""
    folder = Path(folder)
    plan_path = folder / "plan.json"
    plan_hash = sha256(plan_path)
    pins = read(plan_path)
    manifests = package_manifests(folder, pins)
    batches = {}
    for run in runs:
        run = Path(run).resolve()
        number = read(run / "job.json")["number"]
        if (
            type(number) is not int
            or not 0 <= number < len(STARTS)
            or number in batches
        ):
            raise ValueError(f"{run}: unexpected or duplicate opening batch")
        if read(run / "pins.json") != pins:
            raise ValueError(f"{run}: opening batch has different release pins")
        batches[number] = run
    if len(batches) != len(STARTS):
        raise ValueError("Missing scheduled Rust opening batches")

    profiles = {name: {"pairs": []} for name in sorted(RUST)}
    binaries = {
        manifest["matchplay_sha256"]
        for manifest in manifests.values()
        if isinstance(manifest, dict) and "matchplay_sha256" in manifest
    }
    for number, (level, opponent, seed) in enumerate(STARTS):
        run = batches[number]
        fixture = (level, sha256(resolve_map(ARENA, level)), opponent, seed)
        for binary in binaries:
            if sha256(run / binary) != binary:
                raise ValueError(f"{run}: frozen executable hash differs")
        for name, profile in profiles.items():
            prev_manifest = manifests[name, "previous"]
            transition = (
                "racket"
                if prev_manifest is None
                else prev_manifest.get("transition")
            )
            if transition is not None:
                cand_path = run / name / "candidate.json"
                cand_hash = sha256(cand_path)
                check_game(
                    cand_path,
                    fixture,
                    manifests[name, "candidate"],
                    pins["candidate"][name]["sha256"],
                )
                row = compare_pair(cand_path, cand_path)
                if sha256(cand_path) != cand_hash:
                    raise ValueError(
                        f"{run}/{name}: game report changed during verification"
                    )
                if row["after"]["apm"]["accepted_unit_orders_per_minute"] <= 0:
                    raise ValueError(f"{run}/{name}: missing accepted unit orders")
                evidence = dict(pair_summary(row), run=str(run), migration=True)
                evidence["first_changed_order"] = None
                for metric in evidence["metrics"].values():
                    metric["previous"] = None
                    metric["delta"] = None
                if transition == "racket":
                    evidence["previous"] = {
                        "archive_sha256": pins["previous"][name]["sha256"],
                        "migrated_from_racket": True,
                    }
                else:
                    evidence["previous"] = {
                        "archive_sha256": pins["previous"][name]["sha256"],
                        "migrated_from_profile": transition,
                    }
                evidence["candidate"].update(
                    game_sha256=cand_hash,
                    archive_sha256=pins["candidate"][name]["sha256"],
                    binary_sha256=manifests[name, "candidate"]["matchplay_sha256"],
                )
                profile["pairs"].append(evidence)
                continue
            paths = [run / name / f"{side}.json" for side in ARMS]
            hashes = [sha256(path) for path in paths]
            for side, path in zip(ARMS, paths, strict=True):
                check_game(
                    path, fixture, manifests[name, side], pins[side][name]["sha256"]
                )
            row = compare_pair(*paths)
            if [sha256(path) for path in paths] != hashes:
                raise ValueError(
                    f"{run}/{name}: game report changed during verification"
                )
            if any(
                arm["apm"]["accepted_unit_orders_per_minute"] <= 0
                for arm in (row["before"], row["after"])
            ):
                raise ValueError(f"{run}/{name}: missing accepted unit orders")
            evidence = dict(pair_summary(row), run=str(run))
            for side, game_hash in zip(ARMS, hashes, strict=True):
                evidence[side].update(
                    game_sha256=game_hash,
                    archive_sha256=pins[side][name]["sha256"],
                    binary_sha256=manifests[name, side]["matchplay_sha256"],
                )
            profile["pairs"].append(evidence)
    if sha256(plan_path) != plan_hash:
        raise ValueError("Release plan changed during opening verification")
    select(folder, "refresh-" + pins["source"][:12])
    pairs = [pair for profile in profiles.values() for pair in profile["pairs"]]
    return {
        "source": pins["source"],
        "plan_sha256": plan_hash,
        "profiles": profiles,
        "pair_count": len(pairs),
        "changed_order_pairs": sum(
            pair["first_changed_order"] is not None for pair in pairs
        ),
    }
