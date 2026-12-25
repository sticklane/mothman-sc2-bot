import unittest

from sequence_tempo import PRIOR, tempo_features


def click(tick, target, group=(1,)):
    return (tick, 1, group, "target", target, None, False, (45.0, 55.0))


class TempoTests(unittest.TestCase):
    def test_same_prefix_is_independent_of_future_inputs(self):
        prefix = [click(6, 1), click(29, 2), click(32, 2)]
        snapshots = list(tempo_features(prefix))
        for future in [[click(32, 3)], [click(33, 2)], [click(900, 4)]]:
            self.assertEqual(list(tempo_features(prefix + future))[:3], snapshots)

    def test_observed_habits_wait_for_strictly_closed_windows(self):
        actions = [click(1, 9), click(5, 9), click(17, 10), click(18, 11)]
        rows = list(tempo_features(actions))
        slot = 2 + PRIOR.index("repeat")
        self.assertEqual(rows[2][1][slot], 0)
        self.assertEqual(rows[3][1][slot], 1 / 8)

    def test_other_group_does_not_count_as_retarget(self):
        actions = [click(1, 9), click(5, 10, (2,)), click(19, 10)]
        rows = list(tempo_features(actions))
        self.assertEqual(rows[2][1][2 + PRIOR.index("quiet")], 1 / 8)
        self.assertEqual(rows[2][1][2 + PRIOR.index("switch")], 0)
        self.assertEqual(len(rows[2][1]), len(rows[0][1]))
