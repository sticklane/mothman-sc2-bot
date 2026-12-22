import unittest

from raid_response import COMMAND, first_response, outcomes


class RaidResponse(unittest.TestCase):
    def test_requires_clear_group_target_and_existing_site(self):
        def select(tags):
            return dict(_event="test.SSelectionDeltaEvent", _gameloop=5010, _userid={"m_userId": 1},
                        m_controlGroupId=10, m_delta={"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": tags})

        target = {"m_tag": 5, "m_snapshotPoint": {"x": 10 * 4096, "y": 40 * 4096}}
        command = dict(_event=COMMAND, _gameloop=5020, _userid={"m_userId": 1}, m_data={"TargetUnit": target})
        types = {3: "Queen", 4: "Queen", 5: "Oracle", 6: "Drone"}

        def find(tags, start=0):
            return first_response([select(tags), command], {1: 2}, types, 2, [(start, (9, 40))])

        for group in ([3], [3, 6], [3, 4, 99], []):
            self.assertIsNone(find(group))
        self.assertIsNone(find([3, 4], 5021))
        self.assertEqual(find([3, 4])["point"], [10, 40])
        target["m_tag"] = 6
        self.assertIsNone(find([3, 4]))

    def test_response_window_preserves_empty_and_censored_cases(self):
        contact = dict(tick=8000, point=[10, 40])
        game = dict(end=8111, kills=[])
        self.assertIsNone(outcomes(game, 2, contact))
        game["end"] += 1
        self.assertEqual(outcomes(game, 2, contact), [])
        game["kills"] = [
            (7888, 2, "Drone", 10, 39, "Oracle"),
            (8000, 1, "Oracle", 12, 42, "Queen"),
            (8001, 2, "Drone", 10, 41, "Zealot"),
            (8001, 2, "Drone", 110, 41, "Oracle"),
            (8112, 2, "Drone", 11, 39, "Oracle"),
            (8113, 2, "Drone", 11, 39, "Oracle"),
        ]
        self.assertEqual([x[0] for x in outcomes(game, 2, contact)], [-112, 0, 112])
