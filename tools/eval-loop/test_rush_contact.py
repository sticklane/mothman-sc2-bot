import unittest

from native_duel import validate_front_evidence
from rush_contact import first_contact, scenario


class RushContactTest(unittest.TestCase):
    def test_distinguishes_a_scout_from_a_committed_raid(self):
        spec = scenario("scout")
        self.assertNotIn("withdraw", scenario("line"))
        self.assertEqual(spec["front"][-1], scenario("clear")["front"][-1])
        evidence = {
            "spawned": 13,
            "observed": 13,
            "front_spawned": 13,
            "issued": 13,
            "focus": False,
            "burrowed_frames": 0,
        }

        def check(moves):
            validate_front_evidence(
                dict(evidence, withdrawals=moves),
                spec["front"],
                advance=True,
                withdraw=spec["withdraw"],
            )

        check([[3552, 10, [99, 28]]])
        for moves in (
            [],
            [[3548, 10, [99, 28]]],
            [[3552, 10, [41, 108]]],
            [[3552, 0, [99, 28]]],
        ):
            with self.assertRaises(ValueError):
                check(moves)

    def test_contact_counts_only_living_close_support_at_the_first_fight(self):
        units = [
            [1, False, 73, 40, 108, 100],
            [2, False, 73, 36, 107, 80],
            [3, False, 73, 42, 108, 0],
            [4, False, 73, 141, 38, 150],
        ]
        fight = {"tick": 4672, "units": units + [[5, True, 105, 41, 108, 35]]}
        home = {"tick": 4400, "units": units + [[6, True, 105, 142, 38, 35]]}
        later = {"tick": 4680, "units": fight["units"] + [[7, False, 73, 40, 107, 150]]}
        self.assertEqual(first_contact([home]), (None, 0))
        self.assertEqual(first_contact([home, fight, later]), (4672, 2))
