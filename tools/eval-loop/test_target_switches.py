import pytest
from target_switches import squad_focus, summarize


def unit(tag, *, enemy=False, target=None, hp=45, cooldown=0):
    return [tag, enemy, 73 if enemy else 48, 0, 0, hp, cooldown, target]


def attack(target, *, tags=(10,), code=1, queue=False):
    return {
        "action": f"UnitCommand {{ queue: {str(queue).lower()} }}",
        "ability": 23,
        "target": target,
        "tags": tags,
        "code": code,
    }


def frame(tick, target, *, commands=(), cooldown=0, first_hp=80, second_hp=90):
    units = []
    if target is not None:
        units.append(unit(10, target=target, cooldown=cooldown))
    if first_hp is not None:
        units.append(unit(20, enemy=True, hp=first_hp))
    if second_hp is not None:
        units.append(unit(30, enemy=True, hp=second_hp))
    return {"tick": tick, "units": units, "commands": commands}


def study(*frames):
    return summarize({"frames": frames}, frames[0]["tick"], frames[-1]["tick"])


def test_confirms_two_commands_and_keeps_cooldown_separate_from_enemy_hp():
    result = study(
        frame(4, 20, commands=[attack(30)], cooldown=3),
        frame(8, 30, commands=[attack(20)], cooldown=11, second_hp=83),
        frame(12, 20, cooldown=7, second_hp=83),
    )
    assert [event["cooldown_at_command"] for event in result["switches"]] == [3, 11]
    assert result["reversals"] == [
        {
            "actor": 10,
            "targets": [20, 30, 20],
            "command_loops": [4, 8],
            "confirmed_loop": 12,
        }
    ]
    (interval,) = result["intervals"]
    assert interval["loops"] == [4, 8]
    assert [proxy["actor"] for proxy in interval["shot_proxies"]] == [10]
    assert interval["enemy_changes"] == [
        {
            "target": 30,
            "hp_with_shields_before": 90,
            "hp_with_shields_after": 83,
            "hp_with_shields_delta": -7,
        }
    ]


def test_counts_reloads_above_decay_even_below_previous_cooldown():
    result = study(
        frame(4, 20, commands=[attack(30)], cooldown=7),
        frame(8, 30, cooldown=5),
    )
    assert result["intervals"][0]["shot_proxies"][0]["cooldown_after"] == 5


def test_actor_disappearance_does_not_confirm_return_or_kill():
    result = study(
        frame(4, 20, commands=[attack(30)]),
        frame(8, 30, commands=[attack(20)]),
        frame(12, None, first_hp=None),
    )
    assert len(result["switches"]) == 1
    assert result["reversals"] == []
    assert result["unconfirmed_switches"][0]["reason"] == "actor_missing_or_changed"
    assert result["actors"] == [
        {"tag": 10, "first_seen": 4, "last_seen": 8, "seen_at_end": False}
    ]
    loss = result["intervals"][0]["enemy_changes"][0]
    assert loss["hp_with_shields_after"] is None
    assert loss["hp_with_shields_delta"] is None


def test_gap_does_not_join_reversals_or_infer_damage():
    result = study(
        frame(4, 20, commands=[attack(30)]),
        frame(8, 30),
        frame(16, 30, commands=[attack(20)], first_hp=70),
        frame(20, 20, first_hp=70),
    )
    assert result["discontinuities"] == [[8, 16]]
    assert len(result["switches"]) == 2
    assert result["reversals"] == []
    assert result["intervals"] == []


def test_queued_rejected_and_superseded_orders_do_not_count_as_switches():
    point_order = dict(attack(None), ability=16)
    result = study(
        frame(4, 20, commands=[attack(30), point_order]),
        frame(8, 20, commands=[attack(30, queue=True), attack(30, code=2)]),
        frame(12, 30),
    )
    assert result["switches"] == []
    assert result["unconfirmed_switches"] == []


def test_fog_breaks_reversal_chain():
    result = study(
        frame(4, 20, commands=[attack(30)]),
        frame(8, 30),
        frame(12, 30, first_hp=None),
        frame(16, 30, commands=[attack(20)]),
        frame(20, 20),
    )
    assert len(result["switches"]) == 2
    assert result["reversals"] == []
    assert [
        row["enemy_changes"][0]["hp_with_shields_delta"] for row in result["intervals"]
    ] == [None, None]


def test_rejects_missing_endpoints():
    with pytest.raises(ValueError, match="endpoints"):
        summarize({"frames": [frame(4, 20)]}, 4, 8)


def test_explicit_cohort_measures_stable_target_and_absent_actor():
    result = summarize(
        {
            "frames": [
                frame(4, 20, first_hp=80),
                frame(8, 20, first_hp=73, cooldown=10),
            ]
        },
        4,
        8,
        actor_tags=[10, 11],
        enemy_tags=[20],
    )
    assert result["switches"] == []
    assert result["actors"][1]["last_seen"] is None
    assert result["intervals"][0]["shot_proxies"][0]["actor"] == 10
    assert result["intervals"][0]["enemy_changes"][0]["hp_with_shields_delta"] == -7


def test_explicit_actors_filter_switches_and_reversals():
    result = summarize(
        {
            "frames": [
                frame(4, 20, commands=[attack(30)]),
                frame(8, 30, commands=[attack(20)]),
                frame(12, 20),
            ]
        },
        4,
        12,
        actor_tags=[11],
    )
    assert not result["switches"]
    assert not result["reversals"]
    assert not result["enemy_tags"]


def test_separate_squads_and_confirm_reversal_against_tags_before_grouping():
    frames = [
        frame(4, 20, commands=[attack(30, tags=(10, 11))]),
        frame(8, 30, commands=[attack(20, tags=(10, 11))]),
        frame(12, 20),
    ]
    for sample in frames:
        sample["units"][-1][2] = 86
        sample["units"].append(unit(11, target=sample["units"][0][-1]))
    report = squad_focus({"frames": frames}, 4, 12, {10})
    assert report["switches"] == 2
    assert report["reversals"] == 1
    assert report["targets"] == [
        {"from_kind": 73, "to_kind": 86, "switches": 1, "returns": 1},
        {"from_kind": 86, "to_kind": 73, "switches": 1, "returns": 0},
    ]
    frames[1]["commands"][0]["queue"] = True
    report = squad_focus({"frames": frames}, 4, 12, {10, 11})
    assert report["reversals"] == 0
    assert report["switches"] == 2
    frames[2]["units"].pop(2)
    frames[1]["commands"][0]["queue"] = False
    report = squad_focus({"frames": frames}, 4, 12, {11})
    assert report["unconfirmed"] == 1
    assert report["reversals"] == 0
