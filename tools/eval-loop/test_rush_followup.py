import hashlib
import json

import pytest
import rush_followup as followup


def receipt(folder, name, end, *, seed=41):
    folder.mkdir(exist_ok=True)
    replay = folder / (name + ".SC2Replay")
    replay.write_bytes(name.encode())
    sample = {"units": [], "commands": [], "digest": "same"}
    frames = [{**sample, "tick": tick} for tick in range(0, end + 1, 4)]
    frames[1]["units"] = [[8, False, 86, 60.5, 60.5, 1000, 0, None]]
    wave = (1 << 32) + 5
    reinforcer = (1 << 32) + 6
    worker = (1 << 32) + 7
    order = {"ability": 23, "code": 1, "point": [10.5, 10.5], "source": 2}
    frames[672].update(
        units=[[wave, False, 105, 60, 60, 35, 0, None]],
        commands=[{**order, "tags": [wave]}],
    )
    frames[673].update(
        units=[
            [reinforcer, False, 110, 35, 10.5, 100, 0, 17],
            [worker, False, 104, 35, 10.5, 40, 0, None],
        ],
        commands=[{**order, "tags": [reinforcer, worker]}],
    )
    frames[674]["units"] = [
        [reinforcer, False, 110, 22, 10.5, 100, 0, None],
        [worker, False, 104, 22, 10.5, 40, 0, None],
        [wave, False, 105, 22, 10.5, 20, 0, None],
    ]
    row = {
        "map": "Fixture.SC2Map",
        "map_sha256": "fixture",
        "seed": seed,
        "player_id": 1,
        "race": "Zerg",
        "opponent": "Terran",
        "replay_sha256": hashlib.sha256(replay.read_bytes()).hexdigest(),
        "replay_path": str(replay),
        "end_tick": end,
        "loop_limit": end,
        "result": "Limit",
        "rush_goal": True,
        "stats": {"cheese_launch": None},
        "rush": {
            "goal": {"wave_units": 1},
            "exit": {
                "launched": {"tick": 2688, "live_units": 1, "ordered_units": 1},
            },
        },
        "study": {"start": 4, "frames": frames},
    }
    saved = folder / (name + ".json")
    saved.write_text(json.dumps(row))
    return saved


def replay_facts(path):
    def death(loop, side, kind, tag, killer):
        return {
            "loop": loop,
            "side": side,
            "kind": kind,
            "tag": tag,
            "killer_side": 3 - side,
            "killer_tag": killer,
        }

    return {
        "end": 2728 if path.stem == "trial" else 2712,
        "bases": {"1": ["Z", 60, 60], "2": ["T", 10, 10]},
        "build": 12,
        "map": "Fixture",
        "names": ["Z", "T"],
        "kills": [],
        "born": [[2556, 1, "Zergling", 60, 60, 2]],
        "buildings": [
            [100, 1, "SpawningPool", 58, 58, 200, None, 1],
            [300, 2, "Barracks", 11, 12, 1000, None, 1],
            [800, 2, "Barracks", 13, 14, 1500, None, 2],
        ],
        "unit_deaths": [
            death(2700, 2, "SCV", 99, 5),
            death(2701, 1, "Zergling", 5, None),
            death(2703, 2, "Broodling", 98, 5),
            death(2708, 1, "Drone", 7, 15),
            death(2709, 2, "Marine", 95, None),
            death(2710, 2, "SCV", 97, 6),
            death(2720, 2, "SCV", 96, 6),
        ],
    }


def test_scores_exact_wave_tags_followup_access_and_distinct_time_windows(
    tmp_path, monkeypatch
):
    folder = tmp_path / "Mothman-ZR-0"
    left = receipt(folder, "base", 2712)
    right = receipt(folder, "trial", 2728)
    monkeypatch.setattr(followup, "replay_evidence", replay_facts)
    result = followup.compare(left, right, cutoff=2704)
    assert result["matchup"] == "ZvT"
    assert result["profile"] == "Mothman-ZR"
    assert result["opponent_main"] == [10.5, 10.5]
    assert result["both_observed_through_loop"] == 2712
    assert result["opening"]["construction"]["loop_deltas"] == [0, 0]
    base, trial = result["baseline"], result["candidate"]
    assert base["launch"]["tags"] == [(1 << 32) + 5]
    assert base["reinforcements"]["first_order_loop"] == 2692
    assert base["reinforcements"]["ordered_by_type"] == {"Roach": 1}
    assert base["reinforcements"]["main_access"]["first_loop"] == 2696
    assert base["reinforcements"]["main_access"]["reached_by_type"] == {"Roach": 1}
    assert base["shared_trades"]["losses"]["first_wave"] == {
        "ours": {"by_type": {"Zergling": 1}, "workers": 0},
        "opponent": {"by_type": {"SCV": 1}, "workers": 1},
    }
    late = trial["later_shared_trades"]["losses"]
    assert late["other_after_launch"]["ours"]["workers"] == 1
    assert late["other_after_launch"]["opponent"]["workers"] == 1
    assert late["unknown_after_launch"]["opponent"]["by_type"] == {"Marine": 1}
    assert base["unmatched_tail_trades"] is None
    tail = trial["unmatched_tail_trades"]
    assert tail["from_loop_inclusive"] == 2713
    assert tail["losses"]["other_after_launch"]["opponent"]["workers"] == 1


@pytest.mark.parametrize("problem", ["hash", "seed", "layout", "spawn"])
def test_rejects_mismatched_capture_or_opening(tmp_path, monkeypatch, problem):
    left = receipt(tmp_path, "base", 2712)
    right = receipt(tmp_path, "trial", 2728, seed=42 if problem == "seed" else 41)
    if problem == "hash":
        right.with_suffix(".SC2Replay").write_bytes(b"wrong replay")

    def facts(path):
        game = replay_facts(path)
        if path.stem == "trial" and problem == "layout":
            game["buildings"][-1][3] += 1
        if path.stem == "trial" and problem == "spawn":
            game["bases"]["2"][1] += 1
        return game

    monkeypatch.setattr(followup, "replay_evidence", facts)
    with pytest.raises(
        ValueError,
        match={
            "hash": "replay hash",
            "seed": "seed",
            "layout": "construction",
            "spawn": "starting bases",
        }[problem],
    ):
        followup.compare(left, right)
