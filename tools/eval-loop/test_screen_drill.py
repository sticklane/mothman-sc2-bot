import unittest
from unittest.mock import patch

from screen_drill import CASES, END, START, review, scenario


class ScreenTest(unittest.TestCase):
    def test_neighbors_change_only_the_first_contact(self):
        base = scenario("column")
        for key, offset in [("near", 1), ("back", -1)]:
            self.assertEqual(
                scenario(key),
                [
                    w | {"dx": w["dx"] + offset}
                    if not w["ally"] and w["tick"] == START
                    else w
                    for w in base
                ],
            )
        for key in CASES:
            self.assertTrue(all(START <= w["tick"] < END for w in scenario(key)))
        with self.assertRaises(ValueError):
            scenario("unknown")

    def test_tracker_must_confirm_the_proposed_tank(self):
        report = {
            "binary_sha256": "bin",
            "map_sha256": "map",
            "siege": {"waves": scenario("column")},
            "seed": 5227978,
            "end_tick": END,
            "race": "Terran",
            "opponent": "Protoss",
            "support_tech": True,
            "wait_for_support": True,
            "stats": {"rejected": {}, "delayed_errors": {}},
        }
        g = {
            "bases": {"1": ["T", 141, 137]},
            "born": [(START + 1, 2, "SiegeTankSieged", 103, 127, 1)],
        }
        with (
            patch("screen_drill.sha256", side_effect=["bin", "map"]),
            patch("screen_drill.replay", return_value=g),
            self.assertRaisesRegex(ValueError, "missing wave"),
        ):
            review(report, "column", None, None)
