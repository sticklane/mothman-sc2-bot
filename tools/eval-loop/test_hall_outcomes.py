"""Score the two original bases separately from workers trained during a raid."""

import unittest

from tactics import _verdict


class HallOutcomes(unittest.TestCase):
    def setUp(self):
        self.row = {
            "id": "sc2-def-dual-tvt-evac-reapers",
            "race": "Terran",
            "enemy_race": "Terran",
            "winner": "MicroDummy",
            "win_type": "econ_fail",
            "end_reason": "mineral_defense_complete",
            "start_loop": 36,
            "workers_lost": 3,
            "other_worker_losses": 1,
            "two_base_valid": True,
            "two_base_setup": {
                key: {
                    "xy": [x, 0],
                    "workers": 4,
                    "attackers": 3,
                    "defenders": 0,
                    "scout_depot": [64, 20],
                }
                for key, x in (("main", 0), ("natural", 25))
            },
            "two_base": {
                key: {
                    "attack_orders": 1,
                    "mining_uptime_pct": 50,
                    "workers_lost": 1,
                    "hall": [{"state": "grounded", "loop": 0}],
                }
                for key in ("main", "natural")
            },
        }

    def score(self):
        return _verdict({"opponent_mode": "dummy"}, self.row)

    def test_shelter_requires_verified_empty_raid_and_hall_history(self):
        for start in self.row["two_base_setup"].values():
            del start["scout_depot"]
        del self.row["other_worker_losses"]
        self.row["workers_lost"] = 2
        natural = self.row["two_base_setup"]["natural"]
        natural.update(attackers=0, shelter=True)
        self.row["two_base"]["natural"]["attack_orders"] = 0
        self.assertEqual(self.score()[0], "excluded")
        self.row["id"] = "sc2-def-shelter-t-guard"
        self.assertEqual(self.score()[0], "loss")
        for key, value in (("attackers", 1), ("shelter", False)):
            old, natural[key] = natural[key], value
            self.assertEqual(self.score()[0], "excluded")
            natural[key] = old
        self.row["two_base"]["natural"]["attack_orders"] = 1
        self.assertEqual(self.score()[0], "excluded")
        self.row["two_base"]["natural"]["attack_orders"] = 0
        del self.row["two_base"]["main"]["hall"]
        self.assertEqual(self.score()[0], "excluded")

    def test_landing_preserves_economic_loss(self):
        self.row["two_base"]["natural"]["hall"].extend(
            [{"state": "flying", "loop": 40}, {"state": "grounded", "loop": 240}]
        )
        outcome, detail = self.score()
        self.assertEqual(outcome, "loss")
        self.assertIn("original hall landed", detail)
        self.assertIn("1 additional", detail)
        self.row["other_worker_losses"] = 2
        self.assertEqual(self.score()[0], "excluded")

    def test_missing_is_not_a_death(self):
        history = self.row["two_base"]["natural"]["hall"]
        history.append({"state": "missing", "loop": 48})
        self.assertEqual(self.score()[0], "excluded")
        history.append({"state": "destroyed", "loop": 52})
        self.assertIn("original hall destroyed", self.score()[1])
