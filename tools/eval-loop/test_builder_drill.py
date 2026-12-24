import unittest

from builder_drill import BLOCKED, SITE, measure, scenario


class BuilderTest(unittest.TestCase):
    def test_parallel_raid_uses_the_same_site_contact(self):
        self.assertEqual(scenario("approach"), scenario("both")[:1])
        self.assertEqual(scenario("both")[1], scenario("natural")[1])
        self.assertEqual(scenario("both")[1]["count"], 4)

    def test_retries_and_a_lost_foundation_are_distinct(self):
        game = {
            "buildings": [
                (6121, 1, "CommandCenter", 143, 86),
                (6192, 1, "CommandCenter", 98, 76),
            ],
            "kills": [(6065, 1, "SCV", 142, 86), (6066, 1, "SCV", 142, 58)],
        }

        def attempt(t, tag, code=1):
            return {
                "tick": t,
                "commands": [
                    {
                        "code": code,
                        "point": SITE,
                        "ability": 318,
                        "tags": [tag],
                        "source": 1,
                    }
                ],
            }

        captures = [
            attempt(5900, 3),
            attempt(5960, 5, 2),
            attempt(6100, 8),
            {"tick": 7200, "units": [[9, False, 18, 98, 76, 500]], "commands": []},
        ]
        result = measure(game, captures, {BLOCKED: 1})
        self.assertEqual(result["orders"], [[5900, 3], [6100, 8]])
        self.assertEqual(result["starts"], [6121])
        self.assertEqual(result["site_losses"], [game["kills"][0]])
        self.assertEqual(result["placement_errors"], 1)
        self.assertIsNone(result["hp_at_end"])
        with self.assertRaisesRegex(ValueError, "never attempted"):
            measure(game, captures[-1:], {})
