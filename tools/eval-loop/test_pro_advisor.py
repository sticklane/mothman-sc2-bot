import unittest

from pro_advisor import ACTIONS, STEP, deduplicate, evaluate, samples, suggestions


def game():
    return {
        "patch": "5.0.15",
        "map": "Acropolis",
        "build": 1234,
        "year": 2026,
        "names": ["one", "two"],
        "end": STEP * 2,
        "bases": {"1": ("P", 0, 0), "2": ("T", 100, 100)},
        "buildings": [
            (0, 1, "Nexus", 0, 0, 0, None),
            (STEP, 1, "Gateway", 5, 6, STEP + 10, None),
            (STEP + 1, 1, "CyberneticsCore", 3, 5, None, None),
        ],
        "kills": [],
        "born": [(0, 1, "Probe"), (0, 2, "SCV")] * 12,
    }


class ProAdvisor(unittest.TestCase):
    def test_predecision_and_complete_window(self):
        g = game()
        (row,) = samples(g, 1, "pro")
        self.assertEqual(row["opening"], "Gateway first")
        self.assertEqual(row["starts"], [(STEP + 1, "CyberneticsCore")])
        self.assertEqual(row["features"]["pending Gateway"], 1)
        g["buildings"].pop()
        g["buildings"][1] = (STEP, 1, "Gateway", 5, 6, None, STEP + 5)
        (later,) = samples(g, 1, "pro")
        self.assertEqual(later["features"], row["features"])
        self.assertEqual(later["starts"], [])
        g["end"] -= 1
        self.assertFalse(list(samples(g, 1, "pro")))

    def test_standard_patch_and_worker_count(self):
        g = game()
        g["patch"] = "5.0.16"
        self.assertFalse(list(samples(g, 1, "a")))
        g = game()
        g["born"].pop()
        self.assertFalse(list(samples(g, 1, "a")))

    def test_replay_partition(self):
        (row,) = samples(game(), 1, "a")
        with self.assertRaisesRegex(ValueError, "both splits"):
            evaluate([row], [dict(row, side=2)], [row])

    def test_require_distinct_games_same_purchase_and_timing(self):
        (pro,) = samples(game(), 1, "a")
        bot = dict(pro, replay=10, bot="bot", starts=[])
        peers = [dict(pro, replay=i) for i in range(8)]
        scores = {"all": {a: {"brier": 0.1, "baseline": 0.2} for a in ACTIONS}}

        def propose(train, rows):
            return suggestions(
                train,
                rows,
                [[0.9 if a == "tech" else 0.1 for a in ACTIONS]] * len(rows),
                scores,
            )

        self.assertFalse(propose([pro] * 20, [bot]))
        (suggestion,) = propose(peers, [bot])
        self.assertEqual(suggestion["alternative"], "CyberneticsCore")
        self.assertFalse(
            propose(
                peers, [dict(bot, features=dict(bot["features"], CyberneticsCore=1))]
            )
        )
        self.assertFalse(
            propose(
                peers,
                [
                    bot,
                    dict(
                        bot, tick=2 * STEP, starts=[(2 * STEP + 100, "CyberneticsCore")]
                    ),
                ],
            )
        )
        scores["all"]["tech"]["brier"] = 0.25
        self.assertFalse(propose(peers, [bot]))

    def test_consequences_follow_all_starts_and_require_complete_horizon(self):
        g = game()
        g["end"] = 4 * STEP
        g["born"].extend(
            [
                (2 * STEP, 1, "Probe", 0, 0),
                (2 * STEP + 1, 1, "Probe", 0, 0),
                (3 * STEP, 1, "Drone", None, None),
            ]
        )
        g["kills"].extend(
            [
                (2 * STEP, 1, "Probe", 0, 0, "", False),
                (2 * STEP + 3, 1, "Probe", 0, 0, "", False),
                (4 * STEP, 1, "Zealot", 0, 0, "", False),
            ]
        )
        first, second, _ = samples(g, 1, "pro")
        self.assertEqual(first["later"], [1, 1, 1])
        self.assertIsNone(second["later"])
        self.assertNotIn("later", first["features"])

    def test_duplicate_upload_keeps_validation_game(self):
        (row,) = samples(game(), 1, "a")
        train, valid = deduplicate(
            [row, dict(row, replay="another")], [dict(row, replay="b", side=2)]
        )
        self.assertEqual(train, [])
        self.assertEqual(valid[0]["replay"], "b")

    def test_exported_model_recovers_probabilities(self):
        from pro_advisor_drills import predict

        (row,) = samples(game(), 1, "pro")
        a = dict(row, replay="validation")
        b = dict(row, replay="bot")
        _, net, original = evaluate([row], [a], [b])
        self.assertEqual(predict(net, [b]), original)
