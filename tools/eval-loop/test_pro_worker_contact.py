from collections import Counter

from pro_worker_contact import OUTCOME, RESPONSE, report_response, study


def record(side, kind, xy=(0, 0)):
    return [side, 0, kind, *xy, None, []]


UNITS = {
    10: record(1, "Probe"),
    20: record(2, "SCV"),
    21: record(2, "SCV"),
    22: record(2, "SCV"),
    23: record(2, "Marine"),
    30: record(1, "Nexus", (30, 30)),
    31: record(2, "CommandCenter"),
}
MINERALS = {40: (31, 29), 41: (1, 2)}
GAME_END = 1100 + OUTCOME
INITIAL = (1000, 1, (10,), "target", 20, (1, 2))


def response(*followups, prefix=(), end=GAME_END):
    return report_response(
        [*prefix, INITIAL, *followups], UNITS, MINERALS, end, len(prefix), 10
    )


def test_counts_unique_workers_and_first_command_in_replay_order():
    result = response(
        (1000, 2, (21,), "target", 10, (1, 2)),
        (1008, 2, (21, 22, 23), "target", 10, (1, 2)),
        (1000 + RESPONSE + 1, 2, (20,), "target", 10, (1, 2)),
        prefix=((1000, 2, (20,), "target", 10, (1, 2)),),
    )
    assert result["response"] == "counter_order"
    assert result["worker_tags"] == [21, 22]
    assert result["worker_counter_loop"] == 0
    assert result["worker_counter_orders"] == [[0, [21]], [8, [21, 22]]]
    assert result["nonworker_counter_loop"] == 8
    assert result["victim_countered"] is False


def test_unknown_counter_is_distinct_from_silence_or_truncation():
    unknown = response((1010, 2, (), "target", 10, (1, 2)))
    assert unknown["response"] == "unresolved_counter_selection"
    assert unknown["unknown_counter_orders"] == 1
    assert response()["response"] == "no_observed_direct_counter_order"
    assert response(end=1010)["response"] == "truncated"


def test_victim_redirect_and_unknown_nearby_selection():
    event = (1007, 2, (20,), "move", None, (4, 2))
    result = response(event)
    assert result["response"] == "victim_redirect_order"
    assert result["victim_redirect_orders"] == [[7, "move"]]
    unknown = response((1007, 2, (), "attack", None, (1, 3)))
    assert unknown["response"] == "unresolved_nearby_selection"
    assert unknown["unknown_nearby_orders"] == 1


def test_local_point_attack_and_later_mining_order_are_separate_evidence():
    nearby = (1005, 2, (21, 22), "attack", None, (1, 3))
    attack = (1010, 2, (21,), "target", 10, (1, 2))
    mine = (1001 + RESPONSE, 2, (21, 22), "mineral", 41, (1, 2))
    result = response(nearby, attack, mine)
    assert result["worker_attack_move_orders"] == [[5, [21, 22]]]
    assert result["worker_tags"] == [21]
    assert result["worker_local_mineral_return_orders"] == [(21, 1 + RESPONSE)]
    assert response(nearby)["response"] == "worker_attack_move_order_nearby"


def test_only_first_eligible_order_and_separate_tracker_kill_credit():
    prior = (990, 2, (20,), "mineral", 41, (1, 2))
    repeat = (1010, 1, (10,), "target", 20, (1, 2))
    data = {
        "units": UNITS,
        "events": [
            (1020, "kill", 1, 10, 20, 1, 2, None),
            (1030, "kill", 2, 21, 10, 1, 2, None),
            (1040, "kill", 1, 30, 22, 1, 2, None),
            (1001 + OUTCOME, "kill", 1, 10, 21, 1, 2, None),
        ],
    }
    rows, counts = study(data, [prior, INITIAL, repeat], MINERALS, GAME_END)
    assert counts == Counter(early_worker_target_orders=2, repeat_defender_order=1)
    assert len(rows) == 1
    assert rows[0]["victim_mining_order"]
    assert rows[0]["tracker_kills"] == [[20, 10, 20], [30, 21, 10]]


def test_nearby_order_to_another_attacker_excludes_single_worker_contact():
    support = (1005, 1, (30,), "attack", None, (1, 3))
    rows, counts = study(
        {"units": UNITS, "events": []}, [INITIAL, support], MINERALS, GAME_END
    )
    assert not rows
    assert counts["other_ordered_attacker_nearby"] == 1
