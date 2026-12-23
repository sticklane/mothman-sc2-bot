import unittest
from copy import deepcopy
from unittest.mock import patch

from departure_review import compare


def report(delay):
    samples = []
    for tick in range(0, 21, 4):
        route = {
            "source": 2,
            "tags": [8],
            "point": [30.0, 30.0],
            "target": None,
            "ability": 23,
            "code": 1,
            "action": "attack",
        }
        samples.append(
            {
                "tick": tick,
                "commands": [route] if tick == (12 if delay else 8) else [],
                "digest": "a",
                "neutral_tags": "x",
                "units": [[8, False, 73, 0.0, 0.0, 10.0, 0.0, None]],
            }
        )
    return {
        "seed": 319,
        "loop_limit": 20,
        "end_tick": 20,
        "requested": "Protoss",
        "race": "Protoss",
        "difficulty": 1,
        "opponent": "Protoss",
        "map_sha256": "same",
        "binary_sha256": "same",
        "player_id": 1,
        "caps": [1, 2, 3],
        "result": "Limit",
        "gas": True,
        "stats": {"expansion_complete": None},
        "study": {"start": 4, "frames": samples},
        "wait_for_support": delay,
        "siege": {
            "at_opponent": True,
            "home": [0.0, 0.0],
            "anchor": [30.0, 30.0],
            "waves": [{"ally": False, "dx": 1, "dy": 0, "tick": 4}],
        },
    }


class DepartureReview(unittest.TestCase):
    def test_rejects_a_different_control_or_earlier_divergence(self):
        a, b = report(False), report(True)
        for k in ["seed", "binary_sha256", "cohesion", "expand", "caps"]:
            with self.subTest(k=k), self.assertRaisesRegex(ValueError, "matched"):
                compare(a, {**b, k: "wrong"})
        moved = deepcopy(b)
        moved["siege"]["anchor"][0] += 2
        with self.assertRaisesRegex(ValueError, "matched"):
            compare(a, moved)
        b["study"]["frames"][1]["digest"] = "different"
        with self.assertRaisesRegex(ValueError, "observation changed"):
            compare(a, b)

    @patch("departure_review.replay")
    def test_tracks_local_and_whole_map_trade_separately(self, parse):
        game = {
            "kills": [
                [9, 1, "Zealot", 31, 30, "Stalker", False],
                [13, 2, "Probe", 1, 2, "Zealot", False],
            ]
        }
        parse.side_effect = [
            game,
            {"kills": [[12, 2, "Zealot", 31, 31, "Zealot", False]]},
        ]
        pair = compare(report(False), report(True), window=8)
        self.assertEqual(pair["first_change"]["tick"], 8)
        self.assertEqual(pair["trial"]["departure"], {"tick": 12, "kinds": {73: 1}})
        self.assertEqual(pair["local_delta"], 200)
        self.assertEqual(pair["total_delta"], 150)

    @patch("departure_review.replay")
    def test_censored_fight_and_unchanged_commands(self, parse):
        parse.return_value = {"kills": [[18, 1, "Zealot", 31, 30, "Stalker", False]]}
        a = report(False)
        result = compare(a, {**a, "wait_for_support": True}, window=8)
        self.assertIsNone(result["first_change"]["tick"])
        self.assertIsNone(result["local_delta"])
        self.assertEqual(result["total_delta"], 0)

    @patch("departure_review.replay")
    def test_home_and_away_use_their_own_clock_and_location(self, parse):
        a, b = report(False), report(True)
        for row in (a, b):
            row["siege"]["waves"].insert(
                0, {"ally": False, "home": True, "dx": 1, "dy": 1, "tick": 4}
            )
            row["score"] = {"collected_minerals": 100, "collected_vespene": 12}
            row["checkpoints"] = [{"tick": 16, "workers": 8}]
        b["score"]["collected_minerals"] = 80
        parse.side_effect = [
            {"kills": []},
            {
                "kills": [
                    [2, 1, "Probe", 1, 1, "Zealot", False],
                    [4, 1, "Probe", 1, 1, "Zealot", False],
                    [10, 2, "Zealot", 31, 30, "Zealot", False],
                    [20, 1, "Probe", 1, 1, "Zealot", False],
                ]
            },
        ]
        pair = compare(a, b, window=8)
        self.assertEqual(pair["trial"]["first_local_death"], 10)
        self.assertEqual(pair["trial"]["local"]["known_net"], 100)
        self.assertEqual(pair["home_delta"], -100)
        self.assertEqual(pair["extra_workers_lost_at_home"], 2)
        self.assertEqual(pair["minerals_collected_delta"], -20)
        self.assertIsNone(pair["trial"]["economy"]["workers"])
        for row in (a, b):
            row["siege"]["waves"].pop()
        with self.assertRaisesRegex(ValueError, "matched"):
            compare(a, b)
