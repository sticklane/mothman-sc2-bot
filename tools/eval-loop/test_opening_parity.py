import unittest

from opening_parity import gap, verify_pairs


class Parity(unittest.TestCase):
    def test_window_includes_censored_idle_intervals(self):
        self.assertEqual(gap([], 224), (0, 10, 10))
        self.assertEqual(gap([0, 112, 112, 448, 600], 448), (5, 20, 15))

    def test_verify_races_and_controls(self):
        games = []
        for race in "ZTPX":
            for suffix, reference in [("", "2"), ("R", "C")]:
                games.append(
                    {
                        "replay": "game",
                        "players": [
                            {
                                "implementation": "Rust",
                                "name": "Mothman-" + race + suffix,
                            },
                            {
                                "implementation": "Racket",
                                "name": "Mothman-" + race + reference,
                            },
                        ],
                    }
                )
        verify_pairs(games)
        with self.assertRaises(ValueError):
            verify_pairs(games[:-1])
        with self.assertRaises(ValueError):
            verify_pairs([*games, games[-1]])
        games[-1]["players"][1]["name"] = "Mothman-X2"
        with self.assertRaises(ValueError):
            verify_pairs(games)
