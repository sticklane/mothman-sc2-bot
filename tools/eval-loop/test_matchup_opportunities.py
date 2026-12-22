import unittest
from collections import Counter
from pathlib import Path

from matchup_opportunities import MATCHUPS, catalog, compare, evidence


class OpportunitiesTest(unittest.TestCase):
    def test_catalog_has_real_owners_in_all_matchups(self):
        rows = catalog()
        self.assertEqual(Counter(r["matchup"] for r in rows), dict.fromkeys(MATCHUPS, 12))
        lib = Path(__file__).resolve().parents[2] / "lib"
        for row in rows:
            self.assertTrue((lib / row["module"]).is_file(), row["module"])

    def setUp(self):
        self.assets = dict(earliest_pro_year=2024, rates=[], fielding=[])
        self.spells = dict(pro_from=2024, seconds=90, outcomes=[], rows=[])

    def read(self):
        return evidence(self.assets, self.spells, 2024)

    def test_both_sides_must_have_exposure(self):
        def sample(n):
            return dict(common_games=n, common_minutes=40, matched_rate=0)

        self.assets["rates"] = [dict(matchup="ZvZ", view="offense_workers", name="Baneling",
                                     bot=sample(5), pro=sample(4))]
        self.assertFalse(self.read())
        self.assets["rates"][0]["pro"] = sample(5)
        row = self.read()["ZvZ", "offense_workers", "Baneling", "-", "-"]
        self.assertEqual(row["bot"], dict(n=5, value=0, minutes=40))

    def test_ability_rate_uses_games_not_targets(self):
        base = dict(matchup="PvZ", caster="Oracle", opening="Hatchery first",
                    ability="Revelation", bot=dict(used=2, games=10), pro=dict(used=4, games=5))
        self.spells["rows"] = [dict(base, target=None), dict(base, target="Queen")]
        row = self.read()["PvZ", "ability", "Oracle", "Hatchery first", "Revelation"]
        self.assertEqual(row["bot"]["value"], 0.2)
        self.assertEqual(row["pro"]["value"], 0.8)

    def test_incompatible_cohort_or_window(self):
        self.spells["pro_from"] = 2025
        with self.assertRaises(ValueError):
            self.read()
        self.spells.update(pro_from=2024, seconds=60)
        with self.assertRaises(ValueError):
            self.read()

    def test_reversals_ties_and_missing_games(self):
        row = dict(matchup="PvZ", view="early", name="Oracle",
                   opening="Hatchery first", qualifier="-")
        key = ("PvZ", "early", "Oracle", "Hatchery first", "-")

        def sample(value):
            return {key: dict(bot=dict(value=value), pro=dict(value=0.5))}

        def status(recent):
            return next(compare([row], recent, sample(0.2)))["status"]

        self.assertEqual(status(sample(0.1)), "Same direction")
        self.assertEqual(status(sample(0.9)), "Direction changed")
        self.assertEqual(status(sample(0.5)), "Tied in one sample")
        self.assertEqual(status({}), "Needs older games")
