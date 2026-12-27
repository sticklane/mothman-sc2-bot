from argparse import Namespace
from copy import deepcopy

import pytest
import wall_pressure as pressure


def receipt():
    def side(slot, race, kind, home):
        return {
            "player_id": slot,
            "end_tick": 12,
            "race": race,
            "stats": {"cheese_launch": None},
            "study": {
                "frames": [
                    {"tick": 0, "bank": 50, "commands": []},
                    {
                        "tick": 4,
                        "bank": 50,
                        "units": [[slot, False, kind, *home, 100]],
                        "commands": [],
                    },
                    {"tick": 8, "units": [], "commands": [], "enemy_cells": [[3, 2]]},
                    {"tick": 12, "units": [], "commands": []},
                ]
            },
        }

    host = side(1, "Zerg", 86, [1.5, 2.5])
    guest = side(2, "Protoss", 59, [8.5, 9.5])
    host["stats"]["cheese_launch"] = {"tick": 8, "live_lings": 1, "ordered_lings": 1}
    action = {"source": 22, "code": 1, "ability": 18, "tags": [4]}
    host["study"]["frames"][2]["commands"] = [
        {"code": 1, "ability": 23, "point": [8.5, 9.5], "tags": [3]},
    ]
    host["study"]["frames"][2]["units"] = [[3, False, 105]]
    guest["study"]["frames"][2]["commands"] = [action, {**action, "code": 6}]
    game = {
        "buildings": [[3, 1, "SpawningPool", 2, 2, 5]],
        "born": [[7, 1, "Zergling"]],
        "kills": [
            [12, 2, "Probe", 8, 9, "Zergling", False],
            [13, 2, "Probe", 8, 9, "Zergling", False],
        ],
    }
    start = {"host": pressure.initial(host), "guest": pressure.initial(guest)}
    launch, tags = pressure.launch(host, game, [8.5, 9.5])
    return (
        {
            "starts": start,
            "launch": launch,
            "engine_build": 75689,
            "native_end_loop": 12,
            "replay_end_loop": 12,
        },
        {"host": host, "guest": guest},
        game,
        tags,
    )


def test_pair_requires_each_start_and_ling_birth_clock():
    base = receipt()
    key = pressure.match_key(base[0])
    changed = deepcopy(base)
    changed[0]["starts"]["host"]["home"] = [2.5, 3.5]
    assert pressure.match_key(changed[0]) != key
    assert pressure.eligible(base, [1.5, 2.5], 12) == "different defender spawn"
    assert pressure.eligible(base, [8.5, 9.5], 12) is None
    changed = deepcopy(base)
    changed[0]["launch"]["ling_births"] = [6]
    assert pressure.match_key(changed[0]) != key
    changed[0]["replay_end_loop"] = 11
    assert pressure.eligible(changed, [8.5, 9.5], 12) == "missing requested cutoff"


def test_launch_requires_accepted_attack_on_defender_home():
    _, report, game, _ = receipt()
    with pytest.raises(ValueError, match="accepted Ling attack"):
        pressure.launch(report["host"], game, [1.5, 2.5])


def test_compare_each_shared_wave_once_without_treating_missing_as_zero():
    evidence = receipt()[0]

    def game(arm, sha, deaths, birth):
        return {
            **evidence,
            "arm": arm,
            "replay_sha256": sha,
            "launch": {**evidence["launch"], "ling_births": [birth]},
            "totals": {"worker_losses": deaths},
        }

    attempts = [
        {"excluded": "TimeoutExpired"},
        game("baseline", "a", 0, 7),
        game("candidate", "b", 4, 7),
        game("candidate", "b", 4, 7),
        game("candidate", "c", 2, 7),
        game("candidate", "d", 0, 6),
    ]
    results = pressure.matched_results(attempts)
    assert results["launch"]["candidate"] == {"games": 3, "worker_losses": 2}
    assert results["complete"]["candidate"] == {"games": 2, "worker_losses": 3}
    assert results["complete"]["matched_groups"] == 1
    assert results["complete"]["all_groups"] == 2
    attempts.append(game("baseline", "e", 2, 6))
    assert (
        pressure.matched_results(attempts)["complete"]["candidate"]["worker_losses"]
        == 1.5
    )
    assert pressure.matched_results(attempts[:2])["spawn"]["baseline"] == {"games": 0}


def test_guard_receipts_and_tracker_deaths_through_cutoff():
    baseline = receipt()
    baseline[1]["guest"]["study"]["frames"][1]["commands"] = [
        {"source": 3, "code": 1, "ability": 556, "tags": [10]},
        {"source": 2, "code": 1, "ability": 23, "point": [1.5, 2.5], "tags": [4]},
    ]
    baseline[1]["guest"]["score"] = {"player_id": 2, "collected_minerals": 200}
    candidate = deepcopy(baseline)
    candidate[1]["guest"]["score"]["collected_minerals"] = 225
    candidate[1]["host"]["study"]["frames"][1]["units"][0][3] += 0.01
    result = pressure.comparison(baseline, candidate, 12)
    assert result["mining"]["guest"]["minerals"]["collected"] == [200, 225]
    assert result["mining"]["host"]["minerals"]["collected"] == [None, None]
    assert result["first_differences_through_launch"]["host"]["units"] == 4
    row = result["baseline"]
    assert row["depot_orders"][0]["tick"] == 4
    assert row["first_attack_on_host_start"]["tick"] == 4
    assert row["first_wave_seen"] == 8
    assert row["first_wave_alive"] == 0
    assert [c["tick"] for c in row["accepted_guard_orders"]] == [8]
    assert [c["code"] for c in row["rejected_guard_orders"]] == [6]
    deaths = row["casualties"]["guest"]
    assert deaths["enemy_credited_worker_deaths"] == 1
    assert deaths["enemy_credited_deaths"][0]["loop"] == 12


def test_saved_only_never_launches(tmp_path, monkeypatch):
    def fail(*args, **kwargs):
        pytest.fail("unexpected live launch")

    monkeypatch.setattr(pressure.native_duel, "run_duel", fail)
    monkeypatch.setattr(pressure, "sha256", lambda path: "hash")
    args = Namespace(
        opponent=None,
        baseline=None,
        candidate=None,
        out=tmp_path,
        attempts=1,
        saved_only=True,
    )
    assert pressure.compare(args, None)[1:] == ([], None)


def test_rejects_wrong_replay_hash_before_parsing(tmp_path, monkeypatch):
    monkeypatch.setattr(pressure.native_duel, "validate", lambda *args, **kwargs: None)
    _, report, _, _ = receipt()
    replay = tmp_path / "attempt.SC2Replay"
    replay.write_bytes(b"changed")
    report.update(
        seed=1, map_sha256="map", binary_sha256="opponent", replay_sha256="old"
    )
    with pytest.raises(ValueError, match="hashes or seed"):
        pressure.read_attempt(
            report,
            replay,
            {"map": "map", "opponent": "opponent", "defender": "defender"},
            1,
            "Protoss",
            12,
        )
