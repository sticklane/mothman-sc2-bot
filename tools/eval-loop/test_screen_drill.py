import unittest
from dataclasses import replace
from unittest.mock import patch

from screen_drill import (
    ASSAULT,
    CASES,
    END,
    START,
    approach,
    check_positions,
    review,
    scenario,
)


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
            "loop_limit": END,
            "result": "Limit",
            "race": "Terran",
            "opponent": "Protoss",
            "support_tech": True,
            "wait_for_support": True,
            "stats": {"rejected": {}, "delayed_errors": {}},
        }
        g = {
            "end": END,
            "bases": {"1": ["T", 141, 137]},
            "born": [(START + 1, 2, "SiegeTankSieged", 103, 127, 1)],
        }
        with (
            patch("screen_drill.sha256", side_effect=["bin", "map"]),
            patch("screen_drill.replay", return_value=g),
            self.assertRaisesRegex(ValueError, "missing wave"),
        ):
            review(report, "column", None, None)

    def test_assault_controls(self):
        pair = approach("pair")
        self.assertEqual([w["kind"] for w in pair[:3]], [32, 32, 105])
        self.assertEqual(approach("one"), pair[:1] + pair[2:])
        self.assertEqual(approach("thin"), pair[:-1])
        for key in ("near", "far"):
            shifted = approach(key)
            self.assertNotEqual(shifted[1]["dx"], pair[1]["dx"])
            self.assertEqual(shifted[:1] + shifted[2:], approach("one"))
        self.assertEqual(sum(w["count"] for w in pair if w["tick"] == 400), 13)

    def test_one_birth_cannot_confirm_two_overlapping_spawns(self):
        wave = approach("pair")[0]
        drill = replace(ASSAULT, waves=lambda _: [wave, wave])
        game = {
            "bases": {"1": ["Z", 42, 40]},
            "born": [(241, 2, "SiegeTankSieged", 147, 123, 1)],
        }
        with self.assertRaisesRegex(ValueError, "missing wave"):
            check_positions(game, drill, "pair")
