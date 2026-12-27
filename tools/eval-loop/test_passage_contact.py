import unittest

from passage_contact import ARMS, EARLY, END, GOAL, advance_toward, score, verify_match


class PassageContactTests(unittest.TestCase):
    def test_progress_does_not_establish_arrival(self):
        origin = (156.5, 116.5)
        position = (156.5, 121.5)
        result = score([(EARLY, position), (END, position)], origin, origin)
        self.assertAlmostEqual(result["progress_at_56"], 5)
        self.assertAlmostEqual(result["progress_at_end"], 5)
        self.assertIsNone(result["first_goal_arrival"])
        self.assertFalse(result["at_goal_at_end"])

    def test_arrival_and_later_regression_are_separate(self):
        origin = (156.5, 116.5)
        result = score([(EARLY, GOAL), (END, origin)], origin, origin)
        self.assertEqual(result["first_goal_arrival"], EARLY)
        self.assertFalse(result["at_goal_at_end"])
        self.assertEqual(result["progress_at_end"], 0)

    def test_clear_arm_can_already_be_at_goal_when_intervention_begins(self):
        origin = (156.5, 116.5)
        result = score([(0, GOAL), (EARLY, GOAL), (END, GOAL)], origin, GOAL)
        self.assertEqual(result["first_goal_arrival"], 0)
        self.assertTrue(result["at_goal_at_end"])

    def test_same_layout_requires_same_pre_intervention_state(self):
        row = {
            "spawn": (42.5, 40.5),
            "initial": (156, 117),
            "before_intervention": [(156, 117), [(156, 118)]],
        }
        changed = dict(row, before_intervention=[(156, 117), [(155, 118)]])
        verify_match(row, changed, same_blockers=False)
        with self.assertRaisesRegex(ValueError, "before intervention"):
            verify_match(row, changed, same_blockers=True)
        with self.assertRaisesRegex(ValueError, "different spawn"):
            verify_match(row, dict(row, spawn=(155.5, 133.5)), same_blockers=False)

    def test_only_the_intervention_changes_within_each_layout(self):
        for layout in ("friends", "static"):
            pieces, mover = ARMS[layout]
            self.assertIsNone(mover)
            self.assertEqual(ARMS[f"{layout}-side"], (pieces, 0))
            self.assertEqual(ARMS[f"{layout}-front"], (pieces, 1))
        self.assertEqual(advance_toward((0, 0), (3, 4), 2.5), (1.5, 2))
