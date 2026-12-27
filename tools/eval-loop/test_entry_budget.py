import unittest
from pathlib import Path
from unittest.mock import patch

try:
    from s2clientprotocol import sc2api_pb2
except ModuleNotFoundError as error:
    raise unittest.SkipTest("requires the arena SC2 client") from error

from entry_budget import compare, expiry_check, rolling_admissions


class EntryBudgetTest(unittest.TestCase):
    def test_admits_at_exact_refill_and_does_not_charge_rejections(self):
        self.assertEqual(
            rolling_admissions([128, 132, 239, 240, 241, 351, 352], 112),
            [128, 240, 352],
        )
        self.assertEqual(rolling_admissions([128, 1471, 1472], 1344), [128, 1472])

    @patch("entry_budget.drive")
    def test_mismatch_fails(self, drive):
        drive.side_effect = [[128, 240], [128, 240], [128], [128, 240]]
        with self.assertRaisesRegex(RuntimeError, "expected"):
            compare(Path("dispatch"), Path("capture"), [(128, {}), (240, {})])

    @patch("entry_budget.observation")
    @patch("entry_budget.compare")
    @patch("entry_budget.shutil.copyfile")
    def test_expiry_reschedules_observation_on_both_sides_of_boundaries(
        self, copyfile, compare_batches, observation
    ):
        observation.return_value = sc2api_pb2.Response()

        def inspect(binary, directory, proposals):
            loops = [tick for tick, _ in proposals]
            self.assertEqual(loops, [128, 239, 240, 1471, 1472])
            for loop in loops:
                frame = sc2api_pb2.Response.FromString(
                    (directory / f"{loop}.pb").read_bytes()
                )
                self.assertEqual(frame.observation.observation.game_loop, loop)
            return {"burst": [128, 240, 1471], "apm": [128, 1472]}

        compare_batches.side_effect = inspect
        offsets = expiry_check(Path("dispatch"), Path("capture"), (128, {}))
        self.assertEqual(offsets, {"burst": [0, 112, 1343], "apm": [0, 1344]})
        self.assertEqual(copyfile.call_count, 2)


if __name__ == "__main__":
    unittest.main()
