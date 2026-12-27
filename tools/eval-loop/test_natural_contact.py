import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from natural_contact import CASES, review, scenario


class NaturalContactTest(unittest.TestCase):
    def test_spawns_and_response_variants(self):
        expected = [(9, 0), (9, 5), (9, 5), (13, 5), (9, 0), (9, 0)]
        for case, (marines, workers) in zip(CASES, expected, strict=True):
            with self.subTest(case=case):
                spec = scenario(case)
                kinds = Counter(
                    (entry["ally"], entry["kind"]) for entry in spec["front"]
                )
                self.assertEqual(kinds[True, 73], 3)
                self.assertEqual(kinds[True, 74], 1)
                self.assertEqual(kinds[False, 48], marines)
                self.assertEqual(kinds[False, 45], workers)
                self.assertEqual(spec["kite"], case.endswith("kite"))
                self.assertNotEqual(spec["kite"], spec["advance"])

    @patch("natural_contact.checked_front")
    def test_review_keeps_worker_losses_separate_and_checks_acceptance(self, checked):
        host = {
            "player_id": 2,
            "result": "Limit",
            "stats": {"charged_events": 4},
            "shadow": {"first_difference": {"tick": 64}},
        }
        kills = [
            [104, 1, "Marine", 98, 166],
            [108, 2, "Zealot", 98, 165],
            [112, 1, "SCV", 98, 166],
            [116, 2, "Probe", 97, 165],
            [120, 1, "Hatchery", 72, 171],
        ]
        command = {"code": 1}
        checked.return_value = (
            host,
            {"end": 536, "kills": kills},
            [{"commands": [command]}],
            {"issued": 5},
        )
        path = Path("east-workers.json")
        result = review(path, 536, {})
        self.assertEqual(result["first_change"], 64)
        self.assertEqual(
            result["host"], {"army_lost": {"Zealot": 1}, "workers_lost": {"Probe": 1}}
        )
        self.assertEqual(
            result["guest"], {"army_lost": {"Marine": 1}, "workers_lost": {"SCV": 1}}
        )
        self.assertEqual(result["army_deaths"], kills[:2])

        host.pop("shadow")
        self.assertIsNone(review(path, 536, {})["first_change"])
        command["code"] = 2
        with self.assertRaisesRegex(ValueError, "unaccepted host command"):
            review(path, 536, {})
