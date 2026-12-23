import copy
import unittest
from pathlib import Path
from unittest.mock import patch

from assault_drill import run
from assault_study import compare, mine, score


class AssaultStudy(unittest.TestCase):
    def setUp(self):
        self.game = {
            "end": 12,
            "bases": {"1": ["Z", 0, 0], "2": ["P", 40, 40]},
            "patch": "4.10.0",
            "kills": [
                [3, 1, "Drone", 1, 1, "Zealot", False],
                [5, 1, "Zergling", 39, 41, "Zealot", False],
                [10, 2, "Pylon", 40, 40, "Zergling", True],
            ],
        }
        self.source = {
            "player_id": 1,
            "end_tick": 12,
            "replay_sha256": "x",
            "binary_sha256": "old",
            "requested": "Random",
            "race": "Zerg",
            "seed": 1,
            "caps": [1.0, 2.0, 3.0],
            "difficulty": 1,
            "opponent": "Protoss",
            "map_sha256": "map",
            "map": "test.SC2Map",
            "replay_path": "game.SC2Replay",
        }
        self.runs = {}
        for name in ("base", "counterattack", "detachment"):
            samples = [
                {
                    "tick": i,
                    "digest": str(i),
                    "neutral_tags": "a",
                    "commands": [],
                    "units": [
                        [10, False, 105, 39, 40, 35, 0, 100],
                        [100, True, 60, 40, 40, 10, 0, None],
                    ],
                }
                for i in range(0, 13, 4)
            ]
            self.runs[name] = {
                **self.source,
                "binary_sha256": "new",
                "loop_limit": 12,
                "result": "Limit",
                "study": {"start": 4, "frames": samples},
                "counterattack": name == "counterattack",
                "detachment": name == "detachment",
                "checkpoints": [{"tick": 12}],
            }
        self.alt = self.runs["counterattack"]["study"]["frames"]
        self.alt[0]["neutral_tags"] = "b"
        self.alt[2]["commands"] = [
            {"source": 2, "tags": [10], "ability": 23, "target": 100, "code": 1}
        ]
        self.alt[3]["digest"] = "diverged"

    def compare(self):
        with patch("assault_study.replay", return_value=self.game):
            return compare(self.source, self.runs, [40, 40], 10)["arms"]

    def test_reconstruct_first_changed_order_and_inactive_alternative(self):
        arms = self.compare()
        self.assertEqual(arms["base"]["trade"], 75)
        self.assertEqual(arms["base"]["timeline"][0]["actors"][0][0], 10)
        self.assertEqual(arms["base"]["timeline"][0]["trade"], 75)
        self.assertEqual(arms["base"]["enemy"]["structures"], [[10, "Pylon"]])
        self.assertIsNone(arms["detachment"]["change"]["tick"])
        change = arms["counterattack"]["change"]
        self.assertEqual(change["neutral_tag_differences"], 1)
        self.assertEqual(change["tick"], 8)
        self.assertEqual(change["actors"][0]["alternative"], (23, 100, 1))
        self.assertEqual(change["targets"][0][0], 100)

    def test_reject_mismatched_prefix_and_unrelated_or_rejected_commands(self):
        for tick, key, value in [
            (0, "digest", "bad"),
            (2, "digest", "early"),
            (1, "tick", 7),
            (0, "commands", self.alt[2]["commands"]),
            (2, "units", []),
            (2, "commands", [{**self.alt[2]["commands"][0], "code": 13}]),
            (2, "commands", [{**self.alt[2]["commands"][0], "source": 1}]),
        ]:
            with (
                self.subTest(tick=tick, key=key),
                patch.dict(self.alt[tick], {key: value}),
                self.assertRaises(ValueError),
            ):
                self.compare()

    def test_reject_changed_source_and_settings(self):
        other = copy.deepcopy(self.game)
        other["kills"][1][3] += 1
        with (
            patch("assault_study.replay", side_effect=[self.game, other]),
            self.assertRaisesRegex(ValueError, "source casualties"),
        ):
            compare(self.source, self.runs, [40, 40], 10)
        for key, value in [
            ("binary_sha256", "other"),
            ("result", "Victory"),
            ("seed", 7),
            ("detachment", True),
            ("expand", True),
            ("cohesion", True),
            ("neural", True),
            ("model_sha256", {"neural.bin": "changed"}),
        ]:
            with (
                patch.dict(self.runs["counterattack"], {key: value}),
                self.assertRaises(ValueError),
            ):
                self.compare()

    def test_spatially_distinct_contacts_and_unpriced_losses(self):
        self.game["kills"].append([10, 1, "Unlisted", 60, 40, "Zealot", False])
        candidates = mine(self.game, 1, 10)
        self.assertEqual([a["xy"] for a in candidates], [[39, 41], [60, 40]])
        self.assertEqual(candidates[1]["ours"]["unpriced"], {"Unlisted": 1})
        self.assertEqual(score(self.game["kills"], 1)["worker_losses"], 1)

    def test_launcher_checks_inputs_before_launch(self):
        with (
            patch("assault_drill.resolve_map"),
            patch("assault_drill.sha256", return_value="other"),
            patch("assault_drill.run_match") as launch,
        ):
            for start, end in [(4, 12), (0, 12), (5, 12), (4, 16)]:
                with self.assertRaises(ValueError):
                    run(
                        self.source,
                        Path("player"),
                        Path("arena"),
                        Path("output"),
                        start,
                        end,
                        1,
                    )
            launch.assert_not_called()
