import unittest

from drill_context import evidence, state_at
from replay_context import COMMAND, commands


class ProContextTest(unittest.TestCase):
    def test_explicit_selection_and_reset(self):
        def event(name, t, **fields):
            return {
                "_event": name,
                "_gameloop": t,
                "_userid": {"m_userId": 3},
                **fields,
            }

        select = event(
            "NNet.Game.SSelectionDeltaEvent",
            5,
            m_controlGroupId=10,
            m_delta={"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [42]},
        )
        point = event(COMMAND, 6, m_data={"TargetPoint": {"x": 4096, "y": 8192}})
        group = event("NNet.Game.SControlGroupUpdateEvent", 7)
        unknown = dict(point, _gameloop=8)
        target = event(COMMAND, 9, m_data={"TargetUnit": {"m_tag": 71}})
        rows = list(commands([select, point, group, unknown, target], {3: 2}))
        self.assertEqual([r["loop"] for r in rows], [6, 9])
        self.assertEqual(rows[0]["selected"], [42])
        self.assertEqual(rows[0]["point"], [1, 2])
        self.assertEqual(rows[1]["selected"], [])
        self.assertEqual(rows[1]["target"], 71)

    def test_state_direction_and_incomplete_reports(self):
        states = {
            "1": [{"loop": 100, "workers": 12}, {"loop": 600, "workers": 22}],
            "2": [{"loop": 100, "workers": 16}, {"loop": 600, "workers": 23}],
        }
        self.assertEqual(state_at(states, 2, 120)["gap"]["workers"], 4)
        self.assertEqual(state_at(states, 1, 580, True)["gap"]["workers"], -1)
        self.assertIsNone(state_at(states, 1, 601, True))
        self.assertIsNone(state_at(states, 1, 500))
        states["2"].pop()
        self.assertIsNone(state_at(states, 1, 580, True))

    def test_do_not_count_distant_losses_or_infer_missing_orders(self):
        peer = {
            "key": "prox",
            "side": 2,
            "loop": 240,
            "tags": [9, 8],
            "event": 300,
            "xy": [10, 10],
        }
        raw = {
            "sha": "x",
            "build": 3,
            "end": 900,
            "states": {"1": [], "2": []},
            "orders": None,
        }
        data = {
            "build": 3,
            "positions": [[240, 9, 11, 10], [480, 8, 70, 70]],
            "units": {
                "9": [2, 0, "Marine", 0, 0, 300, []],
                "8": [1, 0, "Stalker", 0, 0, 307, []],
            },
            "events": [
                [300, "kill", 1, 8, 9, 10, 10, None],
                [307, "kill", 2, 3, 8, 75, 73, None],
            ],
        }
        result = evidence(peer, raw, data)
        self.assertEqual(result["casualties"], [[300, 2, "Marine", 9, 8]])
        self.assertEqual(list(result["positions"]), [240])
        self.assertFalse(result["commands_available"])
        self.assertIsNone(result["gap_change"])
        with self.assertRaises(ValueError):
            evidence(dict(peer, side=1), raw, data)
