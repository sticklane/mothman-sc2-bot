import json

import cleanup_drill
import pytest
from cleanup_drill import (
    CASES,
    DEPOT,
    ORBITALS,
    REVEAL,
    check_reveal,
    enemy_orbital_deaths,
    enemy_orbital_kills,
    scenario,
    score_orders,
)


def test_cases_only_change_the_airborne_objective():
    ground = scenario("absent")
    for case in (*ORBITALS, "absent"):
        spec = scenario(case)
        assert json.loads(json.dumps(spec)) == spec
        assert [wave for wave in spec["front"] if wave["kind"] != 134] == ground[
            "front"
        ]
        assert sum(wave["count"] for wave in spec["front"] if wave["ally"]) == 8
        airborne = [wave for wave in spec["front"] if wave["kind"] == 134]
        if case == "absent":
            assert not airborne
        else:
            (wave,) = airborne
            assert not wave["ally"]
            point = (wave["dx"] + spec["home"][0], wave["dy"] + spec["home"][1])
            assert point == ORBITALS[case]


def test_counts_only_accepted_army_attacks_after_reveal():
    direct = {
        "source": 2,
        "ability": 23,
        "code": 1,
        "queue": False,
        "tags": [1],
        "target": 3,
    }
    point = {**direct, "point": DEPOT, "target": None, "tags": [2]}
    frame = {
        "tick": REVEAL + 4,
        "units": [[3, True, 134, *ORBITALS["unreachable"], 1500]],
        "commands": [
            direct,
            point,
            {**point, "queue": True},
            {**point, "source": 3},
            {**point, "code": 0},
            {**point, "ability": 16},
        ],
    }
    frames = [{}] * (REVEAL // 4) + [frame]
    result = score_orders(frames, "unreachable")
    assert result["first_seen"] == {"orbital": REVEAL + 4}
    assert result["first_direct_attack"] == {"orbital": REVEAL + 4}
    assert result["army_attacks_after_spawn"] == 2
    assert result["target_orders"]["orbital"][0]["tags"] == [1]
    assert result["target_orders"]["depot"][0]["tags"] == [2]


@pytest.mark.parametrize(
    ("race", "kind", "ability", "name"),
    [
        ("Terran", 48, 624, "VikingFighter"),
        ("Protoss", 74, 950, "VoidRay"),
        ("Zerg", 110, 1353, "Corruptor"),
    ],
)
def test_race_forces_and_production(race, kind, ability, name):
    reference = scenario("reachable")
    spec = scenario("reachable", race)
    assert spec["front"] == [
        {**wave, "kind": kind} if wave["ally"] else wave for wave in reference["front"]
    ]
    train = {"source": 1, "ability": ability, "code": 1, "tags": [1]}
    frames = [
        {"tick": REVEAL - 4, "units": [], "commands": [train]},
        {
            "tick": REVEAL + 4,
            "units": [[7, True, 134, *ORBITALS["reachable"], 1494]],
            "commands": [
                train,
                {**train, "ability": 1344},
                {**train, "code": 0},
            ],
        },
    ]
    result = score_orders(frames, "reachable", race)
    assert result["fighter_production_orders"] == [
        {"tick": REVEAL + 4, "unit": name, "ability": ability, "tags": [1]}
    ]
    assert result["first_observed_orbital_damage"] == REVEAL + 4


def test_replay_orbital_death_does_not_need_structure_flag():
    airborne = [3800, 2, "OrbitalCommandFlying", 10, 20, "Stalker", False]
    assert enemy_orbital_kills(
        [
            airborne,
            [3801, 2, "OrbitalCommand", 10, 20, "Stalker", True],
            [3802, 1, "OrbitalCommandFlying", 10, 20, "Corruptor", False],
        ],
        side=1,
    ) == [airborne]


def test_replay_lists_self_removal_separately_from_an_enemy_kill():
    def born(index, name):
        return {
            "_event": "tracker.SUnitBornEvent",
            "_gameloop": 2402,
            "m_unitTagIndex": index,
            "m_unitTagRecycle": 1,
            "m_controlPlayerId": 2,
            "m_unitTypeName": name,
        }

    def died(index):
        return {
            "_event": "tracker.SUnitDiedEvent",
            "_gameloop": 10810,
            "m_unitTagIndex": index,
            "m_unitTagRecycle": 1,
            "m_killerPlayerId": 2,
            "m_killerUnitTagIndex": index,
            "m_killerUnitTagRecycle": 1,
            "m_x": 121,
            "m_y": 153,
        }

    events = [
        born(261, b"OrbitalCommandFlying"),
        born(262, b"OrbitalCommand"),
        died(261),
        died(262),
    ]
    assert enemy_orbital_deaths(events, side=1) == [
        {"tick": 10810, "point": [121, 153], "killer_player": 2}
    ]


@pytest.mark.parametrize(
    ("options", "race"), [([], "Terran"), (["--race", "Zerg"], "Zerg")]
)
def test_cli_passes_race_support_and_extended_limits(monkeypatch, options, race):
    def runner(description, build, score, **settings):
        assert settings["race"] == race
        assert settings["host_support"] == (race == "Terran")
        assert settings["limits"] == (6048, 8064, 12096, 16128, 20160)
        assert settings["argv"] == ["--limit", "20160"]
        assert build("reachable") == scenario("reachable", race)
        assert score.keywords["race"] == race

    monkeypatch.setattr(cleanup_drill, "run_cases", runner)
    cleanup_drill.main([*options, "--limit", "20160"])


@pytest.mark.parametrize("case", CASES)
def test_requires_each_revealed_spawn_on_the_right_side_near_its_position(case):
    spec = scenario(case)
    units = []
    for wave in spec["front"]:
        for _ in range(wave["count"]):
            units.append(
                [
                    len(units) + 1,
                    not wave["ally"],
                    wave["kind"],
                    spec["home"][0] + wave["dx"],
                    spec["home"][1] + wave["dy"],
                    45,
                ]
            )
    frames = [{"tick": REVEAL + 4, "units": units}]
    check_reveal(frames, spec)
    units[2][3] += 15
    with pytest.raises(ValueError, match="displaced"):
        check_reveal(frames, spec)
