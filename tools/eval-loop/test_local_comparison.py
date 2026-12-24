import unittest
from collections import Counter
from unittest.mock import patch

from local_comparison import (
    Comparisons,
    distance,
    estimate,
    event,
    inventory,
    key,
    opening_at,
)
from situations import WINDOW
from validate_local_comparison import construction_error


def contact():
    return {
        "role": "defend",
        "site": "expansion",
        "hit": 1,
        "threat": "Stalker",
        "sample": [{}, {}],
        "static": [],
        "front": [],
        "parallel": [0, 1, 0],
        "losses": [[[100, "SCV", 0, 0, "Stalker"]], []],
    }


class LocalComparison(unittest.TestCase):
    def test_event_requires_exact_tick_and_direction_even_without_positions(self):
        c = contact()
        self.assertEqual(event(c, 100), ((0, "Stalker", "SCV"),))
        self.assertIsNone(key("TvP", 99, c))
        self.assertEqual(key("TvP", 100, c), key("TvP", 100, dict(c, site="main")))
        self.assertNotEqual(
            key("TvP", 100, c), key("TvP", 100, dict(c, losses=c["losses"][::-1]))
        )
        self.assertNotEqual(
            key("TvP", 100, c), key("TvP", 100, dict(c, site="fallen base"))
        )
        self.assertNotEqual(key("TvP", 100, c), key("TvT", 100, c))
        self.assertGreater(distance(100, c, 100, dict(c, site="main")), 0)
        self.assertIsNone(distance(100, c, 100, dict(c, static=["Bunker"])))
        self.assertIsNone(distance(100, c, 100, dict(c, sample=[{}, {"Stalker": 10}])))

    def test_duplicate_views_and_self_never_inflate_a_comparison(self):
        m = Comparisons()
        g = {"bases": {"1": ["T"], "2": ["P"]}, "build": 42, "year": 2025}
        c = contact()
        for name, n in (("self", 99), ("a", 3), ("b", 2), ("c", 1)):
            with patch(
                "local_comparison.observations",
                return_value=[(1, 100, c, {"worker": [n, 0]})] * 2,
            ):
                m.add(name, g)
            found = m.find("self", "TvP", 100, c)
            if name == "self":
                self.assertIsNone(found)
            elif name != "c":
                self.assertIsNone(found["median"])
                self.assertIsNone(found["estimate"])
        self.assertEqual(found["available"], 3)
        self.assertEqual(found["median"], 2)
        self.assertEqual(found["values"], [3, 2, 1])
        self.assertEqual(found["prior"], 1)
        self.assertAlmostEqual(estimate("defend", [0, 1, 0, 1], 0.25), 4 / 12)

    def test_build_paths_and_observed_prefix(self):
        b = [
            [0, 1, "Nexus", 0, 0, 0, None],
            [20, 1, "Pylon", 1, 1, 150, None],
            [99, 1, "Gateway", 2, 2, 120, 100],
            [110, 1, "Forge", 0, 0, 120, None],
            [5, 2, "Barracks", 0, 0, 10, None],
        ]
        g = {"buildings": b}
        self.assertEqual(
            inventory(g, 1, 100), {"Nexus": 1, "Pylon": 1, "pending Pylon": 1}
        )
        with patch(
            "local_comparison.profile", return_value={"opening": "Unknown"}
        ) as read:
            opening_at(g, 1, 100)
            for args, _ in read.call_args_list:
                self.assertTrue(all(row[0] <= 100 for row in args[0]["buildings"]))
        c = {
            "role": "economy",
            "opening": ["Gateway first", "Pool by 0:30"],
            "ready": 1,
            "bases": 1,
            "stock": {},
            "workers": 2,
            "parallel": [0, 0, 0],
            "lost": 0,
        }
        d = dict(c, opening=["Nexus first", "Pool by 0:30"])
        self.assertEqual(key("PvZ", 100, c), key("PvZ", 100, d))
        self.assertNotEqual(
            key("PvZ", 100, c),
            key("PvZ", 100, dict(c, opening=["Gateway first", "Hatchery first"])),
        )
        self.assertIsNone(distance(WINDOW, c, 2 * WINDOW, d))
        self.assertGreater(distance(WINDOW, c, WINDOW, d), 0)
        self.assertGreater(distance(WINDOW, c, WINDOW, dict(c, stock={"Pylon": 1})), 0)
        self.assertAlmostEqual(
            construction_error(Counter({"Pylon": 1}), 2, {"Forge"}), 1.25
        )
