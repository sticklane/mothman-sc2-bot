import tempfile
import unittest
from pathlib import Path

from blast_windows import captured_windows, measure
from replay_losses import playable_ticks


class BlastWindowsTests(unittest.TestCase):
    def test_shared_interval_measures_visible_tags_once(self):
        deaths = [
            {"tick": 122, "victims": []},
            {"tick": 124, "victims": ["Probe"]},
        ]
        samples = {
            120: {1: (20, 20, 84), 2: (20, 20, 84), 3: (1, 0, 73)},
            124: {1: (5, 0, 84), 3: (2, 0, 73), 4: (20, 20, 84)},
        }
        result = measure(deaths, sorted(samples), samples.__getitem__)
        (window,) = result["windows"]
        self.assertEqual(window["baneling_outcomes"], deaths)
        self.assertEqual(window["observed_drop"], 35)
        self.assertEqual(window["worker_drop"], 35)
        self.assertEqual(window["matched_enemies"], 2)
        self.assertEqual(window["vanished_enemy_tags"], [2])
        (change,) = window["enemy_drops"]
        self.assertEqual(
            (change["tag"], change["shields_before"], change["health_after"]),
            (1, 20, 5),
        )
        self.assertEqual(result["unobserved_baneling_outcomes"], [])

    def test_absolute_wire_clock_excludes_setup_and_preserves_gaps(self):
        self.assertEqual(
            playable_ticks([0, 4, 8, 112, 116, 124, 128], 112, 124), [112, 116, 124]
        )
        with self.assertRaises(ValueError):
            playable_ticks([0, 4], 112, 124)
        with self.assertRaises(ValueError):
            playable_ticks([112, 112], 112, 124)

    def test_missing_bounds_and_gaps_leave_deaths_unobserved(self):
        deaths = [{"tick": tick} for tick in (120, 124, 128, 134, 136)]
        samples = {tick: {} for tick in (120, 124, 132, 136)}
        result = measure(deaths, sorted(samples), samples.__getitem__)
        self.assertEqual([w["before_loop"] for w in result["windows"]], [120, 132])
        self.assertEqual(result["unobserved_baneling_outcomes"], [deaths[0], deaths[2]])

    def test_missing_capture_does_not_become_zero_damage(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "result.json"
            path.write_text('{"scenarios": [{"duel_inputs": "duel.inputs-test"}]}')
            with self.assertRaisesRegex(FileNotFoundError, "duel.SC2Replay"):
                list(captured_windows(path, 1))
