from argparse import Namespace
from copy import deepcopy

import pytest
import wall_pressure as pressure
from wave_review import wave_exchange, wave_routes, wave_targets


def test_depot_overlap_counts_new_marines_before_sight_and_foundation():
    def marine(tag, x, y, enemy=False):
        return [tag, enemy, 48, x, y, 45]

    guest = {
        "race": "Terran",
        "player_id": 2,
        "stats": {"wall": {"supply": [[20, 30], [24, 30]]}},
        "study": {
            "frames": [
                {"tick": 4, "units": [marine(1, 20, 30)]},
                {
                    "tick": 8,
                    "units": [
                        marine(1, 20, 30),
                        marine(2, 21.25, 30),
                        marine(3, 21.3, 31.3),
                        marine(4, 24, 30, enemy=True),
                    ],
                },
                {"tick": 12, "units": [marine(2, 20, 30), marine(3, 24, 30)]},
                {"tick": 16, "units": [marine(5, 20, 30)]},
            ]
        },
    }
    game = {"buildings": [[10, 2, "SupplyDepot", 20, 30, None, None]]}
    attempt = None, {"guest": guest}, game, {9}
    result = pressure.terran_depot_overlap(attempt, 20, 16)
    assert result["marine_radius_proxy"] == 0.375
    first, second = result["marine_site_overlaps"]
    assert (
        first["tag"],
        first["depot"],
        first["first_observed"],
        first["first_overlap"],
    ) == (
        2,
        (20, 30),
        8,
        8,
    )
    assert (first["observed_samples"], first["pre_foundation_samples"]) == (2, 1)
    assert (
        second["tag"],
        second["depot"],
        second["first_observed"],
        second["first_overlap"],
    ) == (
        3,
        (24, 30),
        8,
        12,
    )
    assert second["depot_foundation"] is None
    assert second["pre_foundation_samples"] == 1


