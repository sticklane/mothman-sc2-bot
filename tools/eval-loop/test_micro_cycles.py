import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from micro_cycles import compare_versions, formation, trace
from mix_drills import arena_module
from test_micro_parallel import HIGH, record


def unit(x=0, cooldown=0):
    return SimpleNamespace(
        pos=SimpleNamespace(x=x, y=0),
        weapon_cooldown=cooldown,
        HasField=lambda field: field == "weapon_cooldown" and cooldown is not None,
    )


class Cycles(unittest.TestCase):
    def test_version_comparison_uses_shared_elapsed_time_and_verified_starts(self):
        marine = arena_module().UNIT_IDS["marine"]
        games = {"control": record(60), "trial": record(55)}
        for _, row, _ in games.values():
            site = {
                "site": [1, 1],
                "starting_tags": [[HIGH + 1], [HIGH + 2]],
                "positions": [[[marine, 1, 1]], [[marine, 4, 5]]],
                "result": "unresolved",
            }
            row["concurrent"] = {"fights": [site]}
        args = ([{"id": "battle"}], {"x": (Path("a"), Path("b"))})
        with (
            patch("micro_cycles.bundles", return_value=(["site"], games)),
            patch("micro_cycles.sample_frames", return_value=(4, [])),
        ):
            (score,) = compare_versions(*args, 8)
            self.assertEqual(score["trade_loops"], 15)
            self.assertEqual(score["control_complete"], 0)
            self.assertEqual(score["control_death"], 0)
            self.assertGreater(score["control_lost"], 0)
            with self.assertRaisesRegex(ValueError, "short observation"):
                list(compare_versions(*args, 16))
            games["trial"][1]["concurrent"]["fights"][0]["positions"][0][0][1] = 2
            with self.assertRaisesRegex(ValueError, "incompatible starts"):
                list(compare_versions(*args, 8))

    def test_three_observed_rises_and_departure(self):
        samples = [
            (0, {1: unit()}, {1: [{"x": 50, "y": 0}]}),
            (4, {1: unit(cooldown=6)}, {}),
            (8, {1: unit(cooldown=2)}, {}),
            (12, {1: unit(x=13, cooldown=7)}, {}),
            (16, {1: unit(x=14, cooldown=3)}, {}),
            (20, {1: unit(x=15, cooldown=7)}, {}),
        ]
        result = trace(1, (0, 0), 28, None, 20, 4, samples)
        self.assertEqual([result[f"reset{i}"] for i in (1, 2, 3)], [4, 12, 20])
        self.assertEqual(result["exit"], 12)
        self.assertEqual(result["distant_attack"], 0)
        self.assertEqual(result["cooldown_coverage"], "complete")

    def test_missing_sample_breaks_the_reset_comparison(self):
        samples = [
            (0, {1: unit()}, {}),
            (4, {1: unit(cooldown=None)}, {}),
            (8, {1: unit(cooldown=8)}, {}),
        ]
        result = trace(1, (0, 0), 20, None, 8, 4, samples)
        self.assertIsNone(result["reset1"])
        self.assertIsNone(result["death"])
        self.assertEqual(result["last_cooldown"], 8)
        self.assertEqual(result["cooldown_coverage"], "partial")

    def test_off_grid_frame_does_not_replace_a_missing_sample(self):
        samples = [(tick, {1: unit(cooldown=tick)}, {}) for tick in (0, 6, 8)]
        result = trace(1, (0, 0), 20, None, 8, 4, samples)
        self.assertEqual(result["cooldown_coverage"], "partial")
        self.assertIsNone(result["reset1"])

    def test_complete_no_reset_and_cooldown_unavailable_are_distinct(self):
        for cooldown, coverage in [(0, "complete"), (None, "unavailable")]:
            result = trace(
                1,
                (0, 0),
                20,
                None,
                4,
                4,
                [
                    (0, {1: unit(cooldown=cooldown)}, {}),
                    (4, {1: unit(cooldown=cooldown)}, {}),
                ],
            )
            self.assertIsNone(result["reset1"])
            self.assertEqual(result["cooldown_coverage"], coverage)
            self.assertEqual(result["last_visible"], 4)

    def test_tracker_death_is_a_valid_observation_boundary(self):
        samples = [(0, {1: unit()}, {}), (4, {1: unit(cooldown=8)}, {})]
        result = trace(1, (0, 0), 20, 27, 12, 4, samples)
        self.assertEqual(result["death"], 7)
        self.assertEqual(result["reset1"], 4)
        self.assertIsNone(result["reset2"])
        self.assertEqual(result["cooldown_coverage"], "complete")

    def test_matching_formation_is_side_specific(self):
        arena = arena_module()
        pos = [arena.UNIT_IDS["marine"], 1, 2]
        site = {"positions": [[pos], [pos]], "starting_tags": [[HIGH + 1], [HIGH + 2]]}
        keys = formation(arena, record(60), site)
        self.assertEqual(keys[(1, *pos)], HIGH + 1)
        self.assertEqual(keys[(2, *pos)], HIGH + 2)
        with self.assertRaisesRegex(ValueError, "ambiguous formation"):
            site["positions"][0] = [[arena.UNIT_IDS["reaper"], 1, 2]]
            formation(arena, record(60), site)


if __name__ == "__main__":
    unittest.main()
