from unittest import TestCase

from volley_timing import cycles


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
        for change in [
            hotkey(15, 1, 2),
            select(15),
            event("SCommandManagerResetEvent", 15),
        ]:
            self.assertFalse(
                list(
                    cycles(
                        t,
                        [select(2), point(9, True), point(12), change, point(18, True)],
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
