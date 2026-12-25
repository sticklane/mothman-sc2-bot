from unittest import TestCase

from choice_contacts import decode
from volley_timing import change, cleared, cycles


def tag(index, recycle):
    return (index << 18) | recycle


def event(kind, t, **fields):
    return {
        "_event": "NNet.Game." + kind,
        "_userid": {"m_userId": 7},
        "_gameloop": t,
        **fields,
    }


def tracking(actor, owner=2):
    return [
        event("SPlayerSetupEvent", 0, m_playerId=1, m_userId=7),
        event("SPlayerSetupEvent", 0, m_playerId=2, m_userId=12),
        event(
            "SUnitBornEvent",
            0,
            m_unitTagIndex=1,
            m_unitTagRecycle=3,
            m_controlPlayerId=1,
            m_unitTypeName=actor,
        ),
        event(
            "SUnitBornEvent",
            0,
            m_unitTagIndex=2,
            m_unitTagRecycle=2,
            m_controlPlayerId=owner,
            m_unitTypeName="Zealot",
        ),
        event(
            "SUnitDiedEvent",
            21,
            m_unitTagIndex=2,
            m_unitTagRecycle=2,
            m_killerPlayerId=1,
            m_killerUnitTagIndex=1,
            m_killerUnitTagRecycle=3,
        ),
    ]


def hotkey(t, index, op):
    return event(
        "SControlGroupUpdateEvent",
        t,
        m_controlGroupIndex=index,
        m_controlGroupUpdate=op,
        m_mask={"None": None},
    )


def select(t, recycle=3):
    return event(
        "SSelectionDeltaEvent",
        t,
        m_controlGroupId=10,
        m_delta={
            "m_addUnitTags": [tag(1, recycle)],
            "m_removeMask": {"ZeroIndices": []},
        },
    )


def point(t, attack=False):
    return event(
        "SCmdEvent",
        t,
        m_abil={"m_abilLink": 46, "m_abilCmdIndex": 0} if attack else None,
        m_data={"TargetPoint": {"x": 2, "y": 1}},
    )


class VolleyTest(TestCase):
    def test_movement_burst_counts_once_across_races(self):
        events = [
            select(4),
            point(6, True),
            point(7, True),
            point(12),
            event("SCmdUpdateTargetPointEvent", 14, m_target={"x": 3, "y": 2}),
            point(18, True),
            point(24),
            point(31, True),
        ]
        for unit in ("Hydralisk", "Stalker", "Marauder"):
            a, b = cycles(tracking(unit), events, tag, 93333)
            self.assertEqual(
                (a["attack"], a["move"], a["next"], a["types"]), (7, 12, 18, [unit])
            )
            self.assertFalse(a["repeat"])
            self.assertTrue(b["repeat"])

    def test_unknown_selection_switch_and_actor_loss(self):
        t = tracking("Roach")
        for selection_event in [
            hotkey(15, 1, 2),
            select(15),
            event("SCommandManagerResetEvent", 15),
        ]:
            self.assertFalse(
                list(
                    cycles(
                        t,
                        [
                            select(2),
                            point(9, True),
                            point(12),
                            selection_event,
                            point(18, True),
                        ],
                        tag,
                        93333,
                    )
                )
            )
        orders = [select(2), point(9, True), point(12), point(18, True)]
        t.insert(4, event("SUnitDiedEvent", 16, m_unitTagIndex=1, m_unitTagRecycle=3))
        self.assertFalse(list(cycles(t, orders, tag, 93333)))

    def test_no_aliasing_recycled_tags_or_friendly_fire(self):
        for recycle, owner in [(1, 2), (3, 0), (3, 1)]:
            events = [select(1, recycle), point(9, True), point(12), point(18, True)]
            self.assertFalse(
                list(cycles(tracking("Stalker", owner), events, tag, 93333))
            )

    def test_recall_and_steal(self):
        orders = [point(9, True), point(12), point(18, True)]
        t = tracking("VikingFighter")
        before = [select(1), hotkey(2, 2, 0), hotkey(3, 2, 2)]
        self.assertEqual(len(list(cycles(t, before + orders, tag, 93333))), 1)
        self.assertFalse(
            list(
                cycles(
                    t, before + [hotkey(4, 3, 4), hotkey(5, 2, 2)] + orders, tag, 93333
                )
            )
        )


class PortraitMasks(TestCase):
    def test_partial_masks_use_full_tags_not_addition_order(self):
        a, b, c = tag(5, 1), tag(3, 1), tag(7, 1)
        self.assertEqual(cleared({a, b, c}, {"Mask": [1, 1]}), {a, c})
        self.assertEqual(cleared({a, b, c}, {"OneIndices": [1]}), {b, c})
        self.assertEqual(cleared({a, b, c}, {"ZeroIndices": [1]}), {a})
        self.assertIsNone(cleared(None, {"OneIndices": []}))
        self.assertEqual(cleared(None, {"ZeroIndices": []}), set())
        for invalid in [
            {"OneIndices": [3]},
            {"ZeroIndices": [1, 1]},
            {"Mask": [3, 8]},
            {"Mask": [4, 1]},
            {"Mask": [True]},
        ]:
            self.assertIsNone(cleared({a, b, c}, invalid))

    def test_short_final_byte_and_cross_word_alignment(self):
        members = set(range(12))
        self.assertEqual(cleared(members, {"Mask": [11, 0x405]}), members - {7, 8, 10})
        # A 56-tag recall from the 0002746338 replay at loop 23292.
        # Independent tracker deaths match all eight removed tags.
        groups = [set() for _ in range(11)]
        groups[1] = set(range(56))
        bits = 9077568066306440
        change(groups, hotkey(23292, 1, 2) | {"m_mask": {"Mask": [56, bits]}})
        self.assertEqual(groups[10], groups[1] - {5, 14, 28, 34, 40, 46, 51, 55})
        self.assertEqual(len(groups[1]), 56)
        self.assertEqual(
            cleared(groups[1], {"Mask": [56, bits]}),
            groups[1] - {5, 14, 34, 38, 40, 46, 51, 55},
        )

    def test_recorded_steal_applies_explicit_edit_once(self):
        def delta(tick, tags, mask):
            return event(
                "SSelectionDeltaEvent",
                tick,
                m_controlGroupId=10,
                m_delta={"m_removeMask": mask, "m_addUnitTags": tags},
            )

        cmds = [
            delta(1, [3, 1, 2], {"ZeroIndices": []}),
            hotkey(2, 1, 0),
            delta(3, [1], {"ZeroIndices": []}),
            hotkey(4, 2, 4),
            hotkey(4, 1, 2),
            delta(4, [], {"OneIndices": [0]}),
            hotkey(4, 1, 0),
            hotkey(4, 3, 3),
            hotkey(5, 1, 2),
            point(6, True),
        ]
        self.assertEqual(set(decode(tracking("Stalker"), cmds, 93333)[0][2]), {2, 3})
