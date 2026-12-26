import json
import unittest

from maxout_books import BOOK_SOURCE
from opening_composition import train


class OpeningCompositionTest(unittest.TestCase):
    def setUp(self):
        self.books = {"PvT": {"id": "blink"}, "TvZ": {"id": "factory"}}
        self.symbols = json.loads((BOOK_SOURCE / "books/symbols.json").read_bytes())

    @staticmethod
    def row(key, matchup="PvT", **counts):
        return {"matchup": matchup, "sha": key, "side": 1, "counts": counts}

    def test_no_synthetic_union_or_cross_matchup_counts(self):
        rows = [
            self.row("a", Stalker=4, Observer=1, Probe=10),
            self.row("b", Stalker=2, Observer=1),
            self.row("c", Adept=4),
            self.row(
                "d", "TvZ", OrbitalCommand=3, StarportTechLab=1, Banshee=1, TechLab=1
            ),
        ]
        model, audit = train(rows, self.books, self.symbols)
        self.assertEqual(model["blink"], {"stalker": 4, "observer": 1})
        self.assertEqual(
            model["factory"],
            {"orbital-command": 3, "starport-techlab": 1, "banshee": 1},
        )
        self.assertEqual(audit["blink"]["selected"]["sha"], "a")
        self.assertEqual(audit["blink"]["training_sides"], 3)
        self.assertEqual(train(rows[::-1], self.books, self.symbols), (model, audit))

    def test_supply_and_unsupported_morph_do_not_win_the_vote(self):
        rows = [
            self.row("a", "ZvZ", Zergling=6, Baneling=1, Overlord=8),
            self.row("b", "ZvZ", Zergling=6, Baneling=7),
        ]
        model, audit = train(rows, {"ZvZ": {"id": "pool"}}, self.symbols)
        self.assertEqual(model["pool"], {"zergling": 6})
        self.assertEqual(audit["pool"]["omitted"], {"Baneling": 1})
