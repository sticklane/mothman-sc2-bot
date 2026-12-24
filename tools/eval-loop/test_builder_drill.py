import unittest

from builder_drill import BLOCKED, SITE, measure, scenario, seed


class BuilderTest(unittest.TestCase):
    def test_parallel_raid_uses_the_same_site_contact(self):
        self.assertEqual(scenario("approach"), scenario("both")[:1])
        self.assertEqual(scenario("both")[1], scenario("natural")[1])
        self.assertEqual(scenario("both")[1]["count"], 4)

    def test_reblocked_repeats_the_same_site_contact(self):
        first = scenario("blocked")[0]
        self.assertEqual(seed("blocked"), seed("reblocked"))
        self.assertEqual(scenario("reblocked"), [first, {**first, "tick": 6388}])

    def test_retries_and_a_lost_foundation_are_distinct(self):
        game = {
            "buildings": [
                (6121, 1, "CommandCenter", 143, 86),
                (6192, 1, "CommandCenter", 98, 76),
            ],
            "kills": [(6065, 1, "SCV", 142, 86), (6066, 1, "SCV", 142, 58)],
        }

        def attempt(t, tag, code=1, point=SITE):
            return {
                "tick": t,
                "commands": [
                    {
                        "code": code,
                        "point": point,
                        "ability": 318,
                        "tags": [tag],
                        "source": 1,
                    }
                ],
            }

        captures = [
            attempt(5880, 1, point=(98, 76)),
            attempt(5900, 3),
            attempt(5960, 5, 2),
            attempt(6100, 8),
            attempt(6150, 8, point=(98, 76)),
            {"tick": 7200, "units": [[9, False, 18, 98, 76, 500]], "commands": []},
        ]
        result = measure(game, captures, {BLOCKED: 1})
        self.assertEqual(result["orders"], [[5900, 3], [6100, 8]])
        self.assertEqual(result["starts"], [6121])
        self.assertEqual(result["other_orders_after_attempt"], [[6150, 8, 98, 76]])
        self.assertEqual(result["other_starts_after_attempt"], [[6192, 98, 76]])
        self.assertEqual(result["site_losses"], [game["kills"][0]])
        self.assertEqual(result["placement_errors"], 1)
        self.assertIsNone(result["hp_at_end"])
        with self.assertRaisesRegex(ValueError, "never attempted"):
            measure(game, captures[-1:], {})