def test_terran_approach_links_launch_tags_to_observed_wall_state():
    wall = {"supply": [[20, 31], [22, 31]], "production": [[25.5, 31.5]]}
    depots = [[11, False, 19, 20, 31, 400], [12, False, 19, 22, 31, 400]]
    barracks = [13, False, 21, 25.5, 31.5, 1000]
    guest = {
        "race": "Terran",
        "player_id": 2,
        "stats": {"wall": wall},
        "study": {
            "frames": [
                {"tick": 4, "units": [*depots, barracks]},
                {
                    "tick": 8,
                    "units": [depots[0], [12, False, 47, 22, 31, 400], barracks],
                },
                {"tick": 12, "units": [depots[0], barracks]},
            ],
        },
    }
    host = {
        "study": {
            "frames": [
                {
                    "tick": tick,
                    "units": [
                        [4, False, 105, x, 20.5, 35],
                        [5, False, 105, 25, 20.5, 35],
                    ],
                }
                for tick, x in ((4, 34), (8, 31), (12, 27), (16, 26))
            ]
        }
    }
    evidence = {"launch": {"tick": 4}, "starts": {"guest": {"home": [20.5, 20.5]}}}
    game = {
        "buildings": [
            [1, 2, "SupplyDepot", 20, 31, 4, None],
            [1, 2, "SupplyDepot", 22, 31, 4, 11],
            [1, 2, "Barracks", 25, 31, 4, None],
        ]
    }
    result = pressure.terran_approaches(
        (evidence, {"host": host, "guest": guest}, game, {4}), 12
    )
    assert all(list(entries) == [4] for entries in result.values())
    assert [result[key][4]["loop"] for key in ("14.5", "11.5", "8")] == [4, 8, 12]
    assert [result[key][4]["wall"]["status"] for key in ("14.5", "11.5", "8")] == [
        "raised_depots",
        "lowered_depot",
        "disrupted",
    ]
    assert result["8"][4]["wall"]["pieces"][1]["state"] == "disrupted"
    game["buildings"][1][-1] = None
    result = pressure.terran_approaches(
        (evidence, {"host": host, "guest": guest}, game, {4}), 12
    )
    assert result["8"][4]["wall"]["status"] == "unknown"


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
    host["study"]["frames"][2]["units"] = [[3, False, 105, 1, 2, 35]]
    guest["study"]["frames"][2]["commands"] = [action, {**action, "code": 6}]
    game = {
        "buildings": [[3, 1, "SpawningPool", 2, 2, 5, None, 15]],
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


def test_ladder_launch_must_agree_with_the_actual_ling_orders():
    evidence, report, game, tags = receipt()
    host = report["host"]
    host.update(rush_goal=True, rush={"exit": None})
    home = [8.5, 9.5]
    assert pressure.launch(host, game, home) == (None, set())
    host["rush"]["exit"] = {
        "launched": {"tick": 8, "live_units": 1, "ordered_units": 1}
    }
    assert pressure.launch(host, game, home) == (evidence["launch"], tags)
    host["rush"]["exit"]["launched"]["ordered_units"] = 2
    with pytest.raises(ValueError, match="accepted Ling attack"):
        pressure.launch(host, game, home)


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


def test_pressure_tracks_own_routes_and_each_mineral_line_under_player_vision():
    evidence, report, game, _ = receipt()
    report["host"]["player_id"] = 2
    report["guest"]["player_id"] = 1
    guest = report["guest"]
    _, opening, wave, cutoff = guest["study"]["frames"]
    ling = (1 << 32) + 3
    main = [2, False, 59, 40.5, 40.5, 100]
    natural = [5, False, 59, 57.5, 40.5, 80]
    away = [10, False, 73, 40, 39, 50]
    home = [11, False, 74, 57, 39, 80]
    worker = [12, False, 84, 42, 38, 20]
    enemy = [ling, True, 105, 60, 42, 35]
    opening["units"] = [main, away, home, worker, enemy]
    opening["enemy_cells"] = [[ling, 1]]
    attack = {
        "source": pressure.ARMY,
        "code": 1,
        "ability": 23,
        "queue": False,
        "point": [1.5, 2.5],
        "tags": [away[0], worker[0], ling],
    }
    opening["commands"] = [attack, {**attack, "code": 2, "tags": [home[0]]}]
    wave["units"] = [main, natural, away, home, worker, enemy]
    wave["commands"] = [{**attack, "tags": [home[0]]}]
    wave["enemy_cells"] = [[ling, 2]]
    cutoff["units"] = [main, away, home]
    evidence["starts"]["guest"]["home"] = main[3:5]
    game["minerals"] = [[43, 42], [45, 42], [60, 42], [61, 42]]
    game["buildings"] = [
        [0, 1, "Nexus", 40, 40, 0, None, 40],
        [5, 1, "Nexus", 57, 40, None, 9, 41],
        [0, 2, "Hatchery", 1, 2, 0, None, 42],
    ]
    death = {
        "loop": 12,
        "side": 1,
        "kind": "Probe",
        "tag": 12,
        "killer_side": 2,
        "killer_tag": 3,
        "point": [42, 38],
    }
    # Reusing an index with another recycle value must not match the first wave.
    game["worker_deaths"] = [death, {**death, "tag": 13, "killer_tag": 4}]
    guest["score"] = {"player_id": 2, "collected_minerals": 200}
    report["host"]["score"] = {"player_id": 2, "collected_minerals": 175}
    row = pressure.outcome((evidence, report, game, {ling}), 12)
    study = row["pressure"]
    assert study["first_enemy_sight"] == study["first_wave_sight"] == 8
    assert [route["tag"] for route in study["routes_before_wave_sight"]] == [away[0]]
    main_line, expansion = study["mineral_lines_at_wave_sight"]
    assert main_line["local_defenders"][0]["ordered_toward_enemy_start"]
    assert [u["tag"] for u in expansion["local_defenders"]] == [home[0]]
    defender = study["economy"]["guest"]
    assert defender["workers_at_wave_sight"] == [worker[0]]
    assert defender["workers_at_cutoff"] == []
    assert defender["collected_minerals"] is None
    assert study["economy"]["host"]["collected_minerals"] == 175
    totals = pressure.attempt_totals(row)
    assert totals["main_defenders_at_wave_sight"] == 0
    assert totals["expansion_defenders_at_wave_sight"] == 1
    assert totals["defender_unfinished_halls_removed"] == 1
    assert totals["defender_worker_deaths_credited_to_wave"] == 1


def test_aggregate_excludes_groups_without_the_metric_in_both_arms():
    evidence = receipt()[0]
    attempts = [
        {
            **evidence,
            "arm": arm,
            "replay_sha256": arm + str(birth),
            "launch": {**evidence["launch"], "ling_births": [birth]},
            "totals": {"income": value},
        }
        for arm, birth, value in (
            ("baseline", 7, 10),
            ("candidate", 7, 15),
            ("baseline", 6, 100),
            ("candidate", 6, None),
        )
    ]
    summary = pressure.matched_results(attempts)["complete"]
    assert summary["matched_groups"] == 2
    assert summary["metric_coverage"]["income"] == {
        "groups": 1,
        "baseline": 1,
        "candidate": 1,
    }
    assert summary["baseline"]["income"] == 10
    assert summary["candidate"]["income"] == 15


def test_first_wave_exchange_tracks_only_credited_kills_and_losses_by_cutoff():
    game = {
        "unit_deaths": [
            {
                "loop": 10,
                "tag": 4,
                "killer_tag": 3,
                "kind": "Queen",
                "killer_kind": "Zergling",
            },
            {
                "loop": 11,
                "tag": 5,
                "killer_tag": 8,
                "kind": "Drone",
                "killer_kind": "Zergling",
            },
            {
                "loop": 12,
                "tag": 3,
                "killer_tag": None,
                "kind": "Zergling",
                "killer_kind": None,
            },
            {
                "loop": 13,
                "tag": 8,
                "killer_tag": 9,
                "kind": "Zergling",
                "killer_kind": "Drone",
            },
        ]
    }
    assert wave_exchange(game, {3, 9}, 12) == {
        "killed_by_type": {"Queen": 1},
        "lost_to_type": {"unknown": 1},
    }
    assert wave_exchange({}, {3, 9}, 12) is None


def test_wave_orders_distinguish_home_guarding_return_and_hall_arrival():
    evidence, report, game, _ = receipt()
    evidence["starts"]["guest"]["home"] = [60.5, 2.5]
    wave_tags = {3, 4, 5}
    main = [21, False, 59, 60.5, 2.5, 100]
    expansion = [22, False, 59, 44.5, 2.5, 20]
    scout = [201, True, 73, 4, 3, 20]
    stale = [202, True, 73, 5, 3, 20]
    attack = {
        "source": pressure.ARMY,
        "ability": 23,
        "code": 1,
        "queue": False,
        "target": scout[0],
        "tags": [3, 5, 99],
    }

    def frame(tick, points, commands=()):
        return {
            "tick": tick,
            "units": [[tag, False, 105, x, 2.5, 35] for tag, x in points]
            + [scout, stale],
            "enemy_cells": [[201, 2], [202, 1]],
            "commands": list(commands),
        }

    host = [
        frame(8, [(3, 2), (4, 2), (5, 2)], [attack]),
        frame(
            12,
            [(3, 40), (4, 23), (5, 4), (99, 40)],
            [
                {**attack, "code": 2, "tags": [4]},
                {**attack, "queue": True, "tags": [4]},
                {**attack, "target": stale[0], "tags": [4]},
                attack,
            ],
        ),
        frame(
            16,
            [(3, 13), (4, 23), (5, 4)],
            [
                {
                    **attack,
                    "ability": 16,
                    "target": None,
                    "point": [2, 3],
                    "tags": [4, 5],
                },
            ],
        ),
        frame(20, [(3, 4), (4, 4), (5, 4)]),
    ]
    report["host"]["study"]["frames"] = host
    report["guest"]["study"]["frames"] = [
        {"tick": f["tick"], "units": [main, expansion]} for f in host
    ]
    attempt = evidence, report, game, wave_tags
    routes = wave_routes(attempt, 20)
    first = routes["return_orders"][0]
    assert first["new_return_tags"] == [3]
    assert first["ordered_wave_tags_already_home"] == [5]
    assert first["wave_tags_at_defender_halls"] == [3]
    assert [u["tag"] for u in first["visible_defender_units"]] == [scout[0]]
    assert routes["return_ordered_tags"] == [3, 4]
    assert routes["return_scope"] == "partial"
    assert routes["first_arrival_loop"] == 12
    assert routes["arrivals"] == {3: {"loop": 12, "hall_tags": [expansion[0]]}}
    assert routes["observed_back_at_host_start"] == {3: 16, 4: 20}
    host[2]["units"][2][3] = 30
    assert wave_routes(attempt, 20)["return_scope"] == "whole"
    assert wave_routes(attempt, 12)["return_scope"] == "none"


def test_wave_targets_distinguish_foundation_focus_from_observed_worker_contact():
    evidence, report, game, _ = receipt()
    foundation = (1 << 32) | 21
    turret = [foundation, True, 66, 50, 2.5, 600]
    defender = [88, True, 73, 47, 2.5, 80]
    worker = [94, True, 84, 64, 2.5, 20]
    fogged = [95, True, 84, 44, 2.5, 20]
    attack = {"code": 1, "ability": 23, "tags": [3, 77], "target": foundation}

    def frame(tick, x, commands=(), hp=600):
        return {
            "tick": tick,
            "units": [
                [3, False, 105, x, 2.5, 35],
                [77, False, 105, 51, 2.5, 35],
                turret[:5] + [hp],
                defender,
                worker,
                fogged,
            ],
            "enemy_cells": [[foundation, 2], [88, 2], [94, 2], [95, 1]],
            "commands": list(commands),
        }

    report["host"]["study"]["frames"] = [
        frame(8, 10),
        frame(
            12,
            44,
            [
                {**attack, "target": 95},
                {**attack, "code": 2, "target": 94},
                attack,
            ],
        ),
        frame(16, 59, [{**attack, "target": 94}], hp=500),
        frame(20, 63, hp=490),
    ]
    report["guest"]["study"]["frames"] = [
        {"tick": f["tick"], "units": [[61, False, 59, 60.5, 2.5, 100]]}
        for f in report["host"]["study"]["frames"]
    ]
    game["minerals"] = [[65, 2.5]]
    game["foundations"] = {
        21: {"side": 2, "started": 9, "completed": 19, "removed": 21},
        22: {"side": 2, "started": 7, "completed": None, "removed": 12},
    }
    result = wave_targets((evidence, report, game, {3}), 20)
    (site,) = result["direct_building_targets"]
    first = result["first_direct_target_by_wave_tag"][3]
    assert (first["target_tag"], first["loop"], list(first["distance_to_target"])) == (
        foundation,
        12,
        [3],
    )
    assert site["unfinished_at_first_order"]
    assert site["foundation"] == {"started": 9, "completed": 19, "removed": None}
    assert site["first_observed_durability_drop_after_order"] == 16
    assert [u["tag"] for u in site["visible_defenders_near_target"]] == [88]
    assert result["first_direct_worker_target"]["loop"] == 16
    assert result["first_direct_mineral_line_worker_target"]["hall_tag"] == 61
    assert result["first_mineral_line_worker_proximity"]["loop"] == 20
    assert result["first_worker_proximity"]["distance"] == 1


@pytest.mark.parametrize("vary_attacker", [True, False])
def test_pinned_binaries_follow_the_varied_side(tmp_path, monkeypatch, vary_attacker):
    hashes = {"a": "old", "b": "new", "o": "fixed", "m": "map"}
    monkeypatch.setattr(pressure, "sha256", hashes.__getitem__)
    loaded = []

    def read(report, replay, inputs, seed, race, cutoff, *, rush_goal):
        assert rush_goal
        loaded.append((inputs["opponent"], inputs["defender"]))
        return (
            {"launch": None, "native_end_loop": 100, "replay_end_loop": 100},
            report,
            None,
            set(),
        )

    monkeypatch.setattr(pressure, "read_attempt", read)
    monkeypatch.setattr(pressure, "pressure_evidence", lambda *args: {})
    for arm in ("baseline", "candidate"):
        (tmp_path / arm).mkdir()
        (tmp_path / arm / "attempt-01.json").write_text("{}")
    args = Namespace(
        opponent="o",
        baseline="a",
        candidate="b",
        out=tmp_path,
        attempts=1,
        saved_only=True,
        seed=1,
        race="Zerg",
        until=100,
        spawn=[1.0, 1.0],
        vary_attacker=vary_attacker,
        rush_goal=True,
    )
    pressure.compare(args, "m")
    assert loaded == (
        [("old", "fixed"), ("new", "fixed")]
        if vary_attacker
        else [("fixed", "old"), ("fixed", "new")]
    )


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
