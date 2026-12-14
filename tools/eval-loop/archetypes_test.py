"""Offline archetype verification using the existing archive fixtures."""

import unittest

from archetypes import ARENA, REPO, _parse, _variant


class ArchetypeTests(unittest.TestCase):
    def test_bot_variant_and_random_selection(self):
        self.assertEqual(_variant("Mothman-T"), ("v1", "T"))
        self.assertEqual(_variant("Mothman-P2"), ("v2", "P"))
        self.assertEqual(_variant("Mothman-ZC"), ("C", "Z"))
        self.assertEqual(_variant("Mothman-X2"), ("v2", "Random"))
        self.assertEqual(_variant("Mothman-XC-SP"), ("C", "Random"))
        self.assertEqual(_variant("Mothman"), (None, None))
        self.assertEqual(_variant("non-Mothman-X"), (None, None))

    def test_arena_replay_keeps_both_sides(self):
        path = (
            ARENA
            / "runs/20261127_193747_iter87g_ship27_full/replays"
            / "001_Mothman-P_vs_AxeFighter_PersephoneAIE_v4.SC2Replay"
        )
        if not path.is_file():
            self.skipTest("needs local replay archive")
        cohort, status, row = _parse(
            (REPO, path, "fixture", "arena", "test", (1, "Mothman-P"))
        )
        self.assertEqual((cohort, status), ("arena", "classified"))
        self.assertEqual(
            [
                (side["perspective"], side["matchup"], side["archetype"])
                for side in row["sides"]
            ],
            [("mothman", "PvT", "macro-3base"), ("opponent", "TvP", "two-base-timing")],
        )
        self.assertEqual(row["sides"][0]["label_evidence"], "arena database")

    def test_human_replay_keeps_both_sides(self):
        path = (
            REPO / "replays/pro_corpus/SC2-replays-learning_4dd0d0e1f898_test.SC2Replay"
        )
        if not path.is_file():
            self.skipTest("needs local replay archive")
        cohort, status, row = _parse((REPO, path, "fixture", "human", "test", None))
        self.assertEqual((cohort, status), ("human", "classified"))
        self.assertEqual(
            [
                (side["perspective"], side["matchup"], side["archetype"])
                for side in row["sides"]
            ],
            [
                ("human", "PvZ", "one-base-pressure-or-cheese"),
                ("human", "ZvP", "defensive-anti-allin"),
            ],
        )

    def test_computer_match_has_separate_perspectives(self):
        path = (
            REPO
            / "replays/pro_corpus/Starcraft2Metrics_4da5b0bb539f_pvt_blink_robo_benchmark.SC2Replay"
        )
        if not path.is_file():
            self.skipTest("needs local replay archive")
        cohort, status, row = _parse((REPO, path, "fixture", "human", "test", None))
        self.assertEqual((cohort, status), ("human", "classified human vs computer"))
        self.assertEqual(
            [side["perspective"] for side in row["sides"]],
            ["human-vs-computer", "computer-vs-human"],
        )


if __name__ == "__main__":
    unittest.main()
