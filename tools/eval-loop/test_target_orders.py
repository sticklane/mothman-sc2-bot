import unittest

from target_orders import Order, unit_orders


def event(kind, tick, user=0, **fields):
    return dict(_event="NNet.Game." + kind, _gameloop=tick,
                _userid={"m_userId": user}, **fields)


def select(tick, tags, mask=None):
    return event("SSelectionDeltaEvent", tick, m_controlGroupId=10,
                 m_delta={"m_removeMask": mask or {"ZeroIndices": []}, "m_addUnitTags": tags})


def update(tick, tag):
    return event("SCmdUpdateTargetUnitEvent", tick, m_target={"m_tag": tag})


class TargetOrderTest(unittest.TestCase):
    def test_compressed_targets_follow_new_selection_and_same_player_ability(self):
        events = [
            select(77, [1, 2, 3]),
            event("SCmdEvent", 77, m_abil={"m_abilLink": 45}, m_data={"TargetPoint": {}}),
            event("SCmdEvent", 80, user=1, m_abil=None, m_data={"TargetUnit": {"m_tag": 4}}),
            select(137, [1, 3]), update(137, 215),
            select(209, [2]), update(209, 224),
            select(213, [1, 2]), update(213, 215),
            event("SCmdEvent", 213, m_abil=None, m_data={"TargetUnit": {"m_tag": 230}}),
        ]
        self.assertEqual(list(unit_orders(events, 0)), [
            Order(137, 45, (1, 3), 215, True),
            Order(209, 45, (2,), 224, True),
            Order(213, 45, (1, 2), 215, True),
            Order(213, None, (1, 2), 230, False),
        ])

    def test_reuse_selection_until_partial_change_or_recall(self):
        events = [select(1, [1]), update(2, 10),
                  select(3, [1], {"OneIndices": [0]}), update(3, 11),
                  select(4, [1]), event("SControlGroupUpdateEvent", 4), update(4, 12)]
        self.assertEqual([r.units for r in unit_orders(events, 0)], [(1,), (), ()])
