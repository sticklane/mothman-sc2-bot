import unittest
from copy import deepcopy
from unittest.mock import patch

from breakoff_review import compare
from test_departure_review import report


def pair():
    baseline = {
        **report(True),
        "binary_sha256": "baseline",
        "replay_sha256": "baseline-replay",
        "map": "same.SC2Map",
    }
    trial = {
        **deepcopy(baseline),
        "binary_sha256": "trial",
        "replay_sha256": "trial-replay",
    }
    return baseline, trial


def replay(*kills):
    return {
        "map": "Same",
        "patch": "4.10.0",
        "build": 75689,
        "bases": {"1": ["P", 0, 0], "2": ["P", 30, 30]},
        "kills": kills,
    }


class BreakoffReview(unittest.TestCase):
    def test_matches_policy_map_and_spawn_setting(self):
        baseline, trial = pair()
        for key, other in (
            ("wait_for_support", False),
            ("map", "different.SC2Map"),
            ("map_sha256", "different"),
            ("seed", 37),
            ("end_tick", 16),
            ("guard_expansion", True),
            ("binary_sha256", baseline["binary_sha256"]),
        ):
            with (
                self.subTest(key=key),
                self.assertRaisesRegex(ValueError, "matched siege"),
            ):
                compare(baseline, {**trial, key: other})
        trial["siege"]["home"][0] += 2
        with self.assertRaisesRegex(ValueError, "matched siege"):
            compare(baseline, trial)

    @patch("breakoff_review.replay")
    def test_unchanged_orders_have_endpoint_metrics(self, load):
        load.return_value = replay(
            (17, 1, "Probe", 1, 1, "Zealot", False),
            (20, 2, "Probe", 30, 30, "Zealot", False),
        )
        result = compare(*pair())
        self.assertIsNone(result["first_change"]["tick"])
        self.assertIsNone(result["baseline"]["surviving_actor_tags"])
        self.assertEqual(result["trial"]["home_worker_losses"], 1)
        self.assertEqual(result["trial"]["enemy_worker_kills"], 1)
        self.assertEqual(result["trial"]["known_net_trade"], 0)
        self.assertEqual(load.call_count, 2)

    @patch("breakoff_review.replay")
    def test_changed_order_follows_same_actors_and_counts_to_endpoint(self, load):
        baseline, trial = pair()
        trial["study"]["frames"][3]["commands"][0]["action"] = "move"
        trial["study"]["frames"][3]["commands"][0]["ability"] = 16
        baseline["study"]["frames"][4]["units"] = []
        load.side_effect = [
            replay(
                (13, 1, "Zealot", 31, 30, "Stalker", False),
                (20, 1, "Probe", 1, 1, "Zealot", False),
            ),
            replay((20, 2, "Probe", 30, 30, "Zealot", False)),
        ]
        result = compare(baseline, trial, window=4)
        self.assertEqual(result["first_change"]["tick"], 12)
        self.assertEqual(result["first_change"]["actors"][0]["tag"], 8)
        self.assertEqual(result["follow_tick"], 16)
        self.assertEqual(result["baseline"]["surviving_actor_tags"], [])
        self.assertEqual(result["trial"]["surviving_actor_tags"], [8])
        self.assertEqual(
            result["trial_minus_baseline"],
            {"home_worker_losses": -1, "enemy_worker_kills": 1, "known_net_trade": 200},
        )

    @patch("breakoff_review.replay")
    def test_production_requires_isolated_accepted_change_and_shared_clock(self, load):
        a, b = pair()
        for match, ability in ((a, 561), (b, 560)):
            match["support_tech"] = {
                "facility_complete": 8,
                "lab_complete": 12,
                "first_unit": 20,
            }
            command = match["study"]["frames"][3]["commands"][0]
            command.update(source=1, ability=ability)
        b["study"]["frames"].pop()
        b.update(result="Victory", end_tick=16)
        b["support_tech"]["first_unit"] = 16
        with self.assertRaisesRegex(ValueError, "outside source"):
            compare(a, b)
        load.side_effect = [replay(), dict(replay(), result=[1, 2])]
        result = compare(a, b, production=True)
        self.assertEqual(result["first_change"]["tick"], 12)
        self.assertEqual(result["first_change"]["source"], 1)
        self.assertEqual(result["first_change"]["actors"][0]["trial"]["ability"], 560)
        self.assertIsNone(result["baseline"]["support_tech"]["first_unit"])
        self.assertEqual(result["trial"]["support_tech"]["first_unit"], 16)
        command["code"] = 208
        with self.assertRaisesRegex(ValueError, "rejected"):
            compare(a, b, production=True)
        command["code"] = 1
        b["study"]["frames"][3]["commands"].append(dict(command, source=2))
        with self.assertRaisesRegex(ValueError, "outside source"):
            compare(a, b, production=True)

    def test_rejects_changed_observation_at_changed_order(self):
        baseline, trial = pair()
        trial["study"]["frames"][3]["commands"] = []
        trial["study"]["frames"][3]["digest"] = "different"
        with self.assertRaisesRegex(ValueError, "observation changed"):
            compare(baseline, trial)

    @patch("breakoff_review.replay")
    def test_rejects_changed_replay_spawn_or_losses_before_change(self, load):
        game = replay()
        moved = deepcopy(game)
        moved["bases"]["1"][1] = 2
        load.side_effect = [game, moved]
        with self.assertRaisesRegex(ValueError, "starting positions"):
            compare(*pair())
        load.side_effect = [game, replay((16, 1, "Probe", 1, 1, "Zealot", False))]
        with self.assertRaisesRegex(ValueError, "losses changed"):
            compare(*pair())

    @patch("breakoff_review.replay")
    def test_terminal_games_keep_both_results_and_stop_at_earlier_end(self, load):
        a, b = pair()
        b["study"]["frames"][3]["commands"] = []
        b["study"]["frames"].pop()
        b.update(result="Victory", end_tick=16)
        load.side_effect = [
            replay((19, 1, "Probe", 1, 1, "Zealot", False)),
            dict(replay(), result=[1, 2]),
        ]
        result = compare(a, b)
        self.assertEqual(result["end_tick"], 16)
        self.assertEqual(result["baseline"]["end_tick"], 20)
        self.assertEqual(result["trial"]["result"], "Victory")
        self.assertEqual(result["baseline"]["known_net_trade"], 0)
        load.side_effect = [replay(), dict(replay(), result=[2, 1])]
        with self.assertRaisesRegex(ValueError, "outcome"):
            compare(a, b)
