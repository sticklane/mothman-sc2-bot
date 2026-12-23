import unittest
from unittest.mock import patch

from expansion_review import review


def fixture():
    natural, home = (1 << 32) + (4 << 18) + 9, (1 << 32) + (10 << 18) + 1
    report = {
        "expand": True,
        "result": "Limit",
        "end_tick": 4000,
        "loop_limit": 4000,
        "binary_sha256": "binary",
        "replay_sha256": "replay",
        "map": "AcropolisAIE.SC2Map",
        "race": "Terran",
        "seed": 42,
        "player_id": 1,
        "model_sha256": {"neural": "digest"},
        "expansion_base": natural,
        "stats": {
            "expansion_order": 2000,
            "expansion_complete": 3604,
            "expansion_orders": 1,
            "rejected": 0,
            "delayed_errors": 0,
        },
        "checkpoints": [
            {
                "tick": 4000,
                "workers": 20,
                "hidden_workers": 2,
                "bases": [
                    {
                        "base": natural,
                        "patches": 8,
                        "ideal": 16,
                        "assigned": 3,
                        "in_transit": 2,
                        "idle_nearby": 0,
                    },
                    {
                        "base": home,
                        "patches": 8,
                        "ideal": 16,
                        "assigned": 16,
                        "in_transit": 0,
                        "idle_nearby": 1,
                    },
                ],
            }
        ],
    }
    game = {
        "end": 4000,
        "buildings": [
            [0, 1, "CommandCenter", 31, 40, 0, None, 10],
            [2001, 1, "CommandCenter", 56, 38, 3601, None, 4],
            [0, 2, "Nexus", 130, 120, 0, None, 13],
        ],
        "kills": [
            [3900, 2, "Zealot", 42, 40, "Marine", False],
            [3890, 1, "Marine", 42, 40, "Zealot", False],
        ],
    }
    return report, game


class ExpansionReview(unittest.TestCase):
    def test_finds_natural_by_tag_even_when_it_sorts_before_home(self):
        match, game = fixture()
        with patch("expansion_review.replay", return_value=game) as saved:
            result = review(match)
        saved.assert_called_once_with(match)
        self.assertEqual(result["expansion_local_workers"], 1)
        self.assertEqual(result["completed"], 3601)
        self.assertEqual(result["xy"], [56, 38])
        self.assertEqual(result["workers"], 22)
        self.assertEqual(result["trade"], 50)
        self.assertEqual(result["model_sha256"], {"neural": "digest"})

    def test_rejects_inconsistent_completion_and_expansion_accounting(self):
        for change in (
            lambda m, g: m.update(result="Victory"),
            lambda m, g: m.update(
                expansion_base=m["checkpoints"][-1]["bases"][1]["base"]
            ),
            lambda m, g: m["stats"].update(expansion_orders=2),
            lambda m, g: m["stats"].update(expansion_complete=3605),
            lambda m, g: g["buildings"][1].__setitem__(slice(3, 5), [31, 40]),
            lambda m, g: g["buildings"].append(
                [2300, 1, "CommandCenter", 86, 40, None, 2500, 15]
            ),
            lambda m, g: m["checkpoints"][-1]["bases"][0].update(in_transit=3),
            lambda m, g: m["checkpoints"][-1]["bases"][0].update(in_transit=4),
        ):
            match, game = fixture()
            change(match, game)
            with (
                patch("expansion_review.replay", return_value=game),
                self.assertRaises(ValueError),
            ):
                review(match)
