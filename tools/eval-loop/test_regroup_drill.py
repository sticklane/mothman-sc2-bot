import pytest
from regroup_drill import ATTACK, MOVE, check_spawns, scenario, unfired_returns


def command(ability, point=None, *, tags=(1, 2), **overrides):
    return {
        "ability": ability,
        "point": point,
        "source": 2,
        "code": 1,
        "queue": False,
        "target": None,
        "tags": tags,
        **overrides,
    }


def sample(tick, x, *commands, cooldown=0, second_cooldown=0):
    return {
        "tick": tick,
        "units": [
            [1, False, 110, x, 0, 145, cooldown, None],
            [2, False, 74, x, 0, 80, second_cooldown, None],
        ],
        "commands": commands,
    }


def test_counts_same_tag_only_and_ignores_shots_from_other_fighters():
    frames = [
        sample(4, 6, command(MOVE, (13, 0))),
        sample(8, 12, command(ATTACK, (0, 0))),
        sample(12, 10, second_cooldown=8),
        sample(16, 6, command(MOVE, (13, 0))),
        sample(20, 13, command(ATTACK, (1, 0))),
        sample(24, 7, command(MOVE, (13, 0))),
    ]
    assert [
        (r["tag"], r["withdraw"], r["attack"], r["withdraw_again"])
        for r in unfired_returns(frames, (0, 0))
    ] == [
        (1, 4, 8, 16),
        (1, 16, 20, 24),
        (2, 16, 20, 24),
    ]


@pytest.mark.parametrize(
    "point_attack",
    [
        command(ATTACK, (0, 0), code=2),
        command(ATTACK, (0, 0), queue=True),
        command(ATTACK, (0, 0), source=1),
        command(ATTACK, (14, 0)),
        command(ATTACK, target=99),
    ],
)
def test_only_accepted_army_point_attack_toward_front_qualifies(point_attack):
    frames = [
        sample(4, 6, command(MOVE, (13, 0))),
        sample(8, 12, point_attack),
        sample(12, 6, command(MOVE, (13, 0))),
    ]
    assert list(unfired_returns(frames, (0, 0))) == []


def test_direct_attack_death_and_observation_gaps_clear_pending_returns():
    start = [
        sample(4, 6, command(MOVE, (13, 0))),
        sample(8, 12, command(ATTACK, (0, 0))),
    ]
    interruption = sample(12, 9, command(ATTACK, target=99, tags=(1,)))
    interruption["units"][1][5] = 0
    finish = sample(16, 6, command(MOVE, (13, 0)))
    assert list(unfired_returns([*start, interruption, finish], (0, 0))) == []
    assert list(unfired_returns([*start, finish], (0, 0))) == []


def test_requires_observed_departure_without_timing_cutoff():
    retreat = sample(4, 6, command(MOVE, (13, 0)))
    attack = command(ATTACK, (0, 0))
    exit_again = command(MOVE, (13, 0))
    assert (
        list(
            unfired_returns(
                [retreat, sample(8, 6, attack), sample(12, 6, exit_again)], (0, 0)
            )
        )
        == []
    )
    frames = [retreat, *(sample(tick, 12) for tick in range(8, 2000, 4))]
    frames.extend([sample(2000, 12, attack), sample(2004, 6, exit_again)])
    assert len(list(unfired_returns(frames, (0, 0)))) == 2


def test_spawn_validation_accepts_next_observation_and_rejects_changed_roster():
    spec = {
        "front": [
            {"tick": 8, "kind": 86, "count": 1},
            {"tick": 12, "kind": 105, "count": 1},
        ]
    }
    game = {
        "born": [[14, 2, "Zergling", 10, 11]],
        "buildings": [[0, 2, "Hatchery", 1, 1], [10, 2, "Hatchery", 10, 10]],
    }
    rows, energy = check_spawns(spec, game, 1, {})
    assert rows == [(10, "Hatchery", 10, 10), (14, "Zergling", 10, 11)]
    assert energy == 0
    game["born"].append([14, 2, "Marine", 1, 1])
    with pytest.raises(ValueError, match="front spawns differ"):
        check_spawns(spec, game, 1, {})


@pytest.mark.parametrize(
    ("front", "kind", "count"),
    [("spine", 98, 2), ("battery", 1910, 2), ("cannon", 66, 6)],
)
def test_open_removes_fortifications_but_preserves_other_spawns(front, kind, count):
    post = scenario("post", front)
    assert sum(wave["count"] for wave in post["front"] if wave["kind"] == kind) == count
    assert scenario("open", front)["front"] == [
        wave for wave in post["front"] if wave["kind"] != kind
    ]


def test_return_order_can_point_beyond_defended_natural():
    frames = [
        sample(4, 62, command(MOVE, (72, 83))),
        sample(8, 63, command(ATTACK, (42, 40))),
        sample(12, 61, command(MOVE, (72, 83))),
    ]
    for frame, y in zip(frames, (79, 81, 79), strict=True):
        for unit in frame["units"]:
            unit[4] = y
    assert len(list(unfired_returns(frames, (40.5, 69.5)))) == 2


@pytest.mark.parametrize(
    ("interruption", "expected"),
    [
        (command(MOVE, (13, 0), source=3), 0),
        (command(MOVE, (13, 0), queue=True), 0),
        (command(MOVE, (13, 0), source=3, code=2), 2),
    ],
)
def test_only_accepted_interruptions_clear_pending_returns(interruption, expected):
    frames = [
        sample(4, 6, command(MOVE, (13, 0))),
        sample(8, 12, command(ATTACK, (0, 0))),
        sample(12, 10, interruption),
        sample(16, 6, command(MOVE, (13, 0))),
    ]
    assert len(list(unfired_returns(frames, (0, 0)))) == expected
