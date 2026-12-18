import unittest
from unittest.mock import patch

from opening_pairs import changes, opening
from test_opening_pairs import game
from trial_openings import inspect, summary


class TrialOpeningTests(unittest.TestCase):
    def test_forward_hall_without_production(self):
        for race, hall in (("T", "CommandCenter"), ("P", "Nexus"), ("Z", "Hatchery")):
            with self.subTest(race=race):
                home = game((890, hall, 26, 10))
                proxy = game((890, hall, 114, 10))
                for doc in (home, proxy):
                    doc["bases"]["2"][0] = race
                here, there = opening(home), opening(proxy)
                self.assertTrue(there["expanded"])
                self.assertEqual(there["production"], {})
                self.assertEqual(there["forward"], {hall: 1})
                self.assertEqual(there["focus"], [890, 114, 10])
                self.assertIn("forward", changes(here, there))
                self.assertIsNone(opening(dict(proxy, end=1200)))

    def test_forward_hall_preserves_pool_order(self):
        doc = game((1200, "Hatchery", 115, 10), (1500, "SpawningPool", 15, 12))
        doc["bases"]["2"][0] = "Z"
        first = opening(doc)
        doc["buildings"][1][0] = 800
        self.assertEqual(changes(first, opening(doc)), ["opening"])

    def analyze(self, hashes):
        pair = {
            "fixture": ["bot", "opp", "map", 3],
            "delta": -1,
            "baseline": {"replay": "a", "sha": "a"},
            "candidate": {"replay": "b", "sha": "b"},
        }
        a = game((900, "Gateway", 12, 10))
        b = game((890, "Nexus", 114, 10))
        a["end"] = 3500
        a["buildings"].extend([[0, 1, "Nexus", 130, 10], [3500, 1, "Nexus", 106, 10]])
        b["buildings"].append([3501, 1, "Nexus", 106, 10])
        with (
            patch("trial_openings.parse", side_effect=[a, b]),
            patch("trial_openings.sha", side_effect=hashes),
        ):
            return inspect(pair)

    def test_equal_follow_up(self):
        row = self.analyze(["a", "b"])
        self.assertEqual(row["through_loop"], 3500)
        self.assertEqual(
            row["baseline"]["additional_halls"], [[3500, "Nexus", 106, 10]]
        )
        self.assertEqual(row["candidate"]["additional_halls"], [])
        self.assertIn("forward", row["differences"])
        self.assertIn("Forward Nexus", " ".join(summary([row])))

    def test_changed_file_keeps_pair_unknown(self):
        row = self.analyze(["a", "other"])
        self.assertIsNone(row["differences"])
        self.assertIn("changed", row["candidate"]["error"])
        self.assertNotIn("through_loop", row)
        self.assertIn("1 unknown", " ".join(summary([row])))
