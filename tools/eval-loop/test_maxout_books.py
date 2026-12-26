import unittest
from unittest.mock import patch

from maxout_books import RACE_KEYS, compare


def receipt(tick, ability, result=1):
    return {"tick": tick, "ability": ability, "result": result}


class MaxoutBooksTest(unittest.TestCase):
    def test_selects_the_nine_resolved_macro_references(self):
        references = set()
        total = 0
        for own in RACE_KEYS:
            for opponent in RACE_KEYS:
                result = compare(
                    {"race": own, "checkpoints": [], "purchases": []}, opponent
                )
                references.add(result["reference_book"])
                total += result["total_steps"]
                self.assertEqual(result["matched_steps"], 0)
                self.assertIsNone(result["first_unmatched_reached_step"])
        self.assertEqual(len(references), 9)
        self.assertEqual(total, 166)

    def test_matches_ordered_successes_and_reports_reached_gap(self):
        host = {
            "race": "Terran",
            "checkpoints": [
                {"tick": 0, "used": 12},
                {"tick": 8, "used": 14},
                {"tick": 12, "used": 16},
            ],
            "purchases": [
                receipt(12, 321, 3),  # Rejected Barracks.
                receipt(4, 321),  # Barracks before the Depot cannot fill step 1.
                receipt(8, 319),  # Depot.
                receipt(12, 320),  # Refinery.
            ],
        }
        result = compare(host, "Zerg")
        self.assertEqual(result["reference_book"], "TvZ-REAPER-FE-111-BIO-TANK")
        self.assertEqual(result["matched_steps"], 2)
        self.assertEqual(
            [(r["target"], r["accepted_tick"]) for r in result["steps"][:3]],
            [("supply-depot", 8), ("barracks", None), ("refinery", 12)],
        )
        gap = result["first_unmatched_reached_step"]
        self.assertEqual(
            (gap["target"], gap["observed_threshold_tick"]), ("barracks", 12)
        )
        self.assertEqual(
            (gap["status"], gap["first_accepted_tick"]), ("observed_elsewhere", 4)
        )
        depot = result["steps"][0]
        self.assertEqual(
            (depot["status"], depot["first_accepted_tick"]), ("matched", 8)
        )

    def test_rejected_orders_do_not_make_an_unmatched_target_observed(self):
        host = {
            "race": "Terran",
            "checkpoints": [{"tick": 4, "used": 14}],
            "purchases": [receipt(4, 319, 3)],
        }
        gap = compare(host, "Zerg")["first_unmatched_reached_step"]
        self.assertEqual((gap["target"], gap["status"]), ("supply-depot", "absent"))
        self.assertIsNone(gap["first_accepted_tick"])

    def test_does_not_reuse_a_receipt_for_a_repeated_target(self):
        result = compare(
            {
                "race": "Zerg",
                "checkpoints": [{"tick": 4, "used": 20}],
                "purchases": [receipt(4, 1344)],
            },
            "Terran",
        )
        overlords = [r for r in result["steps"] if r["target"] == "overlord"]
        self.assertGreater(len(overlords), 1)
        self.assertEqual([r["accepted_tick"] for r in overlords[:2]], [4, None])
        self.assertEqual(overlords[1]["status"], "observed_elsewhere")
        self.assertEqual(overlords[1]["first_accepted_tick"], 4)

    def test_skips_unknown_races_or_missing_catalog(self):
        self.assertIsNone(compare({"race": "Random"}, "Protoss"))
        self.assertIsNone(compare({"race": "Protoss"}, "Random"))
        with patch("maxout_books._references", return_value=({}, {})):
            self.assertIsNone(compare({"race": "Zerg"}, "Terran"))
