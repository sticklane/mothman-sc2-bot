import json

import pytest
from cleanup_drill import (
    CASES,
    DEPOT,
    ORBITALS,
    REVEAL,
    check_reveal,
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
    assert result["army_attacks_after_spawn"] == 2
    assert result["target_orders"]["orbital"][0]["tags"] == [1]
    assert result["target_orders"]["depot"][0]["tags"] == [2]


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
